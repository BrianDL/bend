// Chan
// ====
//
// The channel family for the Zig target: `Chan.new`, `Chan.send`,
// `Chan.recv`, `Chan.try_send`, `Chan.try_recv` and `Chan.close`. `chan.c` is
// the definition — one row per channel (`ChanRow`), a FIFO of buffered values,
// and a ring of parked waiters — and `chan.js` is the same algorithm over JS
// objects. This file is that row and that FIFO, ported.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/chan.c` after its runtime. It declares no imports of its
// own — `std` and `builtin` are the runtime's — and it cannot be compiled as a
// module on its own.
//
// One writer for both target classes: there is nothing to import. A channel is
// a row of Terms and a queue, and both live in this module, so the native and
// `wasm32-freestanding` branches are the SAME code and a module that uses a
// channel still instantiates under the unchanged host in
// `tools/run_zig_wasm.mjs`. That is what makes this family tier A.
//
// What is translated, and what is NOT
// -----------------------------------
//
// Translated faithfully:
//
//   * `chan_open` — a row with `room` buffered slots, born shut-free, and
//     handed to the program as an opaque handle.
//   * `chan_link`/`chan_take` — the FIFO `chan.c` keeps: a node per buffered
//     value, appended at the tail, taken from the head, and the row's `size`
//     with it. `chan.c` stores the values as a two-Term ARR chain; here they
//     are a RING of `room` Term cells (`head`/`size`), which is the same queue
//     with the same order and no per-value block. The ring comes from the
//     runtime's PINNED region, so a value stored in it is never moved by a
//     release beside it and lives to the end of the entry, exactly as the C
//     lane's node does until its `heap_free`.
//   * `chan_put` — closed answers `Fail{v}`, a waiting receiver would be woken
//     with `Some{v}` and answered `Done{}`, room to spare buffers the value and
//     answers `Done{}`, and only a full buffer has to wait.
//   * `chan_get` — a buffered value answers `Some{v}` (waking a waiting sender
//     to refill, in `chan.c`), a waiting sender answers `Some{Done{}}`, a shut
//     and drained channel answers `None{}`, and only an empty open channel has
//     to wait.
//   * `chan_try` — `Ready{x}` for a value, `Wait{item}` when `ms` is 0, and a
//     park otherwise. `chan_shut` — every parked receiver answers `None{}` and
//     every parked sender `Fail{v}`, then the row stays shut.
//   * Ownership: a value moves INTO the ring (no retain) and moves OUT to the
//     receiver (no release), which is `chan.c`'s own rule — `chan_put` stores
//     `f[1]` without dropping it and `chan_take` copies the value out of the
//     node it frees. Nothing here is retained twice, so nothing here can be
//     released twice.
//
// NOT translated, and why: the PARK/WAKE half — `chan_park`, `chan_queue`,
// `chan_cut`, `chan_wake`, `chan_late`, the doubly linked waiter ring and the
// `try_` timers. `chan.c` parks a FIBER: the effect answers `IO_PARK` and the
// IO loop resumes it when a peer wakes it. This lane has neither a fiber nor a
// loop — `zig_call` emits the effect EAGERLY at the call site, with the
// continuation DROPPED (see the comment at the `ZIG_EFF` table), so there is no
// continuation here to park and nothing that could resume one. `effs/sleep.zig`
// records the same boundary for `IO.sleep` and answers it by blocking the one
// thread; a channel operation cannot, because the peer it waits for is the same
// thread. So an operation that would park is a NAMED FAIL-STOP
// (`ERR_CHAN_PARK`) instead of a silent wrong answer, and the buffered half of
// the family — every operation that `chan.c` answers WITHOUT parking — is
// exact. A program that only ever uses the buffer (`Chan.new(n)` with `n` at
// least as large as what it sends before it receives, which is what `IO.fork`
// builds: `Chan.new(A, 1)` and one send) runs to completion.
//
// The one shape difference the ABI forces: the handle. `chan.c` hands back a
// refcounted heap block, so a stale copy keeps the row alive and shut;
// `chan.js` hands back the row itself. A Zig `Term` has no place for an opaque
// pointer that a release could not see, so the handle is a `.u32` index into a
// static row table — the same opaque value to the program, which only ever
// passes it back to these six effects. Rows are never reclaimed, exactly as the
// C lane's `chan_open` never frees one, so a stale copy can only reach a row
// that is still that channel (shut, if it was closed), never a different one.

/// A channel: `room` buffered slots in a ring, and whether it is shut.
///
/// `chan.c`'s `ChanRow` also holds `wait` (the waiter ring) and `tail` (the
/// FIFO's last node); the ring makes `tail` the arithmetic in `chan_push`, and
/// `wait` is the half this lane cannot park — see the header.
const ChanRow = struct {
    /// Buffered slots, from the pinned region. Empty when `room` is 0.
    items: []Term = &.{},
    room: usize = 0,
    size: usize = 0,
    head: usize = 0,
    shut: bool = false,
    open: bool = false,
};

/// The channels one module can hold at once. `chan.c` takes its rows from the
/// native heap and never reuses one; a fixed table is the same "never reused",
/// bounded by this number instead of by memory. Past it `Chan.new` is a named
/// fail-stop rather than a wrapped index that would alias another channel.
const CHAN_ROWS: usize = 256;

var chan_rows: [CHAN_ROWS]ChanRow = @splat(.{});

const ERR_CHAN_HANDLE: []const u8 =
    "bend: Chan got a value that is not a channel handle";
const ERR_CHAN_ROWS: []const u8 =
    "bend: Chan.new past the module's channel table";
const ERR_CHAN_PARK: []const u8 =
    "bend: a Chan operation would block: this module has no scheduler to park it on";

/// `Some{v}` — `chan_some`.
fn chan_some(v: Term) Term {
    return zig_ctrn(io_tag_some, &.{v});
}

/// `None{}` — `chan_none`.
fn chan_none() Term {
    return zig_ctr_at(io_tag_none);
}

/// `Done{}` — `chan_done`.
fn chan_done() Term {
    return zig_ctrn(io_tag_done, &.{Term{ .unit = {} }});
}

/// `Fail{v}` — a closed channel's answer to a send.
fn chan_fail(v: Term) Term {
    return zig_ctrn(io_tag_fail, &.{v});
}

/// `Ready{x}` — a `try_` operation that did not have to wait.
fn chan_ready(v: Term) Term {
    return zig_ctrn(io_tag_ready, &.{v});
}

/// `Wait{rest}` — `chan_wait`: the payload for a receiver, `Unit{}` for a
/// sender, which is `chan.c`'s `TERM_HOLE` arm without the hole.
fn chan_wait(item: ?Term) Term {
    return zig_ctrn(io_tag_wait, &.{item orelse Term{ .unit = {} }});
}

/// `chan_open`: a row of `room` buffered slots, as an opaque handle.
fn chan_open(room: u32) Term {
    var i: usize = 0;
    while (i < CHAN_ROWS and chan_rows[i].open) : (i += 1) {}
    if (i == CHAN_ROWS) {
        @panic(ERR_CHAN_ROWS);
    }
    const cells = arena().alloc_pinned(room) catch @panic(ERR_HEAP);
    chan_rows[i] = .{
        .items = cells,
        .room = room,
        .size = 0,
        .head = 0,
        .shut = false,
        .open = true,
    };
    return Term{ .u32 = @intCast(i + 1) };
}

/// `chan_at`: the row a handle names. A handle this module did not hand out,
/// or one past the table, is a NAMED fail-stop — `chan.c` would read whatever
/// block the term pointed at.
fn chan_at(t: Term) *ChanRow {
    const h = switch (t) {
        .u32 => |n| n,
        .nat => |n| if (n <= std.math.maxInt(u32)) @as(u32, @intCast(n)) else @panic(ERR_CHAN_HANDLE),
        else => @panic(ERR_CHAN_HANDLE),
    };
    if (h == 0 or h > CHAN_ROWS) {
        @panic(ERR_CHAN_HANDLE);
    }
    const row = &chan_rows[h - 1];
    if (!row.open) {
        @panic(ERR_CHAN_HANDLE);
    }
    return row;
}

/// `chan_link`: append a value at the tail of the ring.
fn chan_push(row: *ChanRow, v: Term) void {
    row.items[(row.head + row.size) % row.room] = v;
    row.size += 1;
}

/// `chan_take`: the value at the head of the ring. `chan.c` also wakes a
/// parked sender here to refill the freed node; there are no parked waiters.
fn chan_take(row: *ChanRow) Term {
    const v = row.items[row.head];
    row.head = (row.head + 1) % row.room;
    row.size -= 1;
    return v;
}

/// `chan_put`: `Done{}` when the value was sent, `Fail{v}` when the channel is
/// shut, and null when it would park (a full buffer, or `room` 0 with nobody
/// waiting).
fn chan_put(row: *ChanRow, v: Term) ?Term {
    if (row.shut) {
        return chan_fail(v);
    }
    if (row.size < row.room) {
        chan_push(row, v);
        return chan_done();
    }
    return null;
}

/// `chan_get`: `Some{v}` for a buffered value, `None{}` when the channel is
/// shut and drained, and null when it would park.
fn chan_get(row: *ChanRow) ?Term {
    if (row.size > 0) {
        return chan_some(chan_take(row));
    }
    if (row.shut) {
        return chan_none();
    }
    return null;
}

/// `chan_try`: `Ready{x}` now, `Wait{item}` now when `ms` is 0, else the park
/// this lane cannot make.
fn chan_try(x: ?Term, item: ?Term, ms: u32) Term {
    if (x) |v| {
        return chan_ready(v);
    }
    if (ms == 0) {
        return chan_wait(item);
    }
    @panic(ERR_CHAN_PARK);
}

/// `chan_shut`: shut the row. Every parked waiter would answer `None{}` (a
/// receiver) or `Fail{v}` (a sender) here; there are no parked waiters.
fn chan_shut(row: *ChanRow) void {
    row.shut = true;
}

/// `Chan.new(-A, room)`.
fn io_chan_new_eff(room: Term) Term {
    return chan_open(io_eff_u32(room, "bend: Chan.new takes a U32 room"));
}

/// `Chan.send(-A, chan, value)`.
fn io_chan_send_eff(chan: Term, value: Term) Term {
    const row = chan_at(chan);
    return chan_put(row, value) orelse @panic(ERR_CHAN_PARK);
}

/// `Chan.recv(-A, chan)`.
fn io_chan_recv_eff(chan: Term) Term {
    const row = chan_at(chan);
    return chan_get(row) orelse @panic(ERR_CHAN_PARK);
}

/// `Chan.try_send(-A, chan, value, ms)`: `Ready{Done{}}`/`Ready{Fail{v}}` for
/// an answer that did not wait, `Wait{value}` for `ms` 0, else a park.
fn io_chan_try_send_eff(chan: Term, value: Term, ms: Term) Term {
    const row = chan_at(chan);
    return chan_try(chan_put(row, value), value,
        io_eff_u32(ms, "bend: Chan.try_send takes a U32 deadline"));
}

/// `Chan.try_recv(-A, chan, ms)`.
fn io_chan_try_recv_eff(chan: Term, ms: Term) Term {
    const row = chan_at(chan);
    return chan_try(chan_get(row), null,
        io_eff_u32(ms, "bend: Chan.try_recv takes a U32 deadline"));
}

/// `Chan.close(-A, chan)`: shut once, answer `Unit`. `chan.c` drops the
/// handle here; the row is the module's for the rest of the entry, so a stale
/// copy still finds the channel — shut, as it should be.
fn io_chan_close_eff(chan: Term) Term {
    const row = chan_at(chan);
    if (!row.shut) {
        chan_shut(row);
    }
    return Term{ .unit = {} };
}
