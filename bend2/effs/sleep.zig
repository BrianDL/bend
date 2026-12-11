// IO
// ==
//
// `IO.sleep` for the Zig target: park until `ms` milliseconds from now, then
// answer `Unit`. `sleep.c` is the definition — `io_sleep_run` arms a timer at
// `io_tick() + ms * 1000000` and parks the fiber on it, so the IO loop keeps
// running every other task meanwhile. `sleep.js` is `io_park_on` with the same
// deadline against `performance.now()`.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/sleep.c` after its runtime. It declares no imports of its
// own — `std` and `builtin` are the runtime's — and it cannot be compiled as a
// module on its own.
//
// What differs from `sleep.c`, and why:
//
//   * The C lane PARKS A FIBER: its effect answers by handing the continuation
//     to the loop and letting another task run. This lane has no loop and no
//     fiber — `zig_call` emits the effect eagerly at the call site and the
//     module is single-threaded — so "park" can only mean "block the one
//     thread there is". `std.Io.sleep` on `std.Options.debug_io`, the statically
//     initialised blocking `Io` the runtime already writes through, is that
//     block, and it is what the program's observable behaviour is: nothing else
//     runs, and the next effect happens `ms` later. There is no other task that
//     could have run in the meantime, so no scheduling decision is lost. The
//     `catch` is unreachable for a blocking `Io` (only a cancellable one can
//     answer `error.Canceled`) and answers `Unit`, which is what the effect
//     means either way.
//   * A freestanding (`wasm32-freestanding`) module has no thread to block and
//     no clock to block against, and the host contract in
//     `tools/run_zig_wasm.mjs` has no import for one. Rather than add an import
//     the host does not supply — which would make every existing module fail to
//     instantiate — the freestanding branch answers `Unit` at once, which is
//     `IO.sleep(0)`. Nothing in the wasm corpus calls it; the C lane's own
//     `IO.sleep(0)` is the same immediate answer.
//   * The argument arrives as a `Term`, not a C `u32`, so it is read out of its
//     `.u32` (or a `.nat`, which `U32` arithmetic can also answer) and a term
//     that is neither is a NAMED fail-stop rather than a reinterpreted pointer.
//   * `ms * 1000000` cannot overflow here: `ms` is a `u32` and the product is
//     taken in `u64` nanoseconds, which is 584 years.

/// `IO.sleep(ms)`: park for `ms` milliseconds, then `Unit`.
fn io_sleep_term(ms: Term) Term {
    const n = io_eff_u32(ms, "bend: IO.sleep takes a U32");
    if (comptime builtin.os.tag == .freestanding) {
        // No thread to block, no clock to block against, and no host import to
        // borrow one from: see the header.
        return Term{ .unit = {} };
    }
    std.Io.sleep(std.Options.debug_io, .fromMilliseconds(@as(i64, n)), .awake) catch
        return Term{ .unit = {} };
    return Term{ .unit = {} };
}
