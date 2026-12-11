// File
// ====
//
// `File.read`, `File.read_bytes` and `File.read_at` for the Zig target.
// `file_read.c` is the definition: `file_read_fill` reads until it has the
// bytes it was asked for or the file ends — `read(2)` answers what is there, not
// what was asked, so one call is not enough — retries `EINTR`, answers the bytes
// it did get when an error comes after some (a pipe has already given them up),
// and answers `(handle, Result<...>)` so no failure path loses the handle.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig` and `effs/io_err.zig`. It
// declares no imports of its own, and it cannot be compiled as a module on its
// own.
//
// What differs from `file_read.c`, and why:
//
//   * No `File.read_line` buffer. That buffer exists in the C lane so a line
//     costs one `read(2)` per 16 KiB instead of one per byte, and it has to be
//     flushed back to a seekable file before a write or a close. The Zig lane
//     has no `File.read_line` yet (it is the one file effect still on the
//     tier-2 list), so there is nothing to consult here and nothing to give
//     back; `File.read` reads the descriptor and only the descriptor.
//   * The buffer is a PINNED arena block, not `malloc`. A `String` term can be
//     stored and read after the effect answers, so its bytes have to live to the
//     end of the entry — exactly the reason `show_buf` exists — and the block
//     must survive a heap release beside it.
//   * `max` is capped at `INT32_MAX` as the C lane caps it, and the answer is a
//     `.str` of the bytes actually read: a `String` in this lane is UTF-8 bytes,
//     not a `Char` cons-chain, so no `io_str` walk is needed.
//   * `File.read_bytes` answers the same bytes as a `List<&2, U32>`, one `Con`
//     per byte; `File.read_at` reads at an offset with `pread(2)` and leaves the
//     position where it was. A value is never past 255 here (the bytes came out
//     of a `read(2)`), so the list cannot fail.

/// The bytes `read(2)`/`pread(2)` gives back: `(got, code)`, where `code` is 0
/// or the errno of a failure that came before any byte.
const IoRead = struct { got: usize, code: u32 };

/// Fill `out` from `fd` — at `offset` when `at` is set, from the position
/// otherwise — stopping at EOF, at `out.len`, or at an error that arrives after
/// some bytes (which are answered).
fn io_file_read_fill(fd: i32, out: []u8, at: bool, offset: u64) IoRead {
    var got: usize = 0;
    while (got < out.len) {
        const rc = if (at)
            std.posix.system.pread(fd, out.ptr + got, out.len - got,
                @intCast(offset + got))
        else
            std.posix.system.read(fd, out.ptr + got, out.len - got);
        const e = std.posix.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            if (got > 0) return .{ .got = got, .code = 0 };
            return .{ .got = 0, .code = @intFromEnum(e) };
        }
        const n: usize = @intCast(rc);
        if (n == 0) break;
        got += n;
    }
    return .{ .got = got, .code = 0 };
}

/// `max` bytes as the pinned block they are read into, capped the way the C
/// lane caps it (`INT32_MAX`) so a `U32` far above any buffer cannot ask for a
/// block the arena could never hold.
fn io_file_read_buf(max: Term) []u8 {
    const want = io_eff_u32(max, "bend: File.read takes a U32");
    const n: usize = if (want > std.math.maxInt(i32))
        @intCast(std.math.maxInt(i32))
    else
        @intCast(want);
    const out = show_buf(n);
    return out[0..@min(out.len, n)];
}

/// The bytes read as a `String` term: a `.str` over the pinned block.
fn io_file_read_term(file: Term, max: Term) Term {
    const fd = io_eff_hand_fd(file);
    const buf = io_file_read_buf(max);
    const r = io_file_read_fill(fd, buf, false, 0);
    if (r.code != 0) return io_eff_pair(file, io_res_fail(r.code));
    return io_eff_pair(file, io_res_done(.{ .str = buf[0..r.got] }));
}

/// The same bytes as a `List<&2, U32>`: one `Con` per byte, `Nil` at the end.
fn io_file_list(bytes: []const u8) Term {
    var xs = zig_ctr_at(io_tag_nil);
    var i = bytes.len;
    while (i > 0) {
        i -= 1;
        xs = zig_ctrn(io_tag_con, &.{ .{ .u32 = bytes[i] }, xs });
    }
    return xs;
}

/// `File.read_bytes(file, max)`: the bytes as a `List<&2, U32>`.
fn io_file_read_bytes_term(file: Term, max: Term) Term {
    const fd = io_eff_hand_fd(file);
    const buf = io_file_read_buf(max);
    const r = io_file_read_fill(fd, buf, false, 0);
    if (r.code != 0) return io_eff_pair(file, io_res_fail(r.code));
    return io_eff_pair(file, io_res_done(io_file_list(buf[0..r.got])));
}

/// `File.read_at(file, offset, max)`: the bytes at an offset, as a
/// `List<&2, U32>`. The position of the file does not move.
fn io_file_read_at_term(file: Term, offset: Term, max: Term) Term {
    const fd = io_eff_hand_fd(file);
    const at = io_eff_u32(offset, "bend: File.read_at takes a U32 offset");
    const buf = io_file_read_buf(max);
    const r = io_file_read_fill(fd, buf, true, at);
    if (r.code != 0) return io_eff_pair(file, io_res_fail(r.code));
    return io_eff_pair(file, io_res_done(io_file_list(buf[0..r.got])));
}
