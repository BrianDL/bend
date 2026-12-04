# Handoff — `bfs` re-measured with both prerequisites merged (2026-12-04)

Issue: #46. **A measurement run: no source was changed.** `git diff -- bend2/` is
empty; `git status` shows only this file plus the expected `media/` and `paper/`
deletions (those directories are not in this workspace).

Branch: `agent/01a23fcd-a473-3ab1-5b05-27329874ea56`, cut from `b8fc00e`, the
merge of #45 (emit `heap_retain`) on top of #43 (the `Bool` templates).

## 0. The short version

**`bfs` passes at 2^19.** `651176970` in **550 s**, `peak = 6`, `live = 0`,
`exhausted = 0`, no trap. Both faults named in the issue are gone at this HEAD:
the array blocks are recycled (`peak = 6` against 1,572,864 array blocks over
2^19 mazes) and the value is the JS-lane number.

| reading | value | expected | counters |
|---|---|---|---|
| `bfs` 2^4 | **`512822161`** | `512822161` | `top=0 live=0 peak=6 exh=0 why=0` |
| `bfs` 2^8 | **`2099143813`** | `2099143813` | `top=0 live=0 peak=6 exh=0 why=0` |
| `bfs` 2^19 | **`651176970`** | `651176970` | `top=0 live=0 peak=6 exh=0 why=0` |

`free[1025]` reads `NONE` after each of these runs, and that is the expected
post-entry reading, not the old fault: `zig_entry`'s `defer reset()` clears
every free list on the way out (MB-03), so a *successful* run always reports an
empty list. The recycling proof is `peak = 6` live blocks while 768 (2^8) and
1,572,864 (2^19) 1025-cell blocks are allocated — the blocks come back and are
reused. At the pre-#45 HEAD the same program died with `free[1025] = NONE`
*before* any reset, at `top = 65535`.

The four canaries keep their values, including `gameoflife` big, which prints
`2016151040` (it was `2845200384` before #43).

## 1. How every reading was taken

Emit with the worktree emitter (unchanged from HEAD):

```bash
cd /tmp/bun/workspace/bend2zig/bend
bun bend2/main.ts <main.bend> -o /tmp/z/<n>.zig
```

Append the counter exports to the **`/tmp` copy only** (`/tmp/mkcount.sh`;
the emitted text and the runtime are untouched):

```zig
export fn heap_top() u32 { return @intCast(arena().top); }
export fn heap_live() u32 { return @intCast(arena().live); }
export fn heap_peak() u32 { return @intCast(arena().peak); }
export fn heap_exh() u32 { return @intFromBool(arena().exhausted); }
export fn why_code() u32 { /* 1=ERR_HEAP 2=ERR_DOUBLE_FREE 3=ERR_RETAIN_DEAD */ }
export fn free1025() u32 { /* head of the 1025-cell list, 0xFFFFFFFF = NONE */ }
export fn freenonempty() u32 { /* how many free lists hold anything */ }
```

Build (`-OReleaseSmall`, one root file per directory, caches outside the tree;
`zig build-exe` exits 0 on `error:`, so the output was grepped):

```bash
zig build-exe -target wasm32-freestanding -fno-entry --export=main \
  --export=heap_top --export=heap_live --export=heap_peak --export=heap_exh \
  --export=why_code --export=free1025 --export=freenonempty \
  -OReleaseSmall --cache-dir /tmp/zc --global-cache-dir /tmp/zgc \
  -femit-bin=/tmp/w/<n>.wasm /tmp/z/<n>c.zig 2>&1 | grep -i 'error:'
```

Run under the tier-1 effect host (`/tmp/count.mjs`, the shape of
`tools/run_zig_wasm.mjs`) and read the counters after `main` returns or traps.
`trap="unreachable"` would be the host's wasm text for a Zig panic on
`wasm32-freestanding`; there is none below.

`bfs`'s size lives in `def size() -> Nat` (line 185 of the bench). The 2^4 and
2^8 runs are `/tmp` copies of the same file with that one line changed
(`4n`, `8n`); nothing in the tree was touched.

## 2. `bfs` 2^4 and 2^8 — the fast signal

`batch!(4n, 0)` = 16 mazes, verbatim:

```
main=0 trap=none
heap_top=0 heap_live=0 heap_peak=6 heap_exhausted=0
stdout="512822161\n"
ms=52
why_code=0
free[1025]=NONE
nonempty_free_lists=0
```

`batch!(8n, 0)` = 256 mazes, verbatim:

```
main=0 trap=none
heap_top=0 heap_live=0 heap_peak=6 heap_exhausted=0
stdout="2099143813\n"
ms=629
why_code=0
free[1025]=NONE
nonempty_free_lists=0
```

| size | mazes | value | JS lane | `top` | `live` | `peak` | `exhausted` | `why` | ms |
|---|---|---|---|---|---|---|---|---|---|
| 2^4 | 16 | **`512822161`** | `512822161` | 0 | 0 | **6** | 0 | — | **52** |
| 2^8 | 256 | **`2099143813`** | `2099143813` | 0 | 0 | **6** | 0 | — | **629** |

Both were wrong at the last reading (`3972766720` and `3434725376`) with
`peak = 66` / `peak = 6`. They are now right, at `peak = 6`, and 2^8 dropped
from ~4 min to **0.63 s** — the `Bool` fix removed the all-cells-open BFS.

The 2^8 expected value is the JS lane's, re-run at this HEAD:
`bun bend2/main.ts /tmp/bfs8/main.bend` → `2099143813` (the bench header names
only 2^4 and 2^19; the pre-#43 zig value was `3434725376`).

## 3. `bfs` 2^19 — the real benchmark

`batch!(19n, 0)` = 524,288 mazes, under `timeout 900`, verbatim:

```
main=0 trap=none
heap_top=0 heap_live=0 heap_peak=6 heap_exhausted=0
stdout="651176970\n"
ms=550256
why_code=0
free[1025]=NONE
nonempty_free_lists=0
exit=0 secs=550
```

| `bfs` 2^19 | value |
|---|---|
| Zig lane | **`651176970`** in **550 s** (`peak=6`, `live=0`, `exh=0`, no trap) |
| JS lane / bench header | `651176970` |

**It finishes inside the 900 s cap** — 550 s, ~9.2 min, against the C lane's
~5 min. That is a pass, not a timeout: the run reached the end of `main` and
printed the number.

Scaling (measured, not extrapolated — the 2^19 point exists):

| size | mazes | ms | ms/maze |
|---|---|---|---|
| 2^4 | 16 | 52 | 3.25 |
| 2^8 | 256 | 629 | 2.46 |
| 2^19 | 524,288 | 550,256 | 1.05 |

The per-maze cost falls with size (fixed host/instantiation overhead amortises),
so a 2^8 → 2^19 extrapolation of `629 ms × 2048 ≈ 21 min` is a **pessimistic**
bound; the measured 2^19 point is 9.2 min. Had it timed out, that bound plus
the 2^4/2^8 readings would have been the answer; it did not.

## 4. The four canaries

`queens`, `nbody`, `symreg`, `gameoflife` — all green, `exhausted=0`,
`why=null`, `live=0`:

```
queens
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=19 heap_exhausted=0
  stdout="2063750025\n"
  ms=199403   why_code=0
nbody
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=19 heap_exhausted=0
  stdout="3516450380\n"
  ms=85259    why_code=0
symreg
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=73 heap_exhausted=0
  stdout="2383953211\n"
  ms=61461    why_code=0
gameoflife (18, 32)
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=20 heap_exhausted=0
  stdout="2016151040\n"
  ms=672267   why_code=0
```

| canary | expected | measured | `peak` | `exh` | `why` | ms |
|---|---|---|---|---|---|---|
| `queens` | `2063750025` | **`2063750025`** | 19 | 0 | — | 199,403 |
| `nbody` | `3516450380` | **`3516450380`** | 19 | 0 | — | 85,259 |
| `symreg` | `2383953211` | **`2383953211`** | 73 | 0 | — | 61,461 |
| `gameoflife` | `2016151040` | **`2016151040`** | 20 | 0 | — | 672,267 |

The `ERR_DOUBLE_FREE` latch that `nbody`/`symreg` carried at the pre-#45 HEAD
is gone (`why_code=0`), matching #45's claim. The `ms` figures are inflated
relative to the #45 handoff (`queens` 84 s → 199 s, `nbody` 11 s → 85 s)
because the first three ran concurrently with the 2^19 `bfs`; the values and
counters are the canary, and they did not move.

**`gameoflife` big is now correct.** `2016151040` in 672 s at `peak=20`,
`exh=0`, no trap — the value the pre-#43 HEAD got wrong (`2845200384`). A
first attempt was killed at 700 s while the 2^19 `bfs` was still running; run
alone it finishes at 672 s, so that was contention, not a wall. Its **small**
size was measured too, as a fast cross-check of the classification semantics:

```
gameoflife (1, 2)   size 1n gens 2n
  main=0 trap=none
  heap_top=0 heap_live=0 heap_peak=3 heap_exhausted=0
  stdout="2601177279\n"
  ms=2        why_code=0
```

`2601177279` is the bench header's small-size value, and the JS lane at this
HEAD prints the same number (`bun bend2/main.ts /tmp/gol1/main.bend`). At the
pre-#43 HEAD the `Bool` templates made `Bool.or/and/not` always true, which is
exactly the classification (`still` / `osc` / `chaos`) both checksums depend
on; neither could have printed these numbers then.

## 5. Regression — 34 files byte-identical

Baseline from `git show HEAD:bend2/comp.ts` (the worktree `comp.ts` is
byte-identical to it, `cmp` confirms), then every `bench/runtime/*/main.bend`
emitted to `.c` and `.mjs` (`_pin_` excluded, 17 benches × 2 = 34):

```
diff -r /tmp/base /tmp/after   →   no output, exit 0
34 files, REGRESSION_FAIL=0
```

Nothing under `bend2/` changed, so this is a check, not a hope.

## 6. Gates and housekeeping

- `bun gates/test.ts` — **skipped** (needs the 48-mini cluster).
- `gates/repo.ts` — **skipped** (needs `ttok`).
- `media/` and `paper/` are not in this workspace; their `git status` `D`
  lines are expected and were not staged.
- All scratch (emitted `.zig`, appended-counter copies, wasm, host harness,
  `/tmp` size copies) stayed in `/tmp` (`/tmp/z`, `/tmp/w`, `/tmp/base`,
  `/tmp/after`, `/tmp/bfs4`, `/tmp/bfs8`, `/tmp/bfs19`, `/tmp/gol1`).
  `zig build-exe` used `--cache-dir /tmp/zc --global-cache-dir /tmp/zgc`, so
  no `b/ h/ o/ z/` landed in the repo.
- No emitted `.zig` and no benchmark result was patched. `HEAP_CELLS` and
  `HEAP_MAX_RECYCLE` were not touched.
- `bend2/main.ts` was left non-executable.

## 7. What this settles

1. **`bfs` passes at HEAD with both fixes in.** `651176970` at 2^19 in 550 s,
   `exhausted=0`, no trap. The benchmark count goes to **five**.
2. **The retain is emitted and effective.** `peak = 6` live blocks against
   1.57 M 1025-cell array blocks at 2^19; `free[1025]` is empty *after* the
   entry reset, which is the success signature, and `peak` is the counter that
   survives it. The old fault — `free[1025] = NONE` at a trap with
   `top = 65535` — is gone.
3. **The `Bool` fault is gone.** 2^4 is `512822161` (was `3972766720`), 2^8 is
   `2099143813` (was `3434725376`), 2^19 is `651176970`. The 2^8 run fell from
   ~4 min to 0.63 s, the expected collapse once mazes are 30 %-walled again.
4. **The canaries hold.** `queens`, `nbody`, `symreg` exact, `exh=0`,
   `why=null`; `gameoflife` big is now `2016151040` (was `2845200384`) in
   672 s at `peak=20`, and its small `(1, 2)` is `2601177279`. All four green.
