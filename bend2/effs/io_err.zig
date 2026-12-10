// Effects: shared
// ===============
//
// The pieces every operating-system effect needs and none of them owns: the
// `u32` out of an effect argument, the bytes of a `String` argument, the two
// halves of a `Result`, and the message a failed syscall reports.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig` and before the effect that uses
// it, exactly as the C lane concatenates `effs/*.c` after its runtime. It
// declares no imports of its own — `std` and `builtin` are the runtime's — and
// it cannot be compiled as a module on its own.
//
// The four constructor tags it needs (`Done`, `Fail`, `Tuple`, and the
// `SNil`/`SCon` pair a String's bytes use) are the book's, which only the
// emitter knows, so `zig_eff_prelude()` prints them as the `io_tag_*` constants
// beside this file rather than passing them through every thunk.
//
// What differs from the C lane, and why:
//
//   * `strerror` is a TABLE, not a call. This lane links no libc — that is the
//     point of a native build with no `host.c` — and the C lane's message text
//     is exactly what a program prints when it matches on `Fail`. The table
//     holds the messages the effects below can produce, in the C library's own
//     words, with the platform's own NUMBER for each (several of these numbers
//     differ between Linux and macOS, and the C lane's message follows the
//     number). A code outside the table answers `Unknown error N`, which is
//     glibc's spelling for one.
//   * `io_eff_str` answers a `[]const u8` instead of C's `io_cbuf`/`io_cstr`
//     pair, because a Zig `String` term has two shapes here — a `.str` and the
//     `SNil`/`SCon` chain the emitter builds for a computed String — and both
//     have to become bytes before a syscall can see them. A `.str` is answered
//     as it is; a chain is measured and then materialised into one pinned arena
//     block, which is the `io_cbuf` half. `null` is the C lane's `NULL`: a
//     `Char` past 255 in a byte string, or a term that is not a String.

/// The `u32` an effect argument carries. `U32` arithmetic answers a `.u32`; a
/// `.nat` is the same number when it fits, and nothing else is.
fn io_eff_u32(t: Term, why: []const u8) u32 {
    return switch (t) {
        .u32 => |n| n,
        .nat => |n| if (n <= std.math.maxInt(u32))
            @as(u32, @intCast(n))
        else
            @panic(why),
        else => @panic(why),
    };
}

/// One constructor of one field: `Done{v}`, and the `Fail`/`Ok` shapes below.
fn io_eff_box(tag: u32, v: Term) Term {
    return zig_ctrn(tag, &.{v});
}

/// `Done{v}`: the success half of the `Result` an effect answers.
fn io_res_done(v: Term) Term {
    return io_eff_box(io_tag_done, v);
}

/// `Fail{(code, message)}`: the failure half, in the C lane's shape —
/// `io_fail` there is `io_box(e, CID(Fail), io_err(e, code, NULL))`, and
/// `io_err` is the `(code, strerror(code))` tuple.
fn io_res_fail(code: u32) Term {
    return io_eff_box(io_tag_fail, io_eff_pair(.{ .u32 = code },
        .{ .str = io_errno_text(code) }));
}

/// `(a, b)`: the `Tuple` the C lane's `io_tup` builds. Every effect that
/// threads a handle through its answer wraps it in one of these, so no failure
/// path can lose the handle.
fn io_eff_pair(a: Term, b: Term) Term {
    return zig_ctrn(io_tag_tuple, &.{ a, b });
}

/// The message a failed syscall reports, in the C library's words, for the
/// platform's own number. See the header for why this is a table.
fn io_errno_text(code: u32) []const u8 {
    const mac = builtin.os.tag == .macos;
    return switch (code) {
        0 => "Success",
        1 => "Operation not permitted",
        2 => "No such file or directory",
        3 => "No such process",
        4 => "Interrupted system call",
        5 => "Input/output error",
        6 => "No such device or address",
        7 => "Argument list too long",
        8 => "Exec format error",
        9 => "Bad file descriptor",
        10 => "No child processes",
        11 => if (mac) "Resource deadlock avoided" else "Resource temporarily unavailable",
        12 => "Cannot allocate memory",
        13 => "Permission denied",
        14 => "Bad address",
        16 => "Device or resource busy",
        17 => "File exists",
        18 => "Invalid cross-device link",
        19 => "No such device",
        20 => "Not a directory",
        21 => "Is a directory",
        22 => "Invalid argument",
        23 => "Too many open files in system",
        24 => "Too many open files",
        25 => "Inappropriate ioctl for device",
        26 => "Text file busy",
        27 => "File too large",
        28 => "No space left on device",
        29 => "Illegal seek",
        30 => "Read-only file system",
        31 => "Too many links",
        32 => "Broken pipe",
        33 => "Numerical argument out of domain",
        34 => "Numerical result out of range",
        35 => if (mac) "Resource temporarily unavailable" else "Resource deadlock would occur",
        36 => "File name too long",
        39 => if (mac) "Operation not supported on socket" else "Directory not empty",
        40 => if (mac) "Too many levels of symbolic links" else "Too many levels of symbolic links",
        43 => if (mac) "Protocol not supported" else "Identifier removed",
        47 => if (mac) "Address family not supported by protocol family" else "Address family not supported by protocol",
        48 => if (mac) "Address already in use" else "Address family not supported by protocol",
        49 => if (mac) "Can't assign requested address" else "Address already in use",
        51 => if (mac) "Network is unreachable" else "Protocol not available",
        54 => if (mac) "Connection reset by peer" else "Too many levels of symbolic links",
        57 => if (mac) "Socket is not connected" else "Invalid slot",
        60 => if (mac) "Operation timed out" else "Device not a stream",
        61 => if (mac) "Connection refused" else "No data available",
        62 => if (mac) "Too many levels of symbolic links" else "Timer expired",
        65 => if (mac) "No route to host" else "Structure needs cleaning",
        66 => if (mac) "Directory not empty" else "Illegal byte sequence",
        70 => if (mac) "Disc quota exceeded" else "Communication error on send",
        75 => if (mac) "Bad message" else "Value too large for defined data type",
        77 => if (mac) "No locks available" else "File descriptor in bad state",
        84 => if (mac) "Value too large for defined data type" else "Invalid or incomplete multibyte or wide character",
        88 => if (mac) "Operation not supported" else "Socket operation on non-socket",
        92 => if (mac) "Invalid or incomplete multibyte or wide character" else "Streams pipe error",
        93 => if (mac) "Protocol not supported" else "Protocol not supported",
        98 => if (mac) "Protocol wrong type for socket" else "Address already in use",
        99 => if (mac) "Protocol not available" else "Cannot assign requested address",
        101 => if (mac) "Protocol not supported" else "Network is unreachable",
        104 => if (mac) "Protocol wrong type for socket" else "Connection reset by peer",
        105 => if (mac) "Operation not supported on socket" else "No buffer space available",
        107 => if (mac) "Socket is not connected" else "Transport endpoint is not connected",
        110 => if (mac) "Protocol wrong type for socket" else "Connection timed out",
        111 => if (mac) "Connection refused" else "Connection refused",
        113 => if (mac) "No route to host" else "No route to host",
        128 => "Key has been revoked",
        129 => "Key was rejected by service",
        else => unknown: {
            const buf = show_buf(32);
            break :unknown std.fmt.bufPrint(buf, "Unknown error {d}", .{code}) catch
                "Unknown error";
        },
    };
}

/// The bytes a `String` term is made of. `bytes_only` is the difference between
/// the C lane's two decoders: `io_cbuf` refuses a `Char` past 255 (it is a BYTE
/// string — a file's name, a socket's payload) and `io_cstr` encodes the same
/// codepoint as UTF-8 (it is TEXT — what `IO.print` writes, what `File.write`
/// writes). A `.str` is answered in place; an `SNil`/`SCon` chain is
/// materialised into one pinned arena block, because the bytes have to outlive
/// the call — the term that carries them outlives it too.
fn io_eff_walk(t: Term, comptime bytes_only: bool) ?[]const u8 {
    if (t == .str) return t.str;
    var n: usize = 0;
    var cur = t;
    while (true) switch (cur) {
        .str => |s| {
            n += s.len;
            break;
        },
        .ctr => |c| {
            if (c.tag == io_tag_snil and c.flds.len == 0) break;
            if (c.tag != io_tag_scon or c.flds.len != 2) return null;
            const cp = io_char(c.flds[0]) catch return null;
            if (bytes_only and cp > 0xFF) return null;
            var buf: [4]u8 = undefined;
            n += io_utf8(cp, &buf);
            cur = c.flds[1];
        },
        else => return null,
    };
    const out = show_buf(n);
    if (out.len < n) return null;
    var at: usize = 0;
    cur = t;
    while (true) switch (cur) {
        .str => |s| {
            @memcpy(out[at..][0..s.len], s);
            at += s.len;
            break;
        },
        .ctr => |c| {
            if (c.tag == io_tag_snil and c.flds.len == 0) break;
            const cp = io_char(c.flds[0]) catch return null;
            at += io_utf8(cp, out[at..][0..4]);
            cur = c.flds[1];
        },
        else => return null,
    };
    return out[0..at];
}

/// The bytes of a `String` as `io_cbuf` gives them: one byte per value, and
/// `null` for a value past 255. A file's name and a socket's payload are bytes.
fn io_eff_bytes(t: Term) ?[]const u8 {
    return io_eff_walk(t, true);
}

/// The bytes of a `String` as `io_cstr` gives them: UTF-8, whatever the
/// codepoint. Text an effect writes is text.
fn io_eff_utf8_bytes(t: Term) ?[]const u8 {
    return io_eff_walk(t, false);
}

/// The same bytes with a NUL after them, for a path a syscall takes. A `String`
/// with a NUL of its own is refused by the caller (`io_eff_has_nul`), not here:
/// the C lane's `io_nul` check needs the term, and a kernel would read a prefix.
fn io_eff_cstr(t: Term) ?[:0]const u8 {
    const s = io_eff_utf8_bytes(t) orelse return null;
    const out = show_buf(s.len + 1);
    if (out.len < s.len + 1) return null;
    @memcpy(out[0..s.len], s);
    out[s.len] = 0;
    return out[0..s.len :0];
}

/// A handle — a `File`, a `Socket`, a `Listener` — as the `Term` an effect
/// threads through its answer. The C lane packs the `intptr_t` into a `TAG_PAK`
/// term (`io_hand`); here the handle IS a number that fits a `u32` (a file
/// descriptor, or a socket's), and the four handle types are LAWS — a program
/// cannot take one apart — so a `.u32` is the whole encoding and no tag is
/// needed. The effect that takes a handle back reads it with `io_eff_hand`.
fn io_eff_hand(fd: i64) Term {
    return .{ .u32 = @intCast(fd) };
}

/// The descriptor inside a handle term. A handle is only ever built by
/// `io_eff_hand`, so anything else is a broken program, not a value to
/// reinterpret.
fn io_eff_hand_fd(t: Term) i32 {
    return switch (t) {
        .u32 => |n| @intCast(n),
        .nat => |n| @intCast(n),
        else => @panic("bend: an effect was handed something that is not a handle"),
    };
}

// The errno values these effects report BY NAME, because a no-libc build has no
// `errno.h` and several of the numbers differ between Linux and macOS.
const io_EIO: u32 = 5;
const io_EEXIST: u32 = 17;
const io_EINVAL: u32 = 22;
const io_EOVERFLOW: u32 = if (builtin.os.tag == .macos) 84 else 75;
const io_EILSEQ: u32 = if (builtin.os.tag == .macos) 92 else 84;

/// Whether the bytes hold a NUL: the C lane's `io_nul`, which refuses such a
/// path with `EILSEQ` instead of letting the kernel read a prefix.
fn io_eff_has_nul(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, 0) != null;
}
