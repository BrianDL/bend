// File
// ====
//
// `File.write`, `File.write_bytes` and `File.write_at` for the Zig target.
// `file_write.c` is the definition: write every byte, in a loop, retrying
// `EINTR`; a `write(2)` that makes no progress is `EIO` (a retry would spin
// forever, #1445); a write that fails after some bytes answers `Fail` with the
// bytes already gone, which is why `File.write_at`'s own comment says a `Fail`
// may leave a prefix; and the answer is `(handle, Result<Unit>)`.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig` and `effs/io_err.zig`. It
// declares no imports of its own, and it cannot be compiled as a module on its
// own.
//
// What differs from `file_write.c`, and why:
//
//   * No `File.read_line` buffer to give back to the file before writing (see
//     `effs/file_read.zig`), so the write is the syscall and nothing else.
//   * `File.write` decodes its `String` with `io_cstr`'s rule — UTF-8, every
//     codepoint — and `File.write_bytes`/`File.write_at` with `io_cbuf`'s: one
//     byte per value, and a value past 255 is `EINVAL` before any byte is
//     written. That is the C lane's split exactly.
//   * `File.write_at` refuses an APPEND handle with `EINVAL`, as the C lane's
//     `fcntl(F_GETFL)` check does, because a positional write on an appending
//     descriptor would land at the end instead. The flag is read with
//     `fcntl(F_GETFL)`, so a handle that appends without `File.open("a")` — a
//     shell's `>>` on stdout — is caught too.
//   * No libc: the syscalls are `std.posix.system.write`/`pwrite` and the
//     `fcntl` beside them, and each answer is decoded with `std.posix.errno`, so
//     the code in `Fail` is the kernel's own errno.

/// `write(2)`/`pwrite(2)` every byte of `bytes`, answering 0 or the errno.
fn io_file_write_fill(fd: i32, bytes: []const u8, at: bool, offset: u64) u32 {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = if (at)
            std.posix.system.pwrite(fd, bytes.ptr + done, bytes.len - done,
                @intCast(offset + done))
        else
            std.posix.system.write(fd, bytes.ptr + done, bytes.len - done);
        const e = std.posix.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return @intFromEnum(e);
        const n: usize = @intCast(rc);
        // no progress would retry forever (#1445)
        if (n == 0) return io_EIO;
        done += n;
    }
    return 0;
}

/// Whether the descriptor appends: the C lane's `fcntl(F_GETFL)` check, so a
/// handle opened by a shell's `>>` is refused a positional write as well.
fn io_file_appends(fd: i32) bool {
    const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, 0);
    if (std.posix.errno(rc) != .SUCCESS) return false;
    const append: u32 = @bitCast(std.posix.O{ .APPEND = true });
    return (@as(u32, @intCast(rc)) & append) != 0;
}

/// `File.write(file, data)`: the text's UTF-8 bytes.
fn io_file_write_term(file: Term, data: Term) Term {
    const fd = io_eff_hand_fd(file);
    const bytes = io_eff_utf8_bytes(data) orelse
        return io_eff_pair(file, io_res_fail(io_EINVAL));
    const code = io_file_write_fill(fd, bytes, false, 0);
    if (code != 0) return io_eff_pair(file, io_res_fail(code));
    return io_eff_pair(file, io_res_done(Term{ .unit = {} }));
}

/// `File.write_bytes(file, data)`: one byte per value, and a value past 255 is
/// `EINVAL` before any byte is written.
fn io_file_write_bytes_term(file: Term, data: Term) Term {
    const fd = io_eff_hand_fd(file);
    const bytes = io_file_unlist(data) orelse
        return io_eff_pair(file, io_res_fail(io_EINVAL));
    const code = io_file_write_fill(fd, bytes, false, 0);
    if (code != 0) return io_eff_pair(file, io_res_fail(code));
    return io_eff_pair(file, io_res_done(Term{ .unit = {} }));
}

/// `File.write_at(file, offset, data)`: the bytes at an offset, without moving
/// the position. An append handle is `EINVAL`.
fn io_file_write_at_term(file: Term, offset: Term, data: Term) Term {
    const fd = io_eff_hand_fd(file);
    const at = io_eff_u32(offset, "bend: File.write_at takes a U32 offset");
    const bytes = io_file_unlist(data) orelse
        return io_eff_pair(file, io_res_fail(io_EINVAL));
    if (io_file_appends(fd)) return io_eff_pair(file, io_res_fail(io_EINVAL));
    const code = io_file_write_fill(fd, bytes, true, at);
    if (code != 0) return io_eff_pair(file, io_res_fail(code));
    return io_eff_pair(file, io_res_done(Term{ .unit = {} }));
}
