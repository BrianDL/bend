# Handoff — MB-04 + MB-05: a second owner is a `heap_retain` (2026-12-04)

Issue: #41. Audit entries: `docs/memory-bugs-2026-12-03.md`, **MB-04** and
**MB-05**. Branch: `agent/01a23f8e-03ae-e8dc-939b-792999e8cc70`.

`git diff --stat`: `bend2/comp.ts | 132 +++++---`, `bend2/zig/runtime.zig |
114 +++++---` (206 insertions, 40 deletions). No constant moved: `HEAP_CELLS`
is `1 << 16` and `HEAP_MAX_RECYCLE` is `4096` in both files, before and after.

## 0. The short version

`heap_retain` existed in the runtime and **was emitted from nowhere**: `grep
heap_retain bend2/comp.ts` at HEAD found zero hits. Every `flds` block had
exactly one owner no matter how many names, arms or slots reached it, so a
`+` (Many) binder was either a **double release** (`ERR_DOUBLE_FREE`, `nbody`,
`symreg`) or a block nobody ever handed back (`free[n] = NONE` at exhaustion,
`bfs`). Both symptoms, one missing retain, exactly as the issue says.

The fix has three parts, and all three are needed:

1. **`zig_dup` — one owner per use.** A name bound to a value gets `uses - 1`
   `heap_retain`s at the binding, and `uses = 0` gets a `heap_release` instead
   of the old `_ = x;` discard. Emitted at every place the emitter binds a
   `Term`: a `let`, a def parameter, a loop slot's arm-local copy, a match
   arm's field lift, and `zig_func`'s `const k = e;` alias.
2. **`Heap.release` is deep for a constructor.** A block owns its fields, so
   the last release takes them with it. That is what frees a field an arm
   never names (MB-05's `_ = f;`) *and* a whole value nobody matched.
3. **The lift retains.** `zig_match` now `heap_retain`s a field it lifts out
   of a block it is about to release, so the local keeps the owner that the
   block's release takes back. A field the arm never names is not lifted at
   all — the block's release frees it.

`queens` does **not** move: `2063750025`, `exh=0`, `why=null`.

## 1. Phase 1 — the probe, before the fix

`/tmp/p/dup.bend` — a 4-line program with a `+` binder used twice carrying a
constructor:

```bend
import Base

type P is Data:
  P{a: U32, b: U32}

def mk(+n: U32) -> P:
  P{n, U32.inc(n)}

def take(p: P) -> U32:
  match p:
    case P{a, b}:
      U32.add(a, b)

def main() -> IO(Unit):
  +p = mk(1)
  IO.print(U32.show(U32.add(take(p), take(p))))
```

JS lane: `6`. Emitted at HEAD — one block, two calls, one owner:

```zig
fn bend_main__body() Term {
    const _p_0 = bend_mk(Term{ .u32 = 1 });
    return io_print_term(... bend_take(_p_0) ... bend_take(_p_0) ...);
}
```

Measured with a native host (`/tmp/h.sh`: the emitted module with the four
`extern "env"` effects replaced by local stubs, plus `arena()` counters —
**scratch copies only, in `/tmp`, nothing in the tree**):

```
HEAD : out="6" main=0 top=0 live=0 peak=2 exh=1 why=bend: a heap block released twice nfree=0
```

`why = ERR_DOUBLE_FREE`, `nfree=0`: the block was handed back by both owners.
That is `nbody`/`symreg`'s signature in four lines.

After the fix, the same probe:

```
this change : out="6" main=0 top=0 live=0 peak=2 exh=0 why=null nfree=0
```

## 2. Phase 2 — where `retain` is emitted now, and why

### 2.1 `zig_dup(name, uses)` — `bend2/comp.ts`

```ts
function zig_dup(name: string, n: number): string[] {
  if (n === 0) {
    return [`heap_release(${name});`];
  }
  return [...Array(n - 1).keys()].map(() => `heap_retain(${name});`);
}
```

A Bend value has one owner when it is produced (`zig_ctrn` copies the fields
into a heap block and the block takes that one), and every use of a name that
**consumes** it — a match, a call, a copy into a field block — spends one. A
binding is therefore correct when it holds as many owners as it has uses.
`n = 0` is MB-05's `_ = f;`: the block used to be dropped without a release.

Call sites, and the count each one uses:

| site | count | why that count |
|---|---|---|
| `zig_open` (tail `Let`), `zig_expr` (`Let`) | `rest_use([o.b], p)` | the term's own use count; a dead binding is already dropped by `let_live` |
| `zig_func` `Lam` (def params, loop arm locals, `const k = e` alias) | `rest_use([o.b], o.ps[0])` | one `Lam` binds one slot in one place, so the count is branch-local |
| `zig_def` loop, slot the arm does **not** assign | `uses_of(p, text)` retains | the slot keeps its owner across the jump, so the copy needs one owner per use (MB-04) |
| `zig_match` field lift | `rest_use([o.b], o.ps[j])` | the arm's own use of the field it was handed |

**The count must come from the TERM, not from the emitted text.** This is the
one thing that cost the most: the first version counted text occurrences and
`queens` went red (`top=65535 live=21846 exh=1`) — because a match emits BOTH
of its branches, so a value used once per branch counted twice, one retain was
emitted for a use that never happens, and the surplus leaked one block per
iteration. `term_uses` (`comp.ts`) already takes `max` across a `Mat`'s arms,
which is exactly the right rule: only one arm runs. `uses_of` survives only
for the loop slot an arm does not assign, where no probe is reachable.

### 2.2 `zig_match` — the lift, and MB-05's discard

```zig
51 => {
    const _st_0_f2 = _st_0.ctr.flds[2];   // lift  (only fields the arm names)
    heap_retain(_st_0_f2);                 // the local gets its own owner
    heap_release(_st_0);                   // ... which this release takes back
    const _d_0 = _st_0_f2;
    ...
```

At HEAD every field was bound and the unnamed ones were thrown away with
`_ = f;`, and the release was **shallow**, so `f`'s own block was dropped
without a release. Now a field the arm never names is not bound at all, and the
block's (deep) release frees it.

### 2.3 `Heap.release_owned` / `Heap.release_term` — `bend2/zig/runtime.zig`

```zig
fn release_block(self: *Heap, b: []const Term, owned: bool) void {
    ...
    if (owned) for (b) |c| self.release_term(c);   // the last owner takes the fields
    ...
}
pub fn release(self: *Heap, b: []const Term) void { self.release_block(b, false); }
pub fn release_owned(self: *Heap, b: []const Term) void { self.release_block(b, true); }
pub fn release_term(self: *Heap, t: Term) void {
    switch (t) {
        .ctr => |c| self.release_owned(c.flds),
        .arr => |b| self.release(b),
        else => {},
    }
}
```

`heap_release(t)` is now `arena().release_term(t)`. An **Array stays flat**: its
cells are values, not owned fields, so only its block goes back.

Also `Heap.retain` gained `if (b.len == 0) return;`. A zero-field constructor
is `EMPTY_CTRS` rodata with `flds = &.{}` and no header, so `header()` returns
null and the old code would have latched **`ERR_RETAIN_DEAD` on a
`+`-duplicated `True{}`** — which is precisely what `bfs`'s `+head`/`+tail`
`Bool`s would have done. `heap_retain` was dead code before this change, so
this was never measured; it is now covered by the test below.

## 3. Phase 3 — `free[1025]`, then `bfs`

### 3.1 `bfs`'s three 1025-cell arrays

`bfs` allocates three `U32*1024` arrays per maze (`g`, `q`, `d`; a block of
1025 cells: 1024 fields + the header). At HEAD not one of them was ever
released: `heap_top=65535 live=383 free[1025]=NONE` after ~21 of 2^19 mazes.

Two blocks are freed by the deep release of the `St` in `bend_finish`, which
names only `d`:

```zig
fn bend_finish__body(_st_0: Term) Term {
    switch (_st_0.ctr.tag) {
        51 => {
            const _st_0_f2 = _st_0.ctr.flds[2];   // d   — lifted, retained
            heap_retain(_st_0_f2);
            heap_release(_st_0);                  // g, q — freed here
            ...
```

The third (`d`) is the array `fold` carries in its pair; the base case of
`fold` does not name the pair at all, so `zig_dup(…, 0)` hands it back:

```zig
if (_j_0.nat == 0) {
    heap_release(_r_0);   // the pair, and the array it owns
    return ...
```

**Measured proof that 1025-cell blocks come back.** `batch!(8n, 0)` = 256
mazes needs 256 × 3 = 768 array blocks = 787,200 cells, twelve times the whole
`HEAP_CELLS`, and it finishes with `peak = 6` live blocks:

```
bfs 2^4  (batch!(4n,0)):  out="3972766720" top=0 live=0 peak=6  exh=0 why=null nfree=0
bfs 2^8  (batch!(8n,0)):  out="3434725376" top=0 live=0 peak=6  exh=0 why=null nfree=0
```

`peak = 6` blocks total, against 48 (2^4) and 768 (2^8) array blocks, is the
direct proof: the 1025-cell blocks are handed back and reused. At HEAD the
same 2^4 run reported `peak = 66` and the 2^19 run died at `top=65535` with
`free[1025] = NONE`.

(The `free` array itself reads empty in the harness because `zig_entry`'s
`defer` calls `reset()` before the counters are printed — `peak` is the counter
that survives an entry, and it is the one quoted.)

### 3.2 `bfs` at 2^19

`batch!(19n, 0)`, 900 s `timeout`, `-OReleaseSmall`, the same host harness.
**Killed at the 900 s wall with no output and no panic** (≈11 min of CPU): it
is not a heap death — `timeout` killed it, and it printed nothing because it
never reached the end. The heap is no longer the binding constraint: 2^8 (256
mazes, 12× the heap in array cells alone) finishes in seconds with `peak = 6`,
so 2^19 has no allocation wall left in front of it. It is slower than the C
twin's ~5 min because the `Bool` fault in §5 makes `open` report every cell
open, so each maze is a full 1024-cell BFS instead of a 30 %-walled one.

## 4. Phase 4 — the rest

| bench | HEAD (issue #41) | this change | `why` |
|---|---|---|---|
| `queens` | `2063750025` | **`2063750025`** | `null`, `exh=0` |
| `nbody` | `3516450380`, latches `ERR_DOUBLE_FREE` | **`3516450380`** | **`null`**, `exh=0` |
| `symreg` | `2383953211`, latches `ERR_DOUBLE_FREE` | **`2383953211`** | **`null`**, `exh=0` |
| `bfs` 2^4 | `3972766720`, `peak=66`, `exh=0` | `3972766720`, **`peak=6`**, `exh=0` | `null` |
| `bfs` 2^8 | — | `3434725376`, `peak=6`, `exh=0` | `null` |
| `bfs` 2^19 | traps in 51 ms, `free[1025]=NONE` | killed at the 900 s wall, no panic, no output | — |

`nbody` and `symreg` printing their value with `why = null` is the acceptance
criterion: the `ERR_DOUBLE_FREE` latch is gone, not merely reported.

**Regression.** 34 files (`bench/runtime/*/main.bend` → `.c` and `.mjs`, 17
benches, `_pin_` excluded) against a baseline reproduced from
`HEAD:bend2/comp.ts`: **`IDENTICAL=34 REGRESSION_FAIL=0`**. The change is
Zig-lane only and this is checked, not assumed. `queens` canary:
`diff /tmp/base/queens.mjs` → `JS_OK`; `diff /tmp/base/queens.c` → `C_OK`.

**`zig test --cache-dir /tmp/zc bend2/zig/runtime.zig` → All 36 tests passed**
(34 at HEAD, plus two):

* `a field an arm never names is freed with the block (MB-05)` — build
  `P{q, b}`, name only `b`, release `P`; `live` returns to its start and
  `free[3]` is non-empty afterwards.
* ``a `+`-duplicated constructor is retained once per owner (MB-04/MB-05)`` —
  the probe as a runtime test: one block, `heap_retain`, two matches, `live`
  falls by exactly one per owner, and the *third* release is still a named
  `ERR_DOUBLE_FREE`.

Two existing tests encoded the old **shallow** release discipline
(`a structure built and taken apart leaks nothing`, `a tree built and taken
apart returns live to its start`: they lifted a field and then released the
parent, which now takes the field with it). Both were updated to lift with
`heap_retain` — the discipline the emitter now emits — and both still assert
`live` returns to its start.

## 5. Named, measured, NOT fixed

1. **`bfs`'s value is wrong, and it is the `Bool` intrinsic templates, not the
   heap.** `Bool.or`/`and`/`not` are emitted as
   `zig_bool(zig_u32($0) != 0 or zig_u32($1) != 0, $T, $F)`, and a `Bool` is a
   `.ctr` `Term` with no `u32` field, so `zig_u32` reads the union's tag
   (`3` for `True`, `2` for `False`) and `!= 0` is always true. Four lines
   prove it — `b2u(Bool.or(False{},False{})) + 10*b2u(Bool.and(True{},False{}))`
   is `0` in the JS lane and **`11`** in the Zig lane — and it is why
   `open` never sees a wall, which is why `bfs` 2^4 is `3972766720` against JS
   `512822161` and 2^8 is `3434725376` against `2099143813`. **This is the
   "second, independent fault" the issue names**, and it is in the `Bool`
   operator table, outside this issue's region. It also traps in a `-ODebug`
   build (`access of union field 'u32' while field 'ctr' is active`), which is
   what the wasm lane's `trap="unreachable"` at 51 ms actually was.
2. **`gameoflife`** (`2845200384` vs `2016151040`, `exh=0`, `peak=20`) was not
   re-measured here; it has no heap failure and is not this bug.
3. **`bfs` 2^19 was killed at the 900 s wall** on this host (`timeout`, no
   output, no panic). The claims made are the ones measured: `free[1025]` is
   recycled (§3.1), and the value is wrong for reason 1, so 2^19 cannot print
   `651176970` until the `Bool` templates are fixed — and with `open` always
   true every maze is a full 1024-cell BFS, which is why it outruns the C
   twin's ~5 min. Named reason, not a pass.

## 6. Traps, and what was done about them

* `HEAP_CELLS` and `HEAP_MAX_RECYCLE` are untouched (`1 << 16`, `4096`). The
  leak was never a size problem: `peak = 6` blocks now.
* `queens` was re-measured **after every edit**; the one time it went red
  (`top=65535 live=21846 exh=1`) the retain was wrong — text counting across
  match arms — and the count was moved onto the term (§2.1).
* `zig_clo_env`, `show_buf`/`zig_buf`, `dec_of`, `io_bytes`, `bend_entry`'s
  conversion and `zig_ctrn`'s `OutOfMemory` arm are untouched.
* `gates/test.ts` — **skipped** (needs the 48-mini cluster). `gates/repo.ts` —
  **skipped** (needs `ttok`).
* `media/` and `paper/` are not in this workspace; their `git status` `D` lines
  are expected and were not staged.
* `zig build-exe` and `zig test` both drop `b/ h/ o/ z/` in the CWD; every
  build used `--cache-dir /tmp/zc` (and `--global-cache-dir /tmp/zgc`) and the
  four directories were removed — `git status` shows only the two edited files
  and the expected `media/`/`paper/` deletions.
* All scratch (probes, emitted `.zig`, harnesses, native binaries) stayed in
  `/tmp/p`, `/tmp/z`, `/tmp/h`. No emitted file and no benchmark result was
  patched; the host harness is a `/tmp` copy with local effect stubs, and it
  reports the counters rather than changing the program.
* `bend2/main.ts` was left non-executable.
