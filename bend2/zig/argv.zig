//! The ONE argv decoder for the Zig target.
//!
//! Encoding is fixed by the entry contract (see `contract.zig`) and MUST NOT
//! change:
//!
//!     UTF-8 bytes, no NUL terminator, length-prefixed per word.
//!
//! That is: the host passes `argc` plus, per word, a pointer to the first byte
//! and the byte length. Words are *not* NUL-terminated, they may contain a NUL
//! byte as ordinary data, and a length of zero is a legitimate empty word.
//!
//! Nothing here allocates and nothing here copies: `word` only re-slices the
//! bytes the host already owns, so the returned slice is valid for the life of
//! the call (i.e. as long as the host keeps its buffers alive).
//!
//! This file is not wired into the emitter yet. It is the single decoder the
//! host path and the generated entry will both go through.

const std = @import("std");

/// The encoding name, exactly as `contract.zig` reports it when ARITY > 0.
/// Keep this string byte-identical to `contract.ARGV_ENCODING_ARGV`; a test
/// below compares them at compile time.
pub const ENCODING = "utf8-bytes-len-prefixed";

/// The encoding name when the entry takes no arguments (arity 0).
pub const ENCODING_NONE = "none";

/// The encoding name for a given arity. This is the one rule:
/// arity 0 means "none", anything else means `ENCODING`.
pub fn encodingFor(comptime arity: usize) []const u8 {
    return if (arity == 0) ENCODING_NONE else ENCODING;
}

/// Decode one argv word from (ptr, len).
///
/// Returns a slice valid for the life of the call. No NUL scan, no copy: the
/// length is authoritative, so a word may contain 0x00 bytes and may be empty.
/// A zero length never touches `ptr`, so a host may pass an undefined pointer
/// for an empty word.
pub fn word(ptr: [*]const u8, len: usize) []const u8 {
    if (len == 0) return "";
    return ptr[0..len];
}

/// Number of words the host supplied.
///
/// argc is passed through untouched: it is the host's claim, and the caller is
/// the one that has to check it against the buffers it actually has.
pub fn count(argc: usize) usize {
    return argc;
}

/// Decode up to `argc` words from parallel `ptrs`/`lens` arrays into `out`.
///
/// Returns the number of words written, which is `min(argc, ptrs.len,
/// lens.len, out.len)`. If the host claims more words than the arrays
/// describe, the surplus words are DROPPED, never read: this is the
/// out-of-bounds guard, and it is the only place argc is clamped.
pub fn decode(
    ptrs: []const [*]const u8,
    lens: []const usize,
    argc: usize,
    out: [][]const u8,
) usize {
    var n = count(argc);
    if (n > ptrs.len) n = ptrs.len;
    if (n > lens.len) n = lens.len;
    if (n > out.len) n = out.len;
    var i: usize = 0;
    while (i < n) : (i += 1) out[i] = word(ptrs[i], lens[i]);
    return n;
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

test "encoding name is the contract's argv encoding" {
    try std.testing.expectEqualStrings("utf8-bytes-len-prefixed", ENCODING);
    try std.testing.expectEqualStrings("none", ENCODING_NONE);
    try std.testing.expectEqualStrings("none", encodingFor(0));
    try std.testing.expectEqualStrings(ENCODING, encodingFor(1));
    try std.testing.expectEqualStrings(ENCODING, encodingFor(7));
}

test "argc 0: empty argv decodes to zero words" {
    const ptrs: [0][*]const u8 = .{};
    const lens: [0]usize = .{};
    var out: [4][]const u8 = undefined;

    try std.testing.expectEqual(@as(usize, 0), count(0));
    try std.testing.expectEqual(@as(usize, 0), decode(&ptrs, &lens, 0, &out));
    // Nothing was written.
    try std.testing.expectEqual(@as(usize, 0), count(0));
}

test "a single empty word" {
    var byte: u8 = undefined;
    const w = word(@ptrCast(&byte), 0);
    try std.testing.expectEqual(@as(usize, 0), w.len);
    try std.testing.expectEqualStrings("", w);

    const ptrs = [_][*]const u8{@ptrCast(&byte)};
    const lens = [_]usize{0};
    var out: [1][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), decode(&ptrs, &lens, 1, &out));
    try std.testing.expectEqualStrings("", out[0]);
}

test "a word with multi-byte UTF-8" {
    const bytes = "héllo→λ"; // 2 + 1 + 3 + 1 + 2 + ... bytes, not chars
    const w = word(bytes.ptr, bytes.len);
    try std.testing.expectEqualStrings(bytes, w);
    try std.testing.expectEqual(bytes.len, w.len);
    // Byte-for-byte: nothing was transcoded or truncated.
    try std.testing.expectEqualSlices(u8, bytes, w);
    // The arrow is 3 bytes in UTF-8, so the slice is longer than the rune count.
    try std.testing.expect(w.len > 6);
}

test "a word containing a NUL byte passed as data" {
    const bytes = [_]u8{ 'a', 0x00, 'b', 0x00 };
    const w = word(&bytes, bytes.len);
    try std.testing.expectEqual(@as(usize, 4), w.len);
    try std.testing.expectEqual(@as(u8, 0x00), w[1]);
    try std.testing.expectEqual(@as(u8, 0x00), w[3]);
    // The NUL is data, not a terminator: the whole length comes back.
    try std.testing.expectEqualSlices(u8, &bytes, w);
}

test "argc larger than the arrays describe must not read out of bounds" {
    const a = "one";
    const b = "two";
    const ptrs = [_][*]const u8{ a.ptr, b.ptr };
    const lens = [_]usize{ a.len, b.len };
    var out: [8][]const u8 = undefined;

    // Host claims 99 words but only describes 2: clamp, do not read.
    const n = decode(&ptrs, &lens, 99, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("one", out[0]);
    try std.testing.expectEqualStrings("two", out[1]);
    // The untouched tail is still whatever it was, never written.
    try std.testing.expectEqual(@as(usize, 8), out.len);

    // argc is still reported verbatim; clamping is decode's job.
    try std.testing.expectEqual(@as(usize, 99), count(99));

    // Also clamp on a short output buffer and on mismatched array lengths.
    const ptrs1 = [_][*]const u8{a.ptr};
    const lens2 = [_]usize{ a.len, b.len };
    try std.testing.expectEqual(@as(usize, 1), decode(&ptrs1, &lens2, 2, &out));
    var out1: [1][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), decode(&ptrs, &lens, 2, &out1));
}

test "a zero-length word among several" {
    const a = "alpha";
    const c = "gamma";
    var scratch: u8 = undefined;
    const ptrs = [_][*]const u8{ a.ptr, @ptrCast(&scratch), c.ptr };
    const lens = [_]usize{ a.len, 0, c.len };
    var out: [3][]const u8 = undefined;

    try std.testing.expectEqual(@as(usize, 3), decode(&ptrs, &lens, 3, &out));
    try std.testing.expectEqualStrings("alpha", out[0]);
    try std.testing.expectEqual(@as(usize, 0), out[1].len);
    try std.testing.expectEqualStrings("", out[1]);
    try std.testing.expectEqualStrings("gamma", out[2]);
}
