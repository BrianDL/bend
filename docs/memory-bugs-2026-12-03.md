# Memory bugs in the emitted Zig and in `runtime.zig`

Date: 2026-12-03 (reconciled against HEAD after Phase 5.75)
Issues: #16 (first audit), #20 (this reconciliation)
Status: **audit only**. No `.zig`, no `.ts`, no test, no gate was changed.

The first audit (#16) described code that Phase 5.75 replaced: `Term.ctr` /
`Term.clo` were pointers, constructors were `&.{ … }` stack temporaries, a
static shoebox stood in for an allocator, and `queens` returned tag 83521.
5.75 made `ctr`/`clo` inline values, added the free-list `Heap` over a static
`[1<<16]Term`, and made exhaustion a `Step.fail`.

This document is the reconciliation. Every entry of #16 is marked
**FIXED / LIVE / OBSOLETE**; the LIVE ones are re-numbered from MB-01 by blast
radius; and the sweep for what 5.75 *introduced* follows. The measured
evidence below is new: it is the reason the LIVE list looks nothing like the
old one.

---

## Method

### What was read in full

- `bend2/zig/runtime.zig` — **all 1182 lines** at HEAD, from the `Term` union
  (`:104`) through `Heap` (`:185-320`), `heap_release` (`:324`), `zig_ctr_at`
  (`:346`), `zig_ctrn` (`:357`), `dec_of` (`:579`), `io_bytes` (`:822`), and
  all 21 `test` blocks including the two 5.75 added ("an exhausted heap is a
  `Step.fail`…", "a structure built and taken apart leaks nothing").
- `bend2/comp.ts`, the Zig lane only: `zig_step`, `zig_lam` (`:3353-3411`),
  `zig_expr`'s `Ctr`/`Let` cases (`:3417-3530`), `zig_call`, `zig_open`,
  `zig_func` (incl. the `$pc` loop-variable assignment), `zig_match`
  (`:3641-3712`), `zig_def`, and `zig_lib`'s `bend_entry` (`:3790-3818`).
- `docs/handoff-bend-zig-arena-2026-12-03.md` — the 5.75 handoff, all 210
  lines, used to cross-check my reading of the heap and to find claims that no
  longer hold at HEAD.
- The five earlier Zig handoffs, skimmed only where this document's claims
  come from them (the 5.5 closure box, the `zig_ctr` static cell).

### What was emitted, built, run, and measured

All six benchmarks that used to be the known failures were emitted at HEAD with
`bun bend2/main.ts bench/runtime/<n>/main.bend -o /tmp/az/<n>.zig` (all six
emitted clean), compiled with
`zig build-exe -target wasm32-freestanding -fno-entry --export=main
-OReleaseSmall` (all six: `error:` count 0 — judged by grepping, because
`build-exe` exits 0 while printing `error:`), and run under
`node tools/run_zig_wasm.mjs`.

Then, on **`/tmp` copies only** (never the tree), the heap state was exported
and read back:

```
export fn heap_top() u32 { return @intCast(arena().top); }
export fn heap_live() u32 { return @intCast(arena().live); }
export fn heap_peak() u32 { return @intCast(arena().peak); }
export fn heap_exh() u32 { return @intFromBool(arena().exhausted); }
```

| benchmark | JS lane | Zig at HEAD | `top` | `live` | `peak` | `exhausted` |
|---|---|---|---|---|---|---|
| `merkle` | (n/a, traps) | `main trapped: memory access out of bounds` | 65536 | 32770 | 32770 | **1** |
| `tree-matmul` | (n/a, traps) | `main trapped: memory access out of bounds` | 65536 | 37350 | 37456 | **1** |
| `symreg` | (n/a, traps) | `main trapped: memory access out of bounds` | **152** | **0** | 50 | **0** |
| `nbody` | 3516450380 | **1493348040** | 164 | 0 | 2 | 0 |
| `gameoflife` | 2016151040 | **2845200384** | 76 | 0 | 19 | 0 |
| `queens` | 2063750025 | not re-run here (72 s); compiles clean, value measured in the 5.75 handoff | — | — | — | — |

Two further `/tmp`-only experiments, both on copies of the emitted modules:

1. **`nbody` with `Heap.release` short-circuited to a no-op** (leak everything,
   `HEAP_CELLS` unchanged, and `nbody` needs only 164 cells so it cannot run
   out) prints **`0`** instead of `1493348040`. The value of `nbody` is a
   function of *whether blocks are recycled* — the direct signature of reading
   memory that has been released and overwritten.
2. **`merkle` with `HEAP_CELLS = 1 << 22`** (4,194,304 cells, 96 MiB) still
   traps `memory access out of bounds`. `merkle`'s tree is depth 22, so a
   correct run holds ~22 blocks live; a bigger heap does not help, which rules
   out "just needs more room" and leaves "leaks or reuses blocks it still
   points into".

Greps over the six emitted files (the runtime is inlined verbatim by
`zig_lib`, so every runtime defect is in all six, and the 21 `test` blocks are
copied in too):

```
grep -c 'heap_release' <n>.zig     # 14..41 call sites, all inside zig_match prongs
grep -c 'zig_mk_'      <n>.zig     # 0 in all six: no benchmark emits a closure
grep -n 'reset()'      <n>.zig     # only the 4 hits inside the runtime's own tests
grep -n 'arena()'      <n>.zig     # heap_release + the two tests; no reset, no free
```

### What was NOT checked, and why

- **`bun gates/test.ts` was not run — it needs the 48-mini cluster.** Skipped.
- **`gates/repo.ts` was not run — it needs `ttok`.** Skipped.
- **`queens` was not re-run.** Its ReleaseSmall run is 72 s and the Debug run
  is ~7 min (5.75 handoff); the 25-minute cap did not allow it. I verified only
  that it emits and compiles at HEAD with zero `error:` lines. Its
  `2063750025` is the 5.75 handoff's measurement, not mine.
- **The other three emitted benchmarks** (`raytrace`, `tree-bitonic`,
  `tree-radix`) were not emitted or run. `tree-radix` still fails to compile
  for a pre-existing shadowing reason (5.75 handoff §5), which is not a memory
  bug. The heap behaviour of `raytrace` (the one f32-heavy benchmark) is
  **unmeasured**; MB-05 predicts it is unaffected (one `show`, no shared
  buffers) but I did not confirm it.
- **`symreg`'s and `gameoflife`'s wrong values were not attributed.** I
  measured *that* they are wrong (`symreg` traps with `live == 0`,
  `gameoflife` prints `2845200384` where the JS lane prints `2016151040`) and
  that both use almost no heap (`top` 152 and 76). I did **not** isolate the
  statement or the block. MB-02 says "a block is released while a live `Term`
  still points into it" and names these two as its blast radius; that is a
  hypothesis with strong circumstantial evidence (experiment 1 above), not a
  proof. A fixer must confirm it with the instrumentation in MB-02's
  `Detection`.
- **No `-ODebug` build was made.** The 5.75 handoff records that `-OReleaseSmall`
  hides union-field bugs and that `queens -ODebug` takes 7 minutes; a Debug
  build of `merkle` / `tree-matmul` / `symreg` was the first thing I would do
  next, because a Debug build turns the `.ctr` read of a `.unit` into a tagged
  union panic with a message instead of an OOB trap.
- **The 5.5 closure box (MB-07) was not exercised.** No benchmark emits a
  closure (`zig_mk_` count 0 in all six), and `tests/run/*closure*` was not
  emitted or run — that is the same gap #16 declared and it is still open.
  **Note the 5.75 handoff is wrong here**: it says `symreg` is "the remaining
  known-wrong shape" of the per-site env box, but `symreg.zig` at HEAD contains
  **zero** `zig_mk_` / `zig_lam_` sites. `symreg`'s trap has nothing to do with
  closures.
- **`Array` was not audited**: `Array.new` and friends are still refused at
  emit (`the zig target does not handle the intrinsic Array.new`), so there is
  no `Array` code path to audit. The heap now exists for it (MB-06 is the
  constraint it will hit).
- **`Heap.allocator()` was not exercised by any program.** Only the runtime's
  own test drives it, and only for a `Term`-aligned, `Term`-length request. The
  `resize`/`remap`/`free` paths were read, not run.
- **The C / JS / CUDA lanes were not audited** (out of scope, as in #16).
- **`bench/runtime/_pin_` was skipped**: it is not a benchmark.

### Reconciliation of every #16 entry

| #16 entry | status | why |
|---|---|---|
| MB-01 dangling constructor (`&.{…}` in the caller's frame, `queens` tag 83521) | **FIXED** | `Term.ctr` is a `Ctr` value; `zig_ctrn` copies fields into a heap block |
| MB-02 `Term.ctr`/`Ctr.flds` have no owner and there is no allocator | **OBSOLETE** | an owner exists (`Heap`, `runtime.zig:185`); the *new* owner has its own bugs, MB-01..MB-06 below |
| MB-03 `zig_mk`'s one-slot static shoebox per closure site | **LIVE** → MB-07 | untouched by 5.75; `zig_lam` still emits one `var zig_env_N` per site |
| MB-04 a closure site in a `$pc` loop overwrites its own box | **LIVE** → MB-07 | same mechanism, same site, same fix; merged with MB-03 (one entry, two symptoms) |
| MB-05 `F32.show`/`U32.show` borrow one global scratch buffer | **LIVE** → MB-09 | `zig_show_buf` / `zig_u32_buf` are still file-scope `var`s (`:781`, `:790`) |
| MB-06 `dec_of`'s `digits: [64]u8` overflows | **LIVE** → MB-10 | still `[64]u8` (`:574`), still written unchecked (`:600`), still `plain_buf: [400]` with `catch unreachable` (`:582`) |
| MB-07 a zero-capture closure stores `undefined` in `Clo.env` | **LIVE** → MB-08 | `zig_lam` still emits `env = undefined` (`comp.ts:3400`); `Clo.env` is still `*anyopaque` (`:120`) |
| MB-08 `bend_entry` truncates a Nat to `u32`, returns 0 otherwise | **LIVE** → MB-12 | `comp.ts:3812-3815` unchanged |
| MB-09 `io_bytes` prints nothing for a non-`String` | **LIVE** → MB-11 | `runtime.zig:822-827` unchanged |
| MB-10 `zig_match` reads `flds[j]` with no length check | **LIVE** → MB-06 (read half) | the prong still emits `${s}.ctr.flds[${j}]` with no guard (`comp.ts:3703`) |
| "`zig_ctr`'s static cell is fine" | **FIXED / still true** | `zig_ctr` (`:764`) is comptime-tag; the note survives |
| "`u32_show`'s `buf.len < 16` guard is a guard, not a truncation" | **still true** | unchanged |

---

## LIVE bugs, worst blast radius first

### MB-01 — An exhausted heap is not a fail-stop: `zig_ctrn` returns `.unit`, and every later `.ctr` read is an out-of-bounds trap
- **Where:** `bend2/zig/runtime.zig:357-362` (`zig_ctrn`'s `catch return .{ .unit = {} }`) and `:146-158` (`run_loop`, the only place `exhausted` is read); the read side is `bend2/comp.ts:3703` (`zig_match`, `${s}.ctr.flds[${j}]`).
- **Kind:** latch (the failure is recorded but not delivered)
- **Symptom:** `main trapped: memory access out of bounds` — **measured** on `merkle` (`top=65536, live=32770, exhausted=1`) and `tree-matmul` (`top=65536, live=37350, exhausted=1`). Not `Step.fail`, not `ERR_HEAP`, not a panic with a message.
- **Why it is a bug:** `zig_ctrn` has no error channel, so on `error.OutOfMemory` it returns a **well-formed `.unit`**, and `.unit` is a *different arm of the union* than `.ctr`; a `switch (s.ctr.tag)` on that value reads the union's payload as a `Ctr` (zeroed: `tag = 0`, `flds.ptr = 0`, `flds.len = 0`), so the first `flds[j]` is a load from address ~`j*24`. The latch is only converted to `.fail` inside `run_loop`'s `.tail` arm, so a def that is *not* a tail step — `bend_entry` calls `bend_main()` directly, and every plain (non-`$pc`) def returns before any latch check — never reaches that conversion at all.
- **Blast radius:** **2 of the 6 benchmarks measured** (`merkle`, `tree-matmul`), and *any* program that exhausts the heap: the failure mode is UB (OOB read) where the runtime's own documentation promises `.{ .fail = ERR_HEAP }`. The runtime's test cannot see it because `Hog` drives exhaustion through `run_loop`.
- **Fix sketch:** give the allocation a real error path. Either `zig_ctrn` returns `anyerror!Term` and every emitted constructor site is `try`-ed inside a `Step`-returning function (so exhaustion becomes `.{ .fail = ERR_HEAP }` at the site), or the union gets a `fail: []const u8` arm that `zig_ctrn` returns and that `zig_match`/`bend_entry`/`run_val` propagate. What must **not** happen is one union arm standing in for another; `.unit` is a legitimate Bend value and cannot double as "allocation failed".
- **Detection:** on a `/tmp` copy of `merkle.zig`, append the four `export fn heap_*` probes above, build `-OReleaseSmall`, then `node probe.mjs merkle_probe.wasm` → prints `trap: memory access out of bounds` with `top 65536 … exh 1`. The same module built `-ODebug` should be checked next: it should turn the mistyped union read into a tagged-union panic rather than an OOB. A pure-runtime probe: `/tmp` copy of `runtime.zig`, `test "probe" { arena().reset(); _ = arena().alloc(HEAP_CELLS); const t = zig_ctrn(7, &.{.{ .u32 = 1 }}); try testing.expectEqual(Step.fail, std.meta.activeTag(run_loop(.{ .value = t }))); }` → fails today (the loop returns `.value` with a `.unit` inside).
- **Depends on:** MB-03 (the leak is what exhausts the heap in both benchmarks).

### MB-02 — A block is released while a live `Term` still points into it: `nbody` and `gameoflife` print wrong values and `symreg` traps, with the heap almost empty
- **Where:** `bend2/zig/runtime.zig:241-253` (`Heap.release`, which clobbers the block's head cell with the free-list link) together with `bend2/comp.ts:3698-3706` (`zig_match`'s prongs: bind `s_fj`, then `heap_release(s)`).
- **Kind:** double free / use after free
- **Symptom:** **measured** — `symreg` traps `memory access out of bounds` with `top=152, live=0, peak=50, exhausted=0` (nothing was out of memory; a stale `Term` was read from a recycled cell); `nbody` prints `1493348040` against the JS lane's `3516450380` with `top=164, live=0`; `gameoflife` prints `2845200384` against `2016151040` with `top=76, live=0`. `symreg` and `gameoflife` are wrong-but-silent when they do not trap.
- **Why it is a bug:** release is unconditional — `zig_match` hands the scrutinee's block back on the strength of "a Bend value is linear" — but nothing in the emitter *checks* linearity, and `zig_open` copies a `Term` by value into a new `const`, so one block can legitimately have two names. The second release pushes the same index onto `free[n]` twice; the next two `zig_ctrn(n)` calls hand the *same* cells to two different constructors, and `release` writes `.nat` into the head cell, so a reader sees either a wrong field or `flds.ptr = NONE` (an address no heap bounds check covers, because the check is in `release`, not in the read).
- **Blast radius:** `nbody`, `gameoflife`, `symreg` — **3 of the 6 measured**, and this is the entry that explains the two wrong values 5.75 left behind. `nbody`'s value is *provably* a function of recycling (experiment 1: with `release` disabled it prints `0` instead), which is the strongest single piece of evidence in this document.
- **Fix sketch:** make ownership non-optional instead of assumed. Either (a) the emitter proves single use before emitting `heap_release` and refuses to emit a program that uses a constructor value twice (the honest, cheap fix given Bend's linearity), or (b) blocks carry a one-bit "live" mark in the head cell that `release` checks and that a Debug build traps on — a double release must be a `Step.fail`, never a silent double push. (c) The read side must not be able to produce an out-of-heap pointer: `zig_match` should verify `tag` implies `flds.len` (MB-06) before indexing, which turns every stale read into a fail-stop rather than an OOB.
- **Detection:** on a `/tmp` copy of `runtime.zig`, make `release` trap on a double push (`test` probe: allocate `n=3`, `release` twice, `try testing.expectEqual(2, arena().live)` → today `live` goes negative-ish/0 and `free[3]` is a self-loop; a probe `alloc` twice then writes to both and asserts they differ also fails). End to end: emit and run `nbody` and `gameoflife`, diff against the JS lane (`bench/runtime/_pin_/apple_m4.txt` has the expected values `3516450380` and `2016151040`), and for `symreg` export the four heap probes: `live == 0` **with** a trap is the fingerprint of this bug, not of MB-01. `-ODebug` does not catch it (the free-list write is well-typed); the probe does.
- **Depends on:** none (independent of MB-01, but MB-01 makes its symptoms look like exhaustion).

### MB-03 — The heap leaks: blocks are never released for values that are not matched, and `reset()` is never called, so the frontier only ever grows
- **Where:** `bend2/zig/runtime.zig:255-262` (`reset`), `:219-239` (`alloc`, which bumps `top` and never lowers it), and `bend2/comp.ts:3809-3816` (`bend_entry`, which calls `bend_main()` and never `arena().reset()`).
- **Kind:** unfreed
- **Symptom:** **measured** — `merkle` reaches `live = 32770` of 65536 cells and `tree-matmul` `live = 37350` before exhausting, on trees of depth 22 where a correct run holds ~22 blocks live; with `HEAP_CELLS` raised to `1<<22` `merkle` still traps, so the growth is unbounded, not merely under-sized. Silent until the heap is full, then it becomes MB-01's OOB trap.
- **Why it is a bug:** `Heap.release` is called from exactly one place — a constructor prong of `zig_match` — so a block whose value is never matched (a `let`-bound constructor that is only passed on, a value a `$pc` loop overwrites, a field the arm discards with `_ = f;`) has no release path at all, and `top` is monotonic so every such block is lost for the life of the module. `reset()` exists and is documented as "the emitted program calls this once per entry", but `bend_entry` does not call it: the four `reset()` hits in an emitted file are all inside the inlined `test` blocks, so a host that calls `main` twice inherits the first run's `top`, `live` and `exhausted`.
- **Blast radius:** every program with a long-running loop, and every host that reuses a module instance. Measured on `merkle` and `tree-matmul` (2 of 6). Also the direct cause of `live`/`peak` being useless as leak counters in production: they are only ever asserted in the runtime's own test, where nothing is left unreleased.
- **Fix sketch:** two separate things. (1) `bend_entry` must `arena().reset()` before `bend_main()` (one line, and it makes `exhausted` a per-entry latch instead of a process-wide one). (2) Every constructor value must have exactly one release point on every path — including the discarded-field case (`_ = f;` should be `heap_release(f);`) and the loop-variable overwrite in `comp.ts:3627` (`lc.vars[i] = …` should release the value it is replacing, or the loop must not carry owned values). A `live` assertion at the end of `bend_entry` in Debug builds would make any future leak a build failure rather than a slow exhaustion.
- **Detection:** the four `heap_*` probes on `/tmp` copies: `merkle` and `tree-matmul` both report `exh 1` with `live > 32000`; a correct emitter would report `peak` in the tens. Cheaper: `grep -c 'reset()' out.zig` → the only hits are inside `test` blocks, so the claim "the emitted program calls this once per entry" is false at HEAD. `-ODebug` does not catch a leak.
- **Depends on:** none; MB-01 depends on it.

### MB-04 — A `$pc` loop overwrites its loop variable without releasing the value it replaces
- **Where:** `bend2/comp.ts:3625-3630` (`zig_func`: `lc.vars[i] = ${zig_expr(sc, a)};`) emitted into the `while (true)` loop of `zig_def` (`:3760-3778`).
- **Kind:** unfreed
- **Symptom:** silent. Every turn of a tail cycle that reassigns a slot holding a constructor drops that block on the floor; the program leaks one block per iteration and eventually dies of MB-01.
- **Why it is a bug:** the loop variable is `var p0 = …` and the assignment is a plain Zig store, so the old `Term` — which owns a heap block unless it was matched — is overwritten with no release. It is the same class as MB-03 but it is a distinct code path (a `continue` in a cycle, not a `let` or a discarded field), so fixing MB-03's discarded fields will not fix it.
- **Blast radius:** every tail-recursive cycle that carries a constructor in a slot it also reassigns — the shape of every benchmark's main loop. Not separated from MB-03 in my measurements (`merkle`/`tree-matmul` show the aggregate), so treat the split as a code reading, not a measurement.
- **Fix sketch:** the loop should release a slot's old value before assigning the new one when the slot holds an owned `Term` — `heap_release(p0); p0 = …;` — or, better, the emitter should carry owned values as explicit `Step`-threaded terms so "the old value was consumed by the match that produced the new one" is visible in the emitted code rather than assumed.
- **Detection:** `/tmp` probe program in Bend: a `bend`/tail-recursive cycle that builds `Ctor{…}` each turn and returns `Unit`; run it with the four heap probes exported and watch `live` climb one per iteration. `-ODebug` does not catch it.
- **Depends on:** MB-03 (same counter, same fix site).

### MB-05 — Release is shallow: a match returns the block but not the blocks of the constructors inside it
- **Where:** `bend2/zig/runtime.zig:324-329` (`heap_release` releases only `c.flds`) and `bend2/comp.ts:3688-3694` (the arm's `disc` lines: `_ = ${f};` for a field the arm does not mention).
- **Kind:** shallow-release
- **Symptom:** silent, then MB-01's exhaustion. A field the arm discards is `_ =`-ed, not released, so its own block is unreachable and permanently lost.
- **Why it is a bug:** `heap_release` documents the choice ("Release is **shallow**") and 5.75 relies on the child being released when *it* is matched — but a discarded binding is by construction never matched, so the reliance fails exactly where the emitter has already noticed the value is dead (`_ = f;` is the emitter saying "nothing uses this"). A block whose child blocks are still live elsewhere is the mirror image: the parent can be freed while the children are legitimately owned by the arm's locals, which is correct, so the *only* broken case is the discard — which is the one the emitter emits.
- **Blast radius:** any match with an unused field. `merkle`'s `bend_pverify` and `bend_audit` prongs (see the emitted `_t_0_f1`/`_t_0_f2` bindings) are the shapes that discard; this is a contributing term to MB-03's measured growth, and I did not separate its share.
- **Fix sketch:** the `disc` line for a field must be `heap_release(f);` rather than `_ = f;` when `f`'s type is a constructor (the emitter knows the constructor's field types), or `heap_release` must become deep for the case where the parent's death is the child's last reference — which requires a refcount or a linearity proof, and is why the emitter-side fix is the right one first.
- **Detection:** `/tmp` runtime probe: `arena().reset(); const a = zig_ctrn(7, &.{.{ .u32 = 1 }}); const b = zig_ctrn(8, &.{a}); heap_release(b); try testing.expectEqual(0, arena().live);` → fails today (`live` is 1: `a`'s block is still outstanding). End to end: emit a two-field match that drops one field and read `heap_live` after it.
- **Depends on:** MB-03.

### MB-06 — `zig_match` indexes `flds[j]` with no arity check, and `zig_ctr_at` invents an empty `flds` for any tag under 2048
- **Where:** `bend2/comp.ts:3703` (the prong's `${s}.ctr.flds[${j}]`); `bend2/zig/runtime.zig:346-352` (`zig_ctr_at`: `if (tag >= EMPTY_TAG_MAX) return .{ .unit = {} };`, otherwise `EMPTY_CTRS[tag]` whose `flds` is `&.{}` for *every* tag).
- **Kind:** cast without invariant
- **Symptom:** `memory access out of bounds` (measured in MB-01/MB-02's traps); the `zig_ctr_at` half is silent — a zero-field constructor whose tag is ≥ 2048 becomes `.unit`, and a *fielded* constructor routed through `zig_ctr_at` gets an empty `flds` and an arm then indexes past it.
- **Why it is a bug:** the invariant "`tag` implies `flds.len`" is true only for a cell the emitter built with the right arity, and it is nowhere asserted: the prong indexes to the constructor's declared arity whatever the cell actually holds, and `zig_ctr_at` will happily produce a `Ctr` with `flds.len == 0` for a tag whose arms expect fields. Every one of MB-01's and MB-02's stale-read paths is converted into an OOB trap *by this line*, which is why it is worth fixing on its own.
- **Blast radius:** every constructor match in the 6 measured benchmarks — but only reachable through a stale or wrong tag (MB-01, MB-02) or a tag past `EMPTY_TAG_MAX`. Fixing MB-01/MB-02 without this leaves the read unguarded for any other source of a bad tag.
- **Fix sketch:** make the length part of the type per constructor (a fixed-length tuple per constructor, or a distinct `CtrN` per arity) so the check is a compile-time one; the interim guard is `if (s.ctr.flds.len != n) return .{ .fail = ERR_FAIL_STOP };` before the `switch`. `zig_ctr_at` should fail-stop on a tag it has no entry for instead of returning `.unit`, and a tag past `EMPTY_TAG_MAX` must be an emitter error, not a runtime `unit`.
- **Detection:** `/tmp` runtime probe: `const bad = Term{ .ctr = .{ .tag = 52, .flds = &.{} } };` then call a def whose arm 52 binds two fields → OOB today, should be `.fail`. `-ODebug` catches the OOB read (bounds check on the slice).
- **Depends on:** MB-01, MB-02.

### MB-07 — A closure's environment box is one mutable static per lambda site (5.5's defect, still live, and now the only pointer in the runtime with no owner)
- **Where:** `bend2/comp.ts:3394-3409` (`zig_lam`: `var zig_env_<id>: ZigEnv_<id> = undefined;` and `zig_mk_<id>` writing `${V}.fN = cN;`).
- **Kind:** fixed-capacity (capacity exactly one) / aliasing mutable pointer
- **Symptom:** silent. Two closures created at the same site share one box, so the second creation overwrites the first's captured values; a site inside a `$pc` loop overwrites its own environment on the next turn. Nothing panics, nothing is freed.
- **Why it is a bug:** `Clo.env` points at a file-scope `var` whose lifetime is the module's but whose *contents* are rewritten by every call to the maker; the box has one slot and the maker has no capacity check, so "full" is a silent overwrite rather than an error. A closure is a first-class `Term` that can be copied and stored, so two live instances from one site are legal Bend and must not alias. This is the one pointer 5.75's heap did **not** take over (the arena handoff says so explicitly), so it is now the only unowned pointer left in a `Term`.
- **Blast radius:** every closure site with captures. **Zero of the 6 measured benchmarks** emit a closure (`grep -c 'zig_mk_'` → 0 in all six), and the 5.75 handoff's claim that `symreg` is affected is **false at HEAD** (`symreg.zig` has no `zig_lam_`/`zig_mk_` site at all). Reachable only through `tests/run/*closure*`, which I did not emit — that gap is inherited from #16 and is still open.
- **Fix sketch:** allocate the env from the heap 5.75 added: `zig_mk_<id>` calls `zig_ctrn`-style allocation for a block of the captured `Term`s and returns a `Clo` whose `env` points at it, so each *creation* gets a distinct box and each box has the same release discipline as a constructor. `Clo.env` then needs a length (or a per-site release function) so `heap_release` can return it — which is why this is one entry with MB-08, not two.
- **Detection:** emit and run `tests/run/closures_hof.bend` in both lanes and diff; the `chain` case returns the last environment's value for every link. `-ODebug` does not catch it (the overwrite is well-typed). Static check: `grep -c 'var zig_env_' out.zig` → one per capturing site, which is the defect.
- **Depends on:** MB-08 (the env type), MB-03 (the release path).

### MB-08 — A zero-capture closure stores `undefined` in a non-optional `Clo.env`
- **Where:** `bend2/zig/runtime.zig:118-121` (`Clo.env: *anyopaque`), `bend2/comp.ts:3400` (`env = ${caps.length === 0 ? "undefined" : …}`), and the runtime's own `boom_clo`/`hog_clo` (`:846`, `:1073`).
- **Kind:** cast without invariant
- **Symptom:** silent. The closure body discards `env` (`_ = env;`), so nothing dereferences it today; the stored value is Zig `undefined` in a non-optional pointer, which is not a valid pointer and is not a documented sentinel.
- **Why it is a bug:** `*anyopaque` admits no "no environment" state, so the emitter invents one out of `undefined`; the invariant "never read this pointer" is written nowhere and is not checkable by the type. Any future closure body that reads `env`, or any `@ptrCast` added on the path, turns this into a trap whose cause is 40 lines from the creation site. Once MB-07 makes `env` a heap block, a zero-capture closure will also need to know whether it must *release* that pointer, and `undefined` cannot answer.
- **Blast radius:** every zero-capture lambda (the Phase 5.5 gate's `y => U32.mul(y, 2)`); no benchmark emits one. Latent, not a live fault.
- **Fix sketch:** `env: ?*anyopaque`, and `zig_lam` emits `null` for the zero-capture case; the closure body then either ignores it or asserts the shape. The type carries the invariant, and MB-07's release path becomes `if (env) |e| heap_release_env(e)`.
- **Detection:** `grep -n 'env = undefined' out.zig` (present in every emitted file, from `boom_clo`; present in a closure-emitting program from `zig_lam`). A `/tmp` probe that builds a zero-capture `Clo` and runs it through `run_loop` passes today — which is the point: it is an unchecked invariant, not a live fault. `-ODebug` does not reliably catch it.
- **Depends on:** MB-07.

### MB-09 — `F32.show` / `U32.show` return a `Term.str` that borrows one global scratch buffer
- **Where:** `bend2/zig/runtime.zig:781-795` (`zig_show_buf: [64]u8`, `zig_u32_buf: [16]u8`, `zig_buf`, `zig_u32_buf_get`); call sites `bend2/comp.ts:303` (`zig_str(f32_show(zig_buf(), …))`) and `:311` (`zig_str(u32_show(zig_u32_buf_get(), …))`).
- **Kind:** aliasing mutable pointer / missing owner
- **Symptom:** silent. After `s1 = f32_show(zig_buf(), 1.5)` and `s2 = f32_show(zig_buf(), 2.5)`, `s1` reads `"2.5"`; a `Pair{ U32.show(a), U32.show(b) }` has two fields that both spell `b`. The two buffers being separate only protects a `U32.show` *nested inside* an `F32.show`, not two shows of the same kind.
- **Why it is a bug:** `zig_str` returns a `Term` whose `.str` slice aliases a file-scope `var`, so the value's lifetime ends at the next `show` rather than at the end of the `Term` — and a `Term` is a first-class value that can be stored in a constructor, captured by a closure, or held across another show. 5.75 gave constructors an owner and left strings borrowing; the comment "a show is consumed before the next one runs" is true of today's benchmarks and false of the language.
- **Blast radius:** any program with two shows of the same kind alive at once. **None of the 6 measured benchmarks** (each `main` calls `show` once, as the outermost argument of `IO.print`), so this is silent-correct today and printer-visible the moment a second show appears. `raytrace` (f32-heavy) was not run.
- **Fix sketch:** `show` must write into storage owned by the resulting `Term` — a heap block of bytes (the heap is now there, MB-03/5.75) — or `zig_str` must take a caller-owned buffer whose lifetime the caller states. A `Term.str` pointing into a global scratch is only correct if the type says "valid until the next show", which no caller can see.
- **Detection:** `/tmp` probe appended to a copy of `runtime.zig`: `const s1 = f32_show(zig_buf(), 1.5); const s2 = f32_show(zig_buf(), 2.5); try testing.expectEqualStrings("1.5", s1);` → fails, `s1` is `"2.5"`. `-ODebug` does not catch it.
- **Depends on:** none.

### MB-10 — `dec_of`'s `digits: [64]u8` overflows on any double outside the f32 range
- **Where:** `bend2/zig/runtime.zig:574` (`Dec.digits`), written without a bound at `:600` (`out.digits[nd] = c`); the unchecked `plain_buf: [400]u8` at `:582` (`catch unreachable`) is the same assumption, one size larger.
- **Kind:** fixed-capacity
- **Symptom:** `panic: index out of bounds: index 64, len 64` in a Debug build; memory corruption in `-OReleaseSmall`. Latent: the only caller is `sig_digits_str`, reached only from `f32_show`, and an f32's plain decimal is at most ~46 characters (`1e-45` is 46 digits wide), so the 64-digit array is not reached today.
- **Why it is a bug:** `dec_of` takes an `f64` and `{d}` prints a *plain* decimal, which for a subnormal double is 300+ characters, while the digit array holds 64 — a silent assumption about the caller's range. `plain_buf`'s 400 bytes and `catch unreachable` are the same bet at a slightly larger size; `sig_digits_str` then does `std.fmt.parseFloat(...) catch unreachable` on text built from it.
- **Blast radius:** none known today — no f64 show exists in the Zig lane and `raytrace`'s f32 path is inside the safe range. It fires the day `F64.show` or any f64 formatting reuses `dec_of`.
- **Fix sketch:** make the capacity a function of the input, not a constant: a digit buffer sized for the widest f64 plain decimal, and a checked `bufPrint` that returns an error instead of `unreachable`; or format from the exponent form so the digit count is bounded by 17.
- **Detection:** `cp bend2/zig/runtime.zig /tmp/r.zig`, append `test "probe" { _ = dec_of(5e-324); }`, then `zig test /tmp/r.zig` → panics `index out of bounds: index 64, len 64`. `-ODebug` catches it; ReleaseSmall does not.
- **Depends on:** none.

### MB-11 — `io_bytes` writes nothing for a non-`String` term
- **Where:** `bend2/zig/runtime.zig:822-827` (`io_bytes`), used by all three print thunks in `ZIG_EFF_PRELUDE`.
- **Kind:** silent truncation
- **Symptom:** silent. `IO.print(42)` writes an empty line (plus the newline) and returns `Unit`; the program's output is short by one value and no gate can tell it from a value that really was empty.
- **Why it is a bug:** the function returns `[]const u8` and has no failure channel, so "this term is not printable" is encoded as the empty string, which is also a legitimate `String`. The caller cannot distinguish "printed nothing" from "printed empty", and the module's output becomes unverifiable rather than wrong.
- **Blast radius:** any `IO.print` of a non-`String`. None of the 6 measured benchmarks (each prints a `show` result, which is a `String`), so silent-correct today.
- **Fix sketch:** `io_bytes` returns an error union, or the thunk returns a `Step.fail` naming the term's tag, so an unprintable value is a fail-stop like `NatPastMax` rather than an empty line.
- **Detection:** emit a Bend program that does `IO.print(42)` and compare captured stdout with the JS lane: the Zig lane writes `"\n"`, the JS lane writes `"42\n"`. `-ODebug` does not catch it.
- **Depends on:** none.

### MB-12 — `bend_entry` truncates a Nat answer to `u32` and returns 0 for everything else
- **Where:** `bend2/comp.ts:3812-3815` (`zig_lib`'s `bend_entry`).
- **Kind:** silent truncation
- **Symptom:** silent. A `main` returning a `Nat` above `2^32-1` exports its low 32 bits; a `main` returning a constructor, `F32` or `String` exports `0`.
- **Why it is a bug:** the exported value is the only thing a caller of the module can observe, and `@truncate` discards the top 16 bits of a value the runtime explicitly supports up to `NAT_MAX = 2^48-1`; the `else => 0` arm turns "I cannot represent this" into the number zero, which is a valid answer. Nothing fails, so a value gate comparing `main()` sees a plausible number.
- **Blast radius:** any program whose `main` returns a Nat past 2^32 or a non-scalar. All 6 measured benchmarks print through `IO.print` and return `Unit`, so the exported value is always `0` and the oracle is the printed bytes.
- **Fix sketch:** export the full answer (a second export returning `u64`), or make a value the ABI cannot carry a named failure instead of `0`.
- **Detection:** emit a two-line Bend program whose `main` is `Nat 4294967297` and compare `main()` from `tools/run_zig_wasm.mjs` (prints `1`) with the JS lane (`4294967297`). `-ODebug` does not catch it.
- **Depends on:** none.

---

## Appendix A — FIXED and OBSOLETE entries

- **FIXED — `queens` returned tag 83521 where a `Stats` belongs (dangling constructor, #16 MB-01).** 5.75 made `Term.ctr` a `Ctr` **value** (`runtime.zig:104-115`) and made every fielded constructor copy its fields into a heap block (`zig_ctrn`, `runtime.zig:357-362`; `comp.ts:3475-3481`), so no `Term` ever points at a frame temporary. `queens` emits and compiles clean at HEAD with zero `error:` lines and the 5.75 handoff measured `2063750025` (the JS lane's value) in both ReleaseSmall and Debug; **I did not re-run it** (72 s / 7 min, see Method).
- **FIXED — `merkle` "Maximum call stack size exceeded" (stack exhaustion, #16 MB-01 blast-radius note).** The recursion that followed a dangling child pointer is gone: `merkle.zig` at HEAD emits `bend_audit` as a plain recursive call over heap-owned `Node` values and `bend_build` as a `while (true)` cycle. Re-measured here: the trap is now `main trapped: memory access out of bounds`, **not** stack exhaustion. `merkle` still fails, for a different reason — MB-01 + MB-03, not the stack.
- **FIXED — `nbody` and `tree-matmul` "memory access out of bounds" (#16 MB-01 + MB-10).** The read-side mechanism (a garbage tag from a dangling `Ctr` indexed past its arity) is gone for a *well-formed* cell: fields live in a heap block whose length is the constructor's arity, and `nbody` now runs to completion and prints a number instead of trapping. `tree-matmul` still traps, but with `top=65536, exhausted=1` — a heap failure (MB-01/MB-03), not the dangling read. `nbody`'s remaining wrong value is MB-02.
- **FIXED — `gameoflife` and `symreg` returned `0` (#16 MB-01).** The `0` is gone: `gameoflife` prints `2845200384` and `symreg` no longer prints `0` at all (it traps). **Both are still wrong**, but not for the reason #16 gave: their remaining failures are MB-02, and `gameoflife`'s value is measurably a function of block recycling. This entry is FIXED as *"returns 0 because the constructor dangled"* and replaced by MB-02 as *"wrong value because a block is reused under a live term"*.
- **OBSOLETE — #16 MB-02, "`Term.ctr` and `Ctr.flds` have no owner, and the runtime has no allocator".** An owner exists at HEAD: `Heap` (`runtime.zig:185-320`), `arena()` (`:317`), `zig_ctrn`, `heap_release`, and a `std.mem.Allocator` face (`:307`). The entry's own `Detection` (`grep -nE 'alloc|Arena|free|deinit'` must be non-empty outside tests) now passes. The bugs the owner *introduced* are MB-01..MB-06; the entry as written no longer makes sense.
- **FIXED (still true) — `zig_ctr`'s static cell (#16 "two things that look like bugs and are not").** `zig_ctr` (`runtime.zig:766-768`) takes `comptime tag` and returns an inline `Ctr` with `flds = &.{}`; the zero-field path allocates nothing and cannot dangle. The note survives the rewrite.
- **FIXED (still true) — `u32_show`'s and `f32_show`'s short-buffer guards (#16 same section).** Both refuse to write rather than write a prefix (`runtime.zig:802`, `:437`); still the shape MB-10 and MB-11 should copy.

## Appendix B — the six known defects from #16

| known defect | status | evidence |
|---|---|---|
| `queens` returns tag 83521 where a `Stats` belongs | **FIXED** | inline `Ctr` + `zig_ctrn` copies fields to the heap; 5.75 handoff measured `2063750025`; compiles clean here (not re-run) |
| `merkle` — stack exceeded | **FIXED** | re-measured: trap is `memory access out of bounds`, not `Maximum call stack size exceeded`; `merkle` still fails via MB-01/MB-03 |
| `nbody`, `tree-matmul` — out of bounds | **FIXED** | the dangling-read cause is gone; `nbody` runs and prints. `tree-matmul` still traps, from the heap (`exhausted=1`), which is MB-01 |
| `gameoflife`, `symreg` — wrong value, same cause | **LIVE** (re-classified) | `gameoflife` `2845200384` vs `2016151040`, `symreg` traps at `live=0` — MB-02, not the old dangling constructor |
| `zig_mk`'s static shoebox — fixed capacity | **LIVE** | MB-07; `zig_lam` still emits one `var zig_env_N` per site |
| the 5.5 closure shoebox — one live instance per site | **LIVE** | MB-07 (merged with the previous line: same mechanism, same fix) |

Four of the six are FIXED, not five. The one that did not come out FIXED is
`gameoflife`/`symreg`: #16 attributed their wrong values to the dangling
constructor, and 5.75 fixed *that* — but they are still wrong, now because of
the heap (MB-02). Marking them FIXED would hide the only two wrong-value
results the heap introduced, so they are LIVE.

## Appendix C — the 5.75 sweep, item by item

| shape the issue asked me to look for | verdict |
|---|---|
| a block allocated and never released | **LIVE** — MB-03 (unmatched values, `reset` never called), MB-04 (loop-variable overwrite), MB-05 (discarded field) |
| a block released twice | **LIVE** — MB-02; measured through `nbody`'s recycling-dependent value and `symreg`'s trap at `live=0` |
| a block released while a local still points into it | **LIVE** — MB-02 (same entry: `release` clobbers the head cell, so the second reader sees `flds.ptr = NONE`) |
| shallow release returning a block whose children are still live elsewhere | **LIVE** — MB-05 (the discard case is the broken one; the live-elsewhere case is correct by design) |
| the free list growing without bound because block lengths never repeat | **partly** — the `free` array is fixed at 33 heads (`HEAP_MAX_FIELDS + 1`, `:213`) so no list can grow, but `top` is monotonic and blocks are never split or coalesced, so a length that occurs once is lost forever and blocks > 32 cells are kept by design (`:244`). Folded into MB-03/MB-05 as the reason a leak is permanent; no separate entry, because it is a policy limit, not a bug in itself |
| `Heap.allocator()`'s alignment refusal silently mis-serving | **NOT A BUG** — `alloc_bytes` (`:284-289`) returns `null` for `alignment > @alignOf(Term)`, i.e. it refuses. `resize_bytes`/`remap_bytes`/`free_bytes` are consistent with it for any alignment the allocator can actually request. Nothing silently mis-serves; not listed |
| the `exhausted` latch left set after `reset()` | **NOT A BUG as stated** — `reset` clears `exhausted` (`:260`). The real defect is the inverse: `reset()` is **never called** by the emitted program (`bend_entry`, `comp.ts:3809`), so the latch is process-wide, not per-run — that is MB-03 |
| a closure env box shared between two closures from one lambda site | **LIVE** — MB-07; blast radius is `tests/run/*closure*` only (0 of 6 benchmarks emit a closure), and the 5.75 handoff's claim that `symreg` hits it is false at HEAD |
