# Handoff — #42 gameoflife: `Bool.and/or/xor/not` read a constructor as a u32

Issue: #42. Files changed: `bend2/comp.ts` (the four `Bool.*` ZIG entries),
`bend2/zig/runtime.zig` (`zig_bool_is`), this handoff.
`git diff --stat`: `bend2/comp.ts | 13 +++++++---`, `bend2/zig/runtime.zig | 12 ++++++++++++`.

**Nothing in the release path was touched**: `zig_match`, `Heap.retain`/`release`,
the `+`-binder emission and `zig_region` are byte-identical to `HEAD`
(MB-04/05's region, #41). No benchmark result was patched, no emitted `.zig`
was hand-edited for any value comparison, and C/JS emission is unchanged.

## Result

| lane | before | after |
|---|---|---|
| Zig (`gameoflife`, size 18, gens 32) | `2845200384` | **`2016151040`** |
| JS  (`gameoflife`, size 18, gens 32) | `2016151040` | `2016151040` |

Full run, one each (no hand-edited emission, `-OReleaseSmall`,
`node tools/run_zig_wasm.mjs`): JS 2m06s, Zig 3m27s.

## 1. The RNG question — answered, and the premise is false

**`gameoflife` does not call `io_random_u32`. The RNG cannot be the cause.**

Evidence, not reasoning:

```
$ grep -n "io_random_u32\|random" bench/runtime/gameoflife/main.bend
3:# from Bend3's par_gameoflife. 64*2^size random 4x4-toroidal soups, each packed
```

That is the only hit and it is the word "random" in a **comment**. No
`IO.random_u32`, no `io_random_u32`, no `IO.try`.

```
$ git log -S "io_random_u32" --oneline -- bench/runtime/gameoflife/main.bend
(empty)
```

No commit in the repository's history ever put `io_random_u32` in that file.

The soup seed is deterministic and purely arithmetic
(`bench/runtime/gameoflife/main.bend`):

```bend
def sim(ix: U32, g: Nat) -> U32:
  run(g, U32.and(U32.mul(ix, 2654435761), 65535))
```

`ix` is the soup index (`i + p`), so the soup set is a fixed function of `size`
and nothing else. Both lanes hash the same index the same way, so there is no
"different soups" divergence to explain.

The emitted Zig confirms it: `io_random_u32` appears in `full.zig` only in the
copied runtime prelude, as a declaration and its effect wrapper, never as a
call from `bend_main`:

```
1981:extern "env" fn io_random_u32() u32;
2009:fn io_random_u32_term() Term {
2010:    return Term{ .u32 = io_random_u32() };
```

(The issue's "two references" are `tests/io/random_u32.bend`, which draws twice
— `a : U32 <- IO.try(U32, IO.random_u32())` and `b : …` — not this benchmark.)

So the divergence is codegen after all, and it is not in the release path:
`exhausted=0 peak=20` was telling the truth.

## 2. The smallest diverging `size`, and what diverged there

Bisect on `size` (edit only `def size()`/`def gens()` in a copy under `/tmp`;
the benchmark is read-only):

| size | gens | JS | Zig at HEAD |
|---|---|---|---|
| 0 | 0 | `412051058` | **`367457453`** |
| 0 | 1 | `801430971` | **`1277669805`** |
| 1 | 2 | `2601177279` | **`1284554270`** |

**The smallest diverging `size` is 0** (64 soups), and it already diverges at
`gens = 0`, i.e. with **no `step` of the soup at all** — the soup census itself
is wrong, so nothing in the toroidal index, the SWAR popcount or the census
merge is implicated.

Shrinking below the benchmark (a probe that reuses the benchmark's own defs and
replaces only `main`; `head -n -2 main.bend` + a new `main`):

| probe | JS | Zig at HEAD | Zig after fix |
|---|---|---|---|
| `cfin(chunk(1n, 1, 0n, …))` — one soup, 0 gens | `740680266` | `740680266` | `740680266` |
| `cfin(chunk(1n, 1, 1n, …))` — **one soup, 1 gen** | `1678555283` | **`4161853180`** | `1678555283` |
| `step(sim(1, 0n))` — one board, one step | `16480` | **`31217`** | `16480` |
| `step_cell(sim(1, 0n), 0)` | `0` | **`1`** | `0` |
| `next_cell(1, 5)` | `0` | **`1`** | `0` |
| `b2u(Bool.or(U32.is_eq(5,2), U32.is_eq(5,3)))` | `0` | **`1`** | `0` |

The last row is the bug: `next_alive(n) = Bool.or(is_eq(n,2), is_eq(n,3))` with
`n = 5`. Both comparisons are false, and the emitted Zig said **True**.

### The 3-line probe (runs in seconds)

`/tmp/gol/probe_or.bend`:

```bend
import Base

def main() -> IO(Unit):
  IO.print(Bool.show(Bool.or(False{}, False{})))
```

```
$ bun bend2/main.ts probe_or.bend                          # JS lane
False
$ bun bend2/main.ts probe_or.bend -o p.zig                 # Zig lane, HEAD
… zig_bool(zig_u32(zig_ctrn(2, &.{})) != 0 or zig_u32(zig_ctrn(2, &.{})) != 0, 3, 2) …
True                                                        # WRONG
```

Whole `Bool` table (each probe prints `Bool.show(…)`, expected `False` except
`or(T,T)`, `and(T,T)`, `or(F,T)`, `or(T,F)`):

| probe | JS | Zig at HEAD | Zig after fix |
|---|---|---|---|
| `Bool.or(False,False)` | False | **True** | False |
| `Bool.and(True,False)` | False | **True** | False |
| `Bool.and(False,False)` | False | **True** | False |
| `Bool.not(False)` | True | **False** | True |
| `Bool.not(True)` | False | False | False |
| `Bool.xor(True,True)` | False | False | False |
| `Bool.or(False,True)` / `or(True,False)` / `or(True,True)` | True | True | True |
| `Bool.and(True,True)` | True | True | True |

## 3. The cause, precisely

`bend2/comp.ts`, the `Bool` intrinsic table, at `HEAD`:

```ts
or: "zig_bool(zig_u32($0) != 0 or zig_u32($1) != 0, $T, $F)",
and: "zig_bool(zig_u32($0) != 0 and zig_u32($1) != 0, $T, $F)",
xor: "zig_bool((zig_u32($0) != 0) != (zig_u32($1) != 0), $T, $F)",
not: "zig_bool(zig_u32($0) == 0, $T, $F)",
```

In this lane a `Bool` is **not** a u32 — `True`/`False` are `.ctr` terms with the
book's tags (`$T` = 3, `$F` = 2). `zig_u32(t)` is `return t.u32;`, i.e. it reads
the **`.u32` union field** of a Term whose active member is `.ctr`. For a `.ctr`
that word is the `Ctr{tag, flds}` header — a tag plus a slice pointer — which is
**nonzero for both tags**. So:

* `or`/`and` saw every operand as true → `or(F,F) = True`, `and(T,F) = True`;
* `not` saw every operand as true → `not(F) = False`;
* `xor` happened to come out right (`true != true` = false) only because both
  sides were forced to true.

`match` on a Bool was never affected: it emits `switch (x.ctr.tag)` and reads the
tag. Only the four `Bool.*` intrinsics took the u32 field.

In gameoflife this lands in `next_alive`, the survival rule:

```bend
def next_alive(+n: U32) -> U32:
  b2u(Bool.or(U32.is_eq(n, 2), U32.is_eq(n, 3)))
```

`Bool.or(False, False)` returned `True`, so **every live cell survived every
generation** (births were still correct, since `next_dead` uses `is_eq` alone).
That is a wrong answer with no allocation and no trap — exactly the reported
shape.

### The fix

`bend2/zig/runtime.zig`, next to `zig_bool`:

```zig
pub fn zig_bool_is(t: Term, comptime t_tag: u32) bool {
    return t.ctr.tag == t_tag;
}
```

`bend2/comp.ts`:

```ts
or: "zig_bool(zig_bool_is($0, $T) or zig_bool_is($1, $T), $T, $F)",
and: "zig_bool(zig_bool_is($0, $T) and zig_bool_is($1, $T), $T, $F)",
xor: "zig_bool(zig_bool_is($0, $T) != zig_bool_is($1, $T), $T, $F)",
not: "zig_bool(!zig_bool_is($0, $T), $T, $F)",
```

Each `$0`/`$1` is still written exactly once, so no expression (and no
allocation) is duplicated, and `or`/`and` keep their short-circuit — which is
what the base-def in the C/JS lanes does. One load and one compare per operand,
the same cost as the old `zig_u32` read.

## 4. Canaries — unmoved

Run through the same path as the fix (`-OReleaseSmall` wasm + `run_zig_wasm`):

| program | expected | JS | Zig |
|---|---|---|---|
| `queens` | `2063750025` | `2063750025` | `2063750025` |
| `nbody` | `3516450380` | `3516450380` | `3516450380` |
| `symreg` | `2383953211` | `2383953211` | `2383953211` |

`gameoflife` at the benchmark's own `size = 18`, `gens = 32`: **Zig
`2016151040` = JS `2016151040`** (and the documented small point
`size = 1, gens = 2` now gives `2601177279` in both lanes, as the benchmark
header says).

## 5. Regression — C and JS do not move

Baseline reproduced from `HEAD:bend2/comp.ts` in a clean `git archive HEAD`
tree (`/tmp/headrepo`), all `bench/runtime/*/main.bend` (34 files, C + JS):

```
$ diff -r /tmp/base_head /tmp/new && echo ALL_34_IDENTICAL
ALL_34_IDENTICAL
$ diff /tmp/base_head/queens.mjs /tmp/q.mjs && echo JS_OK   # JS_OK
$ diff /tmp/base_head/queens.c  /tmp/q.c  && echo C_OK      # C_OK
```

The change is confined to `ZIG` fields of four `OPERATIONS` rows plus one new
runtime function, so it cannot reach the C or JS text — and the 34-file diff
shows it did not.

`zig test bend2/zig/runtime.zig` (native, `--cache-dir /tmp`): **34/34 pass**,
including the MB-02/MB-07/MB-09 invariants.

## 6. Blast radius, and what is not fixed

Only books that use `Bool.and`/`or`/`xor`/`not` change their emitted Zig:

```
$ grep -ln "Bool\.\(and\|or\|xor\|not\)" bench/runtime/*/main.bend
bench/runtime/bfs/main.bend
bench/runtime/gameoflife/main.bend
bench/runtime/tree-bitonic/main.bend
```

* `gameoflife` — fixed (above).
* `bfs` — still has its two named faults (#42 does not include them); its Bool
  text changed, but it was already failing by name, not by value.
* `tree-bitonic` — the JS lane itself aborts (exit 134), so there is no oracle;
  `NO_ORACLE` before and after.

Pre-existing Zig-lane failures seen while spot-checking `tests/` are unchanged
by this fix, verified against the same files emitted from `HEAD`:
`tests/run/sieve_eratosthenes.bend` (`local constant '_p_0' shadows …`),
`tests/reg/intrinsic_arg_layout.bend` (`the zig target does not handle a partial
application yet`), and the `EMIT_FAIL` tests (`map_bit_native`,
`list_string_lookups`, `string_algorithms`, `tests/io/random_u32.bend`) fail
identically at `HEAD`.

`gates/test.ts` (needs the mini cluster) and `gates/repo.ts` (needs `ttok`) were
**skipped**; no gate was run.

## 7. Suggested follow-up

Add this as **MB-13** in `docs/memory-bugs-2026-12-03.md` (not done here to
avoid colliding with MB-04/05's edit of the same file, #41): *"a `Bool` is a
constructor; an intrinsic that reads it with `zig_u32` reads the union field of a
`.ctr` and is nonzero for both tags."* The same shape would bite any future
`Bool`-returning intrinsic — `zig_bool_is` is the only correct way to read one.

Scratch left outside the repo only (`/tmp/gol`, `/tmp/headrepo`, `/tmp/base_head`).
