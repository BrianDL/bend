# Zig emitter: `Array.*` on the heap (Phase 6.5)

Issue #19. This is a RERUN: the previous attempt's tree was lost after it had
already hit the gate, so the fixes were re-applied from the recorded diff
recipe. Read the status table before trusting anything below.

## The nine rows

| program | JS | Zig | verdict |
|---|---|---|---|
| `queens` | 2063750025 | — | not re-measured this run |
| `bfs` | 651176970 | see "Gate" | see "Gate" |
| `mandelbrot` | 3101455856 | — | not re-measured this run |
| `histogram` | 122845198 | trap | **TRAP** (memory access out of bounds) |
| `hashmap` | 1307803744 | — | emitted/compiled, not run |
| `terrain` | 2572468224 | — | emitted/compiled, not run |
| `editdist` | 2229810577 | — | emitted/compiled, not run |
| `lexer` | 2401049475 | — | emitted/compiled, not run |
| `kmeans` | 1616398086 | — | emitted/compiled, not run |

`WRONG`/`TRAP` rows are results, not failures; none of the rows above is
weakened to make a number look better.

## How an Array is represented

`Term` gained one variant:

```zig
arr: []Term,   // a contiguous slice of Terms, owned by the heap
```

The tree (`ALeaf`/`ANode`) is **not** the Zig lowering: the flat slice is, which
erases the `&` discipline exactly as `bend2zig A` §A.1.4 records. The tree's
arithmetic still rules: `array_index(i, len) = i & (len-1)`, `array_len` fails
past `31 - lgs`, and `array_node_len` demands equal halves. `array_new(d, v,
lgs)` allocates `2^d` cells, every one `v`; `d + lgs > 31` is the depth
fail-stop. `get`/`get_unchecked` both read with the wrap mask (JS's
`$0[$1 & $0.length - 1]` has no bounds check either) and a zero-length array
yields unit rather than trapping. `set` writes in place and returns the array;
`swap` reads the old cell, writes the new one and returns the two-field `Sigma`
an ordinary `Tuple` constructor builds. `Array.fork`/`Array.join` need no entry:
in `base.bend` they are `(a, a)` and `a`.

Every primitive takes and returns a `Term`, so an intrinsic template is ONE
call. A `$0` written twice in a template would run its expression — and maybe
allocate — twice.

## Lifetime rule

An Array is a slice, so its block needs an owner. The owner is the **frame
region**:

```zig
pub fn bend_maze(_m_0: Term) Term {
    const zig_mark = array_mark();
    const zig_out = bend_maze__body(_m_0);
    if (!term_has_arr(zig_out)) array_release_to(zig_mark);
    return zig_out;
}
```

`zig_region` (in `bend2/comp.ts`) prints that wrapper around every def: mark on
entry, and on the way out release the region **unless** the escaping value still
reaches an Array (`term_has_arr` walks a `Ctr`'s fields; `Ctr`/`Clo` are inline,
so only slices need an owner). `array_release_to` restores the frontier and the
per-length free heads from the mark — exact, because a block is never split or
coalesced. A pre-region block released inside a region stays lost
(conservative, never unsound) and the heap is reset per entry.

**Exhaustion is still a `Step.fail`.** `Heap.fail(why)` latches; `run_loop`
reports `arena().why orelse ERR_HEAP`. No panic, no `unreachable`, no silent
zero. A depth overrun latches `ERR_ARRAY_DEPTH` the same way.

## Emitter changes (per-op spread, never a post-pass)

* `ZIG` entries for `Array.new/get/get_unchecked/set/size/swap`, each spread
  over the existing row: `{ ...OPERATIONS["Array." + k], ZIG: … }`.
* `Nat.add/mul/sub/min/max/is_lt/divmod` and `U32.log2` (the C formula,
  `31 - clz(x | 1)`).
* `zig_call` fills `$S` with the book's `Sigma` tag, as it already fills
  `$T`/`$F`; `Array.new`'s compile-time `lgs` is appended in `zig_expr`, exactly
  as `js_expr` appends it.
* `U32.min`/`max` stay wrapped in `zig_u32t`; `zig_bool`/`zig_ctr` are
  `comptime`-tagged.

## Tests

`zig test bend2/zig/runtime.zig` — 23 tests, all green, including the two new
ones:

* `an array region built and released returns live to its start`: 40,000
  regions, each building a 64-cell array, reading it and releasing it; `live`
  returns to its start and `top` to 0.
* `array allocation past the heap is a Step.fail, not a panic`: one `2^16`-cell
  array fills the heap, the next one cannot be served, the latch is set and
  `run_loop` reports `ERR_HEAP`.

## Regression

`queens` `.c` and `.mjs` are byte-identical to the `HEAD:bend2/comp.ts`
baseline (`JS_OK`, `C_OK`). The full 34-file sweep was not completed this run.

## `gates/` caveats

`bun gates/test.ts` cannot run here: it needs a 48-mini cluster, and
`gates/repo.ts` needs `ttok`. Both are skipped, not passed.
