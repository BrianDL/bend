# Handoff — `bend_entry` drives `main` (2026-12-05)

Issue: #69. Entry contract: `bend2/zig/runtime.zig` (`zig_entry`, `bend_drive`,
`run_clo`) and the entry block `bend2/comp.ts` (`zig_lib`) emits.

## 0. The short version

**`bend_entry` now DRIVES what `main` returns and PRINTS what the `u32` exit
code cannot carry — the shape the C and JS lanes already have.**

* An `IO` main answers an ACTION (`zig_clo_env(...)`), not a value. The entry
  applies it to the IO continuation with `run_clo`, exactly as `IO.bind` does,
  and runs the result to a value (`bend_drive`).
* A value the exit code cannot carry (a `String`, a `Pair`, a tuple) is printed
  with `io_print_term` — the same printer `IO.print` uses — and the entry
  answers `0`, which is what `io_loop`/`io_run` do with a non-`Exit` IO answer.
* `ERR_ENTRY_VALUE` is no longer the answer for anything printable: it is now
  unreachable from the body, and the arm is kept only as a named guard.

**Result on the 15 tests the issue names: 7 PASS, 0 still `ERR_ENTRY_VALUE`,
8 stop with a different, narrower reason** (5 of them `io_bytes … not a
String`, i.e. the printer naming a value that is genuinely not a String, 1 heap
capacity, 1 unnamed `Array.map` memory trap, 1 wrong *value* from a pre-existing
`match`/`U32` bug). Details in §3.

`zig test bend2/zig/runtime.zig`: **63/63 green**. C and JS emission:
**byte-identical for all 134 `tests/run` programs**. `f32_read`:
`1.2345679 16777216 0.1`, exit 0.

## 1. The entry contract, before and after

### Before

```
fn bend_entry() callconv(.c) u32 {
    const v = zig_entry(bend_main);
    return switch (v) {
        .u32 => |n| n,
        .unit => 0,
        .nat => |n| … ,
        else => bend_fail(ERR_ENTRY_VALUE),
    };
}
```

`main`'s value was assumed to be a scalar. Two shapes fell into `else`:

| shape | what `bend_main__body` returned |
|---|---|
| an IO action built and never applied | `zig_clo_env(zig_lam_0, &.{})` — a closure, which is `IO`'s continuation style |
| a non-scalar main | a `String` (`SNil`/`SCon` chain or `.str`), a `Pair`, a tuple |

The C and JS lanes never had this hole: `io_loop`/`io_run` apply `main`'s value
to the runtime continuation, and `main_pure` wraps a pure main in a printer.
The Zig lane returned the action to the host and tried to read a `u32` off a
`.clo`.

### After

```
fn bend_entry_body() Term {
    const v = bend_drive(bend_main());   // bend_main() for a pure main
    return switch (v) {
        .u32, .nat, .unit => v,          // the exit code can carry these
        else => io_print_term(v),        // print it; the entry answers 0
    };
}

fn bend_entry() callconv(.c) u32 {
    const v = zig_entry(bend_entry_body);
    return switch (v) { … };
}
```

Why the body and not the switch: `zig_entry` resets the arena on the way out,
so the drive and the print both have to happen **inside** the entry window or
they read reclaimed cells. Only the payload of a scalar is read outside it.

`comp.ts` chooses `bend_drive(...)` only when `io_type(book) !== null`: a pure
main's value is not an action, and applying a function-typed main to a
continuation would be a different program. This is the entry shape only — the
`ZIG_EFF` table, the effect prelude and every `ZIG:` intrinsic are untouched.

### `bend_drive` — the drive, and why it is a loop

```
pub fn bend_drive(v: Term) Term {
    var t = v;
    var steps: usize = 0;
    while (t == .clo) {
        if (steps == ENTRY_DRIVE_MAX) @panic(ERR_ENTRY_DRIVE);
        t = run_val(run_clo(t, .{ .clo = .{ .f = bend_entry_kont, .env = NO_ENV } }));
        steps += 1;
    }
    return t;
}
```

One application is not enough **in this lane**, because the Zig emitter keeps
lambdas the lazy lanes elide: the erased `@-R` of `IO(A) = @-R -> @k -> …` is a
real closure here, and every `IO.bind` continuation is one too. `bend_main`
returns `R => k => …` (two layers), so the drive applies the term to the entry
continuation until the answer is no longer a closure. `run_clo` is the
mechanism throughout — no second applier. A value that is not a closure to
begin with (a pure main's `u32`, `String`, tuple) is answered unchanged, so the
loop costs nothing for those.

`ENTRY_DRIVE_MAX` (2^20) bounds a closure that answers itself: a named
fail-stop (`ERR_ENTRY_DRIVE`), not a hang.

### `run_clo` — the eager-effect completion rule

A `do` block of tier-1 effects could not sequence even once driven: the emitter
runs `IO.print` EAGERLY, so it answers `.unit`, and `IO.bind(m, f, k)` is
`run_val(run_clo(m, kont))` with `kont = x => f(x)(k)` — i.e. it applies `.unit`
as if it were a function. That is the shape `ERR_NOT_CLO` named in #68.

The rule is now:

```
.clo => |c| run_tail(c, x),
else => switch (x) {
    .clo => |c| run_tail(c, f),      // the effect already ran: hand its value on
    else => .{ .fail = ERR_NOT_CLO }, // no value and no continuation: still named
},
```

`IO.bind`'s `m` is an effect that already ran; the closure on the other side is
exactly the continuation waiting for its value, so it is applied to that value.
This is `IO.pure`/`IO.bind`'s composition, not a second one, and it turns a `do`
block into the straight-line eager chain the lane is built around. Nothing is
called as code that was not a closure, and the no-closure-anywhere case is
still the named `ERR_NOT_CLO`.

Risk note: the change is confined to the branch that previously always panicked,
so no currently-PASSing program can reach it (a PASS never traps). A sample of
26 `tests/run` programs was run on both trees and the verdicts are identical.

## 2. Verification (all run by me, individually — no gate, no benchmark)

| check | result |
|---|---|
| `zig test bend2/zig/runtime.zig` | 63/63 pass, incl. 3 new entry tests |
| C emission, all 134 `tests/run` | byte-identical to `git archive HEAD` |
| JS emission (`.mjs`), all 134 | byte-identical to `git archive HEAD` |
| Zig emission, def bodies, 107 programs | byte-identical to HEAD; only the entry block differs |
| `f32_read` (acceptance) | `1.2345679 16777216 0.1`, exit 0 |
| 26-program regression sample vs HEAD | same verdict on every one |

New runtime tests: the eager effect's value is handed to its continuation;
`bend_drive` applies an action to the entry continuation until it settles (and
the continuation it passes really is a closure); `bend_drive` answers a
non-closure unchanged.

## 3. The 15, emitted, built and run individually

`PASS` = stdout equals the `#|` block (IO main) — the gate's own comparison.
`pure` is the gate's `main_is_pure` reading of the source.

| test | before | after | stdout / reason |
|---|---|---|---|
| `array_lent` | TRAP `ERR_ENTRY_VALUE` | **PASS** | `19 25 36 5` |
| `array_map_loop` | TRAP `ERR_ENTRY_VALUE` | TRAP | `memory access out of bounds` — unnamed wasm trap inside `Array.map` of 2^10 cells; nothing printed |
| `f32_fixed_text` | TRAP `ERR_ENTRY_VALUE` | **PASS** | all 7 lines |
| `f32_hypot_gpu` | TRAP `ERR_ENTRY_VALUE` | **PASS** | `16 16` |
| `f32_read_long_invalid` | TRAP `ERR_ENTRY_VALUE` | TRAP | `bend: the runtime heap is exhausted` — `digits(100000n, …)` builds a 100k-node `SCon` chain against 65,536 cells; the same capacity class as `string_contains_long`, out of scope |
| `f32_read_round_once` | TRAP `ERR_ENTRY_VALUE` | WRONG | printed `5 5 5 5 5 5 5 / 5 5 5 5 5`; `bits(Some{F32{w}})` returns a **closure** instead of `U32{w}` (emitted identically at HEAD), so the value is a pre-existing emitter bug — the "zig value differs" class, out of scope |
| `f32_read_whitespace` | TRAP `ERR_ENTRY_VALUE` | **PASS** | all 6 lines |
| `family_field_hot` | TRAP `ERR_ENTRY_VALUE` | TRAP | `bend: io_bytes on a value that is not a String` — the drive settles on the value `IO.pure` bound (a `List`), because `IO.bind` applies `IO.pure`'s two layers once; a ctr, not a String |
| `fork_after_call` | TRAP `ERR_ENTRY_VALUE` | **PASS** | `417464320 2860191008` |
| `fork_shared_flat` | TRAP `ERR_ENTRY_VALUE` | **PASS** | `18 18432` |
| `literal_sugar` | TRAP `ERR_ENTRY_VALUE` | **PASS** | `hi / 3 / 3 4 / a / Con{5, Con{6, Nil{}}}` — its `main` is `main.show(main.value())`, an IO action, so the drive is the whole fix |
| `string_walk_char_widths` | TRAP `ERR_ENTRY_VALUE` | TRAP | `bend: io_bytes on a value that is not a String` — main answers a `Pair`; `io_print_term` names it instead of printing it (no second printer, per the issue) |
| `unsafe_forward` | TRAP `ERR_ENTRY_VALUE` | TRAP | `bend: io_bytes on a value that is not a String` — `show` matches a `.str` as if it were a ctr (`.ctr.tag` read off a `.str`), so the value it returns is a `TLam` node; pre-existing, out of scope |
| `unsafe_mark` | TRAP `ERR_ENTRY_VALUE` | TRAP | same as `unsafe_forward` |
| `unsafe_mutual` | TRAP `ERR_ENTRY_VALUE` | TRAP | same as `unsafe_forward` |

`string_contains_long` (the 16th) was not run: heap capacity, explicitly out of
scope.

**Every one of the 15 has left `ERR_ENTRY_VALUE`.** What each remaining trap
says now:

* `bend: io_bytes on a value that is not a String` — `io_print_term` naming a
  non-String (5 tests). For `string_walk_char_widths` that is the intended
  answer to "a Pair has no printer here"; for the other four the value *should*
  have been a String and the reason it is not is upstream of the entry.
* `bend: the runtime heap is exhausted` — 100k cons cells against 65,536
  (`f32_read_long_invalid`), the `string_contains_long` capacity class.
* `memory access out of bounds` — an unnamed wasm trap in `Array.map`
  (`array_map_loop`). This one does not name itself; it is the next thing worth
  a named fail-stop.

## 4. What is left, in the order I would take it

1. **The erased `@-R` lambda.** The Zig lane keeps a closure for it while
   `IO.bind`'s emitted body drops it (its own `R` is elided from the def's
   params). That is the one real defect behind `family_field_hot`, and it will
   bite every `do` block that binds an `IO.pure`/lambda-built action rather
   than an eager effect. Fixing it is an emitter change (`zig_lam`/`zig_expr`
   eliding a lambda whose parameter is unused, the way `js_expr` does with
   `fun_live`), not an entry change — which is why `bend_drive`'s loop carries
   it at the entry only.
2. **`match` on a `String`**: a prong reads `.ctr.tag` off a `.str` (the
   `unsafe_*` trio). The value is wrong before the entry ever sees it.
3. **`bits(Some{F32{w}}) -> U32{w}`** returns a closure (`f32_read_round_once`).
4. **`array_map_loop`'s memory trap** — it is the only remaining trap here with
   no text at all.
5. `f32_read_long_invalid` needs heap capacity, or a smaller `digits` in the
   test — not an entry question.
