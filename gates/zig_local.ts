#!/usr/bin/env bun
// The local Zig gate: every tests/run/*.bend, emitted to Zig and JS, the Zig
// compiled for wasm32-freestanding and run under the committed wasm host, and
// both answers compared with the test's `#|` lines. No cluster, no fixture
// server: the sharding, the comparison and the verdict are all local.
//
// A test's oracle is the block of `#|` lines its run must print (AGENTS.md),
// the same block gates/test.ts reads. A test with no `#|` line, or whose `#|`
// block is a checker/runtime failure transcript rather than a value, has no
// value oracle and is NO_ORACLE.
//
// The JS lane has two shapes, because a Bend main does. A pure main (e.g.
// `def main() -> U32:`) is exported by `-o x.mjs` as the default export's
// `main`, and the wasm host reports the value `main()` returned; a `-o x.js`
// run prints that value through main_pure, which is the printed `#|` form. An
// IO main (`def main(): IO(Unit)`) has no `main` in the `.mjs` default export
// (a module exports only pure defs), so its JS lane is the full `.js` program,
// which is the JS backend's own run of main and prints the `#|` block.
//
// usage: bun gates/zig_local.ts [glob]
//
// The glob matches a basename (`word_bitwise*`), a stem, or a path relative to
// the repo (`tests/run/*.bend`). No glob means every tests/run test. A glob
// that matches nothing under tests/run is looked up under tests/ (so the
// tests/reg `intrinsic_*` witnesses can be checked on demand); the default
// sweep is still tests/run. Scratch lives under a fresh /tmp directory and is
// removed at the end; nothing is written into the repo.
//
// The five verdicts:
//   PASS       zig == `#|` and zig == JS
//   WRONG      the zig program ran and printed a different value
//   TRAP       it compiled and ran, then trapped; or the Zig build failed
//              (the evidence is the compiler's first `error:` line)
//   REFUSED    the emitter named what it cannot do (or crashed before it could)
//   NO_ORACLE  no `#|` line, a failure transcript instead of a value, or the
//              JS lane itself failed
// A per-test timeout is recorded as TIMEOUT, outside the five counts, and is
// the one status that never stops the sweep.

import * as child from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

// Types
// =====

type Verdict = "PASS" | "WRONG" | "TRAP" | "REFUSED" | "NO_ORACLE"
  | "TIMEOUT";

type Result = {
  name: string;
  verdict: Verdict;
  evidence: string;
  cause: string;
};

type Exec = {
  code: number | null;
  out: string;
  err: string;
  timedOut: boolean;
  failed: string;
};

type Oracle = { text: string; lines: string[] };

type JsLane = { kind: "ok"; out: string } | { kind: "fail"; msg: string }
  | { kind: "timeout" };

// Constants
// =========

const ROOT = path.resolve(import.meta.dirname, "..");

const RUN = path.join(ROOT, "tests", "run");

const HOST = path.join(ROOT, "tools", "run_zig_wasm.mjs");

// The `.mjs` lane is a module: its default export's `main` is called here and
// the value is printed in one canonical form. Booleans become 1/0, the width
// the wasm ABI returns.
const CALL_MJS = `const m = await import(process.argv[2]);
const d = m.default;
if (d === null || typeof d !== "object" || typeof d.main !== "function") {
  console.error("no main in the .mjs default export");
  process.exit(3);
}
const v = d.main();
const s = typeof v === "bigint" ? v.toString() + "n"
  : typeof v === "boolean" ? (v ? "1" : "0")
  : typeof v === "number" ? String(v)
  : v === undefined ? "undefined" : JSON.stringify(v);
process.stdout.write(s);
`;

const BUN = process.execPath;

const NODE = "node";

const ZIG = "zig";

// One test gets 30 s for emit, compile and both lanes; a hanging test is cut
// here, not allowed to stall the pool.
const TEST_TIMEOUT = 30_000;

// Zig compilation is the expensive step; four at a time fits this machine and
// keeps the full sweep well under the fifteen-minute budget.
const JOBS = 4;

const EVIDENCE_MAX = 240;

// The first line of a `#|` block that is a transcript, not a value: a failed
// check, or a program that is expected to die.
const TRANSCRIPT = /^(SOME PROOFS FAIL|Error:)/;

const EXIT_LINE = /^exit [0-9]+$/m;

// Test
// ====

function oracle_of(src: string): Oracle | null {
  const lines = src.split("\n").filter((line) => line.startsWith("#|"))
    .map((line) => line.slice(2).replace(/[ \t]+$/, ""));
  if (lines.length === 0) {
    return null;
  }
  // tidy() in gates/test.ts: no trailing blanks, no blank edge lines
  return { text: lines.join("\n").trim(), lines };
}

// A checker failure or a program expected to die has `#|` lines, but they are
// not a value the Zig lane can be graded against. Treating them as NO_ORACLE
// keeps a check refusal out of the Zig counts.
function transcript(oracle: Oracle): boolean {
  return TRANSCRIPT.test(oracle.text) || EXIT_LINE.test(oracle.text);
}

function tidy(text: string): string {
  return text.replace(/[ \t]+$/gm, "").trim();
}

function q(text: string): string {
  const one = JSON.stringify(text);
  return one.length <= EVIDENCE_MAX ? one
    : one.slice(0, EVIDENCE_MAX - 4) + '..."';
}

function first_line(text: string): string {
  const line = text.split("\n").map((l) => l.trim()).find((l) => l !== "");
  return line ?? "";
}

function last_line(text: string): string {
  const lines = text.split("\n").map((l) => l.trim()).filter((l) => l !== "");
  return lines[lines.length - 1] ?? "";
}

// The emitter's own name for the refusal, or its first line if it crashed.
function emitter_reason(got: Exec, dir: string): string {
  const named = got.err.split("\n").map((l) => l.trim())
    .find((l) => l.startsWith("Error:"));
  if (named !== undefined) {
    return named;
  }
  const out = first_line(got.out);
  const err = first_line(got.err);
  const why = err !== "" ? err : out !== "" ? out : "the emitter wrote no file";
  return strip_dir(why, dir);
}

// The compiler's first `error:` line, with the scratch path removed so two
// runs print the same evidence.
function compiler_error(text: string, dir: string): string | null {
  for (const line of text.split("\n")) {
    const at = line.indexOf("error:");
    if (at >= 0) {
      return strip_dir(line.slice(0, at + "error:".length).trimEnd()
        + " " + line.slice(at + "error:".length).trim(), dir);
    }
  }
  return null;
}

function strip_dir(text: string, dir: string): string {
  return text.split(dir + path.sep).join("");
}

// The cause is the evidence with the scratch path and the noisy part of a
// compiler line removed, so `_p_0` and `_mult_0` shadow errors group together.
function cause_of(verdict: Verdict, evidence: string): string {
  let text = evidence;
  if (verdict === "REFUSED") {
    text = text.replace(/^Error:\s*/, "");
  } else if (verdict === "TRAP") {
    const at = text.indexOf("error:");
    text = at >= 0 ? text.slice(at + "error:".length) : text;
  }
  text = text.replace(/'[^']*'/g, "'…'");
  text = text.replace(/\b_[A-Za-z0-9]+_\b/g, "_…");
  text = text.replace(/\s+/g, " ").trim();
  return text === "" ? verdict.toLowerCase() : text;
}

// Exec
// ====

function exec(cmd: string, args: string[], timeout: number,
  cwd = ROOT): Promise<Exec> {
  if (timeout <= 0) {
    return Promise.resolve({ code: null, out: "", err: "",
      timedOut: true, failed: "timeout" });
  }
  return new Promise((resolve) => {
    const outs: Buffer[] = [];
    const errs: Buffer[] = [];
    let done = false;
    let bomb: ReturnType<typeof setTimeout> | null = null;
    let kid: child.ChildProcess;
    try {
      // detached gives the test its own process group, so a timeout kills
      // zig's children too
      kid = child.spawn(cmd, args, { cwd, stdio: ["ignore", "pipe", "pipe"],
        detached: true });
    } catch (e) {
      resolve({ code: null, out: "", err: "", timedOut: false,
        failed: String(e) });
      return;
    }
    const finish = (code: number | null, timedOut: boolean,
      failed: string): void => {
      if (done) {
        return;
      }
      done = true;
      if (bomb !== null) {
        clearTimeout(bomb);
      }
      resolve({ code, out: Buffer.concat(outs).toString(),
        err: Buffer.concat(errs).toString(), timedOut, failed });
    };
    bomb = setTimeout(() => {
      try {
        if (kid.pid !== undefined) {
          process.kill(-kid.pid, "SIGKILL");
        } else {
          kid.kill("SIGKILL");
        }
      } catch {
        try {
          kid.kill("SIGKILL");
        } catch {}
      }
      finish(null, true, "timeout");
    }, Math.max(1, timeout));
    kid.stdout?.on("data", (d: Buffer) => outs.push(d));
    kid.stderr?.on("data", (d: Buffer) => errs.push(d));
    kid.on("error", (e) => finish(null, false, String(e)));
    kid.on("close", (code) => finish(code, false, ""));
  });
}

// A test's own 30 s, shared by every step.
function left(end: number): number {
  return end - Date.now();
}

// Lanes
// =====

async function js_lane(file: string, dir: string, end: number): Promise<JsLane> {
  const out = path.join(dir, "x.js");
  const emit = await exec(BUN, [path.join(ROOT, "bend2", "main.ts"), file,
    "-o", out], left(end));
  if (emit.timedOut) {
    return { kind: "timeout" };
  }
  if (emit.code !== 0 || !fs.existsSync(out)) {
    return { kind: "fail", msg: emitter_reason(emit, dir) };
  }
  const run = await exec(NODE, [out], left(end));
  if (run.timedOut) {
    return { kind: "timeout" };
  }
  if (run.failed !== "") {
    return { kind: "fail", msg: run.failed };
  }
  if (run.code !== 0) {
    const why = first_line(run.err) || first_line(run.out)
      || "node exited " + String(run.code);
    return { kind: "fail", msg: strip_dir(why, dir) };
  }
  return { kind: "ok", out: tidy(run.out) };
}

// A pure main returns a value, so `-o x.mjs` exports it as default.main and
// the wasm host reports `main() -> N`; an IO main has no such export and its
// `.js` program prints the `#|` block instead.
function main_is_pure(src: string): boolean {
  const lines = src.split("\n");
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const def = /^def main\(\)\s*(?:->\s*(.+?))?\s*:\s*$/.exec(line);
    if (def !== null) {
      const type = def[1] ?? "";
      return type !== "" && !/\bIO\b/.test(type);
    }
    if (/^law main:\s*$/.test(line)) {
      for (let j = i + 1; j < lines.length; j += 1) {
        const type = lines[j].trim();
        if (type !== "") {
          return !/^IO\b/.test(type);
        }
      }
    }
  }
  return false;
}

// The wasm host writes `run_zig_wasm: main() -> <value>` on stderr.
function wasm_value(err: string): string | null {
  const at = err.lastIndexOf("run_zig_wasm: main() -> ");
  if (at < 0) {
    return null;
  }
  return err.slice(at + "run_zig_wasm: main() -> ".length)
    .split("\n")[0].trim();
}

// The `.mjs` lane: import the module, call its default export's main.
async function mjs_lane(file: string, dir: string, end: number,
  call: string): Promise<JsLane> {
  const out = path.join(dir, "x.mjs");
  const emit = await exec(BUN, [path.join(ROOT, "bend2", "main.ts"), file,
    "-o", out], left(end));
  if (emit.timedOut) {
    return { kind: "timeout" };
  }
  if (emit.code !== 0 || !fs.existsSync(out)) {
    return { kind: "fail", msg: emitter_reason(emit, dir) };
  }
  const run = await exec(NODE, [call, out], left(end));
  if (run.timedOut) {
    return { kind: "timeout" };
  }
  if (run.failed !== "") {
    return { kind: "fail", msg: run.failed };
  }
  if (run.code !== 0) {
    const why = first_line(run.err) || first_line(run.out)
      || "node exited " + String(run.code);
    return { kind: "fail", msg: strip_dir(why, dir) };
  }
  return { kind: "ok", out: run.out.trim() };
}

// One test, every failure caught here so the sweep never stops.
async function judge(file: string, index: number, scratch: string,
  cache: string, gcache: string, call: string): Promise<Result> {
  const name = path.basename(file, ".bend");
  const end = Date.now() + TEST_TIMEOUT;
  const dir = path.join(scratch, "t" + String(index).padStart(3, "0") + "-"
    + name);
  try {
    const src = fs.readFileSync(file, "utf8");
    const oracle = oracle_of(src);
    if (oracle === null) {
      return { name, verdict: "NO_ORACLE", evidence: "no #| line",
        cause: "no #| line" };
    }
    if (transcript(oracle)) {
      return { name, verdict: "NO_ORACLE",
        evidence: "the #| block is a failure transcript, not a value: "
          + q(oracle.lines[0] ?? ""),
        cause: "failure-transcript oracle" };
    }
    fs.mkdirSync(dir, { recursive: true });
    const zig = path.join(dir, "x.zig");
    const wasm = path.join(dir, "x.wasm");

    // Emit the Zig.
    const emit = await exec(BUN, [path.join(ROOT, "bend2", "main.ts"), file,
      "-o", zig], left(end));
    if (emit.timedOut) {
      return { name, verdict: "TIMEOUT",
        evidence: "emit exceeded " + String(TEST_TIMEOUT / 1000) + " s",
        cause: "timeout" };
    }
    if (emit.code !== 0 || !fs.existsSync(zig)) {
      const why = emitter_reason(emit, dir);
      return { name, verdict: "REFUSED", evidence: why,
        cause: cause_of("REFUSED", why) };
    }

    // Compile it. zig build-exe can exit 0 after printing `error:`, so the
    // output is the signal, not the status alone.
    const build = await exec(ZIG, ["build-exe", zig,
      "-target", "wasm32-freestanding", "-fno-entry", "--export=main",
      "-OReleaseSmall", "-femit-bin=" + wasm, "--cache-dir", cache,
      "--global-cache-dir", gcache], left(end));
    if (build.timedOut) {
      return { name, verdict: "TIMEOUT",
        evidence: "zig build-exe exceeded " + String(TEST_TIMEOUT / 1000)
          + " s", cause: "timeout" };
    }
    const build_text = build.out + "\n" + build.err;
    const build_error = compiler_error(build_text, dir);
    if (build_error !== null || build.code !== 0
      || !fs.existsSync(wasm)) {
      const why = build_error ?? (strip_dir(last_line(build_text), dir)
        || build.failed || "zig build-exe wrote no .wasm");
      return { name, verdict: "TRAP", evidence: why,
        cause: cause_of("TRAP", why) };
    }

    // A pure main returns its value; an IO main prints the `#|` block. The
    // host reports the former's return value and compares the latter's stdout
    // with `--expect` (the oracle plus the newline IO.print adds); the verdict
    // here is tidy(stdout) == oracle, so trailing whitespace cannot turn a
    // right answer into a WRONG.
    const pure = main_is_pure(src);
    const run = pure
      ? await exec(NODE, [HOST, wasm], left(end))
      : await exec(NODE, [HOST, wasm, "--expect", oracle.text + "\n"],
        left(end));
    if (run.timedOut) {
      return { name, verdict: "TIMEOUT",
        evidence: "wasm run exceeded " + String(TEST_TIMEOUT / 1000) + " s",
        cause: "timeout" };
    }
    if (run.failed !== "") {
      return { name, verdict: "TRAP", evidence: run.failed,
        cause: cause_of("TRAP", run.failed) };
    }
    const trapped = run.code === 2 || /main trapped/.test(run.err);
    if (trapped) {
      const why = first_line(run.err) || "main trapped";
      return { name, verdict: "TRAP", evidence: strip_dir(why, dir),
        cause: cause_of("TRAP", why) };
    }

    if (pure) {
      const zig = wasm_value(run.err);
      if (zig === null) {
        return { name, verdict: "TRAP",
          evidence: "the wasm host reported no main() value",
          cause: "no main() value" };
      }
      // `.js` prints the value through main_pure (the `#|` form); `.mjs`'s
      // default export's main gives the raw JS value to compare with wasm.
      const printed = await js_lane(file, dir, end);
      if (printed.kind === "timeout") {
        return { name, verdict: "TIMEOUT",
          evidence: "JS lane exceeded " + String(TEST_TIMEOUT / 1000) + " s",
          cause: "timeout" };
      }
      if (printed.kind === "fail") {
        return { name, verdict: "NO_ORACLE",
          evidence: "JS lane failed: " + q(printed.msg) + " zig=" + q(zig)
            + " want=" + q(oracle.text),
          cause: "JS lane failed: " + cause_of("REFUSED", printed.msg) };
      }
      const raw = await mjs_lane(file, dir, end, call);
      if (raw.kind === "timeout") {
        return { name, verdict: "TIMEOUT",
          evidence: "mjs lane exceeded " + String(TEST_TIMEOUT / 1000)
            + " s", cause: "timeout" };
      }
      if (raw.kind === "fail") {
        return { name, verdict: "NO_ORACLE",
          evidence: "mjs lane failed: " + q(raw.msg) + " zig=" + q(zig)
            + " want=" + q(oracle.text),
          cause: "mjs lane failed: " + cause_of("REFUSED", raw.msg) };
      }
      if (zig !== raw.out) {
        return { name, verdict: "WRONG",
          evidence: "zig=" + q(zig) + " js=" + q(raw.out)
            + " want=" + q(oracle.text) + " printed=" + q(printed.out),
          cause: "zig value differs from JS" };
      }
      if (printed.out !== oracle.text) {
        return { name, verdict: "NO_ORACLE",
          evidence: "JS lane differs: zig=" + q(zig) + " js=" + q(raw.out)
            + " want=" + q(oracle.text) + " printed=" + q(printed.out),
          cause: "JS lane differs from #|" };
      }
      return { name, verdict: "PASS",
        evidence: "zig=" + q(zig) + " js=" + q(raw.out)
          + " want=" + q(oracle.text) + " printed=" + q(printed.out),
        cause: "" };
    }

    const got_zig = tidy(run.out);

    // The IO main's JS lane: the full `.js` program.
    const js = await js_lane(file, dir, end);
    if (js.kind === "timeout") {
      return { name, verdict: "TIMEOUT",
        evidence: "JS lane exceeded " + String(TEST_TIMEOUT / 1000) + " s",
        cause: "timeout" };
    }
    if (js.kind === "fail") {
      if (got_zig !== oracle.text) {
        return { name, verdict: "WRONG",
          evidence: "zig=" + q(got_zig) + " js=failed(" + q(js.msg)
            + ") want=" + q(oracle.text),
          cause: "zig value differs from #|" };
      }
      return { name, verdict: "NO_ORACLE",
        evidence: "JS lane failed: " + q(js.msg) + " zig=" + q(got_zig)
          + " want=" + q(oracle.text),
        cause: "JS lane failed: " + cause_of("REFUSED", js.msg) };
    }
    if (got_zig === oracle.text && got_zig === js.out) {
      return { name, verdict: "PASS",
        evidence: "zig=" + q(got_zig) + " js=" + q(js.out)
          + " want=" + q(oracle.text), cause: "" };
    }
    if (got_zig !== oracle.text) {
      return { name, verdict: "WRONG",
        evidence: "zig=" + q(got_zig) + " js=" + q(js.out)
          + " want=" + q(oracle.text),
        cause: "zig value differs from #|" };
    }
    // zig is right and JS is not: the JS lane is the broken oracle.
    return { name, verdict: "NO_ORACLE",
      evidence: "JS lane differs: zig=" + q(got_zig) + " js=" + q(js.out)
        + " want=" + q(oracle.text),
      cause: "JS lane differs from #|" };
  } catch (e) {
    return { name, verdict: "NO_ORACLE",
      evidence: "gate error: " + q(strip_dir(String(e), dir)),
      cause: "gate error" };
  }
}

// Glob
// ====

function glob_re(glob: string): RegExp {
  let out = "";
  for (let i = 0; i < glob.length; i += 1) {
    const c = glob[i];
    if (c === "*") {
      if (glob[i + 1] === "*") {
        out += ".*";
        i += 1;
      } else {
        out += "[^/]*";
      }
    } else if (c === "?") {
      out += "[^/]";
    } else if ("\\^$.|+()[]{}".includes(c)) {
      out += "\\" + c;
    } else {
      out += c;
    }
  }
  return new RegExp("^" + out + "$");
}

function bend_files(dir: string): string[] {
  const out: string[] = [];
  for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
    const at = path.join(dir, ent.name);
    if (ent.isDirectory()) {
      out.push(...bend_files(at));
    } else if (ent.name.endsWith(".bend")) {
      out.push(at);
    }
  }
  return out;
}

function matched(file: string, glob: string, re: RegExp): boolean {
  const rel = path.relative(ROOT, file).split(path.sep).join("/");
  const base = path.basename(file);
  const stem = base.replace(/\.bend$/, "");
  if (glob.includes("/")) {
    return re.test(rel) || re.test(rel.replace(/\.bend$/, ""));
  }
  return re.test(base) || re.test(stem);
}

// Main
// ====

async function main(): Promise<void> {
  const glob = process.argv[2] ?? "*";
  const re = glob_re(glob);
  const in_run = fs.readdirSync(RUN).filter((f) => f.endsWith(".bend"))
    .sort().map((f) => path.join(RUN, f))
    .filter((f) => matched(f, glob, re));
  // The default and every ordinary glob stay in tests/run; only a glob that
  // names no run test falls back to the other namespaces.
  const files = in_run.length > 0 ? in_run
    : bend_files(path.join(ROOT, "tests")).sort()
      .filter((f) => matched(f, glob, re));
  if (files.length === 0) {
    console.error("no test matches " + JSON.stringify(glob));
    process.exit(2);
  }
  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "bend-zig-local-"));
  const cache = path.join(scratch, "cache");
  const gcache = path.join(scratch, "gcache");
  const call = path.join(scratch, "call.mjs");
  fs.mkdirSync(cache, { recursive: true });
  fs.mkdirSync(gcache, { recursive: true });
  fs.writeFileSync(call, CALL_MJS);
  const results: Result[] = new Array(files.length);
  let next = 0;
  try {
    const workers = Array.from({ length: Math.min(JOBS, files.length) },
      async () => {
        for (;;) {
          const at = next;
          next += 1;
          if (at >= files.length) {
            return;
          }
          results[at] = await judge(files[at], at, scratch, cache, gcache,
            call);
        }
      });
    await Promise.all(workers);
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }

  // Sorted input order, whatever order the workers finished in.
  for (const r of results) {
    console.log(r.verdict.padEnd(9) + " " + r.name + "  " + r.evidence);
  }

  const causes = new Map<string, number>();
  for (const r of results) {
    if (r.verdict !== "PASS") {
      causes.set(r.cause, (causes.get(r.cause) ?? 0) + 1);
    }
  }
  const top = [...causes].sort((a, b) => b[1] - a[1]
    || (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
  if (top.length > 0) {
    console.log("");
    console.log("causes (non-PASS, by count):");
    for (const [cause, count] of top) {
      console.log(String(count).padStart(4) + "  " + cause);
    }
  }

  const counts: Record<Verdict, number> = { PASS: 0, WRONG: 0, TRAP: 0,
    REFUSED: 0, NO_ORACLE: 0, TIMEOUT: 0 };
  for (const r of results) {
    counts[r.verdict] += 1;
  }
  const summary = ["PASS", "WRONG", "TRAP", "REFUSED", "NO_ORACLE"]
    .map((k) => k + " " + String(counts[k as Verdict]));
  if (counts.TIMEOUT > 0) {
    summary.push("TIMEOUT " + String(counts.TIMEOUT));
  }
  console.log("");
  console.log(summary.join("  "));
}

if (import.meta.main) {
  await main();
}
