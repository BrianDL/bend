# `docs/memory-bugs-2026-12-03.md` — post-fix status, 2026-12-04

**Every entry below was fixed by a merged PR, or is still live with a measured reason.** This file replaces the reconcile-against-HEAD pass (audit v2, #21) and records the status after the fix wave that closed ten of the twelve.

**This is a status document, not an audit.** The original entries and their methods are preserved in git history; what follows is what is true now.

---

## Method, and its limits

Each status is quoted from the handoff of the run that fixed it, or from a measurement taken at that PR's HEAD. **Where a number is cited from an earlier commit, it says so** — a measurement is a property of a commit, and three of the original entries were stale on arrival.

**Not checked and not claimed:** `gates/test.ts` (needs the 48-mini cluster) and `gates/repo.ts` (needs `ttok`) have been skipped on every run. The 66k-token cap on `comp.ts` is unmeasured.

---

## FIXED — 10 of 12

| # | bug | fixed by | evidence |
|---|---|---|---|
| **1** | `zig_ctrn` boxed constructors with no owner | #18 (5.75) | inline `Ctr`/`Clo`, `Term` = 24 bytes |
| **2** | `zig_mk`'s static shoebox | #18 (5.75) | replaced by the heap |
| **3** | no allocator at all | #18 (5.75) | `Heap` over a static `[1<<16]Term` |
| **4** | `queens` tag 83521 — dangling constructor | #18 (5.75) | `2063750025` |
| **5** | exhaustion as a panic | #18 (5.75) | `Step.fail` |
| **6** | no leak test | #18, extended #24/#28/#31/#35 | 33 tests |
| **MB-03 (1)** | `reset()` never called — the frontier only grew | **#24** | `zig_entry` resets in and out; a per-call leak is now **visible** (`peak=1` with `live` returning to 0) |
| **MB-07** | a closure's env box is one mutable static per lambda site | **#28** | two closures from one site: `zig=2` → **`zig=3` = JS** |
| **MB-08** | a zero-capture closure stores `undefined` | **#28** | stores `NO_ENV`, a real aligned Term |
| **MB-09** | `F32.show`/`U32.show` share one global scratch buffer | **#31** | two shows in one expression: `zig=2222222` → **`zig=1111111` = JS** |
| **MB-10** | `dec_of`'s `digits: [64]u8` overflows; `plain_buf` `catch unreachable` | **#31** | `error.NumberTooWide`, a named failure |
| **MB-11** | `io_bytes` prints nothing for a non-`String` | **#32** | `IO.print("x")` → `"x"`; `error.NotAString` for anything else |
| **MB-12** | `bend_entry` truncates a `Nat` to `u32` | **#32** | `131073` → **`ERR_ENTRY_NAT`**; `0` no longer means three things |
| **MB-02** | a block released while a live `Term` points into it | **#35** | `queens` `2119232319` → **`2063750025` = JS**; `nbody` → **`3516450380` = JS** |

### MB-02, and why it needed a redesign rather than a patch

`zig_region` wrapped every def in

```zig
if (!term_has_arr(zig_out)) array_release_to(zig_mark);
```

**The predicate asked the wrong question.** It asked *"does the result reach an `Array` slice?"* — but a constructor's `Ctr.flds` block is a slice too, so a def returning a constructor **rolled `top` back under its own result**.

**And no emitted program contains an `Array` at all** (`Array.new` is refused at emit) — the mechanism had no live justification.

Measured with a free-bitmap naming its caller:

```
Heap.release <- heap_release <- bend_mjoin__body <- bend_mjoin <- bend_build__body
0/1 0/1 0/1 0/1 0/3 0/3      at == base on all six
```

Every release was **cell 0** — `_l_0` and `_r_0` were two names for one block: a **double release**.

**`queens` passed for eight phases on that mechanism.** Fixing it moved `queens` to `2063750025`, which was the gate: *if `queens` still returns `2119232319`, the fix did not land.*

**Fixed by refcounting the field block and deleting the region in one change (#35):** a header cell per block, `Heap.retain`/`release`, per-cell-count free lists, and a one-bit-per-cell `owned` bitmap that makes a double release a **named** `ERR_DOUBLE_FREE`. `array_mark` / `array_release_to` / `term_has_arr` / `ArrayMark` are **gone from both files.** One ownership mechanism.

---

## LIVE — 2, both named with a measured signature

### MB-01 — exhaustion is recorded but not delivered

`zig_ctrn` on `OutOfMemory` returns `.{ .unit = {} }`. A later `.ctr` read on that value is an **out-of-bounds trap**, so exhaustion is indistinguishable from "returned 0".

**Measured at HEAD after #35:**
```
merkle:      live=21848 peak=21848 why=ERR_HEAP   (the latch fires; delivery is still a trap)
tree-matmul: live=23655 peak=23834 why=ERR_HEAP
```

The redirect already exists in a merged-but-reverted form: an agent measured that `zig_ctrn` panicking with `ERR_HEAP` makes all five fail **with a named cause** — but `queens` exhausted under it at that commit. **That was before #35.** The ordering must be re-tested, not assumed.

### MB-04 / MB-05 — the loop slot and the shallow release

**Still live.** Neither was closed by #35:

- **MB-04:** a `$pc` loop overwrites its slot without releasing the old value — a plain store, one block lost per iteration.
- **MB-05:** release is shallow; a field discarded by `_ = f;` still holds a block that is never released.

**Signature:** `why=ERR_DOUBLE_FREE` with `peak` far below `HEAP_CELLS` — the emitter still releases one block twice somewhere. `nbody` and `symreg` **print the right value** but latch it on the host's random-seeded path. A different `io_random_u32` seed does not latch it.

**The missing piece:** an emitted `heap_retain` at the duplication site — **a `+` (duplicated / Many) value carrying a constructor into a second owner.**

**Detection:** the free-bitmap probe names the def.

---

## Bugs found while fixing others — not yet issued

| found by | bug |
|---|---|
| MB-07 | **capture detection is by Var index**; a `+` (Many) binder duplicated into a lambda gets a fresh index and emits an out-of-scope name |
| MB-02 | **`gameoflife` = `2845200384`, still wrong** (must be `2016151040`); not the release discipline; also does not finish within 600 s or 1200 s |
| MB-02 | **`_pin_` is not a benchmark** — the 34-file regression reads 36 and two FAIL unless excluded |
| MB-02 | **`zig build-exe` accepts exactly one root file per directory**; a host harness needs its own subdir |
| MB-02 | **`zig build-exe` drops `b/ h/ o/ z/` cache dirs in the CWD**; use `--cache-dir /tmp/zc` |
| lane C | **`IO.print(42)` does not typecheck** — the original audit's MB-11 symptom was never a runnable probe |
| all | **the memory skills are not staged** — an agent searched the filesystem and reported them absent |
| MB-02 | **`bend2/main.ts` flips its exec bit** to 755 on every test run; `chmod -x` in each handoff |

---

## The gates that must be run before the merge

| gate | status |
|---|---|
| `zig test bend2/zig/runtime.zig` | ✅ **33/33** |
| 34 benchmark `.c`/`.mjs` byte-identical | ✅ every merged PR |
| `queens` zig lane = `2063750025` | ✅ **#35** |
| `nbody` zig lane = `3516450380` | ✅ **#35** |
| `bfs` zig lane = `651176970` | ❌ **not re-measured since #35** — it is the bench most affected by `HEAP_MAX_RECYCLE = 4096` |
| `gates/repo.ts` (66k `comp.ts` cap) | ❌ needs `ttok` |
| `gates/test.ts` | ❌ needs the 48-mini cluster |
