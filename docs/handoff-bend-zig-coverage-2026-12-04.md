# Coverage: the Zig printer measured against the C and JS printers — 2026-12-04

Issue #51. `gates/coverage.ts` is the whole deliverable: an instrument that
reads the two other printers and prints the Zig printer's gap as three counts,
three lists, and the gate's test counts attached to each gap. It reads
`bend2/comp.ts` and `bend2/base.bend` as text and writes to neither.

```
intrinsics   74 / 98 covered     gaps: Array.atomic.add, Array.atomic.and, Array.atomic.cas,
                                       Array.atomic.exch, Array.atomic.fadd, Array.atomic.max,
                                       Array.atomic.min, Array.atomic.or, Array.atomic.xor,
                                       Array.clone, F32.mod, F32.pow, F32.read, Nat.cmp,
                                       Nat.double, U32.cmp
constructs    7 / 8 covered      gaps: Mat (expression position) — the zig target does not
                                       handle a match outside a tail position yet
 effects      4 / 61 covered     gaps: (none: all 57 uncovered effects are refused by name)
```

On this HEAD the counted gaps would unblock **3** tests; the classified surface
(`C && JS && !ZIG` is not the whole story, see below) names **33** more.

## Verbatim — `bun gates/coverage.ts` on `22d1321`

```
gates/coverage.ts — the Zig printer measured against the C and JS printers
tree 22d1321 (bend2/comp.ts)   live run of bun gates/zig_local.ts
gate PASS 45  WRONG 5  TRAP 15  REFUSED 44  NO_ORACLE 8   causes 72

intrinsics   74 / 98 covered     gaps: Array.atomic.add, Array.atomic.and, Array.atomic.cas, Array.atomic.exch, Array.atomic.fadd, Array.atomic.max, Array.atomic.min, Array.atomic.or, Array.atomic.xor, Array.clone, F32.mod, F32.pow, F32.read, Nat.cmp, Nat.double, U32.cmp
constructs    7 / 8 covered     gaps: Mat (expression position) — the zig target does not handle a match outside a tail position yet
 effects      4 / 61 covered     gaps: (none: all 57 uncovered effects are refused by name)

intrinsics
  Y = 98 keys carry C or JS (the table has 104 keys; 6 carry ZIG only, which the C and JS lanes run as Base defs).
  X = 74 carry ZIG.
  the whole table: 104 keys, 80 carry ZIG, 24 do not (16 counted gaps + 8 one-lane keys).
  6 keys carry `C: null` (the Array.* op table) and all of them carry ZIG: presence, not truth, decides.
  counted gaps (C && JS && !ZIG), 16 — both lanes have a field, the Zig lane has none:
    Array.atomic.add
    Array.atomic.and
    Array.atomic.cas
    Array.atomic.exch
    Array.atomic.fadd
    Array.atomic.max
    Array.atomic.min
    Array.atomic.or
    Array.atomic.xor
    Array.clone
    F32.mod
    F32.pow
    F32.read
    Nat.cmp
    Nat.double
    U32.cmp
  classified, not counted (8):
    C only, no JS field, no ZIG (4): Map.bit, Map.msb.u, U32.popcount, U32.pow
      the JS lane runs Base's def for these (all have one); the Zig lane refuses them by name. Not a gap: the C and JS surface never had both lanes.
    JS only, no C field, no ZIG (4): String.append, String.contains, String.eq, String.length
      the C lane runs Base's def for these (all have one); the Zig lane refuses them by name. Not a gap by the C && JS rule — but they still block tests, so the priority list keeps them.
    ZIG only (6): Bool.and, Bool.not, U32.dec, U32.max, U32.min, U32.show — outside Y; the Zig lane has more than the C/JS surface here.

constructs
  Y = the 8 Term kinds js_expr has a case for: Var, Ref, App, Ctr, Let, Lam, Mat, Efq.
  X = 7 covered (Efq is classified, not counted).
    emit     Var   a bound name: FL.names first, then the key
    emit     Ref   zig_call: a def, an intrinsic, or an effect
    emit     App   the spine goes to zig_call; a partial application eta-expands through call_eta into zig_lam, exactly as the JS lane does. The refusal survives only for the spines call_eta cannot expand
    emit     Ctr   zig_ctrn with the book's tags; a computed `Nat` constructor is still refused
    emit     Let   a `blk:` block, one const per live binder, with the retains zig_dup counts
    emit     Lam   zig_lam -> zig_clo_env, the same closure the JS lane builds
    GAP      Mat (expression position) js_expr builds a closure (run_clo) and js_match emits the match; zig_expr refuses in expression position. A TAIL match is handled, by zig_func/zig_match, so this is the expression-position half only
    refused  Efq   \{} is a fail-stop: the JS lane emits a closure that throws `bend: runtime fail-stop`, so neither lane computes a value. Refused by name, not a gap
  residual named refusals inside covered kinds (not gaps; a test that hits one is still blocked):
    inside  App (partial application) the zig target does not handle a partial application yet
    inside  Ctr (computed Nat)     the zig target does not handle a computed Nat constructor yet
  Lit is the other way round: zig_expr has a case for it and js_expr falls to `default: return "null";`, so it is not in Y.

effects
  Y = 61 effect names in the book (every def in bend2/base.bend with an `import`).
  X = 4 done: IO.print, IO.print_err, IO.random_u32, IO.write.
  named refusals, not gaps (57): every one is refused by name, `needs the native (cpu) tier`.
    Window.* (6) is deferred by design: Window.close, Window.frame, Window.fullscreen, Window.grab, Window.open, Window.set_title.
    the other 51 are the cpu tier (Phase 8): files, clocks, sockets, processes, threads, audio.
  absent with no message, 0: (none).

priority — would-cover-these-tests: the gate's counts on each gap
  attributed 36 of 72 non-PASS causes; the rest are not a printer gap this instrument measures.
  counted gaps (17), unblocking 3 tests:
       1  constructs Mat (expression position)
       1  intrinsics Array.clone
       1  intrinsics Nat.cmp
       0  intrinsics Array.atomic.add   (no test names it)
       0  intrinsics Array.atomic.and   (no test names it)
       0  intrinsics Array.atomic.cas   (no test names it)
       0  intrinsics Array.atomic.exch   (no test names it)
       0  intrinsics Array.atomic.fadd   (no test names it)
       0  intrinsics Array.atomic.max   (no test names it)
       0  intrinsics Array.atomic.min   (no test names it)
       0  intrinsics Array.atomic.or   (no test names it)
       0  intrinsics Array.atomic.xor   (no test names it)
       0  intrinsics F32.mod   (no test names it)
       0  intrinsics F32.pow   (no test names it)
       0  intrinsics F32.read   (no test names it)
       0  intrinsics Nat.double   (no test names it)
       0  intrinsics U32.cmp   (no test names it)
  classified, not counted — these still block tests (9 with a count):
      14  intrinsics String.append   (JS only)
       6  effects    IO.args   (named refusal)
       4  effects    IO.now   (named refusal)
       3  intrinsics String.eq   (JS only)
       2  intrinsics String.length   (JS only)
       1  intrinsics Map.bit   (C only)
       1  intrinsics String.contains   (JS only)
       1  intrinsics U32.popcount   (C only)
       1  intrinsics U32.pow   (C only)
  classified, no test naming it (59):
    constructs (3): App (partial application), Ctr (computed Nat), Efq
    effects (55): Audio.close, Audio.open, Audio.write, Chan.close, Chan.new, Chan.recv, Chan.send, Chan.try_recv, Chan.try_send, File.close, File.open, File.open_bytes, File.read, File.read_at, File.read_bytes, File.read_line, File.size, File.write, File.write_at, File.write_bytes, IO.args_bytes, IO.get_env, IO.sleep, IO.spawn, IO.thread_count, Listener.close, Process.run, Socket.close, TCP.accept, TCP.connect, TCP.listen, TCP.recv, TCP.recv_bytes, TCP.send, TCP.send_bytes, TCP.try_accept, TCP.try_recv, TCP.try_recv_bytes, TCP.try_send, TCP.try_send_bytes, UDP.bind, UDP.recv_bytes_from, UDP.recv_from, UDP.send_bytes_to, UDP.send_to, UDP.try_recv_bytes_from, UDP.try_recv_from, UDP.try_send_bytes_to, UDP.try_send_to, Window.close, Window.frame, Window.fullscreen, Window.grab, Window.open, Window.set_title
    intrinsics (1): Map.msb.u
  unattributed causes (not a gap this instrument measures):
       8  TypeError: undefined is not an object (evaluating '…')
       8  failure-transcript oracle
       8  run_zig_wasm: main trapped: unreachable
       4  expected type '…', found '…'
       4  zig value differs from #|
       2  local constant '…' shadows function parameter from outer scope
       1  local constant '…' shadows local constant from outer scope
       1  zig value differs from JS
```

The `causes` block is the gate's own, verbatim; `gates/zig_local.ts` was run,
never edited. `--causes <file>` replays a saved transcript instead of running
the gate (`bun gates/coverage.ts --causes /tmp/gate.txt`), which is how the
block above can be reproduced without a 50 s sweep.

## How it reads the surface

**Intrinsics.** `OPERATIONS` is built by spreads, `tpl_ops` and seven
`Object.assign` passes, so it is read as the source it is: the
`const CMPS` … `// Optimized` slice plus the `tpl_ops` helper, evaluated on its
own with `Bun.Transpiler`. No compiler, book or emitter runs; only the table
expressions do. Availability is **field presence**: `it.C !== undefined`. The
six `C: null` keys are the `Array.*` op table, and all six carry `ZIG`, so the
distinction only matters for a key that loses its `ZIG` again.

**Constructs.** `js_expr` (`:3083`) and `zig_expr` (`:3447`) are read, not
executed: the `case` labels of each `switch` are extracted from the source, and
the table of eight kinds is checked against them. Every quoted refusal must
appear verbatim in `comp.ts`; if one does not, the run ends with a `STALE`
section and exit code 1 rather than a number nobody can trace.

**Effects.** `ZIG_EFF` is evaluated the same way, and `Y` is the book's effect
surface: every `def` in `bend2/base.bend` with an `import` (61 of them). A name
is `done` when `ZIG_EFF` maps it to a thunk the prelude actually defines,
`named` when `zig_tier2` would die with `<name> needs the native (cpu) tier`,
and `absent` only when neither holds.

## What the counts mean — and what they do not

The rule the issue states, `C && JS && !ZIG`, is the headline, and it is
narrower than "work the Zig lane still has":

- 16 keys have both lanes and no `ZIG` (the counted gaps).
- 8 keys have **one** lane and no `ZIG`. By the rule they are not gaps — the
  missing lane runs Base's def, so the C/JS surface never had both. They are
  still refused by the Zig lane, and they are where the tests are:
  `String.append` alone names 14. The instrument classifies them and keeps
  them in the priority list rather than hiding them.
- 6 keys carry `ZIG` only (`U32.dec`, `U32.min`, `U32.max`, `Bool.and`,
  `Bool.not`, `U32.show`): the Zig lane is *ahead* of the C/JS table there,
  because those lanes run the Base def.

So `74 / 98` is "of the keys the C and JS lanes expose, how many the Zig lane
has a template for". It is not "75 % done": of the 72 non-PASS causes the gate
prints, 36 are attributed to this surface and 36 are something else (traps,
shadowing, type errors, JS-lane disagreements) — bugs in the emitter, not
missing surface.

Effects are the clearest case: `4 / 61` looks like a catastrophe and is not.
All 57 uncovered names are refused **by name**, 6 `Window.*` by design and 51
by tier. Only two of them block tests (`IO.args` 6, `IO.now` 4). "Absent with
no message" is 0.

## The priority order this produces

By tests unblocked, the surface says:

| # | what | tests | class |
| --- | --- | --- | --- |
| 1 | `String.append` | 14 | one-lane (JS only) |
| 2 | `IO.args` | 6 | named refusal, cpu tier |
| 3 | `IO.now` | 4 | named refusal, cpu tier |
| 4 | `String.eq` | 3 | one-lane (JS only) |
| 5 | `String.length` | 2 | one-lane (JS only) |
| 6 | `String.contains`, `Map.bit`, `U32.popcount`, `U32.pow`, `Array.clone`, `Nat.cmp`, `Mat` in expression position | 1 each | 3 counted gaps, 4 one-lane |
| — | `Array.atomic.*` (9), `F32.pow`, `F32.mod`, `F32.read`, `Nat.double`, `U32.cmp` | 0 | counted gaps, unmeasured |

The four `String.*` ops are the single biggest block: 20 of the 36 attributed
causes, and they are one-lane keys the `C && JS` rule deliberately does not
count. That is the answer to "may it reorder everything": yes, if the next
work is chosen by tests unblocked rather than by the headline percentage.

## Determinism, guards, scope

- Two live runs, byte-identical (`diff` clean); a replay of a saved transcript
  matches the live counts line for line. Every list is sorted (count desc, then
  code-unit order); nothing is timestamped and no absolute path is printed.
- `git diff bend2/` is empty. `git status` shows only `gates/coverage.ts` and
  this file. `gates/zig_local.ts` was run, not edited.
- **Not run, permanently out of scope**: `gates/test.ts` (needs the 48-mini
  cluster) and `gates/repo.ts` (needs `ttok`). Their verdicts are unknown here
  and are not claimed.
- The gate's own scratch stays in `/tmp`; the instrument writes no file at all
  unless `--causes` is given, and then it only reads.

## What is left — for the next lane, not this one

This is the instrument. Nothing under `bend2/` was changed, so these are notes,
not fixes:

1. **`String.append`/`eq`/`length`/`contains`** — 20 tests, and the Zig lane
   already holds a `String` as a `[]const u8` (`F32.show`, `U32.show`), so the
   work is a `ZIG` text per key, not a mechanism.
2. **`Mat` in expression position** — 1 test; `zig_func` already emits tail
   matches, so the gap is `zig_expr`'s `case "Mat"` arm, not `zig_match`.
3. **`Array.atomic.*`** — 9 counted gaps with no test naming them; the C lane
   has an `a32_*` runtime call for each, so they are one `ZIG` text each.
4. **The 36 unattributed causes** — traps, `local constant … shadows …`,
   `expected type …`, `zig value differs from JS`. These are emitter bugs, and
   this instrument says so by leaving them out of the three counts.
5. If `comp.ts` moves, re-read it: the instrument reports `STALE` and exits 1
   rather than printing a table that no longer matches the printers.
