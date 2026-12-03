# Handoff — Zig emitter: `Lam` and closures (Phase 5.5)

Date: 2026-12-03
Issue: #11 — Zig emitter: Lam and closures — a function as a value

## What landed

- `bend2/comp.ts`: `zig_expr`'s `Lam` case. A lambda becomes
  `Term{ .clo = &… }` — a synthesised Zig function `fn(env: *anyopaque,
  x: Term) anyerror!Step` plus the environment it closes over. Everything the
  enclosing scope bound and the body still uses is captured, found by
  `rest_use` over `FL.names`, so only the live free variables are boxed.
- `bend2/comp.ts`: `App` of a non-def callee (`term_spine` → `CLO_APPLY`) no
  longer dies. It goes through the trampoline:
  `run_val(run_clo(f, x))` in an expression, `return run_clo(f, x);` in a
  closure body (a tail step the loop continues).
- `bend2/comp.ts`: `zig_lib` no longer refuses a def whose tail calls reach
  `CLO_APPLY`. It does not need to: `zig_expr` runs a closure application to a
  value with `run_val`, so every def still returns a `Term` and the trampoline
  is entered and left inside the call. The reachability set (`graph_close` over
  `FL.tails`) is still what the JS lane uses; the Zig lane simply has nothing
  to wrap.
- `bend2/zig/runtime.zig`: two small helpers, no new machinery.
  - `run_val(first: Step) Term` — `run_loop` then the `.value`, panicking on a
    fail-stop with the text `RuntimeJs` would have thrown (`.tail` cannot
    survive `run_loop`).
  - `run_clo(f: Term, x: Term) Step` — `run_tail(f.clo, x)`, so the emitter
    never names `Clo` or reaches into the union itself.

`Clo`, `Step`, `run_tail` and `run_loop` are untouched.

## The environment: a static shoebox, per closure site

`Clo.env` is `*anyopaque` and `wasm32-freestanding` has **no allocator** —
`std.heap.page_allocator` does not compile for the target and the runtime
deliberately has none (that is the `Array.*` slice, after effects). So the
environment is a **static shoebox**, chosen over a `FixedBufferAllocator`
because there is nothing to free and nothing to size at runtime: the captured
set of a closure site is known at emit time.

One closure site emits four things at file scope, e.g. for a lambda capturing
the let-bound `k`:

```zig
const ZigEnv_0 = struct {
    f0: Term,
};
var zig_env_0: ZigEnv_0 = undefined;
fn zig_lam_0(env: *anyopaque, x: Term) anyerror!Step {
    const e: *const ZigEnv_0 = @ptrCast(@alignCast(env));
    const zc0_0 = e.f0;
    return .{ .value = zig_u32t(zig_u32(x) +% zig_u32(zc0_0)) };
}
const zig_clo_0 = Clo{ .f = zig_lam_0, .env = &zig_env_0 };
fn zig_mk_0(c0: Term) Term {
    zig_env_0.f0 = c0;
    return Term{ .clo = &zig_clo_0 };
}
```

and the creation point is the single expression `zig_mk_0(_k_0)`. The maker
function exists so that filling the box is one call rather than a `blk:` — a
labelled block's continuation lines would have to guess the surrounding
indentation, and `zig fmt --check` is a gate. A closure with no captures skips
the struct, the var and the maker: `.env = undefined` (the runtime's own
`boom_clo` does the same) and the creation point is `Term{ .clo = &zig_clo_N }`.

An unused binder is discarded (`_ = x;`) only when the body does not use it,
and an uncaptured `env` likewise (`_ = env;`) — Zig rejects a pointless
discard.

### The cost, stated plainly

A shoebox is **one live instance per closure site**. Two closures created at
the same site share storage, so the second overwrites the first's captured
values. That includes:

- a closure site inside a `$pc` loop: every turn of the loop writes the same
  box, so a closure that escaped an earlier turn sees the latest turn's values;
- a closure-building recursion (e.g. `chain` in `tests/run/closures_hof.bend`).

The gate below has one instance per site and is correct. Anything that needs
several live instances from one site needs a real arena, i.e. the allocator
slice after effects. Nothing in this slice is silently wrong for a
single-instance site; it is a documented v1 limit, not a bug to patch around.

## The closure gate

`/tmp/gate_lam.bend` — a lambda closing over a let-bound `U32`, passed to a
higher-order `apply`, plus a lambda literal passed straight in:

```bend
def apply(A, B, f, x):
  f(x)

def main():
  k: U32 = 100
  f: U32 -> U32 = y => U32.add(y, k)
  apply(U32, U32, f, apply(U32, U32, y => U32.mul(y, 2), 3))
```

```
PASS gate_lam  zig=106  js=106
```

`zig fmt --check` passes, `zig build-exe -target wasm32-freestanding -fno-entry
--export=main` compiles, the wasm `main` export and the `.mjs` default export
both answer `106`.

## Where `lexer`'s refusal now lands

```
REFUSED lexer  a foreign def without a .zig import: IO.print
```

`Lam` is gone from the path: the refusal moved from
`the zig target does not handle Lam yet` to `IO.print`, which is Phase 6 and is
expected. All 17 benchmarks are at the same refusal:

```
REFUSED <benchmark>  a foreign def without a .zig import: IO.print
```

(17/17: bfs, editdist, gameoflife, hashmap, histogram, kmeans, lexer,
mandelbrot, merkle, nbody, queens, raytrace, symreg, terrain, tree-bitonic,
tree-matmul, tree-radix.)

The next wall behind that, measured on the test corpus:

| program | refusal now |
|---|---|
| `bench/runtime/lexer` | `a foreign def without a .zig import: IO.print` |
| `tests/run/fn_capture_owns` | `a foreign def without a .zig import: IO.print` |
| `tests/run/js_tail_closure` | `a foreign def without a .zig import: IO.now` |
| `tests/run/closures_hof` | `the zig target does not handle a partial application yet` |
| `tests/run/inline_applied_fun` | `the zig target does not handle a match outside a tail position yet` |

`closures_hof` gets past `Lam` (its `compose`/`chain`/`MkF` closures all emit)
and stops on **partial application**: a def whose body returns a lambda has
that lambda's argument counted in its arity, so `compose(A, B, C, f, g)` with
five arguments is a partial application of a six-argument def. That is the
pre-existing refusal (`term_eta` handles it in the JS/C lanes), not a new one,
and it is the next Zig slice if `lexer` ever needs it. `lexer` does not.

`Efq` stays a named refusal (`the zig target does not handle Efq yet`); `lexer`
never reaches it.

## No regression

All 17 benchmarks, both lanes, byte-identical to a baseline built from
`HEAD:bend2/comp.ts` (checked out into a scratch copy, not into this tree):

```
PASS bfs.mjs          PASS bfs.c
PASS editdist.mjs     PASS editdist.c
PASS gameoflife.mjs   PASS gameoflife.c
PASS hashmap.mjs      PASS hashmap.c
PASS histogram.mjs    PASS histogram.c
PASS kmeans.mjs       PASS kmeans.c
PASS lexer.mjs        PASS lexer.c
PASS mandelbrot.mjs   PASS mandelbrot.c
PASS merkle.mjs       PASS merkle.c
PASS nbody.mjs        PASS nbody.c
PASS queens.mjs       PASS queens.c
PASS raytrace.mjs     PASS raytrace.c
PASS symreg.mjs       PASS symreg.c
PASS terrain.mjs      PASS terrain.c
PASS tree-bitonic.mjs PASS tree-bitonic.c
PASS tree-matmul.mjs  PASS tree-matmul.c
PASS tree-radix.mjs   PASS tree-radix.c
```

34/34. The 2-second queens check (`diff` against the pre-change `.mjs` and
`.c`) was run after every edit and never failed. `FL.js` is still 0 in
`comp.ts`.

## Caveats

- `IO.print` is **Phase 6**; no `bench/runtime` program runs end to end yet.
- `Array.*` still needs an allocator; unchanged by this slice.
- `bun gates/test.ts` cannot run here (needs a 48-mini cluster) — skipped.
- `gates/repo.ts` needs `ttok`, which is not installed — skipped.
- `media/` and `paper/` are absent from this workspace; `git status` showing
  them deleted is expected and they were never staged.
- zig is 0.17.1: `--export=main` names the wasm export, and `zig build-exe`
  exits 0 while printing `error:`, so the output is grepped.
- No emitted `.zig` was hand-patched; every gate ran on the emitter's own
  output.
