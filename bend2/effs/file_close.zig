// File
// ====
//
// `File.close` for the Zig target. `file_close.c` is the definition: it closes
// the descriptor and answers `Unit`, with no `Result` — a close that fails has
// nothing left to close, and `file_close.js` swallows the error the same way
// (`try { fs.closeSync } catch {}`).
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig` and `effs/io_err.zig`. It
// declares no imports of its own, and it cannot be compiled as a module on its
// own.
//
// What differs from `file_close.c`, and why: the `File.read_line` buffer that
// the C lane has to give back to a seekable file first does not exist here —
// this lane has no `read_line` buffer (see `effs/file_read.zig`) — so the close
// is the syscall and nothing else. The error is IGNORED, as the C lane ignores
// `close(2)`'s return and the JS lane ignores the throw.

/// `File.close(file)`: close the descriptor, answer `Unit`.
fn io_file_close_term(file: Term) Term {
    _ = std.posix.system.close(io_eff_hand_fd(file));
    return Term{ .unit = {} };
}
