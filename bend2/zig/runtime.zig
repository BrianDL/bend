//! Bend runtime for the Zig target: the primitives that emitted Zig code calls
//! into, ported from `RuntimeJs` (`RUNTIME` in `bend2/comp.ts`) with the same
//! observable semantics, plus a trampoline in place of tail calls.
//!
//! This is a library for `wasm32-freestanding`: no fds, no argv, no host, and no
//! OS allocator. It is deliberately small — the C runtime's bulk is its parallel
//! allocator, threads and GPU, none of which exist here, and `RuntimeJs` is 496
//! lines of JavaScript whose object model a native `Term` does not need.
//!
//! Memory is owned here, in three tiers (see "Memory" below):
//!
//!   * `Term.ctr` and `Term.clo` are VALUES, not pointers. A constructor node
//!     has a stable home the moment it is built, so nothing dangles when the
//!     building frame returns.
//!   * a constructor's FIELDS are the only thing that needs an owner, and they
//!     get one: a block of `Term` cells from the fixed heap, with a free list
//!     per block length so a search loop reuses cells instead of growing.
//!   * a zero-field constructor is comptime/static (`EMPTY_CTRS`): no cell, no
//!     owner needed.
//!
//! Exhaustion is a `Step.fail` (`.fail = ERR_HEAP`), never a panic and never
//! UB: the heap latches the failure and `run_loop` turns it into a fail-stop.
//!
//! `wasm32` has no tail calls (`@call(.always_tail)` refuses to compile for the
//! target, and the C runtime's `musttail` has no equivalent), so `run_loop` is
//! a `while` over `Step` that reuses one frame. A tail step never recurses; it
//! returns a `Step.tail` that the loop consumes. 1,000,000 consecutive tail
//! steps are covered by a test.
//!
//! Deliberately NOT ported, and why:
//!
//!   * `word_to_u32` / `u32_to_word` — they pack and unpack a U32 as a bit list
//!     because JS has no 32-bit integer type; `Term.u32` is already a `u32`, so
//!     there is no chain to walk and no chain to build.
//!   * `run_lib`'s arity wrapper — Zig defs have static arity, so the compiler
//!     knows how many arguments a function takes; there is nothing to curry.
//!   * `run_clo` — it wraps a JS function in an arrow so a self-jump does not
//!     re-enter the wrapper (`f.j`). `Clo` is already a bare function pointer
//!     plus an env, so no wrapper exists and `run_tail` needs no `f.j` check.
//!   * the printing effects, `cli` and `io_sys` — `io_print` is no longer an
//!     import: `bend2/effs/print.zig` is concatenated into the module by the
//!     emitter's prelude (see `zig_eff_prelude()`), the way the C lane
//!     concatenates `effs/print.c`, so a native build needs no host file for
//!     it. `io_print_err`, `io_write`, `io_random_u32`, `IO.now` and `IO.args`
//!     are compiled in the same way, from
//!     `bend2/effs/{print_err,write,random_u32,now,args}.zig`: each declares its
//!     OWN host import for the `wasm32-freestanding` class, so a native build
//!     needs no `host.c` for any of them either. The file, socket, process and
//!     thread effects need an operating system this target does not have.
//!   * `array_new` / `array_node` / `array_swap` allocation — the arena belongs
//!     to the emitter; this file only has the arithmetic and the checks.
//!   * `str_out` / `str_in` — JS's packed-Char replacement of lone surrogates
//!     is a property of its string representation; a Zig string is UTF-8 bytes
//!     and the encoder/decoder that owns that invariant is not in this file.
//!
//! Strings here are UTF-8 bytes, not JS's packed `Char` units: `char_len` reads
//! the UTF-8 lead byte width, which is the Zig target's equivalent of JS's
//! `codePointAt`-based width and is what the issue specifies.

const std = @import("std");

/// `os.tag` decides whether a fail-stop can write its text (see "Panic" below):
/// a freestanding module has no writer of its own, so the host's stderr lane is
/// the only place a message can go.
const builtin = @import("builtin");

/// The largest Nat: 2^48 - 1, the largest immediate the runtime holds.
pub const NAT_MAX: u64 = 281474976710655;

/// The deepest array block class: `d + lgs` may not exceed this.
pub const ARRAY_DEPTH_MAX: u32 = 31;

/// The fail-stop texts of `RuntimeJs`'s `ERRS`, verbatim from `comp.ts`.
pub const ERR_NAT_MAX: []const u8 = "bend: a Nat past the largest immediate 2^48-1";
pub const ERR_NAT_IN: []const u8 = "bend: expected a Nat host number: an integer from 0 to 2^53";
pub const ERR_ARRAY_DEPTH: []const u8 = "bend: an array past the deepest block class 31 (depth + log2 words per cell)";
pub const ERR_NUM_WIDE: []const u8 = "bend: a number whose decimal spelling is wider than the runtime's digit buffer";
pub const ERR_FAIL_STOP: []const u8 = "bend: runtime fail-stop";
pub const ERR_IO_NOT_STRING: []const u8 =
    "bend: io_bytes on a value that is not a String";
pub const ERR_ENTRY_NAT: []const u8 =
    "bend: main returned a Nat past the 32-bit exit code (2^32-1)";
pub const ERR_ENTRY_VALUE: []const u8 =
    "bend: main returned a value the u32 exit code cannot carry";

/// Every way a primitive here can fail. `RuntimeJs` throws the matching
/// `ERRS` text; the Zig target returns one of these and `err_text` names it.
pub const RuntimeError = error{
    /// `nat_chk` past `NAT_MAX`.
    NatPastMax,
    /// `nat_in` on a number that is not a Nat host number.
    NotAHostNat,
    /// `array_len` past `ARRAY_DEPTH_MAX`.
    ArrayTooDeep,
    /// `array_node_len` on halves of different length.
    ArrayNodeLenMismatch,
    /// `dec_of` on a double whose plain decimal needs more digits than `Dec`
    /// holds: a named failure, not a truncated spelling and not a trap.
    NumberTooWide,
    /// The fixed heap has no free block of the requested length.
    OutOfMemory,
    /// `io_bytes` on a term that is not a `String`.
    NotAString,
};

/// The fail-stop text of an error, as `RuntimeJs` would have thrown it.
pub fn err_text(e: anyerror) []const u8 {
    return switch (e) {
        error.NatPastMax => ERR_NAT_MAX,
        error.NotAHostNat => ERR_NAT_IN,
        error.ArrayTooDeep => ERR_ARRAY_DEPTH,
        error.NumberTooWide => ERR_NUM_WIDE,
        error.OutOfMemory => ERR_HEAP,
        error.NotAString => ERR_IO_NOT_STRING,
        else => ERR_FAIL_STOP,
    };
}

/// A runtime value. The tagged union is the deliberate choice: no pointer
/// tagging, no minimisation, no NaN boxing.
///
/// `ctr` and `clo` are INLINE. Bend's types are closed sums with statically
/// known fields, so a constructor is a value Zig can hold: `Ctr` is a `u32`
/// tag plus a slice, `Clo` is two pointers, and neither recurses by value.
/// This is what kills the dangling-constructor bug by construction — the node
/// no longer lives in the frame of whoever built it.
///
/// The pointers left inside a `Term` are a `Ctr`'s `flds` slice and a `Clo`'s
/// `env`, and both are owned by the heap below (or, for a zero-field
/// constructor or a zero-capture closure, are the empty rodata cell).
pub const Term = union(enum) {
    u32: u32,
    f32: f32,
    nat: u64,
    str: []const u8,
    ctr: Ctr,
    clo: Clo,
    /// A `Bend` `Array`: a contiguous slice of `Term`, owned by the heap. The
    /// tree (`ALeaf`/`ANode`) is not the lowering — the flat slice is, and
    /// `array_index` keeps the tree's `i & (len-1)` rule. Only the slice is
    /// owned, so a `Term` copied out of it needs no copy of its own.
    arr: []Term,
    unit: void,
};

/// A constructor: a tag and its fields. The fields are the only owned part.
pub const Ctr = struct { tag: u32, flds: []const Term };

/// A closure: a code pointer and the environment it closes over. `env` is a
/// heap block of `Term` captures (a slice's two words with no storage of its
/// own), one block per CREATION, never released eagerly — see `zig_clo_env`.
pub const Clo = struct {
    f: *const fn (*anyopaque, Term) anyerror!Step,
    env: *anyopaque,
    /// The number of `Term` captures in `env`, so the loop can give the
    /// block back once the closure has run and copied them out. Zero means
    /// `NO_ENV` (or a runtime-local closure), which is never released.
    env_len: usize = 0,
};

/// One step of a run: a value, a tail call to perform, or a fail-stop.
pub const Step = union(enum) {
    value: Term,
    tail: struct { f: Clo, x: Term },
    fail: []const u8,
};

/// `run_tail` hands the call back to the loop instead of making it.
///
/// `RuntimeJs` normalises the target here (`f.j?.f === f ? f.j : f`) because
/// `run_clo` wraps a function in an arrow; a `Clo` here is already the bare
/// pointer, so there is nothing to normalise.
pub fn run_tail(f: Clo, x: Term) Step {
    return .{ .tail = .{ .f = f, .x = x } };
}

/// The trampoline: `RuntimeJs`'s `while (r.$ === "$JMP") r = r.f(r.x)`, as a
/// `while` over one `Step`. One frame, however many tail steps, because wasm32
/// has no tail calls to lean on.
///
/// A heap that ran out mid-step latches the failure instead of panicking; the
/// next turn of the loop turns it into `.fail = ERR_HEAP`, so exhaustion is a
/// fail-stop the caller can observe, exactly like any other runtime error.
pub fn run_loop(first: Step) Step {
    var step = first;
    while (true) {
        switch (step) {
            .value, .fail => return step,
            .tail => |t| {
                step = t.f.f(t.f.env, t.x) catch |e| return .{ .fail = err_text(e) };
                // The closure copied its captures out of `env` before it
                // returned this step, so this owner is spent. A closure that
                // is shared has one owner per copy (`heap_retain`), and each
                // application spends exactly one of them.
                if (t.f.env_len > 0) {
                    const b: []const Term = @as([*]const Term,
                        @ptrCast(@alignCast(t.f.env)))[0..t.f.env_len];
                    arena().release(b);
                }
                if (arena().exhausted) {
                    return .{ .fail = arena().why orelse ERR_HEAP };
                }
            },
        }
    }
}

/// The `Term` a step settles on. A fail-stop has no term to hand back, so it
/// panics with the text `RuntimeJs` would have thrown; `.tail` cannot survive
/// `run_loop`.
///
/// The `.tail` arm is a NAMED panic, not `unreachable` (#66). `run_loop` cannot
/// return one — it loops on `.tail` until a value or a fail-stop — so reaching
/// here means `run_loop` itself was changed or a `Step` was built by hand. An
/// `unreachable` here would be a trap with no text, which cannot be told apart
/// from a genuine bug in the emitted program; the text can.
pub const ERR_TAIL_ESCAPED: []const u8 =
    "bend: a Step.tail survived run_loop (the trampoline did not follow it)";

pub fn run_val(first: Step) Term {
    return switch (run_loop(first)) {
        .value => |v| v,
        .fail => |m| @panic(m),
        .tail => @panic(ERR_TAIL_ESCAPED),
    };
}

/// A `Term` that is not a closure, applied as one — with no continuation on
/// the other side to hand its value to.
///
/// This is the shape behind `bend: runtime fail-stop`-class traps that named
/// nothing (#66): the emitter runs a tier-1 effect EAGERLY, so `IO.print`
/// answers `Term{ .unit = {} }`, and `base.bend`'s `IO.bind` then applies that
/// `Unit` as the `IO` it was supposed to be. Reading `.clo` off a `.unit` term
/// yields a garbage code pointer, and the call through it is a wasm trap with
/// no message at all — indistinguishable from a bug in the emitted code.
/// Naming it here turns the garbage call into a `.fail` that `run_val` panics
/// with, so the module carries the reason even though a freestanding panic has
/// no writer (see "Panic" below).
///
/// The case this names is now the NARROW one: neither side of the application
/// is a closure. An eager effect applied to its continuation is not an error
/// any more — see `run_clo` — so a test that used to die here on a `do` block
/// either runs or fails for a reason that names something else.
pub const ERR_NOT_CLO: []const u8 =
    "bend: applied a value that is not a function and had no continuation to hand it to";

/// Applying a `Term` that holds a closure: the environment comes out of the
/// `Term`, so the emitter never has to name `Clo` or reach inside the union.
///
/// A `Term` in any other arm is not a tail built from a nonexistent function
/// pointer. When the OTHER side is a closure, the application is the one
/// `base.bend`'s `IO.bind` writes: `m(kont)` where `kont = x => f(x)(k)`.
/// `m` is a tier-1 effect that already RAN, so it answers the value its lazy
/// twin would have passed to `kont`; handing that value to `kont` is exactly
/// the composition `IO.bind`/`IO.pure` describe, and it is what makes a `do`
/// block of eager effects sequence instead of failing on the first bind.
/// Nothing is called as code that was not one: `x` must be the closure.
///
/// With no closure on either side there is no value and no continuation, and
/// that is a named fail-stop (`ERR_NOT_CLO`), never a garbage call.
pub fn run_clo(f: Term, x: Term) Step {
    return switch (f) {
        .clo => |c| run_tail(c, x),
        else => switch (x) {
            .clo => |c| run_tail(c, f),
            else => .{ .fail = ERR_NOT_CLO },
        },
    };
}

// Panic
// =====

/// `std.debug.defaultPanic` is `@trap()` on `wasm32-freestanding`: it never
/// writes `msg`. Every named fail-stop in this file — `ERR_HEAP`,
/// `ERR_ENTRY_VALUE`, `err_text(e)`, `ERR_NOT_CLO` — therefore reached the host
/// as a bare `RuntimeError: unreachable`, which is exactly the "panic with no
/// text" #66 is about. The text is the whole point of naming a failure, so it
/// is written to the host's stderr lane before the trap.
///
/// `env.io_print_err` is reached through `@extern` rather than a top-level
/// `extern "env" fn io_print_err`, because this file must still link as a
/// native `zig test` root, where `std.debug.defaultPanic` does have a writer,
/// and because the emitted module DEFINES `io_print_err` (from
/// `bend2/effs/print_err.zig`, whose freestanding branch imports the same `env`
/// symbol): the `library_name` keeps this reference the IMPORT rather than a
/// call of that definition.
var panic_nl: [1]u8 = .{'\n'};

fn panic_with_text(msg: []const u8, first_trace_addr: ?usize) noreturn {
    if (comptime builtin.os.tag == .freestanding) {
        const host_err = @extern(*const fn ([*]const u8, usize) callconv(.c) void, .{
            .name = "io_print_err",
            .library_name = "env",
        });
        host_err(msg.ptr, msg.len);
        host_err(&panic_nl, 1);
        @trap();
    } else {
        std.debug.defaultPanic(msg, first_trace_addr);
    }
}

/// The root panic handler. The runtime is inlined into every emitted module,
/// so `@panic` in the runtime, in the emitter's prelude and in the emitted
/// program all land here: a named fail-stop says its name.
pub const panic = std.debug.FullPanic(panic_with_text);

// Memory
// ======

/// The fail-stop text of an exhausted heap.
pub const ERR_HEAP: []const u8 = "bend: the runtime heap is exhausted";

/// A block handed back twice. This is the failure MB-02 was: the region
/// rollback freed a block a live `Term` still pointed at, and the next release
/// pushed it a second time, so `free[n]` became a self-loop and two
/// constructors got the same cells. It is a NAMED fail-stop, never silent
/// corruption and never a panic.
pub const ERR_DOUBLE_FREE: []const u8 = "bend: a heap block released twice";

/// A retain of a block that is not live (never allocated, or already back on a
/// free list). A count cannot be bumped for a block nobody owns.
pub const ERR_RETAIN_DEAD: []const u8 = "bend: a heap block retained after it was released";

/// The most fields a block may hold and still be recycled. A longer block is
/// still allocated, and simply kept to the end of the program: a constructor
/// with more than this many fields is a record, not a search node.
pub const HEAP_MAX_FIELDS: usize = 32;

/// Cells in a block of `n` fields: the fields plus one HEADER cell that holds
/// the block's reference count. `Term.ctr.flds` is the slice AFTER the header,
/// so the count never moves when a field is read.
pub const HEAP_MAX_CELLS: usize = HEAP_MAX_FIELDS + 1;

/// The longest block (in cells) that is recycled. An Array's block is exactly
/// `2^d` fields, so this covers every array up to 2^12 elements; a longer one
/// is still allocated and released, and simply kept to the end of the entry.
pub const HEAP_MAX_RECYCLE: usize = 4096;

/// The cells a program's heap holds. `Term` is 16 bytes on `wasm32`, so this
/// is 8 MiB of static, zero-filled memory — no `page_allocator`, no `mmap`, no
/// host, which is the only kind of backing a `wasm32-freestanding` module can
/// have. Measured: the emitted module's linear memory is 9568256 bytes (146
/// wasm pages), heap plus `owned` plus the free lists plus the 1 MiB stack.
///
/// It is a heap, not a bump arena: `merkle` and `queens` each allocate far more
/// cells over a run than fit here at once, and they fit because cells come
/// back. A never-free arena sized for them would be hundreds of megabytes.
///
/// It is 1 << 19 rather than 1 << 16 because a `String` is a cons cell per
/// Char: MEASURED on `f32_read_long_invalid`, a chain built by
/// `SCon{digit, acc}` costs THREE cells (48 bytes) per Char — the node's two
/// fields plus its reference-count header, with the shared `Chr` amortised —
/// so its 100000-digit input needs 300000 cells and died at 21846 digits
/// against 65536. This is a representation being FITTED, not a leak being
/// hidden: the same test's peak is the size of its String, and the entry reset
/// still returns every cell (no test's `live` grew). 1 << 19 cells covers a
/// 174000-Char chain with the working set on top.
pub const HEAP_CELLS: usize = 1 << 19;

const NONE: usize = std.math.maxInt(usize);

/// A fixed heap of `Term` cells with one free list per block length, and a
/// reference count in each block's header cell.
///
/// Allocate: pop the free list for that exact cell count, else bump the
/// frontier; the header cell is written with count 1 and the cell index is
/// marked live in `owned`. Release: decrement, and at zero push the block on
/// the free list of its cell count and clear the mark. A block is never split
/// and never coalesced, so a block of `n` fields is interchangeable with any
/// other of `n` — which is all the emitter needs, because field counts are
/// static.
///
/// `owned` is one bit per cell, set exactly while the block that STARTS at
/// that cell is live. It is what makes a double release a named fail-stop:
/// `release` refuses a block whose bit is already clear, and `retain` refuses
/// one that was never live. Without it a double release would push the same
/// cell twice and `free[n]` would become a self-loop — the MB-02 corruption.
///
/// `live` counts live BLOCKS, not cells, so "no leak" is one integer: build a
/// structure, release it, and `live` is back to where it started.
pub const Heap = struct {
    cells: []Term,
    /// The bump frontier: cells below it have been handed out at least once.
    top: usize = 0,
    /// Cells pinned from the END of `cells`, a second frontier that grows down.
    /// A pinned block must outlive every release around it (a `show` result
    /// can be stored and read after its def returns), so it is above the
    /// frontier and carries no reference-count header: `release` cannot see
    /// it, and `reset` alone reclaims it.
    pin: usize = 0,
    /// `free[n]` is the head of the free list of `n`-CELL blocks (a block of
    /// `n - 1` fields plus its header), as a cell index; the head cell's
    /// `.nat` is the next index.
    free: [HEAP_MAX_RECYCLE + 1]usize = @splat(NONE),
    /// One bit per cell: set while the block starting at that cell is live.
    owned: [HEAP_CELLS / 8]u8 = @splat(0),
    live: usize = 0,
    peak: usize = 0,
    /// Set when an allocation could not be served. `run_loop` reads it.
    exhausted: bool = false,
    /// Why the last failure happened, when it was not the heap running dry.
    /// `run_loop` reports it as the fail-stop text; null means `ERR_HEAP`.
    why: ?[]const u8 = null,

    /// Latch a failure the caller cannot return as an error (an intrinsic
    /// template is an expression, not a `try`). `run_loop` turns it into
    /// `.fail`, so it is a fail-stop and never a panic.
    pub fn fail(self: *Heap, why: []const u8) void {
        self.exhausted = true;
        if (self.why == null) self.why = why;
    }

    /// `n` FIELD cells: the block is `n + 1` cells, the first of which is the
    /// reference-count header, and the returned slice starts after it.
    pub fn alloc(self: *Heap, n: usize) RuntimeError![]Term {
        if (n == 0) return &.{};
        const cells = n + 1;
        if (cells <= HEAP_MAX_RECYCLE) {
            const head = self.free[cells];
            if (head != NONE) {
                self.free[cells] = @intCast(self.cells[head].nat);
                self.cells[head] = .{ .nat = 1 };
                self.mark(head, true);
                self.note_alloc();
                return self.cells[head + 1 ..][0..n];
            }
        }
        if (self.top + cells > self.cells.len - self.pin) {
            self.fail(ERR_HEAP);
            return error.OutOfMemory;
        }
        const head = self.top;
        self.top += cells;
        self.cells[head] = .{ .nat = 1 };
        self.mark(head, true);
        self.note_alloc();
        return self.cells[head + 1 ..][0..n];
    }

    /// The cell index of a block's header, or null when `b` cannot be a block
    /// of this heap at all (an empty rodata slice, a pinned buffer, a slice of
    /// something else).
    fn header(self: *Heap, b: []const Term) ?usize {
        if (b.len == 0) return null;
        const at = @intFromPtr(b.ptr);
        const base = @intFromPtr(self.cells.ptr);
        if (at < base + @sizeOf(Term)) return null;
        const end = base + self.cells.len * @sizeOf(Term);
        if (at >= end) return null;
        const i = (at - base) / @sizeOf(Term);
        // the block must fit, and its header must be below the frontier: a
        // pinned buffer has no header and is never released or retained.
        if (i + b.len > self.cells.len) return null;
        if (i - 1 >= self.top) return null;
        return i - 1;
    }

    fn mark(self: *Heap, i: usize, live: bool) void {
        const bit: u8 = @as(u8, 1) << @intCast(i % 8);
        if (live) self.owned[i / 8] |= bit else self.owned[i / 8] &= ~bit;
    }

    fn is_marked(self: *Heap, i: usize) bool {
        const bit: u8 = @as(u8, 1) << @intCast(i % 8);
        return self.owned[i / 8] & bit != 0;
    }

    /// One more owner of this block. A block that is not live cannot gain an
    /// owner: that is a named fail-stop, not a bumped count on dead cells.
    ///
    /// A zero-length block is the comptime empty slice (`EMPTY_CTRS`, an
    /// empty array): it has no cells and no header, so it has no owner to
    /// count and retaining it is a no-op — not a `ERR_RETAIN_DEAD`, which is
    /// what a `+`-duplicated `True{}` would otherwise latch.
    pub fn retain(self: *Heap, b: []const Term) void {
        if (b.len == 0) return;
        const i = self.header(b) orelse {
            self.fail(ERR_RETAIN_DEAD);
            return;
        };
        if (!self.is_marked(i)) {
            self.fail(ERR_RETAIN_DEAD);
            return;
        }
        self.cells[i] = .{ .nat = self.cells[i].nat + 1 };
    }

    /// Give a FLAT block back — an Array's cells, or the `Allocator` face.
    /// Its cells are values, not owned fields, so only the block goes back.
    /// A zero-length block is the comptime empty slice and is not ours; a
    /// block past `HEAP_MAX_RECYCLE` cells is kept. The last owner puts the
    /// block on its free list; a block handed back once too often is REFUSED
    /// and latched as `ERR_DOUBLE_FREE`.
    pub fn release(self: *Heap, b: []const Term) void {
        self.release_block(b, false);
    }

    /// Give a constructor's field block back. Its fields are its OWN —
    /// `zig_ctrn` copies a `Term` into the block and the block takes that
    /// owner — so the LAST release takes them with it (MB-05: a field the
    /// emitter never names would otherwise be dropped without a release). A
    /// field a live local still names was RETAINED when it was lifted out
    /// (`zig_match`), so its count survives this and the local stays whole.
    pub fn release_owned(self: *Heap, b: []const Term) void {
        self.release_block(b, true);
    }

    fn release_block(self: *Heap, b: []const Term, owned: bool) void {
        if (b.len == 0) return;
        const i = self.header(b) orelse {
            self.fail(ERR_DOUBLE_FREE);
            return;
        };
        if (!self.is_marked(i)) {
            self.fail(ERR_DOUBLE_FREE);
            return;
        }
        const count = self.cells[i].nat;
        if (count > 1) {
            self.cells[i] = .{ .nat = count - 1 };
            return;
        }
        if (owned) for (b) |c| self.release_term(c);
        if (self.live > 0) self.live -= 1;
        self.mark(i, false);
        if (b.len + 1 > HEAP_MAX_RECYCLE) return;
        self.cells[i] = .{ .nat = @intCast(self.free[b.len + 1]) };
        self.free[b.len + 1] = i;
    }

    /// Release whatever a `Term` owns. A constructor's block takes its fields
    /// with it; an Array is one flat slice, so only its block goes back.
    pub fn release_term(self: *Heap, t: Term) void {
        switch (t) {
            .ctr => |c| self.release_owned(c.flds),
            .arr => |b| self.release(b),
            .clo => |c| if (c.env_len > 0) {
                const b: []const Term = @as([*]const Term,
                    @ptrCast(@alignCast(c.env)))[0..c.env_len];
                self.release(b);
            },
            else => {},
        }
    }

    /// A block whose bytes outlive the expression that asked for it: it grows
    /// down from the end of `cells`, above the frontier, so no `release` can
    /// leave a slice pointing at reclaimed memory. Only `reset` reclaims it —
    /// a deliberate leak within one entry, which is what a `show` buffer is.
    pub fn alloc_pinned(self: *Heap, n: usize) RuntimeError![]Term {
        if (n == 0) return &.{};
        if (self.top + self.pin + n > self.cells.len) {
            self.fail(ERR_HEAP);
            return error.OutOfMemory;
        }
        self.pin += n;
        const b = self.cells[self.cells.len - self.pin ..][0..n];
        self.note_alloc();
        return b;
    }

    /// Forget every live block. The emitted program calls this once per entry,
    /// so a second run in the same module starts from an empty heap.
    pub fn reset(self: *Heap) void {
        self.top = 0;
        self.pin = 0;
        self.free = @splat(NONE);
        self.owned = @splat(0);
        self.live = 0;
        self.peak = 0;
        self.exhausted = false;
        self.why = null;
    }

    fn note_alloc(self: *Heap) void {
        self.live += 1;
        if (self.live > self.peak) self.peak = self.live;
    }

    // An `Allocator`-shaped face: `alloc(Term, n)` / `free(block)` over a
    // `std.mem.Allocator`, so the heap composes with ordinary Zig code.
    // Alignment above `@alignOf(Term)` is refused rather than mis-served, and
    // `resize` only shrinks in place (the block classes are exact).

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc_bytes,
        .resize = resize_bytes,
        .remap = remap_bytes,
        .free = free_bytes,
    };

    fn cells_for(len: usize) usize {
        return (len + @sizeOf(Term) - 1) / @sizeOf(Term);
    }

    fn alloc_bytes(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        if (alignment.toByteUnits() > @alignOf(Term)) return null;
        const self: *Heap = @ptrCast(@alignCast(ctx));
        const b = self.alloc(cells_for(len)) catch return null;
        return @ptrCast(b.ptr);
    }

    fn resize_bytes(_: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        return cells_for(new_len) <= cells_for(memory.len);
    }

    fn remap_bytes(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        if (!resize_bytes(ctx, memory, alignment, new_len, ret)) return null;
        return memory.ptr;
    }

    fn free_bytes(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Heap = @ptrCast(@alignCast(ctx));
        const p: [*]Term = @ptrCast(@alignCast(memory.ptr));
        self.release(p[0..cells_for(memory.len)]);
    }

    /// This heap as a `std.mem.Allocator`.
    pub fn allocator(self: *Heap) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

var heap_cells: [HEAP_CELLS]Term = undefined;
var heap_state: Heap = .{ .cells = &heap_cells };

/// The program's heap. The emitted code is single-threaded (`wasm32` with no
/// threads), so one heap per module is the whole ownership story.
pub fn arena() *Heap {
    return &heap_state;
}

/// One program entry: the bump frontier is per-entry, not process-wide.
///
/// `reset` on the way in, so a host that calls `main` twice does not inherit
/// the first run's `top`, `free`, `live` or `exhausted`; `defer reset` on the
/// way out, so every exit path — a value, a fail-stop, a trap — leaves the
/// heap where the next entry expects to find it. Without the entry reset the
/// frontier only ever grows (MB-03).
///
/// Two counters are the entry's *report*, not its state, so they survive the
/// exit reset: `peak` (the high-water mark of this call) and
/// `exhausted`/`why` (whether this call ran out). They are cleared on the next
/// entry, so a host — and a leak measurement — can tell a call that needed 22
/// blocks from one that needed 32,770.
///
/// This does not release a block whose value is never matched: that is MB-03's
/// second cause (MB-04/MB-05) and it still shows up in `peak` within one call.
pub fn zig_entry(comptime body: fn () Term) Term {
    arena().reset();
    defer {
        const h = arena();
        const peak = h.peak;
        const exhausted = h.exhausted;
        const why = h.why;
        h.reset();
        h.peak = peak;
        h.exhausted = exhausted;
        h.why = why;
    }
    return body();
}

/// The entry's IO continuation: `IO.pure`'s `k`, which answers its argument.
///
/// `base.bend` writes an `IO(A)` as `@-R -> @k -> IO.OP<R>` and every
/// composition (`IO.pure`, `IO.bind`) ends by applying `k` to the value the
/// action produced. The entry is the outermost `k`: a host asked for a `u32`,
/// so the value the program's IO settles on is the entry's answer, and there
/// is nothing left to hand it to.
fn bend_entry_kont(_: *anyopaque, x: Term) anyerror!Step {
    return .{ .value = x };
}

/// How many continuation applications the entry drive may make before it calls
/// the program non-settling. A `do` block is one closure per statement plus the
/// lambdas the `IO` type itself adds, so this is far above any real program and
/// still a bound: a closure that answers itself is a named fail-stop, not a
/// hang.
pub const ENTRY_DRIVE_MAX: usize = 1 << 20;

pub const ERR_ENTRY_DRIVE: []const u8 =
    "bend: main's IO action did not settle: its continuation kept answering another closure";

/// DRIVE what `main` returned, the way the C and JS lanes drive it.
///
/// A `main` with an `IO` type answers an ACTION, not a value: the Zig lane
/// builds it as `zig_clo_env(...)`, which is `IO`'s continuation style, and
/// hands it back to the entry unapplied. The C and JS lanes apply it to the
/// runtime's continuation and run the result (`io_loop`, `io_run`); this is
/// that same application, with `run_clo` doing the applying — the mechanism
/// the emitted code already uses for `IO.bind`.
///
/// It is a LOOP rather than one application because the Zig lane keeps the
/// lambdas the lazy lanes elide: the erased `@-R` of `IO(A)` is a real closure
/// here, and every `IO.bind` continuation is one too. Each turn applies the
/// term to the entry continuation, so a layer that ignores its argument (the
/// erased one) costs a turn and a layer that is an action runs it. The loop
/// stops the moment the answer is no longer a closure — a value, which is what
/// the caller wants — and a term that is not a closure to begin with (a pure
/// `main`'s `u32`, `String`, tuple) is answered unchanged.
///
/// The caller MUST already be inside `zig_entry`: the drive allocates, and the
/// entry reset is what reclaims it.
pub fn bend_drive(v: Term) Term {
    var t = v;
    var steps: usize = 0;
    while (t == .clo) {
        if (steps == ENTRY_DRIVE_MAX) {
            @panic(ERR_ENTRY_DRIVE);
        }
        t = run_val(run_clo(t, .{ .clo = .{ .f = bend_entry_kont, .env = NO_ENV } }));
        steps += 1;
    }
    return t;
}

/// Free a value's block, and everything that block owns. The emitted code
/// calls this the moment a match has copied the fields out into locals: a Bend
/// value is linear, so a scrutinee is spent once it has been taken apart. A
/// field the arm never named goes with it (MB-05); a field it did name was
/// retained at the lift, so it outlives the block.
pub fn heap_release(t: Term) void {
    arena().release_term(t);
}

/// One more owner of a value's block: emitted where a value is COPIED into a
/// place that outlives the expression that produced it. The emitter is
/// deliberately conservative — a retain that is not needed costs a leak the
/// entry reset reclaims, while a missing one costs a use-after-free, and only
/// the first is recoverable.
pub fn heap_retain(t: Term) void {
    switch (t) {
        .ctr => |c| arena().retain(c.flds),
        .arr => |b| arena().retain(b),
        .clo => |c| if (c.env_len > 0) {
            const b: []const Term = @as([*]const Term,
                @ptrCast(@alignCast(c.env)))[0..c.env_len];
            arena().retain(b);
        },
        else => {},
    }
}

/// The largest tag `EMPTY_CTRS` covers.
pub const EMPTY_TAG_MAX: usize = 2048;

/// Every zero-field constructor, one per tag, at comptime: a `Bool`, a
/// `Stat0{}` and the like need no cell and no owner, so they never touch the
/// heap.
const EMPTY_CTRS: [EMPTY_TAG_MAX]Ctr = blk: {
    @setEvalBranchQuota(4 * EMPTY_TAG_MAX);
    var t: [EMPTY_TAG_MAX]Ctr = undefined;
    for (&t, 0..) |*c, i| c.* = .{ .tag = @intCast(i), .flds = &.{} };
    break :blk t;
};

/// A zero-field constructor by RUNTIME tag (a match arm's `Stat0{}`, whose tag
/// the emitter may only know at runtime). No allocation: the node is rodata.
pub fn zig_ctr_at(tag: u32) Term {
    if (tag >= EMPTY_TAG_MAX) return .{ .unit = {} };
    return .{ .ctr = EMPTY_CTRS[tag] };
}

/// A constructor built from runtime fields: the fields are COPIED into a heap
/// block, so the node outlives the frame that built it and the slice never
/// points at a stack temporary. A zero-field constructor takes the rodata one.
///
/// Exhaustion latches `exhausted`, which `run_loop` reports as `Step.fail`; a
/// body that is not a `run_loop` step has no error channel, so the latch is
/// also a **named panic**. It used to return `.unit`, which is a well-formed
/// Bend value in a *different* union arm — a later `.ctr` read then read the
/// zeroed payload as a `Ctr` and trapped out of bounds (MB-01), and a host
/// could not tell "out of heap" from "the program returned 0". A trap that
/// names its cause is the only acceptable failure here.
pub fn zig_ctrn(tag: u32, flds: []const Term) Term {
    if (flds.len == 0) return zig_ctr_at(tag);
    const owned = arena().alloc(flds.len) catch {
        arena().fail(ERR_HEAP);
        @panic(ERR_HEAP);
    };
    @memcpy(owned, flds);
    return .{ .ctr = .{ .tag = tag, .flds = owned } };
}

/// The environment of a closure that captured nothing: a documented null. A
/// synthesised zero-capture function ignores `env`, so this cell is never read
/// — but it is a real, aligned, zero-filled `Term`, so `Clo.env` is never
/// `undefined` and an accidental read is `.unit` rather than a dangling word.
var no_env_cell: Term = .{ .unit = {} };
pub const NO_ENV: *anyopaque = @ptrCast(&no_env_cell);

/// A closure whose environment is a FRESH heap block holding `flds` — MB-07.
///
/// The block is allocated exactly like a constructor's fields (`zig_ctrn`), so
/// two closures created at the same lambda site each get their own environment
/// instead of overwriting one mutable static box. The synthesised function
/// reads it as `[*]const Term`, so the block is a slice and nothing else.
///
/// The block is NEVER released eagerly. A `Clo` is not a value a `match`
/// consumes: it can be stored, copied, passed and applied many times, so no
/// point the emitter can see is its last use. Its lifetime is the entry, and
/// `zig_entry`'s `reset` reclaims it — a deliberate, documented leak within one
/// call, which is safe. A `heap_release` here would turn that leak into a
/// use-after-free.
///
/// A zero-capture closure takes `NO_ENV`, never `undefined`. Exhaustion does
/// not panic: it returns `.unit` and latches `exhausted`, like `zig_ctrn`.
pub fn zig_clo_env(f: *const fn (*anyopaque, Term) anyerror!Step, flds: []const Term) Term {
    if (flds.len == 0) return .{ .clo = .{ .f = f, .env = NO_ENV } };
    const owned = arena().alloc(flds.len) catch return .{ .unit = {} };
    @memcpy(owned, flds);
    return .{ .clo = .{ .f = f, .env = @ptrCast(owned.ptr), .env_len = flds.len } };
}

// Nat
// ===

/// Inclusive at the bound: `NAT_MAX` passes, `NAT_MAX + 1` fails.
pub fn nat_chk(n: u64) RuntimeError!u64 {
    if (n > NAT_MAX) return error.NatPastMax;
    return n;
}

/// A host number that is a Nat: an integer from 0 to 2^53, inclusive.
/// Non-integers, negatives and NaN are rejected.
pub fn nat_in(n: f64) RuntimeError!u64 {
    if (!(n == @trunc(n)) or n < 0 or n > 9007199254740992.0) return error.NotAHostNat;
    return @intFromFloat(n);
}

/// `(a / b, a % b)`, with `RuntimeJs`'s rule for zero: `(0, a)`, not an error.
///
/// Deviation: `RuntimeJs` computes `Math.trunc(a / b)` in f64, which can be off
/// by one when both operands are near 2^48 (the quotient then needs more than
/// 53 bits). Nats are real `u64`s here, so this divides exactly.
pub fn nat_divmod(a: u64, b: u64) struct { u64, u64 } {
    if (b == 0) return .{ 0, a };
    return .{ a / b, a % b };
}

/// `Nat.add`, with the same `NAT_MAX` fail-stop the C lane's `nat_chk` has.
/// A template is an expression, so a failure latches and `run_loop` reports it.
pub fn nat_add(a: Term, b: Term) Term {
    const n = nat_chk(zig_nat(a) +% zig_nat(b)) catch {
        arena().fail(ERR_NAT_MAX);
        return .{ .unit = {} };
    };
    return .{ .nat = n };
}

pub fn nat_mul(a: Term, b: Term) Term {
    const n = nat_chk(zig_nat(a) *% zig_nat(b)) catch {
        arena().fail(ERR_NAT_MAX);
        return .{ .unit = {} };
    };
    return .{ .nat = n };
}

/// `Nat.divmod` as the two-field `Sigma` the C lane builds: `(q, r)`, with the
/// `(0, a)` rule for a zero divisor.
pub fn nat_divmod_term(comptime tag: u32, a: Term, b: Term) Term {
    const qr = nat_divmod(zig_nat(a), zig_nat(b));
    return zig_ctrn(tag, &.{ .{ .nat = qr[0] }, .{ .nat = qr[1] } });
}

/// `Nat.double` is `Nat.add(n, n)` in both lanes — the C template is
/// `nat_chk(e, $0 + $0)` and the JS one `nat_chk($0 + $0)` — so it is one
/// addition of the whole 48-bit value, with the same `NAT_MAX` fail-stop.
///
/// The operand is read ONCE: a Nat here is a real `u64`, never an f64, so the
/// largest safe double (2^47 - 1 -> 2^48 - 2) keeps every bit. Doubling through
/// an f64 would lose the low bit past 2^53; Nats stop at 2^48 - 1, so the exact
/// answer is always representable, and the check fires only past `NAT_MAX`.
pub fn nat_double(t: Term) Term {
    const n = nat_chk(zig_nat(t) +% zig_nat(t)) catch {
        arena().fail(ERR_NAT_MAX);
        return .{ .unit = {} };
    };
    return .{ .nat = n };
}

/// `Nat.cmp`: `LT`/`EQ`/`GT` as the book's zero-field constructors, compared at
/// the full 48-bit width. Both operands are read once, and each is a `u64`, so
/// `2^48 - 2` and `2^48 - 1` stay distinct — the C lane's
/// `(($0 > $1) + ($0 >= $1))` and the JS lane's `cmp_new` agree on that.
///
/// The three tags are `comptime` because a zero-field constructor is static
/// rodata (`EMPTY_CTRS`): the emitter passes the book's `LT`/`EQ`/`GT` tags as
/// literal numbers, exactly as it passes `$T`/`$F` for a Bool.
pub fn nat_cmp_term(a: Term, b: Term,
    comptime lt: u32, comptime eq: u32, comptime gt: u32) Term {
    const x = zig_nat(a);
    const y = zig_nat(b);
    if (x < y) return zig_ctr(lt);
    if (x == y) return zig_ctr(eq);
    return zig_ctr(gt);
}

// F32
// ===

pub fn f32_bits(x: f32) u32 {
    return @bitCast(x);
}

pub fn f32_from_bits(u: u32) f32 {
    return @bitCast(u);
}

/// `Math.fround`: round a double to the nearest f32, ties to even. Values past
/// the f32 range become infinities; NaN stays NaN.
///
/// Deviation: `RuntimeJs`'s `f32_round` takes a *decimal text* and rounds it
/// once, because `Number()` has already gone through f64. Here the double is
/// the input and the text path is `f32_read` (and `f32_show`'s own parse),
/// both of which round a text to f32 correctly in one step.
pub fn f32_round(x: f64) f32 {
    if (std.math.isNan(x)) return std.math.nan(f32);
    return @floatCast(x);
}

/// The shortest decimal that reads back as `x`, spelled the way `RuntimeJs`
/// spells it: `nan`, `inf`, `-inf`, `0`, `-0` for the specials, otherwise
/// `String(Number(...))` of the shortest round-tripping decimal, so `0.1`,
/// `1e+30`, `1e-40`, `100`, `0.33333334`.
///
/// `buf` must hold at least 16 bytes (the longest f32 spelling is 13); a
/// shorter buffer yields an empty slice rather than a truncated number.
pub fn f32_show(buf: []u8, x: f32) []const u8 {
    if (std.math.isNan(x)) return "nan";
    if (std.math.isInf(x)) return if (x < 0) "-inf" else "inf";
    if (x == 0) return if (std.math.signbit(x)) "-0" else "0";
    const neg = x < 0;
    const a: f32 = @abs(x);
    var tmp: [24]u8 = undefined;
    // `RuntimeJs`: for p = 1..9, take the p-digit decimal of x, and stop at the
    // first p whose value reads back as x. `s` keeps the last attempt.
    var s: []const u8 = "nan";
    var p: u32 = 1;
    while (p <= 9) : (p += 1) {
        s = sig_digits_str(a, p, &tmp) catch |e| {
            // An f32's plain decimal never reaches `Dec`'s 64 digits, so this
            // is unreachable through `F32.show` — but it is a named fail-stop
            // rather than a panic if it ever is (MB-10).
            arena().fail(err_text(e));
            return buf[0..0];
        };
        const back = std.fmt.parseFloat(f32, s) catch continue;
        if (@as(u32, @bitCast(back)) == @as(u32, @bitCast(a))) break;
    }
    const total = s.len + @intFromBool(neg);
    if (buf.len < total) return buf[0..0];
    var o: usize = 0;
    if (neg) {
        buf[0] = '-';
        o = 1;
    }
    @memcpy(buf[o..][0..s.len], s);
    return buf[0..total];
}

/// `RuntimeJs`'s `f32_read`: optional whitespace, optional sign, then a decimal,
/// `inf`/`infinity` or `nan` (case-insensitive), and nothing after it. `null`
/// when it does not parse; `inf*` reads as an infinity.
pub fn f32_read(s: []const u8) ?f32 {
    var i: usize = 0;
    while (i < s.len and is_space(s[i])) i += 1;
    const start = i;
    var neg = false;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) {
        neg = s[i] == '-';
        i += 1;
    }
    const rest = s[i..];
    if (eq_ignore_case(rest, "inf") or eq_ignore_case(rest, "infinity")) {
        return if (neg) -std.math.inf(f32) else std.math.inf(f32);
    }
    if (eq_ignore_case(rest, "nan")) return std.math.nan(f32);
    var int_digits: usize = 0;
    while (i < s.len and is_digit(s[i])) : (i += 1) int_digits += 1;
    var frac_digits: usize = 0;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and is_digit(s[i])) : (i += 1) frac_digits += 1;
    }
    if (int_digits == 0 and frac_digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        var exp_digits: usize = 0;
        while (i < s.len and is_digit(s[i])) : (i += 1) exp_digits += 1;
        if (exp_digits == 0) return null;
    }
    if (i != s.len) return null;
    // `std.fmt.parseFloat` rounds a text to f32 correctly in one step, which is
    // exactly what `RuntimeJs`'s text-based `f32_round` does.
    return std.fmt.parseFloat(f32, s[start..]) catch null;
}

/// `F32.read` over a `String` Term: `Some{f32}` when the whole text parses,
/// `None{}` otherwise, which is the C lane's `f32_read` (strtof plus a
/// whole-text check) and the JS lane's anchored regex.
///
/// A `String` has TWO shapes here, so both are read: a `.str` is already UTF-8
/// bytes, and an `SNil`/`SCon` chain is encoded into a temporary arena block
/// (a String's Chars are CODEPOINTS) that is released before returning — the
/// parse copies nothing out. `some`/`none` are the book's `Maybe` tags, passed
/// by the emitter; `s0`/`scon` are `SNil`/`SCon`, as for the other String ops.
pub fn f32_read_term(t: Term, s0: u32, scon: u32,
    comptime some: u32, comptime none: u32) Term {
    const v = f32_read_string(t, s0, scon) orelse return zig_ctr(none);
    return zig_ctrn(some, &.{.{ .f32 = v }});
}

/// The parse behind `f32_read_term`, over either String shape. A heap failure
/// has already latched `ERR_HEAP` (`alloc` does it), so the `null` it can
/// return here is never a plausible "did not parse" in a run that continues.
fn f32_read_string(t: Term, s0: u32, scon: u32) ?f32 {
    switch (t) {
        .str => |s| return f32_read(s),
        else => {},
    }
    var n: usize = 0;
    var count = StrCur{ .cur = t, .s0 = s0, .scon = scon };
    while (count.next()) |_| n += 1;
    if (n == 0) return f32_read("");
    // Four bytes is the widest UTF-8 encoding of one Char, plus the cell rounding.
    const cells = (n * 4 + @sizeOf(Term) - 1) / @sizeOf(Term);
    const blk = arena().alloc(cells) catch return null;
    defer arena().release(blk);
    const buf = std.mem.sliceAsBytes(blk);
    var at: usize = 0;
    var cur = StrCur{ .cur = t, .s0 = s0, .scon = scon };
    while (cur.next()) |cp| {
        const c: u21 = if (cp < 0x110000 and (cp < 0xD800 or cp > 0xDFFF))
            @intCast(cp) else 0xFFFD;
        at += std.unicode.utf8Encode(c, buf[at..][0..4]) catch 0;
    }
    return f32_read(buf[0..at]);
}

/// `F32.mod`: C's `fmod` and JS's `%` — the remainder takes the sign of the
/// DIVIDEND, so `-7.5 mod 2 = -1.5` and `7.5 mod -2 = 1.5`. Zig's `@rem` on
/// floats is exactly `fmod`; `@mod` is the floor-mod (sign of the divisor) that
/// would answer `0.5 -0.5 0.5` and is NOT what either lane does.
pub fn f32_mod(a: f32, b: f32) f32 {
    return @rem(a, b);
}

/// `F32.pow`: IEEE `pow`, which is what the C lane's `pow` is and what the JS
/// lane's `Math.pow` is corrected to be — `pow(1, y) = 1` for every `y`,
/// `pow(-1, ±inf) = 1`, and `pow(0, 0) = 1`. `std.math.pow` carries the same
/// special cases (`y == 0` and `x == 1` first), and `f32` throughout, so
/// `4^0.5 = 2`, `2^0.5 = 1.4142135` and `0^0 = 1`.
pub fn f32_pow(a: f32, b: f32) f32 {
    return std.math.pow(f32, a, b);
}

fn is_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0b or c == 0x0c or c == '\r';
}

fn is_digit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn eq_ignore_case(s: []const u8, lower: []const u8) bool {
    if (s.len != lower.len) return false;
    for (s, lower) |c, l| {
        if (std.ascii.toLower(c) != l) return false;
    }
    return true;
}

/// `x = m * 2^e`, exactly, for a finite positive f32.
const Exact = struct { m: u512, e: i32 };

fn exact_parts(x: f32) Exact {
    const bits: u32 = @bitCast(x);
    const biased: u32 = (bits >> 23) & 0xff;
    const frac: u32 = bits & 0x7fffff;
    if (biased == 0) return .{ .m = frac, .e = -149 };
    return .{ .m = frac | 0x800000, .e = @as(i32, @intCast(biased)) - 150 };
}

fn pow2(n: u32) u512 {
    return @as(u512, 1) << @intCast(n);
}

fn pow5(n: u32) u512 {
    var r: u512 = 1;
    var i: u32 = 0;
    while (i < n) : (i += 1) r *= 5;
    return r;
}

/// `round(x / 10^k)`, ties away from zero, in exact integer arithmetic: `x` is
/// `m * 2^e`, so the quotient is `m * 2^(e-k) / 5^k`, and `u512` holds every
/// numerator and denominator an f32 can produce (the widest is `5^53 * 2^211`).
fn round_scaled(x: f32, k: i32) u512 {
    const ex = exact_parts(x);
    var num: u512 = ex.m;
    var den: u512 = 1;
    const shift: i32 = ex.e - k;
    if (shift >= 0) num *= pow2(@intCast(shift)) else den *= pow2(@intCast(-shift));
    if (k >= 0) den *= pow5(@intCast(k)) else num *= pow5(@intCast(-k));
    return (2 * num + den) / (2 * den);
}

/// The p-significant-digit decimal of `a` (`> 0`), spelled as `RuntimeJs`
/// spells it: `Number(x.toExponential(p - 1))` then `String(...)`.
fn sig_digits_str(a: f32, p: u32, out: *[24]u8) RuntimeError![]const u8 {
    // floor(log10 a) + 1, from the shortest spelling of a.
    const head = try dec_of(@as(f64, a));
    var k: i32 = head.n - @as(i32, @intCast(p));
    var d = round_scaled(a, k);
    const lo = pow10(p - 1);
    const hi = pow10(p);
    // Normalise to exactly p digits: rounding may carry into a new power of ten
    // (9.99 -> 10) and the log10 estimate may sit one out.
    while (d >= hi) {
        d /= 10;
        k += 1;
    }
    while (d < lo and d != 0) {
        d *= 10;
        k -= 1;
    }
    var dbuf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&dbuf, "{d}", .{d}) catch unreachable;
    var tbuf: [48]u8 = undefined;
    const text = std.fmt.bufPrint(&tbuf, "{s}e{d}", .{ digits, k }) catch unreachable;
    const val = std.fmt.parseFloat(f64, text) catch unreachable;
    return js_num_str(val, out);
}

fn pow10(n: u32) u512 {
    var r: u512 = 1;
    var i: u32 = 0;
    while (i < n) : (i += 1) r *= 10;
    return r;
}

/// A double's shortest round-tripping digits, as ECMA-262's `Number::toString`
/// sees them: `value = digits * 10^(n - digits.len)`, `n` the point position.
const Dec = struct {
    neg: bool,
    digits: [64]u8,
    len: usize,
    n: i32,
};

fn dec_of(d: f64) RuntimeError!Dec {
    // Zig's `{d}` prints the shortest digits that read back as `d`, in plain
    // decimal — never an exponent — which is the one thing needed here. A
    // formatting failure is a NAMED failure, not `unreachable`: a panic is not
    // a deliverable answer (MB-10).
    var plain_buf: [400]u8 = undefined;
    const plain = std.fmt.bufPrint(&plain_buf, "{d}", .{d}) catch return error.NumberTooWide;
    var out = Dec{ .neg = false, .digits = undefined, .len = 0, .n = 0 };
    var i: usize = 0;
    if (i < plain.len and (plain[i] == '-' or plain[i] == '+')) {
        out.neg = plain[i] == '-';
        i += 1;
    }
    var point: usize = 0;
    var seen_point = false;
    var nd: usize = 0;
    while (i < plain.len) : (i += 1) {
        const c = plain[i];
        if (c == '.') {
            seen_point = true;
            point = nd;
            continue;
        }
        // `{d}` of an f64 can spell more digits than `Dec` holds (a subnormal
        // double's plain decimal is 300+ characters). A value that does not fit
        // is a named failure — never a truncation, never an out-of-bounds write.
        if (nd >= out.digits.len) return error.NumberTooWide;
        out.digits[nd] = c;
        nd += 1;
    }
    if (!seen_point) point = nd;
    // Strip leading zeros, moving the point with them.
    var lead: usize = 0;
    while (lead + 1 < nd and out.digits[lead] == '0') lead += 1;
    const n: i32 = @as(i32, @intCast(point)) - @as(i32, @intCast(lead));
    // Strip trailing zeros: they carry no information in a shortest spelling.
    while (nd > lead + 1 and out.digits[nd - 1] == '0') nd -= 1;
    const len = nd - lead;
    var j: usize = 0;
    while (j < len) : (j += 1) out.digits[j] = out.digits[lead + j];
    out.len = len;
    out.n = n;
    return out;
}

/// `String(d)` for a finite non-zero double: ECMA-262 `Number::toString`, the
/// spelling `RuntimeJs` inherits from JavaScript.
fn js_num_str(d: f64, out: []u8) RuntimeError![]const u8 {
    const dec = try dec_of(d);
    const digits = dec.digits[0..dec.len];
    const k: i32 = @intCast(dec.len);
    const n = dec.n;
    var o: usize = 0;
    if (dec.neg) {
        out[o] = '-';
        o += 1;
    }
    if (k <= n and n <= 21) {
        @memcpy(out[o..][0..digits.len], digits);
        o += digits.len;
        var z: i32 = n - k;
        while (z > 0) : (z -= 1) {
            out[o] = '0';
            o += 1;
        }
    } else if (0 < n and n <= 21) {
        const cut: usize = @intCast(n);
        @memcpy(out[o..][0..cut], digits[0..cut]);
        o += cut;
        out[o] = '.';
        o += 1;
        @memcpy(out[o..][0 .. digits.len - cut], digits[cut..]);
        o += digits.len - cut;
    } else if (-6 < n and n <= 0) {
        out[o] = '0';
        o += 1;
        out[o] = '.';
        o += 1;
        var z: i32 = -n;
        while (z > 0) : (z -= 1) {
            out[o] = '0';
            o += 1;
        }
        @memcpy(out[o..][0..digits.len], digits);
        o += digits.len;
    } else {
        out[o] = digits[0];
        o += 1;
        if (digits.len > 1) {
            out[o] = '.';
            o += 1;
            @memcpy(out[o..][0 .. digits.len - 1], digits[1..]);
            o += digits.len - 1;
        }
        out[o] = 'e';
        o += 1;
        const e = n - 1;
        out[o] = if (e < 0) '-' else '+';
        o += 1;
        var ebuf: [8]u8 = undefined;
        const es = std.fmt.bufPrint(&ebuf, "{d}", .{@abs(e)}) catch unreachable;
        @memcpy(out[o..][0..es.len], es);
        o += es.len;
    }
    return out[0..o];
}

// String
// ======

/// The UTF-8 width of the Char starting at `at`: 1, 2, 3 or 4 bytes. A
/// continuation byte, an invalid lead or a position at (or past) the end steps
/// one byte, so a scan always advances and never runs off the slice.
pub fn char_len(s: []const u8, at: usize) usize {
    if (at >= s.len) return 1;
    const b = s[at];
    if (b < 0x80) return 1;
    if (b < 0xc0) return 1;
    if (b < 0xe0) return 2;
    if (b < 0xf0) return 3;
    if (b < 0xf8) return 4;
    return 1;
}

/// `s` contains `p`, where a match may only START at a Char boundary: the scan
/// steps by `char_len`, never by one byte. An empty `p` matches.
pub fn string_contains(s: []const u8, p: []const u8) bool {
    var at: usize = 0;
    while (at <= s.len) {
        if (std.mem.startsWith(u8, s[at..], p)) return true;
        at += char_len(s, at);
    }
    return false;
}

// String intrinsics
// -----------------
// `String.append`/`eq`/`length`/`contains` are `base.bend` defs the C and JS
// lanes run (the JS lane natively, on its own string), and the Zig lane routes
// to the four functions below instead. A `String` has TWO shapes here, so
// every one of them walks both:
//
//   * a `.str` — a literal that did not desugar, a host edge, or a `show`
//     result (`zig_str(u32_show(...))`);
//   * the `SNil`/`SCon` chain the emitter builds for a computed `String`
//     (`zig_ctrn`), whose heads are `Chr{u32}` Chars carrying CODEPOINTS.
//
// `s0`/`scon`/`chr` are the book's three constructor tags, which only the
// emitter knows; it passes them in, exactly as it does for `io_bytes`.

/// A cursor over a `String` Term, one Char at a time. `next` yields the
/// codepoint at the cursor and advances one Char, or null at the end. A mixed
/// chain — a `.str` hanging off a `SCon` tail, which `String.append` can leave
/// behind — reads through too, because each step switches on the shape again.
///
/// A node that is neither shape ends the walk: a well-typed Bend program cannot
/// hand a `String` intrinsic anything else, and the linear `String` defs in
/// `base.bend` all end in `SNil`.
const StrCur = struct {
    cur: Term,
    at: usize = 0,
    s0: u32,
    scon: u32,

    fn next(self: *StrCur) ?u32 {
        switch (self.cur) {
            .str => |s| {
                if (self.at >= s.len) return null;
                // `char_len` always steps at least one byte, so an invalid
                // lead byte or a truncated Char decodes to U+FFFD and the
                // scan still terminates (the rule `string_contains` uses).
                const n = char_len(s, self.at);
                const end = @min(self.at + n, s.len);
                const cp = std.unicode.utf8Decode(s[self.at..end]) catch 0xFFFD;
                self.at = end;
                return cp;
            },
            .ctr => |c| {
                if (c.tag == self.s0) return null;
                if (c.tag != self.scon or c.flds.len != 2) return null;
                const cp = io_char(c.flds[0]) catch return null;
                self.cur = c.flds[1];
                self.at = 0;
                return cp;
            },
            else => return null,
        }
    }
};

/// Add every Char of `t` to the `SNil`/`SCon` chain under construction:
/// `first` is the chain's head (null while it is still empty) and `tail` is the
/// field slice of the node built LAST, whose second field is the hole the
/// caller fills with whatever follows.
///
/// The hole is written through `alloc`'s MUTABLE slice. The node was built by
/// this call and no other Term can see it yet, and a live block is never
/// recycled, so filling it after the walk is safe — and it means the walk
/// needs no buffer of the whole String and no recursion over its length.
///
/// False is heap exhaustion: `alloc` has already latched it.
fn str_push_all(t: Term, first: *?Term, tail: *?[]Term,
    s0: u32, scon: u32, chr: u32) bool {
    var cur = StrCur{ .cur = t, .s0 = s0, .scon = scon };
    while (cur.next()) |cp| {
        const flds = arena().alloc(2) catch return false;
        flds[0] = zig_ctrn(chr, &.{.{ .u32 = cp }});
        flds[1] = .{ .unit = {} };
        const node = Term{ .ctr = .{ .tag = scon, .flds = flds } };
        if (tail.*) |f| f[1] = node else first.* = node;
        tail.* = flds;
    }
    return true;
}

/// `String.append`: `a`'s Chars followed by `b`'s — `base.bend`'s
/// `SCon{h, String.append(t, b)}`, iteratively.
///
/// The answer is ONE pinned UTF-8 block (a `.str`), not a chain.
///
/// Why: a chain costs 5 cells per Char (`SCon` 3 + `Chr` 2 = 80 bytes), so a
/// 2^21-Char text is 160 MiB — no wasm module can carry that, and
/// `string_contains_long` died one-twentieth of the way in. A UTF-8 block is
/// one byte per Char for ASCII (2 MiB here), and it is also the shape the
/// other lanes' `String` is.
///
/// The match emission converts a String scrutinee with `str_chain_term` before
/// `switch (x.ctr.tag)`, so a `.str` answer is still readable by every
/// `base.bend` def that `match`es `SCon{h, t}`/`SNil`.
///
/// Ownership: NOTHING is released. `a` can share its cells with another owner
/// (a `String.drop` tail does) and `b` is the caller's linear owner, but the
/// answer borrows from neither: the block is `alloc_pinned`, above the
/// frontier, so a `heap_release` cannot reach it and only `zig_entry`'s reset
/// reclaims it — the documented second rule, the same trade `zig_str` and
/// `show_buf` make.
pub fn string_append(a: Term, b: Term, s0: u32, scon: u32, chr: u32) Term {
    _ = chr;
    var n: usize = 0;
    var ca = StrCur{ .cur = a, .s0 = s0, .scon = scon };
    while (ca.next()) |cp| n += utf8_size(cp);
    var cb = StrCur{ .cur = b, .s0 = s0, .scon = scon };
    while (cb.next()) |cp| n += utf8_size(cp);
    if (n == 0) return .{ .str = "" };
    const buf = show_buf(n);
    if (buf.len < n) return .{ .unit = {} };
    var at: usize = 0;
    var wa = StrCur{ .cur = a, .s0 = s0, .scon = scon };
    while (wa.next()) |cp| at += io_utf8(cp, buf[at..]);
    var wb = StrCur{ .cur = b, .s0 = s0, .scon = scon };
    while (wb.next()) |cp| at += io_utf8(cp, buf[at..]);
    return .{ .str = buf[0..at] };
}

/// The number of UTF-8 bytes `io_utf8` writes for `cp`: a non-scalar Char is
/// U+FFFD there, so it is three bytes here too. The two must agree, because
/// `string_append` sizes its block with this and then fills it with that.
fn utf8_size(cp: u32) usize {
    const c: u32 = if (cp < 0x110000 and (cp < 0xD800 or cp > 0xDFFF))
        cp else 0xFFFD;
    return if (c < 0x80) 1 else if (c < 0x800) 2 else if (c < 0x10000) 3 else 4;
}

/// A `.str` as the `Chr`/`SCon` CHAIN the other lanes hold a `String` as.
///
/// `U32.show`/`F32.show` are text overrides here, so they answered a `.str`
/// — but a `.str` is unreadable to every `base.bend` def that `match`es a
/// `String` (`Map.bit` walks `SNil`/`SCon{c, t}`), and the Zig match reads
/// `.ctr.tag`. That is why a `Set`/`Map` key spelled `U32.show(n)` sat in a
/// trie whose bit position was
/// computed by `Map.msb` over a `.str`, so the key was never found
/// (`evening_program`: `80111` for `81111`). Codepoints, not bytes, so the
/// chain says what a literal says.
pub fn str_chain(s: []const u8, s0: u32, scon: u32, chr: u32) Term {
    var first: ?Term = null;
    var tail: ?[]Term = null;
    if (!str_push_all(.{ .str = s }, &first, &tail, s0, scon, chr)) {
        return .{ .unit = {} };
    }
    if (tail) |f| {
        f[1] = zig_ctr_at(s0);
        return first.?;
    }
    return zig_ctr_at(s0);
}

/// A `String` TERM as a CHAIN a Zig `match` can read.
///
/// `str_chain` converts BYTES; this converts a value. A `String` has two shapes
/// in this lane (the header above), and `zig_match` emits `switch (x.ctr.tag)`
/// — a `.str` has no tag, so every `SNil`/`SCon` arm read the union's zeroed
/// payload. The match emission calls this on a String scrutinee first.
///
/// A value that already IS a chain is handed back untouched: same cells, same
/// one owner, so the arm's field lifts and the scrutinee's release are
/// unchanged. Only a `.str` is materialised, and its cells are left to
/// `zig_entry`'s reset (the documented second rule — nothing can read them
/// after the entry ends), the same trade `string_append`'s own block makes.
pub fn str_chain_term(t: Term, s0: u32, scon: u32, chr: u32) Term {
    return switch (t) {
        .str => |s| str_chain(s, s0, scon, chr),
        else => t,
    };
}

/// `String.length`: the number of CHARS, as `RuntimeJs`'s
/// `[...str_out($0)].length` counts them and as base.bend's cons count does —
/// codepoints, not bytes.
pub fn string_length(t: Term, s0: u32, scon: u32) Term {
    var cur = StrCur{ .cur = t, .s0 = s0, .scon = scon };
    var n: u64 = 0;
    while (cur.next()) |_| n += 1;
    return zig_natt(n);
}

/// `String.eq`: Char by Char, both shapes, `True`/`False` as the book's tags.
pub fn string_eq(a: Term, b: Term, s0: u32, scon: u32,
    comptime t_tag: u32, comptime f_tag: u32) Term {
    var x = StrCur{ .cur = a, .s0 = s0, .scon = scon };
    var y = StrCur{ .cur = b, .s0 = s0, .scon = scon };
    while (true) {
        const p = x.next();
        const q = y.next();
        if (p == null or q == null) {
            return zig_bool(p == null and q == null, t_tag, f_tag);
        }
        if (p.? != q.?) return zig_bool(false, t_tag, f_tag);
    }
}

/// `String.contains`: `p` occurs in `s` at a Char boundary. An empty `p`
/// matches, and an empty `s` contains only an empty `p` — `base.bend`'s
/// `String.is_empty(p)` and `RuntimeJs`'s `startsWith(p, 0)` agree on both.
///
/// The pattern cursor is a VALUE, so each start position gets a fresh copy of
/// it and the text cursor advances one Char per attempt: no re-walk of `s`
/// from its head, and no buffer.
pub fn string_contains_term(s: Term, p: Term, s0: u32, scon: u32,
    comptime t_tag: u32, comptime f_tag: u32) Term {
    const pat = StrCur{ .cur = p, .s0 = s0, .scon = scon };
    var at = StrCur{ .cur = s, .s0 = s0, .scon = scon };
    while (true) {
        var x = at;
        var y = pat;
        var same = true;
        while (y.next()) |pc| {
            const tc = x.next() orelse {
                same = false;
                break;
            };
            if (tc != pc) {
                same = false;
                break;
            }
        }
        if (same) return zig_bool(true, t_tag, f_tag);
        if (at.next() == null) return zig_bool(false, t_tag, f_tag);
    }
}

// Array
// =====

/// The length of a `d`-deep array: `2^d`, or a fail-stop when `d > 31 - lgs`.
pub fn array_len(d: u32, lgs: u32) RuntimeError!usize {
    if (lgs > ARRAY_DEPTH_MAX or d > ARRAY_DEPTH_MAX - lgs) return error.ArrayTooDeep;
    return @as(usize, 1) << @intCast(d);
}

/// The length of an array node: the two halves must have EQUAL length
/// (`RuntimeJs` throws otherwise), and the node is their concatenation.
pub fn array_node_len(a: usize, b: usize) RuntimeError!usize {
    if (a != b) return error.ArrayNodeLenMismatch;
    return a + b;
}

/// `i & (len - 1)`: indices wrap. A zero length is not a division and does not
/// trap — the mask wraps to all ones, so the index passes through, as
/// `i & -1` does in `RuntimeJs`.
pub fn array_index(i: usize, len: usize) usize {
    return i & (len -% 1);
}

// Array primitives
// ----------------
// Each takes and returns a `Term`, so an intrinsic template is one call: a
// `$0` used twice would run its expression twice, and one of those may
// allocate. A failure is a latched `Step.fail`, never a panic.

/// `Array.new(d, v, lgs)`: `2^d` elements, every one `v`. `d + lgs` past
/// `ARRAY_DEPTH_MAX` is the depth fail-stop, not a wrap.
///
/// Every cell gets its OWN owner of `v` (`heap_retain`), because a cell is a
/// place that outlives the expression that filled it: `Array.get` hands the
/// cell out, the `Sigma` block it lands in takes that owner, and the pair's
/// release gives it back. With ONE shared owner for `len` cells the first
/// release dropped the block under every sibling (#98) — an array of records
/// then read recycled cells. The incoming owner of `v` is not consumed, so an
/// array of heap values leaks one owner per `Array.new`; that leak is the
/// documented, entry-reset-reclaimed kind, and it is the price of each cell
/// being releasable on its own.
pub fn array_new(d: Term, v: Term, lgs: Term) Term {
    const l = zig_u32(lgs);
    if (d.nat > ARRAY_DEPTH_MAX or l > ARRAY_DEPTH_MAX) {
        arena().fail(ERR_ARRAY_DEPTH);
        return .{ .unit = {} };
    }
    const len = array_len(@intCast(d.nat), l) catch {
        arena().fail(ERR_ARRAY_DEPTH);
        return .{ .unit = {} };
    };
    const b = arena().alloc(len) catch return .{ .unit = {} };
    for (b) |*c| {
        heap_retain(v);
        c.* = v;
    }
    return .{ .arr = b };
}

// An Array value has TWO shapes in this lane, and every primitive here accepts
// both (they are the same value, not two types):
//
//   * FLAT — `Term{ .arr = slice }`, what `array_new` / `array_clone` build and
//     what the JS lane has (one JS array). `array_index` is its whole rule.
//   * NODE-SHAPED — `Term{ .ctr }` with tag `ALeaf` (one cell) or `ANode` (the
//     concatenation of its two halves), which is what the emitted code builds
//     for an array LITERAL (`zig_ctrn(27/28, ...)`). The JS lane lowers the same
//     literal to `[x]` / `array_node(xs, ys)`, i.e. to a FLAT array, so the two
//     shapes must answer the same reads, the same length and the same writes.
//
// The tags are the book's, fixed by `base.bend` declaring `Array` before every
// program's own types; `zig_tag` in `comp.ts` numbers them the same way.
pub const ARRAY_LEAF_TAG: u32 = 27;
pub const ARRAY_NODE_TAG: u32 = 28;

/// The number of cells an Array value holds, in EITHER shape: a flat slice
/// answers its length, a node answers the number of leaves it concatenates.
fn array_cells(a: Term) usize {
    return switch (a) {
        .arr => |s| s.len,
        .ctr => |c| if (c.tag == ARRAY_LEAF_TAG) 1 else if (c.tag == ARRAY_NODE_TAG
            and c.flds.len >= 2)
            array_cells(c.flds[0]) + array_cells(c.flds[1])
        else
            0,
        else => 0,
    };
}

/// The cell `i` names, `i` already masked into `[0, len)`. A node descends by
/// the length of its LOW half, which is the flat order the JS lane's
/// `array_node` (a concatenation) builds, so index `i` reads the same element
/// in both shapes.
fn array_cell(a: Term, i: usize) Term {
    switch (a) {
        .arr => |s| return if (i < s.len) s[i] else .{ .unit = {} },
        .ctr => |c| {
            if (c.tag == ARRAY_LEAF_TAG) {
                return if (c.flds.len == 0) .{ .unit = {} } else c.flds[0];
            }
            if (c.tag == ARRAY_NODE_TAG and c.flds.len >= 2) {
                const lo = array_cells(c.flds[0]);
                return if (i < lo) array_cell(c.flds[0], i)
                else array_cell(c.flds[1], i - lo);
            }
            return .{ .unit = {} };
        },
        else => return .{ .unit = {} },
    }
}

/// Store into cell `i`, in place, in either shape. In place is the contract
/// `array_swap`/`array_atomic_*` already rely on: they answer the array they
/// were handed, not the one `array_set` returns. A node's leaf is a heap
/// block (`zig_ctrn` copies the fields into one), so the write lands where
/// every copy of the node can see it.
fn array_put(a: Term, i: usize, v: Term) void {
    switch (a) {
        .arr => |s| if (i < s.len) {
            s[i] = v;
        },
        .ctr => |c| {
            if (c.tag == ARRAY_LEAF_TAG) {
                if (c.flds.len != 0) @constCast(c.flds)[0] = v;
            } else if (c.tag == ARRAY_NODE_TAG and c.flds.len >= 2) {
                const lo = array_cells(c.flds[0]);
                if (i < lo) array_put(c.flds[0], i, v)
                else array_put(c.flds[1], i - lo, v);
            }
        },
        else => {},
    }
}

/// `a[i & (len-1)]`, the read `Array.get` and `Array.get_unchecked` share: the
/// index wraps, as the JS lane's `$0[$1 & $0.length - 1]` does. A zero-length
/// array has no cell to hand back, so it yields unit rather than trapping.
fn array_read(a: Term, i: Term) Term {
    const n = array_cells(a);
    if (n == 0) return .{ .unit = {} };
    return array_cell(a, array_index(i.u32, n));
}

/// The `Sigma` a `get`/`size`/`swap` returns: an ordinary two-field
/// constructor whose fields are copied into a heap block.
fn array_pair(tag: u32, a: Term, x: Term) Term {
    return zig_ctrn(tag, &.{ a, x });
}

pub fn array_get(a: Term, i: Term, comptime tag: u32) Term {
    return array_pair(tag, a, array_read(a, i));
}

pub fn array_get_unchecked(a: Term, i: Term, comptime tag: u32) Term {
    return array_pair(tag, a, array_read(a, i));
}

pub fn array_size(a: Term, comptime tag: u32) Term {
    return array_pair(tag, a, .{ .nat = array_cells(a) });
}

pub fn array_set(a: Term, i: Term, v: Term) Term {
    const n = array_cells(a);
    if (n != 0) array_put(a, array_index(i.u32, n), v);
    return a;
}

// Array match helpers
// -------------------
// An emitted `match` on an Array is the JS lane's `length === 1` test plus its
// two `slice` eliminations (`OPTIMIZED.Array` in `comp.ts`), and it must accept
// both shapes: a flat 16-cell array splits in half, and so does an `ANode`.
// Each helper answers a Term with ONE owner the caller holds, so the emitted
// arm retains it `uses - 1` more times and then releases the scrutinee.

/// The `ALeaf` test: exactly one cell, in either shape.
pub fn array_is_leaf(a: Term) bool {
    return switch (a) {
        .arr => |s| s.len == 1,
        .ctr => |c| c.tag == ARRAY_LEAF_TAG,
        else => false,
    };
}

/// The value a `+1` owner of `t` is worth: the helper's answer is OWNED.
fn array_take(t: Term) Term {
    heap_retain(t);
    return t;
}

/// The `ALeaf{x}` arm's `x`.
pub fn array_leaf_item(a: Term) Term {
    return switch (a) {
        .arr => |s| if (s.len == 0) .{ .unit = {} } else array_take(s[0]),
        .ctr => |c| if (c.tag == ARRAY_LEAF_TAG and c.flds.len != 0)
            array_take(c.flds[0])
        else
            .{ .unit = {} },
        else => .{ .unit = {} },
    };
}

/// `ANode`'s low (`hi == false`) or high half. A node-shaped array already HAS
/// the half, so it is handed back with an owner of its own; a flat array has no
/// half to point at, so one is copied out — `slice`, exactly as the JS lane and
/// the C lane's `blk_half` do, and a write to the copy is invisible through the
/// parent until the arm rebuilds an `ANode` from it.
///
/// The copy is a bulk fill like `array_new`/`array_clone`, so each copied cell
/// takes its own owner: the half and the parent both hold the element, and
/// either may be released first.
fn array_half(a: Term, hi: bool) Term {
    switch (a) {
        .arr => |s| {
            const half = s.len >> 1;
            const b = arena().alloc(half) catch return .{ .unit = {} };
            @memcpy(b, s[if (hi) half else 0 ..][0..half]);
            for (b) |c| heap_retain(c);
            return .{ .arr = b };
        },
        .ctr => |c| {
            if (c.tag == ARRAY_NODE_TAG and c.flds.len >= 2) {
                return array_take(c.flds[if (hi) 1 else 0]);
            }
            return .{ .unit = {} };
        },
        else => return .{ .unit = {} },
    }
}

pub fn array_low(a: Term) Term {
    return array_half(a, false);
}

pub fn array_high(a: Term) Term {
    return array_half(a, true);
}

pub fn array_swap(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    _ = array_set(a, i, v);
    return array_pair(tag, a, old);
}

/// `Array.clone`: the array and an INDEPENDENT copy of it, as the `Sigma` pair
/// the other Array ops answer. The copy is a fresh block, so a `set` through
/// one handle is invisible through the other — the C lane's `blk_copy` and the
/// JS lane's `slice()` do the same. A value that is not a flat array has no
/// cells to copy, so it comes back beside itself.
///
/// The cells are copied as VALUES, like `array_new` fills them, and each
/// copied cell takes its own owner with `heap_retain` — the copy is a second
/// place holding the same element, so the two cells must be releasable
/// independently. (The Array block itself owns only its slice: `Heap.release`
/// is flat and never walks the cells.)
pub fn array_clone(a: Term, comptime tag: u32) Term {
    switch (a) {
        .arr => |s| {
            const b = arena().alloc(s.len) catch return .{ .unit = {} };
            @memcpy(b, s);
            for (b) |c| heap_retain(c);
            return array_pair(tag, a, .{ .arr = b });
        },
        else => {
            // Not a flat array: there are no cells to copy, so the pair names
            // the value twice and takes the second owner a retain gives it.
            heap_retain(a);
            return array_pair(tag, a, a);
        },
    }
}

// Atomic Array ops
// ----------------
// The C lane spells these `a32_*` (C11 atomics) and the JS lane `Atomics.*`;
// both answer the OLD value in a `Sigma` beside the array. There is no
// concurrency in this lane's harness, so each is the same read-modify-write
// the C helper performs once its CAS loop succeeds, and the VALUE is what the
// tests assert. None of them traps on an empty array: `array_read` answers
// unit and `array_set` writes nothing, like `array_swap`.

/// `Array.atomic.add`: the sum wraps at 2^32 (`+%`), never saturating.
pub fn array_atomic_add(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    _ = array_set(a, i, zig_u32t(zig_u32(old) +% zig_u32(v)));
    return array_pair(tag, a, old);
}

/// `Array.atomic.and`: the bitwise AND over all 32 bits.
pub fn array_atomic_and(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    _ = array_set(a, i, zig_u32t(zig_u32(old) & zig_u32(v)));
    return array_pair(tag, a, old);
}

/// `Array.atomic.or`: the bitwise OR over all 32 bits.
pub fn array_atomic_or(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    _ = array_set(a, i, zig_u32t(zig_u32(old) | zig_u32(v)));
    return array_pair(tag, a, old);
}

/// `Array.atomic.xor`: the bitwise XOR over all 32 bits.
pub fn array_atomic_xor(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    _ = array_set(a, i, zig_u32t(zig_u32(old) ^ zig_u32(v)));
    return array_pair(tag, a, old);
}

/// `Array.atomic.min`: store the smaller, answer the old value.
pub fn array_atomic_min(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    if (zig_u32(v) < zig_u32(old)) _ = array_set(a, i, v);
    return array_pair(tag, a, old);
}

/// `Array.atomic.max`: store the larger, answer the old value.
pub fn array_atomic_max(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    if (zig_u32(v) > zig_u32(old)) _ = array_set(a, i, v);
    return array_pair(tag, a, old);
}

/// `Array.atomic.exch`: store the new value, answer the OLD one.
pub fn array_atomic_exch(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    _ = array_set(a, i, v);
    return array_pair(tag, a, old);
}

/// `Array.atomic.cas`: write `v` only when the cell still holds `x`; answer
/// the old value either way, so the FAILURE path reports the cell it found and
/// leaves it untouched (the C lane's `a32_cmpx` does the same).
pub fn array_atomic_cas(a: Term, i: Term, x: Term, v: Term,
    comptime tag: u32) Term {
    const old = array_read(a, i);
    if (zig_u32(old) == zig_u32(x)) _ = array_set(a, i, v);
    return array_pair(tag, a, old);
}

/// `Array.atomic.fadd`: the add rounds to BINARY32, not binary64 —
/// `2^24 + 1` stays `16777216`, where an f64 add would answer `16777217`.
/// `zig_f32(old) + zig_f32(v)` has type f32, so Zig rounds it there.
pub fn array_atomic_fadd(a: Term, i: Term, v: Term, comptime tag: u32) Term {
    const old = array_read(a, i);
    const sum = zig_f32(old) + zig_f32(v);
    _ = array_set(a, i, zig_f32t(sum));
    return array_pair(tag, a, old);
}

// Intrinsic helpers
// -----------------
// An intrinsic takes a field out of a Term, does the work, and wraps the
// result back. Small on purpose: the emitter's ZIG text calls these.

pub fn zig_u32(t: Term) u32 {
    return t.u32;
}

pub fn zig_f32(t: Term) f32 {
    return t.f32;
}

pub fn zig_nat(t: Term) u64 {
    return t.nat;
}

pub fn zig_u32t(x: u32) Term {
    return .{ .u32 = x };
}

pub fn zig_f32t(x: f32) Term {
    return .{ .f32 = x };
}

pub fn zig_natt(x: u64) Term {
    return .{ .nat = x };
}

/// A constructor with no fields, by tag: True and False arrive this way.
///
/// `tag` is comptime on purpose. `&.{ … }` is only placed in static memory
/// when every field is comptime-known; with a runtime tag Zig builds it in the
/// function's frame and the returned pointer dangles, so the caller reads
/// whatever the stack held next (a `zig_bool` came back as tag 83521).
pub fn zig_ctr(comptime tag: u32) Term {
    return .{ .ctr = .{ .tag = tag, .flds = &.{} } };
}

pub fn zig_bool(b: bool, comptime t_tag: u32, comptime f_tag: u32) Term {
    return if (b) zig_ctr(t_tag) else zig_ctr(f_tag);
}

/// Is this Bool term the `True` constructor?
///
/// A Bool is a CONSTRUCTOR here, not a u32: `True`/`False` are `.ctr` terms
/// carrying the book's tags. Reading one with `zig_u32` takes the `.u32` union
/// field of a `.ctr` — the tag and the field-slice words — which is nonzero for
/// BOTH tags, so `Bool.and`/`or`/`xor`/`not` came out True where they should
/// have been False (#42, gameoflife). Compare the tag, the way an emitted
/// `match` on a Bool already does (`switch (x.ctr.tag)`).
pub fn zig_bool_is(t: Term, comptime t_tag: u32) bool {
    return t.ctr.tag == t_tag;
}

/// `U32.cmp`: the same three zero-field constructors `nat_cmp_term` builds, on
/// the UNSIGNED 32-bit value — `4294967295 > 0`, which a signed comparison
/// would put the other way. The C lane's `(U32_BIN($0, >, $1) +
/// U32_BIN($0, >=, $1))` and the JS lane's `cmp_new` agree; each operand is
/// read once here.
pub fn u32_cmp_term(a: Term, b: Term,
    comptime lt: u32, comptime eq: u32, comptime gt: u32) Term {
    const x = zig_u32(a);
    const y = zig_u32(b);
    if (x < y) return zig_ctr(lt);
    if (x == y) return zig_ctr(eq);
    return zig_ctr(gt);
}

/// A string term, borrowed from the caller's buffer.
pub fn zig_str(s: []const u8) Term {
    return .{ .str = s };
}

/// One `show`'s storage, from the heap and never released (MB-09). A
/// `Term.str` can be stored and read after the expression that produced it, so
/// the bytes have to live to the end of the entry — and they have to survive a
/// *heap release*, because a def returning a `String` may release a block
/// beside it. `alloc_pinned` grows the block down from the end of the cell
/// array, above the frontier, where `release` cannot reach; `zig_entry`'s
/// reset is what reclaims it.
/// Two shows in one expression therefore get two buffers: the file-scope `var`s
/// this replaces gave both the same array, so the second overwrote the first.
fn show_buf(bytes: usize) []u8 {
    const cells = (bytes + @sizeOf(Term) - 1) / @sizeOf(Term);
    const b = arena().alloc_pinned(cells) catch {
        arena().fail(ERR_HEAP);
        return &.{};
    };
    return std.mem.sliceAsBytes(b);
}

/// The buffer `F32.show` formats into: 64 bytes, well past the 13 the widest
/// f32 spelling needs. Fresh per call, so no two shows alias.
pub fn zig_buf() []u8 {
    return show_buf(64);
}

/// The buffer `U32.show` formats into: 16 bytes, ten digits and a sign. Fresh
/// per call, so no two shows alias.
pub fn zig_u32_buf_get() []u8 {
    return show_buf(16);
}

/// `U32.show` as `RuntimeJs` spells it: the plain decimal, no padding.
///
/// The base.bend def builds a cons-list of `Char`, and the Zig lane holds a
/// `String` as a `[]const u8`, so that def has no representation here; the
/// emitter routes `U32.show` to this instead. `buf` must hold 16 bytes.
pub fn u32_show(buf: []u8, x: u32) []const u8 {
    if (buf.len < 16) return "";
    if (x == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var tmp: [10]u8 = undefined;
    var n: usize = 0;
    var v = x;
    while (v != 0) : (v /= 10) {
        tmp[n] = '0' + @as(u8, @intCast(v % 10));
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) buf[i] = tmp[n - 1 - i];
    return buf[0..n];
}

/// The UTF-8 bytes of a codepoint, written into `buf` (at least 4 bytes); the
/// length. A non-scalar Char is U+FFFD, as `str_out` writes it in the JS lane.
pub fn io_utf8(cp: u32, buf: []u8) usize {
    const c: u21 = if (cp < 0x110000 and (cp < 0xD800 or cp > 0xDFFF))
        @intCast(cp) else 0xFFFD;
    const n = std.unicode.utf8Encode(c, buf[0..4]) catch {
        buf[0] = 0xEF;
        buf[1] = 0xBF;
        buf[2] = 0xBD;
        return 3;
    };
    return n;
}

/// Write the bytes an effect writes for a term to `sink`, or name the failure.
///
/// A `String` has two shapes in this lane: a `.str` (a literal, or the
/// `[]const u8` a host edge hands in) and the `SNil`/`SCon` chain the emitter
/// builds for a computed `String`. Both print. Anything else is
/// `error.NotAString` — MB-11: the old version wrote nothing and returned
/// success for every non-`.str`, and "" is also a legitimate `String`, so a
/// silent empty line was indistinguishable from an empty answer.
///
/// The walk is iterative and the sink is called per chunk, so no buffer bounds
/// the length of a printable String and no allocation can fail mid-print.
/// `s0` and `scon` are the two `String` constructor tags, which only the
/// emitter knows.
/// The codepoint of a `Char` field: a `.u32`, or the one-field constructor the
/// emitter wraps it in. Anything else is not a Char.
fn io_char(t: Term) RuntimeError!u32 {
    return switch (t) {
        .u32 => |u| u,
        .ctr => |c| if (c.flds.len == 1 and c.flds[0] == .u32)
            c.flds[0].u32
        else
            error.NotAString,
        else => error.NotAString,
    };
}

pub fn io_bytes(sink: *const fn ([*]const u8, usize) callconv(.c) void, t: Term,
    s0: u32, scon: u32) RuntimeError!void {
    var cur = t;
    while (true) switch (cur) {
        .str => |s| {
            sink(s.ptr, s.len);
            return;
        },
        .ctr => |c| {
            if (c.tag == s0 and c.flds.len == 0) return;
            if (c.tag != scon or c.flds.len != 2) return error.NotAString;
            const cp = try io_char(c.flds[0]);
            var buf: [4]u8 = undefined;
            const n = io_utf8(cp, &buf);
            sink(&buf, n);
            cur = c.flds[1];
        },
        else => return error.NotAString,
    };
}

// Tier-2 effects
// --------------

// Two effects need a clock and a program's arguments, which a freestanding
// module does not have. They are COMPILED IN like `io_print`: their sources are
// `bend2/effs/now.zig` and `bend2/effs/args.zig`, concatenated into the module
// by the emitter's prelude, and each one declares its own host import for the
// `wasm32-freestanding` class the way `effs/print.zig` declares `env.io_print`.
// A native build therefore needs no `host.c` for either.
//
// What stays HERE is the term-shaping half, which is the half a test can check
// without a host: a millisecond stamp as a `Term`, and a NUL-separated blob as
// a `List<String>`.

/// A host millisecond stamp as `IO.now` answers it: a Nat.
///
/// No `nat_chk`: 2^48-1 ms is 8,919 years of uptime, so a monotonic clock
/// cannot leave the Nat range. The C lane's `(Term)(io_tick() / 1000000)` is
/// the same bare cast, and `Math.floor(performance.now())` is the JS lane's.
fn io_now_at(ms: u64) Term {
    return .{ .nat = ms };
}

/// A NUL-separated blob as the `List<String>` `IO.args` answers: one `Con` per
/// argument, `argv[0]` first, `Nil` at the end — the C lane's `io_args_with`
/// loop, which walks `io_argv` from the last argument back to `argv[0]` so the
/// head comes out first.
///
/// A head is a `.str` borrowing the blob, because the Zig lane's `String` is
/// UTF-8 bytes (a literal's shape), not a `Char` cons-chain. `nil_tag` and
/// `con_tag` are the book's `Nil`/`Con` tags, which only the emitter knows —
/// the same reason `io_bytes` takes `s0`/`scon`.
///
/// The walk is from the end so the head comes out `argv[0]`; an empty blob is
/// `Nil`, and a separator at index 0 is a real empty `argv[0]`, not the end.
fn io_args_from(blob: []const u8, nil_tag: u32, con_tag: u32) Term {
    var xs = zig_ctr_at(nil_tag);
    if (blob.len == 0) return xs;
    var end = blob.len;
    while (true) {
        const sep = std.mem.lastIndexOfScalar(u8, blob[0..end], 0);
        const start = if (sep) |i| i + 1 else 0;
        xs = zig_ctrn(con_tag, &.{ .{ .str = blob[start..end] }, xs });
        if (sep == null) return xs;
        if (sep.? == 0) {
            // `"\x00x"` is the empty string then "x": argv[0] is empty, and
            // it is an argument like any other.
            return zig_ctrn(con_tag, &.{ .{ .str = blob[0..0] }, xs });
        }
        end = sep.?;
    }
}

/// A value the exported `u32` exit code cannot carry is a fail-stop at the
/// C-ABI boundary, never a plausible number: `0` is an answer too, so it may
/// not double as "I could not represent this" (MB-12).
pub fn bend_fail(why: []const u8) u32 {
    @panic(why);
}

/// `F32.to_u32` as the JS lane has it: a value in [1, 2^32) floors, else 0.
pub fn f32_to_u32(x: f32) u32 {
    return if (x >= 1 and x < 4294967296) @intFromFloat(@floor(x)) else 0;
}

// Tests
// =====

const testing = std.testing;

/// A tail chain: it counts its steps and returns the term it was handed.
const Chain = struct {
    steps: u32 = 0,
    limit: u32,
    fn step(env: *anyopaque, x: Term) anyerror!Step {
        const self: *Chain = @ptrCast(@alignCast(env));
        self.steps += 1;
        if (self.steps >= self.limit) return .{ .value = x };
        return run_tail(chain_clo, x);
    }
};

var chain_box: Chain = .{ .limit = 0 };
const chain_clo = Clo{ .f = Chain.step, .env = &chain_box };

fn boom(_: *anyopaque, _: Term) anyerror!Step {
    return error.NatPastMax;
}

const boom_clo = Clo{ .f = boom, .env = undefined };

test "nat_chk is inclusive at the bound" {
    try testing.expectEqual(NAT_MAX, try nat_chk(NAT_MAX));
    try testing.expectEqual(@as(u64, 0), try nat_chk(0));
    try testing.expectEqual(@as(u64, 1), try nat_chk(1));
    try testing.expectError(error.NatPastMax, nat_chk(NAT_MAX + 1));
    try testing.expectError(error.NatPastMax, nat_chk(std.math.maxInt(u64)));
    try testing.expectEqual(@as(u64, 281474976710655), NAT_MAX);
}

test "nat_in takes integers from 0 to 2^53" {
    try testing.expectEqual(@as(u64, 0), try nat_in(0));
    try testing.expectEqual(@as(u64, 42), try nat_in(42));
    try testing.expectEqual(@as(u64, 9007199254740992), try nat_in(9007199254740992.0));
    try testing.expectError(error.NotAHostNat, nat_in(-1));
    try testing.expectError(error.NotAHostNat, nat_in(1.5));
    try testing.expectError(error.NotAHostNat, nat_in(std.math.nan(f64)));
    try testing.expectError(error.NotAHostNat, nat_in(std.math.inf(f64)));
    try testing.expectError(error.NotAHostNat, nat_in(9007199254740994.0));
}

test "nat_divmod by zero returns (0, a)" {
    const z = nat_divmod(7, 0);
    try testing.expectEqual(@as(u64, 0), z[0]);
    try testing.expectEqual(@as(u64, 7), z[1]);
    const zero = nat_divmod(0, 0);
    try testing.expectEqual(@as(u64, 0), zero[0]);
    try testing.expectEqual(@as(u64, 0), zero[1]);
}

test "nat_double is exact at the top of the Nat range" {
    // 2^47 - 1 doubles to 2^48 - 2, which is the largest safe double and still
    // below NAT_MAX. A 32-bit or f64 implementation would lose a bit.
    try testing.expectEqual(@as(u64, 281474976710654),
        nat_double(.{ .nat = 140737488355327 }).nat);
    try testing.expectEqual(@as(u64, 6), nat_double(.{ .nat = 3 }).nat);
    try testing.expectEqual(@as(u64, 0), nat_double(.{ .nat = 0 }).nat);
    try testing.expectEqual(@as(u64, 2), nat_double(.{ .nat = 1 }).nat);
    // Past NAT_MAX the fail-stop latches, as `Nat.add` does.
    arena().reset();
    const bad = nat_double(.{ .nat = NAT_MAX });
    try testing.expect(bad == .unit);
    try testing.expect(arena().exhausted);
    arena().reset();
}

test "nat_cmp keeps 2^48-2 and 2^48-1 apart" {
    const lt: u32 = 11;
    const eq: u32 = 12;
    const gt: u32 = 13;
    const hi: u64 = 281474976710655; // 2^48 - 1
    const lo: u64 = 281474976710654; // 2^48 - 2
    try testing.expectEqual(lt,
        nat_cmp_term(.{ .nat = lo }, .{ .nat = hi }, lt, eq, gt).ctr.tag);
    try testing.expectEqual(eq,
        nat_cmp_term(.{ .nat = hi }, .{ .nat = hi }, lt, eq, gt).ctr.tag);
    try testing.expectEqual(gt,
        nat_cmp_term(.{ .nat = hi }, .{ .nat = lo }, lt, eq, gt).ctr.tag);
    // The low end, where every lane agrees.
    try testing.expectEqual(lt,
        nat_cmp_term(.{ .nat = 0 }, .{ .nat = 1 }, lt, eq, gt).ctr.tag);
    try testing.expectEqual(eq,
        nat_cmp_term(.{ .nat = 0 }, .{ .nat = 0 }, lt, eq, gt).ctr.tag);
    try testing.expectEqual(gt,
        nat_cmp_term(.{ .nat = 1 }, .{ .nat = 0 }, lt, eq, gt).ctr.tag);
}

test "u32_cmp is unsigned at the top bit" {
    const lt: u32 = 21;
    const eq: u32 = 22;
    const gt: u32 = 23;
    try testing.expectEqual(lt,
        u32_cmp_term(.{ .u32 = 7 }, .{ .u32 = 9 }, lt, eq, gt).ctr.tag);
    try testing.expectEqual(eq,
        u32_cmp_term(.{ .u32 = 9 }, .{ .u32 = 9 }, lt, eq, gt).ctr.tag);
    // 4294967295 > 0: a signed comparison would answer LT here.
    try testing.expectEqual(gt,
        u32_cmp_term(.{ .u32 = 4294967295 }, .{ .u32 = 0 }, lt, eq, gt).ctr.tag);
    try testing.expectEqual(lt,
        u32_cmp_term(.{ .u32 = 0 }, .{ .u32 = 4294967295 }, lt, eq, gt).ctr.tag);
}

test "nat_divmod divides and takes the remainder" {
    const r = nat_divmod(7, 3);
    try testing.expectEqual(@as(u64, 2), r[0]);
    try testing.expectEqual(@as(u64, 1), r[1]);
    const exact = nat_divmod(NAT_MAX, 1);
    try testing.expectEqual(NAT_MAX, exact[0]);
    try testing.expectEqual(@as(u64, 0), exact[1]);
    const big = nat_divmod(NAT_MAX, NAT_MAX);
    try testing.expectEqual(@as(u64, 1), big[0]);
    try testing.expectEqual(@as(u64, 0), big[1]);
}

test "f32 bits round-trip" {
    const vals = [_]f32{ 0, -0.0, 1, -1, 0.1, 1.0 / 3.0, 1e30, -3.25, 1e-45, std.math.inf(f32) };
    for (vals) |v| {
        try testing.expectEqual(f32_bits(v), f32_bits(f32_from_bits(f32_bits(v))));
    }
    try testing.expectEqual(@as(u32, 0x80000000), f32_bits(-0.0));
    try testing.expectEqual(@as(u32, 0x3dcccccd), f32_bits(0.1));
    try testing.expectEqual(@as(u32, 1), f32_bits(f32_from_bits(1)));
    try testing.expectEqual(@as(u32, 0x7fc00000), f32_bits(f32_from_bits(0x7fc00000)));
}

test "f32_round is Math.fround" {
    try testing.expectEqual(f32_bits(@as(f32, 0.1)), f32_bits(f32_round(0.1)));
    try testing.expectEqual(f32_bits(@as(f32, 1.0 / 3.0)), f32_bits(f32_round(1.0 / 3.0)));
    try testing.expectEqual(@as(f32, 1.5), f32_round(1.5));
    try testing.expectEqual(@as(f32, -3.25), f32_round(-3.25));
    try testing.expect(std.math.isInf(f32_round(1e300)));
    try testing.expect(std.math.isInf(f32_round(3.5e38)));
    try testing.expect(f32_round(-1e300) < 0);
    try testing.expect(std.math.isNan(f32_round(std.math.nan(f64))));
    try testing.expectEqual(f32_bits(@as(f32, 16777216)), f32_bits(f32_round(16777217.0)));
}

test "f32_show spells the specials" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("nan", f32_show(&buf, std.math.nan(f32)));
    try testing.expectEqualStrings("inf", f32_show(&buf, std.math.inf(f32)));
    try testing.expectEqualStrings("-inf", f32_show(&buf, -std.math.inf(f32)));
    try testing.expectEqualStrings("0", f32_show(&buf, 0));
    try testing.expectEqualStrings("-0", f32_show(&buf, -0.0));
}

// Captured by running `RuntimeJs`'s own `f32_show` under node/bun, with the
// input already an f32 (`Math.fround(v)`); see the handoff. Do not retype.
test "f32_show matches RuntimeJs on captured values" {
    var buf: [32]u8 = undefined;
    const cases = [_]struct { v: f64, s: []const u8 }{
        .{ .v = 0.1, .s = "0.1" },
        .{ .v = 1.0 / 3.0, .s = "0.33333334" },
        .{ .v = 1e30, .s = "1e+30" },
        .{ .v = -0.0, .s = "-0" },
        .{ .v = 1.5, .s = "1.5" },
        .{ .v = -3.25, .s = "-3.25" },
        .{ .v = 0.0, .s = "0" },
        .{ .v = 100.0, .s = "100" },
        .{ .v = 1e-40, .s = "1e-40" },
        .{ .v = 0.2, .s = "0.2" },
        .{ .v = 1e-45, .s = "1e-45" },
        .{ .v = 3.4e38, .s = "3.4e+38" },
        .{ .v = -1e-40, .s = "-1e-40" },
        .{ .v = 2.5, .s = "2.5" },
        .{ .v = 65504.0, .s = "65504" },
        .{ .v = 1.0 / 7.0, .s = "0.14285715" },
        .{ .v = 123.456, .s = "123.456" },
        .{ .v = 1e21, .s = "1e+21" },
        .{ .v = 1e-7, .s = "1e-7" },
        .{ .v = 1e20, .s = "100000000000000000000" },
        .{ .v = 1234567890.0, .s = "1234568000" },
        .{ .v = 16777216.0, .s = "16777216" },
        .{ .v = 1e-6, .s = "0.000001" },
        .{ .v = -1.0, .s = "-1" },
        .{ .v = 1e10, .s = "10000000000" },
    };
    for (cases) |c| {
        const x: f32 = f32_round(c.v);
        try testing.expectEqualStrings(c.s, f32_show(&buf, x));
        // and the spelling reads back as the same f32
        try testing.expectEqual(f32_bits(x), f32_bits(f32_read(c.s).?));
    }
}

test "f32_show of a short buffer is empty, not truncated" {
    var small: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), f32_show(&small, 1e30).len);
}

// MB-09: two shows in one expression used to hand back two slices of the same
// file-scope `var`, so the second overwrote the first. Each call now gets its
// own heap block, and neither is released.
test "two shows in one expression each get their own buffer" {
    arena().reset();
    const a = f32_show(zig_buf(), 1.5);
    const b = f32_show(zig_buf(), 2.5);
    try testing.expectEqualStrings("1.5", a);
    try testing.expectEqualStrings("2.5", b);
    const u = u32_show(zig_u32_buf_get(), 1111111);
    const v = u32_show(zig_u32_buf_get(), 2222222);
    try testing.expectEqualStrings("1111111", u);
    try testing.expectEqualStrings("2222222", v);
    arena().reset();
}

// ... and the storage is pinned: releasing a constructor block beside it does
// not touch it, because a pinned buffer is above the frontier and has no
// reference-count header at all.
test "a show buffer survives a heap release beside it" {
    arena().reset();
    const a = zig_ctrn(7, &.{ .{ .u32 = 1 }, .{ .u32 = 2 } });
    const s = u32_show(zig_u32_buf_get(), 424242);
    heap_release(a);
    try testing.expectEqualStrings("424242", s);
    arena().reset();
}

// MB-10: `dec_of`'s digit array is 64 bytes and an f64 outside the f32 range
// spells more digits than that. The write is checked and the answer is a named
// error, not a truncation and not `unreachable`.
test "dec_of names a spelling wider than its digit buffer" {
    const d = try dec_of(1.5);
    try testing.expectEqualStrings("15", d.digits[0..d.len]);
    try testing.expectEqual(@as(i32, 1), d.n);
    try testing.expectError(error.NumberTooWide, dec_of(5e-324));
    try testing.expectError(error.NumberTooWide, dec_of(1e-300));
    try testing.expectEqualStrings(ERR_NUM_WIDE, err_text(error.NumberTooWide));
}

test "f32_read parses decimals, inf and nan" {
    try testing.expectEqual(@as(f32, 1.5), f32_read("1.5").?);
    try testing.expectEqual(@as(f32, 1.5), f32_read("  +1.5").?);
    try testing.expectEqual(@as(f32, -1.5), f32_read("\t\n\x0b\x0c\r -1.5").?);
    try testing.expectEqual(@as(f32, 1), f32_read("1.").?);
    try testing.expectEqual(@as(f32, 0.5), f32_read(".5").?);
    try testing.expectEqual(@as(f32, 1000), f32_read("1e3").?);
    try testing.expectEqual(@as(f32, 0.001), f32_read("1E-3").?);
    try testing.expectEqual(f32_bits(std.math.inf(f32)), f32_bits(f32_read("inf").?));
    try testing.expectEqual(f32_bits(std.math.inf(f32)), f32_bits(f32_read("INF").?));
    try testing.expectEqual(f32_bits(std.math.inf(f32)), f32_bits(f32_read("Infinity").?));
    try testing.expectEqual(f32_bits(-std.math.inf(f32)), f32_bits(f32_read("-inf").?));
    try testing.expect(std.math.isNan(f32_read("nan").?));
    try testing.expect(std.math.isNan(f32_read("-NaN").?));
    try testing.expectEqual(@as(f32, 0), f32_read("1e-999").?);
    try testing.expectEqual(f32_bits(std.math.inf(f32)), f32_bits(f32_read("1e999").?));
}

test "f32_read rejects what the JS regex rejects" {
    try testing.expectEqual(@as(?f32, null), f32_read(""));
    try testing.expectEqual(@as(?f32, null), f32_read(" "));
    try testing.expectEqual(@as(?f32, null), f32_read("abc"));
    try testing.expectEqual(@as(?f32, null), f32_read("1.5x"));
    try testing.expectEqual(@as(?f32, null), f32_read("1.5 "));
    try testing.expectEqual(@as(?f32, null), f32_read("1e"));
    try testing.expectEqual(@as(?f32, null), f32_read("1e+"));
    try testing.expectEqual(@as(?f32, null), f32_read("+"));
    try testing.expectEqual(@as(?f32, null), f32_read("."));
    try testing.expectEqual(@as(?f32, null), f32_read("1.5.5"));
    try testing.expectEqual(@as(?f32, null), f32_read("0x10"));
    try testing.expectEqual(@as(?f32, null), f32_read("infinit"));
    try testing.expectEqual(@as(?f32, null), f32_read("nanx"));
}

test "f32_mod keeps the sign of the dividend" {
    // fmod / JS `%`: -7.5 mod 2 = -1.5, 7.5 mod -2 = 1.5, -7.5 mod -2 = -1.5.
    // A floor-mod (Zig's `@mod`, sign of the divisor) answers 0.5 -0.5 0.5.
    try testing.expectEqual(@as(f32, -1.5), f32_mod(-7.5, 2.0));
    try testing.expectEqual(@as(f32, 1.5), f32_mod(7.5, -2.0));
    try testing.expectEqual(@as(f32, -1.5), f32_mod(-7.5, -2.0));
    try testing.expectEqual(@as(f32, 1.5), f32_mod(7.5, 2.0));
    // An exact division answers +0, and a zero divisor is NaN as in `fmod`.
    try testing.expectEqual(@as(u32, 0), f32_bits(f32_mod(4.0, 2.0)));
    try testing.expect(std.math.isNan(f32_mod(1.5, 0.0)));
}

test "f32_pow is IEEE pow" {
    try testing.expectEqual(@as(f32, 2), f32_pow(4.0, 0.5));
    // 0^0 = 1: the convention both other lanes use.
    try testing.expectEqual(@as(f32, 1), f32_pow(0.0, 0.0));
    try testing.expectEqual(f32_bits(@as(f32, 1.4142135)),
        f32_bits(f32_pow(2.0, 0.5)));
    try testing.expectEqual(@as(f32, 1024), f32_pow(2.0, 10.0));
    try testing.expectEqual(@as(f32, 0.25), f32_pow(2.0, -2.0));
    // The two cases where JS's Math.pow differs from IEEE, and C's `pow` does not.
    try testing.expectEqual(@as(f32, 1), f32_pow(1.0, std.math.nan(f32)));
    try testing.expectEqual(@as(f32, 1), f32_pow(-1.0, std.math.inf(f32)));
}

test "f32_read_term answers Some/None over both String shapes" {
    arena().reset();
    // `Maybe`'s tags are the emitter's; any two distinct ones prove the shape.
    const some: u32 = 31;
    const none: u32 = 32;
    const a = f32_read_term(.{ .str = "1.23456789012345" }, str_s0, str_scon, some, none);
    try testing.expectEqual(some, a.ctr.tag);
    try testing.expectEqual(f32_bits(@as(f32, 1.2345679)), f32_bits(a.ctr.flds[0].f32));
    // 16777217 rounds to the even 16777216 in binary32.
    const b = f32_read_term(.{ .str = "16777217" }, str_s0, str_scon, some, none);
    try testing.expectEqual(f32_bits(@as(f32, 16777216)), f32_bits(b.ctr.flds[0].f32));
    const c = f32_read_term(.{ .str = "0.1" }, str_s0, str_scon, some, none);
    try testing.expectEqual(f32_bits(@as(f32, 0.1)), f32_bits(c.ctr.flds[0].f32));
    // The chain shape a computed String has, and the None answer.
    const d = f32_read_term(chain_of(&.{ '1', '.', '5' }), str_s0, str_scon, some, none);
    try testing.expectEqual(some, d.ctr.tag);
    try testing.expectEqual(@as(f32, 1.5), d.ctr.flds[0].f32);
    const e = f32_read_term(chain_of(&.{ 'a', 'b' }), str_s0, str_scon, some, none);
    try testing.expectEqual(none, e.ctr.tag);
    try testing.expectEqual(@as(usize, 0), e.ctr.flds.len);
    arena().reset();
}

test "char_len reads the UTF-8 lead byte" {
    const s = "aé€𝄞";
    try testing.expectEqual(@as(usize, 1), char_len(s, 0));
    try testing.expectEqual(@as(usize, 2), char_len(s, 1));
    try testing.expectEqual(@as(usize, 3), char_len(s, 3));
    try testing.expectEqual(@as(usize, 4), char_len(s, 6));
    try testing.expectEqual(@as(usize, 10), s.len);
    // a continuation byte and the end both step one, so a scan terminates
    try testing.expectEqual(@as(usize, 1), char_len(s, 2));
    try testing.expectEqual(@as(usize, 1), char_len(s, s.len));
    try testing.expectEqual(@as(usize, 1), char_len("", 0));
}

test "string_contains only starts at a Char boundary" {
    const hay = "aé€𝄞z";
    try testing.expect(string_contains(hay, "a"));
    try testing.expect(string_contains(hay, "é"));
    try testing.expect(string_contains(hay, "€"));
    try testing.expect(string_contains(hay, "𝄞"));
    try testing.expect(string_contains(hay, "z"));
    try testing.expect(string_contains(hay, "é€"));
    try testing.expect(string_contains(hay, ""));
    try testing.expect(string_contains(hay, "aé€𝄞z"));
    try testing.expect(!string_contains(hay, "q"));
    // the tail of a multi-byte Char is not a match start
    try testing.expect(!string_contains(hay, "\xa9"));
    try testing.expect(!string_contains("abc", "abcd"));
    try testing.expect(string_contains("abc", "abc"));
    try testing.expect(!string_contains("", "a"));
}

// The four String intrinsic tests share the tags the io_bytes test uses: they
// are the book's SNil/SCon/Chr and True/False constructor tags, which only the
// emitter knows, so the runtime takes them as arguments.
const str_s0: u32 = 25;
const str_scon: u32 = 26;
const str_chr: u32 = 24;
const bool_t: u32 = 1;
const bool_f: u32 = 2;

/// The `SNil`/`SCon` chain the emitter builds for a computed String, from
/// codepoints (a String's Chars are codepoints here, not UTF-8 bytes).
fn chain_of(cps: []const u32) Term {
    var acc = zig_ctr_at(str_s0);
    var i = cps.len;
    while (i > 0) {
        i -= 1;
        acc = zig_ctrn(str_scon, &.{
            zig_ctrn(str_chr, &.{.{ .u32 = cps[i] }}),
            acc,
        });
    }
    return acc;
}

/// Is this term the `True`/`False` constructor?
fn is_bool(t: Term, comptime tag: u32) bool {
    return t == .ctr and t.ctr.tag == tag and t.ctr.flds.len == 0;
}

// The three intrinsic wrappers, so a test line says what it checks.
fn str_eq(a: Term, b: Term) Term {
    return string_eq(a, b, str_s0, str_scon, bool_t, bool_f);
}

fn str_has(s: Term, p: Term) Term {
    return string_contains_term(s, p, str_s0, str_scon, bool_t, bool_f);
}

fn str_len(t: Term) Term {
    return string_length(t, str_s0, str_scon);
}

test "string_length counts Chars in both String shapes" {
    arena().reset();
    // A `.str`: codepoints, not bytes — 4 Chars in 10 bytes.
    const s = "aé€𝄞";
    try testing.expectEqual(@as(usize, 10), s.len);
    try testing.expectEqual(@as(u64, 4), str_len(.{ .str = s }).nat);
    try testing.expectEqual(@as(u64, 0), str_len(.{ .str = "" }).nat);
    // The chain the emitter builds: the same 4 Chars, one node each.
    try testing.expectEqual(@as(u64, 4),
        str_len(chain_of(&.{ 'a', 0xE9, 0x20AC, 0x1D11E })).nat);
    // `SNil{}` is the empty String, and `length` is a Nat, not a u32.
    const empty = str_len(chain_of(&.{}));
    try testing.expectEqual(@as(u64, 0), empty.nat);
    try testing.expect(empty == .nat);
    arena().reset();
}

test "string_eq compares Chars across both String shapes" {
    arena().reset();
    // equal, differing, and different lengths (so a prefix is not equal)
    try testing.expect(is_bool(str_eq(.{ .str = "abc" }, .{ .str = "abc" }), bool_t));
    try testing.expect(is_bool(str_eq(.{ .str = "abc" }, .{ .str = "abd" }), bool_f));
    try testing.expect(is_bool(str_eq(.{ .str = "ab" }, .{ .str = "abc" }), bool_f));
    try testing.expect(is_bool(str_eq(.{ .str = "abc" }, .{ .str = "ab" }), bool_f));
    // the empty cases: two empty Strings are equal, an empty one is not "a"
    try testing.expect(is_bool(str_eq(.{ .str = "" }, chain_of(&.{})), bool_t));
    try testing.expect(is_bool(str_eq(chain_of(&.{}), .{ .str = "a" }), bool_f));
    // one of each shape, and a Char is a codepoint on both sides
    try testing.expect(is_bool(
        str_eq(chain_of(&.{ 0xE9, 0x1D11E }), .{ .str = "é𝄞" }), bool_t));
    try testing.expect(is_bool(str_eq(chain_of(&.{ 0xE9 }), .{ .str = "e" }), bool_f));
    arena().reset();
}

test "string_contains starts at a Char, and an empty pattern matches" {
    arena().reset();
    // a match at a Char boundary of a `.str`
    try testing.expect(is_bool(str_has(.{ .str = "aé€𝄞z" }, .{ .str = "é€" }), bool_t));
    try testing.expect(is_bool(str_has(.{ .str = "aé€𝄞z" }, .{ .str = "q" }), bool_f));
    // the tail of a multi-byte Char is not a match start
    try testing.expect(is_bool(str_has(.{ .str = "aé€𝄞z" }, .{ .str = "\xa9" }), bool_f));
    // the empty pattern matches anywhere; an empty text has only that match
    try testing.expect(is_bool(str_has(.{ .str = "" }, .{ .str = "" }), bool_t));
    try testing.expect(is_bool(str_has(.{ .str = "" }, .{ .str = "a" }), bool_f));
    try testing.expect(is_bool(str_has(.{ .str = "abc" }, .{ .str = "abcd" }), bool_f));
    // a chain text with a `.str` pattern, and the other way round
    const banana = chain_of(&.{ 'b', 'a', 'n', 'a', 'n', 'a' });
    try testing.expect(is_bool(str_has(banana, .{ .str = "nan" }), bool_t));
    try testing.expect(is_bool(str_has(banana, .{ .str = "zz" }), bool_f));
    try testing.expect(is_bool(str_has(.{ .str = "banana" }, chain_of(&.{ 'a', 'n', 'a' })), bool_t));
    try testing.expect(is_bool(str_has(chain_of(&.{ 0xE9 }), .{ .str = "é" }), bool_t));
    arena().reset();
}

test "string_append answers with one pinned UTF-8 block" {
    arena().reset();
    const chr = str_chr;
    // two chains: "ab" ++ "cd"
    sink_reset();
    const abcd = string_append(chain_of(&.{ 'a', 'b' }), chain_of(&.{ 'c', 'd' }),
        str_s0, str_scon, chr);
    try io_bytes(&sink_write, abcd, str_s0, str_scon);
    try testing.expectEqualStrings("abcd", sink_text());
    try testing.expectEqual(@as(u64, 4), str_len(abcd).nat);
    // The answer is a `.str`, ONE UTF-8 byte per Char — not a chain. A chain
    // costs 5 cells per Char (`SCon` 3 + `Chr` 2 = 80 bytes), so the
    // 2^21-Char text `string_contains_long` builds would need 160 MiB.
    try testing.expect(abcd == .str);
    try testing.expectEqualStrings("abcd", abcd.str);
    // two `.str` operands are read through, and the answer is flat again
    sink_reset();
    const flat = string_append(.{ .str = "ab" }, .{ .str = "cd" },
        str_s0, str_scon, chr);
    try io_bytes(&sink_write, flat, str_s0, str_scon);
    try testing.expectEqualStrings("abcd", sink_text());
    try testing.expect(flat == .str);
    // a chain on the RIGHT is read through too, and a multi-byte Char keeps
    // its bytes: `é` is two of them, so the block is longer than the Chars
    sink_reset();
    const mixed = string_append(.{ .str = "a" }, chain_of(&.{0xE9}),
        str_s0, str_scon, chr);
    try io_bytes(&sink_write, mixed, str_s0, str_scon);
    try testing.expectEqualStrings("a\xc3\xa9", sink_text());
    try testing.expectEqual(@as(usize, 3), mixed.str.len);
    try testing.expectEqual(@as(u64, 2), str_len(mixed).nat);
    // `append(SNil{}, b)` is `b`, as base.bend's def says; an empty answer is
    // an empty `.str`, not a chain
    try testing.expectEqualStrings("x", string_append(chain_of(&.{}),
        chain_of(&.{'x'}), str_s0, str_scon, chr).str);
    const none = string_append(chain_of(&.{}), chain_of(&.{}), str_s0, str_scon,
        chr);
    try testing.expect(none == .str);
    try testing.expectEqual(@as(usize, 0), none.str.len);
    // and the MATCH emission's conversion reads a `.str` back as the chain
    // every `base.bend` String def `match`es on
    const back = str_chain_term(abcd, str_s0, str_scon, chr);
    try testing.expect(back == .ctr);
    try testing.expectEqual(str_scon, back.ctr.tag);
    try testing.expectEqual(@as(u64, 4), str_len(back).nat);
    // a value that already IS a chain is handed straight back, same cells
    const chain = chain_of(&.{'a'});
    try testing.expectEqual(chain.ctr.flds.ptr,
        str_chain_term(chain, str_s0, str_scon, chr).ctr.flds.ptr);
    arena().reset();
}

test "array_len stops at 31 - lgs" {
    try testing.expectEqual(@as(usize, 1), try array_len(0, 31));
    try testing.expectEqual(@as(usize, 1), try array_len(0, 0));
    try testing.expectEqual(@as(usize, 2), try array_len(1, 0));
    try testing.expectEqual(@as(usize, 8), try array_len(3, 0));
    try testing.expectEqual(@as(usize, 1) << 30, try array_len(30, 1));
    try testing.expectError(error.ArrayTooDeep, array_len(1, 31));
    try testing.expectError(error.ArrayTooDeep, array_len(32, 0));
    try testing.expectError(error.ArrayTooDeep, array_len(0, 32));
    try testing.expectEqual(@as(usize, 1) << 31, try array_len(31, 0));
}

test "array_node_len wants halves of equal length" {
    try testing.expectEqual(@as(usize, 0), try array_node_len(0, 0));
    try testing.expectEqual(@as(usize, 8), try array_node_len(4, 4));
    try testing.expectError(error.ArrayNodeLenMismatch, array_node_len(4, 5));
    try testing.expectError(error.ArrayNodeLenMismatch, array_node_len(0, 1));
}

test "a released array block returns to its free list (MB-02 shape B)" {
    arena().reset();
    const start = arena().live;
    var k: usize = 0;
    // 40,000 arrays, each built, read and released: the frontier never grows,
    // because a released block of a known length comes back from `free`.
    while (k < 40_000) : (k += 1) {
        const a = array_new(.{ .nat = 6 }, .{ .u32 = 7 }, .{ .u32 = 0 });
        try testing.expect(a == .arr);
        try testing.expectEqual(@as(usize, 64), a.arr.len);
        try testing.expectEqual(@as(u32, 7), array_read(a, .{ .u32 = 63 }).u32);
        heap_release(a);
    }
    try testing.expectEqual(start, arena().live);
    try testing.expectEqual(@as(usize, 65), arena().top);
    arena().reset();
}

test "array allocation past the heap is a Step.fail, not a panic" {
    arena().reset();
    // One array of 2^18 cells fills the heap exactly; the next one cannot be
    // served, so the heap latches and `run_loop` reports a fail-stop.
    const big = array_new(.{ .nat = 18 }, .{ .u32 = 0 }, .{ .u32 = 0 });
    try testing.expect(big == .arr);
    try testing.expectEqual(@as(usize, 1) << 18, big.arr.len);
    try testing.expect(!arena().exhausted);
    // the header cell makes the next 2^18 block one cell too many
    const over = array_new(.{ .nat = 18 }, .{ .u32 = 0 }, .{ .u32 = 0 });
    try testing.expect(over == .unit);
    try testing.expect(arena().exhausted);
    const out = run_loop(run_tail(hog_clo, .{ .unit = {} }));
    switch (out) {
        .fail => |why| try testing.expectEqualStrings(ERR_HEAP, why),
        else => return error.TestUnexpectedResult,
    }
    arena().reset();
    try testing.expectEqual(@as(usize, 0), arena().live);
}

test "array_index wraps and a zero length does not trap" {
    try testing.expectEqual(@as(usize, 0), array_index(0, 8));
    try testing.expectEqual(@as(usize, 7), array_index(7, 8));
    try testing.expectEqual(@as(usize, 0), array_index(8, 8));
    try testing.expectEqual(@as(usize, 3), array_index(11, 8));
    try testing.expectEqual(@as(usize, 1), array_index(1, 2));
    try testing.expectEqual(@as(usize, 5), array_index(5, 0));
    try testing.expectEqual(@as(usize, 0), array_index(0, 0));
}

// Atomic Array ops and Array.clone. Each test builds the array the matching
// `tests/run/array_atomic_*.bend` builds, calls the runtime function the ZIG
// text calls, and checks the pair the test's `#|` line asserts: the OLD value
// and the cell the op left behind. `PAIR` is any Sigma tag; only the fields
// are read here.
const PAIR: u32 = 7;

fn cell(a: Term, i: u32) u32 {
    return array_read(a, .{ .u32 = i }).u32;
}

test "array_clone copies the cells, so a write through one is unseen" {
    arena().reset();
    const a = array_new(.{ .nat = 0 }, .{ .u32 = 1 }, .{ .u32 = 0 });
    const r = array_clone(a, PAIR);
    const orig = r.ctr.flds[0];
    const copy = r.ctr.flds[1];
    try testing.expect(orig.arr.ptr != copy.arr.ptr);
    _ = array_set(copy, .{ .u32 = 0 }, .{ .u32 = 9 });
    try testing.expectEqual(@as(u32, 1), cell(orig, 0));
    try testing.expectEqual(@as(u32, 9), cell(copy, 0));
    arena().reset();
}

test "array_new gives each cell its own owner, so a sibling release cannot free it (#98)" {
    arena().reset();
    const rec = zig_ctrn(PAIR, &.{ Term{ .u32 = 3 }, Term{ .u32 = 4 } });
    const a = array_new(.{ .nat = 1 }, rec, .{ .u32 = 0 });
    try testing.expectEqual(@as(usize, 2), a.arr.len);
    // The two cells alias ONE block, and each cell holds an owner of it.
    try testing.expectEqual(a.arr[0].ctr.flds.ptr, a.arr[1].ctr.flds.ptr);
    // Handing cell 0 out and releasing it — what a `Sigma` pair does when its
    // arm is spent — must leave the sibling whole. With a single shared owner
    // the block died here, which is the #98 read of recycled cells.
    const got = array_read(a, .{ .u32 = 0 });
    heap_release(got);
    try testing.expectEqual(@as(u32, 3), array_read(a, .{ .u32 = 1 }).ctr.flds[0].u32);
    // A write through one cell is not visible through the other: the write
    // replaces the CELL, it does not mutate the block the cells share.
    _ = array_set(a, .{ .u32 = 1 }, zig_ctrn(PAIR, &.{ Term{ .u32 = 9 }, Term{ .u32 = 8 } }));
    try testing.expectEqual(@as(u32, 3), array_read(a, .{ .u32 = 0 }).ctr.flds[0].u32);
    try testing.expectEqual(@as(u32, 9), array_read(a, .{ .u32 = 1 }).ctr.flds[0].u32);
    arena().reset();
}

test "array_atomic_add wraps at 2^32 and answers the old value" {
    arena().reset();
    const a = array_new(.{ .nat = 0 }, .{ .u32 = 4294967295 }, .{ .u32 = 0 });
    const r = array_atomic_add(a, .{ .u32 = 0 }, .{ .u32 = 1 }, PAIR);
    try testing.expectEqual(@as(u32, 4294967295), r.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 0), cell(r.ctr.flds[0], 0));
    arena().reset();
}

test "array_atomic_and keeps the top bit and answers the old maximum" {
    arena().reset();
    const a = array_new(.{ .nat = 0 }, .{ .u32 = 4294967295 }, .{ .u32 = 0 });
    const r = array_atomic_and(a, .{ .u32 = 0 }, .{ .u32 = 2147483648 }, PAIR);
    try testing.expectEqual(@as(u32, 4294967295), r.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 2147483648), cell(r.ctr.flds[0], 0));
    arena().reset();
}

test "array_atomic_or sets every bit and answers the top bit alone" {
    arena().reset();
    const a = array_new(.{ .nat = 0 }, .{ .u32 = 2147483648 }, .{ .u32 = 0 });
    const r = array_atomic_or(a, .{ .u32 = 0 }, .{ .u32 = 2147483647 }, PAIR);
    try testing.expectEqual(@as(u32, 2147483648), r.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 4294967295), cell(r.ctr.flds[0], 0));
    arena().reset();
}

test "array_atomic_xor clears every bit and answers the old maximum" {
    arena().reset();
    const a = array_new(.{ .nat = 0 }, .{ .u32 = 4294967295 }, .{ .u32 = 0 });
    const r = array_atomic_xor(a, .{ .u32 = 0 }, .{ .u32 = 4294967295 }, PAIR);
    try testing.expectEqual(@as(u32, 4294967295), r.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 0), cell(r.ctr.flds[0], 0));
    arena().reset();
}

test "array_atomic_min stores the smaller, both orderings" {
    arena().reset();
    const a = array_new(.{ .nat = 1 }, .{ .u32 = 5 }, .{ .u32 = 0 });
    _ = array_set(a, .{ .u32 = 1 }, .{ .u32 = 9 });
    // min(5, 7) keeps 5 and answers 5
    const r0 = array_atomic_min(a, .{ .u32 = 0 }, .{ .u32 = 7 }, PAIR);
    try testing.expectEqual(@as(u32, 5), r0.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 5), cell(r0.ctr.flds[0], 0));
    // min(9, 7) stores 7 and answers 9
    const r1 = array_atomic_min(r0.ctr.flds[0], .{ .u32 = 1 }, .{ .u32 = 7 }, PAIR);
    try testing.expectEqual(@as(u32, 9), r1.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 7), cell(r1.ctr.flds[0], 1));
    arena().reset();
}

test "array_atomic_max stores the larger, both orderings" {
    arena().reset();
    const a = array_new(.{ .nat = 1 }, .{ .u32 = 5 }, .{ .u32 = 0 });
    _ = array_set(a, .{ .u32 = 1 }, .{ .u32 = 9 });
    // max(5, 7) stores 7 and answers 5
    const r0 = array_atomic_max(a, .{ .u32 = 0 }, .{ .u32 = 7 }, PAIR);
    try testing.expectEqual(@as(u32, 5), r0.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 7), cell(r0.ctr.flds[0], 0));
    // max(9, 7) keeps 9 and answers 9
    const r1 = array_atomic_max(r0.ctr.flds[0], .{ .u32 = 1 }, .{ .u32 = 7 }, PAIR);
    try testing.expectEqual(@as(u32, 9), r1.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 9), cell(r1.ctr.flds[0], 1));
    arena().reset();
}

test "array_atomic_exch answers the old value and stores the new" {
    arena().reset();
    const a = array_new(.{ .nat = 0 }, .{ .u32 = 11 }, .{ .u32 = 0 });
    const r = array_atomic_exch(a, .{ .u32 = 0 }, .{ .u32 = 22 }, PAIR);
    try testing.expectEqual(@as(u32, 11), r.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 22), cell(r.ctr.flds[0], 0));
    arena().reset();
}

test "array_atomic_cas writes only on a match, and reports the cell" {
    arena().reset();
    const a = array_new(.{ .nat = 0 }, .{ .u32 = 7 }, .{ .u32 = 0 });
    // expecting 5 with 7 in the cell: NO write, and the answer is 7
    const bad = array_atomic_cas(a, .{ .u32 = 0 }, .{ .u32 = 5 }, .{ .u32 = 9 }, PAIR);
    try testing.expectEqual(@as(u32, 7), bad.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 7), cell(bad.ctr.flds[0], 0));
    // expecting 7 now: the write lands, and the answer is the old 7
    const ok = array_atomic_cas(bad.ctr.flds[0], .{ .u32 = 0 }, .{ .u32 = 7 }, .{ .u32 = 9 }, PAIR);
    try testing.expectEqual(@as(u32, 7), ok.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 9), cell(ok.ctr.flds[0], 0));
    arena().reset();
}

test "array_atomic_fadd rounds to binary32, not binary64" {
    arena().reset();
    // 2^24 + 1 is not f32-representable: an f64 add answers 16777217
    const a = array_new(.{ .nat = 0 }, .{ .f32 = 16777216.0 }, .{ .u32 = 0 });
    const r = array_atomic_fadd(a, .{ .u32 = 0 }, .{ .f32 = 1.0 }, PAIR);
    try testing.expectEqual(@as(f32, 16777216.0), r.ctr.flds[1].f32);
    try testing.expectEqual(@as(f32, 16777216.0), array_read(r.ctr.flds[0], .{ .u32 = 0 }).f32);
    arena().reset();
}

test "run_loop reaches a value" {
    chain_box = .{ .limit = 0 };
    try testing.expectEqual(@as(u32, 0), chain_box.steps);
    chain_box = .{ .limit = 1 };
    const out = run_loop(run_tail(chain_clo, .{ .nat = 7 }));
    switch (out) {
        .value => |v| try testing.expectEqual(@as(u64, 7), v.nat),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), chain_box.steps);
    // a value that is not a tail step passes straight through
    const v = run_loop(.{ .value = .{ .unit = {} } });
    try testing.expectEqual(Step.value, std.meta.activeTag(v));
}

test "run_loop turns a closure error into a fail-stop" {
    const out = run_loop(run_tail(boom_clo, .{ .unit = {} }));
    switch (out) {
        .fail => |why| try testing.expectEqualStrings(ERR_NAT_MAX, why),
        else => return error.TestUnexpectedResult,
    }
}

// #66's shape: an eager tier-1 effect answers `Unit` where `base.bend`'s
// `IO.bind` applies it as the `IO` it should have been. Before this check,
// `run_clo` read `.clo` off the `.unit` term, built a `.tail` around the
// garbage code pointer and `run_loop` called it — a wasm trap with no text.
// A native build segfaults on that call; the point of the check is that this
// test can run at all.
test "applying a value that is not a closure is a named fail-stop" {
    const not_clo = [_]Term{
        .{ .unit = {} },
        .{ .nat = 7 },
        .{ .u32 = 3 },
        .{ .str = "x" },
        zig_ctrn(52, &.{.{ .u32 = 1 }}),
    };
    for (not_clo) |t| {
        const out = run_loop(run_clo(t, .{ .unit = {} }));
        switch (out) {
            .fail => |why| try testing.expectEqualStrings(ERR_NOT_CLO, why),
            else => return error.TestUnexpectedResult,
        }
    }
    // ... and a real closure still becomes a tail step the loop follows.
    chain_box = .{ .limit = 1 };
    switch (run_loop(run_clo(.{ .clo = chain_clo }, .{ .nat = 7 }))) {
        .value => |v| try testing.expectEqual(@as(u64, 7), v.nat),
        else => return error.TestUnexpectedResult,
    }
}

test "an eager effect's value is handed to its IO continuation" {
    // `base.bend`'s `IO.bind(m, f)` is `m(kont)`: the tier-1 effects run
    // EAGERLY, so `m` is the value they produced rather than a function that
    // would pass it on. The continuation is the closure on the other side, and
    // it is applied to that value — this is the composition, not a second one.
    const k = Term{ .clo = .{ .f = bend_entry_kont, .env = NO_ENV } };
    for ([_]Term{ .{ .unit = {} }, .{ .nat = 7 }, .{ .u32 = 3 } }) |v| {
        switch (run_loop(run_clo(v, k))) {
            .value => |got| try testing.expectEqual(v, got),
            else => return error.TestUnexpectedResult,
        }
    }
    // A value with no continuation either side is still a named fail-stop.
    switch (run_loop(run_clo(.{ .unit = {} }, .{ .nat = 1 }))) {
        .fail => |why| try testing.expectEqualStrings(ERR_NOT_CLO, why),
        else => return error.TestUnexpectedResult,
    }
}

/// One layer of an IO action: it ignores its argument (the erased `@-R` of
/// `IO(A)` is a real closure in this lane) and answers the next layer.
fn drive_layer(_: *anyopaque, _: Term) anyerror!Step {
    return .{ .value = .{ .clo = .{ .f = drive_final, .env = NO_ENV } } };
}

/// The action's own continuation layer: it answers the value the program
/// settles on, and records whether the entry handed it a CONTINUATION (the
/// closure `bend_drive` applies the action to) rather than a bare `Unit`.
var drive_kont_was_clo: bool = false;
fn drive_final(_: *anyopaque, x: Term) anyerror!Step {
    drive_kont_was_clo = x == .clo;
    return .{ .value = .{ .nat = 11 } };
}

test "bend_drive applies an IO action to the entry continuation until it settles" {
    arena().reset();
    drive_kont_was_clo = false;
    const v = zig_entry(struct {
        fn run() Term {
            return bend_drive(.{ .clo = .{ .f = drive_layer, .env = NO_ENV } });
        }
    }.run);
    // The two layers were applied to the entry continuation, and the answer is
    // the value the last one produced — not another closure.
    try testing.expect(drive_kont_was_clo);
    try testing.expectEqual(@as(u64, 11), v.nat);
    // The entry reset reclaims the closures the drive created.
    try testing.expectEqual(@as(usize, 0), arena().live);
    arena().reset();
}

test "bend_drive answers a value that is not a closure unchanged" {
    // A pure `main`'s value is not an action: driving it must not apply it.
    arena().reset();
    const u = bend_drive(.{ .u32 = 42 });
    try testing.expectEqual(@as(u32, 42), u.u32);
    const n = bend_drive(.{ .nat = 9007199254740993 });
    try testing.expectEqual(@as(u64, 9007199254740993), n.nat);
    const s = bend_drive(.{ .str = "y" });
    try testing.expectEqualStrings("y", s.str);
    try testing.expect(ENTRY_DRIVE_MAX > 0);
    try testing.expect(std.mem.startsWith(u8, ERR_ENTRY_DRIVE, "bend: "));
    arena().reset();
}

test "a fail-stop's text is what the panic handler is handed" {
    // `panic_with_text` is the root panic handler (see "Panic" above); a
    // freestanding module writes `msg` to `env.io_print_err` and then traps,
    // so the text exists in the module instead of being dropped by
    // `std.debug.defaultPanic`'s `@trap()`. Natively it defers to the default
    // handler, which is why this test asserts on the text it is given rather
    // than on a write.
    try testing.expect(ERR_NOT_CLO.len > 0);
    try testing.expect(ERR_TAIL_ESCAPED.len > 0);
    try testing.expect(std.mem.startsWith(u8, ERR_NOT_CLO, "bend: "));
    try testing.expect(std.mem.startsWith(u8, ERR_TAIL_ESCAPED, "bend: "));
}

test "run_loop survives 1,000,000 consecutive tail steps" {
    chain_box = .{ .limit = 1_000_000 };
    const x = Term{ .nat = 7 };
    const out = run_loop(run_tail(chain_clo, x));
    // The chain threads the box's x and returns the step's input, exactly as
    // `RuntimeJs` does (`r = r.f(r.x)`); the counter is what proves it ran.
    try testing.expectEqual(@as(u32, 1_000_000), chain_box.steps);
    switch (out) {
        .value => |v| try testing.expectEqual(@as(u64, 7), v.nat),
        else => return error.TestUnexpectedResult,
    }
}

// Memory tests
// ------------
// Two things the ownership story must prove: that running out is a fail-stop
// and not a panic, and that a structure built and taken apart leaves the heap
// exactly as it found it.

/// A tail step that allocates on every turn, so `run_loop` can be driven into
/// an exhausted heap without the test having to size anything by hand.
const Hog = struct {
    fn step(_: *anyopaque, x: Term) anyerror!Step {
        const a = arena().alloc(2) catch return run_tail(hog_clo, x);
        a[0] = x;
        a[1] = .{ .nat = 1 };
        return run_tail(hog_clo, .{ .ctr = .{ .tag = 1, .flds = a } });
    }
};

const hog_clo = Clo{ .f = Hog.step, .env = undefined };

test "an exhausted heap is a Step.fail, not a panic" {
    arena().reset();
    try testing.expect(!arena().exhausted);
    const out = run_loop(run_tail(hog_clo, .{ .unit = {} }));
    try testing.expect(arena().exhausted);
    switch (out) {
        .fail => |why| try testing.expectEqualStrings(ERR_HEAP, why),
        else => return error.TestUnexpectedResult,
    }
    // and the allocator reports it rather than trapping
    try testing.expectError(error.OutOfMemory, arena().alloc(HEAP_CELLS));
    try testing.expectEqualStrings(ERR_HEAP, err_text(error.OutOfMemory));
    arena().reset();
    try testing.expectEqual(@as(usize, 0), arena().live);
}

test "a structure built and taken apart leaks nothing" {
    arena().reset();
    const start = arena().live;
    try testing.expectEqual(@as(usize, 0), start);

    // a three-field constructor, twice, exactly as the emitter builds them
    const a = zig_ctrn(7, &.{ .{ .u32 = 1 }, .{ .u32 = 2 }, .{ .u32 = 3 } });
    const b = zig_ctrn(8, &.{ a, .{ .nat = 9 } });
    try testing.expectEqual(@as(usize, 2), arena().live);
    try testing.expectEqual(@as(u32, 7), b.ctr.flds[0].ctr.tag);
    try testing.expectEqual(@as(u32, 3), b.ctr.flds[0].ctr.flds[2].u32);

    // a match copies the fields out and spends the scrutinee: the field is
    // RETAINED at the lift, so the block's release (which takes its fields
    // with it) leaves the lifted value whole
    heap_retain(a);
    heap_release(b);
    try testing.expectEqual(@as(u32, 7), a.ctr.tag);
    heap_release(a);
    try testing.expectEqual(start, arena().live);

    // zero-field constructors never touch the heap at all
    const z = zig_ctrn(51, &.{});
    try testing.expectEqual(@as(u32, 51), z.ctr.tag);
    try testing.expectEqual(@as(usize, 0), z.ctr.flds.len);
    heap_release(z);
    try testing.expectEqual(start, arena().live);

    // a released block comes back on the free list, not from the frontier
    const top = arena().top;
    const c = zig_ctrn(7, &.{ .{ .u32 = 4 }, .{ .u32 = 5 }, .{ .u32 = 6 } });
    try testing.expectEqual(top, arena().top);
    try testing.expectEqual(@as(u32, 5), c.ctr.flds[1].u32);
    heap_release(c);
    try testing.expectEqual(start, arena().live);

    // and the same through the `Allocator` face, so a leak shows up as a
    // `DebugAllocator`-style count that did not return to zero
    const al = arena().allocator();
    const block = try al.alloc(Term, 4);
    try testing.expectEqual(@as(usize, 1), arena().live);
    al.free(block);
    try testing.expectEqual(start, arena().live);
    arena().reset();
}

// MB-02 shape B: the reference count. Every one of these four is a property of
// the mechanism that replaced `array_mark`/`array_release_to`, so they are
// written against the same primitives the emitted code calls.

test "retain and release pair, and the block survives until the last release" {
    arena().reset();
    const start = arena().live;
    const a = zig_ctrn(7, &.{ .{ .u32 = 1 }, .{ .u32 = 2 } });
    try testing.expectEqual(@as(usize, 1), arena().live);
    // two more owners of the same block: a copy into a closure env, a copy
    // into a field block. The count is 3 and the cells must not move.
    heap_retain(a);
    heap_retain(a);
    try testing.expectEqual(@as(u64, 3), arena().cells[0].nat);
    // two releases leave it live and READABLE: nothing was pushed back
    heap_release(a);
    heap_release(a);
    try testing.expectEqual(@as(usize, 1), arena().live);
    try testing.expectEqual(@as(u32, 2), a.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 7), a.ctr.tag);
    // the last one takes it to zero
    heap_release(a);
    try testing.expectEqual(start, arena().live);
    arena().reset();
}

test "a block returned to its free list at zero, and handed out again" {
    arena().reset();
    const start = arena().live;
    const a = zig_ctrn(7, &.{ .{ .u32 = 1 }, .{ .u32 = 2 }, .{ .u32 = 3 } });
    const top = arena().top;
    try testing.expectEqual(@as(usize, 4), top); // 3 fields + the header
    heap_release(a);
    try testing.expectEqual(start, arena().live);
    // at zero the block is on `free[4]`, not merely forgotten: the next
    // three-field constructor comes from the free list, not the frontier
    try testing.expectEqual(@as(usize, 0), arena().free[4]);
    const b = zig_ctrn(9, &.{ .{ .u32 = 4 }, .{ .u32 = 5 }, .{ .u32 = 6 } });
    try testing.expectEqual(top, arena().top);
    try testing.expectEqual(@as(usize, NONE), arena().free[4]);
    try testing.expectEqual(@as(u32, 9), b.ctr.tag);
    try testing.expectEqual(@as(u32, 6), b.ctr.flds[2].u32);
    heap_release(b);
    try testing.expectEqual(start, arena().live);
    arena().reset();
}

test "a double release is refused, named, and does not corrupt the free list" {
    arena().reset();
    const a = zig_ctrn(7, &.{ .{ .u32 = 1 }, .{ .u32 = 2 } });
    heap_release(a);
    try testing.expect(!arena().exhausted);
    // the second release is the MB-02 failure: it must not push the same cell
    // twice, because that makes `free[n]` a self-loop and hands one block to
    // two constructors.
    heap_release(a);
    try testing.expect(arena().exhausted);
    try testing.expectEqualStrings(ERR_DOUBLE_FREE, arena().why.?);
    // the free list still has exactly one block on it, and it is not a loop
    try testing.expectEqual(@as(usize, 0), arena().free[3]);
    try testing.expectEqual(@as(usize, NONE), @as(usize, @intCast(arena().cells[0].nat)));
    // ... and it is still handed out once, correctly
    const b = zig_ctrn(8, &.{ .{ .u32 = 9 }, .{ .u32 = 10 } });
    try testing.expectEqual(@as(u32, 8), b.ctr.tag);
    try testing.expectEqual(@as(u32, 10), b.ctr.flds[1].u32);
    // a retain of a block that is gone is refused too, never a bumped count
    arena().reset();
    arena().exhausted = false;
    arena().why = null;
    const c = zig_ctrn(7, &.{.{ .u32 = 1 }});
    heap_release(c);
    heap_retain(c);
    try testing.expect(arena().exhausted);
    try testing.expectEqualStrings(ERR_RETAIN_DEAD, arena().why.?);
    arena().reset();
}

test "a field an arm never names is freed with the block (MB-05)" {
    arena().reset();
    const start = arena().live;
    // `P{q, b}` where the arm names only `b`: `q` is dropped, and before this
    // fix it was dropped WITHOUT a release — one block lost per match. The
    // block's own release now takes it.
    const q = zig_ctrn(1, &.{ .{ .u32 = 7 }, .{ .u32 = 8 } });
    const p = zig_ctrn(2, &.{ q, .{ .u32 = 9 } });
    try testing.expectEqual(@as(usize, 2), arena().live);
    const b = p.ctr.flds[1];
    heap_release(p);
    try testing.expectEqual(@as(usize, 0), arena().live);
    try testing.expectEqual(@as(u32, 9), b.u32);
    // and the cells came back: the next block of that size is free-listed
    try testing.expect(arena().free[3] != NONE);
    try testing.expectEqual(start, arena().live);
    arena().reset();
}

test "a `+`-duplicated constructor is retained once per owner (MB-04/MB-05)" {
    arena().reset();
    const start = arena().live;
    // the probe: `+p = mk(1)` used twice. One block, two owners, so the
    // emitter retains once. Both owners spend their own count; the block is
    // live until the last one and gone after it — never a double release.
    const p = zig_ctrn(51, &.{ .{ .u32 = 1 }, .{ .u32 = 2 } });
    try testing.expectEqual(@as(usize, 1), arena().live);
    heap_retain(p); // the second owner the `+` binder needs
    try testing.expectEqual(@as(u64, 2), arena().cells[0].nat);
    // owner 1: a match lifts both fields and spends the block
    heap_retain(p.ctr.flds[0]);
    heap_retain(p.ctr.flds[1]);
    heap_release(p);
    try testing.expectEqual(@as(usize, 1), arena().live);
    try testing.expectEqual(@as(u32, 2), p.ctr.flds[1].u32);
    // owner 2: the same match again, on the same block
    heap_release(p);
    try testing.expectEqual(start, arena().live);
    try testing.expect(!arena().exhausted);
    // one release too many is still a NAMED failure, not a silent re-use
    heap_release(p);
    try testing.expect(arena().exhausted);
    try testing.expectEqualStrings(ERR_DOUBLE_FREE, arena().why.?);
    arena().reset();
}

test "a tree built and taken apart returns live to its start" {
    arena().reset();
    const start = arena().live;
    // a two-level tree: three field blocks, the leaves owned by the root
    const l = zig_ctrn(1, &.{ .{ .u32 = 1 }, .{ .u32 = 2 } });
    const r = zig_ctrn(1, &.{ .{ .u32 = 3 }, .{ .u32 = 4 } });
    const root = zig_ctrn(2, &.{ l, r });
    try testing.expectEqual(@as(usize, 3), arena().live);
    try testing.expectEqual(@as(usize, 3), arena().peak);
    // take it apart exactly as the emitter does: lift each field (which
    // retains it), release the parent, then release each field in turn
    const fl = root.ctr.flds[0];
    const fr = root.ctr.flds[1];
    heap_retain(fl);
    heap_retain(fr);
    heap_release(root);
    try testing.expectEqual(@as(usize, 2), arena().live);
    try testing.expectEqual(@as(u32, 1), fl.ctr.flds[0].u32);
    try testing.expectEqual(@as(u32, 4), fr.ctr.flds[1].u32);
    heap_release(fl);
    heap_release(fr);
    try testing.expectEqual(start, arena().live);
    try testing.expect(!arena().exhausted);
    // the frontier never moved after the first build, so the cells came back
    try testing.expectEqual(@as(usize, 9), arena().top);
    arena().reset();
}

/// The two shapes a synthesised closure function has: one that reads its
/// environment, and one that captured nothing and ignores it.
fn env_read(env: *anyopaque, _: Term) anyerror!Step {
    const e: [*]const Term = @ptrCast(@alignCast(env));
    return .{ .value = e[0] };
}

fn env_ignore(_: *anyopaque, _: Term) anyerror!Step {
    return .{ .value = .{ .nat = 42 } };
}

test "each closure creation gets its own env block (MB-07)" {
    arena().reset();
    const start = arena().live;

    // one lambda site, two creations: the second must not disturb the first
    const a = zig_clo_env(env_read, &.{.{ .nat = 10 }});
    const b = zig_clo_env(env_read, &.{.{ .nat = 20 }});
    try testing.expectEqual(@as(usize, 2), arena().live - start);
    try testing.expect(a.clo.env != b.clo.env);
    const x = run_val(run_clo(a, .{ .unit = {} }));
    const y = run_val(run_clo(b, .{ .unit = {} }));
    try testing.expectEqual(@as(u64, 10), x.nat);
    try testing.expectEqual(@as(u64, 20), y.nat);
    // applying a closure spends its one env owner: the captures were copied
    // into the body before it returned, so the block is back on the free list.
    try testing.expectEqual(@as(usize, 0), arena().live - start);

    // zero captures: a documented null the function ignores, never `undefined`
    const z = zig_clo_env(env_ignore, &.{});
    try testing.expect(NO_ENV == z.clo.env);
    try testing.expectEqual(@as(u64, 42), run_val(run_clo(z, .{ .unit = {} })).nat);
    try testing.expectEqual(@as(usize, 0), arena().live - start);

    arena().reset();
    try testing.expectEqual(@as(usize, 0), arena().live);
}

/// What `entry_body` saw when the entry it ran inside handed it the heap.
var entry_probe_live: usize = std.math.maxInt(usize);
var entry_probe_top: usize = std.math.maxInt(usize);

test "MB-02 invariant: a live Term is never read from a recycled block" {
    // The contract MB-02 is about. Two names for one block must both keep
    // reading the right fields however much the heap is used afterwards, which
    // is exactly what a release under a live `Term` destroys.
    //
    // This test pins the runtime half. The emitter half is NOT fixed on this
    // branch: `zig_match`'s prong and `zig_region`'s frontier rollback both
    // release blocks that live `Term`s still point into (see
    // `docs/handoff-bend-zig-mb02-2026-12-04.md`), so a program that exercises
    // them reads a free-list link here instead of `7`. Withholding every
    // release makes this test's property hold for real programs but leaks
    // per call, which exhausts the heap on `queens` — the canary — so the
    // release sites are left as they are and the diagnosis is the deliverable.
    arena().reset();

    const t = zig_ctrn(52, &.{ .{ .u32 = 7 }, .{ .u32 = 8 }, .{ .u32 = 9 } });
    const alias = t; // a copy of the Term, not a copy of the block
    try testing.expectEqual(@as(usize, 1), arena().live);

    // Churn the heap hard enough that a recycling heap would have reused the
    // block under `t` many times over.
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        const junk = zig_ctrn(53, &.{.{ .nat = i }});
        try testing.expectEqual(@as(u64, i), junk.ctr.flds[0].nat);
    }
    try testing.expectEqual(@as(usize, 257), arena().live);

    // The stale-read fingerprint of MB-02 was a `.nat` here (a free-list link
    // written over the head cell by `Heap.release`).
    try testing.expectEqual(@as(u32, 52), t.ctr.tag);
    try testing.expectEqual(@as(u32, 7), alias.ctr.flds[0].u32);
    try testing.expectEqual(@as(u32, 8), alias.ctr.flds[1].u32);
    try testing.expectEqual(@as(u32, 9), alias.ctr.flds[2].u32);

    // The entry reset is what reclaims them, and it does so on both sides.
    _ = zig_entry(struct {
        fn body() Term {
            _ = zig_ctrn(54, &.{.{ .u32 = 1 }});
            return .{ .unit = {} };
        }
    }.body);
    try testing.expectEqual(@as(usize, 0), arena().live);
    try testing.expectEqual(@as(usize, 0), arena().top);

    arena().reset();
}

test "an entry resets the frontier on the way in and on the way out" {
    const Body = struct {
        fn run() Term {
            // `zig_entry` reset before calling this: nothing from the previous
            // call may still be live, and the frontier is back at zero.
            entry_probe_live = arena().live;
            entry_probe_top = arena().top;
            // Leak one block on purpose. A value that is never matched is
            // never released — MB-03's second cause (MB-04/MB-05) — so `live`
            // climbs *within* the call and the entry reset cannot fix it.
            _ = zig_ctrn(7, &.{.{ .u32 = 1 }});
            return .{ .u32 = 42 };
        }
    };

    // A previous call left a block behind and exhausted the frontier.
    arena().reset();
    _ = zig_ctrn(9, &.{ .{ .u32 = 1 }, .{ .u32 = 2 } });
    try testing.expectEqual(@as(usize, 1), arena().live);
    try testing.expectEqual(@as(usize, 3), arena().top);

    const v = zig_entry(Body.run);
    try testing.expectEqual(@as(u32, 42), v.u32);
    // The way in: the body saw an empty heap, not the previous call's.
    try testing.expectEqual(@as(usize, 0), entry_probe_live);
    try testing.expectEqual(@as(usize, 0), entry_probe_top);
    // The way out: `live` is back where it started and the frontier is gone.
    try testing.expectEqual(@as(usize, 0), arena().live);
    try testing.expectEqual(@as(usize, 0), arena().top);
    try testing.expect(!arena().exhausted);
    // ... but the block the body leaked is still visible as this entry's peak.
    // That is cause (2) of MB-03, unfixed here and reported, not hidden.
    try testing.expectEqual(@as(usize, 1), arena().peak);

    arena().reset();
}

// A sink for `io_bytes` that appends to a fixed buffer, so a test can read the
// bytes back without a host.
var sink_buf: [64]u8 = undefined;
var sink_len: usize = 0;

fn sink_write(ptr: [*]const u8, n: usize) callconv(.c) void {
    @memcpy(sink_buf[sink_len..][0..n], ptr[0..n]);
    sink_len += n;
}

fn sink_reset() void {
    sink_len = 0;
}

fn sink_text() []const u8 {
    return sink_buf[0..sink_len];
}

test "io_bytes prints a String, a cons-chain String, and names anything else" {
    // The two shapes a String takes here, with the tags the emitter passes in.
    const s0: u32 = 25;
    const scon: u32 = 26;
    const char: u32 = 24;

    // A `.str`, the literal/host shape.
    sink_reset();
    try io_bytes(&sink_write, .{ .str = "hi" }, s0, scon);
    try testing.expectEqualStrings("hi", sink_text());

    // The `SNil`/`SCon` chain the emitter builds for a computed String: "aé".
    sink_reset();
    const tail = zig_ctrn(scon, &.{
        zig_ctrn(char, &.{.{ .u32 = 0xE9 }}),
        zig_ctrn(s0, &.{}),
    });
    try io_bytes(&sink_write, zig_ctrn(scon, &.{
        zig_ctrn(char, &.{.{ .u32 = 'a' }}),
        tail,
    }), s0, scon);
    try testing.expectEqualStrings("a\xc3\xa9", sink_text());

    // A term that is not a String is a NAMED failure, not an empty line.
    try testing.expectError(error.NotAString, io_bytes(&sink_write, .{ .u32 = 42 }, s0, scon));
    try testing.expectError(error.NotAString, io_bytes(&sink_write, .{ .nat = 42 }, s0, scon));
    try testing.expectError(error.NotAString, io_bytes(&sink_write, .{ .unit = {} }, s0, scon));
    // A constructor of the wrong shape is not silently treated as text either.
    try testing.expectError(error.NotAString, io_bytes(&sink_write, zig_ctrn(7, &.{.{ .u32 = 1 }}), s0, scon));
    try testing.expectEqualStrings(ERR_IO_NOT_STRING, err_text(error.NotAString));
}

// Tier-2 effects
// --------------
//
// Both effects get their input from `bend2/effs/now.zig` and
// `bend2/effs/args.zig`: each declares the `env` import for a freestanding
// module and reads the native clock / the kernel's own argv otherwise. The test
// here calls the pure half (`io_now_at`, `io_args_from`) with the value that
// source answers, which is the whole of what the effect adds.

test "io_now_term answers a host millisecond stamp as a Nat" {
    // The stub host value: a monotonic clock a little past the epoch.
    const stub_ms: u64 = 1700000000123;
    const t = io_now_at(stub_ms);
    try testing.expectEqual(@as(u64, 1700000000123), zig_nat(t));
    try testing.expectEqual(.nat, std.meta.activeTag(t));

    // A zero stamp is a real answer, not "the host had no clock".
    const zero = io_now_at(0);
    try testing.expectEqual(@as(u64, 0), zig_nat(zero));

    // The full Nat range survives: no truncation to 32 bits.
    const big = io_now_at(NAT_MAX);
    try testing.expectEqual(NAT_MAX, zig_nat(big));
}

test "io_args_from builds the host's NUL-separated arguments as a List<String>" {
    // The stub host value and the book's two tags, as the emitter would pass
    // them. The tags are arbitrary here: the shape is what is under test.
    const stub_blob = "prog\x00--flag";
    const nil_tag: u32 = 3;
    const con_tag: u32 = 4;

    const xs = io_args_from(stub_blob, nil_tag, con_tag);
    // Head first, the way `io_argv` and `cli_args` order them.
    try testing.expectEqual(con_tag, xs.ctr.tag);
    try testing.expectEqualStrings("prog", xs.ctr.flds[0].str);
    const second = xs.ctr.flds[1];
    try testing.expectEqual(con_tag, second.ctr.tag);
    try testing.expectEqualStrings("--flag", second.ctr.flds[0].str);
    // The tail is the empty list, a zero-field `Nil`: no cell, no owner.
    const nil = second.ctr.flds[1];
    try testing.expectEqual(nil_tag, nil.ctr.tag);
    try testing.expectEqual(@as(usize, 0), nil.ctr.flds.len);

    // One argument is one `Con`.
    const one = io_args_from("solo", nil_tag, con_tag);
    try testing.expectEqual(con_tag, one.ctr.tag);
    try testing.expectEqualStrings("solo", one.ctr.flds[0].str);
    try testing.expectEqual(nil_tag, one.ctr.flds[1].ctr.tag);

    // A leading separator is an EMPTY argv[0], not the end of the blob.
    const empty_head = io_args_from("\x00x", nil_tag, con_tag);
    try testing.expectEqual(con_tag, empty_head.ctr.tag);
    try testing.expectEqualStrings("", empty_head.ctr.flds[0].str);
    try testing.expectEqualStrings("x", empty_head.ctr.flds[1].ctr.flds[0].str);
    try testing.expectEqual(nil_tag, empty_head.ctr.flds[1].ctr.flds[1].ctr.tag);

    // The documented empty default: a host that supplies nothing is `Nil`,
    // not a trap and not a `Con` with an empty head.
    const none = io_args_from("", nil_tag, con_tag);
    try testing.expectEqual(nil_tag, none.ctr.tag);
    try testing.expectEqual(@as(usize, 0), none.ctr.flds.len);

    // The heads borrow the blob: no copy, so the bytes are the host's.
    try testing.expectEqual(@as(usize, 4), xs.ctr.flds[0].str.len);
    try testing.expectEqual(@as(u8, 'p'), xs.ctr.flds[0].str[0]);
}
