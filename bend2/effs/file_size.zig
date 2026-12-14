// File
// ====
//
// `File.size` for the Zig target. `file_size.c` is the definition: `fstat(2)`
// the descriptor, answer `(handle, Done{size})`, and a size past 4 GiB is
// `EOVERFLOW` — the answer is a `U32`, so a bigger file cannot be reported.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig` and `effs/io_err.zig`. It
// declares no imports of its own, and it cannot be compiled as a module on its
// own.
//
// What differs from `file_size.c`, and why:
//
//   * There is no `fstat(2)` to call without libc on Linux: the standard library
//     spells the call `statx(2)` there, with `AT_EMPTY_PATH` and an empty path
//     naming the descriptor's own file — the same question, one syscall newer.
//     Where the platform's `fstat` IS in the system interface (`@hasDecl`, which
//     is macOS and the BSDs), that is what is used, because that is what the C
//     lane calls. Either way the answer is decoded with `std.posix.errno`, so
//     the code in `Fail` is the kernel's own errno — `EBADF` for a closed
//     handle, which is the message `tests/io/fail_keeps_handle.bend` prints.
//   * The size is compared against `UINT32_MAX` here rather than against an
//     `off_t`, because `u64` cannot be negative and a descriptor's size never
//     is; the `EOVERFLOW` number is the platform's own (`io_EOVERFLOW`).

/// `fstat(2)` on a descriptor: `(code, size)`, where `code` is 0 or the errno.
fn io_file_stat(fd: i32) struct { code: u32, size: u64 } {
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH,
            .{ .SIZE = true }, &stx);
        const e = std.posix.errno(rc);
        if (e != .SUCCESS) return .{ .code = @intFromEnum(e), .size = 0 };
        return .{ .code = 0, .size = stx.size };
    }
    if (comptime @hasDecl(std.posix.system, "fstat")) {
        var st: std.posix.system.Stat = undefined;
        const rc = std.posix.system.fstat(fd, &st);
        if (rc != 0) {
            const e = std.posix.errno(rc);
            if (e != .SUCCESS) return .{ .code = @intFromEnum(e), .size = 0 };
            return .{ .code = io_EIO, .size = 0 };
        }
        return .{ .code = 0, .size = @intCast(st.size) };
    }
    return .{ .code = io_EINVAL, .size = 0 };
}

/// `File.size(file)`: the size in bytes, or `EOVERFLOW` past 4 GiB.
fn io_file_size_term(file: Term) Term {
    const st = io_file_stat(io_eff_hand_fd(file));
    if (st.code != 0) return io_eff_pair(file, io_res_fail(st.code));
    if (st.size > std.math.maxInt(u32)) {
        return io_eff_pair(file, io_res_fail(io_EOVERFLOW));
    }
    return io_eff_pair(file, io_res_done(.{ .u32 = @intCast(st.size) }));
}
