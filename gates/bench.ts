#!/usr/bin/env bun
// The runtime bench gate: every bench/runtime benchmark, emitted to both
// lanes, built and run, and the two answers compared with each other.
//
// The oracle is the JS lane, run now — never a number copied from a document.
// A bench's expected value lives in its `.bend` header only as a comment, and
// those comments go stale the moment the emitter changes; the JS lane cannot.
// So each bench is emitted to the JS lane and the Zig lane in the same run,
// both are executed, and their values are compared.
//
// The JS lane has two shapes, because a Bend main does. A pure main
// (`def main() -> U32:`) is exported by `-o x.mjs` as the default export's
// `main`, and the wasm host reports the value `main()` returned; the `.mjs`
// file is a module, so it is imported and that export is called. An IO main
// (`def main() -> IO(Unit):`) has no `main` in the `.mjs` default export (a
// module exports only pure defs), so its JS lane is the `.js` program, which
// is the JS backend's own run of main and prints what main printed. Every
// bench at this HEAD is an IO main; the `.mjs` shape stays because a bench
// may change shape and the instrument must not.
//
// usage: bun gates/bench.ts [--only <glob>]... [--jobs N] [--timeout S]
//                           [--list]
//
//   --only <glob>   run only benches matching the glob (dir name, stem, or
//                   path); repeatable and comma-separated. No --only means
//                   every benchmark.
//   --jobs N        benches in flight (default 4, as gates/zig_local.ts).
//   --timeout S     seconds each lane gets for emit + run (default 900, so
//                   bfs at ~550 s fits); a lane that runs past it is TIMEOUT.
//   --list          print the benchmark names and exit.
//
// The five verdicts:
//   PASS       zig value == js value
//   WRONG      both ran, values differ (both are printed)
//   TRAP       the Zig lane failed: the emitter refused, zig build-exe failed,
//              or the module trapped. The evidence is the module's own stderr
//              reason (the host's stderr lane, e.g. ERR_HEAP) or the first
//              compiler/emitter `error:` line.
//   NO_ORACLE  the JS lane itself failed (emitter refused, node exited
//              non-zero, or no `main` export). This is not a Zig failure:
//              tree-bitonic exits 134 on JS, and that must never read as one.
//   TIMEOUT    the lane ran past --timeout. Its own verdict, not a pass and
//              not a failure.
// A bench whose JS lane fails is not run on the Zig lane: with no oracle there
// is nothing to compare, and the Zig lane is the expensive half.
//
// Scratch lives under a fresh /tmp directory and is removed at the end, so no
// emitted file, no zig cache and no `b/ h/ o/ z/` drop lands in the repo.
// Output order is the sorted benchmark list, whatever order the pool finishes
// in, so two runs diff cleanly.

import * as child from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

// Types
// =====

type Verdict = "PASS" | "WRONG" | "TRAP" | "NO_ORACLE" | "TIMEOUT";

type Result = {
  name: string;
  verdict: Verdict;
  detail: string;
  secs: number;
};

type Exec = {
  code: number | null;
  signal: string | null;
  out: string;
  err: string;
  timedOut: boolean;
  failed: string;
};

type Lane = { kind: "ok"; value: string } | { kind: "fail"; why: string }
  | { kind: "timeout"; why: string };

type Opts = {
  only: string[];
  jobs: number;
  timeout: number;
  list: boolean;
};

// Constants
// =========

const ROOT = path.resolve(import.meta.dirname, "..");

const RUNTIME = path.join(ROOT, "bench", "runtime");

const HOST = path.join(ROOT, "tools", "run_zig_wasm.mjs");

const EMITTER = path.join(ROOT, "bend2", "main.ts");

const BUN = process.execPath;

const NODE = "node";

const ZIG = "zig";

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

// A bench's own arguments, if it reads `IO.args`. Every bench at this HEAD
// bakes its knob into the source (`def size() -> Nat: 19n`), so this is empty;
// a bench that grows one gets it on both lanes from here, in the same order.
const ARGS: Record<string, string[]> = {};

// Evidence is one line; a transcript longer than this is cut.
const EVIDENCE_MAX = 120;

// Emit is a Bun parse of one file; a minute is already a hang.
const EMIT_MAX = 60_000;

// The compiler is the expensive step after the runs; ten minutes is a hang.
const BUILD_MAX = 600_000;

// Exec
// ====

// Run one command with its own process group, so a timeout kills the whole
// tree (zig and node spawn children) and not just the leader.
function exec(cmd: string, args: string[], timeout: number,
  cwd: string): Promise<Exec> {
  if (timeout <= 0) {
    return Promise.resolve({ code: null, signal: null, out: "", err: "",
      timedOut: true, failed: "timeout" });
  }
  return new Promise((resolve) => {
    const outs: Buffer[] = [];
    const errs: Buffer[] = [];
    let done = false;
    let bomb: ReturnType<typeof setTimeout> | null = null;
    let kid: child.ChildProcess;
    try {
      kid = child.spawn(cmd, args, { cwd, stdio: ["ignore", "pipe", "pipe"],
        detached: true });
    } catch (e) {
      resolve({ code: null, signal: null, out: "", err: "", timedOut: false,
        failed: String(e) });
      return;
    }
    const finish = (code: number | null, signal: string | null,
      timedOut: boolean, failed: string): void => {
      if (done) {
        return;
      }
      done = true;
      if (bomb !== null) {
        clearTimeout(bomb);
      }
      resolve({ code, signal, out: Buffer.concat(outs).toString(),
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
      finish(null, null, true, "timeout");
    }, Math.max(1, timeout));
    kid.stdout?.on("data", (d: Buffer) => outs.push(d));
    kid.stderr?.on("data", (d: Buffer) => errs.push(d));
    kid.on("error", (e) => finish(null, null, false, String(e)));
    kid.on("close", (code, signal) => finish(code, signal, false, ""));
  });
}

// Text
// ====

function tidy(text: string): string {
  return text.replace(/[ \t]+$/gm, "").trim();
}

// One line for the report: a bare token stays bare (a value, ERR_HEAP), and
// anything with spaces or quotes is JSON-quoted so a reason cannot break the
// columns.
function show(text: string): string {
  const one = text.length <= EVIDENCE_MAX ? text
    : text.slice(0, EVIDENCE_MAX - 3) + "...";
  return /^[A-Za-z0-9_.:=+-]+$/.test(one) ? one : JSON.stringify(one);
}

// How a run ended when it did not exit 0: its own last words, else the way
// node died (a killed process has a signal and no exit code).
function died(got: Exec): string {
  const said = first_line(got.err) || first_line(got.out);
  if (said !== "") {
    return said;
  }
  return got.code !== null ? "node exited " + String(got.code)
    : "node died on " + (got.signal ?? "a signal");
}

function first_line(text: string): string {
  return text.split("\n").map((l) => l.trim()).find((l) => l !== "") ?? "";
}

function last_line(text: string): string {
  const lines = text.split("\n").map((l) => l.trim()).filter((l) => l !== "");
  return lines[lines.length - 1] ?? "";
}

// The scratch path is removed so two runs print the same evidence.
function strip_dir(text: string, dir: string): string {
  return text.split(dir + path.sep).join("");
}

// The emitter's own name for the refusal, or its first line if it crashed.
function emitter_reason(got: Exec, dir: string): string {
  const named = got.err.split("\n").map((l) => l.trim())
    .find((l) => l.startsWith("Error:"));
  if (named !== undefined) {
    return strip_dir(named, dir);
  }
  const why = first_line(got.err) || first_line(got.out)
    || "the emitter wrote no file";
  return strip_dir(why, dir);
}

// zig build-exe can exit 0 after printing `error:`, so its output is the
// signal, not the status alone.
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

// The module's own reason for a trap: the host's stderr lane carries what the
// program printed through io_print_err (e.g. ERR_HEAP), and its trap line
// carries the wasm trap text. The stderr lane is the more specific one.
function module_reason(err: string): string {
  const lane = /^run_zig_wasm: stderr lane: (.*)$/m.exec(err);
  if (lane !== null) {
    try {
      const text = tidy(JSON.parse(lane[1]));
      if (text !== "") {
        return text;
      }
    } catch {}
  }
  const trap = /^run_zig_wasm: main trapped: (.*)$/m.exec(err);
  if (trap !== null) {
    return trap[1];
  }
  const usage = /^run_zig_wasm: (.*)$/m.exec(err);
  if (usage !== null) {
    return usage[1];
  }
  return first_line(err) || last_line(err) || "the module trapped";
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

// A pure main returns a value, so `-o x.mjs` exports it as default.main and
// the wasm host reports `main() -> N`; an IO main has no such export and its
// `.js` program prints the value instead.
function main_is_pure(src: string): boolean {
  const lines = src.split("\n");
  for (let i = 0; i < lines.length; i += 1) {
    const def = /^def main\(\)\s*(?:->\s*(.+?))?\s*:\s*$/.exec(lines[i]);
    if (def !== null) {
      const type = def[1] ?? "";
      return type !== "" && !/\bIO\b/.test(type);
    }
    if (/^law main:\s*$/.test(lines[i])) {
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

// Lanes
// =====

// Emit `file` to `out`. The emitter writes no file on refusal, so both the
// status and the file are checked.
async function emit(file: string, out: string, timeout: number,
  dir: string): Promise<{ kind: "ok" } | { kind: "fail"; why: string }
  | { kind: "timeout" }> {
  const got = await exec(BUN, [EMITTER, file, "-o", out], timeout, ROOT);
  if (got.timedOut) {
    return { kind: "timeout" };
  }
  if (got.code !== 0 || !fs.existsSync(out)) {
    return { kind: "fail", why: emitter_reason(got, dir) };
  }
  return { kind: "ok" };
}

// The JS lane: the `.mjs` default export's main for a pure main, the `.js`
// program (which prints through main_pure) for an IO main.
async function js_lane(file: string, src: string, dir: string, end: number,
  call: string, args: string[]): Promise<Lane> {
  const pure = main_is_pure(src);
  if (pure) {
    const out = path.join(dir, "x.mjs");
    const got = await emit(file, out, Math.min(EMIT_MAX, end - Date.now()),
      dir);
    if (got.kind === "timeout") {
      return { kind: "timeout", why: "JS emit" };
    }
    if (got.kind === "fail") {
      return { kind: "fail", why: got.why };
    }
    const run = await exec(NODE, [call, out], end - Date.now(), dir);
    if (run.timedOut) {
      return { kind: "timeout", why: "JS run" };
    }
    if (run.failed !== "") {
      return { kind: "fail", why: run.failed };
    }
    if (run.code !== 0) {
      return { kind: "fail", why: died(run) };
    }
    return { kind: "ok", value: run.out.trim() };
  }

  const out = path.join(dir, "x.js");
  const got = await emit(file, out, Math.min(EMIT_MAX, end - Date.now()), dir);
  if (got.kind === "timeout") {
    return { kind: "timeout", why: "JS emit" };
  }
  if (got.kind === "fail") {
    return { kind: "fail", why: got.why };
  }
  const run = await exec(NODE, [out, ...args], end - Date.now(), dir);
  if (run.timedOut) {
    return { kind: "timeout", why: "JS run" };
  }
  if (run.failed !== "") {
    return { kind: "fail", why: run.failed };
  }
  if (run.code !== 0) {
    // tree-bitonic is the case that matters: exit 134 (SIGABRT) on JS is the
    // JS lane's own failure, and the verdict is NO_ORACLE, never TRAP.
    return { kind: "fail", why: strip_dir(died(run), dir) };
  }
  return { kind: "ok", value: tidy(run.out) };
}

// The Zig lane: emit, build for wasm32-freestanding, run under the host.
async function zig_lane(file: string, src: string, dir: string, end: number,
  caches: { cache: string; gcache: string }, args: string[]): Promise<Lane> {
  const zig = path.join(dir, "x.zig");
  const wasm = path.join(dir, "x.wasm");
  const got = await emit(file, zig, Math.min(EMIT_MAX, end - Date.now()), dir);
  if (got.kind === "timeout") {
    return { kind: "timeout", why: "Zig emit" };
  }
  if (got.kind === "fail") {
    return { kind: "fail", why: got.why };
  }

  // cwd is the bench's own scratch dir, and both caches are under /tmp, so
  // zig's `b/ h/ o/ z/` drops (if any) land in scratch and are removed with
  // it. The output is grepped for `error:` because build-exe can exit 0 after
  // printing one.
  const build = await exec(ZIG, ["build-exe", zig,
    "-target", "wasm32-freestanding", "-fno-entry", "--export=main",
    "-OReleaseSmall", "-femit-bin=" + wasm, "--cache-dir", caches.cache,
    "--global-cache-dir", caches.gcache],
  Math.min(BUILD_MAX, end - Date.now()), dir);
  for (const drop of ["b", "h", "o", "z"]) {
    fs.rmSync(path.join(dir, drop), { recursive: true, force: true });
  }
  if (build.timedOut) {
    return { kind: "timeout", why: "zig build-exe" };
  }
  const text = build.out + "\n" + build.err;
  const error = compiler_error(text, dir);
  if (error !== null || build.code !== 0 || !fs.existsSync(wasm)) {
    return { kind: "fail",
      why: error ?? (strip_dir(last_line(text), dir) || build.failed
        || "zig build-exe wrote no .wasm") };
  }

  // `--` separates the host's own flags from the program's `IO.args`.
  const run = await exec(NODE, [HOST, wasm, ...(args.length > 0 ? ["--",
    ...args] : [])], end - Date.now(), dir);
  if (run.timedOut) {
    return { kind: "timeout", why: "Zig run" };
  }
  if (run.failed !== "") {
    return { kind: "fail", why: run.failed };
  }
  // Exit 2 is the host's own trap/instantiation status; the message is the
  // reason. A module that returns normally never exits 2.
  if (run.code === 2 || /main trapped/.test(run.err)
    || /instantiate failed/.test(run.err)) {
    return { kind: "fail", why: strip_dir(module_reason(run.err), dir) };
  }
  if (run.code !== 0) {
    return { kind: "fail", why: strip_dir(died(run), dir) };
  }

  if (main_is_pure(src)) {
    const value = wasm_value(run.err);
    if (value === null) {
      return { kind: "fail", why: "the wasm host reported no main() value" };
    }
    return { kind: "ok", value };
  }
  return { kind: "ok", value: tidy(run.out) };
}

// Judge
// =====

async function judge(file: string, index: number, scratch: string,
  caches: { cache: string; gcache: string }, call: string,
  timeout: number): Promise<Result> {
  const name = path.basename(path.dirname(file));
  const started = Date.now();
  const dir = path.join(scratch, String(index).padStart(2, "0") + "-" + name);
  fs.mkdirSync(dir, { recursive: true });
  const secs = (): number => Math.round((Date.now() - started) / 1000);
  try {
    const src = fs.readFileSync(file, "utf8");

    // The oracle first: no JS value means no verdict to give, and the Zig
    // lane is the expensive half.
    const js = await js_lane(file, src, dir, started + timeout * 1000, call,
      ARGS[name] ?? []);
    if (js.kind === "timeout") {
      return { name, verdict: "TIMEOUT", secs: secs(),
        detail: "JS " + js.why + " exceeded " + String(timeout) + " s" };
    }
    if (js.kind === "fail") {
      return { name, verdict: "NO_ORACLE", secs: secs(),
        detail: "js failed: " + show(js.why) };
    }

    const zig = await zig_lane(file, src, dir, Date.now() + timeout * 1000,
      caches, ARGS[name] ?? []);
    if (zig.kind === "timeout") {
      return { name, verdict: "TIMEOUT", secs: secs(),
        detail: "Zig " + zig.why + " exceeded " + String(timeout) + " s" };
    }
    if (zig.kind === "fail") {
      return { name, verdict: "TRAP", secs: secs(),
        detail: show(zig.why) };
    }
    if (zig.value !== js.value) {
      return { name, verdict: "WRONG", secs: secs(),
        detail: "zig=" + show(zig.value) + " js=" + show(js.value) };
    }
    return { name, verdict: "PASS", secs: secs(),
      detail: show(zig.value) };
  } catch (e) {
    return { name, verdict: "NO_ORACLE", secs: secs(),
      detail: "gate error: " + show(strip_dir(String(e), dir)) };
  }
}

// Args
// ====

function usage(): void {
  console.log("usage: bun gates/bench.ts [--only <glob>]... [--jobs N]"
    + " [--timeout S] [--list]");
}

function opts(): Opts {
  const got: Opts = { only: [], jobs: 4, timeout: 900, list: false };
  const argv = process.argv.slice(2);
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    const value = (): string => {
      i += 1;
      if (i >= argv.length) {
        console.error(arg + " needs a value");
        process.exit(2);
      }
      return argv[i];
    };
    if (arg === "--only") {
      got.only.push(...value().split(",").map((s) => s.trim())
        .filter((s) => s !== ""));
    } else if (arg.startsWith("--only=")) {
      got.only.push(...arg.slice("--only=".length).split(",")
        .map((s) => s.trim()).filter((s) => s !== ""));
    } else if (arg === "--jobs") {
      got.jobs = Math.max(1, Math.floor(Number(value())));
    } else if (arg === "--timeout") {
      got.timeout = Math.max(1, Math.floor(Number(value())));
    } else if (arg === "--list") {
      got.list = true;
    } else if (arg === "--help" || arg === "-h") {
      usage();
      process.exit(0);
    } else {
      console.error("unknown argument " + JSON.stringify(arg));
      usage();
      process.exit(2);
    }
  }
  if (!Number.isFinite(got.jobs) || !Number.isFinite(got.timeout)) {
    console.error("--jobs and --timeout take a number");
    process.exit(2);
  }
  return got;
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

// A bench matches on its directory name, its path under bench/runtime, or a
// path relative to the repo.
function matched(name: string, glob: string): boolean {
  const re = glob_re(glob);
  return re.test(name) || re.test("bench/runtime/" + name + "/main.bend")
    || re.test(name + "/main.bend");
}

// Benches
// =======

// One directory per benchmark; `_pin_` is not a benchmark (it holds the pinned
// numbers gates/perf.ts writes) and a directory with no main.bend is not one
// either. Sorted, so the report order never depends on the filesystem.
function benches(only: string[]): string[] {
  const all = fs.readdirSync(RUNTIME, { withFileTypes: true })
    .filter((e) => e.isDirectory() && !e.name.startsWith("_"))
    .map((e) => e.name)
    .filter((n) => fs.existsSync(path.join(RUNTIME, n, "main.bend")))
    .sort();
  if (only.length === 0) {
    return all;
  }
  const picked = all.filter((n) => only.some((g) => matched(n, g)));
  if (picked.length === 0) {
    console.error("no benchmark matches " + JSON.stringify(only.join(",")));
    process.exit(2);
  }
  return picked;
}

// Main
// ====

async function main(): Promise<void> {
  const got = opts();
  const names = benches(got.only);
  if (got.list) {
    for (const name of names) {
      console.log(name);
    }
    return;
  }

  const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "bend-bench-gate-"));
  const caches = { cache: path.join(scratch, "zc"),
    gcache: path.join(scratch, "zgc") };
  const call = path.join(scratch, "call.mjs");
  fs.mkdirSync(caches.cache, { recursive: true });
  fs.mkdirSync(caches.gcache, { recursive: true });
  fs.writeFileSync(call, CALL_MJS);

  const results: Result[] = new Array(names.length);
  let next = 0;
  try {
    const workers = Array.from({ length: Math.min(got.jobs, names.length) },
      async () => {
        for (;;) {
          const at = next;
          next += 1;
          if (at >= names.length) {
            return;
          }
          const name = names[at];
          results[at] = await judge(
            path.join(RUNTIME, name, "main.bend"), at, scratch, caches, call,
            got.timeout);
        }
      });
    await Promise.all(workers);
  } finally {
    fs.rmSync(scratch, { recursive: true, force: true });
  }

  // Sorted input order, whatever order the pool finished in.
  const namew = Math.max(...results.map((r) => r.name.length));
  const detailw = Math.max(13, ...results.map((r) => r.detail.length));
  for (const r of results) {
    const eq = r.verdict === "PASS" ? "= JS" : "";
    const secs = r.secs >= 1 ? "  " + String(r.secs).padStart(3) + " s" : "";
    console.log(r.name.padStart(namew) + "  " + r.detail.padEnd(detailw) + " "
      + eq.padEnd(5) + r.verdict + secs);
  }

  const counts: Record<Verdict, number> = { PASS: 0, WRONG: 0, TRAP: 0,
    NO_ORACLE: 0, TIMEOUT: 0 };
  for (const r of results) {
    counts[r.verdict] += 1;
  }
  console.log("");
  console.log(["PASS", "WRONG", "TRAP", "NO_ORACLE", "TIMEOUT"]
    .map((k) => k + " " + String(counts[k as Verdict])).join("  "));
  const bad = counts.WRONG + counts.TRAP + counts.NO_ORACLE + counts.TIMEOUT;
  process.exitCode = bad === 0 ? 0 : 1;
}

if (import.meta.main) {
  await main();
}
