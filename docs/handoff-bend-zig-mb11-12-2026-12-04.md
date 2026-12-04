# Handoff — MB-11 + MB-12: `io_bytes` and the `bend_entry` return conversion (2026-12-04)

Issue: #30. Audit entries: `docs/memory-bugs-2026-12-03.md`, **MB-11** and **MB-12**.
Files: `bend2/zig/runtime.zig` (`io_bytes`, `io_utf8`, `io_char`, `bend_fail`,
new `RuntimeError.NotAString`, new error texts, one new test) and `bend2/comp.ts`
(`ZIG_EFF_PRELUDE` → `zig_eff_prelude()`, the three effect thunks, `bend_entry`),
this handoff.

**Not touched:** `zig_match`, `heap_release`, `zig_region`, `array_release_to`,
the constructor release path (lane A); `dec_of`, `f32_show`, `u32_show`,
`plain_buf` (lane C); `zig_lam` / `zig_clo_env` (MB-07); `zig_entry` (MB-03 — it
still resets, and is still what `bend_entry` calls). `git diff` on this branch
touches only the two functions named in the issue plus the effect prelude they
call into, and this file.

## 1. The principle

`0` must mean success and nothing else. Both bugs turned "I cannot express
this" into a value that is also a legitimate answer — `0` for the exit code,
`""` for the printed bytes — so a host could not tell a wrong answer from a
right one. Both are now **named fail-stops**: `@panic(<text>)`, which on
`wasm32-freestanding` traps. A trap is observably not-success; the host's
`main()` throws instead of returning a plausible number, and
`tools/run_zig_wasm.mjs` prints `main trapped: …` and exits 2.

The name is the panic text (`ERR_ENTRY_NAT`, `ERR_ENTRY_VALUE`,
`ERR_IO_NOT_STRING`). On `wasm32-freestanding` Zig's panic handler ends in a
trap, so the *host* sees `unreachable`, not the text: the name is in the
source, in `arena().why`-shaped runtime constants and in a Debug build's
panic, not in the ABI. **That is the honest limit of this exit code** — a
`u32` return cannot carry a name, and inventing a magic non-zero exit code
would be a second lie (a real program can return any `u32`). So the mapping is:

| `main`'s value | exported `u32` | why |
|---|---|---|
| `u32 n` | `n` | exact — the ABI's own width |
| `Unit` | `0` | exact: a `main` that answers nothing (every benchmark) |
| `Nat n`, `n <= 2^32-1` | `n` | exact |
| `Nat n`, `n > 2^32-1` | **fail-stop `ERR_ENTRY_NAT`** | truncation was the bug; 2^48-1 is a Nat the runtime supports |
| anything else (`f32`, `str`, `ctr`, `clo`, `arr`) | **fail-stop `ERR_ENTRY_VALUE`** | `0` was the bug |

`0` now means exactly one of two things — "the answer is the `u32` 0" or "a
`main` that answers nothing" — and never "I could not represent this". Both
are true statements about the program; neither is a silent default.

## 2. MB-12 — before and after, measured

Probe (`/tmp/probe12/nat.bend`):

```bend
import Base

def main() -> Nat:
  Nat.mul(65537n, 65537n)      # 4295098369 = 2^32 + 131073
```

| lane | before | after |
|---|---|---|
| JS (`bun bend2/main.ts nat.bend`) | `4295098369` | `4295098369` |
| Zig `main()` (ReleaseSmall wasm) | **`131073`** (truncated) | **trap** (`unreachable`) = `ERR_ENTRY_NAT` |

The old emitter was `comp.ts:3846-3849` at this HEAD:

```zig
.u32 => |n| n,
.nat => |n| @as(u32, @truncate(n)),
else => 0,
```

Now:

```zig
.u32 => |n| n,
.unit => 0,
.nat => |n| if (n <= std.math.maxInt(u32))
    @as(u32, @intCast(n))
else
    bend_fail(ERR_ENTRY_NAT),
else => bend_fail(ERR_ENTRY_VALUE),
```

Two more measured points: `Nat.mul(50000n, 60000n)` = 3,000,000,000 exports
`3000000000` (the host prints it signed, `-1294967296`, because it reads the
`u32` as an `i32` — the bits are exact); a `main` returning the `String`
`"hi"` used to export `0` and now traps (`ERR_ENTRY_VALUE`; the JS lane prints
`"hi"`).

## 3. MB-11 — before and after, measured

The audit's probe (`IO.print(42)`) does not typecheck — `IO.print` is
`String -> IO(Unit)` — so the bug is reached the way it is actually reached in
this lane: **a `String` that is not a `.str`**. The emitter builds a `String`
literal / computed `String` as the `SNil`/`SCon` chain (`base.bend`'s `String`
ADT), so `io_bytes` — which only knew `.str` — wrote nothing for it.

Probe (`/tmp/probe12/io3.bend`):

```bend
import Base

def main() -> IO(Unit):
  IO.print("x")
```

Emitted call site (unchanged shape): `io_print_term(zig_ctrn(26, &.{ zig_ctrn(24, &.{Term{ .u32 = 120 }}), zig_ctrn(25, &.{}) }))` — an `SCon` term, not a `.str`.

| lane | before | after |
|---|---|---|
| JS | `x` | `x` |
| Zig stdout | **`` (just the newline)** | **`x`** |

So for the String case the fix **prints the bytes**, which is the better half
of the acceptance criterion. `io_bytes` now walks both shapes of a `String`
iteratively (no buffer bounds the length, no allocation can fail mid-print,
no recursion over the chain):

```zig
pub fn io_bytes(sink: *const fn ([*]const u8, usize) callconv(.c) void, t: Term,
    s0: u32, scon: u32) RuntimeError!void
```

- `.str` → the bytes;
- `.ctr` with tag `s0` (zero fields) → the empty String, done;
- `.ctr` with tag `scon` (two fields) → the head is a `Char` (a `.u32` or the
  one-field `Chr` wrapper) encoded to UTF-8, then the tail;
- **anything else → `error.NotAString`**, text
  `"bend: io_bytes on a value that is not a String"`.

The three thunks in `zig_eff_prelude()` turn that error into a fail-stop
*at the effect*, so no later effect runs and the module never reports success:

```zig
fn io_fail(e: anyerror) Term { @panic(err_text(e)); }
fn io_print_term(t: Term) Term {
    io_bytes(io_print, t, 25, 26) catch |e| return io_fail(e);
    ...
}
```

(`25`/`26` are `zig_tag("SNil")`/`zig_tag("SCon")`, interpolated by the
emitter — the tags are book-dependent, the runtime is not.) The non-String
case is proven at runtime level, since no well-typed Bend program can pass a
non-`String` to `IO.print`:

```zig
try testing.expectError(error.NotAString, io_bytes(&sink_write, .{ .u32 = 42 }, 25, 26));
try testing.expectError(error.NotAString, io_bytes(&sink_write, .{ .nat = 42 }, 25, 26));
try testing.expectError(error.NotAString, io_bytes(&sink_write, .{ .unit = {} }, 25, 26));
try testing.expectError(error.NotAString, io_bytes(&sink_write, zig_ctrn(7, &.{.{ .u32 = 1 }}), 25, 26));
try testing.expectEqualStrings(ERR_IO_NOT_STRING, err_text(error.NotAString));
```

and the two String shapes are proven to print (`"hi"` as a `.str`, `"aé"` as an
`SCon` chain, including the 2-byte UTF-8 of `é`). That is the new test
`"io_bytes prints a String, a cons-chain String, and names anything else"`.

## 4. Named failures introduced

| name | where | text |
|---|---|---|
| `RuntimeError.NotAString` | `runtime.zig` | `bend: io_bytes on a value that is not a String` |
| `ERR_ENTRY_NAT` | `runtime.zig`, used by `bend_entry` | `bend: main returned a Nat past the 32-bit exit code (2^32-1)` |
| `ERR_ENTRY_VALUE` | `runtime.zig`, used by `bend_entry` | `bend: main returned a value the u32 exit code cannot carry` |

`bend_fail(why)` is `@panic(why)`: the fail-stop channel this lane already
uses (`run_val` panics a `Step.fail` the same way), and the only one that
stops *at* the site. A latched `arena().fail` was rejected for `io_bytes`
because `run_loop` only converts a latch in its `.tail` arm, and `bend_entry`
calls the body directly — the latch would be recorded and never delivered,
which is exactly MB-01's lesson.

## 5. Gates

- **`zig test bend2/zig/runtime.zig`**: `All 26 tests passed.`
- **34 emitted files byte-identical** to a baseline reproduced from
  `HEAD:bend2/comp.ts` (17 benchmarks × `.c` + `.mjs`; `_pin_` excluded):
  `diff -r /tmp/base /tmp/after` → identical. JS and C emission is unchanged.
- **`queens`**: `.mjs` and `.c` byte-identical to baseline (`JS_OK`, `C_OK`);
  JS lane prints `2063750025`.
- **`queens` zig lane: `2119232319`** — the **pre-existing divergence**, also
  measured on `git archive HEAD`. Not fixed here and **not** attributable to
  this change: `queens` prints through `U32.show`, which yields a `.str`, so
  its `io_bytes` path is byte-for-byte the old one, and its `main` returns
  `Unit` → `0` (unchanged).
- **`bfs` not run** (it needs ~5 min with a 600 s timeout and the run was
  already at its time cap). Unverified here: the zig lane's `651176970`.
- `bun gates/test.ts` **not run** — it needs a 48-mini cluster; `gates/repo.ts`
  needs `ttok`. Skipped, as instructed.

## 6. What is left

- The exit code still cannot carry a **name**: a fail-stop is a trap. If a
  host must read *which* failure, the next step is a second export
  (`bend_entry_fail_ptr`/`_len` over the module's memory) or a real
  `Result`-shaped ABI — that is an ABI change, not a mapping change, and was
  out of scope here.
- `Nat` answers above `2^32-1` are a fail-stop, not a value. A `u64` second
  export would make them exact; until then the honest answer is the trap.
- A `String` `main` traps rather than printing. That is deliberate: the exit
  code is a number, and printing from the entry would change what the ABI
  means.
- `queens`' zig-lane divergence (`2119232319` vs `2063750025`) is still lane
  A's release-discipline bug.
