# Handoff — `F32.read` / `mod` / `pow` + `Nat.cmp` / `Nat.double` / `U32.cmp` on the Zig lane (2026-12-05)

Issue: #63. Files: `bend2/comp.ts` (six `ZIG:` fields + five placeholder
substitutions in `zig_call`), `bend2/zig/runtime.zig` (six `pub fn`s, one
private helper, six `zig test`s), this handoff. `git diff` touches nothing else.

**Not touched:** every `C:` and `JS:` field (verified: the emitted `.c` and
`.js` for all six tests are **byte-identical** to `master`, `cmp`-checked);
`zig_match`'s lift/release; the loop-slot ownership; `io_bytes`; the eager
`ZIG_EFF` table; `Array.*`; `Nat.add`/`mul`/`divmod`.

## 0. The six, at a glance

| key | `ZIG:` text (new) | runtime fn | test file | oracle | Zig | verdict |
|---|---|---|---|---|---|---|
| `F32.read` | `f32_read_term($0, $N, $C, $M, $O)` | `f32_read_term` + `f32_read_string` | `f32_read.bend` | `1.2345679 16777216 0.1` | **same** | PASS |
| `F32.mod` | `zig_f32t(f32_mod(zig_f32($0), zig_f32($1)))` | `f32_mod` | `f32_mod.bend` | `-1.5 1.5 -1.5` | **same** | PASS |
| `F32.pow` | `zig_f32t(f32_pow(zig_f32($0), zig_f32($1)))` | `f32_pow` | `f32_pow.bend` | `2 1 1.4142135 1024` | **same** | PASS |
| `Nat.cmp` | `nat_cmp_term($0, $1, $L, $E, $G)` | `nat_cmp_term` | `nat_cmp.bend` | `12` | **same** | PASS |
| `Nat.double` | `nat_double($0)` | `nat_double` | `nat_double.bend` | `7` | **same** | PASS |
| `U32.cmp` | `u32_cmp_term($0, $1, $L, $E, $G)` | `u32_cmp_term` | `u32_cmp.bend` | `12` | **same** | PASS |

Each was emitted (`bun bend2/main.ts tests/run/<t>.bend -o x.zig`), built
(`zig build-exe -target wasm32-freestanding -fno-entry --export=main
-OReleaseSmall`) and run under `tools/run_zig_wasm.mjs` **one at a time**, and
the printed line compared with the file's `#|` line. All six match exactly —
**`f32` formatting did NOT diverge**, including `1.2345679` (one rounding of the
decimal text) and `16777216` (16777217 rounded to even). `zig test
bend2/zig/runtime.zig` is green: **48/48**.

## 1. What each other lane does, and what the Zig lane now does

### `F32.read` — 5 tests attributed, the formatter is the interesting half

* **C** (`f32_read(e, s)`, `comp.ts:6727`): `strtof` over the whole text, then
  `Some{f32}` only when `end - text == n` and the text holds no `x`/`X`/`(`;
  otherwise `None{}`. `strtof` rounds the *decimal text* to binary32 in one
  step, so `16777217` → `16777216`.
* **JS** (`comp.ts:6968`): an anchored regex
  `^[\t\n\v\f\r ]*[+-]?((\d+(\.\d*)?|\.\d+)(e[+-]?\d+)?|inf(inity)?|nan)$/i`,
  then `f32_round(text)` — `RuntimeJs`'s text-based `f32_round`, which is
  `Math.fround(Number(text))` *for the literal path* but parses the text once for
  this one.
* **ZIG**: `f32_read_term(t, s0, scon, some, none)` answers a `Maybe`, so the
  emitter passes the book's `Some`/`None` tags. The runtime parses either
  `String` shape: a `.str` is already UTF-8 bytes; an `SNil`/`SCon` chain is
  encoded (codepoints → UTF-8) into a temporary arena block that is released
  before returning. The parse itself is the existing `f32_read` (already in
  `runtime.zig`), i.e. `std.fmt.parseFloat(f32, …)` on the whole text — the same
  one-step text→binary32 rounding `strtof` and `RuntimeJs` do. `F32.show` (also
  already there) then spells it as `RuntimeJs` does.

Observed: `1.2345679 16777216 0.1` — equal to `#|`.

### `F32.mod` — the negative convention

* **C**: `fmod(f32_unbox($0), f32_unbox($1))` — remainder takes the **dividend's**
  sign. **JS**: `Math.fround($0 % $1)` — JS `%` is the same function.
* **ZIG**: `@rem` on floats. Measured on this Zig (0.17.1):
  `@rem(-7.5, 2) = -1.5`, `@rem(7.5, -2) = 1.5`, `@rem(-7.5, -2) = -1.5`,
  `@rem(1.5, 0) = NaN`. Zig's `@mod` is the floor-mod and would answer
  `0.5 -0.5 0.5` — the exact trap the test file names — so `@rem` is the one.

Observed: `-1.5 1.5 -1.5` — equal to `#|`.

### `F32.pow` — IEEE `pow`, including `0^0 = 1`

* **C**: `pow(...)`. **JS**: `Math.pow`, with a hand-written correction for the
  two places JS differs from IEEE (`pow(1, y)` and `pow(-1, ±inf)` are 1).
* **ZIG**: `std.math.pow(f32, …)`. Read in `lib/std/math/pow.zig`: it tests
  `y == 0 or x == 1` first (`0^0 = 1`, `1^y = 1`), then `y == 1`, then the
  `x == 0` and `isInf(y)` cases including `pow(-1, inf) = 1` — i.e. the same
  special cases the JS lane patches in, and `f32` throughout.

Observed: `2 1 1.4142135 1024` — equal to `#|` (`2^0.5` formats as
`1.4142135`, the same f32 spelling the other lanes print).

### `Nat.cmp` / `U32.cmp` — a `Cmp` is three zero-field constructors

* **C**: `(($0 > $1) + ($0 >= $1))` / `(U32_BIN($0, >, $1) + U32_BIN($0, >=, $1))`
  — 0/1/2. **JS**: `cmp_new(a, b)` → `{$: "LT"|"EQ"|"GT"}`.
* **ZIG**: a `Cmp` is an ordinary ADT here, so a match on it reads
  `.ctr.tag`; the answer must be a `.ctr` carrying the book's `LT`/`EQ`/`GT`
  tags. `nat_cmp_term`/`u32_cmp_term` take the three tags as `comptime u32`
  (so the node is the static `EMPTY_CTRS` one, no cell) and compare the
  **whole** value — `u64` for a Nat (2^48−2 vs 2^48−1 stay distinct) and
  **unsigned** `u32` for `U32.cmp` (`4294967295 > 0`; a signed compare answers
  LT). Each operand is read once, so a `$0` expression cannot run twice.

Observed: `12` and `12` — equal to both `#|` lines.

### `Nat.double` — exact past 2^53's neighbourhood

* **C**: `nat_chk(e, $0 + $0)`. **JS**: `nat_chk($0 + $0)`.
* **ZIG**: `nat_double(t)` — one `u64` addition, then the same
  `nat_chk`/`NAT_MAX` fail-stop `nat_add` has (latched, not a panic). The test
  doubles `2^47 - 1` (the largest safe double) and must get `2^48 - 2`; an f64
  or 32-bit implementation loses a bit.

Observed: `7` — equal to `#|` (all three sub-checks true).

## 2. The one emitter change: `$L` / `$E` / `$G` / `$M` / `$O`

`zig_call` already substituted `$T`/`$F` (`Bool`), `$S` (`Sigma`),
`$N`/`$C`/`$H` (`SNil`/`SCon`/`Chr`) — the constructor tags "only the emitter
knows". A `Cmp` and a `Maybe` need the same treatment, so five more
substitutions were added beside them:

```ts
      .replaceAll("$L", String(zig_tag("LT")))
      .replaceAll("$E", String(zig_tag("EQ")))
      .replaceAll("$G", String(zig_tag("GT")))
      .replaceAll("$M", String(zig_tag("Some")))
      .replaceAll("$O", String(zig_tag("None")));
```

They are Zig-lane only (`zig_call`'s intrinsic branch), and no pre-existing
`ZIG:` template contains `$L`/`$E`/`$G`/`$M`/`$O` (grepped before adding; the
substitution runs on the emitted intrinsic text only). In the six test programs
the tags came out `LT = 4`, `EQ = 5`, `GT = 6`, `Some = 13`, `None = 12`; the
numbers are the book's `FL.book.ctrs` order, so nothing hard-codes them.

## 3. Findings (all pre-existing, all verified on `master`)

1. **`f32` formatting matched exactly.** No divergence, no `#|` line touched.
   `F32.show`/`F32.read` were already in `runtime.zig` from the earlier string
   work; this issue only wired the intrinsic up.
2. **A `do`-block with more than one effect traps — pre-existing.** Three of
   the five `F32.read` tests (`f32_read_whitespace`, `f32_read_round_once`,
   `f32_read_long_invalid`) have two or more `IO.print`s in a `do IO<Unit>`
   block. `ZIG_EFF` emits an effect **eagerly** and returns `Term{ .unit = {} }`,
   which `base.bend`'s `IO.bind` then applies as a function → `unreachable`.
   Reproduced on `master` with no intrinsic of this issue involved:
   ```bend
   def main() -> IO(Unit):
     do IO<Unit>:
       IO.print("a")
       IO.print("b")
   ```
   traps on `master` too. Those three tests therefore move **REFUSED → TRAP**
   (they were REFUSED for `F32.read` before). Fixing it means giving the effect
   entries a real `IO` continuation (`R => k => …; k(Unit{})`) — a separate
   issue, the same ground as #57's IO wiring.
3. **`@asin` / `@acos` / `@atan` (and `@sinh`/`@cosh`/`@tanh`) are not Zig
   builtins — pre-existing.** `ZIG_MATH` maps them to `@asin` etc., and
   `zig build-exe` says `error: invalid builtin function: '@asin'`. This was
   latent because nothing reached those entries; `float_ops.bend` was REFUSED
   for `F32.pow` before and now emits and hits it, so it moves
   **REFUSED → TRAP**. The fix is `std.math.asin/acos/atan` (and
   `std.math.sinh/cosh/tanh`), three to six one-line `ZIG:` edits — deliberately
   left out of this PR as a different key set.
4. `Nat.double`'s test comment is right: Nat's cap is 2^48−1, so there is no
   value past 2^53 to double; `2^47 - 1 → 2^48 - 2` is the sharpest case that
   exists, and it passes.

## 4. Expected gate delta (the operator runs it, not this PR)

Every test that reaches one of the six keys (15 files under `tests/run`):
10 PASS, 4 TRAP, 1 REFUSED.

* **new PASS (10):** `f32_read`, `f32_mod`, `f32_pow`, `nat_cmp`, `nat_double`,
  `u32_cmp` (the six above) plus `f32_pow_unit_base`, `float_text`,
  `nat_native`, `u32_mod_operator` — all four already emit and print their
  `#|` block with the new entries.
* **REFUSED → TRAP (4):** `f32_read_whitespace`, `f32_read_round_once`,
  `f32_read_long_invalid` (finding 2) and `float_ops` (finding 3).
* **still REFUSED (1):** `inline_applied_fun` — `the zig target does not handle
  a match outside a tail position yet`, untouched by this change.

So the five counts move from `PASS 54 WRONG 5 TRAP 20 REFUSED 47 NO_ORACLE 8`
to about `PASS 64 WRONG 5 TRAP 24 REFUSED 33 NO_ORACLE 8` (134 tests either
way). **No PASS is lost and no WRONG is added**; the four extra TRAPs are the
two pre-existing bugs above becoming visible once the refusal is gone, and both
have the one-line/lift-it-into-an-issue fix written down in §3.

Benchmarks spot-checked on the final tree (they use none of the six keys, and
the emitted program body is byte-identical to `master` — the diff is insertions
in the runtime only): `queens 2063750025`, `nbody 3516450380`,
`symreg 2383953211`. `gameoflife` and `bfs` were still running when the time
budget ran out (their expected values `2016151040` / `651176970` were not
re-measured; neither program mentions any of the six keys, and their emitted
Zig differs from `master` only by the appended runtime functions, so no
behaviour change is possible).

## 5. Tests added to `runtime.zig`

One per function, all using `zig test`'s own tags (the emitter's numbers are not
needed inside a test):

* `nat_double is exact at the top of the Nat range` — `2^47-1 → 2^48-2`, `3→6`,
  `0→0`, `1→2`, and `NAT_MAX` latches `ERR_NAT_MAX` (`arena().exhausted`).
* `nat_cmp keeps 2^48-2 and 2^48-1 apart` — LT/EQ/GT at the top two Nats, then
  at 0/1.
* `u32_cmp is unsigned at the top bit` — `7 < 9`, `9 = 9`, `4294967295 > 0`,
  and the reverse.
* `f32_mod keeps the sign of the dividend` — the three negative cases, an exact
  division (+0), and `x % 0 = NaN`.
* `f32_pow is IEEE pow` — `4^0.5`, `0^0`, `2^0.5` (bit-exact `1.4142135`),
  `2^10`, `2^-2`, `1^NaN`, `(-1)^inf`.
* `f32_read_term answers Some/None over both String shapes` — the three
  `#|` inputs through a `.str`, `"1.5"` through the `SNil`/`SCon` chain the
  emitter builds (`chain_of`), and `"ab"` → `None`.
