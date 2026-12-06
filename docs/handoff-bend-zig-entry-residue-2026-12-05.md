# Handoff — entry-driver residue (#72, 2026-12-05)

Issue: #72. Scope inspected: `bend2/zig/runtime.zig` (`bend_entry`,
`bend_drive`, `run_clo`) and the entry block in `bend2/comp.ts`.

**Outcome: the two new `WRONG`s are diagnosed by name; the four arity errors
are now a named refusal instead of a bad entry call.** Every experimental
change that fixed one of the two `WRONG`s moved another PASS to a trap/timeout
or changed the continuation a nested `do` block receives. None was safe to keep
under the "PASS must not fall below 83" bar, so the runtime/entry-drive
experiments were reverted. `zig test bend2/zig/runtime.zig` is 63/63 green and
C/JS emission is untouched.

## 0. The baseline

The pre-#71 tree is `a19dc294` (the merge's first parent). Running every
`tests/run/*.bend` through the gate's own emit → `zig build-exe` → wasm-host
path on that tree and on HEAD gives the gate's numbers:

```
a19dc (before #71)  PASS 74  WRONG 5  TRAP 27  REFUSED 20  NO_ORACLE 8
HEAD  (after  #71)  PASS 83  WRONG 7  TRAP 16  REFUSED 20  NO_ORACLE 8
```

The +9 PASS are `array_atomic_fadd`, `array_fork`, `array_lent`,
`f32_fixed_text`, `f32_hypot_gpu`, `f32_read_whitespace`, `fork_after_call`,
`fork_shared_flat`, `literal_sugar`. The two new `WRONG`s are below.

## 1. The two new `zig value differs from #|`

| test | before #71 | after #71 |
|---|---|---|
| `array_fork_unshare` | TRAP `unreachable` (entry never applied main's IO action) | WRONG: `7 5 7 7 7 0` instead of `7 5 7 9 7 2 4 4 4` |
| `f32_read_round_once` | TRAP `unreachable` (entry never applied main's IO action) | WRONG: `5 5 5 5 5 5 5 / 5 5 5 5 5` instead of `1065353215 1065353217 1266679808 2139095039 2139095040 1 3212836863 / 1065353215 1065353217 1266679808 2139095039 1` |

Strictly, the issue text says both "used to return correct values"; on
`a19dc` they trapped rather than printed, because `bend_entry` never drove the
IO action. They are nevertheless the two tests that moved from non-`WRONG` to
`WRONG`, and they are the only such moves.

### `array_fork_unshare` — nested `do` blocks lose the bind continuation

The first `do` block (`go` -> `s0` -> `s1` ... -> `s5`) prints six values and
then stops; `t1`'s three lines are never printed. The first six are also wrong
from the fourth on (`7,7,0` where `9,7,2` is wanted).

The cause is the entry loop, not `Array.fork` itself:

* `bend_drive` applies every closure it sees to `bend_entry_kont`.
* `IO.bind`'s emitted body is
  `run_val(run_clo(m, kont))` where `kont = x => f(x, R, k)`.
  This lane keeps the erased `R` as a real closure layer, so that single
  application only fills `m`'s `R` slot and answers `m`'s `k` layer.
* The drive loop then supplies the **entry** continuation as that `k`, not
  the bind's own `kont`. The bind's continuation (`f`, then the next statement)
  is skipped. That is why `go`'s chain runs to its end and `t1` never starts.

The obvious repair — complete `IO.bind`'s application inside the bind — is
what the next agent should do. It needs both the continuation closure and the
bind's own `k`:

```
run_io_bind(m, kont, k):
    first = run_val(run_clo(m, kont))
    if first is a closure:
        run_val(run_clo(first, kont if m was a closure else k))
    else:
        first
```

I implemented exactly that and it removed the missing `t1` lines, but the
values still diverged and the run sometimes hung: definitions whose body is
itself an IO action (`def s1(...) -> IO(Unit): s2(...)`) return the next action
instead of applying their own `k`, so the action chain needs another
application with the *same* `k`. Fixing that correctly means eta-expanding
IO-returning defs in the emitter (the JS lane already gets this through
`run_tail` normalisation and `fun_live`), not another loop in the entry.

### `f32_read_round_once` — a constructor value is emitted as a lambda

`bits` has

```
case Some{F32{w}}:
  U32{w}
```

and the Zig emitter produces

```
return zig_clo_env(zig_lam_4, &.{});   // zig_lam_4: x => zig_ctrn(U32, {x})
```

instead of `zig_ctrn(U32, {w})`. The field `w` is not captured at all, so the
closure carries no value to recover. `U32.show` then reads `.u32` off the
closure and gets `5`. This is the pre-existing "`bits` returns a closure"
emitter defect already noted in #71's handoff; #71 merely made the entry drive
the IO action and print the bad value instead of trapping before it. It cannot
be fixed at the entry or in `zig_u32` without the lost `w`; it needs the
`U32{w}` construction in expression position fixed.

## 2. The four `expected 1 argument(s), found 0`

They are exactly:

* `harness_cache_compile_double`
* `harness_cache_purity_grow`
* `harness_cache_purity_shrink`
* `harness_cache_stats_flip`

All four have a parameterised `law main: for n: ...` and `def main(n)`. The
emitted Zig is

```
pub fn bend_main(_n_0: Term) Term { ... }
```

but `bend_entry_body` emits `const v = bend_main();` — **zero arguments to a
one-argument function**. This is the arity mismatch the gate now prints as
`expected 1 argument(s), found 0`.

Before #71 the same four failed differently: `zig_entry(bend_main)` expected a
`fn () Term` and got `fn (Term) Term`, i.e. `expected type 'fn () x.Term',
found 'fn (x.Term) x.Term'`. They were already TRAPs; #71 changed the message,
not the verdict.

Their oracle is a function value (`#|\{Zero: ...; Succ: (k => ...)}`), and the
C and JS lanes refuse these files with `main's type @n:Nat -> Nat cannot be
printed`. Passing a dummy argument to `bend_main` would silence the Zig
compile error but would not produce the oracle (and would risk new WRONGs), so
that is not done. Instead `zig_lib` now names the shape before emitting the
entry:

```
Error: the zig target does not handle a main with arguments yet
```

That turns the four `expected 1 argument(s), found 0` TRAPs into four named
REFUSEDs (same total of non-PASS, no PASS lost) and matches the C/JS refusal to
run a function `main`. The real entry contract still needs a decision for a
`main` that takes arguments; it is not an IO off-by-one.

## 3. The one `memory access out of bounds`

It is `array_map_loop`, and it is **pre-existing**, not introduced by #71: on
`a19dc` it also traps, with `unreachable` rather than the memory message
because the entry did not drive it far enough. Its own handoff note says the
fault is inside `Array.map` of a 2^10-cell array and names nothing. It is not
reached through `run_clo`'s arity and did not disappear with the arity
experiments.

## 4. What was tried and why it was reverted

1. **Complete `IO.bind` with the same continuation twice.** Fixed the skipped
   `t1` lines in `array_fork_unshare` but corrupted later values / hung on
   action-returning defs (`s1 -> s2 -> ...`).
2. **Complete it with the bind's own `k` for eager effects and `kont` for
   closures.** Removed the compile error, still wrong values and a hang,
   because `def sN -> IO: sN+1(...)` returns the next action rather than
   applying its own `k`.
3. **Mirror the JS lane's erased-lambda elision** in `zig_expr`'s `Lam` case
   (`if (!fun_live(x, ty)) ...`). This is the right long-term shape, but on
   its own it turns the action-returning chain into one that needs another
   application per action; `array_fork_unshare` then printed `7 5 7 0 7 0 4`
   and hung. A correct version has to land together with the IO-def eta
   expansion.

All three runtime/entry-drive experiments were reverted. The only kept code
change is the named parameterised-`main` refusal in `zig_lib` (§2); it does not
touch `run_clo`, `bend_drive`, the entry drive, `ZIG_EFF`, or any `ZIG:`
intrinsic.

## 5. Verification performed

* `zig test bend2/zig/runtime.zig` — **63/63 pass**.
* Every `tests/run/*.bend` emitted to Zig, compiled and run on both `a19dc`
  and HEAD; the status diff is exactly the +9 PASS and +2 WRONG above.
* The four parameterised-`main` files now emit the named refusal above; a
  normal test (`array_lent`) still emits, and no `tests/run` file outside those
  four has a `def main(...)` with a runtime argument.
* No `ZIG_EFF`, `ZIG:` intrinsic, C emission, JS emission, test, or emitted
  `.zig` was modified. No gate or benchmark was run.

## 6. The next move, in order

1. In `zig_def`/`zig_func`, eta-expand a def whose return type is `IO` and
   whose body is itself an IO action, so `s1` becomes `R => k => s2(R, k)`
   rather than returning `s2`. This is the missing piece behind
   `array_fork_unshare` and every nested `do` block.
2. Then complete `IO.bind`'s erased-`R` application (the `run_io_bind` sketch
   above) and simplify `bend_drive` back to the entry's two applications.
3. Fix `U32{w}` in expression position so `f32_read_round_once` stops losing
   `w`; that is the only way that test can print the expected bits.
4. Decide the parameterised-`main` contract for the four `harness_cache_*`
   files, in line with the C/JS refusal.
