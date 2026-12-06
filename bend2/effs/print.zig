// IO
// ==
//
// `IO.print` for the Zig target: the bytes of a String, then a newline, on
// stdout. The C lane's `print.c` is the definition — `io_print_run` turns the
// term into bytes, appends `'\n'` and calls `io_out(stdout, ...)` — and this is
// the same effect at the same point in the pipeline: `io_print_term` in the
// emitter's prelude already appends the newline, so `io_print` here is the
// `io_out` half and nothing else.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/print.c` after its runtime. It therefore declares no
// imports of its own — `std` and `builtin` are the runtime's — and it cannot be
// compiled as a module on its own.
//
// Two writers, one per target class:
//
//   * freestanding (wasm32): there is no `std.fs` and no libc, and no fd to
//     write to, so the host that instantiates the module is the writer. The
//     import is declared HERE with `@extern` instead of in the emitter's
//     prelude, which is the only change to the ABI-free contract: the module
//     still imports `env.io_print` with the same pointer/length shape, so
//     `tools/run_zig_wasm.mjs` is unchanged. (`runtime.zig`'s panic path
//     reaches `env.io_print_err` the same way.)
//
//   * native: no `host.c`, no `extern "env"`. The bytes go straight to fd 1
//     through `std.Io.File.stdout()` and `writeStreamingAll`, which loops over
//     short writes. `std.Options.debug_io` is the statically initialised
//     blocking `Io` that `std.debug` uses, so this needs no `Io` instance
//     threaded through the program — the emitted module has no place to put
//     one.
//
// What differs from `print.c`, and why:
//
//   * No libc. `print.c` calls `fwrite` on a `FILE*`, so its output is BUFFERED
//     and flushed by exit/`io_sync`; there is no `FILE` in a freestanding
//     module and no libc on the native link either (Zig's own start code, no
//     `-lc`). The Zig lane writes the bytes straight to the fd, unbuffered, so
//     nothing needs flushing — and a program that traps still has its output.
//   * A failed write is a NAMED fail-stop (`@panic` with the C lane's own
//     `io_lost` text) instead of `raise(SIGPIPE)`. Re-raising a signal needs
//     the signal machinery this target deliberately does not have; naming the
//     failure is the runtime's convention everywhere else (`ERR_HEAP`,
//     `ERR_IO_NOT_STRING`, ...) and it reaches stderr through the panic
//     handler the runtime already installs.
fn io_print(ptr: [*]const u8, len: usize) callconv(.c) void {
    if (comptime builtin.os.tag == .freestanding) {
        const host_print = @extern(
            *const fn ([*]const u8, usize) callconv(.c) void,
            .{ .name = "io_print", .library_name = "env" },
        );
        host_print(ptr, len);
        return;
    }
    std.Io.File.stdout().writeStreamingAll(std.Options.debug_io, ptr[0..len]) catch
        @panic("bend: a short write on a standard stream");
}
