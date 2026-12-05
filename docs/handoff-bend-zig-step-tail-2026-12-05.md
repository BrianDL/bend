# #66 — `Step`'s `.tail => unreachable`: what the 16-test `unreachable` bucket really is

Date: 2026-12-05. Branch cut from `master` at `6ebe843`.
Scope: `bend2/zig/runtime.zig` (the `Step`/`run_loop` region, plus a root panic
handler). `bend2/comp.ts` is **untouched** (`git diff bend2/comp.ts` is empty),
so `OPERATIONS` and every `ZIG:` entry are exactly as #64 left them.

## TL;DR

* **`runtime.zig:193`'s `.tail => unreachable` never fires.** `run_loop` cannot
  return a `.tail` — it loops on `.tail` until a value or a fail-stop — so the
  arm is dead. #63's bisect was a misattribution: the trap is not there.
* **The 16-test bucket is three other shapes**, and all three were already
  *named* in source; the names were destroyed by one thing:
  `std.debug.defaultPanic` is `@trap()` on `wasm32-freestanding`, so it never
  writes `msg`. Every `@panic(ERR_*)` in the lane reached the host as a bare
  `RuntimeError: unreachable`.
* **Fixed:** a root panic handler in `runtime.zig` writes the fail-stop text to
  the host's stderr lane before trapping, so a named fail-stop now says its
  name. Plus two Step-region hardenings: `run_clo` on a non-closure is
  `ERR_NOT_CLO` instead of a call through a garbage code pointer, and the dead
  `.tail` arm is `@panic(ERR_TAIL_ESCAPED)`.
* **No verdict changes**: all 134 `tests/run` tests have identical status
  before/after (the 16 still TRAP, now with a reason). The real fixes for the 16
  are emitter-side and are named in §6.
* **C and JS emission is byte-identical** (§5).

## 1. The probe

`/tmp/p2/tb.bend`, rebuilt from #63's `tb` — the smallest multi-effect `main`:

```bend
import Base

def main() -> IO(Unit):
  do IO<Unit>:
    IO.print("a")
    IO.print("b")

#|a
#|b
```

Emit, build, run exactly as the gate does (`-OReleaseSmall`,
`tools/run_zig_wasm.mjs`):

```
$ bun bend2/main.ts tb.bend -o tb.zig
$ zig build-exe tb.zig -target wasm32-freestanding -fno-entry --export=main \
    -OReleaseSmall -femit-bin=tb.wasm --cache-dir /tmp/zc --global-cache-dir /tmp/zgc
$ node tools/run_zig_wasm.mjs tb.wasm
run_zig_wasm: main trapped: unreachable
$ echo $?
2
```

Before this branch: **`run_zig_wasm: main trapped: unreachable`, exit 2, nothing
else** — no text anywhere, which is the whole of #66.

After this branch: the same gate line (see §4 for why the host still cannot show
it) **plus** the text on the module's stderr lane, which any host that prints
the lane can see:

```
$ node /tmp/host2.mjs tb.wasm        # identical import object, prints the lanes
TRAP: unreachable
RuntimeError: unreachable
    at wasm://wasm/a7e8e6ca:wasm-function[3]:0x97
    ...
OUT: ""
ERR: "bend: main returned a value the u32 exit code cannot carry\n"
```

## 2. The stack — how the bucket was split

`ReleaseSmall` strips the wasm name section, so the trap is an anonymous
`wasm-function[N]`. Rebuilding the **same emitted `.zig`** with `-ODebug` (names
and safety checks on) and reading the frames gives the shape per test:

```
$ zig build-exe x.zig -target wasm32-freestanding -fno-entry --export=main \
    -ODebug -femit-bin=dbg.wasm
$ node /tmp/host2.mjs dbg.wasm | grep '    at' | head -4
```

The three frames that come back:

| frames | shape |
| --- | --- |
| `bend_fail` ← `bend_entry` | `bend_entry`'s exit-code switch refused the value |
| `zig_ctrn` ← `bend_main__body` | heap exhaustion (`ERR_HEAP`) |
| `inactiveUnionField` ← `bend_wnf__body` | the `unsafe`/`with` lowering read a wrong union arm (Debug only; in `ReleaseSmall` it is a silent UB read that runs on) |

For the first shape, `bend_main__body` is the evidence — it says what
`bend_entry` was handed:

```
fn bend_main__body() Term { return zig_clo_env(zig_lam_0, &.{}); }      // an IO action, never applied
fn bend_main__body() Term { return bend_show(bend_wnf(...)); }          // a String
fn bend_main__body() Term { return bend_main_show(bend_main_value()); } // a tuple, main.show never driven
```

`bend_entry` is emitted as:

```zig
fn bend_entry() callconv(.c) u32 {
    const v = zig_entry(bend_main);
    return switch (v) {
        .u32 => |n| n,
        .unit => 0,
        .nat => |n| if (n <= std.math.maxInt(u32)) @as(u32, @intCast(n)) else bend_fail(ERR_ENTRY_NAT),
        else => bend_fail(ERR_ENTRY_VALUE),
    };
}
```

So the bucket is **`bend_fail(ERR_ENTRY_VALUE)`** (15) and
**`@panic(ERR_HEAP)`** (1). Both were already named; both were invisible.

## 3. The named shape

**Not** a `.tail` in a non-tail position, **not** `run_loop` failing to follow a
tail, **not** an effect producing `.tail` where `.panic` was meant.
`run_val`'s `.tail` arm is unreachable by construction.

The real shape is:

> **A fail-stop is raised, and `std.debug.defaultPanic` on
> `wasm32-freestanding` is `@trap()`. It never writes `msg`.**
> (`lib/std/debug.zig`: `switch (builtin.os.tag) { .freestanding, .other => @trap(), ... }`.)

So *every* named panic in the lane — `ERR_HEAP`, `ERR_ENTRY_VALUE`,
`ERR_ENTRY_NAT`, `err_text(e)`, `io_fail` — collapses to the same anonymous
`unreachable` in the host. That is why one line at `runtime.zig:193` looked
guilty: it is simply the only `unreachable` in the file that a grep for the
bucket finds.

Two consequences, both addressed:

1. **The text now exists.** `pub const panic = std.debug.FullPanic(panic_with_text)`
   in `runtime.zig`. The runtime is inlined into every emitted module, so this
   lands at the root of the emitted file and is the handler for `@panic` in the
   runtime, in the emitter's prelude and in the emitted program alike.
   `panic_with_text` writes `msg` to `env.io_print_err` (the import the host
   already supplies) and then `@trap()`s; on a native build it defers to
   `std.debug.defaultPanic`, so `zig test` keeps its writer.
   `env.io_print_err` is reached through `@extern`, not a second top-level
   `extern "env" fn`, because the emitter's prelude already declares that name
   in the same file.
2. **The `Step` region is hardened** so the shapes the issue guessed at cannot
   become silent traps either:
   * `run_clo(f, x)` on a `Term` that is not a `.clo` answers
     `.fail = ERR_NOT_CLO` instead of `run_tail(f.clo, x)`. Before: a `.tail`
     built around a garbage code pointer. This is the *one* real `.tail` bug in
     the region, and it is reachable in principle: the emitter runs a tier-1
     effect eagerly, so `IO.print` answers `Unit` and `base.bend`'s `IO.bind`
     applies it as the `IO` it should have been. Pre/post, natively:

     ```
     $ zig test old_runtime.zig --test-filter probe      # pristine runtime.zig + this probe
     1/1 ... thread panic: access of union field 'clo' while field 'unit' is active
         at run_clo: return run_tail(f.clo, x);
     ```
     `ReleaseSmall` has no safety checks, so the same line is a silent garbage
     read and the call through it is the `unreachable`. Now:

     ```
     $ zig test bend2/zig/runtime.zig
     ... applying a value that is not a closure is a named fail-stop...OK
     ```
     No test in the 16 reaches this arm today (they stop one step earlier, in
     `bend_entry`), but the trap it used to make is exactly the "no text"
     failure this issue is about.
   * `run_val`'s `.tail` arm is `@panic(ERR_TAIL_ESCAPED)` instead of
     `unreachable`: dead today, but if it ever stops being dead it says so.

**ABI note.** The panic handler makes every emitted module import
`env.io_print_err`. `tools/run_zig_wasm.mjs` already supplies all six imports,
so the gate is unaffected (verified: all 70 running tests still run, §5). A host
that supplied only the imports a module actually *used* would now need this one
too; that is the price of a fail-stop that can be read.

## 4. Why the gate's own evidence is still `unreachable`

`tools/run_zig_wasm.mjs` discards the lanes on a trap:

```js
} catch (e) { usage(`main trapped: ${e && e.message ? e.message : e}`); }
```

`usage()` writes one line and exits 2 — `out` and `err` are never printed, so
`gates/zig_local.ts`'s TRAP evidence is `first_line(run.err)` =
`run_zig_wasm: main trapped: unreachable` no matter what the module writes.
`tools/` is outside this branch's editable paths, so the one-line host change
(print the stderr lane before `usage()`) is left for the operator:

```js
} catch (e) {
  if (err.length > 0) process.stderr.write(`run_zig_wasm: stderr lane: ${JSON.stringify(err.join(""))}\n`);
  usage(`main trapped: ...`);
}
```

With that line, the 16 read as `bend: main returned a value the u32 exit code
cannot carry` (15) and `bend: the runtime heap is exhausted` (1) instead of
`unreachable`.

## 5. Regression evidence

* **`zig test bend2/zig/runtime.zig` — 50/50 pass** (48 before; +2 tests:
  "applying a value that is not a closure is a named fail-stop" and
  "a fail-stop's text is what the panic handler is handed").
* **C and JS emission byte-identical.** Emitted from this tree and from a
  pristine `git archive HEAD` tree, `cmp`-ed: `f32_read_long_invalid`,
  `array_map_loop`, `f32_read`, `literal_sugar`, `string_contains_long`,
  `unsafe_forward`, `family_field_hot` — `.c` and `.js` both SAME (14/14 files).
  `bend2/comp.ts` has no diff, and the C/JS lanes never read `runtime.zig`.
* **Emitted Zig differs only by the runtime block.** `diff` of one test's
  `x.zig` before/after is 116 lines — exactly the `runtime.zig` hunk. The
  program part is untouched.
* **Full `tests/run` sweep, 134 tests, identical statuses before/after**:
  `70 RAN`, `40 REFUSED`, `8 BUILDFAIL`, `16 TRAP`. (Emit + `zig build-exe
  -OReleaseSmall` + `tools/run_zig_wasm.mjs` per test; the JS lane and the
  verdicts were **not** run — that is the operator's gate.)
* The gates and the benchmarks were **not** run.

## 6. The 16, individually

All 16: `TRAP` before and `TRAP` after; what changed is that the module now
carries the reason. `bend_main__body`'s return says which sub-shape.

| test | `bend_main__body` gives | named text now carried |
| --- | --- | --- |
| `array_lent` | `.clo` | `bend: main returned a value the u32 exit code cannot carry` |
| `array_map_loop` | `.clo` | same |
| `f32_fixed_text` | `.clo` | same |
| `f32_hypot_gpu` | `.clo` | same |
| `f32_read_long_invalid` | `.clo` | same |
| `f32_read_round_once` | `.clo` | same |
| `f32_read_whitespace` | `.clo` | same |
| `family_field_hot` | `.clo` | same |
| `fork_after_call` | `.clo` | same |
| `fork_shared_flat` | `.clo` | same |
| `literal_sugar` | tuple; `main.show` never driven | same |
| `string_walk_char_widths` | `Pair` | same |
| `unsafe_forward` | `String` (also `inactiveUnionField` in `bend_wnf__body` in Debug) | same |
| `unsafe_mark` | `String` (ditto) | same |
| `unsafe_mutual` | `String` (ditto) | same |
| `string_contains_long` | `io_print_term(...)` | `bend: the runtime heap is exhausted` |

Why each is where it is, and what would actually fix it (all **emitter-side**,
all outside this branch's lane):

* **The 10 `.clo` mains** — an `IO` program's `main` is `R => k => …`, and the
  emitter builds the closure without ever applying it. A one-effect `do` block
  is emitted as the eager effect (returns `Unit` → exit 0), but a two-statement
  block becomes `IO.bind`, whose result is a closure. `bend_entry` cannot run
  it. Fix: the IO driver at `bend_entry` (apply the closure to a root
  continuation), i.e. #57's ground. This is also the shape that would reach
  `run_clo`'s new `ERR_NOT_CLO` if the eager effect ever landed inside a bind.
* **The 5 non-`u32` pure mains** — a `String`/`Pair`/tuple `main` is a value the
  wasm `u32` exit code cannot carry, and the lane has no `main_pure` printer.
  Fix: `bend_entry` prints a non-scalar `main` through `io_print` (what the JS
  lane's `main_pure` does), and drives `main.show` for the `main.value`/
  `main.show` pair.
* **`string_contains_long`** — `repeat(21)` doubles a string 21 times and
  `String.append` answers a cons chain, so it wants ~2^21 nodes against a
  65536-cell heap. Named and correct as a fail-stop; a fix is a `String.append`
  representation change (`ZIG:` entry — #64's table) or a larger heap.

## 7. Files

* `bend2/zig/runtime.zig` — `ERR_TAIL_ESCAPED`, `run_val`'s named `.tail` arm,
  `ERR_NOT_CLO`, `run_clo`'s arm check, the "Panic" section
  (`panic_with_text`, `pub const panic`), `const builtin`, two tests.
* `docs/handoff-bend-zig-step-tail-2026-12-05.md` — this file.

Nothing else in the repo changed. Scratch lives in `/tmp` (`/tmp/p2`,
`/tmp/sweep*`, `/tmp/re`, `/tmp/reg`, `/tmp/pristine`).
