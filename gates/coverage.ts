#!/usr/bin/env bun
// gates/coverage.ts — the Zig printer's gap against the C and JS printers, as
// three counts, three lists, and the gate's test counts attached to each gap.
//
// "How far along is the Zig target" was judgement for fifty PRs, and that
// judgement invented a Phase 7 track because parity had never been stated.
// The surface is readable off the other two printers. This instrument reads
// `bend2/comp.ts` and `bend2/base.bend` as TEXT and writes to neither:
//
//   intrinsics  the OPERATIONS table. For every key: has C? has JS? has ZIG?
//               Availability is field PRESENCE, not truthiness: `C: null` is
//               present (the Array.* op table), so `C && JS && !ZIG` is a gap.
//               A key whose OTHER lane has no field is not a gap: that lane
//               runs Base's def, so the key is classified, not counted.
//   constructs  the `case` structure of `js_expr` against `zig_expr`. A Term
//               kind js_expr emits and zig_expr refuses is a gap, named with
//               the refusal text. Both functions are read, never executed.
//   effects     ZIG_EFF against the effect names the book declares (a def with
//               an `import` in base.bend). done / named refusal / absent. A
//               named refusal is not a gap; absent with no message is.
//
// The fourth list is the priority: the counts in `gates/zig_local.ts`'s
// `causes (non-PASS, by count)` block, attached to the gap each cause names.
// The gate is run (or its transcript is handed over with `--causes <file>`),
// never edited. A gap no test names stays on the list with count 0.
//
// usage: bun gates/coverage.ts [--causes <file>]
//
// Determinism: every list is sorted (count desc, then code-unit order), no
// timestamps and no absolute paths are printed, and the gate's scratch is its
// own (/tmp). Two runs on one tree print the same bytes.

import * as child from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";

// Types
// =====

type Intr = { C?: unknown; JS?: unknown; ZIG?: unknown };

// A Term kind is classified by what `zig_expr` does with it: `emit` prints an
// expression, `refuse` calls `die`. The verdict says whether that refusal
// counts against the Zig printer.
type ConRow = {
  kind: string;
  label?: string;
  zig: "emit" | "refuse";
  verdict: "covered" | "gap" | "classified";
  refusal?: string;
  quote?: string;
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

// The gate is 48 s on this machine; the cap is only here so a hung pool cannot
// hold the instrument forever.
const GATE_TIMEOUT = 15 * 60 * 1000;

// The refusals this instrument quotes, and therefore must find verbatim in
// comp.ts. A quote that no longer matches means the static reading is stale:
// the row is reported as STALE and the exit code is 1, never a silent number.
const REFUSAL_PARTIAL = "the zig target does not handle a partial application yet";

const REFUSAL_NAT = "the zig target does not handle a computed Nat constructor yet";

const REFUSAL_MAT = "the zig target does not handle a match outside a tail position yet";

const REFUSAL_EFQ = "the zig target does not handle Efq yet";

// The Efq refusal is a template (`${x.$}`), so its source text is what the
// static check can find; the rendered text is what the gate would print.
const QUOTE_DEFAULT = "the zig target does not handle ${x.$} yet";

const TIER2 = "needs the native (cpu) tier";

// The Term kinds `js_expr` has a case for, and what `zig_expr` does with each.
// Y is this table's length: the kinds the JS printer emits. X counts the rows
// `zig_expr` emits. Read from the two functions by hand; `check_cases` below
// verifies the `case` labels and every quoted refusal against the source, so a
// printer that moves out from under the table says so.
const CONSTRUCTS: ConRow[] = [
  { kind: "Var", zig: "emit", verdict: "covered",
    why: "a bound name: FL.names first, then the key" },
  { kind: "Ref", zig: "emit", verdict: "covered",
    why: "zig_call: a def, an intrinsic, or an effect" },
  { kind: "App", zig: "emit", verdict: "covered", refusal: REFUSAL_PARTIAL,
    why: "the spine goes to zig_call; a partial application eta-expands through"
      + " call_eta into zig_lam, exactly as the JS lane does. The refusal"
      + " survives only for the spines call_eta cannot expand" },
  { kind: "Ctr", zig: "emit", verdict: "covered", refusal: REFUSAL_NAT,
    why: "zig_ctrn with the book's tags; a computed `Nat` constructor is still"
      + " refused" },
  { kind: "Let", zig: "emit", verdict: "covered",
    why: "a `blk:` block, one const per live binder, with the retains zig_dup"
      + " counts" },
  { kind: "Lam", zig: "emit", verdict: "covered",
    why: "zig_lam -> zig_clo_env, the same closure the JS lane builds" },
  { kind: "Mat", zig: "refuse", verdict: "gap", refusal: REFUSAL_MAT,
    label: "Mat (expression position)",
    why: "js_expr builds a closure (run_clo) and js_match emits the match;"
      + " zig_expr refuses in expression position. A TAIL match is handled, by"
      + " zig_func/zig_match, so this is the expression-position half only" },
  { kind: "Efq", zig: "refuse", verdict: "classified", refusal: REFUSAL_EFQ,
    quote: QUOTE_DEFAULT,
    why: "\\{} is a fail-stop: the JS lane emits a closure that throws"
      + " `bend: runtime fail-stop`, so neither lane computes a value."
      + " Refused by name, not a gap" },
];

// Named refusals that live INSIDE a covered kind: the kind emits, and one
// sub-case of it dies. They are not gaps (the kind is covered) but a test that
// hits one is still blocked, so the priority list keeps them.
const RESIDUALS: { kind: string; label: string; refusal: string }[] = [
  { kind: "App", label: "App (partial application)", refusal: REFUSAL_PARTIAL },
  { kind: "Ctr", label: "Ctr (computed Nat)", refusal: REFUSAL_NAT },
];

// The `case` labels each printer has, as the source spells them.
const JS_EXPR_FROM = "function js_expr(";
const JS_EXPR_TO = "function js_func(";
const ZIG_EXPR_FROM = "function zig_expr(";
const ZIG_EXPR_TO = "// zig_call is a direct call.";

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

function intrinsics(ops: Record<string, Intr>, base: string): IntrRow[] {
  return Object.keys(ops).sort(cmp).map((key) => {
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
    return { key, C, JS, ZIG, cls, base: has_base(base, key) };
  });
}

// Constructs
// ==========

function case_labels(src: string, from: string, to: string): string[] {
  const body = between(src, from, to);
  const out = new Set<string>();
  for (const m of body.matchAll(/^\s*case\s+"([^"]+)":/gm)) {
    out.add(m[1]);
  }
  return [...out].sort(cmp);
}

// check_cases verifies the hand reading above against the two printers. It
// returns the stale claims; an empty list means the table is the source.
function check_cases(src: string): string[] {
  const stale: string[] = [];
  const js = case_labels(src, JS_EXPR_FROM, JS_EXPR_TO);
  const zig = case_labels(src, ZIG_EXPR_FROM, ZIG_EXPR_TO);
  const known = new Map(CONSTRUCTS.map((r) => [r.kind, r]));
  for (const k of js) {
    if (!known.has(k)) {
      stale.push("js_expr has a case for " + k + " the table does not classify");
    }
  }
  for (const r of CONSTRUCTS) {
    if (!js.includes(r.kind)) {
      stale.push("js_expr no longer has a case for " + r.kind);
    }
    if (r.zig === "emit" && !zig.includes(r.kind)) {
      stale.push("zig_expr no longer has a case for " + r.kind);
    }
    if (r.refusal !== undefined && !src.includes(r.quote ?? r.refusal)) {
      stale.push("the refusal quoted for " + r.kind + " is gone: "
        + JSON.stringify(r.quote ?? r.refusal));
    }
  }
  for (const r of RESIDUALS) {
    if (!src.includes(r.refusal)) {
      stale.push("the residual refusal for " + r.label + " is gone: "
        + JSON.stringify(r.refusal));
    }
  }
  if (!src.includes("return \"null\";")) {
    stale.push("js_expr's `default: return \"null\";` is gone");
  }
  return stale;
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

function effects(src: string, base: string, stale: string[]): EffRow[] {
  const book = book_effects(base);
  const eff = zig_eff(src);
  // A tier-2 effect is refused BY NAME, not called "unsupported": zig_tier2
  // dies with `<name> needs the native (cpu) tier`, from the def walk and from
  // zig_def. If that message or those call sites go, the refusal is no longer
  // named and the row becomes a gap.
  const tier2 = src.includes(TIER2)
    && (src.match(/zig_tier2\(/g) ?? []).length >= 3;
  if (!src.includes(TIER2)) {
    stale.push("the tier-2 refusal text " + JSON.stringify(TIER2) + " is gone");
  }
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
    if (tier2) {
      return { name, cls: "named", why: name.startsWith("Window.")
        ? "deferred by design (window_*), refused by name"
        : "refused by name: needs the native (cpu) tier" };
    }
    return { name, cls: "absent", why: "no ZIG_EFF entry and no named refusal" };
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

// The cause text names its gap: the intrinsic by key, the construct by kind,
// the effect by name. Everything else is reported as unattributed, so the
// counts always add up to the gate's non-PASS total.
function attribute(text: string): Where {
  let m = /^the zig target does not handle the intrinsic (.+) yet$/.exec(text);
  if (m) {
    return { section: "intrinsics", name: m[1] };
  }
  if (text === REFUSAL_MAT) {
    return { section: "constructs", name: "Mat (expression position)" };
  }
  for (const r of RESIDUALS) {
    if (text === r.refusal) {
      return { section: "constructs", name: r.label };
    }
  }
  if (text === REFUSAL_EFQ) {
    return { section: "constructs", name: "Efq" };
  }
  m = /^the zig target does not handle (.+) yet$/.exec(text);
  if (m) {
    return { section: "constructs", name: m[1] };
  }
  m = /^(.+) needs the native \(cpu\) tier$/.exec(text);
  if (m) {
    return { section: "effects", name: m[1] };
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

function main(): void {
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

  const stale: string[] = [];
  const ops = operations(src);
  const intrs = intrinsics(ops, base);
  stale.push(...check_cases(src));
  const effs = effects(src, base, stale);

  const Y = intrs.filter((r) => r.C || r.JS);
  const X = Y.filter((r) => r.ZIG);
  const intr_gaps = intrs.filter((r) => r.cls === "gap");
  const intr_one = intrs.filter((r) => r.cls === "c-only" || r.cls === "js-only");
  const zigonly = intrs.filter((r) => r.cls === "zig-only");

  const con_Y = CONSTRUCTS.length;
  const con_gaps = CONSTRUCTS.filter((r) => r.verdict === "gap");
  // A classified kind (Efq) is not a gap, so it counts as covered here even
  // though zig_expr refuses it: neither lane has a value to disagree about.
  const con_X = CONSTRUCTS.length - con_gaps.length;
  const con_label = (r: ConRow): string => r.label ?? r.kind;

  const eff_Y = effs.length;
  const eff_X = effs.filter((r) => r.cls === "done").length;
  const eff_gaps = effs.filter((r) => r.cls === "absent");

  const causes = transcript === null ? [] : parse_causes(transcript);
  const counts = new Map<string, number>();
  const other: Cause[] = [];
  for (const c of causes) {
    const w = attribute(c.text);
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
  push();

  const gap_list = (xs: string[]): string => xs.length === 0
    ? "(none)" : xs.join(", ");
  push("intrinsics  " + String(X.length).padStart(3) + " / " + String(Y.length)
    + " covered     gaps: " + gap_list(intr_gaps.map((r) => r.key)));
  push("constructs  " + String(con_X).padStart(3) + " / " + String(con_Y)
    + " covered     gaps: " + gap_list(con_gaps.map((r) =>
      con_label(r) + " — " + r.refusal)));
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
    push("    " + r.key);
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
    + gap_list(CONSTRUCTS.map((r) => r.kind)) + ".");
  push("  X = " + String(con_X) + " covered (Efq is classified, not counted).");
  for (const r of CONSTRUCTS) {
    const tag = r.verdict === "covered" ? "emit    "
      : r.verdict === "gap" ? "GAP     " : "refused ";
    push("    " + tag + " " + con_label(r).padEnd(5) + " " + r.why);
  }
  push("  residual named refusals inside covered kinds (not gaps; a test that"
    + " hits one is still blocked):");
  for (const r of RESIDUALS) {
    push("    inside  " + r.label.padEnd(22) + " " + r.refusal);
  }
  push("  Lit is the other way round: zig_expr has a case for it and js_expr"
    + " falls to `default: return \"null\";`, so it is not in Y.");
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
    + " is refused by name, `" + TIER2 + "`.");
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
      count: count_of("constructs", con_label(r)), note: r.refusal ?? "" })),
    ...eff_gaps.map((r) => ({ section: "effects", name: r.name,
      count: count_of("effects", r.name), note: "" })),
  ];
  const class_slots: Slot[] = [
    ...intr_one.map((r) => ({ section: "intrinsics", name: r.key,
      count: count_of("intrinsics", r.key),
      note: r.cls === "c-only" ? "C only" : "JS only" })),
    ...CONSTRUCTS.filter((r) => r.verdict === "classified").map((r) => ({
      section: "constructs", name: con_label(r),
      count: count_of("constructs", con_label(r)), note: r.refusal ?? "",
    })),
    ...RESIDUALS.map((r) => ({ section: "constructs", name: r.label,
      count: count_of("constructs", r.label), note: r.refusal })),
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
    push("STALE — the static reading no longer matches bend2/comp.ts:");
    for (const s of stale) {
      push("  " + s);
    }
  }

  console.log(lines.join("\n"));
  if (stale.length > 0) {
    process.exitCode = 1;
  }
}

main();
