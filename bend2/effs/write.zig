// IO
// ==
//
// `IO.write` for the Zig target: the bytes of a String on stdout, with NO
// newline. `write.c` is the definition — `io_cstr` turns the term into bytes
// and `io_out(stdout, …)` writes them — and the emitter's `io_write_term`
// already turns the term into bytes, so `io_write` here is the `io_out` half
// and nothing else.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/write.c` after its runtime. It declares no imports of its
// own — `std` and `builtin` are the runtime's — and it cannot be compiled as a
// module on its own.
//
// Two writers, one per target class:
//
//   * freestanding (wasm32): no fd and no libc, so the host that instantiates
//     the module is the writer. The import is declared HERE with `@extern`, so
//     the module still imports `env.io_write` with the same pointer/length
//     shape and `tools/run_zig_wasm.mjs` is unchanged.
//
//   * native: no `host.c`, no `extern "env"`. The bytes go straight to fd 1
//     through `std.Io.File.stdout()` and `writeStreamingAll`, which loops over
//     short writes, with `std.Options.debug_io` as the statically initialised
//     blocking `Io`.
//
// What differs from `write.c`, and why: `write.c` calls `fwrite` on a `FILE*`,
// so its output is BUFFERED and flushed by exit/`io_sync`; the Zig lane writes
// the bytes straight to the fd, unbuffered, so nothing needs flushing and a
// program that traps still has its output. A failed write is a NAMED fail-stop
// (`@panic` with the C lane's own `io_lost` text) instead of a signal.
fn io_write(ptr: [*]const u8, len: usize) callconv(.c) void {
    if (comptime builtin.os.tag == .freestanding) {
        const host_write = @extern(
            *const fn ([*]const u8, usize) callconv(.c) void,
            .{ .name = "io_write", .library_name = "env" },
        );
        host_write(ptr, len);
        return;
    }
    std.Io.File.stdout().writeStreamingAll(std.Options.debug_io, ptr[0..len]) catch
        @panic("bend: a short write on a standard stream");
}
