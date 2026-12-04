# Partial application in the Zig target — 2026-12-04

Issue #48. The gate's largest refusal group, `the zig target does not handle a
partial application yet` (17 tests), is **gone**. The splice is 26 lines in
`bend2/comp.ts` and adds **no new runtime mechanism**: it reuses `zig_lam` /
`zig_clo_env` / `run_clo` exactly as they were.

## Measurement — `bun gates/zig_local.ts`, verbatim

Before (`HEAD` = `ae210cc`, gate from #47, nothing changed):

```
PASS 40  WRONG 5  TRAP 14  REFUSED 50  NO_ORACLE 8

causes (non-PASS, by count):
  17  the zig target does not handle a partial application yet
  10  the zig target does not handle the intrinsic String.append yet
   8  failure-transcript oracle
   7  TypeError: undefined is not an object (evaluating '…')
   6  IO.args needs the native (cpu) tier
   4  IO.now needs the native (cpu) tier
   4  expected type '…', found '…'
   4  use of undeclared identifier '…'
   4  zig value differs from #|
   3  run_zig_wasm: main trapped: unreachable
   2  local constant '…' shadows function parameter from outer scope
   2  the zig target does not handle the intrinsic String.eq yet
   1  local constant '…' shadows local constant from outer scope
   1  the zig target does not handle a match outside a tail position yet
   1  the zig target does not handle the intrinsic Nat.cmp yet
   1  the zig target does not handle the intrinsic String.contains yet
   1  the zig target does not handle the intrinsic String.length yet
   1  zig value differs from JS
```

After:

```
PASS 45  WRONG 5  TRAP 15  REFUSED 44  NO_ORACLE 8

causes (non-PASS, by count):
  14  the zig target does not handle the intrinsic String.append yet
   8  TypeError: undefined is not an object (evaluating '…')
   8  failure-transcript oracle
   8  run_zig_wasm: main trapped: unreachable
   6  IO.args needs the native (cpu) tier
   4  IO.now needs the native (cpu) tier
   4  expected type '…', found '…'
   4  zig value differs from #|
   3  the zig target does not handle the intrinsic String.eq yet
   2  local constant '…' shadows function parameter from outer scope
   2  the zig target does not handle the intrinsic String.length yet
   1  local constant '…' shadows local constant from outer scope
   1  the zig target does not handle a match outside a tail position yet
   1  the zig target does not handle the intrinsic Array.clone yet
   1  the zig target does not handle the intrinsic Map.bit yet
   1  the zig target does not handle the intrinsic Nat.cmp yet
   1  the zig target does not handle the intrinsic String.contains yet
   1  the zig target does not handle the intrinsic U32.popcount yet
   1  the zig target does not handle the intrinsic U32.pow yet
   1  zig value differs from JS
```

`PASS` 40 → 45, the partial-application cause 17 → **0**, sweep still ~48 s.

The 17, accounted for exactly:

| moved to | tests |
| --- | --- |
| **PASS** (1) | `closures_hof` |
| named intrinsic refusal (11) | `f32_fixed_text`, `f32_read_round_once`, `f32_read_whitespace`, `literal_sugar` (`String.append`); `fork_shared_flat` (`String.eq`); `morning_program` (`String.length`); `array_fork_unshare` (`Array.clone`); `map_bit_native` (`Map.bit`); `native_numeric_boundaries` (`U32.popcount`); `u32_pow` (`U32.pow`); `f32_read_long_invalid` (the `it.C` TypeError) |
| TRAP, compiled then `main trapped: unreachable` (5) | `array_lent`, `array_map_loop`, `f32_hypot_gpu`, `family_field_hot`, `fork_after_call` |

The 11 are the "not included" intrinsic group, now reached instead of blocked.
The 5 compile and run: their trap is a **new, named** reason, smaller than the
blanket refusal, and it is *not* the eta splice (instrumenting the eta branch
prints nothing for them — they never take it).

Four more tests became PASS for free: `ctr_at_position`,
`fork_leaf_result_loop`, `list_rebox_generic_sum`, `stencil3d` all used to TRAP
on `use of undeclared identifier '_a_0' / '_A_0' / '_T_0'` — the second splice
below.

## The splice

`term_spine` leaves `m.k === null` when a `Ref` head gets fewer live arguments
than the def takes. `js_expr` already handles that: `call_eta(x)` eta-expands
the spine into `(y) => (z) => f(a, y, z)`. The Zig lane now does the same and
emits the eta-expanded lambda through `zig_lam`, so the value is the ordinary
`zig_clo_env(zig_lam_N, &.{captures})` the closure mechanism already produces,
and `run_clo` already applies it. Nothing new, nothing released eagerly: the
env is a heap block reclaimed by `zig_entry`'s reset, per
`f/ai-skills/zig-memory-principles` §8.

A second, smaller case shares the message: an application whose arguments are
**all dead** (an erased `Type` argument). `m.args.length === 0`, head is not a
`Ref`. That application is vacuous — an erased argument is not a runtime value
— so the value is the function itself. `js_expr` takes `m.h` here for the same
reason; the Zig lane now does too. This is what the other 14 tests hit
(`head=Var nargs=0 all=1 live=[false]`), not the eta path.

The eta expansion exposed one pre-existing emitter bug, because it makes defs
like `compose` (whose body is a lambda, so `fun_of` raises its arity and the
`x` slot is a real parameter) reachable:

```
fn bend_compose__body(_f_0: Term, _g_0: Term, __0: Term) Term {
    heap_release(_A_0);   // _A_0 was never declared
    ...
```

`zig_func` bound every `Lam`, including a `None`-quantity (erased) one, and
then ran `zig_dup(k, 0)` on the name — a `heap_release` of a local that has no
slot and no value. An erased binder has **no owner**, so it now emits neither a
retain nor a release, and binds its name to the unit `Term` (the JS lane binds
the same binder to `null`). This does not touch any real value's ownership:
`zig_match`'s field lift, the loop-slot ownership and the `+`-binder retains are
untouched, and the four benchmarks plus all 34 emitted files are byte-identical.

## Probe

`/tmp/probe/p2.bend` — the smallest partial application, `zig == js == 3`:

```bend
import Base

law add:
  for a: U32
  for b: U32
  U32

def add(a, b):
  U32.add(a, b)

law main:
  U32

def main():
  g = add(1)
  g(2)
```

Refused with the old message before, `run_zig_wasm: main() -> 3` after. The
lambda form (a nullary def whose body is a curried lambda, `f = mk(); g = f(1);
g(2)`) was refused too — `fun_of` raises `mk` to arity 2, so even `mk()` is a
"partial" spine — and now also answers 3 on both lanes.

## Guards

- **Four benchmarks unchanged**: `queens` `2063750025`, `nbody` `3516450380`,
  `symreg` `2383953211`, `gameoflife` `2016151040` (node, the `.js` lane).
- **34 files byte-identical** to a baseline emitted from `HEAD:bend2/comp.ts`
  (`bench/runtime/*` → `.c` and `.mjs`, `_pin_` skipped): `diff -rq` clean.
- `gates/zig_local.ts` was **not** edited; it is the instrument.
- No emitted `.zig` and no test expectation was patched. C and JS lanes are
  untouched by construction (the JS lane already had `call_eta`).
- Scratch stayed in `/tmp`; the only working-tree change is
  `bend2/comp.ts` (+26/−1) and this file.

## What is left

- 5 tests now compile and trap: `array_lent`, `array_map_loop`,
  `f32_hypot_gpu`, `family_field_hot`, `fork_after_call`. They never take the
  eta branch, so this is the *next* bug, not this one. `-ODebug` does not name
  the def through the wasm host, so the next step is a native (`zig build-exe`
  for the host) run to get a panic site, or bisecting `array_lent` (the
  smallest) by hand.
- 11 tests are the intrinsic group the issue excludes (`String.append` etc.).
- `WRONG` 5 and `NO_ORACLE` 8 are unchanged, as is the `expected type '…'`
  (4) group.
