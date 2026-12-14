// IO
// ==
//
// `IO.random_u32` for the Zig target: one word from the host's entropy source.
// `random_u32.c` is the definition — `getrandom` on Linux, `arc4random_buf` on
// Apple, one 4-byte word and no retry loop, because a request this small is
// never short once the pool is ready.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/random_u32.c` after its runtime. It declares no imports of
// its own — `std` and `builtin` are the runtime's.
//
// Two sources, one per target class:
//
//   * freestanding (wasm32): a freestanding module has no entropy source at
//     all, so the host that instantiates it is one. The import is declared HERE
//     with `@extern`, so the module still imports `env.io_random_u32` with the
//     same `() -> u32` shape and `tools/run_zig_wasm.mjs` is unchanged (its
//     host is a seeded xorshift32, which is what a gate needs).
//
//   * native: no `host.c`, no `extern "env"`. `std.Io.random` fills the four
//     bytes from the `Io` implementation's entropy source, and
//     `std.Options.debug_io` is the statically initialised blocking `Io` the
//     runtime already uses for stdout and stderr.
//
// What differs from `random_u32.c`, and why: the C lane answers a `Result` and
// carries the errno out of `getrandom` (`io_sys_end`), so a failed call is
// `io_fail(errno)`. `std.Io.random` has no error return at all — it panics on a
// host with no entropy source — so there is no errno to carry and no `Fail`
// arm to build here. `io_random_u32_term` in the emitter's prelude answers the
// plain `.u32` the ABI returns, exactly as it did for the import.
fn io_random_u32() u32 {
    if (comptime builtin.os.tag == .freestanding) {
        const host_random = @extern(
            *const fn () callconv(.c) u32,
            .{ .name = "io_random_u32", .library_name = "env" },
        );
        return host_random();
    }
    var buf: [4]u8 = undefined;
    std.Io.random(std.Options.debug_io, &buf);
    return std.mem.readInt(u32, &buf, .little);
}
