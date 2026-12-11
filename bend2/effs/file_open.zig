// File
// ====
//
// `File.open` and `File.open_bytes` for the Zig target. `file_open.c` is the
// definition: `file_open_mode` maps the five mode strings to `open(2)` flags
// (and refuses anything else with `EINVAL`), the path's bytes are decoded with
// `io_cbuf` — one byte per value, `NULL` past 255 — a NUL in the path is
// `EILSEQ`, and the answer is `Done{handle}` or `Fail{(code, strerror)}`.
// `file_open.js` is the same five modes against `fs.openSync`, with Node's
// `"wx"` for `"x"`.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig` and `effs/io_err.zig`. It
// declares no imports of its own, and it cannot be compiled as a module on its
// own.
//
// What differs from `file_open.c`, and why:
//
//   * No libc: the syscall is `std.posix.system.open`, the raw `openat(2)` the
//     standard library already spells for this platform, and its answer is
//     decoded with `std.posix.errno` — so the code in `Fail` is the kernel's own
//     errno, which is what the C lane's `errno` is and what its `strerror`
//     message follows. `EINTR` is retried, as the C lane's `do … while` does.
//   * The handle is a `.u32` term (see `io_eff_hand`), not a packed `TAG_PAK`,
//     because the four handle types are laws and no program can tell the
//     difference.
//   * `File.open_bytes` takes the path as a `List<&2, U32>` rather than a
//     `String`, so its bytes come from the list's `Con` chain; the C lane's only
//     difference between the two entry points is the cons tag it decodes with,
//     and here it is the decoder (`io_eff_bytes` over a list, below) that
//     differs. A value past 255 is `EINVAL`, as the C lane's `io_cbuf` NULL is.

/// The `open(2)` flags `file_open_mode` maps a mode string to, or `null` for a
/// mode the C lane refuses with `EINVAL` — including `"w+"` and `"wx"`, which
/// Node's own vocabulary would have accepted.
fn io_file_mode(mode: []const u8) ?std.posix.O {
    if (std.mem.eql(u8, mode, "r")) return .{ .ACCMODE = .RDONLY };
    if (std.mem.eql(u8, mode, "r+")) return .{ .ACCMODE = .RDWR };
    if (std.mem.eql(u8, mode, "w")) {
        return .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    }
    if (std.mem.eql(u8, mode, "a")) {
        return .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
    }
    // "x" creates the file, and fails EEXIST if the path is there.
    if (std.mem.eql(u8, mode, "x")) {
        return .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true };
    }
    return null;
}

/// The bytes of a `List<&2, U32>` path — `File.open_bytes`'s argument — or
/// `null` for a value past 255, which is the C lane's `io_cbuf` NULL and its
/// `EINVAL`. The list is a `Con`/`Nil` chain of `U32`s, so each field is a
/// `.u32` or the one-field constructor a `Char` arrives in.
fn io_file_unlist(t: Term) ?[]const u8 {
    var n: usize = 0;
    var cur = t;
    while (true) switch (cur) {
        .ctr => |c| {
            if (c.tag == io_tag_nil and c.flds.len == 0) break;
            if (c.tag != io_tag_con or c.flds.len != 2) return null;
            if (io_eff_u32(c.flds[0], "bend: File.open_bytes takes a List of U32") > 0xFF) {
                return null;
            }
            n += 1;
            cur = c.flds[1];
        },
        else => return null,
    };
    const out = show_buf(n);
    if (out.len < n) return null;
    var at: usize = 0;
    cur = t;
    while (true) switch (cur) {
        .ctr => |c| {
            if (c.tag == io_tag_nil and c.flds.len == 0) break;
            out[at] = @intCast(io_eff_u32(c.flds[0], "bend: File.open_bytes takes a List of U32"));
            at += 1;
            cur = c.flds[1];
        },
        else => return null,
    };
    return out[0..at];
}

/// `open(2)` on a path term, answering `Done{handle}` or `Fail{(code, msg)}`.
/// `path` is the decoded bytes, `nul_code` the errno a NUL in them reports
/// (`EILSEQ`, the C lane's `io_nul`), and `bad` the errno a decode failure does
/// (`EINVAL`, the C lane's NULL buffer).
fn io_file_open_with(path: ?[]const u8, mode: Term, nul_code: u32) Term {
    const bytes = path orelse return io_res_fail(io_EINVAL);
    const m = io_eff_utf8_bytes(mode) orelse return io_res_fail(io_EINVAL);
    if (io_eff_has_nul(bytes) or io_eff_has_nul(m)) {
        return io_res_fail(nul_code);
    }
    const flags = io_file_mode(m) orelse return io_res_fail(io_EINVAL);
    // The path is already a materialised buffer, so one more byte can hold the
    // NUL the syscall wants; a path that already ends in one was refused above.
    const buf = show_buf(bytes.len + 1);
    if (buf.len < bytes.len + 1) return io_res_fail(io_EINVAL);
    @memcpy(buf[0..bytes.len], bytes);
    buf[bytes.len] = 0;
    const z: [*:0]const u8 = @ptrCast(buf.ptr);
    while (true) {
        const rc = std.posix.system.open(z, flags, 0o644);
        const e = std.posix.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return io_res_fail(@intFromEnum(e));
        return io_res_done(io_eff_hand(@intCast(rc)));
    }
}

/// `File.open(path, mode)`: the path as its UTF-8 bytes.
fn io_file_open_term(path: Term, mode: Term) Term {
    return io_file_open_with(io_eff_bytes(path), mode, io_EILSEQ);
}

/// `File.open_bytes(path, mode)`: the path as a `List<&2, U32>`, one byte per
/// value, so a name that is not UTF-8 opens.
fn io_file_open_bytes_term(path: Term, mode: Term) Term {
    return io_file_open_with(io_file_unlist(path), mode, io_EILSEQ);
}
