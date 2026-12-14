# handoff — `gates/coverage.ts` probes the emitter (#82)

2026-12-05. Region: `gates/coverage.ts` + this file. `bend2/`, `gates/zig_local.ts`
and `gates/bench.ts` untouched.

## What was wrong

The gate held a hand-written table of what `bend2/comp.ts` does and a list of
refusal sentences it expected to find in the source. `check_cases()` compared
those sentences against `comp.ts` and, when one had gone, printed

```
STALE — the static reading no longer matches bend2/comp.ts:
  the refusal quoted for Mat is gone: "the zig target does not handle a match outside a tail position yet"
```

and exited 1 — while the live `zig_local.ts` run in the same output said
`PASS`. The gap table was frozen prose: it could only ever notice that its own
quote had gone stale, never that a PR had closed a gap.

## What it does now

Every verdict is the result of an emit.

* **Probe machinery** (`probe`, `probe_file`, `probe_src` equivalents). The gate
  imports `bend2/bend.ts` and `bend2/comp.ts`, writes a program into a fresh
  `/tmp/coverage-probe-*` directory, builds the book exactly as the CLI does
  (`book_nil` → `book_load` → `book_valid`), and calls `Comp.zig_lib(book)` in
  process. The `Probe` records `emit` / `refuse` / `check` / `crash` / `missing`
  and the emitter's own message. A `check` or `crash` is a **PROBE FAILED**, not
  a verdict — the gate says its verdict is unknown and exits 1.
* **Constructs** — one minimal program per Term kind, all eight of `Var`, `Ref`,
  `App`, `Ctr`, `Let`, `Lam`, `Mat`, `Efq`:
  - `Var`: a def whose body is its parameter; `main` calls it.
  - `Ref`: `main` calls a one-line def.
  - `App`: `U32.add(1, 2)`.
  - `Ctr`: `MkP{3}` passed to a def that matches it (tail match).
  - `Let`: `x = {1 : U32}` then `x`.
  - `Lam`: an annotated lambda `{(x => U32.add(x, 1)) : (U32) -> U32}` applied.
  - `Mat` (expression position): **`tests/run/inline_applied_fun.bend` itself** —
    the existing program named in #82, read and emitted as the probe.
  - `Efq`: `def absurd() -> (Void) -> U32: \{}` over an empty ADT, referenced by
    `main` so the def is live.
  A refused emit is a gap, labelled with the emitter's message. No `verdict`,
  `refused` or `label` field is written by hand any more.
* **Intrinsics** — the OPERATIONS table is still evaluated from the source
  (presence of the `C`/`JS`/`ZIG` fields, not truthiness). Every key the table
  says has **no** Zig text is then probed: the gate finds the first program under
  `tests/run` or `tests/reg` that names the key and emits it. The probe decides
  the class — an emit turns a would-be gap into `covered`, a refusal keeps the
  one-lane keys classified. (`Map.bit`, `Map.msb.u`, `U32.popcount`,
  `U32.pow` all have witnesses and all refuse.)
* **Effects** — the shape of a named refusal is probed too: the gate emits
  `IO.sleep(1)`, reads `IO.sleep needs the native (cpu) tier` off the emitter,
  strips the name, and the resulting suffix is what classifies every other
  effect that has no `ZIG_EFF` entry. `TIER2` is no longer a string in the file.
  The 57 named refusals stay named (they are real); `Window.*` stays deferred.
* **Cause attribution** — a `zig_local.ts` cause is matched against the
  *probed* refusal messages of the construct rows, and against the generic
  `the zig target does not handle the intrinsic <key> yet` /
  `<name> needs the native (cpu) tier` shapes. The hard-coded `REFUSAL_MAT`,
  `REFUSAL_PARTIAL`, `REFUSAL_NAT`, `REFUSAL_EFQ` constants are gone.
* **Exit code** is now derived: any counted gap (construct, intrinsic or
  effect), any self-inconsistent source reading, or any failed probe exits 1.
  A clean tree exits 0.
* **Prose stays.** The `why` sentences are printed but never compared with
  anything; they cannot decide a verdict.
* **Cost.** 13 programs are emitted in process in ~1.3 s. The full gate run is
  still dominated by `zig_local.ts` (~48 s); measured end to end below.

## Direction 1 — working branch alone (the probe says NO)

`bun gates/coverage.ts` on `7c2966f` (this branch, without #81):

```
gates/coverage.ts — the Zig printer measured against the C and JS printers
tree 7c2966f (bend2/comp.ts)   live run of bun gates/zig_local.ts
gate PASS 83  WRONG 7  TRAP 12  REFUSED 24  NO_ORACLE 8   causes 51
probes 13 programs emitted in process in 1548 ms; every verdict below is one of them

intrinsics   94 / 98 covered     gaps: (none)
constructs    7 / 8 covered     gaps: Mat (expression position) — the zig target does not handle a match outside a tail position yet
 effects      4 / 61 covered     gaps: (none: all 57 uncovered effects are refused by name)
...
    GAP      Mat (expression position) js_expr builds a closure (run_clo) and js_match emits the match; a TAIL match is handled by zig_func/zig_match, so this probe is the expression-position half only, taken from the test that uses it
             refused: the zig target does not handle a match outside a tail position yet
...
  counted gaps (1), unblocking 0 tests:
       0  constructs Mat (expression position)   (no test names it)
...
runtime 60233 ms (1299 ms of it the probes)
```

`EXIT=1`. (This run printed `PASS 83`; the operator baseline quotes `PASS 84`
for the same tree. The construct/intrinsic verdicts do not depend on it — the
`Mat` gap is the probe's answer, and the live counts are read, never asserted.)

## Direction 2 — with #81 applied (the gap closes with no edit to the gate)

`#81`'s `comp.ts` is not in this workspace (two other agents are editing it), so
the second direction was run on a **scratch copy** of the repo (`/tmp/p81`, never
in the working tree) in which the single `die(...)` in `zig_expr`'s `Mat` case is
replaced by an emitting arm — the same shape #81 gives it. Nothing else changed,
and `gates/coverage.ts` was byte-identical to the one delivered here:

```
gates/coverage.ts — the Zig printer measured against the C and JS printers
tree 7c2966f (bend2/comp.ts)   causes read from empty
probes 13 programs emitted in process in 1364 ms; every verdict below is one of them

intrinsics   94 / 98 covered     gaps: (none)
constructs    8 / 8 covered     gaps: (none)
 effects      4 / 61 covered     gaps: (none: all 57 uncovered effects are refused by name)
...
    emit     Mat (expression position) js_expr builds a closure (run_clo) and js_match emits the match; ...
...
  counted gaps (0), unblocking 0 tests:
...
```

`EXIT=0`. **No line of `gates/coverage.ts` changed between the two runs**: the
gap set is a consequence of the emit, so removing the refusal closed the gap.
The operator should confirm against the real #81 tree with `merge_test`; the
expectation there is `PASS 84`, `constructs 8 / 8`, `exit 0`.

## What to look at if this goes red later

* `PROBE FAILED` means a probe program no longer checks or the emitter threw
  something that is not a named refusal. That is a broken instrument, not a gap:
  fix the probe program (constructs) or the witness (intrinsics), never the
  verdict.
* `BROKEN` is the one remaining source consistency check: a `ZIG_EFF` entry that
  names a thunk the prelude does not define. It is about the prelude, not a
  verdict.
* An intrinsic with no witness is reported as `missing` and listed; add a test
  that names the key rather than writing a verdict.
