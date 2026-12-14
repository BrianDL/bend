# Handoff — closing the Zig cause table (#111, 2026-12-06)

Branch `agent/01a249ef`, cut from `agent/01a244b4`
(`PASS 98 WRONG 1 TRAP 11 REFUSED 15 NO_ORACLE 8 TIMEOUT 1`).

**Outcome: 5 of the 6 intrinsic tests are now PASS, and the
`main with arguments` cause is gone — the Zig lane now prints the byte-identical
refusal the C and JS lanes print.** Two changes in `bend2/comp.ts` and one in
the emitted entry. `zig test bend2/zig/runtime.zig` is 64/64. No new file under
`bend2/zig/`, no emitted contract/ABI/metadata, no C or JS emission touched.

Everything below is a printed value from the gate itself
(`bun gates/zig_local.ts <glob>`), not a claim.

## 1. `Map.bit`, `U32.popcount`, `U32.pow` — 6 tests, 5 now PASS

### The cause was not a missing intrinsic

All three have `C:` text in `OPERATIONS` and **no `ZIG:` text** — and they all
have an ordinary `base.bend` body (`def U32.popcount`, `def U32.pow`,
`def Map.bit`). The JS lane has no `JS:` text for any of them either, and it
runs the base body. The Zig lane refused instead, in two places:

* `zig_def` — `if (OPERATIONS[k] !== undefined && !intr_of(k)) die(...)`, so a
  def that *has* a body was never emitted;
* `zig_expr` — the `OPERATIONS` branch died when `intr_of` answered undefined
  instead of falling through to the ordinary def call.

`intr_of(k)` already means "this target has text for it" (`has(t, it)`), so
`intr_of === undefined` is exactly the JS lane's situation. Both sites now
fall through to the emitted base def, which is the mirror of `js_expr`'s
`return js_call(sc, m.t.k, …)` at the end of its `Ref`/`App` case. The
`it.C === null` word-count append is kept for the ops that do have text.

### Before / after

```
before:  Error: the zig target does not handle the intrinsic U32.pow yet
after :  u32_pow -> 1 4077925001 0 1989099521 4294967295 1431689789 7

before:  Error: the zig target does not handle the intrinsic Map.bit yet
after :  map_bit -> 322

before:  Error: the zig target does not handle the intrinsic U32.popcount yet
after :  u32_popcount -> 320116
```

Gate verdicts:

```
PASS      u32_popcount  zig="320116" js="320116" want="320116"
PASS      u32_pow  zig="1\n4077925001\n0\n1989099521\n4294967295\n1431689789\n7" … want=…
PASS      map_bit  zig="322" js="322" want="322"
PASS      native_numeric_boundaries  zig="0\n0\n1\n1\n2\n30\n31\n31\n0\n1\n8\n1\n32\n32\n0\n2\n31\n0\n1115\n1115\n0\n0\n1\n31\n32\n32\n1\n32" … want=…
PASS      bit_walking  zig="5" js="5" want="5"
WRONG     map_bit_native  zig="" js="map bit boundaries and keys preserved" want=…
```

### What remains: `map_bit_native` (was TRAP, now WRONG)

The intrinsic is right — all 26 of its probes pass when `check` prints instead
of `IO.die` (printed `ok` × 26 then the message). What fails is the **nested
`IO` drive**, the residue `docs/handoff-bend-zig-entry-residue-2026-12-05.md`
§1 already names: a `do` block whose statements return an `IO` **action**
(`check` ends in `IO.pure(Unit, Unit{})`) settles the entry on `Unit{}` before
the later statements run, so nothing is printed.

The mechanism, named exactly: `run_clo(m, kont)` is a `.tail` step, but `m`'s
erased `R` layer answers `.value = <the k layer, a closure>`, and `run_loop`
stops on `.value` — so `bend_IO_bind`'s `run_val(run_clo(m, kont))` hands the
k-layer back **unapplied** and the bind's own continuation `f` never runs.
`bend_drive` has the missing loop (`while (t == .clo)`), `IO.bind` does not.
The fix is to let the bind drive a closure answer the way `bend_drive` does
(one more application of the same `kont`), not another emitter special case.

## 2. `main with arguments` — 4 tests, cause gone

The C and JS lanes **refuse** a function `main`: `main_pure`'s `refuse()`
prints

```
Error: main's type @n:Nat -> Nat cannot be printed (a function, a Type, an erased or dependent field)
```

and the C entry calls `bend_main()` with no argument too, so an argument-taking
`IO` main is not runnable on any lane. The Zig lane now says the same words for
a pure `main` (via `Bend.term_show` of `main.T`, exactly `main_pure`'s
expression) and keeps the named refusal for the `IO` case. No ABI, no arity
constant, no metadata block — nothing is emitted for a `main` that has no
entry value.

```
before:  Error: the zig target does not handle a main with arguments yet
after :  Error: main's type @n:Nat -> Nat cannot be printed (a function, a Type, an erased or dependent field)
         (byte-identical to the `-o x.js` lane's own message, same file)
```

This does not add a PASS: the four `harness_cache_*` files have a
function-valued `#|` oracle and no lane can print a function, so they stay
non-PASS. It removes the *Zig-specific* cause and replaces it with the shared
one.

## 3. `io_bytes on a value that is not a String` — 5 tests, 1 of them is this

The four remaining traps are `unsafe_forward`, `unsafe_mark`, `unsafe_mutual`
(gate: `run_zig_wasm: reason: bend: io_bytes on a value that is not a String`)
and `string_walk_char_widths`. **They are not an ownership fault** (the
`unsafe_*` smell is a red herring) and not an `io_bytes` gap: `io_bytes` walks
both shapes correctly (its own runtime test still passes). They are the
**entry printer** being handed a value the `u32` ABI cannot carry:

* `unsafe_forward`/`_mark`/`_mutual` are `def main() -> String` — a pure main
  whose value the gate compares as a *value* (`run_zig_wasm: main() -> …`), so
  the String is printed by `bend_entry_body` and the value is a `.clo` (the
  `wnf`/`lam` application settles on a closure) → `io_bytes` traps;
* `string_walk_char_widths` is `law main: Pair(U32, U32)` — a pair, and
  `io_print_term` only prints Strings.

One real bug here *was* fixable and is fixed: a zero-field `Unit` constructor
(`IO.pure(Unit, Unit{})`, a `check` that passes) is the unit **value**, not
something to print. The entry now maps `Term.ctr` with `tag == zig_tag("Unit")`
and no fields to `.unit` before the print arm, exactly as the C/JS
`io_loop`/`io_run` never print an IO action's settled value.

```
before (map_bit_native): thread panic: bend: io_bytes on a value that is not a String
after  (map_bit_native): exit 0, no trap (the empty output is §1's drive bug)
```

What remains for the other four is the entry **value printer**: the C and JS
lanes do not print `main`'s value at the entry at all — they build a
`main.show` def in `main_pure` and let it print. The Zig entry instead calls
`io_print_term`, which knows only Strings. Mirroring `main_pure` for the
`else` arm of `bend_entry_body` (a `main.show` def over the book's ADTs) is the
next move; it cannot be done by widening `io_bytes`, and it must not wrap the
book before `zig_lib` — the gate reads a pure main's **return value** from the
wasm host, and `main_pure` turns `main` into an `IO(Unit)` that returns 0.

## 4. Not attempted in this pass (named, with the anchor)

* **`match` with no scrutinee slot / outside tail position (4).** The two
  `die`s are `zig_func`'s `args.length === 0` arm and `zig_expr`'s `Mat` case.
  The C lane's equivalent is `emit_body`'s match-in-expression-position path,
  which binds the scrutinee to a fresh local first. `zig_expr`'s `Mat` case can
  be lowered the same way `zig_match` is called from `zig_func`: mint a local,
  emit `zig_match` into a labelled block, and answer the arm's value. Not done.
* **`invalid builtin function`, `redefinition of label`, `use of undeclared
  identifier` (3).** All three are `zig build-obj` `error:` lines from emitted
  text, i.e. `name_local`/`zig_uid` collisions across nested scopes (the #80
  family: `arm` and the loop-arm `fx = sc` already share the def-wide counter).
  `ZIG_UID` is declared but unused. Not located: naming the three files needs
  a compile sweep, which the issue forbids.
* **heap exhausted (`merkle`, `tree-matmul`), stack overflow
  (`js_tail_closure`), `heap.check` tier, timeout.** Untouched. `heap.check`
  still wants a `ZIG_EFF` entry beside `IO.args`; the `js_tail_closure`
  overflow is the trampoline, not a tail call, and §1's `run_loop` finding is
  the same machinery.

## 5. Verification

```
$ zig test bend2/zig/runtime.zig
All 64 tests passed.

$ bun gates/zig_local.ts 'u32_*'
PASS      u32_cmp  zig="12" js="12" want="12"
PASS      u32_mod_operator  zig="2 17 1.5" js="2 17 1.5" want="2 17 1.5"
PASS      u32_popcount  zig="320116" js="320116" want="320116"
PASS      u32_pow  zig="1\n4077925001\n0\n1989099521\n4294967295\n1431689789\n7" …
PASS 3  WRONG 0  TRAP 1  REFUSED 0  NO_ORACLE 0
   (the one TRAP was a shared-cache race in the 4-job sweep: the same test
    re-run alone is PASS, and `zig build-exe` + `tools/run_zig_wasm.mjs
    --expect $'320116\n'` prints `320116` / `run_zig_wasm: OK`)

$ bun gates/zig_local.ts 'map_bit*'
PASS      map_bit  zig="322" js="322" want="322"
WRONG     map_bit_native  zig="" js="map bit boundaries and keys preserved" …

$ bun gates/zig_local.ts 'native_numeric_boundaries'   → PASS
$ bun gates/zig_local.ts 'bit_walking'                 → PASS

$ git status --porcelain | grep -E '^.. (z|o|h|b)/' || echo 'no cache junk'
no cache junk
```

Changes: `bend2/comp.ts` only — the two `intr_of`/`OPERATIONS` fall-throughs
(§1), the `main`-with-arguments message (§2), and the `Unit`-constructor
normalisation in the emitted `bend_entry_body` (§3).
