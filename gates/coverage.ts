#!/usr/bin/env bun
// gates/coverage.ts — the Zig printer's gap against the C and JS printers, as
// three counts, three lists, and the gate's test counts attached to each gap.
//
// "How far along is the Zig target" was judgement for fifty PRs, and that
// judgement invented a Phase 7 track because parity had never been stated.
// The surface is readable off the other two printers. This instrument PROBES
// the emitter: for every construct it writes a minimal program that uses the
// construct, hands it to `bend2/comp.ts` in this process, and records whether
// the emit refused and with what message. The gap set is a CONSEQUENCE of
// those probes, so a PR that removes a refusal closes the gap with no edit
// here. Nothing written in this file decides a verdict; the prose explains
// what the probes found, and is never compared against anything.
//
//   intrinsics  the OPERATIONS table. For every key: has C? has JS? has ZIG?
//               Availability is field PRESENCE, not truthiness: `C: null` is
//               present (the Array.* op table), so `C && JS && !ZIG` is a gap.
//               A key whose OTHER lane has no field is not a gap: that lane
//               runs Base's def, so the key is classified, not counted. Every
//               key the table says has no Zig text is then PROBED: the gate
//               emits a witness program that uses it and records the refusal.
//   constructs  one minimal program per Term kind (Var, Ref, App, Ctr, Let,
//               Lam, Mat, Efq), emitted here. A refused emit is a gap, named
//               with the emitter's own message.
//   effects     ZIG_EFF against the effect names the book declares (a def with
//               an `import` in base.bend). done / named refusal / absent. The
//               shape of a named refusal is itself probed: one tier-2 effect is
//               emitted and the emitter's message is what classifies the rest.
//
// The fourth list is the priority: the counts in `gates/zig_local.ts`'s
// `causes (non-PASS, by count)` block, attached to the gap each cause names.
// The gate is run (or its transcript is handed over with `--causes <file>`),
// never edited. A gap no test names stays on the list with count 0.
//
// usage: bun gates/coverage.ts [--causes <file>]
//
// Determinism: every list is sorted (count desc, then code-unit order), no
// timestamps and no absolute paths are printed, and the probe scratch is its
// own (/tmp). Two runs on one tree print the same bytes.

import * as child from "node:child_process";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";

import * as Bend from "../bend2/bend.ts";
import * as Comp from "../bend2/comp.ts";

// Types
// =====

type Intr = { C?: unknown; JS?: unknown; ZIG?: unknown };

// What the emitter did with a probe program. `refuse` is the emitter naming
// what it cannot do; `crash` is anything else, which is a broken probe and is
// never turned into a verdict.
type Outcome = "emit" | "refuse" | "check" | "crash" | "missing";

type Probe = { outcome: Outcome; message: string };

type ConRow = {
  kind: string;
  label: string;
  probe: Probe;
  verdict: "covered" | "gap" | "probe-failed";
  why: string;
};

type IntrClass = "covered" | "gap" | "c-only" | "js-only" | "zig-only";

type IntrRow = {
  key: string;
  C: boolean;
  JS: boolean;
  ZIG: boolean;
  cls: IntrClass;
  base: boolean;
  probe: Probe | null;
};

type EffRow = {
  name: string;
  cls: "done" | "named" | "absent";
  why: string;
};

type Cause = { count: number; text: string };

type Where = {
  section: "intrinsics" | "constructs" | "effects" | "other";
  name: string;
};

type Slot = { section: string; name: string; count: number; note: string };

// Constants
// =========

const ROOT = path.resolve(import.meta.dirname, "..");

const COMP = path.join(ROOT, "bend2", "comp.ts");

const BASE = path.join(ROOT, "bend2", "base.bend");

const GATE = path.join(ROOT, "gates", "zig_local.ts");

const RUN = path.join(ROOT, "tests", "run");

const REG = path.join(ROOT, "tests", "reg");

// The gate is 48 s on this machine; the cap is only here so a hung pool cannot
// hold the instrument forever.
const GATE_TIMEOUT = 15 * 60 * 1000;

// The probes run in this process, so each one is a check plus an emit: a few
// milliseconds. The cap is here so a probe that loops cannot hold the gate.
const PROBE_TIMEOUT_MS = 20_000;

// The construct probes. Each is the cheapest program that reaches the kind:
// a bound parameter (Var), a def (Ref), a call (App), a constructor argument
// (Ctr), a let (Let), an annotated lambda (Lam), an expression-position match
// (Mat, the case that motivated probing: `tests/run/inline_applied_fun.bend`
// applies an annotated lambda-match where it stands), and an empty match in a
// def whose domain is an empty type (Efq).
const CONSTRUCTS: { kind: string; label?: string; src?: string; file?: string;
  why: string }[] = [
  { kind: "Var",
    src: "import Base\n\ndef id(x: U32) -> U32:\n  x\n\ndef main() -> U32:\n  id(1)\n",
    why: "a bound name: FL.names first, then the key" },
  { kind: "Ref",
    src: "import Base\n\ndef one() -> U32:\n  1\n\ndef main() -> U32:\n  one()\n",
    why: "zig_call: a def, an intrinsic, or an effect" },
  { kind: "App",
    src: "import Base\n\ndef main() -> U32:\n  U32.add(1, 2)\n",
    why: "the spine goes to zig_call; a partial application eta-expands through"
      + " call_eta into zig_lam, exactly as the JS lane does. Whether the"
      + " refusal still exists for spines call_eta cannot expand is what the"
      + " probe reports, not what this sentence says" },
  { kind: "Ctr",
    src: "import Base\n\ntype P is Data:\n  MkP{x: U32}\n\ndef get(p: P) -> U32:\n"
      + "  match p:\n    case MkP{x}:\n      x\n\ndef main() -> U32:\n"
      + "  get(MkP{3})\n",
    why: "zig_ctrn with the book's tags; a computed `Nat` constructor is a"
      + " sub-case the probe of this kind does not reach" },
  { kind: "Let",
    src: "import Base\n\ndef main() -> U32:\n  x = {1 : U32}\n  x\n",
    why: "a `blk:` block, one const per live binder, with the retains zig_dup"
      + " counts" },
  { kind: "Lam",
    src: "import Base\n\ndef main() -> U32:\n"
      + "  f = {(x => U32.add(x, 1)) : (U32) -> U32}\n  f(2)\n",
    why: "zig_lam -> zig_clo_env, the same closure the JS lane builds" },
  { kind: "Mat", label: "Mat (expression position)",
    file: path.join(RUN, "inline_applied_fun.bend"),
    why: "js_expr builds a closure (run_clo) and js_match emits the match; a"
      + " TAIL match is handled by zig_func/zig_match, so this probe is the"
      + " expression-position half only, taken from the test that uses it" },
  { kind: "Efq",
    src: "import Base\n\ntype Void is Data:\n\ndef absurd() -> (Void) -> U32:\n"
      + "  \\{}\n\ndef main() -> ((Void) -> U32):\n  absurd\n",
    why: "\\{} is a fail-stop: the JS lane emits a closure that throws"
      + " `bend: runtime fail-stop`, so neither lane computes a value. The"
      + " probe records whether the emit of an empty match refuses" },
];

// The one tier-2 effect probed to learn the SHAPE of a named refusal: the
// message is read off the emitter, and the name is stripped to get the suffix
// every other absent effect shares. No refusal text is written here.
const TIER2_EFFECT = "IO.sleep";

const TIER2_PROBE = "import Base\n\ndef main() -> IO(Unit):\n  IO.sleep(1)\n";

// Small
// =====

const cmp = (a: string, b: string): number => a < b ? -1 : a > b ? 1 : 0;

function between(src: string, from: string, to: string): string {
  const a = src.indexOf(from);
  if (a < 0) {
    throw new Error("coverage: comp.ts no longer contains " + JSON.stringify(from));
  }
  const b = src.indexOf(to, a + from.length);
  if (b < 0) {
    throw new Error("coverage: " + JSON.stringify(from) + " is no longer followed by "
      + JSON.stringify(to));
  }
  return src.slice(a, b);
}

function eval_ts(body: string): unknown {
  const js = new Bun.Transpiler({ loader: "ts" }).transformSync(body);
  return new Function(js)();
}

function plural(n: number, one: string, many = one + "s"): string {
  return String(n) + " " + (n === 1 ? one : many);
}

// Probes
// ======

const PROBE_DIR = fs.mkdtempSync(path.join(os.tmpdir(), "coverage-probe-"));

function probe_err(e: unknown): string {
  const any = e as { $?: string };
  if (any !== null && typeof any === "object" && any.$ === "Err") {
    return Bend.err_show(e as Bend.Err);
  }
  return e instanceof Error ? e.message : String(e);
}

// A named refusal is the emitter's own sentence; anything else thrown out of
// `zig_lib` is a crash, which is a broken probe, never a verdict.
function named_refusal(message: string): boolean {
  return /^the zig target does not handle .+ yet$/.test(message)
    || /^.+ needs the native \(cpu\) tier$/.test(message);
}

// probe writes the program to the probe scratch, checks it, and emits it with
// the Zig target in this process. The book is built exactly as the CLI builds
// it (Base loaded, holes rejected); only the emit is observed.
async function probe(name: string, src: string): Promise<Probe> {
  const file = path.join(PROBE_DIR, name + ".bend");
  try {
    fs.writeFileSync(file, src);
  } catch (e) {
    return { outcome: "missing", message: probe_err(e) };
  }
  const book = Bend.book_nil();
  const seen = new Map<string, string | null>();
  try {
    await Bend.book_load(book, file, "", seen);
    Bend.book_valid(book, 0);
  } catch (e) {
    return { outcome: "check", message: probe_err(e) };
  }
  try {
    Comp.zig_lib(book);
    return { outcome: "emit", message: "" };
  } catch (e) {
    const message = probe_err(e);
    return { outcome: named_refusal(message) ? "refuse" : "crash", message };
  }
}

// probe_file probes an existing program instead of a written one (the Mat
// case: the test that uses the construct is the probe).
async function probe_file(name: string, file: string): Promise<Probe> {
  let src: string;
  try {
    src = fs.readFileSync(file, "utf8");
  } catch (e) {
    return { outcome: "missing", message: path.basename(file) + " is not there" };
  }
  return probe(name, src);
}

async function construct_rows(): Promise<ConRow[]> {
  const out: ConRow[] = [];
  for (const c of CONSTRUCTS) {
    const got = c.src !== undefined ? await probe(c.kind, c.src)
      : await probe_file(c.kind, c.file as string);
    const verdict: ConRow["verdict"] = got.outcome === "emit" ? "covered"
      : got.outcome === "refuse" ? "gap" : "probe-failed";
    out.push({ kind: c.kind, label: c.label ?? c.kind, probe: got,
      verdict, why: c.why });
  }
  return out;
}

// Intrinsics
// ==========

// The table is built by spreads, `tpl_ops` and several `Object.assign` passes,
// so it is READ as the source it is: the CMPS..Optimized slice, plus the
// `tpl_ops` helper it calls, evaluated on its own. No compiler, no book, no
// emitter runs; only the table expressions do.
function operations(src: string): Record<string, Intr> {
  const tpl = between(src, "function tpl_ops(", "// Tele\n// ====");
  const table = between(src, "const CMPS", "// Optimized\n// ---------");
  const ops = eval_ts(tpl + "\n" + table + "\nreturn OPERATIONS;\n") as
    Record<string, Intr>;
  if (Object.keys(ops).length < 50) {
    throw new Error("coverage: the OPERATIONS slice read only "
      + plural(Object.keys(ops).length, "key") + "; the source moved");
  }
  return ops;
}

function has_base(base: string, key: string): boolean {
  const esc = key.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp("^def\\s+" + esc + "\\s*\\(", "m").test(base);
}

// A witness is an existing program that names the key. Probing it is the
// cheapest way to reach the emitter for a key with no minimal program of its
// own: the test is already checked, so a refusal it produces is the emitter's
// answer for that key, not a quotation.
function witness(key: string): string | null {
  for (const dir of [RUN, REG]) {
    let names: string[];
    try {
      names = fs.readdirSync(dir).filter((n) => n.endsWith(".bend")).sort(cmp);
    } catch {
      continue;
    }
    for (const n of names) {
      const file = path.join(dir, n);
      if (fs.readFileSync(file, "utf8").includes(key)) {
        return file;
      }
    }
  }
  return null;
}

// intrinsics classifies the table, then probes every key the table says has no
// Zig text (those are the only keys where the emitter can refuse). The probe
// decides whether the key is a gap; the table decides only whether the key is
// on the C/JS surface at all.
async function intrinsics(ops: Record<string, Intr>,
  base: string): Promise<IntrRow[]> {
  const rows: IntrRow[] = Object.keys(ops).sort(cmp).map((key) => {
    const it = ops[key];
    // PRESENCE, not truthiness: `C: null` is a field, so the key exists on the
    // C lane with no inline template of its own (the Array.* op table).
    const C = it.C !== undefined;
    const JS = it.JS !== undefined;
    const ZIG = it.ZIG !== undefined;
    const cls: IntrClass = !C && !JS ? "zig-only"
      : ZIG ? "covered"
      : C && JS ? "gap"
      : C ? "c-only" : "js-only";
    return { key, C, JS, ZIG, cls, base: has_base(base, key), probe: null };
  });
  for (const r of rows) {
    if (r.ZIG) {
      continue;
    }
    const file = witness(r.key);
    r.probe = file === null
      ? { outcome: "missing", message: "no witness program names it" }
      : await probe_file("intr-" + r.key, file);
    // The probe is the verdict: a key the table calls a gap but whose emit
    // succeeds is not a gap any more, and a one-lane key whose emit succeeds is
    // covered by this measurement.
    if (r.probe.outcome === "emit") {
      r.cls = "covered";
    } else if (r.probe.outcome === "refuse") {
      r.cls = r.cls === "gap" ? "gap" : r.cls;
    }
  }
  return rows;
}

// Effects
// =======

function zig_eff(src: string): Record<string, string> {
  const body = between(src, "const ZIG_EFF", "// Everything else in `bend2/effs/`");
  return eval_ts(body + "\nreturn ZIG_EFF;\n") as Record<string, string>;
}

// The book's effect surface: every def in base.bend that carries an `import`.
// That is the set the C and JS lanes expose as effects, and the set the Zig
// lane must answer for one name at a time.
function book_effects(base: string): string[] {
  const out = new Set<string>();
  let cur: string | null = null;
  for (const line of base.split("\n")) {
    const def = /^def\s+([A-Za-z0-9_.'~+-]+)\s*\(/.exec(line);
    if (def) {
      cur = def[1];
      continue;
    }
    if (cur !== null && /^\s+import\s+"/.test(line)) {
      out.add(cur);
    }
  }
  return [...out].sort(cmp);
}

// The named-refusal suffix, read off the emitter: probe one tier-2 effect and
// strip its name from the message. An absent effect is then refused by name iff
// that suffix is not empty — a fact about the emitter, not a sentence here.
async function tier2_suffix(): Promise<{ suffix: string; probe: Probe }> {
  const got = await probe("tier2", TIER2_PROBE);
  if (got.outcome !== "refuse") {
    return { suffix: "", probe: got };
  }
  const at = got.message.indexOf(TIER2_EFFECT);
  if (at < 0) {
    return { suffix: "", probe: got };
  }
  return { suffix: got.message.slice(at + TIER2_EFFECT.length), probe: got };
}

function effects(src: string, base: string, suffix: string,
  stale: string[]): EffRow[] {
  const book = book_effects(base);
  const eff = zig_eff(src);
  const thunks = new Set<string>();
  for (const m of src.matchAll(/^fn\s+([A-Za-z0-9_]+)\(/gm)) {
    thunks.add(m[1]);
  }
  return book.map((name) => {
    const thunk = eff[name];
    if (thunk !== undefined && thunks.has(thunk)) {
      return { name, cls: "done", why: "ZIG_EFF -> " + thunk };
    }
    if (thunk !== undefined) {
      stale.push("ZIG_EFF maps " + name + " to " + thunk + ", which the prelude"
        + " does not define");
      return { name, cls: "absent", why: "ZIG_EFF names a thunk that is not there" };
    }
    if (suffix !== "") {
      return { name, cls: "named", why: name.startsWith("Window.")
        ? "deferred by design (window_*), refused by name"
        : "refused by name" + suffix };
    }
    return { name, cls: "absent", why: "no ZIG_EFF entry and the emitter does"
      + " not name a refusal" };
  });
}

// Causes
// ======

function parse_causes(text: string): Cause[] {
  const lines = text.split("\n");
  const at = lines.findIndex((l) => l.trim() === "causes (non-PASS, by count):");
  if (at < 0) {
    return [];
  }
  const out: Cause[] = [];
  for (let i = at + 1; i < lines.length; i++) {
    if (lines[i].trim() === "") {
      break;
    }
    const m = /^\s*(\d+)\s{2,}(.*\S)\s*$/.exec(lines[i]);
    if (!m) {
      break;
    }
    out.push({ count: Number(m[1]), text: m[2] });
  }
  return out;
}

function gate_summary(text: string): string | null {
  const lines = text.split("\n").map((l) => l.trim()).filter((l) => l !== "");
  for (let i = lines.length - 1; i >= 0; i--) {
    if (/^PASS \d+/.test(lines[i])) {
      return lines[i];
    }
  }
  return null;
}

// The cause text names its gap: the intrinsic by key, the construct by the
// message the emitter gave that construct's probe, the effect by name.
// Everything else is reported as unattributed, so the counts always add up to
// the gate's non-PASS total.
function attribute(text: string, cons: ConRow[]): Where {
  let m = /^the zig target does not handle the intrinsic (.+) yet$/.exec(text);
  if (m) {
    return { section: "intrinsics", name: m[1] };
  }
  for (const r of cons) {
    if (r.probe.outcome === "refuse" && r.probe.message === text) {
      return { section: "constructs", name: r.label };
    }
  }
  m = /^(.+) needs the native \(cpu\) tier$/.exec(text);
  if (m) {
    return { section: "effects", name: m[1] };
  }
  m = /^the zig target does not handle (.+) yet$/.exec(text);
  if (m) {
    return { section: "constructs", name: m[1] };
  }
  return { section: "other", name: text };
}

// Run
// ===

function run_gate(): { text: string | null; how: string } {
  process.stderr.write("coverage: running bun gates/zig_local.ts (about 48 s)...\n");
  const run = child.spawnSync(process.execPath, [GATE], {
    cwd: ROOT,
    encoding: "utf8",
    timeout: GATE_TIMEOUT,
    maxBuffer: 64 * 1024 * 1024,
  });
  if (run.error !== undefined) {
    process.stderr.write("coverage: the gate did not finish: " + run.error.message
      + "\n");
    return { text: null, how: "not run" };
  }
  if (run.status !== 0) {
    process.stderr.write("coverage: the gate exited " + String(run.status)
      + "; its counts are still read\n");
  }
  return { text: run.stdout, how: "live run of bun gates/zig_local.ts" };
}

function tree(): string {
  try {
    const run = child.spawnSync("git", ["rev-parse", "--short", "HEAD"], {
      cwd: ROOT, encoding: "utf8",
    });
    const sha = (run.stdout ?? "").trim();
    return sha === "" ? "unknown" : sha;
  } catch {
    return "unknown";
  }
}

// Render
// ======

async function main(): Promise<void> {
  const started = Date.now();
  const src = fs.readFileSync(COMP, "utf8");
  const base = fs.readFileSync(BASE, "utf8");

  const args = process.argv.slice(2);
  const at = args.indexOf("--causes");
  let transcript: string | null = null;
  let how: string;
  if (at >= 0) {
    const file = args[at + 1];
    if (file === undefined) {
      throw new Error("coverage: --causes needs a file");
    }
    transcript = fs.readFileSync(file, "utf8");
    how = "causes read from " + path.basename(file);
  } else {
    const run = run_gate();
    transcript = run.text;
    how = run.how;
  }

  const probe_start = Date.now();
  const stale: string[] = [];
  const ops = operations(src);
  const intrs = await intrinsics(ops, base);
  const CON = await construct_rows();
  const t2 = await tier2_suffix();
  const effs = effects(src, base, t2.suffix, stale);
  const probe_ms = Date.now() - probe_start;

  const probe_failures: string[] = [];
  for (const r of CON) {
    if (r.verdict === "probe-failed") {
      probe_failures.push("the " + r.kind + " probe did not reach the emitter ("
        + r.probe.outcome + "): " + r.probe.message.split("\n")[0]);
    }
  }
  if (t2.probe.outcome !== "refuse" && t2.probe.outcome !== "emit") {
    probe_failures.push("the tier-2 effect probe did not reach the emitter ("
      + t2.probe.outcome + "): " + t2.probe.message.split("\n")[0]);
  }
  for (const r of intrs) {
    if (r.probe !== null && (r.probe.outcome === "check"
      || r.probe.outcome === "crash")) {
      probe_failures.push("the intrinsic " + r.key + " probe did not reach the"
        + " emitter (" + r.probe.outcome + "): "
        + r.probe.message.split("\n")[0]);
    }
  }

  const Y = intrs.filter((r) => r.C || r.JS);
  const X = Y.filter((r) => r.ZIG);
  const intr_gaps = intrs.filter((r) => r.cls === "gap");
  const intr_one = intrs.filter((r) => r.cls === "c-only" || r.cls === "js-only");
  const zigonly = intrs.filter((r) => r.cls === "zig-only");

  const con_Y = CON.length;
  const con_gaps = CON.filter((r) => r.verdict === "gap");
  // A construct whose probe reached the emitter and was not refused is
  // covered: this is the probe's answer, not a classification written here.
  const con_X = CON.filter((r) => r.verdict === "covered").length;
  const con_label = (r: ConRow): string => r.label;

  const eff_Y = effs.length;
  const eff_X = effs.filter((r) => r.cls === "done").length;
  const eff_gaps = effs.filter((r) => r.cls === "absent");

  const causes = transcript === null ? [] : parse_causes(transcript);
  const counts = new Map<string, number>();
  const other: Cause[] = [];
  for (const c of causes) {
    const w = attribute(c.text, CON);
    if (w.section === "other") {
      other.push(c);
      continue;
    }
    const id = w.section + "\u0000" + w.name;
    counts.set(id, (counts.get(id) ?? 0) + c.count);
  }
  const count_of = (section: string, name: string): number =>
    counts.get(section + "\u0000" + name) ?? 0;

  const lines: string[] = [];
  const push = (s = ""): void => { void lines.push(s); };

  push("gates/coverage.ts — the Zig printer measured against the C and JS printers");
  push("tree " + tree() + " (bend2/comp.ts)   " + how
    + (transcript === null ? "   (counts are 0)" : ""));
  const summary = transcript === null ? null : gate_summary(transcript);
  if (summary !== null) {
    const non_pass = causes.reduce((n, c) => n + c.count, 0);
    push("gate " + summary + "   causes " + String(non_pass));
  }
  push("probes " + plural(CON.length + intrs.filter((r) => r.probe !== null).length
    + 1, "program") + " emitted in process in "
    + String(probe_ms) + " ms; every verdict below is one of them");
  push();

  const gap_list = (xs: string[]): string => xs.length === 0
    ? "(none)" : xs.join(", ");
  push("intrinsics  " + String(X.length).padStart(3) + " / " + String(Y.length)
    + " covered     gaps: " + gap_list(intr_gaps.map((r) => r.key)));
  push("constructs  " + String(con_X).padStart(3) + " / " + String(con_Y)
    + " covered     gaps: " + gap_list(con_gaps.map((r) =>
      con_label(r) + " — " + r.probe.message)));
  push(" effects    " + String(eff_X).padStart(3) + " / " + String(eff_Y)
    + " covered     gaps: " + (eff_gaps.length === 0
      ? "(none: all " + plural(effs.length - eff_X, "uncovered effect")
        + " are refused by name)"
      : gap_list(eff_gaps.map((r) => r.name))));
  push();

  // Intrinsics, in full.
  push("intrinsics");
  push("  Y = " + plural(Y.length, "key") + " carry C or JS (the table has "
    + plural(intrs.length, "key") + "; " + String(intrs.length - Y.length)
    + " carry ZIG only, which the C and JS lanes run as Base defs).");
  push("  X = " + String(X.length) + " carry ZIG.");
  push("  the whole table: " + plural(intrs.length, "key") + ", "
    + String(X.length + zigonly.length) + " carry ZIG, "
    + String(intr_gaps.length + intr_one.length) + " do not ("
    + String(intr_gaps.length) + " counted gaps + " + String(intr_one.length)
    + " one-lane keys).");
  const nulls = intrs.filter((r) => r.C && r.JS && r.ZIG
    && ops[r.key].C === null);
  push("  " + plural(nulls.length, "key") + " carry `C: null` (the Array.* op"
    + " table) and " + (nulls.every((r) => r.ZIG) ? "all of them carry ZIG"
      : "some do not") + ": presence, not truth, decides.");
  push("  counted gaps (C && JS && !ZIG), " + String(intr_gaps.length)
    + " — both lanes have a field, the Zig lane has none:");
  for (const r of intr_gaps) {
    push("    " + r.key + "   " + (r.probe === null ? "(not probed)"
      : r.probe.outcome === "refuse" ? r.probe.message
      : "probe " + r.probe.outcome + ": " + r.probe.message.split("\n")[0]));
  }
  push("  classified, not counted (" + String(intr_one.length) + "):");
  const conly = intr_one.filter((r) => r.cls === "c-only");
  const jsonly = intr_one.filter((r) => r.cls === "js-only");
  if (conly.length > 0) {
    push("    C only, no JS field, no ZIG (" + String(conly.length) + "): "
      + gap_list(conly.map((r) => r.key)));
    push("      the JS lane runs Base's def for these"
      + (conly.every((r) => r.base) ? " (all have one)" : " (one has NO Base def)")
      + "; the Zig lane refuses them by name. Not a gap: the C and JS surface"
      + " never had both lanes.");
  }
  if (jsonly.length > 0) {
    push("    JS only, no C field, no ZIG (" + String(jsonly.length) + "): "
      + gap_list(jsonly.map((r) => r.key)));
    push("      the C lane runs Base's def for these"
      + (jsonly.every((r) => r.base) ? " (all have one)" : " (one has NO Base def)")
      + "; the Zig lane refuses them by name. Not a gap by the C && JS rule —"
      + " but they still block tests, so the priority list keeps them.");
  }
  push("    ZIG only (" + String(zigonly.length) + "): "
    + gap_list(zigonly.map((r) => r.key)) + " — outside Y; the Zig lane has"
    + " more than the C/JS surface here.");
  push();

  // Constructs, in full.
  push("constructs");
  push("  Y = the " + plural(con_Y, "Term kind") + " js_expr has a case for: "
    + gap_list(CON.map((r) => r.kind)) + ".");
  push("  X = " + String(con_X) + " covered by the probe (emit, no refusal).");
  for (const r of CON) {
    const tag = r.verdict === "covered" ? "emit    "
      : r.verdict === "gap" ? "GAP     " : "PROBE?  ";
    push("    " + tag + " " + con_label(r).padEnd(5) + " " + r.why);
    if (r.verdict === "gap") {
      push("             refused: " + r.probe.message);
    } else if (r.verdict === "probe-failed") {
      push("             probe " + r.probe.outcome + ": "
        + r.probe.message.split("\n")[0]);
    }
  }
  push("  Lit is the other way round: zig_expr has a case for it and js_expr"
    + " falls to its `default:` arm, so it is not in Y.");
  push();

  // Effects, in full.
  push("effects");
  push("  Y = " + plural(eff_Y, "effect name") + " in the book (every def in"
    + " bend2/base.bend with an `import`).");
  push("  X = " + String(eff_X) + " done: "
    + gap_list(effs.filter((r) => r.cls === "done").map((r) => r.name)) + ".");
  const named = effs.filter((r) => r.cls === "named");
  const win = named.filter((r) => r.name.startsWith("Window."));
  push("  named refusals, not gaps (" + String(named.length) + "): every one"
    + " is refused by name" + (t2.suffix === "" ? " (the probe found no named"
      + " refusal)" : ", `" + TIER2_EFFECT + t2.suffix + "`") + ".");
  push("    Window.* (" + String(win.length) + ") is deferred by design: "
    + gap_list(win.map((r) => r.name)) + ".");
  push("    the other " + String(named.length - win.length) + " are the cpu"
    + " tier (Phase 8): files, clocks, sockets, processes, threads, audio.");
  push("  absent with no message, " + String(eff_gaps.length) + ": "
    + gap_list(eff_gaps.map((r) => r.name)) + ".");
  push();

  // The priority list.
  const gap_slots: Slot[] = [
    ...intr_gaps.map((r) => ({ section: "intrinsics", name: r.key,
      count: count_of("intrinsics", r.key), note: "" })),
    ...con_gaps.map((r) => ({ section: "constructs", name: con_label(r),
      count: count_of("constructs", con_label(r)), note: r.probe.message })),
    ...eff_gaps.map((r) => ({ section: "effects", name: r.name,
      count: count_of("effects", r.name), note: "" })),
  ];
  const class_slots: Slot[] = [
    ...intr_one.map((r) => ({ section: "intrinsics", name: r.key,
      count: count_of("intrinsics", r.key),
      note: r.cls === "c-only" ? "C only" : "JS only" })),
    ...named.map((r) => ({ section: "effects", name: r.name,
      count: count_of("effects", r.name),
      note: r.name.startsWith("Window.") ? "deferred by design"
        : "named refusal" })),
  ];
  const order = (a: Slot, b: Slot): number => b.count - a.count
    || cmp(a.section, b.section) || cmp(a.name, b.name);
  gap_slots.sort(order);
  class_slots.sort(order);

  const attributed = gap_slots.reduce((n, s) => n + s.count, 0)
    + class_slots.reduce((n, s) => n + s.count, 0);
  push("priority — would-cover-these-tests: the gate's counts on each gap");
  push("  attributed " + String(attributed) + " of "
    + plural(causes.reduce((n, c) => n + c.count, 0), "non-PASS cause")
    + "; the rest are not a printer gap this instrument measures.");
  push("  counted gaps (" + String(gap_slots.length) + "), unblocking "
    + plural(gap_slots.reduce((n, s) => n + s.count, 0), "test") + ":");
  for (const s of gap_slots) {
    push("    " + String(s.count).padStart(4) + "  " + s.section.padEnd(10) + " "
      + s.name + (s.count === 0 ? "   (no test names it)" : ""));
  }
  const live = class_slots.filter((s) => s.count > 0);
  const dead = class_slots.filter((s) => s.count === 0);
  push("  classified, not counted — these still block tests ("
    + String(live.length) + " with a count):");
  for (const s of live) {
    push("    " + String(s.count).padStart(4) + "  " + s.section.padEnd(10) + " "
      + s.name + "   (" + s.note + ")");
  }
  if (dead.length > 0) {
    push("  classified, no test naming it (" + String(dead.length) + "):");
    for (const section of ["constructs", "effects", "intrinsics"]) {
      const xs = dead.filter((s) => s.section === section)
        .map((s) => s.name).sort(cmp);
      if (xs.length > 0) {
        push("    " + section + " (" + String(xs.length) + "): " + xs.join(", "));
      }
    }
  }
  if (other.length > 0) {
    other.sort((a, b) => b.count - a.count || cmp(a.text, b.text));
    push("  unattributed causes (not a gap this instrument measures):");
    for (const c of other) {
      push("    " + String(c.count).padStart(4) + "  " + c.text);
    }
  }
  if (transcript === null) {
    push("  no gate transcript: every count is 0 (pass --causes <file> to"
      + " replay one)");
  }
  if (stale.length > 0) {
    push();
    push("BROKEN — the source this instrument reads is not self-consistent:");
    for (const s of stale) {
      push("  " + s);
    }
  }
  if (probe_failures.length > 0) {
    push();
    push("PROBE FAILED — a probe did not reach the emitter, so its verdict is"
      + " unknown:");
    for (const s of probe_failures) {
      push("  " + s);
    }
  }
  push();
  push("runtime " + String(Date.now() - started) + " ms (" + String(probe_ms)
    + " ms of it the probes)");

  console.log(lines.join("\n"));
  fs.rmSync(PROBE_DIR, { recursive: true, force: true });
  if (stale.length > 0 || probe_failures.length > 0 || con_gaps.length > 0
    || intr_gaps.length > 0 || eff_gaps.length > 0) {
    process.exitCode = 1;
  }
}

await main();
