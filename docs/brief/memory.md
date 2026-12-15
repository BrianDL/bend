# memory.md — heap, ownership, arena, arrays

Current state of the Zig backend's memory model. Emitter work is `bend2/comp.ts`; runtime work is `bend2/zig/runtime.zig`. Corrected against `master @ 95871860` where a source handoff had drifted.

## Heap model

```zig
pub const Term = union(enum) {
    u32: u32, f32: f32, nat: u64,
    str: []const u8,
    ctr: Ctr, clo: Clo, arr: []Term,
    unit: void,
};
pub const Ctr = struct { tag: u32, flds: []const Term };
pub const Clo = struct { f: *const fn (*anyopaque, Term) anyerror!Step, env: *anyopaque, env_len: usize = 0 };
```

`Term` is **16 bytes on `wasm32`** (`runtime.zig:342`). `Ctr` is a tag plus a slice, `Clo` is two pointers plus `env_len`; neither recurses by value, so both sit inline in the union. `Step.tail` carries a `Clo` **by value**: `run_tail(f: Clo, x: Term)`.

The heap is a fixed static array of **`HEAP_CELLS = 1 << 19`** `Term`s, zero-filled — the only backing a `wasm32-freestanding` module can have (`runtime.zig:361`, `627`). It holds a bump frontier `top`, one free-list head per block length (`free: [HEAP_MAX_FIELDS + 1]usize`), `live`, `peak`, and the exhaustion latch. `HEAP_MAX_FIELDS = 32`, `HEAP_MAX_RECYCLE = 4096`.

A block is one header cell plus its `n` field cells. The header carries the refcount; an `owned` bitmap marks every cell, one bit per cell (`runtime.zig:399`). `alloc(n)` takes a free-list block of the same field count, else bumps `top`: cost is one header plus `n` field cells and one free-list op, no search. Blocks are never split and never coalesced, which is sound because field counts are static. A block longer than `HEAP_MAX_FIELDS` is allocated and kept, never recycled. `live` counts live blocks, so a leak is an integer that did not return to its start. Zero-field constructors use `EMPTY_CTRS` and never touch the heap.

`Heap.allocator()` exposes the heap as a `std.mem.Allocator` over `Term`-sized cells: alloc, resize-in-place-only, remap, free; alignment above `@alignOf(Term)` is refused. `Heap.reset()` returns it to empty for a second run in one module.

**Exhaustion is a `Step.fail`, never a panic and never UB.** `Heap.alloc` returns `error.OutOfMemory` and latches `why = ERR_HEAP`; `run_loop` checks the latch after every tail step and returns `.{ .fail = ERR_HEAP }` (`"bend: the runtime heap is exhausted"`). `zig_ctrn` cannot `try`, so on exhaustion it returns `.unit` and a later `.ctr` read of that value traps.

A `Clo` carries a code pointer plus a heap-owned environment. Two closures made from one lambda site hold **separate** environments; a zero-capture closure stores `NO_ENV`, a real aligned `Term`, not `undefined`.

## Ownership and release

Leaked memory in a program compiled by purzig is acceptable and GC comes later; purzig itself must manage its own memory.

`heap_retain(t)` adds one owner to the block reachable from `t`. `Heap.release_term(t)` removes one owner and returns the block to its free list at zero. Per-tag arms:

- `.u32`, `.f32`, `.nat`, `.unit` — no block; no-op.
- `.str` — `[]const u8` borrowed from the caller's buffer; never freed.
- `.ctr` — releases the `flds` block **shallowly**; it does not walk the fields. A zero-field `Ctr` points at `EMPTY_CTRS` and owns nothing. Nested constructors are released when they are themselves matched or released.
- `.clo` — releases `Clo.env`; `Clo.f` is a code pointer and owns nothing. `NO_ENV` releases nothing.
- `.arr` — releases the slice block **flat**; cells are never walked, so each element owner is released only through its own cell.

The emitter releases a constructor once per consuming match arm: `zig_match` copies the used fields into locals, emits `heap_retain` for a field that escapes or is used more than once, then `heap_release(_a_0)` for the scrutinee. A field the arm does not mention is discarded with `_ = f;`. A `+`/Many value duplicated into a second owner must take `heap_retain` at the duplication site.

Array helpers obey the same one-owner rule: `array_new`, `array_clone` (flat) and `array_half` (flat) give every cell its own owner with `heap_retain`; `array_read` transfers that owner to the pair once; `array_is_leaf`, `array_leaf_item`, `array_low`, `array_high` each answer a `Term` with one owner, and the emitted arm retains it `uses - 1` more times and releases the scrutinee.

Invariants a change must not break:

- A block is released once per owner. The `owned` bitmap makes a second release a named `ERR_DOUBLE_FREE`, not a silent double free.
- Release is shallow. A released `.ctr` or `.arr` does not release what its fields or cells reach; those need their own owners.
- A `Term` copied into a place that outlives its expression gets `heap_retain`. The emitter cannot know a cell outlives an expression; the runtime owns that decision at fill and copy sites.
- `zig_entry` calls `Heap.reset()` in and out. That reset is the reclaim point for the accepted leaks: `Array.new`'s incoming owner of `v`, and the element overwritten by `array_set`/`array_put`.
- A `$pc` loop slot overwrite does not release the previous value (`MB-04`), and a discarded field block is not released (`MB-05`). Both leak one block per occurrence and are live; they are not a licence to weaken the once-per-owner rule elsewhere.

## Arena

The arena **is** the `Heap`: one static `[HEAP_CELLS]Term` array with `top` and the per-length free lists, lifetime = the module's. `Heap.reset()` clears `top`, the free lists, `live`, `peak` and the latch for a second run in the same module.

Allocated from it: constructor field blocks (`Ctr.flds`) via `zig_ctrn`/`zig_ctr`; flat array slices (`Term.arr`) via `array_new`/`array_clone`/`array_half`; closure environments (`Clo.env`) via `zig_mk_N`.

Not allocated: `Term.str` buffers (borrowed); scalars and `unit` (inline); zero-field constructors (`EMPTY_CTRS`); code pointers (`Clo.f`); anything whose alignment exceeds `@alignOf(Term)`.

There is **no per-def frame region** — no `array_mark`, `array_release_to`, `term_has_arr` or `ArrayMark` in either file. Ownership is per-block refcount and the entry reset is the only bulk reclaim.

## Arrays

An `Array<T>` has two legal shapes:

- **flat** — `Term{ .arr = <slice of Term> }`, produced by `array_new`, `array_clone`, `array_set` and the atomic helpers;
- **node-shaped** — `ALeaf{x}` (tag 27) or `ANode{xs, ys}` (tag 28), an ordinary `.ctr`, which is what `ALeaf{...}`/`ANode{...}` in source and `bend_build` produce.

Both shapes are accepted by the primitives **and** by the emitted match. `array_cells(a)` is the flat slice length or the leaf count of `ALeaf`(1)/`ANode(lo + hi)`. `array_cell`/`array_put` mask `i & (len - 1)` once at the top and descend by the low half's length — the flat order the JS lane's concatenating `array_node` produces. A write lands in the leaf's own block, in place. The Array branch of `zig_match` is `if (array_is_leaf(_a_0)) { <ALeaf arm> } else { <ANode arm> }`, **not** a `switch` on `.ctr.tag` with `else => unreachable`. Tags `27`/`28` are the book's, fixed because `base.bend` declares `Array` before any program's own types.

Tree arithmetic still rules: `array_index(i, len) = i & (len - 1)`; `array_len` fails past `31 - lgs`; `array_node_len` demands equal halves; `array_new(d, v, lgs)` allocates `2^d` cells, every one `v`, and `d + lgs > 31` latches `ERR_ARRAY_DEPTH`. `get`/`get_unchecked` read with the wrap mask and a zero-length array yields `unit` rather than trapping. `set` writes in place and returns the array. `swap` reads the old cell, writes the new one, returns the two-field `Tuple`/`Sigma` pair. `Array.fork`/`Array.join` need no entry: in `base.bend` they are `(a, a)` and `a`.

The atomic set is `Array.atomic.{add,and,or,xor,min,max,exch,cas,fadd}` plus `Array.clone` — nine `ZIG:` entries, ten runtime functions. Every op answers the book's pair (the array and the OLD value) as the same `Tuple` constructor `Array.get`/`Array.size`/`Array.swap` use. The last argument `$S` is the constructor tag and `zig_call` substitutes `zig_tag("Tuple")`; `zig_tag("Sigma")` is `0` and no match arm can name it. The gate is single-threaded, so each Zig function is the plain read-modify-write the C helper performs after its CAS loop wins — no mutex, spin loop or fence. `Array.atomic.cas` writes only when the cell equals `$2` and returns the old cell. `Array.atomic.fadd` rounds to binary32: `2^24 + 1` stays `16777216`.

Alias rules:

- each array cell owns its element; `array_new`, `array_clone` (flat) and `array_half` (flat) call `heap_retain` once per cell;
- `array_read` transfers the cell's owner to the pair once;
- `array_set`/`array_put` overwrite in place and do **not** release the replaced value — that owner leaks and is reclaimed by the entry reset;
- releasing an array block is flat; `Heap.release` never walks cells;
- `array_clone` of a node-shaped array answers the value twice instead of flattening it; `array_clone_node_shape` is flat-only.

The `array_wrong` diagnosis established that the wrong values were **tag mismatches**, not a 16-byte offset or a `ctr`/`u32` layout bug: `.ctr.tag` read on a `.arr`, `.ctr` on a `.unit`, `.u32` on a `.unit`, with a recycled heap word as the result. Two faces — primitives handling only `.arr`, and the emitted match handling only `.ctr` — plus a third fault: record elements aliased into a flat array's cells without a `heap_retain`. Current values of the four canaries: `array_size` 16081, `array_split_join` 145896, `bubble_sort_array` 653, `array_boxed_get` 777113.

## Leaks found and fixed — rules

A constructor block is released once per consuming match arm (`zig_match` / `heap_release`). A heap block is released once per owner, and the `owned` bitmap makes a second release `ERR_DOUBLE_FREE` (`Heap.retain` / `Heap.release`). A closure environment is released once per closure: `zig_mk_N` allocates it, two closures from one site hold separate environments, the `.clo` arm of `release_term` releases `Clo.env`, and a zero-capture closure releases nothing (`zig_mk` / `Clo.env`). An array cell's element is retained once per cell at fill and copy, and `array_read` transfers that owner once (`array_new` / `array_clone` / `array_half` / `array_read`). The heap frontier is reset once per entry, so `live` returns to 0 and a per-call leak shows as `peak` (`zig_entry` / `Heap.reset`). A string is borrowed once per source buffer (`Term.str`). An array block is released once per array owner, flat (`Heap.release_term` `.arr` arm).

## Arrays and the gate

Coverage in `tests/run/`: `array_size` (16081, flat array through a `match`, `ALeaf` through `array_size`), `array_split_join` (145896), `bubble_sort_array` (653, node-shaped through every primitive), `array_boxed_get` (777113, record elements + `ALeaf` + two reads of one slot — **the cell-aliasing canary**), `array_atomic_*` and `array_atomic_fadd_rounding` (pair value and cell state; fadd rounding `16777216`), `array_clone*`, `array_fork`, `array_redirect_race`.

Runtime tests are `zig test bend2/zig/runtime.zig`, 64/64: exhaustion as a `Step.fail` (`ERR_HEAP`, latch set, `live` back to 0 after reset); a structure built and taken apart with `live` returning to its start; a released block coming back from the free list with `top` unchanged; `array_new` giving each cell its own owner so a sibling release cannot free it.

A regression looks like: an array test's Zig value moving off its number, or diverging from the JS lane while the JS lane matches `#|`; a `PASS`ing array test becoming `TRAP` or `REFUSED`; `zig test bend2/zig/runtime.zig` dropping below 64/64 or a heap test not returning `live` to its start; `array_boxed_get` moving off 777113 (the per-cell retain has been lost); `array_size`/`array_split_join`/`bubble_sort_array` moving (one of the two shapes stopped being accepted); C or JS emission changing — the atomic lane checks 18 `bench/runtime/*` `.c`/`.js` files byte-identical and the repr lane checks 172 emissions with 0 diffs.
