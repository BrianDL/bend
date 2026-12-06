# Handoff — wire `IO.args` and `IO.now` into `ZIG_EFF` (2026-12-06)

Issue: [#57](https://forge.tensorial.space/bend2zig/bend/issues/57)
Step 2 of the tier-2 plan. The Zig runtime for both effects landed in #56 and
was dormant: the emitter still refused both with
`needs the native (cpu) tier`. This change binds them.

## What changed

`bend2/comp.ts` only — 17 insertions, 1 deletion. No C or JS emission was
touched, and `bend2/zig/runtime.zig` needed no adjustment.

### `ZIG_EFF` entries

| Effect name | Bound Zig function | Runtime source |
| --- | --- | --- |
| `IO.now` | `io_now_term` | `bend2/zig/runtime.zig` (`pub fn io_now_term() Term`) |
| `IO.args` | `io_args_eff` | prelude thunk in `zig_eff_prelude()` → `pub fn io_args_term(nil_tag, con_tag)` in `bend2/zig/runtime.zig` |

`IO.now` is a plain `ZIG_EFF` entry: `io_now_term` takes no arguments, exactly
the shape of the already-wired `IO.random_u32` → `io_random_u32_term`.

`IO.args` needs the book's `Nil`/`Con` tags, which only the emitter knows (the
same reason `io_print_term` bakes `SNil`/`SCon` into `io_bytes`). The runtime
function already takes them as parameters, so the prelude now prints a
zero-argument thunk beside the other effect thunks:

```zig
fn io_args_eff() Term {
    return io_args_term(<zig_tag("Nil")>, <zig_tag("Con")>);
}
```

That is the "two-line prelude thunk" `runtime.zig`'s own doc comment asks for;
the function it calls is the merged one, unchanged. (The comment suggests the
name `io_args_term` for the thunk; the merged function already owns that name,
so the thunk is `io_args_eff`.)

### Refusal

Both refusal sites are already keyed on `ZIG_EFF` membership:

- `comp.ts` around the live-def sweep: `if (!(Bend.name_key(d) in ZIG_EFF)) zig_tier2(d);`
- `zig_def`: `if (Bend.name_key(k) in ZIG_EFF) return ""; return zig_tier2(k);`

Adding the two entries is therefore the whole allow-list change: the refusal
stays **by name**, and every other cpu-tier effect still dies with
`<name> needs the native (cpu) tier`. Verified: `heap.check` (in
`tests/run/list_rebox_sum.bend`) still refuses with
`Error: heap.check needs the native (cpu) tier`.

## Tests unblocked (10)

Six refused on `IO.args`, four on `IO.now`:

`IO.args`

- `tests/run/string_contains_lent.bend`
- `tests/run/nat_overflow_wide.bend`
- `tests/run/nat_mul_wide.bend`
- `tests/run/nat_div_native.bend`
- `tests/run/ids_unique.bend`
- `tests/run/array_nested_fork.bend`

`IO.now`

- `tests/run/unsafe_tail_cycle.bend`
- `tests/run/js_tail_closure.bend`
- `tests/run/js_group_args.bend`
- `tests/run/js_loop_capture.bend`

## Verification (four tests, before → after)

Before (emitter run against `HEAD`'s `comp.ts`, verbatim):

```
=== ids_unique          Error: IO.args needs the native (cpu) tier
=== array_nested_fork   Error: IO.args needs the native (cpu) tier
=== js_group_args       Error: IO.now needs the native (cpu) tier
=== unsafe_tail_cycle   Error: IO.now needs the native (cpu) tier
```

After (`bun bend2/main.ts … -o x.zig`, `zig build-exe -target
wasm32-freestanding -fno-entry --export=main`, then
`node tools/run_zig_wasm.mjs x.wasm`):

| Test | Effect | Printed value | `#|` oracle |
| --- | --- | --- | --- |
| `ids_unique` | `IO.args` | `11115` | `11115` |
| `array_nested_fork` | `IO.args` | `4` `4` `8` | `4` `4` `8` |
| `js_group_args` | `IO.now` | `21` `21` `12` `5` | `21` `21` `12` `5` |
| `unsafe_tail_cycle` | `IO.now` | `True` `0` | `True` `0` |

`zig test bend2/zig/runtime.zig`: **63/63 passed** (unchanged; `runtime.zig` is
not edited).

## Residuals found while proving the four (not caused by this change)

These four tests now emit but fail later in the Zig lane for reasons outside
the effect table. They are named here so the next lane does not mistake them
for wiring gaps:

- `string_contains_lent` — `zig build-exe`: `error: redefinition of label 'blk'`
  (emitter label collision).
- `js_loop_capture` — `zig build-exe`: `error: use of undeclared identifier '_n_0'`.
- `js_tail_closure` — compiles, then traps: `Maximum call stack size exceeded`.
- `nat_mul_wide` — compiles and runs, but prints values in a different order /
  set than its `#|` block.
- `nat_div_native` — compiles and runs, but the printed values differ from its
  `#|` block.
- `nat_overflow_wide` — compiles and runs; its `#|` block is a failure
  transcript, so the gate treats it as `NO_ORACLE`.
- `list_rebox_sum` — still refuses earlier, on `heap.check`, so it was never
  one of the ten `IO.args` refusals.

`tests/reg/wide_record_drop.bend` and `tests/reg/wide_record_stale.bend` also
call `IO.args`; they are outside the `tests/run` sweep but are now emittable.
