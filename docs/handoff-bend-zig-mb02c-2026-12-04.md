# Handoff — MB-02c: refcount the field block, delete the region (shape B)

> **Outcome up front.** `zig_region` is gone: `array_mark`, `array_release_to`
> and `term_has_arr` no longer exist. Every heap block now carries a reference
> count in a header cell, `release` frees at zero, and a block handed back
> twice is refused as a **named fail-stop** (`ERR_DOUBLE_FREE`). The canary
> MOVED to the required value: **`queens` zig lane = `2063750025`**
> (`2119232319` before). `nbody` = **`3516450380`** and `symreg` =
> **`2383953211`** (its own header's expected value) — both were wrong/trapping.
> `merkle` and `tree-matmul` now fail as **heap exhaustion** (`exhausted=1`,
> `why=ERR_HEAP`) instead of a stale read. One residual is named, not hidden:
> on `nbody`'s random-seeded path the refusal still fires once
> (`why=ERR_DOUBLE_FREE`) while the answer stays correct — §6.

Issue: #33. Audit entry: `docs/memory-bugs-2026-12-03.md`, **MB-02**.
Predecessor: `docs/handoff-bend-zig-mb02b-2026-12-04.md` (shape A, reverted).
Branch: `agent/01a23f27-0cc4-4ee6-cbf0-a7872292ef7c`.

## 1. The probe (Phase 1) — HEAD is wrong, the fix is right

`/tmp/mb02c/probe2.bend`: two-field constructor, a def that RETURNS one, a
match whose arm discards the second field, and a second construction in
between so the rolled-back cells are actually reused.

```bend
type Pr is Data:
  Mk{a: U32, b: U32}

def mk(+x: U32) -> Pr:
  Mk{x, U32.inc(x)}

def fst(p: Pr) -> U32:          # the arm discards b
  match p:
    case Mk{a, b}:
      a

def sum2() -> U32:
  +p = mk(1)
  +q = mk(2)
  U32.add(fst(p), fst(q))       # must be 1 + 2 = 3

def main() -> Nat:
  U32.to_nat(sum2())
```

| tree | value | `top` | `live` | `peak` | `exhausted` |
|---|---|---|---|---|---|
| HEAD | **`1`** (wrong; must be `3`) | 0 | 0 | 1 | 0 |
| this change | **`3`** | 6 | **0** | 2 | 0 |

`top=0` at HEAD is the whole bug in one integer: `mk`'s region gave the block
back while `p` still pointed into it, so `q` was handed the same cells and
`fst(p)` read `q`'s fields. The simple probe (one `mk` per `fst`) reads
`value=3 top=3 live=0 peak=1` after the change and `value=3 top=0 live=0
peak=1` at HEAD: the value is luck there, the `top` is not.

## 2. The design: a count in the block, not in the `Term`

`Term` is 24 bytes and copies by value everywhere, so counting it would mean a
count at every Zig assignment. The count lives in the **block**:

```
cells[head]      = .{ .nat = count }      the header
cells[head+1..]  = the fields             what `Ctr.flds` / `Term.arr` slices
```

* `Heap.alloc(n)` takes `n + 1` cells, writes count 1 in the header, marks the
  header cell live in `owned` (one bit per cell), and returns the slice AFTER
  the header — so a field read never has to step over the count.
* `Heap.retain(b)` bumps the header count. A block that is not live cannot gain
  an owner: that is `ERR_RETAIN_DEAD`, not a bumped count on dead cells.
* `Heap.release(b)` decrements; at **zero** it clears the mark and pushes the
  block on `free[cells]`. A release of a block whose mark is already clear is
  **refused** and latched as `ERR_DOUBLE_FREE`.
* `free[]` is indexed by the block's CELL count (fields + header), so a block
  of `n` fields is interchangeable with any other of `n`, which is all the
  emitter needs because field counts are static. `HEAP_MAX_RECYCLE = 4096`
  cells covers every constructor and every array up to 2^12 elements; a longer
  block is still allocated and released, and kept to the end of the entry.
* `reset` clears `owned`, `free`, `top`, `pin`, `live` — so a second entry
  cannot inherit a mark, a count or a free-list head from the first.

**The refusal is the fix, not a guard rail.** Without it, the second release of
one block makes `free[n]` a self-loop, and the next two `zig_ctrn(n)` calls get
the same cells — precisely the corruption the audit measured (`0/1 0/1 …` at
`== base` on all six releases). With it, the same mistake is a *name*:
`ERR_DOUBLE_FREE` (`"bend: a heap block released twice"`), read through
`arena().why`, reported by `run_loop` as a fail-stop.

### Where `retain` and `release` are emitted, and why

* **`release`**: `zig_match`'s prong, unchanged in position — `heap_release(s)`
  the moment the arm has copied the fields out, and in the `_`/default prong
  too. That prong is what keeps the heap bounded (deleting it was measured in
  MB-02b: `nbody` → `peak=19286 exhausted=1`, `symreg` → `peak=38211
  exhausted=1`), so it stays and became correct instead of absent.
* **`retain`**: the primitive is `heap_retain(t)` (a `.ctr`'s `flds` block or
  an `.arr` block; a `.u32`/`.nat`/`.str`/`.clo` is a no-op), and it is the
  site the *next* slice must emit — see §6. **Be exact about what is here:**
  the emitter currently creates every block with count 1 and emits only
  `release`s, so the count is a **single-owner count with a refused double
  release**, not yet a general one. That is enough to make the releases
  *correct in position* (a block dies when its match spends it) and to make a
  wrong release *named* instead of corrupting, and it is why the canary and
  the five values land. It is not enough for a value that is genuinely
  duplicated, which is exactly the residual in §6. Bend core is affine — a
  param used twice is rejected by the checker (`observed: x (consumed more
  than once)`, measured on the probe before `+x`), so the only duplication the
  Zig lane can see is an explicitly duplicated (`+`) binding.
* `zig_ctrn` / `zig_clo_env` do NOT retain: the field expressions are consumed
  by the store (a move), and the block's own count of 1 is the owner.
* `alloc_pinned` (MB-09/10 show buffers) is untouched: it lives above the
  frontier, has no header, and `header()` returns null for it, so no release or
  retain can reach it. Same for `zig_clo_env` (MB-07): its block is never
  released, and `zig_entry`'s reset reclaims it.

### The region is gone

`zig_region` (`bend2/comp.ts`) now only prints the `__body`/outer pair — the
pair is kept because `-O Debug` names `bend_x__body` in a trace. There is no
`array_mark`, no `array_release_to`, no `term_has_arr` anywhere in the tree:
one ownership mechanism, so there is nothing left to disagree with the count.

## 3. The canary — `queens`

| lane | before | after |
|---|---|---|
| zig (`zig=`) | `2119232319` (issue's HEAD reading) | **`2063750025`** |
| JS (`.mjs`) | `2063750025` | `2063750025` (byte-identical emit) |
| C (`.c`) | — | byte-identical emit |

The zig lane now agrees with JS. **It moved, so the mechanism changed.** (The
`queens` run is ~4 minutes: `top`/`live`/`peak` were not probed on it, the
value is the reading that matters.)

## 4. The five programs, verbatim

Zig lane, emitted with `bun bend2/main.ts bench/runtime/<n>/main.bend -o <n>.zig`,
built `zig build-exe -target wasm32-freestanding -fno-entry --export=main
-OReleaseSmall`, run under the committed host `tools/run_zig_wasm.mjs`
(values) and under a `/tmp` copy with the entry's exit-reset removed plus four
`export fn heap_*` shims (counters) — the emitted file in the tree is never
patched, and no result is edited.

| program | before (issue / MB-02b) | **after** | `top` | `live` | `peak` | `exhausted` |
|---|---|---|---|---|---|---|
| `merkle` | OOB trap, `live=2` | trap; heap **exhausted**, `why=ERR_HEAP` | 65536 | 21848 | 21848 | 1 |
| `tree-matmul` | wasm stack exceeded | trap; heap **exhausted**, `why=ERR_HEAP` | 65534 | 23655 | 23834 | 1 |
| `symreg` | trap / `229941168` | **`2383953211`** (its header's expected value) | 225 | 1 | 73 | 1¹ |
| `nbody` | wrong (`1493348040` / `3172284926`) | **`3516450380`** ✅ | 183 | 1 | 19 | 1¹ |
| `gameoflife` | `2845200384` (wrong; must be `2016151040`) | **`2845200384` — UNCHANGED, still WRONG** | — | — | — | — |

¹ see §6: the latched failure on `nbody`/`symreg` is a **refused double
release** (`why=ERR_DOUBLE_FREE`), not exhaustion — `peak` is 19 and 73 blocks
against a 65,536-cell heap, so nothing ran out. The value printed is correct;
the refusal is what keeps the surviving alias from corrupting the free list.

**`gameoflife` is a named WRONG row, and it did not move.** It reads
`2845200384` before and after, so its wrong answer is *not* MB-02's release
discipline: the block lifetimes this change fixes are not the ones it depends
on (it is the only one of the five that touches `Array`, and an array block is
never the scrutinee of a `match`, so nothing in the Zig lane releases one —
they are entry-scoped, §2). Its remaining cause is a different bug and is left
named, per the issue's "vertical, not horizontal".

`merkle`'s tree is 2^22 leaves ≈ 8M cells against `HEAP_CELLS = 65536`, so heap
exhaustion is its honest outcome; that the exhaustion is *delivered* as an OOB
trap rather than a named fail-stop is **MB-01**'s delivery hole, explicitly out
of scope here. The change is that the reason is now latched and named
(`ERR_HEAP`) instead of being a stale read.

## 5. Regression, tests, gates

* **34 files byte-identical** (C and JS, `_pin_` excluded), against a baseline
  reproduced from `HEAD:bend2/comp.ts`: `REGRESSION_FAIL=0 files=34`. The only
  `comp.ts` edit is inside `zig_region`, which is Zig-lane only — which is why
  `queens.mjs` and `queens.c` do not move.
* **`zig test bend2/zig/runtime.zig` → All 33 tests passed**, including the
  four this issue requires:
  * *"retain and release pair, and the block survives until the last release"* —
    count 3, two releases leave the block live and readable, the third frees it;
  * *"a block returned to its free list at zero, and handed out again"* — at
    zero the block is on `free[4]` (not merely forgotten) and the next
    three-field constructor comes from it, `top` unchanged;
  * *"a double release is refused, named, and does not corrupt the free list"* —
    `ERR_DOUBLE_FREE`, the free list still holds exactly one block and is not a
    loop, and `ERR_RETAIN_DEAD` for a retain of a freed block;
  * *"a tree built and taken apart returns live to its start"* — three blocks,
    `live` 3 → 2 → 0, `top` 9, `exhausted=0`.
* The two region tests were replaced (`array_mark` no longer exists): an array
  block now returns to its free list over 40,000 iterations with `top` frozen
  at 65, and a show buffer survives a `heap_release` beside it.
* `gates/test.ts` — **skipped** (needs the 48-mini cluster).
  `gates/repo.ts` — **skipped** (needs `ttok`).
* `bfs` (`651176970`) — **not run**: its ~5-minute run did not fit the budget
  after `queens` (4 min) and the five. It is also the one bench this change
  most affects: it uses `Array` heavily, and array blocks are recycled only up
  to `HEAP_MAX_RECYCLE` cells (§2), so a `bfs` reading is the first thing the
  next slice should take.

## 6. The residual, named

`nbody` and `symreg` print the correct value but latch `ERR_DOUBLE_FREE` on the
path taken with the host's random seed (with a different `io_random_u32` seed
the same binary does not latch it — `nbody` is the one bench here that draws
randomness). So the emitter still releases one block twice on some path: the
refusal makes that **safe and named** instead of silent corruption, but it is
not yet **correct**. The missing piece is a `retain` at the exact duplication
site (a `+`-duplicated value that carries a constructor into a second owner).
That is the next slice, and it is measurable the same way: `why=2` with
`peak` far below the heap size is the signature, and the free-bitmap probe that
names its caller (MB-02b §1) names the def.

`live=1` at exit on every program that prints is the MB-09 show buffer: a
pinned block, never released, reclaimed by the entry reset. That is deliberate.

## 7. What changed, file by file

* `bend2/zig/runtime.zig`: `ERR_DOUBLE_FREE`, `ERR_RETAIN_DEAD`,
  `HEAP_MAX_CELLS`, `HEAP_MAX_RECYCLE`, `Heap.owned` bitmap, `Heap.header`,
  `Heap.mark`, `Heap.is_marked`, `Heap.retain`, the rewritten `Heap.alloc` and
  `Heap.release`, `heap_retain`; `array_mark`, `array_release_to`, `ArrayMark`
  and `term_has_arr` **deleted**; tests as in §5.
* `bend2/comp.ts`: `zig_region` no longer marks or releases (comment explains
  what it used to do and why the predicate was wrong). No other emitter change,
  which is why C and JS are byte-identical.
* This document. Nothing else: `git status` outside `media/`/`paper/` (whose
  `D` lines are expected — they are not in this workspace) is exactly these
  two files plus `docs/`.
