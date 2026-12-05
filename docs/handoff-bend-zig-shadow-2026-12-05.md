# Handoff — emitted Zig name collisions (2026-12-05)

Issue: #80. Files: `bend2/comp.ts` (`zig_match`, `zig_def`), this handoff.
`bend_entry`/`zig_entry`, `ZIG_EFF`, `zig_expr`'s `Mat` case and the `U32{w}`
`Ctr` path are untouched, as are C and JS emission.

## 1. What was wrong

`name_local` mints `_<base>_<n>` from a per-`Scope` `fresh` counter. That is
already a counter suffix, but two Zig sites reset the counter when they open a
nested scope:

```ts
const fx = { ...sc, fresh: new Map() };   // zig_match's arm
const fx = { ...sc, fresh: new Map() };   // zig_def's loop arm
```

So the first binder in every arm was `_p_0` again, even when an enclosing
scope had already declared `_p_0`. Zig refuses a local that shadows an
enclosing local or a function parameter. The three failures were exactly that:

- `sieve_eratosthenes` — a `Let` inside a `blk:` reusing a `Let`/loop-arm
  name from the enclosing block (the `Let` case);
- `matrix_multiply_array` — a `Let` reusing a loop-arm parameter name (the
  parameter case);
- `family_arg_hot` — a `Let` reusing a function parameter name (the parameter
  case).

The `Ctr` arm's field binders (`${s}_f${j}`) derive from the scrutinee's
already-unique name, so inheriting the counter fixes those too.

## 2. The fix

One scheme, applied uniformly: **a single monotone counter per def, inherited
by every nested scope**. The two `fresh: new Map()` resets are gone; an arm
now shares the enclosing def's counter.

```ts
// zig_match's arm
const fx = sc;   // was { ...sc, fresh: new Map() }

// zig_def's loop arm
const fx = sc;   // was { ...sc, fresh: new Map() }
```

Every binder still goes through the same `name_local` call — `Let` binders
(`zig_expr`'s `Let` and `zig_open`), `Lam` slots (`zig_func`), and the
`zig_def` parameter list — so all three kinds get distinct suffixes.

**Why the counter and not reuse of the outer constant.** Reuse is only sound
when it is the *same* binder. In `sieve_eratosthenes` the inner binder is
`+p = {p0 : U32}`: a new box with its own owner, not the parameter `p0`. The
emitter sees the flattened term graph and `FL.names`, where deciding binder
identity reliably (especially across `+`/`Many` and closure captures) is
fragile. A def-wide counter makes every binder distinct by construction, has
no aliasing hazard, and needs no per-binder identity test. Sibling arms now
get different numbers, which is harmless: the names are local and internal.

## 3. The emitted lines, before and after

`sieve_eratosthenes` (the `Let` case; the second error, `_mult_0`, is fixed by
the same change):

```zig
// before
const _p_0 = _p_0;
const _mult_0 = _mult_0;
// after
const _p_1 = _p_0;
const _mult_1 = _mult_0;
```

`matrix_multiply_array` (the parameter case):

```zig
// before
const _a2_0 = _wd_0_f0;
const _a2_0 = _wa_0_f0;
// after
const _a2_2 = _wd_0_f0;
const _a2_1 = _wa_0_f0;
```

`family_arg_hot` (the parameter case):

```zig
// before
const _c_0 = _c_0_f0_f2;
// after
const _c_1 = _c_0_f0_f2;
```

## 4. Verification

All three now emit, compile and run:

| test | printed | oracle |
| --- | --- | --- |
| `sieve_eratosthenes` | `11` | `#|11` |
| `matrix_multiply_array` | `3825` | `#|3825` |
| `family_arg_hot` | `29` | `#|29` |

- **C and JS emission byte-identical**: every `tests/run/*.bend` emitted to
  `.c` and `.mjs` with the working tree and with a `git archive HEAD` tree;
  `cmp` found no difference.
- **No new Zig compile error**: every `tests/run/*.bend` was emitted and
  `zig build-exe`d. The only build failure is `float_ops`
  (`invalid builtin function: '@asin'`), which fails identically on the
  pristine tree. Emitter accept/refuse sets are identical to pristine.
- `zig test bend2/zig/runtime.zig`: all 63 tests passed.

Expected gate movement: the three were `TRAP` (build failures) and now pass,
so `PASS` 83 → 86 and `TRAP` 12 → 9. The gates were left to the operator.
