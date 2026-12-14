//! The Zig target's ENTRY CONTRACT — the four values a host reads, and the
//! renderer that turns them into Zig source text for generated code.
//!
//! This file is a CONTRACT, not an implementation. It is deliberately not
//! wired into the emitter (`bend2/comp.ts`); job Z2 calls `render` and pastes
//! the result into generated code. Nothing here changes any test's result.
//!
//! The contract, in one place:
//!
//!   * the exported symbol is `bend_main` (`ENTRY`),
//!   * it takes `ARITY` arguments,
//!   * when `ARITY == 0` there is no argv at all and `ARGV_ENCODING` is
//!     `"none"`; when `ARITY > 0` argv is UTF-8 bytes, no NUL terminator,
//!     length-prefixed per word, and `ARGV_ENCODING` is
//!     `"utf8-bytes-len-prefixed"`,
//!   * the result is an `int` (`RESULT`).
//!
//! The argv decoder itself lives in `argv.zig`; the two encoding strings are
//! compared at compile time below, so a drift between them cannot compile.

const std = @import("std");
const argv = @import("argv.zig");

/// The exported symbol name. A host resolves exactly this.
pub const ENTRY = "bend_main";

/// Number of arguments the entry takes. 0 means "no argv".
pub const ARITY: usize = 0;

/// Encoding reported when `ARITY == 0`.
pub const ARGV_ENCODING_NONE = "none";

/// Encoding reported when `ARITY > 0`. Must stay byte-identical to
/// `argv.ENCODING`; the compile-time check below enforces it.
pub const ARGV_ENCODING_ARGV = "utf8-bytes-len-prefixed";

/// The argv encoding name, derived from `ARITY`. THE RULE: arity 0 -> "none",
/// arity > 0 -> "utf8-bytes-len-prefixed".
pub const ARGV_ENCODING = if (ARITY == 0) ARGV_ENCODING_NONE else ARGV_ENCODING_ARGV;

/// The result shape of the entry.
pub const RESULT = "int";

/// The signature a host links against, as source text. Text only: generated
/// code is what actually declares it.
pub const ENTRY_SIGNATURE_NO_ARGS = "export fn " ++ ENTRY ++ "() callconv(.c) c_int";

/// The argv-bearing signature, as source text.
pub const ENTRY_SIGNATURE_ARGS = "export fn " ++ ENTRY ++
    "(argc: c_int, argv: [*]const [*]const u8, lens: [*]const usize) callconv(.c) c_int";

/// The encoding name for a given arity. THE ONLY PLACE the arity rule lives.
pub fn argvEncoding(comptime arity: usize) []const u8 {
    return if (arity == 0) ARGV_ENCODING_NONE else ARGV_ENCODING_ARGV;
}

/// The result shape for a given shape name. `"int"` is the only shape today;
/// anything else is echoed verbatim so Z2 can pass a new shape through without
/// touching this file, and an empty shape is a compile error so a typo cannot
/// ship.
fn resultShape(comptime result_shape: []const u8) []const u8 {
    if (result_shape.len == 0) @compileError("contract.render: result_shape must not be empty");
    return result_shape;
}

/// Render the four contract values as Zig source text for generated code.
///
/// This is what Z2 calls: `contract.render(arity, "int")`. The output is a
/// fragment of `pub const` declarations, one per line, ending in a newline:
///
///     pub const ENTRY = "bend_main";
///     pub const ARITY: usize = 0;
///     pub const ARGV_ENCODING = "none";
///     pub const RESULT = "int";
pub fn render(comptime arity: usize, comptime result_shape: []const u8) []const u8 {
    // Bind the pieces at comptime so `comptimePrint` sees comptime-known args.
    const enc = comptime argvEncoding(arity);
    const res = comptime resultShape(result_shape);
    return std.fmt.comptimePrint(
        \\pub const ENTRY = "{s}";
        \\pub const ARITY: usize = {d};
        \\pub const ARGV_ENCODING = "{s}";
        \\pub const RESULT = "{s}";
        \\
    , .{ ENTRY, arity, enc, res });
}

/// Render the four values plus the exported entry signature the host links
/// against, as one source fragment. Optional for Z2; `render` is the contract.
pub fn renderWithEntry(comptime arity: usize, comptime result_shape: []const u8) []const u8 {
    const sig = if (arity == 0) ENTRY_SIGNATURE_NO_ARGS else ENTRY_SIGNATURE_ARGS;
    return std.fmt.comptimePrint("{s}\n{s};\n", .{ render(arity, result_shape), sig });
}

// ---------------------------------------------------------------------------
// drift guard: the encoding strings must be identical in both files.
// A mismatch is a compile error, not a test failure — build-obj catches it.
// ---------------------------------------------------------------------------

comptime {
    if (!std.mem.eql(u8, ARGV_ENCODING_ARGV, argv.ENCODING)) {
        @compileError("contract.ARGV_ENCODING_ARGV != argv.ENCODING (encoding drift)");
    }
    if (!std.mem.eql(u8, ARGV_ENCODING_NONE, argv.ENCODING_NONE)) {
        @compileError("contract.ARGV_ENCODING_NONE != argv.ENCODING_NONE (encoding drift)");
    }
    if (!std.mem.eql(u8, ARGV_ENCODING, argv.encodingFor(ARITY))) {
        @compileError("contract.ARGV_ENCODING != argv.encodingFor(ARITY) (encoding drift)");
    }
    // Force `render` to be instantiated so `zig build-obj` really checks it:
    // Zig is lazy, and an uninstantiated generic would compile no matter what.
    _ = render(ARITY, RESULT);
    _ = render(1, RESULT);
    _ = renderWithEntry(ARITY, RESULT);
}

// ---------------------------------------------------------------------------
// tests (not run by build-obj; run with `zig test bend2/zig/contract.zig`)
// ---------------------------------------------------------------------------

test "the four contract values" {
    try std.testing.expectEqualStrings("bend_main", ENTRY);
    try std.testing.expectEqual(@as(usize, 0), ARITY);
    try std.testing.expectEqualStrings("none", ARGV_ENCODING);
    try std.testing.expectEqualStrings("int", RESULT);
}

test "the arity rule" {
    try std.testing.expectEqualStrings("none", argvEncoding(0));
    try std.testing.expectEqualStrings("utf8-bytes-len-prefixed", argvEncoding(1));
    try std.testing.expectEqualStrings("utf8-bytes-len-prefixed", argvEncoding(9));
    try std.testing.expectEqualStrings(argv.ENCODING, argvEncoding(1));
}

test "render, arity 0" {
    const src = render(0, "int");
    try std.testing.expectEqualStrings(
        \\pub const ENTRY = "bend_main";
        \\pub const ARITY: usize = 0;
        \\pub const ARGV_ENCODING = "none";
        \\pub const RESULT = "int";
        \\
    , src);
}

test "render, arity > 0" {
    const src = render(3, "int");
    try std.testing.expectEqualStrings(
        \\pub const ENTRY = "bend_main";
        \\pub const ARITY: usize = 3;
        \\pub const ARGV_ENCODING = "utf8-bytes-len-prefixed";
        \\pub const RESULT = "int";
        \\
    , src);
    try std.testing.expect(std.mem.indexOf(u8, src, "utf8-bytes-len-prefixed") != null);
}
