# Zig runtime: the emitted code owns its memory (Phase 5.75, issue #15)

The Zig emitter compiled and ran, and the code it emitted did not own its
memory. `Term.ctr` was a `*const Ctr` pointing at `&.{ … }` — a temporary in
the frame of whoever built it — and nothing owned the pointee. Every gate that
passed was a *value* gate (`7=7`, `5=5`, `106=106`), which is why five phases of
green gates never caught it: none of them returned a constructor built from
runtime fields.

This phase makes the constructor a value and gives its fields an owner.

## 1. What became inline

`Term` is now

```zig
pub const Term = union(enum) {
    u32: u32,
    f32: f32,
    nat: u64,
    str: []const u8,
    ctr: Ctr,          // was *const Ctr
    clo: Clo,          // was *const Clo
    unit: void,
};
pub const Ctr = struct { tag: u32, flds: []const Term };
pub const Clo = struct { f: *const fn (*anyopaque, Term) anyerror!Step, env: *anyopaque };
```

`Ctr` is a `u32` tag plus a slice; `Clo` is two pointers. Neither recurses by
value, so both fit inside the union with no indirection. `Term` is 24 bytes.

What that buys, by construction:

* **the node has a stable home.** `zig_ctrn`/`zig_ctr` return a `Term`; the
  node is copied out of the building frame with the value. The
  dangling-constructor bug (`queens` returning tag 83521 where a `Stats`
  belongs) cannot be written any more.
* **`Step.tail` carries a `Clo` by value** (`run_tail(f: Clo, x: Term)`), so a
  tail step no longer reads a closure through a pointer either.

| Bend | before | now | owner |
|---|---|---|---|
| `Bool`, zero-field ctr | `*const Ctr` → static | `Ctr` value, `flds` len 0 | comptime/static (`EMPTY_CTRS`) |
| `U32`/`F32`/`Nat` | scalar arm | scalar arm | none needed |
| `String` | `[]const u8` | `[]const u8` | borrowed (caller's buffer) |
| `Maybe`/`Either`/`Result` | `*const Ctr` + stack slice | `Ctr` value + **heap** slice | the heap |
| `List<T>` / tree | `*const Ctr` + stack slice | `Ctr` value + **heap** slice | the heap |
| `Array<T>` | unsupported | unsupported | needs the heap (still refused) |
| closure | `*const Clo` + static env box | `Clo` value + static env box | static, **one live instance per site** |

The closure *environment* is the one pointer still not owned by the heap: it is
a per-site static box (`zig_mk_N`), so two closures created at the same site
share it, and a site inside a `$pc` loop overwrites its own environment on the
next turn. That is the remaining known-wrong shape (`symreg`, and any program
that makes two closures from one lambda site and holds both). It compiles and
runs now; it is not yet correct. Fixing it means allocating the env from the
same heap (`heap_new(T)`), which is the next step, not this one.

## 2. The heap, and why cells are reused

`bend2/zig/runtime.zig`, section `Memory`.

A fixed static array of `HEAP_CELLS = 1 << 16` `Term`s (1.5 MiB, zero-filled —
the only backing a `wasm32-freestanding` module can have) plus **one free list
per block length**:

```zig
pub const Heap = struct {
    cells: []Term,
    top: usize,                        // bump frontier
    free: [HEAP_MAX_FIELDS + 1]usize,  // free[n] = head of the n-cell list
    live: usize, peak: usize, exhausted: bool,
};
```

* `alloc(n)` pops the free list for exactly `n` cells, else bumps the frontier.
* `release(block)` pushes the block back on the list for its own length. Blocks
  are never split and never coalesced, which is enough because **field counts
  are static**: a block of `n` fields is interchangeable with any other.
* Blocks longer than `HEAP_MAX_FIELDS` (32) are allocated and kept — a
  constructor that wide is a record, not a search node.
* `live` counts live *blocks*, so "no leak" is one integer.

**Why reuse is not optional.** `merkle` builds on the order of 2^22 cells and
`queens` more than 2^21 over a run. A never-free bump arena sized for that is
hundreds of megabytes; one that panics at 2^21 is the shoebox again. So the
emitter hands a block back the moment it is spent: a Bend value is linear, and
a match that has copied a constructor's fields into locals has consumed it. In
`zig_match` each constructor prong now emits

```zig
52 => {
    const _a_0_f0 = _a_0.ctr.flds[0];
    const _a_0_f1 = _a_0.ctr.flds[1];
    heap_release(_a_0);
    …
},
```

and discards (`_ = f;`) any field binding the arm does not mention, so Zig's
unused-constant rule stays satisfied.

Release is **shallow**: it returns the block, not the blocks of the constructors
inside it. Those are freed when *they* are matched. A value that is never
matched, or a value shared between two owners, therefore leaks a block or
double-frees one; Bend's linearity is what makes that a non-issue for the
benchmarks here, and a refcount (or the C runtime's own ring discipline) is
what would make it a non-issue in general.

`Heap.allocator()` exposes the same heap as a `std.mem.Allocator` (alloc,
resize-in-place-only, remap, free, over `Term`-sized cells), so ordinary Zig
code can allocate from it. Alignment above `@alignOf(Term)` is refused rather
than mis-served. `Heap.reset()` returns the heap to empty for a second run in
the same module.

## 3. Exhaustion is a `Step.fail`

Never a panic, never UB:

* `Heap.alloc` returns `error.OutOfMemory` and latches `exhausted = true`.
* `zig_ctrn` cannot fail in a position the emitter can `try` from, so on
  exhaustion it returns a well-formed `.unit` term (no UB) and leaves the latch
  set.
* `run_loop` checks the latch after every tail step and returns
  `.{ .fail = ERR_HEAP }` (`"bend: the runtime heap is exhausted"`).
  `err_text(error.OutOfMemory)` is the same string.

So an out-of-memory program is a fail-stop, exactly like `NatPastMax`.

## 4. The two new tests

`zig test bend2/zig/runtime.zig` — **21 tests, all pass** (19 before).

* `"an exhausted heap is a Step.fail, not a panic"` — a `Hog` closure
  allocates 2 cells per tail step; `run_loop` is driven until the heap is
  empty and the result is asserted to be `.fail` with `ERR_HEAP`, with
  `exhausted` set, with `alloc` returning `error.OutOfMemory`, and with `live`
  back to 0 after `reset`.
* `"a structure built and taken apart leaks nothing"` — builds
  `Stats{1,2,3}` and `Pair{Stats,9}`, reads the nested field, releases both,
  and asserts `arena().live` is back to its starting value; asserts a zero-field
  constructor never touches the heap; asserts a released block comes back **from
  the free list** (`arena().top` unchanged) with the right contents; and repeats
  the whole thing through `arena().allocator()` / `free`, so a leak shows up as
  a count that did not return to zero.

## 5. Measured

**`queens` returns `2063750025`**, the JS lane's value, in both
`-OReleaseSmall` (72 s) and `-O Debug` (**7 m 10 s**, `EXIT=0`, the whole
17×17 `d=17, n=17, lim=11730` run). It previously returned tag `83521`.

Phase 1 measurement — every `bench/runtime/*` emitted with `HEAD:bend2/comp.ts`
versus the working tree, then compiled with
`zig build-exe -target wasm32-freestanding -OReleaseSmall`:

| benchmark | before | after |
|---|---|---|
| gameoflife | compile error | **OK** |
| merkle | compile error | **OK** |
| nbody | compile error | **OK** |
| queens | compile error | **OK** |
| raytrace | compile error | **OK** |
| symreg | compile error (4) | **OK** |
| tree-bitonic | compile error | **OK** |
| tree-matmul | compile error (4) | **OK** |
| tree-radix | 2 errors | 2 errors, same text (pre-existing: `_a_0` shadows a parameter) |
| `_pin_`, bfs, editdist, hashmap, histogram, kmeans, lexer, mandelbrot, terrain | refused at emit | **refused at emit, unchanged** |

So **eight of the nine benchmarks that used to fail to compile now compile**,
and the emitter-level refusals did not move at all: all nine still die on
`the zig target does not handle the intrinsic Array.new`. `Array` is the one
shape that genuinely needs an allocator for its *length*, and it is untouched
here — that is the next piece of work, and it now has a heap to allocate from.

## 6. The 34-file regression

`bench/runtime/*` re-emitted for the `.c` and `.mjs` lanes and compared byte for
byte against a baseline reproduced from `HEAD:bend2/comp.ts`:

```
REGRESSION_FAIL=0     (34 files: 17 benchmarks × .c/.mjs, 34/34 identical)
```

`comp.ts` changes are confined to the Zig emitter (`zig_expr`'s `Ctr` case,
`zig_lam`'s two closure terms, `zig_match`'s prongs). The C and JS lanes share
none of that text, which the diff confirms.

## 7. Gates and caveats

* `gates/test.ts` — **skipped**: it needs the 48-mini cluster.
* `gates/repo.ts` — **skipped**: it needs `ttok`.
* `media/` and `paper/` are not in this workspace; their `git status` `D` lines
  are expected and were not staged.
* `zig build-exe` exits 0 while printing `error:`, so every compile above was
  judged by grepping its output, not by its status.
* **`nbody` now compiles and runs but its value is still wrong**:
  `1493348040` from the Zig lane against `3516450380` from the JS lane
  (`bend bench/runtime/nbody/main.bend`). It did not compile at all before this
  phase, so this is a new measurement, not a regression — but it is not a pass,
  and it is the next thing to chase. `raytrace` also compiles now and was not
  run to completion (its JS value is `1924309504`).
* `queens` in `-O Debug` is slow (it is ~5× the ReleaseSmall run and the
  ReleaseSmall run is already 72 s), so the Debug gate was run with a long
  timeout once, as the issue requires, because `-OReleaseSmall` hides
  union-field bugs.
* Still refused: `Array.new` and friends (needs an `Array` slice over the heap).
  Still wrong: a closure environment is a per-site static box (one live
  instance per site).
