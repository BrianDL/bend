# Handoff — `bfs` re-measured after the refcount, and MB-01's `ERR_HEAP` panic against `queens` (2026-12-04)

Issue: #39. **A measurement run: no source in the tree was changed.** `git diff`
on `bend2/` is empty; the only file added is this one. Part B needed no edit
because the panic is **already at HEAD** (§2).

Branch: `agent/01a23f6b-9c0f-b375-14ef-8c4c8bb2b181`, cut from `c20d8d5`
("docs: memory-bug status after the fix wave", #38).

## 0. How every reading was taken

Emit, then append four counter exports to the **`/tmp` copy only** (the method
`docs/handoff-bend-zig-mb02-2026-12-04.md` and `…-mb03-…` used; the emitted
text and the runtime are untouched):

```bash
cd /tmp/bun/workspace/bend2zig/bend
bun bend2/main.ts bench/runtime/<n>/main.bend -o /tmp/pa/<n>.zig
```

```zig
export fn heap_top() u32 { return @intCast(arena().top); }
export fn heap_live() u32 { return @intCast(arena().live); }
export fn heap_peak() u32 { return @intCast(arena().peak); }
export fn heap_exh() u32 { return @intFromBool(arena().exhausted); }
```

```bash
zig build-exe -target wasm32-freestanding -fno-entry --export=main \
  --export=heap_top --export=heap_live --export=heap_peak --export=heap_exh \
  -OReleaseSmall --cache-dir /tmp/zc <n>.zig        # output grepped for `error:`
timeout <T> node /tmp/run_counters.mjs <n>.wasm
```

Two extra probes were used to name the latch, on further `/tmp` copies of the
same emitted file (`why_code`, and for `bfs` the free-list occupancy):

```zig
export fn why_code() u32 {                     // 1=ERR_HEAP 2=ERR_DOUBLE_FREE
    const w = arena().why orelse return 0;     // 3=ERR_RETAIN_DEAD 0=none
    if (std.mem.eql(u8, w, ERR_HEAP)) return 1;
    if (std.mem.eql(u8, w, ERR_DOUBLE_FREE)) return 2;
    if (std.mem.eql(u8, w, ERR_RETAIN_DEAD)) return 3;
    return 99;
}
export fn free1025() u32 {                     // head of the 1025-cell list
    const h = arena().free[1025];
    return if (h == std.math.maxInt(usize)) 0xFFFFFFFF else @intCast(h);
}
export fn freenonempty() u32 {                 // how many lists hold anything
    var n: u32 = 0;
    for (arena().free) |h| { if (h != std.math.maxInt(usize)) n += 1; }
    return n;
}
```

`trap="unreachable"` in every line below is the host's `WebAssembly` error for
a Zig panic on `wasm32-freestanding`: the panic text is **not** in the ABI (the
same limit `…-mb11-12-…` §1 documented). `why_code` is how the name is read
here.

## 1. PART A — `bfs` on the zig lane at HEAD

`bfs` big is `batch!(size(), 0)` with `size() = 19n`, i.e. 2^19 mazes.
Verbatim, three consecutive runs, identical every time (600 s timeout, run in
51 ms):

```
main=undefined trap="unreachable"
heap_top=65535 heap_live=383 heap_peak=383 heap_exhausted=1
stdout=""
ms=51
why_code=1            # ERR_HEAP
free[1025]=-1         # NONE
nonempty_free_lists=0
```

JS lane, same source, `bun bend2/main.ts bench/runtime/bfs/main.bend`:

```
651176970
```

So at HEAD:

| lane | `bfs` big |
|---|---|
| JS | **`651176970`** (matches the pre-#35 reference) |
| Zig | **no value — traps**, `heap_exhausted=1`, `why=ERR_HEAP` |

**The claim "`bfs` = 651176970 on the zig lane" is refuted at this HEAD.** It
was true before #35; the refcount tree does not reproduce it. The zig lane
prints nothing and traps.

### The 4096 hypothesis: refuted

The issue's hypothesis was that `bfs` — the only benchmark that allocates
`Array` blocks in quantity — is the benchmark most exposed to
`HEAP_MAX_RECYCLE = 4096`, and that the recycle list is what fails it.

| reading | value | vs `HEAP_MAX_RECYCLE = 4096` |
|---|---|---|
| `heap_peak` (live **blocks**, high-water) | **383** | **9.35 %** — the list never came close to full |
| `heap_top` (bump frontier, in **cells**) | **65535** | of `HEAP_CELLS = 65536` → **99.998 %** |
| `nonempty_free_lists` at the trap | **0** | not one block of any size was ever recycled |
| `free[1025]` at the trap | **NONE** | the 1025-cell class (`Array` of 1024 + header) was never returned |

`bfs`'s arrays are `array_new(Term{ .nat = 10 }, …, 0)` — 1024 elements, so a
block of **1025 cells**, comfortably under 4096 and therefore recyclable *if it
were released*. It is never released: at the moment the frontier is exhausted,
**not a single free list is non-empty**. The binding limit is the **cell**
budget (`HEAP_CELLS = 65536`), not the recycle cap. `HEAP_MAX_RECYCLE = 4096`
is not merely uninvolved — the recycle machinery was never exercised at all in
this run.

The arithmetic agrees: `finish` reads `g`, `q`, `d` out of the `St` and folds
`d`; the three 1025-cell array blocks of a maze are never handed back, so each
maze costs ≈ 3075 cells and the 65536-cell heap dies after ≈ 21 of the 2^19
mazes. `peak = 383` blocks is dominated by small constructor/pair blocks; the
memory is dominated by ≈ 63 leaked array blocks (inferred from `top`, not
counted — the heap tracks blocks, not cells per block; the measured part is
`nonempty_free_lists = 0`, which says no block of any size was ever returned).

### A second, independent `bfs` fault: the small size is wrong without exhausting

To separate "heap too small" from "code wrong", the same program with
`size() = 4n` (2^4 = 16 mazes, the size the bench header says expects
`512822161`) was emitted from a `/tmp` copy of `main.bend`:

```
main=0 trap=none
heap_top=0 heap_live=0 heap_peak=66 heap_exhausted=0
stdout="3972766720\n"
why_code=0
```

| `bfs` 2^4 | value |
|---|---|
| JS | **`512822161`** |
| Zig | **`3972766720`** — wrong, with `heap_exhausted=0` and `peak=66` |

So `bfs` has a **value divergence that is not a heap failure**: the small size
fits easily (66 live blocks, 16 mazes) and still disagrees with the JS lane.
This is not caused by part B (nothing exhausted), not caused by
`HEAP_MAX_RECYCLE`, and not fixed by it. It is a separate lane bug and it is
**not** in this issue's scope — recorded so nobody reads the big-size trap as
purely a capacity problem.

One more data point for whoever picks that up: a `-O Debug` build of the big
`bfs` traps **earlier and differently** — `heap_top=1025 heap_live=2
heap_exhausted=0` — i.e. right after the first 1024-element array is built,
with no heap failure. That is the known Debug-vs-Release divergence
(`…-mb03-…` §3 saw the same on `merkle`/`tree-matmul`: Debug turns a silent
inactive-union-field read into a tagged panic). The ReleaseSmall build reads a
stale/inactive union field silently and carries on, which is consistent with a
wrong checksum at 2^4.

## 2. PART B — MB-01's `ERR_HEAP` panic is already at HEAD, and `queens` passes

**No edit was needed.** `bend2/zig/runtime.zig` at HEAD already carries the
panic (lines 563–571):

```zig
pub fn zig_ctrn(tag: u32, flds: []const Term) Term {
    if (flds.len == 0) return zig_ctr_at(tag);
    const owned = arena().alloc(flds.len) catch {
        arena().fail(ERR_HEAP);
        @panic(ERR_HEAP);
    };
    @memcpy(owned, flds);
    return .{ .ctr = .{ .tag = tag, .flds = owned } };
}
```

`git diff -- bend2/zig/runtime.zig` is empty, so every reading in this section
is the panic arm, measured against the refcount tree. `git status` shows no
modified file under `bend2/`.

### The gate: `queens` — PASSES

```
main=0 trap=none
heap_top=0 heap_live=0 heap_peak=19 heap_exhausted=0
stdout="2063750025\n"
ms=84032          (300 s timeout)
```

**`queens` = `2063750025` with the panic in place** — the post-#35 value, the
one that proves the refcount works. It does not exhaust (`heap_exhausted=0`,
`peak=19`) and it does not trap. The pre-#35 failure of this build is **gone**:
whatever made `queens` exhaust at that pre-#35 commit is not present on the
refcount tree, so the panic arm itself is not the blocker. **Nothing was
reverted.**

### The five (panic in place), verbatim

| program | value | expected (bench header) | `heap_top` | `live` | `peak` | `exhausted` | `why` | ms |
|---|---|---|---|---|---|---|---|---|
| `queens` | **`2063750025`** | 2063750025 | 0 | 0 | 19 | 0 | — | 84032 |
| `merkle` | **trap** (`unreachable`) | 3104235417 | 65536 | 21848 | 21848 | 1 | `ERR_HEAP` | 32 |
| `tree-matmul` | **trap** (`unreachable`) | 3797651056 | 65534 | 23834 | 23834 | 1 | `ERR_HEAP` | 4 |
| `symreg` | **`2383953211`** | 2383953211 | 0 | 0 | 73 | 1 | `ERR_DOUBLE_FREE` | 25580 |
| `nbody` | **`3516450380`** | 3516450380 | 0 | 0 | 19 | 1 | `ERR_DOUBLE_FREE` | 11345 |
| `gameoflife` | **`2845200384`** (wrong) | 2016151040 | 0 | 0 | 20 | 0 | — | 243849 |

Raw lines:

```
merkle
  main=undefined trap="unreachable"
  heap_top=65536 heap_live=21848 heap_peak=21848 heap_exhausted=1
  stdout=""
  ms=32
tree-matmul
  main=undefined trap="unreachable"
  heap_top=65534 heap_live=23834 heap_peak=23834 heap_exhausted=1
  stdout=""
  ms=4
symreg
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=73 heap_exhausted=1
  stdout="2383953211\n"
  ms=25580
nbody
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=19 heap_exhausted=1
  stdout="3516450380\n"
  ms=11345
gameoflife
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=20 heap_exhausted=0
  stdout="2845200384\n"
  ms=243849
```

`top` is `0` for the four that finish because `zig_entry`'s `defer reset` ran;
`peak` and `exhausted`/`why` deliberately survive the reset (MB-03).

### Reading of the five

- **`merkle` and `tree-matmul` trap with a named cause, `ERR_HEAP`**, at
  `top=65536`/`65534` — the heap really is full, `live = peak`, nothing
  recycled. These are genuine exhaustion, delivered as a fail-stop instead of
  the old `.{ .unit = {} }`. That is MB-01 working.
- **`symreg` and `nbody` produce their correct values** but latch
  `ERR_DOUBLE_FREE` (`why_code=2`), not `ERR_HEAP`. The latch is non-fatal in
  ReleaseSmall (`Heap.release` refuses the second hand-back and returns), so
  the answer is right and the exit code is 0. That is the **MB-04/MB-05
  missing-`heap_retain` signature**, which this issue explicitly excludes — it
  is a double *release*, not an exhaustion, and the name `heap_exhausted` is
  what misreports it. (The issue's earlier table showed `merkle live=21848`
  and `tree-matmul live=23655 peak=23834`; at HEAD I read `tree-matmul
  live=23834` — the panic now stops at the failing `zig_ctrn` instead of
  continuing with `.unit`, so the live count at the trap is one block higher.)
- **`queens` passes**, which is the whole question.

## 3. Gates

- **`zig test bend2/zig/runtime.zig`**: `All 34 tests passed.` (34 at this
  HEAD, not 33 — the count grew with the MB-11/MB-12 test). Green.
- **34 emitted files byte-identical** to a baseline reproduced from
  `HEAD:bend2/comp.ts` (`cmp` confirms the worktree `comp.ts` is byte-identical
  to `git show HEAD:bend2/comp.ts`; 17 benchmarks × `.c` + `.mjs`, `_pin_`
  excluded):
  `diff -r -x .done /tmp/base /tmp/after` → **identical**.
  C and JS emission is unchanged, as it must be for a run that changes no
  emitter code.
- `bun gates/test.ts` **not run** — needs a 48-mini cluster; `gates/repo.ts`
  needs `ttok`. Skipped, as instructed.
- `media/` and `paper/` show as `D` in `git status`; they are not in this
  workspace and nothing was staged.

## 4. `gameoflife` — it finishes now, and its value is wrong (no heap failure)

The issue expected a `TIMEOUT` (it had timed out at 600 s and 1200 s before).
At this HEAD it **finishes in 243.8 s** under a 1200 s cap, with a clean heap:

```
main=0 trap=none
heap_top=0 heap_live=0 heap_peak=20 heap_exhausted=0
stdout="2845200384\n"
ms=243849
```

| `gameoflife` big (18, 32) | value |
|---|---|
| JS (`bun bend2/main.ts …/gameoflife/main.bend`) | **`2016151040`** (the bench header) |
| Zig | **`2845200384`** — wrong |

No trap, `heap_exhausted=0`, `peak=20`: this is **not** a heap failure and not
MB-01. It is the pre-existing "`gameoflife`'s wrong value" the issue lists
under *Not included*. The zig lane agrees with the JS lane on the *shape* of
the run (it terminates and prints one number) and disagrees only on the
number.

## 5. JS-lane cross-checks at this HEAD

Run for the programs whose zig value could be checked cheaply:

| program | JS | Zig | agree? |
|---|---|---|---|
| `bfs` big | `651176970` | trap `ERR_HEAP` | **no** |
| `bfs` 2^4 | `512822161` | `3972766720` | **no** |
| `queens` | `2063750025` | `2063750025` | **yes** |
| `tree-matmul` | `3797651056` | trap `ERR_HEAP` | **no** (heap) |
| `symreg` | `2383953211` | `2383953211` | **yes** |
| `nbody` | `3516450380` | `3516450380` | **yes** |
| `gameoflife` | `2016151040` | `2845200384` | **no** |

`queens`' zig lane now equals the JS lane: the pre-#35 zig value
`2119232319` (the "bad release mechanism" canary in `…-mb11-12-…` §5) is
gone, which is the same fact as the gate passing.

## 6. What this settles

1. **`bfs` is not `651176970` at HEAD.** Zig traps on `ERR_HEAP`; JS still
   prints `651176970`. The pre-#35 number is a measurement from a commit that
   no longer exists, exactly as the issue suspected.
2. **`HEAP_MAX_RECYCLE = 4096` is not the cause.** `peak = 383` live blocks
   (9.35 % of 4096), `nonempty_free_lists = 0`, `free[1025] = NONE`: nothing
   was ever recycled. The cause is the 65536-**cell** budget meeting the
   `Array` blocks `bfs` never hands back (≈ 63 of them, inferred from `top`).
3. **`bfs` also has a non-heap value bug** (`2^4`: zig `3972766720` vs JS
   `512822161`, `exhausted=0`). Separate from this issue; it is the thing to
   open next for `bfs`.
4. **MB-01's panic is compatible with the refcount tree.** `queens` =
   `2063750025` with the panic in place, no exhaustion. The channel can be a
   panic; #36's failure was the pre-#35 release mechanism, not the delivery.
   `merkle`/`tree-matmul` now fail *named* instead of silently, and
   `symreg`/`nbody` still answer correctly.
5. **`gameoflife` finishes at this HEAD** (243.8 s, no exhaustion) and its
   wrong value is a plain semantic divergence, not a heap or panic problem.
