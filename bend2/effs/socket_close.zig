// Socket
// ======
//
// `Socket.close` and `Listener.close` for the Zig target. `socket_close.c` and
// `listener_close.c` are the definitions, and each is the same two lines: close
// the descriptor a handle names, answer `Unit`, and ignore `close(2)`'s return —
// a close that fails has nothing left to close, and the JS lanes swallow the
// throw the same way.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig` and `effs/io_err.zig`. It
// declares no imports of its own, and it cannot be compiled as a module on its
// own.
//
// What differs from the C lane, and why: nothing observable. A socket and a
// listener are both a file descriptor, and a handle here is that descriptor as
// a `.u32` term (see `io_eff_hand`), so both closes are the one syscall the C
// lane makes.

/// `Socket.close(socket)`: close the descriptor, answer `Unit`.
fn io_socket_close_term(socket: Term) Term {
    _ = std.posix.system.close(io_eff_hand_fd(socket));
    return Term{ .unit = {} };
}

/// `Listener.close(listener)`: the same close on a listening socket.
fn io_listener_close_term(listener: Term) Term {
    _ = std.posix.system.close(io_eff_hand_fd(listener));
    return Term{ .unit = {} };
}
