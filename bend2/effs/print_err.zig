// IO
// ==
//
// `IO.print_err` for the Zig target: the bytes of a String, then a newline, on
// stderr. `print_err.c` is the definition — `io_errs` turns the term into
// bytes and appends the `'\n'` — and this is the same effect at the same point
// in the pipeline: the emitter's `io_print_err_term` already appends the
// newline, so `io_print_err` here is the `io_errs` half and nothing else.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/print_err.c` after its runtime. It therefore declares no
// imports of its own — `std` and `builtin` are the runtime's — and it cannot be
// compiled as a module on its own.
//
// Two writers, one per target class:
//
//   * freestanding (wasm32): there is no `std.fs` and no libc, and no fd to
//     write to, so the host that instantiates the module is the writer. The
//     import is declared HERE with `@extern` instead of in the emitter's
//     prelude, so the module still imports `env.io_print_err` with the same
//     pointer/length shape and `tools/run_zig_wasm.mjs` is unchanged. The
//     runtime's panic path reaches the same import, which is why a named
//     fail-stop still has its text on a freestanding module.
//
//   * native: no `host.c`, no `extern "env"`. The bytes go straight to fd 2
//     through `std.Io.File.stderr()` and `writeStreamingAll`, which loops over
//     short writes. `std.Options.debug_io` is the statically initialised
//     blocking `Io` that `std.debug` uses, so this needs no `Io` instance
//     threaded through the program — the emitted module has no place to put
//     one.
//
// What differs from `print_err.c`, and why: `print_err.c` calls `fputs` on
// stderr, which is UNBUFFERED in C, so the Zig lane's direct fd write is the
// same behaviour with no `FILE*` to own. A failed write is a NAMED fail-stop
// (`@panic` with the C lane's own `io_lost` text) instead of a signal, which is
// the runtime's convention everywhere else (`ERR_HEAP`, `ERR_IO_NOT_STRING`).
fn io_print_err(ptr: [*]const u8, len: usize) callconv(.c) void {
    if (comptime builtin.os.tag == .freestanding) {
        const host_err = @extern(
            *const fn ([*]const u8, usize) callconv(.c) void,
            .{ .name = "io_print_err", .library_name = "env" },
        );
        host_err(ptr, len);
        return;
    }
    std.Io.File.stderr().writeStreamingAll(std.Options.debug_io, ptr[0..len]) catch
        @panic("bend: a short write on a standard stream");
}
