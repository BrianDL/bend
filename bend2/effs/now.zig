// IO
// ==
//
// `IO.now` for the Zig target: milliseconds from a monotonic clock, as a Nat.
// `now.c` is the definition — `(Term)(io_tick() / 1000000)`, a bare cast of a
// monotonic millisecond count — and `now.js` is `Math.floor(performance.now())`,
// the same unit from the same kind of clock.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/now.c` after its runtime. It declares no imports of its
// own — `std` and `builtin` are the runtime's — and it cannot be compiled as a
// module on its own.
//
// Two clocks, one per target class:
//
//   * freestanding (wasm32): a freestanding module has no clock, so the host
//     that instantiates it is one. The import is declared HERE with `@extern`,
//     so the module still imports `env.io_now_ms` with the same `() -> u64`
//     shape (an `i64` on the wire, so a JS host answers a `BigInt`) and
//     `tools/run_zig_wasm.mjs` is unchanged.
//
//   * native: no `host.c`, no `extern "env"`. `std.Io.Clock.awake` is the
//     MONOTONIC clock — Linux `CLOCK_MONOTONIC`, macOS `CLOCK_UPTIME_RAW` —
//     which is what `io_tick` reads and what `performance.now()` is; the real
//     (wall) clock would jump with NTP and is not the C lane's clock.
//     `std.Options.debug_io` is the statically initialised blocking `Io` the
//     runtime already uses for its writes, and `Clock.now` does not block.
//
// What differs from `now.c`, and why: nothing observable. The stamp is passed
// through unchanged (`io_now_at` below), in milliseconds, because that is the
// unit the C and JS lanes agree on — not seconds and not a tick count.
//
// `io_now_at` is the pure half: the stamp as a `Term`. It stays in
// `runtime.zig` (with its test) because it is the term-shaping step, not the
// clock; this file is only where the stamp comes from.

/// One millisecond stamp from the monotonic clock.
fn io_now_ms() u64 {
    if (comptime builtin.os.tag == .freestanding) {
        const host_now = @extern(
            *const fn () callconv(.c) u64,
            .{ .name = "io_now_ms", .library_name = "env" },
        );
        return host_now();
    }
    const ts = std.Io.Clock.awake.now(std.Options.debug_io);
    // A timestamp is signed (`i96` nanoseconds) so a clock before its epoch is
    // representable; a monotonic clock is never there, and the Nat range starts
    // at zero, so anything at or below the epoch is `0`.
    if (ts.nanoseconds <= 0) return 0;
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

/// `IO.now` as the emitter calls it: the monotonic clock as a `Term`. It takes
/// no arguments, so wiring it is one `ZIG_EFF` entry and no prelude thunk.
pub fn io_now_term() Term {
    return io_now_at(io_now_ms());
}
