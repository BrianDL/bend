// heap
// ====
//
// `heap.check` for the Zig target: a PURE REPORT of the arena's high-water
// mark. The definition is the per-test C effect (`tests/run/list_rebox_sum.c`,
// `tests/reg/closure_value_owns.c`), whose whole body is
//
//     if (f[0] != f[1]) err_fail("unexpected reboxing result");
//     u32 pages = a32_load(a32_at(e.mem, H_BUMP));
//     if (f[2] && pages > f[2] + (QUANTUM >> PAGE_BITS))
//       err_fail("list reboxing retains heap pages");
//     return (Term)pages;
//
// — three reads and a return. It FREES nothing and it RETAINS nothing: the
// arguments are `U32`s, not heap blocks, and the answer is the bump pointer.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, the way the C lane
// concatenates `effs/*.c`. It declares no imports of its own.
//
// What differs from the C lane, and why:
//
//   * There is no `H_BUMP`. The C arena is a bump allocator over pages, so its
//     high-water mark IS a page count. The Zig arena is a fixed `HEAP_CELLS`
//     array whose frontier `top` only moves up when a free list cannot serve,
//     so `top` is the same quantity in CELLS — monotonically non-decreasing,
//     never reset inside an entry. The report is that number.
//   * The growth bound is one RECYCLE CLASS (`HEAP_MAX_RECYCLE` cells) instead
//     of one allocation quantum, because that is the largest block the arena
//     can have to grow by for a fresh one: past it, a block is kept, not
//     recycled. The unit differs; the meaning — "warm-up is over, the arena
//     must not keep growing" — is the C lane's.
//   * The effect is called with `Term`s, not C `u32`s, so each argument is read
//     out of its `.u32` (or its `.nat`, which the same `U32` arithmetic can
//     answer) and a term that is neither is a NAMED fail-stop rather than a
//     reinterpreted pointer.
//
// A `heap.check` that FREED would be the MB-02 double release: the caller still
// holds the value it passed in, and the arena's `release` latches
// `ERR_DOUBLE_FREE` the second time a block comes back. Reporting only is both
// what the C lane does and what keeps the value alive.

/// The `u32` a `heap.check` argument carries. `U32` arithmetic answers a
/// `.u32`; a `.nat` is the same number when it fits, and nothing else is.
fn io_heap_u32(t: Term, why: []const u8) u32 {
    return switch (t) {
        .u32 => |n| n,
        .nat => |n| if (n <= std.math.maxInt(u32))
            @as(u32, @intCast(n))
        else
            @panic(why),
        else => @panic(why),
    };
}

/// `heap.check(value, expected, before)`: fail when the value is not the one
/// the test computed, fail when the arena kept growing past one recycle class
/// after warm-up, and otherwise answer the high-water mark. No free, no retain.
fn io_heap_check_term(value: Term, expected: Term, before: Term) Term {
    const not_u32 = "bend: heap.check takes three U32s";
    if (io_heap_u32(value, not_u32) != io_heap_u32(expected, not_u32)) {
        @panic("bend: unexpected reboxing result");
    }
    const pages: u32 = @intCast(@min(arena().top, std.math.maxInt(u32)));
    const was = io_heap_u32(before, not_u32);
    if (was != 0 and pages > was + @as(u32, @intCast(HEAP_MAX_RECYCLE))) {
        @panic("bend: list reboxing retains heap pages");
    }
    return Term{ .u32 = pages };
}
