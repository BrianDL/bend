# Handoff — Zig emitter, control flow (Phase 4)

Issue: [#7](https://forge.tensorial.space/bend2zig/bend/issues/7) — Zig emitter:
control flow — `match`, functions, the `$pc` loop, the scoped trampoline.

Date: 2026-12-03. Zig is 0.17.1. Branch:
`agent/01a238bc-2dd0-a2f2-bb68-2f139e1dcb23`, cut from PR #6
(`agent/01a2386f-79f1-09ee-5cd8-36540fb35e4c`). No rebase, no reset, no merge.

## What was delivered

`bend2/comp.ts` only, plus this handoff:

* `zig_match` — a `Mat` becomes a Zig `switch` on the scrutinee's constructor
  tag (`Term.ctr.tag`), one prong per case, binding each arm's fields from
  `Term.ctr.flds[j]`; a `Nat` match becomes an `if`/`else if` chain on
  `Term.nat` (the level rows), a `U32`/`F32` match a chain on the word
  (`Term.u32` / `f32_bits(Term.f32)`) using the same `mat_rows`/`mat_lits`
  rows the C and JS lanes use.
* `zig_func` — the tail-position walk, mirroring `js_func` exactly: a `Lam`
  binds the next argument slot, a `Mat` scrutinizes the first one, a `Let`
  binds constants, and the term left over is a `return` or a tail jump.
* The `$pc` loop — **`loop_of` is called, not reimplemented**
  (`bend2/comp.ts:1118`, pure Tarjan SCC over tail-call edges, target-neutral;
  `zig_def` calls it at the same place `js_def` does). A def in a cycle of one
  becomes `while (true) { ... continue; }`; a cycle of more than one becomes
  `var pc: usize = <own arm>; while (true) switch (pc) { i => { ... }, ... }`,
  the same shape `js_def` emits. A tail call inside the cycle assigns the loop
  variables (`p0`, `p1`, …) and continues; a tail call out of the cycle is an
  ordinary Zig call in a `return`.
* The trampoline — reachability-scoped, see the next section.
* The wasm entry now also unwraps `.nat` (`@as(u32, @truncate(n))`), so a
  `def main() -> Nat` returns the same number the JS lane returns. That is the
  entry's value switch, not the Phase 7 entry modes.

No change to `bend2/main.ts`, `bend2/zig/runtime.zig`, `bend.ts`, `safe.ts` or
`gates/`. The C and JS lanes are byte-identical (see the PASS lines).

## The trampoline: which defs got a `run_loop` wrapper, and why none did

The rule is copied verbatim from `js_lib`:

```ts
const jumps = graph_close(new Set([CLO_APPLY]), [...FL.tails]
  .flatMap(([k, ts]) => [...ts].map((t) => [t, k])));
```

`FL.tails` is filled by the Zig tail-call path in `zig_func` (both the in-cycle
jump and the tail call that leaves the cycle), exactly as `js_call` fills it for
JS. `graph_close` closes `{CLO_APPLY}` over the reversed tail edges, so `jumps`
holds every def whose tail calls **transitively reach `CLO_APPLY`**.

* **Defs wrapped in `run_loop`: none, and that is the correct answer for this
  slice.** A closure application is Phase 5/6: `zig_expr` dies with `the zig
  target does not handle a closure application yet` before any def can reach
  `CLO_APPLY`, so `jumps` is empty. In `zig_lib` the wrapper is emitted only
  inside the `jumps.has(k)` branch, and because a Zig `run_loop` takes a
  `Step` while a Zig def returns a `Term`, that branch dies by name
  (`... a def whose tail calls reach a closure application yet: <k>`) instead of
  wrapping a def whose tail calls cannot produce a `Step`. No blanket wrap:
  a def whose tails stay in its cycle is a `$pc` loop, and one that leaves the
  cycle is an ordinary call.
* Grep evidence — the only `run_loop` in the Zig emitter is the guarded one:

```text
$ grep -n 'run_loop' bend2/comp.ts
2888:// run_loop only if its callee's tail calls reach one: it calls the callee's
2889:// entry $$k, declared after every def as run_loop over the def, or the def.
3498:// wrapped in run_loop only when its tail calls transitively reach CLO_APPLY.
3558:      tld_of(k).T).ret, `run_loop(${name_id("$", k)}(${xs}))`, true),   <- js_lib
3568:    return `const ${g} = ${jumps.has(k) ? `(${ps}) => run_loop(${f}(${ps}))`  <- js_lib
6544:  const f = (x) => run_loop(j(x));                                       <- RuntimeJs
6550:function run_loop(r) {                                                  <- RuntimeJs
6559:    : run_loop(f(...a));                                                <- RuntimeJs
6846:    io_push(run_loop(m()), ...);                                        <- RuntimeJs
```

`zig_lib`'s own wrapper text is the `jumps.has(k)` branch quoted above; there is
no `run_loop(` call site that is not behind that predicate.

## Match and recursion: wasm number next to the JS number

Every row: `bun bend2/main.ts <in>.bend -o <out>.zig`, `zig fmt --check`
(`FMT_OK`), `zig build-exe <out>.zig -target wasm32-freestanding -fno-entry
--export=main -OReleaseSmall -femit-bin=<out>.wasm` (no `error:` line), then
`WebAssembly.instantiate(...).exports.main()` against the `.mjs` lane's
`default.main()`.

| program | shape | wasm `main()` | JS `main()` |
|---|---|---|---|
| `/tmp/m.bend` | `pick(x: U32)`, `match x` with `case 0` / `case _` | **20** | **20** |
| `/tmp/b.bend` | `pick(x: Bool)`, `match x` with `True{}` / `False{}` | **10** | **10** |
| `/tmp/r.bend` | `sum(n: Nat, acc: Nat)`, self tail call, `main() -> Nat` = `sum(5n, 0n)` | **5** | **5** |
| `/tmp/par.bend` | `par(n: Nat)` non-tail recursion + `flip` over a custom ADT + `flag` match | **200** | **200** |

The Phase 3 gate program is unchanged too: `def main() -> U32: 7` emits
`pub fn bend_main() Term { return Term{ .u32 = 7 }; }`, passes `zig fmt
--check`, compiles, and returns wasm **7**.

The two numbers match in every row. `r.bend` is the one that proves the loop:
it emits `while (true) { ... p0 = ...; p1 = ...; continue; }` from
`loop_of("sum") = ["sum"]`. `par.bend` proves that a recursive call in a
non-tail position is an ordinary Zig call (`return bend_flip(bend_par(_p_0));`)
and that an ADT `match` compiles to a tag `switch`.

The `match` source had to be written as a def parameter (`match x`, not
`match 2`) and the recursion over `Nat` with `case Zero{}` / `case Succ{p}`:
this checker rejects matching a literal, a local binder or a computed value.

Note on the exact gate command in the issue: `node /tmp/m.mjs` prints nothing
because the `.mjs` lane is a module with no top-level invocation (it exports
`default.main`). That is pre-existing JS-lane behaviour; the value above is read
from `default.main()`, which returns the same number.

## The `$pc` switch over more than one def

`loop_of` is called and the multi-def shape is implemented (one `switch (pc)`
prong per def in the SCC, `else => unreachable`), but **no test program in this
workspace can exercise it**: the checker requires a def's body to be
implemented before the def is used ("defs are checked in file order"), and a
`law` declaration does not let an earlier def call a later one, so mutual
recursion between two defs is not expressible. A cycle of one is exercised by
`sum`; the cycle-of-many arm is code-identical to `js_def`'s and awaits a
program the checker accepts.

## Baseline and no regression

Baseline was captured **before any edit** into `/tmp/base` with both lanes for
every `bench/runtime/*/main.bend`. Baseline count: **34 files** = 17 programs ×
(`.c`, `.mjs`). No program failed at baseline, so there were **no exclusions**.

After the change the same loop was re-run into `/tmp/after2`; every file is
byte-identical:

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
grep -c 'FL\.js' bend2/comp.ts  -> 0
grep -c 'FL\.tgt' bend2/comp.ts -> 14
```

## What still `die`s, naming itself

The Phase 3 messages are unchanged, and the new slice adds:

| Construct / situation | Message |
|---|---|
| Intrinsic call or intrinsic def (e.g. `U32.add`) | `the zig target does not handle the intrinsic U32.add yet` |
| Closure application (`CLO_APPLY`) | `the zig target does not handle a closure application yet` |
| A def whose tail calls reach `CLO_APPLY` (the scoped trampoline branch) | `the zig target does not handle a def whose tail calls reach a closure application yet: <k>` |
| `Lam` outside the tail walk | `the zig target does not handle Lam yet` |
| `Efq` outside a match arm | `the zig target does not handle Efq yet` |
| `Mat` outside a tail position (no scrutinee slot) | `the zig target does not handle a match outside a tail position yet` |
| `Mat` with no scrutinee slot | `the zig target does not handle a match with no scrutinee slot yet` |
| A `Mat` whose rows have no default | `the zig target does not handle a match with no default arm yet` |
| A match on `Char`/`String`/`Array`/other non-ADT word | `the zig target does not handle a <k> match yet` |
| `IO.OP` match (effects, Phase 6) | `the zig target does not handle effects yet` |
| Computed `Ctr("Nat", …)` (a non-constant bit list) | `the zig target does not handle a computed Nat constructor yet` |
| Partial application / non-direct `App` head | `the zig target does not handle a partial application yet` |
| Foreign def | `the zig target does not handle a foreign def yet` |
| Other term nodes (`Typ`, `All`, `ADT`, `Eql`, `Rfl`, `Sub`, `Hol`, …) | `the zig target does not handle <construct> yet` |
| Internal `zig_lib` target check | `zig_lib must emit the zig target` |

Negative check run:

```text
U32.add program -> Error: the zig target does not handle the intrinsic U32.add yet
```

## Known limitation in the slice

A computed `Nat` is a `u64` here, so `Succ{acc}` is emitted as
`Term{ .nat = acc.nat + 1 }`. That addition is not `nat_chk`-guarded (the
runtime's `NAT_MAX` fail-stop is not reached from an expression position
without changing `runtime.zig`, which this phase must not touch). A Nat past
2^48-1 therefore wraps in the Zig lane where the JS lane throws. Nothing in the
acceptance criteria reaches that bound; Phase 5 should route it through
`nat_chk`.

## Gates not run

* `bun gates/test.ts` — **not run**. It needs the 48-mini ssh cluster, which
  this sandbox does not have. Its result is unknown here, not red.
* `bun gates/repo.ts` — **skipped because `ttok` is not installed** in this
  sandbox. It is not green; it is skipped for a missing tool.

`media/` and `paper/` are not part of this workspace upload; their deletions in
`git status` are workspace artefacts and were not touched.
