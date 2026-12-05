# Handoff: `Array` in the Zig lane — both shapes, every path

Closes the cause #89 measured (issue #90): the Zig lane had TWO `Array`
representations and no path accepted both. **Both paths now accept both.**

## What was chosen, and why

The issue offered two ways. Neither alone meets the bar:

* **Option 1 (primitives accept `ALeaf`/`ANode`) alone fixes only
  `bubble_sort_array`.** `array_size` and `array_split_join` fail on the
  *other* face — the emitted `switch (_a.ctr.tag) {27/28}` reads `.ctr.tag`
  off a flat `.arr`. That face lives in emission (`zig_match`), not in the
  primitives, so no runtime-only change can move those two numbers.
* **Option 2 (lower `ALeaf`/`ANode` to a flat `.arr` at construction)**
  changes the shape of every emitted array literal and every program that
  builds one, for no extra benefit: the primitives still have to understand
  the node shape, because `zig_ctrn(28, ...)` is what `ANode{...}` in source
  compiles to today.

So: **option 1 for the primitives, plus the minimum of option 2's match
lowering.** Both representations are legal values, and the one place that had
to stop caring which one it got is the emitted match.

## The change

`bend2/zig/runtime.zig` — `array_read`, `array_size`, `array_set` (and every
`array_swap`/`array_atomic_*` built on them) now take either shape:

* `array_cells(a)` — the cell count: a flat slice's `len`, or the leaf count of
  an `ALeaf`(1)/`ANode(lo + hi)` tree.
* `array_cell(a, i)` / `array_put(a, i, v)` — mask `i & (len-1)` once at the
  top, then descend by the length of the LOW half, which is exactly the flat
  order the JS lane's `array_node` (a concatenation) produces. A write lands in
  the leaf's own heap block, in place, which is what `array_swap` needs (it
  answers the array it was handed, not `array_set`'s return).
* `array_is_leaf` / `array_leaf_item` / `array_low` / `array_high` — the match
  helpers. Each answers a Term with ONE owner the caller holds, so the emitted
  arm retains it `uses - 1` more times and `heap_release`s the scrutinee.

The tags `ARRAY_LEAF_TAG = 27` / `ARRAY_NODE_TAG = 28` are the book's
(`zig_tag` in `comp.ts` numbers `Object.keys(book.ctrs)`), fixed because
`base.bend` declares `Array` before any program's own types.

`bend2/comp.ts` — **only** the Array branch of `zig_match` (not `zig_expr`'s
`Mat` case, not `emit_match`, not the C/JS lanes):

```zig
if (array_is_leaf(_a_0)) { <ALeaf arm> } else { <ANode arm> }
```

instead of `switch (_a_0.ctr.tag) { 27 => ..., 28 => ..., else => unreachable }`.
That is the JS lane's `length === 1` test and its two `slice` eliminations, so
`grep 'else => unreachable'` on an array path is no longer the mechanism.

## Measured (emit → `zig build-exe -target wasm32-freestanding -OReleaseSmall` → `tools/run_zig_wasm.mjs`)

| test | before (zig) | after (zig) | js / want |
|---|---|---|---|
| `bubble_sort_array` | `0` | `653` | `653` |
| `array_split_join` | `0` | `145896` | `145896` |
| `array_size` | `16000` | `16081` | `16081` |

* `zig test bend2/zig/runtime.zig` → **63/63** (unchanged, none weakened).
* C/JS byte-identical: 172 emissions (86 tests × `.c` + `.mjs`) `cmp`ed
  against `git archive HEAD` — **0 diffs**. The other 48 `tests/run` files
  refuse to emit in both trees (pre-existing).
* No new `error:` in any array test's build; no new
  `expected ... argument(s)`.
* `zig fmt --check` fails on the emitted `.zig` before and after (pre-existing).

## Still wrong, on purpose

* **`array_boxed_get`**: `3226646518` → `3226646521`. Still WRONG, same cause
  #89 named (record elements aliased into a flat array's cells with no
  `heap_retain`, so every cell is one refcount-1 block). The `ALeaf` half of it
  now reads the real element; the aliasing half is untouched and is its own
  issue.
* `array_fork_unshare`: `0` → `2` (js `4`, want `7`) — still WRONG either way;
  it now reads the node-shaped array instead of answering `0`. Not chased.
* `array_lent` (zig `5` == js `5`, want `19`), `array_map_loop` and
  `const_array_op_js` (emit/run refusals): unchanged, pre-existing.

## Not done

`array_clone` of a node-shaped array still answers the value twice (no cells to
copy) rather than flattening it the way JS's `slice()` does. No test in the bar
reaches it; it is the same shape of gap as `array_boxed_get`'s aliasing and
should go with it.
