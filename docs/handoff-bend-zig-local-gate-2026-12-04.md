# Handoff — #44 `gates/zig_local.ts`: a local Zig gate over `tests/run/`

Issue: #44. Files changed: `gates/zig_local.ts` (new) and this handoff.
**Nothing in `bend2/`, `tests/` or `gates/test.ts` was touched.** No test
expectation or emitted `.zig` was patched. All scratch is under a fresh
`/tmp/bend-zig-local-*` directory and is removed at the end; `git status` shows
only the new gate and this file.

## What it measures

```
bun gates/zig_local.ts [glob]
```

Every `tests/run/*.bend`, sorted, in a four-worker pool. For each test:

1. The oracle is the test's block of `#|` lines (AGENTS.md and `gates/test.ts`
   define the block as the expected run output; 30 files have more than one
   `#|` line, so using only the last line would turn every multi-line answer
   into `WRONG`).
2. Emit `.zig`; compile it with
   `zig build-exe … -target wasm32-freestanding -fno-entry --export=main
   -OReleaseSmall --cache-dir <tmp> --global-cache-dir <tmp>`; run it under
   `tools/run_zig_wasm.mjs`.
3. Run the JS lane:
   - a **pure main** (`def main() -> U32:`, `-> Nat:`, …) is the default
     export's `main` in `-o x.mjs`; the wasm host reports the value `main()`
     returned, and `-o x.js` prints the `#|` form;
   - an **IO main** (`def main(): IO(Unit)`) has no `main` in the `.mjs`
     default export, so its JS lane is the full `.js` program, which prints the
     `#|` block.
4. Compare the Zig value with the oracle and with JS.

Each test gets its own 30 s budget across emit, compile and both lanes. A
timeout is `TIMEOUT` and never stops the sweep. Every other failure is caught
per test and recorded; the summary prints last.

### The five verdicts

| verdict | meaning |
|---|---|
| `PASS` | zig == `#|` and zig == JS |
| `WRONG` | it ran and returned a different value |
| `TRAP` | it compiled and ran, then trapped; **or** the Zig build failed, with the compiler's first `error:` line as evidence |
| `REFUSED` | the emitter named what it cannot do (or crashed before writing `.zig`) |
| `NO_ORACLE` | no `#|` line, a checker/runtime failure transcript instead of a value, or the JS lane itself failed |

A build failure is never collapsed into `WRONG`: a failed emit is `REFUSED`,
and a failed `zig build-exe` is `TRAP` with the first `error:` line.

## Result on HEAD

`HEAD` = `991ca06`, 2026-12-04. Command: `bun gates/zig_local.ts`.
Wall time: **under a minute** (44 s in the recorded run, 51 s on a rerun with
a cold cache; well under the 15-minute budget).

```
PASS 43  WRONG 6  TRAP 10  REFUSED 50  NO_ORACLE 8
```

That is all 117 `tests/run/*.bend` (the directory has 119 entries; two are the
foreign `list_rebox_sum.c` / `.js`). A second run is byte-identical to the
first (`diff` clean), so the verdicts and evidence are deterministic.

Examples of each verdict:

```
PASS      word_bitwise_literals  zig="11" js="11" want="11"
PASS      beta_nested_redex      zig="6" js="6" want="6n" printed="6n"
WRONG     array_size             zig="16000" js="16081" want="16081"
TRAP      sieve_eratosthenes     x.zig:2109:27: error: local constant '_p_0' shadows local constant from outer scope
TRAP      unsafe_forward         run_zig_wasm: main trapped: unreachable
REFUSED   map_set_ops            Error: the zig target does not handle the intrinsic String.eq yet
NO_ORACLE array_bounds_000       the #| block is a failure transcript, not a value: "SOME PROOFS FAIL"
```

The eight `NO_ORACLE` are the six `SOME PROOFS FAIL` slab/bounds witnesses
(`array_bounds_000`, `array_bounds_001`, `array_slab`, `array_struct_swap`,
`binop_probe_split`, `gfx_ppm_codec`) and the two `nat_overflow*` programs whose
`#|` block is an expected `bend: …` + `exit 1` transcript. They are not value
oracles, so they are not counted against the Zig lane.

## Sanity check against the ten manual tests

Seven of the ten are in `tests/run`; the gate reports them as follows:

| test | manual run said | gate says |
|---|---|---|
| `word_bitwise_literals` | PASS exp=11 | `PASS zig="11" js="11"` |
| `float_arithmetic` | PASS exp=8 | `PASS zig="8" js="8"` |
| `sieve_eratosthenes` | BUILD_ERROR (`_p_0` shadows) | `TRAP` with that first `error:` line |
| `map_bit_native` | EMIT_FAIL | `REFUSED` — partial application |
| `map_set_ops` | EMIT_FAIL | `REFUSED` — intrinsic `String.eq` |
| `string_algorithms` | EMIT_FAIL | `REFUSED` — intrinsic `String.append` |
| `list_string_lookups` | EMIT_FAIL | `REFUSED` — intrinsic `String.append` |

The other three are outside the default `tests/run` sweep
(`intrinsic_arg_layout` and `intrinsic_nullary_arg` are in `tests/reg`,
`random_u32` is in `tests/io`). A glob that matches nothing under `tests/run`
is looked up under `tests/`, so they can be checked on demand with the same
gate:

```
$ bun gates/zig_local.ts 'intrinsic_arg_layout*'
REFUSED   intrinsic_arg_layout  Error: the zig target does not handle a partial application yet

$ bun gates/zig_local.ts 'intrinsic_nullary_arg*'
REFUSED   intrinsic_nullary_arg  Error: the zig target does not handle a partial application yet

$ bun gates/zig_local.ts 'random_u32*'
REFUSED   random_u32  Error: the zig target does not handle a partial application yet
REFUSED   random_u32_js_fail  Error: crypto_broken needs the native (cpu) tier
```

Inside `tests/run`, that class is represented by 17 `REFUSED` tests, including
`map_bit_native`, `u32_pow`, `literal_sugar`, `array_lent` and `closures_hof`.
So the acceptance condition holds: `word_bitwise_literals` is `PASS`, and
`intrinsic_arg_layout` itself reports `REFUSED` (as does its class in the full
sweep).

## Top causes of non-PASS, grouped by count

Exact gate causes (74 non-PASS):

| count | cause |
|---:|---|
| 17 | `the zig target does not handle a partial application yet` |
| 10 | `the zig target does not handle the intrinsic String.append yet` |
| 8 | failure-transcript oracle (`NO_ORACLE`) |
| 7 | emitter `TypeError: undefined is not an object (evaluating 'it.C')` |
| 6 | `IO.args needs the native (cpu) tier` |
| 6 | zig value differs (`WRONG`: 5 from `#|`, 1 from JS) |
| 4 | `IO.now needs the native (cpu) tier` |
| 4 | compiler type: `expected type 'fn () x.Term', found 'fn (x.Term) x.Term'` |
| 3 | `run_zig_wasm: main trapped: unreachable` |
| 3 | local constant shadows outer scope (2 function parameter, 1 local) |
| 2 | `the zig target does not handle the intrinsic String.eq yet` |
| 1 each | `String.contains`, `String.length`, `Nat.cmp`, `match outside a tail position` |

The same data grouped into causes with one name:

| count | grouped cause |
|---:|---|
| **17** | **partial application** |
| **15** | **unsupported intrinsics** (`String.append` 10, `String.eq` 2, `String.contains` 1, `String.length` 1, `Nat.cmp` 1) |
| **10** | **native-tier effects** (`IO.args` 6, `IO.now` 4) |
| 8 | failure-transcript oracle (not a Zig failure) |
| 7 | emitter crashes (`it.C`) |
| 6 | value divergences (`WRONG`) |
| 4 | compiler type mismatch in the emitted Zig |
| 3 | local-constant shadowing in the emitted Zig |
| 3 | runtime traps (`unreachable`) |
| 1 | `match` outside a tail position |

**The top three are partial application (17), unsupported intrinsics (15), and
native-tier effects (10): 42 of the 74 non-PASS, all three emitter refusals.**
Add the seven emitter crashes and the one `match` refusal: **50 of 74 non-PASS
never reach `zig build-exe`.** The build-stage walls are much smaller: four
compiler type mismatches, three shadowing errors, three runtime traps.

## Two things worth knowing before reading the counts

- **Pure mains.** `beta_nested_redex` (Nat), `ctr_dotted_field` and
  `fork_leaf_result_loop` (U32) first looked like `WRONG` because the wasm
  host's stdout is empty for a pure main. The gate now reads the value the
  wasm `main()` returned and the `.mjs` default export's `main`, so these are
  `PASS` (`zig="6" js="6" want="6n"`). `const_array_op_js` remains a genuine
  `WRONG`: wasm returns `0`, JS returns `7`, `#|` says `7`.
- **Emitter crashes are `REFUSED`.** Seven tests fail in the Zig emitter with a
  JavaScript `TypeError` (`it.C` undefined) rather than a named `Error:`. They
  are reported as `REFUSED` with the crash line as evidence, because the
  emitter failed before producing `.zig`; they are not `WRONG` and not
  `TRAP`.

## What this says for the next Zig PR

The gate's signal is the cluster, not the individual failures: the largest wall
is partial application (17), then the unsupported intrinsic set (15), then the
native-tier effects (10). Those are one fix each, not 42 mysteries. The
emitter crashes (`it.C`, 7) are a fourth named cluster. The remaining build
failures are three shadowing bugs (`_p_0`, `_c_0`, `_a2_0`) and four copies of
one `fn () x.Term` / `fn (x.Term) x.Term` type error.

No test was made to pass; this handoff changes no emitter and no expectation.
