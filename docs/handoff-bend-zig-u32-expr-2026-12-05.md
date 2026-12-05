# Handoff — #78: `U32{w}` in expression position loses `w`

**Verdict: the diagnosis in the issue is right, but the loss does not happen in
`zig_ctrn`, `zig_lam` or `call_eta`. It happens in `zig_match`'s word-row
branch, which passed the arm's binder no field at all, so the binder lambda was
never applied and `zig_lam` printed it as a closure value.** The `Ctr` path
then had to learn the same thing the row did: in this lane a word is a `u32`,
so `U32{w}` is the scalar, not a heap node.

Fixed in `bend2/comp.ts` (two places, 36 +/− 11 lines). `f32_read_round_once`
now prints the 7+5 patterns.

## 1. The emitted Zig, before

`bits` (`tests/run/f32_read_round_once.bend`) is

```
def bits(m: Maybe<&2, F32>) -> U32:
  match m:
    case None{}:      0
    case Some{F32{w}}: U32{w}
```

At HEAD the `Some` arm was emitted as **a closure creation, with `w` not
captured at all** — the exact expression the issue asks for:

```zig
fn bend_bits__body(_m_0: Term) Term {
    switch (_m_0.ctr.tag) {
        12 => {
            heap_release(_m_0);
            return Term{ .u32 = 0 };
        },
        13 => {
            heap_release(_m_0);
            {
                return zig_clo_env(zig_lam_4, &.{});   // <-- the whole arm
            }
        },
        else => unreachable,
    }
}
...
fn zig_lam_4(env: *anyopaque, x: Term) anyerror!Step {
    _ = env;
    return .{ .value = zig_ctrn(22, &.{x}) };          // x => U32{x}
}
```

`zig_clo_env(zig_lam_4, &.{})` is `x => U32{x}` with **no environment**: the
match's field (`F32{...}`) was never handed to the arm, so `w` is the lambda's
own parameter and nothing is captured. `zig_u32` then reads `.u32` off a
`.clo` union — the value `5` — which is the row of fives.

The `5` is the *closure*, not the F32: the arm never ran.

## 2. Where it actually breaks — `zig_match`, not `zig_ctrn`/`zig_lam`/`call_eta`

`mat_rows` (`mat_lits`) returns word rows for **every** `W32` ADT, so a
*constructor* pattern on `F32`/`U32` (`case F32{w}`) arrives in `zig_match`'s
rows branch as a row whose arm is the binder lambda `w => U32{w}` and whose
`flds` is 1. The JS lane builds that field:

```js
// js_match, the row's fields
adt.k === "Nat" ? [`(${s} - ${v})`].slice(0, f)
: f === 1 ? [wd(b)] : [wd(b) + "[\"head\"]", wd(b + 1)].slice(0, f)
```

The Zig lane built it for `Nat` only and passed `[]` for `U32`/`F32`:

```ts
const fs = adt.k === "Nat"
  ? [`Term{ .nat = ${word} - ${val} }`].slice(0, flds) : [];
```

With no field in `args`, `zig_func` sees a `Lam` with `args.length === 0` and
`fun_live(...)` true, and emits `return ${zig_expr(...)}` — i.e. `zig_lam`.
So `zig_lam` is the *printer* of the bug, not its cause; `call_eta` and
`zig_ctrn` are not involved (the arm is not a partial application, and the
`zig_ctrn` inside `zig_lam_4` is the correct shape for a WCon-chain word, just
unreachable because the chain never arrives).

Why `U32{w}` sometimes looked fine: `arm_self`'s self-elimination rewrites
`case U32{w}: U32{w}` to the scrutinee itself, so the identity case never
reached `zig_expr`'s `Ctr` path at all. Only a body that builds a wrapper from
a *different* scrutinee (`Some{F32{w}}: U32{w}`) exposes it.

## 3. The fix — shared across the W32 wrappers

**(a) `zig_match`, the row's field.** A `U32`/`F32` row now hands out the word:

```ts
const fs = adt.k === "Nat"
  ? [`Term{ .nat = ${word} - ${val} }`].slice(0, flds)
  : [`Term{ .u32 = ${word} }`].slice(0, flds);
```

`word` is already `f32_bits(s.f32)` for an `F32` and `s.u32` for a `U32`, so one
line covers both. A **literal** row (`case 5:`) has `flds === 0`
(`mat_lits` hardcodes 0 for a 32-bit hit), so its `fs` stays empty and literal
matches emit byte-identically to before — the probe below checks that.

**(b) `zig_expr`'s `Ctr` path.** A wrapper whose field is not a literal chain is
the scalar, not `zig_ctrn`:

```ts
if (x.k === "U32" || x.k === "F32") {
  const f32 = x.k === "F32";
  const u = Bend.u32_from_term(x, f32 ? "F32" : "U32");
  const w = u !== null ? String(u) : zig_word(sc, x);
  if (w !== null) {
    return f32 ? `Term{ .f32 = f32_from_bits(${w}) }`
      : `Term{ .u32 = ${w} }`;
  }
}
```

`zig_word` reads the one field with the runtime's own reader,
`zig_u32(<field>)`. This is the invariant `runtime.zig` already states
(`word_to_u32` / `u32_to_word` are "deliberately NOT ported … `Term.u32` is
already a `u32`, so there is no chain to walk and no chain to build"): a
`U32`/`F32` term is a scalar everywhere else in the lane (`mat_rows` reads
`${s}.u32`, every intrinsic goes through `zig_u32`), so the constructor must
produce one too.

**Is it shared?** Yes for the W32 class, and it is not a `U32`-only patch:

* the row fix is keyed on `WORDS[adt.k] === W32`, so `U32` and `F32` share it
  (and any future `W32` wrapper), not on the name;
* the `Ctr` fix is one branch for both wrappers;
* `I32` **does not exist** in this tree — `grep -rn '\bI32\b' --include=*.bend
  --include=*.ts` is empty, and `base.bend` declares only `U32` and `F32` as
  `Data` wrappers over `Word(32n)`. So "check `I32` the same way" has no
  witness; the shared branch above is where it would land if a third `W32`
  wrapper is ever added.

## 4. The emitted Zig, after

```zig
fn bend_bits__body(_m_0: Term) Term {
    switch (_m_0.ctr.tag) {
        12 => {
            heap_release(_m_0);
            return Term{ .u32 = 0 };
        },
        13 => {
            const _m_0_f0 = _m_0.ctr.flds[0];
            heap_retain(_m_0_f0);
            heap_release(_m_0);
            {
                _ = Term{ .u32 = f32_bits(_m_0_f0.f32) };
                const _w_0 = Term{ .u32 = f32_bits(_m_0_f0.f32) };
                return Term{ .u32 = zig_u32(_w_0) };
            }
        },
        else => unreachable,
    }
}
```

No closure, `w` is the F32's word, and the wrapper is the scalar `u32` term.
(The `_ = …;` discard is the `Nat` row's existing pre-line, kept uniform; the
two lines are the same pure expression.)

`zig test bend2/zig/runtime.zig`: **All 63 tests passed.**

## 5. The probe — `F32` and `U32` in expression position

`/tmp/p78/probe.bend` (scratch, not in the repo) — one shape per line, all
through `U32.show`:

| shape | expression position | HEAD | after |
|---|---|---|---|
| `case U32{w}: U32{w}` | `U32{w}` (self-eliminated) | `return _x_0;` | `return _x_0;` |
| `case F32{w}: U32{w}` | `U32{w}` from an `F32`'s word | **closure**, build error | `1069547520` |
| `case 5:` / `case _:` | literal rows, no binder | `7` / `9` | `7` / `9` |
| `case U32{w}: Some{U32{w}}` | wrapper inside a ctor | `42` (self-elim.) | `42` |
| `case U32{w}: F32{w}` | `F32{w}` from a `U32`'s word | **closure**, build error | `1069547520` |

Printed, after: `42 1069547520 7 9 42 1069547520`.

At HEAD the probe **did not build**: three `error: unused function parameter`
on the three defs whose arm became a closure (`bend_f32id__body`,
`bend_f32bits__body`, `bend_f32from__body`) — the scrutinee is unused because
the arm ignores it. That is the same defect showing up as a compile error
instead of a wrong value. `f32id` (an `F32` in expression position) and
`f32from` (an `F32` built in expression position) were both broken, and both
are fixed by the same two lines; `lit` was never broken and is unchanged.

## 6. Verification

* `tests/run/f32_read_round_once.bend`, emitted, compiled
  (`wasm32-freestanding`, `-OReleaseSmall`) and run under
  `tools/run_zig_wasm.mjs`:

  ```
  1065353215 1065353217 1266679808 2139095039 2139095040 1 3212836863
  1065353215 1065353217 1266679808 2139095039 1
  ```

  which is the `#|` oracle, byte for byte (7 patterns / 5 patterns).
* **C and JS emission byte-identical**: every `tests/run/*.bend` emitted to
  `.c` and `.mjs` in the working tree and in a pristine `git archive HEAD`
  tree — 134 tests, 268 outputs, **0 differences** (plus identical stderr for
  the 8 tests that refuse to emit). Nothing in `compile_book` / `js_lib` is
  touched.
* **Blast radius on Zig emission**: the same 134 tests emitted to `.zig` in
  both trees — 103 emit on both sides, and exactly **one** file differs:
  `f32_read_round_once.zig`. Every other emitted Zig program is unchanged, so
  no other verdict can move.
* `zig test bend2/zig/runtime.zig` → 63/63.
* Not run, by instruction: `gates/zig_local.ts`, `gates/coverage.ts`, and the
  benchmarks. `PASS`/`WRONG` are therefore the operator's numbers; the
  emitted-Zig diff above says only the target test can move, from `WRONG` to
  `PASS`.

## 7. Left alone, on purpose

* `bend_entry` / `zig_entry` / `ZIG_EFF` / every `ZIG:` intrinsic entry.
* The `WCon`-chain case: `U32{w}` where `w` is a real bit chain
  (`U32{Word.zero(32n)}`) still cannot work in this lane — there is no
  `word_to_u32` here by design. It was wrong before (a `.ctr` whose `.u32` is
  read) and is wrong after (a `.u32` read off a `.ctr`); neither is a
  regression, and no test in `tests/run` does it.
* The `_ = <field>;` pre-line is the `Nat` row's existing idiom, kept as is.
