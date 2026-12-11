// IO
// ==
//
// `IO.spawn` for the Zig target: start an `IO` action and answer `Unit` at
// once. `spawn.c` is the definition, and it is four lines of it — `io_spawn_run`
// calls `io_spawn(f[0])` and answers `term_pak(CID(Unit), 0)`. `io_spawn` is the
// runtime's own scheduler: it pushes the action on `io_runs` and the IO loop
// runs it after the activation that spawned it yields. `spawn.js` is
// `io_push(act, x => Emit(x), true)`, the same push with the same
// "do not wait" flag.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/spawn.c` after its runtime. It declares no imports of its
// own — `std` and `builtin` are the runtime's — and it cannot be compiled as a
// module on its own.
//
// One writer for both target classes: there is nothing to import. The action
// is a `Term` and the scheduler is `bend_drive`, which is already in the
// module, so the native and `wasm32-freestanding` branches are the SAME code.
// That is what makes this effect tier A: it adds no `env` import, so a module
// that spawns still instantiates under the unchanged host in
// `tools/run_zig_wasm.mjs`.
//
// What differs from `spawn.c`, and why:
//
//   * The C lane QUEUES the action and answers `Unit` immediately; the loop
//     then runs it, interleaved with every other runnable activation. This lane
//     has no loop and no fibers — `zig_call` emits the effect eagerly at the
//     call site and the module is single-threaded — so "queue it and answer
//     `Unit`" can only mean "run it here and answer `Unit`". With one worker
//     and no preemption that is the same schedule a run queue of one runnable
//     item gives: the spawned action runs to completion before the spawner's
//     next effect. What is lost is INTERLEAVING, and it is lost by the same
//     reasoning `effs/sleep.zig` records for `park`: there is no second task
//     that could have run in the meantime, so no scheduling decision is
//     available to get wrong.
//   * The action is DRIVEN by `bend_drive`, not applied once. An `IO(A)` here
//     is `R => k => …` with the erased `R` a real lambda (see the runtime's
//     `bend_drive`), so one application answers the next lambda rather than
//     running the action; `bend_drive` is the loop that applies until the
//     answer is a value. It is the SAME drive the entry runs `main`'s action
//     with, so a spawned action settles exactly as `main` would, including its
//     fail-stops (`run_val`'s panic) and the heap reset's ownership of whatever
//     it allocated.
//   * The action's VALUE is discarded, which is what `spawn.c`'s `Emit`
//     continuation does with it: the spawned action's answer has no consumer,
//     because `IO.spawn`'s own answer is `Unit` and the caller's continuation
//     was already handed `Unit`.
//
// A caller that needs the spawned action's value uses `IO.fork`/`IO.join`,
// which hand it over a `Chan` — see `effs/chan.zig`.

/// Start `act` and answer `Unit`: the runtime's drive, on the action, to
/// completion. `bend_drive` answers the action's own settled value, which
/// `spawn.c`'s `Emit` continuation drops.
fn io_spawn_eff(act: Term) Term {
    _ = bend_drive(act);
    return Term{ .unit = {} };
}
