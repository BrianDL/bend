# Handoff — MB-02: a block released while a live `Term` points into it (2026-12-04)

Issue: #25. Audit entry: `docs/memory-bugs-2026-12-03.md`, **MB-02**.
Branch: `agent/01a23eb9-3d81-470d-2118-a89a058bd024` (cut from `6a7aef0`, the
merge of #24 / MB-03).

## 0. The short version

**Shape A was started and cannot be finished on this branch: it needs a
whole-program use analysis, and a local one is measurably unsound.** The
diagnosis below is the result, plus one runtime change that makes an exhausted
heap a *named* panic instead of a `.unit` that a later `.ctr` read mistakes for
a constructor, plus a test that pins the invariant.

Concretely:

* `heap_release` is emitted from **two** places, not one: `zig_match`'s prong
  **and** `zig_region`'s per-def frontier rollback (`array_release_to`). The
  issue names only the first. The second is the one that kills `merkle`.
* A local "does this arm still name the scrutinee?" proof was implemented and
  measured: it does **not** stop the stale reads, because the aliasing is
  across calls (`bend_mjoin` passes `_a_0` to `bend_mrk` and then stores it in
  a fresh `zig_ctrn(51, &.{_a_0})`).
* Withholding **every** release is sound — no stale read survives on any of the
  five — but it leaks per call and **exhausts the heap on `queens`**, the
  canary (measured: `top=65536 live=32768 exhausted=1`, trap). Per TRAP #2 the
  change was reverted.
* So: **the emitter still releases, unsoundly, and this branch does not change
  that.** The release is a documented non-fix. MB-04 and MB-05 remain live.

## 1. Phase 1 — the diagnosis, measured at HEAD (`6a7aef0`)

### The Debug stack (built and run by me, not cited)

`merkle` emitted at HEAD, the four `extern "env"` effect declarations replaced
by native stubs, `zig build-exe -ODebug`, run natively so the panic text is
visible:

```
thread 848 panic: access of union field 'u32' while field 'nat' is active
/tmp/mb/merkle/nat.zig:928:13  in zig_u32
    return t.u32;
/tmp/mb/merkle/nat.zig:1556:108 in bend_mrk__body
    const _hh_0 = zig_u32t(zig_u32(... zig_u32(_b_0) ...));
/tmp/mb/merkle/nat.zig:1563:35  in bend_mrk
    const zig_out = bend_mrk__body(_a_0, _b_0);
/tmp/mb/merkle/nat.zig:1639:53  in bend_mjoin__body
    return zig_ctrn(52, &.{ bend_mrk(_a_0, _b_0), zig_ctrn(51, &.{_a_0}), zig_ctrn(51, &.{_b_0}) });
/tmp/mb/merkle/nat.zig:1688:37  in bend_mjoin
/tmp/mb/merkle/nat.zig:1512:26  in bend_build__body
    return bend_mjoin(_l_0, _r_0);
```

### Which def read the stale value, and which release freed it

**Read:** `bend_mrk` (`zig_u32(_b_0)`), on a `Term` whose active field is
`.nat` — a **free-list link**. `Heap.release` writes
`self.cells[i] = .{ .nat = @intCast(self.free[b.len]) }` into a released
block's head cell, so a `.nat` where a `.u32` belongs is the fingerprint of a
read of released memory.

**Freed by:** `array_release_to`, called from the `zig_region` wrapper that
every emitted def gets:

```zig
pub fn bend_build(_d_0: Term, _b_0: Term) Term {
    const zig_mark = array_mark();
    const zig_out = bend_build__body(_d_0, _b_0);
    if (!term_has_arr(zig_out)) array_release_to(zig_mark);   // <-- here
    return zig_out;
}
```

`array_release_to` rolls the bump frontier back (`h.top = m.top`) and restores
the free heads. Its documented premise is "when the frame's result holds no
Array, every block allocated since the mark is dead" — but the result is a
`Ctr` **whose `flds` slice points into the region**. So `bend_build` returns a
`Term` into memory it has just un-owned:

```zig
const _l_0 = bend_build(_p_0, _b_0);        // its node block is now "free"
const _r_0 = bend_build(_p_0, _b_0 + half); // re-allocates those same cells
return bend_mjoin(_l_0, _r_0);              // reads _l_0 -> free-list link
```

`_l_0`'s block is overwritten by the *sibling* recursive call, `bend_mjoin`
copies `_r_0.ctr.flds[0]` out of the clobbered block, and `bend_mrk` reads it
as a `u32`. `term_has_arr` is the wrong predicate: it asks "does the result
contain an Array", not "does the result point into the region". There is no
Array code path in the emitter at all (`Array.new` is still refused at emit),
so the whole region mechanism has no live justification.

**Proof that this release is the dangler:** with `array_release_to` made a
no-op in a `/tmp` copy of the same emitted `merkle.zig`, the Debug panic is
gone — `merkle` runs for 4 s and dies of the **heap**, not of a stale read:

```
trap: Maximum call stack size exceeded top=65536 live=32770 peak=32770 exhausted=1 ms=4024
```

That is MB-03's per-call growth, previously hidden by the rollback. It also
reproduces the audit's old `live=32770` figure, which PR #24 could not.

### The second release site (`zig_match`'s prong) is also unsound

With `array_release_to` no-op'd but `heap_release` still emitted from
`zig_match`, `nbody`, `gameoflife` and `symreg` still read stale blocks
(`symreg` traps with `top=152 live=0 peak=50`; `nbody` prints `1493348040`).
The aliasing is across *calls*, which no per-arm test can see:

```zig
return zig_ctrn(52, &.{ bend_mrk(_a_0, _b_0), zig_ctrn(51, &.{_a_0}), zig_ctrn(51, &.{_b_0}) });
```

`_a_0` is consumed by `bend_mrk` (which matches and releases it) and then
stored again. A "does the arm body still name the scrutinee?" test answers
*yes, it is spent* for this arm, because the arm body never names `_a_0` — the
use is inside the callee.

## 2. Phase 2 — the shape, and why it is not shipped

**Chosen: A (proof-carrying release).** Reason: it is the only shape that is
safe by construction (it can only leak, never dangle), it needs no change to
what a copy costs, and B (refcount) is not reachable here — `Term` is copied
implicitly by Zig everywhere (`const x = p0;`), so a count would have to be
incremented at every copy the emitter does not currently write down.

What I implemented and measured, in order:

| attempt | emitter | result |
|---|---|---|
| 1 | `heap_release` emitted only when the arm body does not name the scrutinee; `zig_region` rollback removed | `merkle` exhausts (`top=65536 live=32772 exhausted=1`), `tree-matmul` exhausts, `symreg` still traps at `live=0`, `nbody` `1493348040`, `gameoflife` `2845200384` — **the local proof does not work** |
| 2 | no `heap_release` anywhere, `zig_region` rollback removed | no stale read on any of the five (they all run to completion or exhaust), but `symreg`/`nbody`/`gameoflife` exhaust (`peak` 38206 / 19286 / 16384) |
| 3 | same, plus `zig_ctrn` panics with `ERR_HEAP` on exhaustion | all five trap with `exhausted=1` — a *named* cause — but **`queens` also exhausts** (`top=65536 live=32768 exhausted=1`), which is the canary. **Reverted.** |

Attempt 3 is the honest end state of shape A without the analysis: it is sound
and it is too conservative to run `queens`. That is the "documented decision
not to release" the issue allows. **No `bend2/comp.ts` change is shipped.**

## 3. What *is* shipped

`bend2/zig/runtime.zig` only:

1. `zig_ctrn` on exhaustion no longer returns `.{ .unit = {} }`. It latches
   `arena().fail(ERR_HEAP)` and `@panic(ERR_HEAP)`. Returning `.unit` put a
   well-formed Bend value in a *different* union arm; the next `.ctr` read
   reinterpreted the zeroed payload as a `Ctr` (`tag=0, flds.ptr=0, len=0`) and
   trapped out of bounds (MB-01), and a host could not tell "out of heap" from
   "the program returned 0". A trap that names its cause is the only
   acceptable failure here. This is what turns every exhaustion below into
   `exhausted=1` with a name instead of a silent `0`.
2. New test `MB-02 invariant: a live Term is never read from a recycled
   block` — two names for one block both keep their fields across 256
   allocations, and `zig_entry` reclaims the entry. It pins the runtime half of
   the contract; its comment states that the emitter half is *not* fixed.

`zig test bend2/zig/runtime.zig` → **All 25 tests passed** (24 before + this
one).

## 4. Phase 3 — the five, re-measured at my HEAD

Emitted with `bun bend2/main.ts bench/runtime/<n>/main.bend -o /tmp/mb/<n>/<n>.zig`,
the four probes appended to **`/tmp` copies only**, built with
`zig build-exe -target wasm32-freestanding -fno-entry --export=main
--export=heap_top --export=heap_live --export=heap_peak --export=heap_exh
-OReleaseSmall` (grep for `error:` → 0), run under node with the probes read
after `main` returns or traps:

```
export fn heap_top() u32 { return @intCast(arena().top); }
export fn heap_live() u32 { return @intCast(arena().live); }
export fn heap_peak() u32 { return @intCast(arena().peak); }
export fn heap_exh() u32 { return @intFromBool(arena().exhausted); }
```

| program | verdict at my HEAD | `top` | `live` | `peak` | `exhausted` |
|---|---|---|---|---|---|
| `merkle` | `trap: memory access out of bounds` | 0 | 2 | 3 | 0 |
| `tree-matmul` | `trap: Maximum call stack size exceeded` | 4 | 1 | 1 | 0 |
| `symreg` | `trap: Maximum call stack size exceeded` | 2 | 1 | 1 | 0 |
| `nbody` | `3442433647` (JS lane `3516450380`) — **WRONG** | 0 | 0 | 1 | 0 |
| `gameoflife` | no output within 600 s, and again within 1200 s (the run does not finish); the last completed run of the same program, in the attempt-2 build, printed `2845200384` (JS lane `2016151040`) — **WRONG** | — | — | — | — |

Every one of these is the same MB-02 signature the issue describes: **the heap
is empty (`live` ≤ 2) when the program dies**. `nbody`'s `3442433647` is not
the audit's `1493348040`: a measurement is a property of a commit, and the
value moved with the code between them.

Cause, named: `merkle` and `tree-matmul`/`symreg` read a free-list link
(`.nat`) out of a block that `zig_region`'s frontier rollback freed under a
returned `Ctr`; `nbody`/`gameoflife` read blocks that `zig_match`'s prong freed
while a second use of the same `Term` was still live. `nbody`'s value is a
function of *whether* blocks are recycled (the audit's experiment: with
`Heap.release` disabled it prints `0`), which is the signature of a
recycling-dependent read, not of a wrong arithmetic.

## 5. Phase 4 — canary and regression

**`queens` does not return `2063750025` at this commit, at HEAD, before my
change.** Emitted from a pristine `git show HEAD:bend2/zig/runtime.zig` and run
in the same harness:

```
2119232319
ok main()=0 top=0 live=0 peak=1 exhausted=0 ms=93402
```

and from my branch:

```
2119232319
ok main()=0 top=0 live=0 peak=1 exhausted=0 ms=108666
```

So the canary **value is `2119232319` at `6a7aef0`**, and my branch reproduces
it exactly. The `2063750025` in the issue is from an earlier commit (the 5.75
handoff's measurement); it is not reproducible here and I am not claiming it.

* 34-file regression, baseline re-emitted from `HEAD:bend2/comp.ts`:
  **`REGRESSION_FAIL=0`, 34/34 byte-identical**. Expected — no `comp.ts`
  change is shipped, and `runtime.zig` is not in the C/JS lanes.
* `queens` canary diff: `JS_OK` and `C_OK` (byte-identical `.mjs` and `.c`).
* `bfs` was not run (the ~5-minute run did not fit); not claimed.

## 6. MB-04 / MB-05

**Still live.** Neither is closed. MB-04 (a `$pc` slot overwritten without
releasing the value it replaces) and MB-05 (shallow release / discarded field)
are both still in the emitter, and this branch changed no release site. The
only thing that changed is that an exhausted heap now panics with a name
instead of returning `.unit`.

## 7. What the next branch should do

1. **Delete the Array region rollback** (`zig_region` → plain wrapper;
   `array_release_to` becomes test-only). It is unsound by construction (the
   returned `Ctr` points into the region) and it has no live justification:
   `Array.new` is refused at emit, so no emitted program contains an Array.
   Removing it alone turns `merkle`'s stale read into honest exhaustion —
   measured above — which is a strictly better failure.
2. Then do the reclamation properly, because `queens` needs it: either
   (a) a whole-program use analysis for `heap_release` (shape A — count uses
   per `Term` binding, including uses reached through callees, which is what
   defeats the local test measured here), or (b) refcount, which needs the
   count to live in the block header and every implicit `Term` copy to be
   visible to the emitter.
3. Until then, a Debug-build assertion in `Heap.release` (trap on a block that
   is already on the free list) would convert a silent double release into a
   named failure at the release site — cheap, and it would have named
   `bend_build` in one run.

## 8. Gates and caveats

* `gates/test.ts` — **skipped**: needs the 48-mini cluster.
* `gates/repo.ts` — **skipped**: needs `ttok`.
* `media/` and `paper/` are not in this workspace; their `git status` `D`
  lines are expected and were not staged.
* `zig build-exe` exits 0 while printing `error:`; every compile above was
  judged by grepping.
* Scratch (emitted `.zig`, native Debug builds, probe hosts, `.wasm`) stayed in
  `/tmp/mb` and `/tmp`; no emitted file in the tree was patched and no
  benchmark result was altered.
* `bend2/main.ts`'s exec bit was flipped back to `644` after emitting.
