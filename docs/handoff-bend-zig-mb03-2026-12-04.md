# Handoff — MB-03: reset the heap at entry (2026-12-04)

Issue: #23. Audit entry: `docs/memory-bugs-2026-12-03.md`, **MB-03**.
Branch: `agent/01a23e9c-ade9-044d-d28e-3ada1cad6906` (cut from `99d0eb8`).

## 1. What was wrong, and what this change does

`Heap.reset` existed and its doc comment claimed "the emitted program calls this
once per entry", but nothing called it: `bend_entry` (emitted by `zig_lib`)
called `bend_main()` directly. The bump frontier was therefore process-wide, so
a host that reused a module instance — or a program that ran long enough —
could only ever raise `top`.

The fix is one call on each side of the entry, on every exit path:

* `bend2/zig/runtime.zig` — new `pub fn zig_entry(comptime body: fn () Term) Term`:
  `arena().reset()` **before** the body and a `defer` reset **after** it.
* `bend2/comp.ts` — `zig_lib`'s emitted `bend_entry` now reads
  `const v = zig_entry(bend_main);` instead of `const v = bend_main();`.

`zig_entry` keeps `peak` and `exhausted`/`why` across the exit reset (they are
the entry's *report*, not its state, and are cleared by the next entry's reset).
Without that, a host could not tell a call that needed 22 blocks from one that
needed 32,770 — and neither could this handoff.

## 2. The measurement, verbatim

Emitted at HEAD with `bun bend2/main.ts bench/runtime/<n>/main.bend -o <n>.zig`,
the four probes appended to **`/tmp` copies only** (never the tree), built with
`zig build-exe -target wasm32-freestanding -fno-entry --export=main
--export=heap_top --export=heap_live --export=heap_peak --export=heap_exh
-OReleaseSmall` (output grepped for `error:` — none), run under node with a
600 s timeout (both finished in ~1–2 ms; they trap early, see §3):

```
export fn heap_top() u32 { return @intCast(arena().top); }
export fn heap_live() u32 { return @intCast(arena().live); }
export fn heap_peak() u32 { return @intCast(arena().peak); }
export fn heap_exh() u32 { return @intFromBool(arena().exhausted); }
```

| benchmark | before (HEAD, no reset) | after (this change) |
|---|---|---|
| `merkle` | `trap: memory access out of bounds top=0 live=2 peak=3 exhausted=0 ms=1` | `trap: memory access out of bounds top=0 live=2 peak=3 exhausted=0 ms=1` |
| `tree-matmul` | `trap: Maximum call stack size exceeded top=4 live=1 peak=1 exhausted=0 ms=2` | `trap: Maximum call stack size exceeded top=4 live=1 peak=1 exhausted=0 ms=2` |

Both readings are identical, and **neither reproduces the audit's exhaustion
numbers** (`merkle top=65536 live=32770 exhausted=1`, `tree-matmul top=65536
live=37350`). At this HEAD the two benchmarks die **before the heap can grow**:
`live` is 2 and 1, `top` is 0 and 4. This is not an out-of-memory trap.

### Why the "after" column does not prove the fix, and what does

At HEAD these two programs hit an **earlier, unrelated fault**. A `-ODebug`
build of the same emitted `merkle.zig` turns the release-build OOB into a
tagged-union panic with a stack trace:

```
debug.FullPanic(...).inactiveUnionField
  at zig_u32
  at bend_mrk__body
  at bend_mjoin
  at bend_build
```

i.e. `zig_u32` is handed a `Term` that is not a `.u32` while `build` is
folding a node — a stale/wrong `Term` read (the MB-02 use-after-free /
MB-06 unguarded-read class), not a full heap. `tree-matmul` dies the same way
one level down (`Maximum call stack size exceeded` = the bad value drives the
recursion past the wasm stack). So on `merkle` and `tree-matmul` the reset is
**unobservable end to end at this HEAD**: the trap happens inside the body, the
`defer` does not run on a wasm trap, and the counters show a near-empty heap.
The audit's table was measured before PR #22 (Array on the heap) landed; it is
not reproducible from `99d0eb8`. **I am not claiming the audit's 32,770 is
gone — I could not re-create it here.** That is a separate investigation
(MB-02/MB-06), out of scope for this issue.

## 3. Does `live` still grow within a single call? YES — cause (2) is not fixed

MB-03 has two independent causes and this issue fixes only (1). Cause (2) — a
value that is never matched is never released (`heap_release` lives in exactly
one prong of `zig_match`; MB-04's loop-slot overwrite and MB-05's shallow
release are its sites) — is untouched. The new runtime test makes that
explicit rather than hiding it:

```
test "an entry resets the frontier on the way in and on the way out"
```

It dirties the heap, then calls `zig_entry` with a body that leaks one block on
purpose (a `zig_ctrn` that is never matched). It asserts:

* the body saw `live == 0` and `top == 0` — **reset on the way in**;
* after the call `live == 0`, `top == 0`, `exhausted == false` — **reset on
  every exit path**, `live` back to its starting value;
* `peak == 1` — the block the body leaked **is still there inside the call**.

So: **within one call `live` still grows, one block per unmatched value.** This
change moves the leak from process-wide to per-call. MB-04 and MB-05 must fix
the growth itself; do not read this handoff as a leak fix.

## 4. Tests and regression

* `zig test bend2/zig/runtime.zig` → **All 24 tests passed** (23 before + the
  new entry test).
* 34-file regression: every `bench/runtime/*/main.bend` re-emitted for `.c` and
  `.mjs` against a baseline reproduced from `HEAD:bend2/comp.ts` →
  **`REGRESSION_FAIL=0` (34/34 byte-identical)**. The `comp.ts` change is inside
  `zig_lib`'s `bend_entry` text only; the C and JS lanes share none of it.
* `queens` canary: `diff /tmp/base_queens.mjs /tmp/q.mjs` → `JS_OK`,
  `diff /tmp/base_queens.c /tmp/q.c` → `C_OK` (byte-identical, so the value is
  unchanged; the 72 s Zig-lane run was not repeated — the emitted `bend_entry`
  changed, the program body did not).
* Both measured benchmarks still **compile clean** with the new entry
  (`merkle`, `tree-matmul`: zero `error:` lines from `zig build-exe`).

## 5. Gates and caveats

* `gates/test.ts` — **skipped**: needs the 48-mini cluster.
* `gates/repo.ts` — **skipped**: needs `ttok`.
* `media/` and `paper/` are not in this workspace; their `git status` `D` lines
  are expected and were not staged.
* `zig build-exe` exits 0 while printing `error:`; every compile above was
  judged by grepping, not by exit status.
* `symreg`, `nbody`, `gameoflife` are **MB-02** (stale `Term` read with an empty
  heap). Nothing here touches them and their behaviour is not attributed to
  this change. `symreg`'s `live=0` trap is not evidence about MB-03.
* Scratch (emitted `.zig`, probe copies, `.wasm`) stayed in `/tmp/mb03`; no
  emitted file in the tree was patched and no benchmark result was altered.
