// IO
// ==
//
// `IO.args` for the Zig target: the program's arguments as an ordinary
// `List<String>`, `argv[0]` first. `args.c` is the definition — `io_args_with`
// walks `io_argv` from the LAST argument back to `argv[0]` so the head comes
// out first — and `args.js` is the same loop over `cli_args`. `io_args_from`
// below is that loop; this file is only where the bytes come from.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/args.c` after its runtime. It declares no imports of its
// own — `std` and `builtin` are the runtime's — and it cannot be compiled as a
// module on its own.
//
// Two sources, one per target class:
//
//   * freestanding (wasm32): a freestanding module has no argv, so the host
//     that instantiates it is the source. The import is declared HERE with
//     `@extern`, so the module still imports `env.io_args_blob` with the same
//     `(ptr, cap) -> usize` shape and `tools/run_zig_wasm.mjs` is unchanged.
//     The blob is `argv[0]\0argv[1]\0…\0argv[n-1]` with NO trailing NUL, and
//     the return is the TOTAL length, so a call with `cap` 0 reports the size
//     and the runtime allocates exactly once.
//
//   * native: no `host.c`, no `extern "env"`. On Linux the kernel's own copy of
//     the argument vector is `/proc/self/cmdline`, which is already
//     NUL-separated in exactly the blob's shape — one read, no allocator, no
//     copy of each argument. It carries a trailing NUL (each argument is
//     NUL-terminated), which is trimmed so the blob matches the host's. The
//     bytes live in a static buffer to the end of the program, so the `.str`
//     heads that borrow them stay whole across a heap release beside them, the
//     same lifetime the pinned block gives the freestanding lane.
//
//     A target with no such file (macOS, Windows) answers the documented empty
//     default — `Nil` — rather than a trap: this lane's argv source is the
//     Linux kernel's, and `ZIG_EFF` binding it is what makes the two effects
//     compile in, not a promise to re-implement `argv` per OS.
//
// What differs from `args.c`, and why: `args.c` reads the `io_argc`/`io_argv`
// pair its entry point was handed. The emitted Zig entry is `pub fn main() u8`
// — no `Init`, because the emitter's entry printer owns that signature and this
// file may not change it — so the arguments are read back from the kernel
// instead. The result is the same list in the same order.

/// Storage for the size-only call: the host writes nothing when `cap` is 0, but
/// the ABI still wants a real pointer into the module's memory.
var io_args_probe: [1]u8 = undefined;

/// The host's NUL-separated blob, freestanding only: probe the length, then ask
/// once into a PINNED heap block. The `.str` heads `io_args_from` builds borrow
/// it, and a `Term.str` can be stored and read after the effect that produced
/// it — including across a heap release beside it — so the bytes live to the
/// end of the entry, where `zig_entry`'s reset reclaims them.
fn io_args_host() []const u8 {
    const host_args = @extern(
        *const fn ([*]u8, usize) callconv(.c) usize,
        .{ .name = "io_args_blob", .library_name = "env" },
    );
    const need = host_args(&io_args_probe, 0);
    if (need == 0) return &.{};
    const cells = (need + @sizeOf(Term) - 1) / @sizeOf(Term);
    const block = arena().alloc_pinned(cells) catch {
        arena().fail(ERR_HEAP);
        @panic(ERR_HEAP);
    };
    const buf = std.mem.sliceAsBytes(block);
    // A host that wrote fewer bytes than it announced still cannot make this
    // read past the block: the slice is clamped to what was allocated.
    const got = host_args(buf.ptr, need);
    return buf[0..@min(got, need)];
}

/// The longest native argument blob this lane reads. A command line past it is
/// truncated rather than refused: a truncated list is still a list, and the
/// alternative is an allocation the effect has nowhere to own.
const IO_ARGS_MAX: usize = 8192;

/// The native blob, in a static buffer: `/proc/self/cmdline` is already
/// NUL-separated, so it IS the blob once the trailing NUL is trimmed.
var io_args_sys: [IO_ARGS_MAX]u8 = undefined;

fn io_args_native() []const u8 {
    if (comptime builtin.os.tag != .linux) return &.{};
    const io = std.Options.debug_io;
    const file = std.Io.Dir.cwd().openFile(io, "/proc/self/cmdline", .{}) catch
        return &.{};
    defer file.close(io);
    var got: usize = 0;
    while (got < io_args_sys.len) {
        const n = file.readStreaming(io, &.{io_args_sys[got..]}) catch break;
        if (n == 0) break;
        got += n;
    }
    // Each argument is NUL-TERMINATED, so the last byte is a separator the
    // host's blob does not carry: keeping it would append a phantom empty
    // argument.
    if (got > 0 and io_args_sys[got - 1] == 0) got -= 1;
    return io_args_sys[0..got];
}

/// The argument blob, from whichever source this target class has.
fn io_args_all() []const u8 {
    if (comptime builtin.os.tag == .freestanding) return io_args_host();
    return io_args_native();
}

/// `IO.args` as the emitter calls it: the program's arguments as a
/// `List<String>`.
///
/// It needs the book's `Nil`/`Con` tags, which is the one thing a `ZIG_EFF`
/// entry cannot pass: the entry is called with the arguments the Bend call site
/// applied, and `IO.args()` applies none. The emitter therefore prints a
/// two-line thunk that bakes the tags in, exactly as `io_print_term` bakes
/// `s0`/`scon` into `io_bytes`, and the entry is `"IO.args": "io_args_eff"`.
pub fn io_args_term(nil_tag: u32, con_tag: u32) Term {
    return io_args_from(io_args_all(), nil_tag, con_tag);
}
