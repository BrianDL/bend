# Handoff — `IO.args` and `IO.now` in the Zig runtime, unwired (2026-12-04)

Issue: #53. Files: `bend2/zig/runtime.zig` (the two effects, their `extern "env"`
imports, two tests), `tools/run_zig_wasm.mjs` (the two host stubs), this file.

**Not touched:** `bend2/comp.ts` — not one line, so `ZIG_EFF` still has no entry
for either effect and no emitted module references them. `tests/`, `gates/`,
`bench/` and every emitted `.zig`/`.wasm` are untouched too.

## 1. What landed

### `bend2/zig/runtime.zig` — "Tier-2 effects"

Two effects need a host but no operating system. `wasm32-freestanding` has no
clock and no argv, so both are host imports, the same shape as `io_print` and
`io_random_u32` (which the emitter declares in `zig_eff_prelude`):

```zig
extern "env" fn io_now_ms() u64;
extern "env" fn io_args_blob(buf: [*]u8, cap: usize) usize;
```

| effect | runtime entry | pure half (what the test calls) |
|---|---|---|
| `IO.now` | `io_now_term() Term` — zero arguments | `io_now_at(ms: u64) Term` → `.{ .nat = ms }` |
| `IO.args` | `io_args_term(nil_tag: u32, con_tag: u32) Term` | `io_args_from(blob, nil_tag, con_tag) Term` |

* **`IO.now` is milliseconds, passed through unchanged.** The C lane is
  `(Term)(io_tick() / 1000000)` and the JS lane `Math.floor(performance.now())`,
  so ms is the unit both agree on. No `nat_chk`: 2^48-1 ms is 8,919 years of
  uptime, and the C lane's cast is equally bare.
* **`IO.args` is `argv[0]\0argv[1]\0…\0argv[n-1]`**, no trailing NUL, `argv[0]`
  = the program as invoked (the C lane's `io_argv` order, the JS lane's
  `cli_args` order). The blob ABI is two-phase: a call with `cap` 0 reports the
  TOTAL length and writes nothing, so the runtime allocates one **pinned** heap
  block (`alloc_pinned`, the `show_buf` mechanism — the `.str` heads borrow it
  and a `Term.str` may outlive the effect and survive a heap release beside it)
  and then asks again. `got` is clamped to the allocation, so a host cannot make
  it read out of bounds.
* A head is a **`.str`** borrowing the blob, because the Zig lane's `String` is
  UTF-8 bytes (a literal's shape), not a `Char` cons-chain. The walk is from the
  end so the head comes out `argv[0]`, exactly like the C lane's
  `io_args_with` loop. An empty blob is `Nil` — **the documented empty default**
  — and a separator at index 0 is a real empty `argv[0]`, not the end.
* `nil_tag`/`con_tag` are runtime parameters for the same reason `io_bytes`
  takes `s0`/`scon`: only the emitter knows the book's tags.

### `tools/run_zig_wasm.mjs` — the two host stubs

```js
io_now_ms() { return BigInt(Math.floor(performance.now())); }   // i64 → BigInt
io_args_blob(ptr, cap) { /* writes min(blob, cap) bytes into wasm memory,
                            returns blob.length */ }
```

`argBlob` is built once at startup as `[wasmPath, ...extra].join("\u0000")`,
where `extra` is whatever the caller put after a new `--` argument
(`node tools/run_zig_wasm.mjs x.wasm -- a b` → `IO.args` = `x.wasm`, `a`, `b`).
The harness passes none, so this is the program alone — what
`tests/io/args.bend` expects (`True 0`).

The import object supplies **all six** imports unconditionally. That is safe
because a wasm module's import section lists only the functions it *calls*; an
`extern` declaration nobody references is dropped by the linker.

## 2. Tests — `zig test bend2/zig/runtime.zig`: **All 38 tests passed** (36 + 2)

Both tests call the pure half with a **stub host value**, because a native
`zig test` binary cannot link an `extern "env"` import:

* `io_now_term answers a host millisecond stamp as a Nat` — stub `1700000000123`
  (a clock a little past the epoch), plus `0` (a real answer, not "no clock")
  and `NAT_MAX` (no truncation to 32 bits).
* `io_args_from builds the host's NUL-separated arguments as a List<String>` —
  stub blob `"prog\0--flag"` with tags `Nil = 3`, `Con = 4`: head `"prog"`,
  then `"--flag"`, then a zero-field `Nil`. Also one argument (`"solo"`), a
  leading separator (`"\0x"` = empty `argv[0]` then `"x"`), the empty blob
  (`Nil`), and that the heads borrow the blob rather than copy it.

## 3. Measurements

| check | result |
|---|---|
| `zig test bend2/zig/runtime.zig` | **All 38 tests passed** |
| `queens` (ReleaseSmall wasm, this host) | **`2063750025`**, `main() -> 0`, 2m34s |
| import section, `queens.wasm` | `["io_print"]` — the two new externs add **no** import |
| import section, a probe that calls both wrappers | `["io_now_ms","io_args_blob","io_print"]` |
| `git diff` | `bend2/zig/runtime.zig`, `tools/run_zig_wasm.mjs`, this file only |
| 34 emitted files (`bench/runtime/*/main.bend` → `.c`/`.mjs`, 17 benches) | **`IDENTICAL=34 REGRESSION_FAIL=0`** vs a baseline emitted from `git archive HEAD` |
| gate causes for these two effects | **unchanged**: `IO.now needs the native (cpu) tier`, `IO.args needs the native (cpu) tier` (10 tests still refused) |
| `gates/zig_local.ts word_bitwise*` | `PASS 1 WRONG 0 TRAP 0 REFUSED 0` |
| `gates/test.ts`, `gates/repo.ts` | **skipped** (cluster / `ttok`) |

`media/`, `paper/` and `bench/checker/` are not in this workspace; their
`git status` `D` lines are expected and were never staged.

## 4. THE FINDING — wiring these is **not** one `ZIG_EFF` entry

Measured in a scratch copy of `HEAD` (in `/tmp`, never in the repo) with the
entries added and this runtime in place:

```ts
// ZIG_EFF
"IO.now":  "io_now_term",
"IO.args": "io_args_eff",       // a prelude thunk that bakes the tags in
```

```zig
// zig_eff_prelude()
fn io_args_eff() Term {
    return io_args_term(${zig_tag("Nil")}, ${zig_tag("Con")});
}
```

With that, a probe `t : Nat <- IO.now()` **compiles and instantiates, then
traps**. The emitted body is:

```zig
return .{ .value = bend_IO_bind(io_now_term(), zig_clo_env(zig_lam_2, &.{}), x) };
```

and `IO.bind` is `run_val(run_clo(_m_0, …))` — it reads `_m_0.clo`. `_m_0` is
`Term{ .nat = … }`, so `run_clo` switches on the wrong union arm and traps
(`unreachable`). **The eager tier-1 emission is only sound in TAIL position**
("every benchmark's `main` ends in exactly one of these", `zig_call`'s comment),
and all ten gate tests use these effects in **bind** position
(`t : Nat <- IO.now()`, `xs : List<String> <- IO.args()`).

So the follow-up needs an **emitter** change, not a table entry:

1. **Bind-position inlining (required).** In `zig_expr`, recognise
   `IO.bind(<effect in ZIG_EFF>, k)` and emit the effect's value bound to the
   continuation's parameter instead of building an `IO.bind` call:
   `const x = io_now_term(); <k's body>`. The tier-1 effects never needed this
   because they were only ever the last step of `main`.
2. **Then** the two table entries above, plus the `io_args_eff` thunk (the tags
   cannot come through `ZIG_EFF`, which passes only the call site's applied
   arguments and `IO.args()` applies none).
3. Nothing in `runtime.zig` or the host changes for either step; the host
   already supplies both imports, and an unwired module still imports neither.

### What is still refused after that (measured, same scratch tree)

Wiring is not enough for all ten tests:

* `tests/run/nat_mul_wide.bend` → `the zig target does not handle the intrinsic
  String.append yet` (the effect was never the blocker).
* `tests/run/js_tail_closure.bend`, `ids_unique.bend`, `unsafe_tail_cycle.bend`
  → compile, then trap in `run_clo` as above (bind position).
* `tests/io/now.bend` also needs `IO.sleep`; `tests/io/tcp_try_recv.bend` and
  `tests/io/tcp_send_slow_peer.bend` also need `tcp_*`; `tests/io/args.bend`
  uses `String.contains`, which has no `ZIG` intrinsic yet.

`io_now_ms` is a real clock, so a wired `IO.now` is **not reproducible** across
runs. Every test that uses it today is clock-independent (`Nat.mod(t, 1n)`,
depth counters), but a future test that prints the stamp would make the gate
flaky; a deterministic host clock (a fixed base plus a monotonic counter) is the
cheap fix if that ever matters.

## 5. Scratch

Everything stayed in `/tmp` (`/tmp/q`, `/tmp/probe_io`, `/tmp/base` = the
`git archive HEAD` copy used for the 34-file baseline and the wiring
experiment, `/tmp/wire`, `/tmp/zc`, `/tmp/zgc`). No emitted file and no
benchmark result was patched; `zig build-exe` was judged by grepping its output,
not by its exit status.
