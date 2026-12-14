# Handoff — Zig emitter intrinsics (Phase 5)

Date: 2026-12-03
Issue: #9 — Zig emitter: intrinsics — the Base surface

## What landed

- `bend2/comp.ts`: a `ZIG` lane added to `OPERATIONS` for the Base surface,
  by `Object.assign(OPERATIONS, ...)` blocks that spread the existing row
  (`{ ...OPERATIONS[k], ZIG: "…" }`). The `C` and `JS` text is copied
  untouched; no post-pass rewrites either lane.
- `bend2/comp.ts`: `zig_call` renders the `ZIG` template with `tpl`, filling
  `$T`/`$F` with the book's `True`/`False` constructor tags. `zig_def` and
  `zig_expr` now route a fully applied intrinsic through `zig_call` instead of
  dying. An op with no `ZIG` still dies with
  `the zig target does not handle the intrinsic <name> yet`.
- `bend2/zig/runtime.zig`: small helpers — `zig_u32`, `zig_f32`, `zig_nat`,
  `zig_u32t`, `zig_f32t`, `zig_natt`, `zig_ctr`, `zig_bool`, `zig_str`,
  `zig_buf`, and `f32_to_u32` (the last one was missing; the C lane had it in
  `comp.ts`'s runtime but the Zig runtime did not).

Every value stays a `Term`: an entry takes `.u32` / `.f32` / `.nat` out, does
the work, and wraps it back. That is the deliberate v1 choice.

## Small-program gate (value-returning, no IO)

Emitted `.zig`, `zig fmt --check`, `zig build-exe -target wasm32-freestanding
-fno-entry --export=main`, ran the wasm export, compared with the `.mjs`
default export (`default.main()`).

```
PASS p1  zig=21        js=21        (U32.add / U32.mul / U32.inc)
PASS p2  zig=7         js=7         (Bool.or over U32 comparisons, matched)
PASS p3  zig=25        js=25        (U32.div/mod/shln/shrn/and/or/xor/from_nat/to_nat/inc)
PASS p4  zig=1095237632 js=1095237632 (F32.add/mul/div/sqrt/from_nat, compared as F32.bits = 12.5)
```

The wasm entry (`bend_entry`) returns `u32` or `nat` and `0` otherwise, so a
float result is compared through `F32.bits` rather than returned directly.
That is an entry-point limitation (Phase 7), not an intrinsic one.

## Inventory — every intrinsic the 17 benchmarks reference

Extracted from `bench/runtime/*/main.bend`. `present` means a `ZIG` entry
exists; `missing` means the emitter still refuses it by name.

| Intrinsic | ZIG |
|---|---|
| U32.add | present |
| U32.sub | present |
| U32.mul | present |
| U32.and | present |
| U32.or | present |
| U32.xor | present |
| U32.inc | present |
| U32.div | present |
| U32.mod | present |
| U32.shln | present |
| U32.shrn | present |
| U32.shl | present |
| U32.shr | present |
| U32.not | present |
| U32.min | present |
| U32.max | present |
| U32.is_eq | present |
| U32.is_ne | present |
| U32.is_lt | present |
| U32.is_le | present |
| U32.is_gt | present |
| U32.is_ge | present |
| U32.is_zero | present |
| U32.from_nat | present |
| U32.to_nat | present |
| U32.to_f32 | present |
| F32.add | present |
| F32.sub | present |
| F32.mul | present |
| F32.div | present |
| F32.sqrt | present |
| F32.is_lt | present |
| F32.to_u32 | present |
| Bool.or | present |
| Bool.xor | present |
| Bool.and | present |
| Bool.not | present |
| **U32.show** | **missing** — `the zig target does not handle the intrinsic U32.show yet` |
| **U32.log2** | **missing** — `the zig target does not handle the intrinsic U32.log2 yet` |
| **Nat.add** | **missing** — `the zig target does not handle the intrinsic Nat.add yet` (needs `nat_chk`'s error union; the emitter's fns return a bare `Term`) |
| **Nat.sub** | **missing** — `the zig target does not handle the intrinsic Nat.sub yet` |
| **Nat.min** | **missing** — `the zig target does not handle the intrinsic Nat.min yet` |
| **Array.new** | **missing** — `the zig target does not handle the intrinsic Array.new yet` (no arena/allocator in the wasm runtime yet) |
| **Array.get** | **missing** — `the zig target does not handle the intrinsic Array.get yet` |
| **Array.set** | **missing** — `the zig target does not handle the intrinsic Array.set yet` |
| **Array.size** | **missing** — `the zig target does not handle the intrinsic Array.size yet` |
| **Array.swap** | **missing** — `the zig target does not handle the intrinsic Array.swap yet` |
| **Array.fork** | **missing** — `the zig target does not handle the intrinsic Array.fork yet` |
| **Array.join** | **missing** — `the zig target does not handle the intrinsic Array.join yet` |
| **IO.print** | **missing by design — Phase 6** |

Count: 37 benchmark intrinsics present, 13 missing (12 Base + `IO.print`).

## The 17-program gate

All 17 emit `.zig`? **No** — every one refuses on `IO.print`, which is Phase 6:

```
REFUSED bfs          a foreign def without a .zig import: IO.print
REFUSED editdist     a foreign def without a .zig import: IO.print
REFUSED gameoflife   a foreign def without a .zig import: IO.print
REFUSED hashmap      a foreign def without a .zig import: IO.print
REFUSED histogram    a foreign def without a .zig import: IO.print
REFUSED kmeans       a foreign def without a .zig import: IO.print
REFUSED lexer        a foreign def without a .zig import: IO.print
REFUSED mandelbrot   a foreign def without a .zig import: IO.print
REFUSED merkle       a foreign def without a .zig import: IO.print
REFUSED nbody        a foreign def without a .zig import: IO.print
REFUSED queens       a foreign def without a .zig import: IO.print
REFUSED raytrace     a foreign def without a .zig import: IO.print
REFUSED symreg       a foreign def without a .zig import: IO.print
REFUSED terrain      a foreign def without a .zig import: IO.print
REFUSED tree-bitonic a foreign def without a .zig import: IO.print
REFUSED tree-matmul  a foreign def without a .zig import: IO.print
REFUSED tree-radix   a foreign def without a .zig import: IO.print
```

Every benchmark is `IO(Unit)` + `IO.print`; the refusal is now the *only*
thing left in the way, which is the intended boundary. The intrinsics the
bodies need are resolved before the `IO.print` import is reached.

## Float parity (`f32_show` / `f32_read`)

No float benchmark can run end to end yet because of `IO.print`, so
byte-identical benchmark output is not observable this phase. The `F32.show`
entry calls the existing `f32_show(zig_buf(), …)` (it does not reimplement
formatting), and the float arithmetic gate above matches JS bit for bit
(`F32.bits` = 1095237632 = 12.5 on both lanes). `F32.read` is not wired into
`OPERATIONS` yet (no `ZIG` entry); if it is added it must call `f32_read`.

## No regression

For all 17 programs, the `.c` and `.mjs` emitted are byte-identical to what
the branch emitted before this change (baseline taken from `HEAD:bend2/comp.ts`):

```
PASS bfs JS_OK C_OK
PASS editdist JS_OK C_OK
PASS gameoflife JS_OK C_OK
PASS hashmap JS_OK C_OK
PASS histogram JS_OK C_OK
PASS kmeans JS_OK C_OK
PASS lexer JS_OK C_OK
PASS mandelbrot JS_OK C_OK
PASS merkle JS_OK C_OK
PASS nbody JS_OK C_OK
PASS queens JS_OK C_OK
PASS raytrace JS_OK C_OK
PASS symreg JS_OK C_OK
PASS terrain JS_OK C_OK
PASS tree-bitonic JS_OK C_OK
PASS tree-matmul JS_OK C_OK
PASS tree-radix JS_OK C_OK
```

The 2-second queens check (`diff` against the pre-change `.mjs` and `.c`) was
run after every edit and never failed.

## Caveats

- `IO.print` is **Phase 6**. Do not expect any `bench/runtime` program to run
  until effects land. Reduce a benchmark to a value-returning def to exercise
  its intrinsics.
- `bun gates/test.ts` cannot run here (needs a 48-mini cluster) — skipped.
- `gates/repo.ts` needs `ttok`, which is not installed — skipped.
- `media/` and `paper/` are absent from this workspace; `git status` showing
  them deleted is expected and they were never staged.
- `bend2/main.ts` may flip its exec bit; `chmod +x` it if `git status` shows a
  mode change.
- zig is 0.17.1: `--export=main` is what names the wasm export;
  `zig build-exe` can exit 0 while printing `error:`, so grep its output.
- `Array.*` needs an allocator in the wasm runtime. The runtime deliberately
  has none yet; that is the next slice after effects.
