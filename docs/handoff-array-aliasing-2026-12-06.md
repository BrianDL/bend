# Handoff — Array cell aliasing (#98), 2026-12-06

## What was wrong

`array_new` filled every cell with the **same** `Term` and never called
`heap_retain`. An array of records therefore had N cells aliasing **one** block
with refcount 1:

* `Array.get` hands a cell out; the `Sigma` pair is a `zig_ctrn` block that
  takes that owner and gives it back when the pair is released.
* The first such release dropped the block to 0 and freed it, while the sibling
  cells still pointed at it. A later read of a sibling read recycled cells —
  that is the `3978616657` in `array_boxed_get`.

This is a distinct fault from the flat-vs-node representation (#89), which is
already fixed at `8169015` and was **not** touched here.

## What changed (runtime only — no C/JS emission change)

Only `bend2/zig/runtime.zig`; `bend2/comp.ts` was not modified, so the emitted
Zig/C/JS text is byte-identical. The retain belongs in the **runtime**, because
the runtime owns the heap and the refcount header; the emitter has no way to
know a cell is a place that outlives the expression.

Three bulk fills now give each cell its own owner with the runtime's existing
`heap_retain` convention (the same call `array_take` and the emitter's
"value copied into a place that outlives its expression" sites use):

| Site | Call that takes ownership | When ownership transfers |
| --- | --- | --- |
| `array_new` | `heap_retain(v)` once per cell, before `c.* = v` | At the fill. Each cell is its own owner; the caller's incoming owner of `v` is **not** consumed (one leaked owner per `Array.new` of a heap value, reclaimed by the entry reset). |
| `array_clone` (flat branch) | `heap_retain(c)` for every cell of the fresh copy, after `@memcpy` | At the copy. Original and clone each hold an owner per element. |
| `array_half` (flat branch, `array_low`/`array_high`) | `heap_retain(c)` for every cell of the copied half, after `@memcpy` | At the copy. Parent and half each hold an owner per element. |

`array_read` / `array_cell` did **not** change: they hand the cell's existing
owner to `array_pair` (`zig_ctrn`), which is where ownership transfers to the
pair block. With a per-cell owner in place that hand-off is now balanced.
`array_put` / `array_set` still overwrite the cell in place and do not release
the replaced value: an Array's block is released FLAT (`Heap.release` never
walks cells), so the old element's owner is simply leaked — the same
documented, entry-reset-reclaimed leak the lane already accepts.

## Result

* `tests/run/array_boxed_get.bend` prints **777113** (was `3978616657`).
* `array_size` 16081, `array_split_join` 145896, `bubble_sort_array` 653 —
  unchanged.
* `zig test bend2/zig/runtime.zig` — **64/64** (was 63; one new test,
  `array_new gives each cell its own owner, so a sibling release cannot free it
  (#98)`, asserts the shared block, a release through one cell, and that a
  write through a sibling cell is not visible through the other).

## Leak note (expected, not a regression)

A per-cell retain RAISES the live-block count; that is the point, not a
regression. `merkle` / `tree-matmul` already TRAP on `ERR_HEAP` and this change
does not fix them (it can only raise their peak). No currently-passing test
checked here traps on heap exhaustion after this change.

## Not done (out of scope, per the issue)

* `array_fork_unshare` (clone/unshare path) — separate issue.
* `array_clone_node_shape` — node shape stays deliberately flat-only.
* Full 134-test sweep, `gates/zig_local.ts`, `gates/coverage.ts`.
