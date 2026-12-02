# Handoff — Zig emitter, minimal end-to-end path (Phase 3)

Issue: [#5](https://forge.tensorial.space/bend2zig/bend/issues/5) — Zig emitter:
minimal end-to-end path for `Var` / `Ctr` / `Let` / `Ref` / `App`.

Date: 2026-12-03. Zig is 0.17.1. Branch:
`agent/01a2386f-79f1-09ee-5cd8-36540fb35e4c`.

## What was delivered

* `bend2/comp.ts` — `zig_def`, `zig_expr`, `zig_lib`, plus small Zig-only helpers.
  The C/JS emitters are untouched. The three zig entry guards are removed:
  `file_new`, `c_ids` and `effect_src`.
* `bend2/main.ts` — only the `.zig` branch in `cli_emit`, after `.bendtt`.
* This handoff.

No changes to `bend2/zig/runtime.zig`, `bend2/bend.ts`, `bend2/safe.ts` or `gates/`.
No `RUNTIME_ZIG` literal was added to `comp.ts`.

## Runtime inclusion: option 1, self-contained output

`zig_lib` reads `bend2/zig/runtime.zig` from disk at emit time
(`fs.readFileSync(new URL("./zig/runtime.zig", import.meta.url), "utf8")`) and prints
it at the top of the `.zig` output. This is the `@embedFile` option in effect: the
emitted file is self-contained, needs no `-I` / module path, and is the single artefact
the gate compiles. The runtime text is referenced from its file, not copied into
`comp.ts` as a constant.

## The slice

`zig_expr` handles:

* `Var`
* `Ctr` — `U32`, `F32`, constant `Nat`, and ordinary ADT constructors
* `Let`
* `Ref` / `App` (direct calls to defs)
* `Lit` (`U32`, `Nat`, `F32`, `String`) — needed to emit the gate's `7`

Every emitted parameter and return type is `Term`; there is no type inference,
`lay_c`, `Scope`/`Seg` layout or `emit_hold` logic in this path. A `Let` is a Zig
`blk:` expression and a call is a call.

## Constructs that `die`, with their messages

Messages below use the literal construct name where `${...}` appears.

| Construct / situation | Message |
|---|---|
| `Mat` | `the zig target does not handle Mat yet` |
| `Lam` | `the zig target does not handle Lam yet` |
| `Efq` | `the zig target does not handle Efq yet` |
| Any other term node (e.g. `Typ`, `All`, `ADT`, `Eql`, `Rfl`, `Sub`, `Hol`) | `the zig target does not handle <construct> yet` |
| A def whose checked body is not the expected parameter `Lam` (e.g. a def starting with `Mat`) | `the zig target does not handle <construct> yet` |
| Intrinsic call or intrinsic def, e.g. `U32.add` | `the zig target does not handle the intrinsic U32.add yet` |
| Closure application (`CLO_APPLY`) | `the zig target does not handle a closure application yet` |
| Partially applied def / non-direct `App` head | `the zig target does not handle a partial application yet` |
| Computed (non-constant) `Nat` constructor | `the zig target does not handle a computed Nat constructor yet` |
| Unsupported literal kind | `the zig target does not handle a <kind> literal yet` |
| Foreign def | `the zig target does not handle a foreign def yet` |
| Internal `zig_lib` target check | `zig_lib must emit the zig target` |

The existing C-machinery Zig stubs (`row folder`, `id form`, `word form`, `table access`)
are still present and still die; the Phase 3 path does not call them.

## The wasm entry point

The issue describes a `pub export fn main()` returning `u32`. In Zig 0.17.1 a root
function literally named `main` is claimed by `std/start.zig`, which rejects a `u32`
return (`expected return type of main to be ... u8`). The emitted wrapper is therefore:

```zig
fn bend_entry() callconv(.c) u32 { ... }

comptime {
    @export(&bend_entry, .{ .name = "main" });
}
```

so the wasm export is still `main` and still returns a `u32`. The gate command still
passes `--export=main`; both the `@export` and the command-line export are present.

## Gate result

Input `/tmp/small.bend`:

```bend
import Base

def main() -> U32:
  7
```

| step | result |
|---|---|
| `bun bend2/main.ts /tmp/small.bend -o /tmp/small.zig` | exit 0 |
| `zig fmt --check /tmp/small.zig` | exit 0 (`FMT_OK`) |
| `zig build-exe /tmp/small.zig -target wasm32-freestanding -fno-entry --export=main -OReleaseSmall -femit-bin=/tmp/small.wasm` | exit 0, no `error:` line |
| wasm `instance.exports.main()` | **7** |
| JS lane `bun ... -o /tmp/small.js && node /tmp/small.js` | **7** |
| `.mjs` lane `import("/tmp/small.mjs").then(m => m.default.main())` | **7** |

Note on the exact command in the issue: `node /tmp/small.mjs` prints nothing and exits 0,
because `.mjs` is a module with no top-level invocation (it only exports `default.main`).
That is pre-existing JS-lane behaviour, not a Zig change. The value comparison above uses
the `.js` lane (which prints `7`) and the `.mjs` default export (which returns `7`).

The combined slice test `/tmp/gate.bend` (custom `Box` constructor, `let`, direct call,
`Var`, `Ref`, `App`, `Lit`) also emits, passes `zig fmt --check`, compiles, and returns
wasm **7** against JS **7**.

Negative checks:

```text
Mat program      -> Error: the zig target does not handle Mat yet
U32.add program  -> Error: the zig target does not handle the intrinsic U32.add yet
```

## C and JS lanes are unchanged

Baseline was captured **before any edit** into `/tmp/base` by running both lanes for
every `bench/runtime/*/main.bend`. Baseline count: **34 files** = 17 programs × (`.c`,
`.mjs`). No program failed at baseline, so there were **no exclusions**.

After the change the same loop was re-run into `/tmp/after`; every file is byte-identical:

```text
PASS bfs.c
PASS bfs.mjs
PASS editdist.c
PASS editdist.mjs
PASS gameoflife.c
PASS gameoflife.mjs
PASS hashmap.c
PASS hashmap.mjs
PASS histogram.c
PASS histogram.mjs
PASS kmeans.c
PASS kmeans.mjs
PASS lexer.c
PASS lexer.mjs
PASS mandelbrot.c
PASS mandelbrot.mjs
PASS merkle.c
PASS merkle.mjs
PASS nbody.c
PASS nbody.mjs
PASS queens.c
PASS queens.mjs
PASS raytrace.c
PASS raytrace.mjs
PASS symreg.c
PASS symreg.mjs
PASS terrain.c
PASS terrain.mjs
PASS tree-bitonic.c
PASS tree-bitonic.mjs
PASS tree-matmul.c
PASS tree-matmul.mjs
PASS tree-radix.c
PASS tree-radix.mjs
```

Counters:

```text
grep -c 'FL\.js'  bend2/comp.ts  -> 0
grep -c 'FL\.tgt' bend2/comp.ts  -> 14
```

`FL.tgt` is 14 rather than 15 because two of the removed guards carried a `${FL.tgt}`
message; `zig_lib` adds one explicit target check (`FL.tgt !== "zig"`), so the PR #2
three-way counter stays at the required `>= 14`.

`bend2/main.ts` has only the `.zig` branch hunk. The known mode-only change was cleared
with `chmod +x bend2/main.ts`.

## Gates not run

* `bun gates/test.ts` — **not run**. It needs the 48-mini ssh cluster, which this
  sandbox does not have. Its result is unknown here, not red.
* `bun gates/repo.ts` — **skipped because `ttok` is not installed** in this sandbox.
  It is not green; it is skipped for a missing tool.

`media/` and `paper/` are not part of this workspace upload; their deletions in
`git status` are workspace artefacts and were not touched.
