// IO
// ==
//
// `IO.thread_count` for the Zig target: how many workers the host pool has.
// `thread_count.c` is the definition — `pool_size`, set before the loop runs to
// `--threads`, else the CPUs this process may use, clamped to `1..CUBE_T`
// (128) — and `thread_count.js` answers the constant `1`, because a JS program
// runs one thread.
//
// This file is a FRAGMENT, not a module: `zig_eff_prelude()` in `bend2/comp.ts`
// concatenates it after `bend2/zig/runtime.zig`, exactly as the C lane
// concatenates `effs/thread_count.c` after its runtime. It declares no imports
// of its own — `std` and `builtin` are the runtime's — and it cannot be
// compiled as a module on its own.
//
// Two answers, one per target class:
//
//   * native: `std.Thread.getCpuCount()`, clamped to `1..io_cube_t`, which is
//     the C lane's default when no `--threads` is given. The Zig lane has no
//     `--threads` flag — the emitted module has no place to put one — so the
//     default is the whole answer, exactly as it is for the C lane's harness
//     (`tests/io/thread_count.bend` passes no flag and only checks the range).
//     A host that cannot report its CPU count is one thread, which is what
//     `getCpuCount`'s error means.
//   * freestanding (wasm32): a module has no threads and no CPU count to ask
//     for, so the answer is `1` — the JS lane's answer, and the honest one.
//
// What differs from `thread_count.c`, and why: nothing observable. The number
// is the same quantity (a worker-pool size, not a CPU count), it is clamped to
// the same `1..128` range, and it is answered as a `U32` — the `.u32` the C
// lane's bare `(Term)pool_size` cast produces.

/// `CUBE_T` in `bend2/comp.ts`: the C lane's ceiling on the worker pool.
const io_cube_t: u32 = 128;

/// `IO.thread_count()`: the worker pool's size, clamped to `1..CUBE_T`.
fn io_thread_count_term() Term {
    if (comptime builtin.os.tag == .freestanding) {
        return Term{ .u32 = 1 };
    }
    const cpus = std.Thread.getCpuCount() catch 1;
    const n: u32 = if (cpus < 1)
        1
    else if (cpus > io_cube_t)
        io_cube_t
    else
        @intCast(cpus);
    return Term{ .u32 = n };
}
