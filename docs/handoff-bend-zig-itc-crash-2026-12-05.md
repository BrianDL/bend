# The `it.C` emitter crash — 2026-12-05

Issue #52. The gate's second-largest unattributed bucket, `TypeError: undefined
is not an object (evaluating 'it.C')` (8 when filed, 10 after #59 cleared the
`String.*` refusals that were hiding two of them), is **gone**. The fix is one
guard in `bend2/comp.ts`; the runtime and the other lanes are untouched.

## The stack that named the line

Emitted one failing test on its own:

```
bun bend2/main.ts tests/run/f32_read_long_invalid.bend -o /tmp/x.zig
TypeError: undefined is not an object (evaluating 'it.C')
```

The CLI prints only the message (`book_err` turns a non-`Bend.Err` into
`String(e)`), so the same book was driven straight through `Comp.zig_lib` to
get the stack:

```
TypeError: undefined is not an object (evaluating 'it.C')
    at zig_expr  (bend2/comp.ts:3493:38)
    at map       (native:1:11)
    at zig_call  (bend2/comp.ts:3601:19)
    at map       (native:1:11)
    at zig_call  (bend2/comp.ts:3601:19)
    at map       (native:1:11)
    at zig_call  (bend2/comp.ts:3601:19)
    at zig_step  (bend2/comp.ts:3403:41)
    at zig_lam   (bend2/comp.ts:3439:16)
    at zig_step  (bend2/comp.ts:3403:41)
```

Line 3493 was, inside `zig_expr`'s intrinsic branch:

```ts
const it = intr_of(m.t.k)!;                     // ← `!`: the lie
return zig_call(sc, m.t.k, it.C === null ? … : m.args);
```

`intr_of` returns `undefined` on purpose: it answers "is this op available on
*the lane being emitted*", and for Zig that is `it.ZIG !== undefined`. An op
with only `C` (`F32.read`, `F32.mod`, `F32.pow`, `Array.atomic.*`, `Map.*`,
`U32.pow`, `Nat.cmp`, `Array.clone`) or only `JS` is deliberately not
available, so `intr_of` says undefined. The `!` then handed `undefined` to the
`.C` read, and Bun reported exactly `it.C`.

So this was not a missing feature and not a table entry that was missing: the
Zig lane read a **C-lane field on a lane-filtered lookup**. `C === null` is a
property of the op (an Array op laid out by element), not of the lane, but the
value it was read from had already been narrowed away.

## The fix

`bend2/comp.ts`, `zig_expr`, 10 lines:

```ts
// `intr_of` answers undefined when this lane has no `ZIG` text for
// the op; reading `.C` off that undefined was the #52 crash. Name
// the refusal instead, and read `.C` only once there is an entry.
const it = intr_of(m.t.k);
if (it === undefined) {
  return die(`the zig target does not handle the intrinsic`
    + ` ${m.t.k} yet`);
}
return zig_call(sc, m.t.k, it.C === null ? [...m.args,
  Bend.Lit("U32", lay_arr(lay_el(m.all[0])).lgs)] : m.args);
```

The refusal text is the one the lane already uses (`zig_call`, `zig_def`), so
the gate groups these with the existing intrinsic refusals instead of inventing
a new cause. Nothing else in `comp.ts` reads `.C` on the Zig lane: the other
three sites are `has()` (`t === "c"` only), `emit_intr` (the C lane, reached
only after `intr_of` said yes) and `js_expr` (the JS lane, and it uses `?.`).

Deliberately **not** changed: `zig_call`'s fall-through when `intr_of` is
undefined. A name in `OPERATIONS` without `ZIG` may still be a real `base.bend`
def the lane can run (`Map.bit`, `U32.pow` are), so refusing there would move
three already-`REFUSED` tests' cause from `a match with no scrutinee slot yet`
to an intrinsic refusal without changing any verdict. The crash site is the
only place that dereferenced the lane-filtered lookup.

## The ten tests, individually

All ten were crashes at `HEAD`; all ten are now `REFUSED` with the named cause:

| test | new verdict | evidence |
| --- | --- | --- |
| `array_atomic_fadd` | REFUSED | `the zig target does not handle the intrinsic Array.atomic.fadd yet` |
| `array_fork` | REFUSED | `the zig target does not handle the intrinsic Array.atomic.min yet` |
| `array_redirect_race` | REFUSED | `the zig target does not handle the intrinsic Array.atomic.add yet` |
| `f32_pow_unit_base` | REFUSED | `the zig target does not handle the intrinsic F32.pow yet` |
| `f32_read_long_invalid` | REFUSED | `the zig target does not handle the intrinsic F32.read yet` |
| `f32_read_round_once` | REFUSED | `the zig target does not handle the intrinsic F32.read yet` |
| `f32_read_whitespace` | REFUSED | `the zig target does not handle the intrinsic F32.read yet` |
| `float_ops` | REFUSED | `the zig target does not handle the intrinsic F32.mod yet` |
| `float_text` | REFUSED | `the zig target does not handle the intrinsic F32.read yet` |
| `u32_mod_operator` | REFUSED | `the zig target does not handle the intrinsic F32.mod yet` |

Six distinct causes, ten tests: `F32.read` 4, `F32.mod` 2, `F32.pow` 1,
`Array.atomic.fadd` 1, `Array.atomic.min` 1, `Array.atomic.add` 1. Each names
a `ZIG` entry that does not exist yet, so step 2 (intrinsic coverage) now has a
worklist with the tests already attributed.

## Verification (emit stage, all 117 tests)

The gate was not run here, per the brief. Instead every `tests/run/*.bend` was
emitted with `HEAD:bend2/comp.ts` and with the fix, and the outputs compared:

```
baseline: 80 emitted, 10 logs `TypeError: … 'it.C'`, 27 other refusals
after:    80 emitted,  0 logs `TypeError`,            37 named refusals
```

* **Every one of the 80 emitted `.zig` files is byte-identical** to its
  `HEAD` emission (`cmp` clean, 0 differences).
* **Every non-crashing test's refusal message is unchanged** (log `cmp` clean).
* The five goldens emit byte-identically too, so their hashes cannot move:
  `queens` `2063750025`, `nbody` `3516450380`, `symreg` `2383953211`,
  `gameoflife` `2016151040`, `bfs` `651176970`.

Because the emitted bytes and the refusal messages are the only inputs to the
gate's verdicts, the expected summary is unchanged:

```
PASS 54  WRONG 5  TRAP 20  REFUSED 30  NO_ORACLE 8
```

with the `TypeError` cause line replaced by the six intrinsic causes above.

## What is left

The ten are now queued, not hidden. Their real fix is `ZIG` text for
`F32.read`, `F32.mod`, `F32.pow` and `Array.atomic.{fadd,min,add}` (the other
`Array.atomic.*`, `Map.msb.u`, `Map.bit.u`, `U32.popcount`, `U32.pow`,
`Nat.cmp`, `Array.clone` sit in the same gap). That is step 2 of the plan and
starts from a lookup that no longer reads `.C` on a lane that has none.
