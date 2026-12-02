# Handoff — Bend Zig runtime (`bend2/zig/runtime.zig`)

Issue: [#3](https://forge.tensorial.space/bend2zig/bend/issues/3) — Zig runtime: port
`RuntimeJs` primitives to a trampolined `wasm32-freestanding` runtime (Phase 2).

Date: 2026-12-02. Branch: `agent/01a23567-5441-71ca-e804-44afc7ca20e4`.

## What was delivered

* `bend2/zig/runtime.zig` (new directory) — the runtime library: `Term` / `Ctr` / `Clo` /
  `Step`, the `run_tail` + `run_loop` trampoline, `nat_chk` / `nat_in` / `nat_divmod`,
  `f32_bits` / `f32_from_bits` / `f32_round` / `f32_show` / `f32_read`,
  `char_len` / `string_contains`, `array_len` / `array_node_len` / `array_index`, plus
  `RuntimeError`, `err_text` and the `ERRS` texts.
* This file. Nothing else changed: `bend2/comp.ts`, `bend2/bend.ts`, `bend2/safe.ts`,
  `gates/` and the CLI are untouched.

## Gates actually run

| command | result |
|---|---|
| `zig fmt --check bend2/zig/runtime.zig` | exit 0 |
| `zig test bend2/zig/runtime.zig` | exit 0, `All 19 tests passed.` |
| `zig build-obj bend2/zig/runtime.zig -target wasm32-freestanding -OReleaseSmall -femit-bin=/tmp/rt.o` | exit 0, 193-byte object |

Zig is 0.17.1. The 193-byte object is expected: this is a library with no exported
entry point, so nothing is pulled into the object. It is a compile check, not a
substitute for the tests.

Not run, deliberately:

* `bun gates/test.ts` — it needs the 48-mini ssh cluster, which this sandbox does not
  have. It was not run and its result is unknown here, not red.
* `bun gates/repo.ts` — **skipped because `ttok` is not installed** in this sandbox. The
  gate was not run, so it is not green; it is skipped for a missing tool.

Sandbox note: in this workspace the Zig cache defaults to a CWD-relative location and
drops `b/ h/ o/ z/` into the repository root. They were removed, and the gates above
were re-run with `--cache-dir /tmp/zc --global-cache-dir /tmp/zgc`; the tree then holds
only `bend2/zig/`. `git status --porcelain` also still lists a mode-only change on
`bend2/main.ts` and the `media/`, `paper/` deletions that were already in the snapshot —
those are workspace artefacts (those directories are not part of the upload), not this
change.

## Deliberately NOT ported, and why

* **`word_to_u32` / `u32_to_word`** — they pack and unpack a U32 as a bit list because JS
  has no 32-bit integer. `Term.u32` is already a `u32`: there is no chain to walk on the
  way in and none to build on the way out.
* **`run_lib`'s arity wrapper** — Zig defs have static arity; the compiler knows how many
  arguments a function takes, so there is nothing to curry.
* **`run_clo`** (and the `f.j` normalisation in `run_tail`) — it wraps a JS function in an
  arrow so that a self-jump does not re-enter the wrapper. `Clo` here is already a bare
  function pointer plus an env, so no wrapper exists and no normalisation is needed.
* **All of `io_*`, `cli`, `io_sys`** — `wasm32-freestanding` has no fds, no argv and no
  host. Effects, IO and argv belong to the emitter (Phase 3).
* **`str_out` / `str_in`** — JS's replacement of lone surrogates is a property of its
  packed-`Char` string representation. A Zig string is UTF-8 bytes; the encoder/decoder
  that owns that invariant is not in this file.
* **`cmp_new`, `tup_new`, `array_new`, `array_node`, `array_swap`** — constructors: they
  allocate a `Ctr` / array, and the arena comes with the emitter. Only the pure
  arithmetic and the checks they need (`array_len`, `array_node_len`, `array_index`)
  live here.
* **No `zig_*` emitter, no `RUNTIME_ZIG` constant, no allocator API, no effects** — Phase 3.

## How the float expectations were captured

`f32_show` must reproduce JavaScript's spelling exactly, so no expected string was typed
from memory. The real functions were extracted from the repository and executed:

* `f32_round` — `bend2/bend.ts` lines 1180–1200 (`comp.ts` splices this source into the
  JS runtime verbatim, at `const f32_round = ${Bend.f32_round};`).
* `f32_show` — `bend2/comp.ts` lines 6087–6094 (the `RuntimeJs` body).

Both were cut out with `sed`, the two TS type annotations on `f32_round`'s signature
stripped, and the concatenation run under `bun` (node-compatible; `bun` 1.4.4 here).
The exact script, reproducible from the repository root:

```bash
R=$PWD   # repository root
{ sed -n '1180,1200p' "$R/bend2/bend.ts" \
    | sed 's/^export function f32_round(s: string): number {/function f32_round(s) {/'
  sed -n '6087,6094p' "$R/bend2/comp.ts"
  cat <<'EOF'
const vals = [0.1, 1/3, 1e30, -0.0, 1.5, -3.25, 0, 100, 1e-40];
for (const v of vals) {
  const x = Math.fround(v);          // the Bend value is already an f32
  console.log(JSON.stringify(v), "=>", JSON.stringify(f32_show(x)));
}
EOF
} > /tmp/capture.ts && bun /tmp/capture.ts
```

**The input is `Math.fround(v)`** — the value `f32_show` sees at runtime is an f32, so
`Math.fround` is what makes the oracle an f32 oracle. Output (this is what the test
asserts, verbatim):

```
0.1                => "0.1"
0.3333333333333333 => "0.33333334"
1e+30              => "1e+30"
0                  => "-0"        // input -0.0
1.5                => "1.5"
-3.25              => "-3.25"
0                  => "0"
100                => "100"
1e-40              => "1e-40"
```

The test table in `runtime.zig` also carries the same oracle's output for `0.2`, `1e-45`
(min subnormal), `3.4e38`, `-1e-40`, `2.5`, `65504`, `1/7`, `123.456`, `1e21`, `1e-7`,
`1e20`, `1234567890`, `2^24`, `1e-6`, `-1` and `1e10` — 25 cases in total, each also
checked to read back as the same f32 through `f32_read`.

### Differential fuzz against the JS oracle

Beyond the fixed table, the whole f32 domain was sampled:

* 20,000 bit patterns (all of `0..1999`, `0x7f800000..0x7f800000+1999` — the infinity/NaN
  region — and 16,000 pseudo-random u32s, so subnormals, zeros and NaN payloads are all
  covered) printed by `f32_show` in Zig and compared with the extracted JS `f32_show`:
  **0 mismatches**.
* 30,000 random strings over `0-9 . e E + - i n f a I N F A t y space \t` fed to
  `f32_read` and compared against the JS regex plus `f32_round`: **0 mismatches**
  (Some/None and the bits agree; NaN compared by NaN-ness).

## Deviations from `RuntimeJs`, each with its reason

1. **`run_tail` does not normalise the target.** JS does
   `{$: "$JMP", f: f.j?.f === f ? f.j : f, x}`; that check exists only because
   `run_clo` wraps a function in an arrow. A `Clo` here is the bare
   `fn (*anyopaque, Term) anyerror!Step` plus its env, so the step carries the pointer
   straight through. Same observable behaviour: one call per tail step.
2. **`run_loop` turns a closure error into `Step.fail`.** JS lets the thrown value
   escape; the Zig signature is `Step`-returning, so an `error` from the closure is
   mapped through `err_text` into the same `bend: …` text `RuntimeJs` would throw.
3. **`f32_round` takes an `f64` (i.e. `Math.fround`), not a decimal text.** The issue's
   signature is `f32_round(x: f64) f32`. JS's `f32_round(s)` is text→f32 and has to
   hand-correct the midpoint that `Number()`'s f64 step can get wrong; Zig's
   `std.fmt.parseFloat(f32, …)` is correctly rounded in one step, so the text path lives
   in `f32_read` (and in `f32_show`'s own parse-back) and needs no correction. The fuzz
   above is what backs this claim.
4. **`nat_divmod` divides exactly.** JS computes `Math.trunc(a / b)` in f64, which can be
   off by one when the quotient needs more than 53 bits (both operands near 2^48); the
   `b == 0` rule the issue specifies — `(0, a)`, not an error — is matched exactly, and
   the rest is now exact integer division because nats are real `u64`s here.
5. **`char_len` is the UTF-8 lead-byte width** (1/2/3/4), not JS's packed-`Char` rule
   (`codePointAt == 0xDC00 → 4`, `> 0xFFFF → 2`). Zig strings are UTF-8 bytes; the issue
   specifies the UTF-8 rule. A continuation byte, an invalid lead (`>= 0xF8`) or a
   position at/past the end returns 1, so a scan always advances and never runs off the
   slice — JS's `codePointAt` returns `undefined` there and falls through to 1 as well.
6. **`f32_show` writes into a caller buffer** (`f32_show(buf, x)`) instead of returning a
   fresh JS string; a buffer shorter than the spelling yields an empty slice rather than
   a truncated number. 16 bytes always suffice (the longest f32 spelling is 13).
   `nan` is returned for every NaN, as JS does (it never reaches the payload).
7. **`f32_show`'s digits are computed with exact integer arithmetic, not by re-deriving
   JS's `toExponential`.** The value is `m * 2^e` exactly, and the p-digit rounding is
   `(2·num + den) / (2·den)` in `u512` (`num`/`den` from powers of 2 and 5), so no
   double rounding is possible; the result is then parsed back as an f64 and re-spelled
   by ECMA-262's `Number::toString` rules, which is exactly what `String(Number(...))`
   does. The one place this could differ from JS is `toExponential`'s ties-away-from-zero
   when the exact f32 sits precisely between two p-digit decimals; such a tie can only
   change the answer if the tie-rounded neighbour also reads back as `x`, which needs
   `10^k < ulp(x)` — impossible for an f32 (the smallest such case would need ~2^10 more
   precision than an f32 has). The 20,000-value fuzz found no case, as expected.
8. **`array_index` spells the zero-length case as `i & (len -% 1)`.** JS's `i & -1`
   coerces `i` to int32 and can return a negative number; here the mask wraps to all ones
   and the index passes through untouched. No division, no trap, same "wrapping" rule.
9. **`array_len` also rejects `lgs > 31` explicitly.** In JS `31 - lgs` goes negative and
   every `d` fails; the Zig version says so up front instead of relying on unsigned wrap.
   `d > 31 - lgs` fails, `d == 31 - lgs` passes, and `lgs == 31, d == 0` gives length 1.
10. **Failures are values, not exceptions.** `RuntimeError` covers
    `NatPastMax` / `NotAHostNat` / `ArrayTooDeep` / `ArrayNodeLenMismatch`, and
    `err_text` maps them to the `ERRS` texts copied verbatim out of `comp.ts` (including
    `ERRS[2]` → `bend: runtime fail-stop`, which is what `array_node` throws on
    unequal halves).

## The trampoline test

`run_loop survives 1,000,000 consecutive tail steps` runs a closure that counts its calls
in its env box and returns `run_tail(&chain_clo, x)` until the counter hits 1,000,000,
then `.{ .value = x }`. The chain returns the step's *input* (`r = r.f(r.x)` threads the
box's `x`), so the test asserts the counter reached exactly 1,000,000 — that is what
proves it ran — and that the returned term is the threaded input. It does not assume the
returned term equals the count. The process survives: one `Step` frame, no recursion.

## For Phase 3

The emitter needs to supply: the arena (`array_new` / `array_node` / `array_swap` /
`cmp_new` / `tup_new`), the `Clo`s for each def, the UTF-8 string literals, and the
`Step`-returning shape for defs (a def's last call should be `run_tail`, and a def's entry
`run_loop`). `RUNTIME_ZIG`, `zig_*` and the `cli_emit` branch are untouched, as asked.
