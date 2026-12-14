# Step 9 first pass: the 18 untested parity keys — 2026-12-05

Issue #58. This pass writes tests only. `bend2/` is untouched
(`git diff bend2/` is empty). Every `#|` value below was taken from a lane
that ran the program — never guessed. For every key the C and JS lanes
**agree**; no disagreement to flag.

## The table

`#| value` is the literal `#|` line (several keys print a packed number or a
space-separated string; the comments in each test say what the digits mean).
`source lane` is the lane the value came from. `zig lane today` is
`bun bend2/main.ts tests/run/<key>.bend -o x.zig`.

| key | #| value | source lane | zig lane today |
|---|---|---|---|---|
| Array.atomic.add | `4294967295 0` | C + JS agree | REFUSED (emitter crash): `TypeError: undefined is not an object (evaluating 'it.C')` |
| Array.atomic.and | `4294967295 2147483648` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.cas | `7070709` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.exch | `11 22` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.fadd | `68`, `2448.25` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.fadd (rounding) | `16777216 16777216` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.max | `5 7 9 9` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.min | `5 5 9 7` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.or | `2147483648 4294967295` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Array.atomic.xor | `4294967295 0` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| F32.mod | `-1.5 1.5 -1.5` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| F32.pow | `2 1 1.4142135 1024` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| F32.read | `1.2345679 16777216 0.1` | C + JS agree | REFUSED (emitter crash): same `it.C` TypeError |
| Nat.cmp | `12` | C + JS agree | REFUSED: `the zig target does not handle the intrinsic Nat.cmp yet` |
| Nat.double | `7` | C + JS agree | REFUSED: `the zig target does not handle the intrinsic Nat.double yet` |
| U32.cmp | `12` | C + JS agree | REFUSED: `the zig target does not handle the intrinsic U32.cmp yet` |
| Map.bit | `322` | C + JS agree | REFUSED: `the zig target does not handle the intrinsic Map.bit yet` |
| U32.popcount | `320116` | C + JS agree | REFUSED: `the zig target does not handle the intrinsic U32.popcount yet` |
| U32.pow | `1`, `4077925001`, `0`, `1989099521`, `4294967295`, `1431689789`, `7` | C + JS agree | REFUSED: `the zig target does not handle the intrinsic U32.pow yet` |

## The tests, and the trap each one hits

| key | file | trap |
|---|---|---|
| Array.atomic.add | `tests/run/array_atomic_add.bend` | cell at `4294967295`, add 1 → old `4294967295`, cell `0` |
| Array.atomic.and | `tests/run/array_atomic_and.bend` | all bits set, and only the top bit → old `4294967295`, cell `2147483648` |
| Array.atomic.or | `tests/run/array_atomic_or.bend` | only the top bit set, or the low 31 → cell `4294967295` |
| Array.atomic.xor | `tests/run/array_atomic_xor.bend` | all bits set, xor the maximum → cell `0` |
| Array.atomic.min | `tests/run/array_atomic_min.bend` | both orderings (5 vs 7 keeps, 9 vs 7 stores); a swapped compare gives `5 7 9 9` |
| Array.atomic.max | `tests/run/array_atomic_max.bend` | both orderings; a swapped compare gives `5 5 9 7` |
| Array.atomic.exch | `tests/run/array_atomic_exch.bend` | old value returned (`11`), cell holds the new (`22`) |
| Array.atomic.cas | `tests/run/array_atomic_cas.bend` | **failure path first** (expect 5, cell 7, no write), then the success path |
| Array.atomic.fadd | `tests/run/array_atomic_fadd.bend` | pre-existing 16-thread exact-quarter test (kept) |
| Array.atomic.fadd | `tests/run/array_atomic_fadd_rounding.bend` | `2^24 + 1` is not f32-representable: a binary64 add answers `16777217` |
| F32.mod | `tests/run/f32_mod.bend` | negative dividend/divisor: `-1.5 1.5 -1.5` (floor-mod would be `0.5 -0.5 0.5`) |
| F32.pow | `tests/run/f32_pow.bend` | fractional exponent `4^0.5`, irrational `2^0.5`, and `0^0 = 1` |
| F32.read | `tests/run/f32_read.bend` | `1.23456789012345` → `1.2345679`, `16777217` → `16777216`, `0.1` |
| Nat.cmp | `tests/run/nat_cmp.bend` | LT/EQ/GT at the two largest Nats (`2^48-2`, `2^48-1`) |
| Nat.double | `tests/run/nat_double.bend` | largest safe double (`2^47-1` → `2^48-2`), plus 3 and 0 |
| U32.cmp | `tests/run/u32_cmp.bend` | LT/EQ/GT including `4294967295 > 0` (a signed compare flips it) |
| Map.bit | `tests/run/map_bit.bend` | bit set, bit cleared, and the empty key, with the key returned intact |
| U32.popcount | `tests/run/u32_popcount.bend` | zero, all set, one bit, alternating mask: `0 32 1 16` |
| U32.pow | `tests/run/u32_pow.bend` | exponent 0, exponent 1, and `2^4096` / `3^4096` wrapping |

## Findings

1. **The 12 counted gaps crash instead of refusing by name.** The
   `C && JS && !ZIG` keys reach `zig_expr`'s `App` case, where
   `const it = intr_of(m.t.k)!` is `undefined` on the Zig target and the very
   next line reads `it.C` (`bend2/comp.ts:3477`). So the emitter dies with a
   `TypeError`, not with `the zig target does not handle the intrinsic <k>
   yet`. That is one guard, and it is the first thing the fix pass should do:
   it turns 12 opaque crashes into 12 named refusals.
2. **The 6 one-lane keys already refuse by name.** `Nat.cmp`, `Nat.double`,
   `U32.cmp`, `Map.bit`, `U32.popcount`, `U32.pow` never reach the crash (they
   are dispatched through `zig_def`, which checks `OPERATIONS[k] &&
   !intr_of(k)` first). Each is therefore a one-line `ZIG:` template away —
   no crash fix needed for them.
3. **`f32` formatting is not a problem here.** All three float tests agree
   byte-for-byte between C and JS, including `1.4142135` (`F32.pow`),
   `1.2345679` / `0.1` (`F32.read`) and `-1.5` (`F32.mod`). No formatting
   mismatch to report.
4. **The `Nat.double` "past 2^53" trap is not expressible.** `NAT_IMM` is
   `2^48 - 1` (`bend2/comp.ts:4271`) and a `Nat` literal may be at most
   `4294967295n`, so no `Nat` value reaches `2^53` and no f64 lane can lose a
   bit there. The test uses the largest safe double (`2^47 - 1` → `2^48 - 2`)
   and asserts it with `Nat.is_eq`, which still catches a 32-bit or
   overflowing double. `Nat.cmp` likewise uses `2^48 - 2` / `2^48 - 1`.
5. **Two of the 18 already had tests at HEAD.** `tests/run/array_atomic_fadd.bend`
   and `tests/run/u32_pow.bend` existed (both run on C, JS and the wasm gate).
   The fadd test only used exact quarters, so it could not see a rounding
   error; `array_atomic_fadd_rounding.bend` is the new trap. `u32_pow.bend`
   gained one exponent-1 line (`#|7`); its other six lines are unchanged.
   `tests/run/array_fork.bend` also calls every atomic, but the Zig gate
   attributes only the first refusal per test, which is why the coverage
   report still showed a zero for each key.

## Grouping (the input to the fix pass)

```
REFUSED, emitter crash (it.C)   12   Array.atomic.add and .and .cas .exch
                                     .fadd .max .min .or .xor
                                     F32.mod F32.pow F32.read
REFUSED, named                  6   Nat.cmp Nat.double U32.cmp
                                     Map.bit U32.popcount U32.pow
WRONG                           0
TRAP                            0
PASS                            0
```

**Fix order this implies**

1. **One fix, twelve keys:** guard the `App` path in `zig_expr` so a missing
   `intr_of` dies with the named refusal instead of reading `it.C`. After that
   the 12 are ordinary named refusals.
2. **Parallel group A — the 9 atomics** (`Array.atomic.*`): one `ZIG:`
   template family over the Array op table. `add/and/or/xor/min/max/exch/cas`
   share the same shape (old value out, array back); `fadd` differs only in
   `f32`.
3. **Parallel group B — the 3 F32 keys:** `F32.mod`, `F32.pow`, `F32.read`.
   `mod` needs the `fmod` sign convention, `pow` needs the `0^0`/fractional
   cases, `read` needs a single binary32 rounding. Independent of group A.
4. **Parallel group C — the 6 one-liners:** `Nat.cmp`, `Nat.double`,
   `U32.cmp`, `Map.bit`, `U32.popcount`, `U32.pow`. No crash fix needed;
   each is a `ZIG:` field on an existing `OPERATIONS` row. `Map.bit` is the
   only one with a pair result and a string argument, so it is the largest of
   the six.

## Reproduce a value

```bash
cd workspace/bend2zig/bend
mkdir -p /tmp/exp
bun bend2/main.ts tests/run/array_atomic_cas.bend -o /tmp/exp/x.c
zig build-exe /tmp/exp/x.c --cache-dir /tmp/zc --global-cache-dir /tmp/zgc \
  -OReleaseSmall -femit-bin=/tmp/exp/x -lc
/tmp/exp/x
bun bend2/main.ts tests/run/array_atomic_cas.bend -o /tmp/exp/x.mjs
# the pure main is exported as "main.out"; call it
node -e 'const m=await import("/tmp/exp/x.mjs");process.stdout.write(String(m.default["main.out"]()))'
```
