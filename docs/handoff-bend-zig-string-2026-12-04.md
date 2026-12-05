# Handoff — `String.append` / `eq` / `length` / `contains` on the Zig lane (2026-12-04)

Issue: #55. Files: `bend2/comp.ts` (four `ZIG:` fields + three placeholder
substitutions in `zig_call`), `bend2/zig/runtime.zig` (a `StrCur` cursor, four
`pub fn`s, one private helper, four `zig test`s), this handoff.
`git diff` touches nothing else.

**Not touched:** `String.*`'s `JS:` text (unchanged, and the C lane still has no
field, so C keeps running the `base.bend` def); `zig_match`'s field lift and
release; the loop-slot ownership; the `+`-binder retains; `io_bytes`; the
`Array.*` ZIG table; `heap_release` / `heap_retain` / `zig_ctrn` / `zig_entry`.

## 1. What a `String` is in this lane (the two shapes)

Both shapes are live and every one of the four functions walks both:

| shape | who makes it | a Char is |
|---|---|---|
| `.str` (`[]const u8`, UTF-8 bytes) | `U32.show` / `F32.show` (`zig_str(u32_show(...))`), a host edge | 1–4 UTF-8 bytes |
| `SNil`/`SCon` chain of `Term.ctr` | the emitter, for **every string literal** and every computed String (`zig_ctrn`) | a `Chr{u32}` constructor holding a **codepoint** |

Measured, not assumed — `IO.print("é😀")` emits

```zig
io_print_term(zig_ctrn(26, &.{ zig_ctrn(24, &.{Term{ .u32 = 233 }}),
  zig_ctrn(26, &.{ zig_ctrn(24, &.{Term{ .u32 = 128512 }}), zig_ctrn(25, &.{}) }) }));
```

so the tags in that program are `SNil = 25`, `SCon = 26`, `Chr = 24`, and the
Char payload is a codepoint (`233`, `128512`), not a byte. Two consequences the
implementation is built on:

- **A match on a String reads `.ctr.tag`** (`zig_match`), so a `String` that a
  later `base.bend` def matches must be a **chain**. That is why
  `String.append` answers with a chain even when its operands are `.str`.
- **`String.length` counts Chars, not bytes.** `base.bend` counts cons cells;
  `RuntimeJs` counts `[...str_out($0)].length`. Both are codepoints, and the
  `.str` shape is UTF-8, so the cursor decodes (`char_len` + `utf8Decode`,
  U+FFFD on a malformed byte) instead of counting bytes.

## 2. The four `ZIG:` texts (verbatim)

In `bend2/comp.ts`, after the `Array.*` ZIG block:

```ts
Object.assign(OPERATIONS, Object.fromEntries(Object.entries({
  append: "string_append($0, $1, $N, $C, $H)",
  eq: "string_eq($0, $1, $N, $C, $T, $F)",
  length: "string_length($0, $N, $C)",
  contains: "string_contains_term($0, $1, $N, $C, $T, $F)",
}).map(([k, z]) => ["String." + k, { ...OPERATIONS["String." + k], ZIG: z }])));
```

`$0`/`$1` are the operands (`tpl`); `$T`/`$F` were already filled in by
`zig_call`; `$N`/`$C`/`$H` are new there, beside them:

```ts
      .replaceAll("$S", String(zig_tag("Sigma")))
      .replaceAll("$N", String(zig_tag("SNil")))
      .replaceAll("$C", String(zig_tag("SCon")))
      .replaceAll("$H", String(zig_tag("Chr")));
```

The three tags are book-dependent, so the runtime takes them as arguments —
exactly the arrangement `io_bytes(sink, t, s0, scon)` already has. Each op is
ONE runtime call because a `$0` written twice in a template would run its
expression (and maybe allocate) twice.

Emitted call sites, measured in `tests/run/string_algorithms`:

```zig
return string_append(bend_stake(zig_natt(zig_u32(_at_0)), _s_0),
    string_append(_w_0, bend_sdrop(...), 25, 26, 24), 25, 26, 24);
```

and in `tests/run/fork_held_family`:

```zig
return string_eq(zig_ctrn(26, &.{ ... }), zig_ctrn(26, &.{ ... }), 25, 26, 3, 2);
```

(`3`/`2` are that program's `True`/`False` tags.)

## 3. Op by op

### `String.append` — `ZIG: "string_append($0, $1, $N, $C, $H)"`

**Base def** (`base.bend:2110`): rebuild `a`, sharing `b`:

```bend
def String.append(a: String, b: String) -> String:
  match a:
    case SNil{}:
      b
    case SCon{h, t}:
      SCon{h, String.append(t, b)}
```

**JS lane**: `($0 + $1)` — a flat concat of its own string type.
**Emitted**: `string_append(a, b, s0, scon, chr) -> Term`.

`runtime.zig`: `str_push_all` walks a String's Chars (both shapes) and builds
`SCon`/`Chr` nodes forward, keeping the *field slice* of the node built last
(`Heap.alloc` hands back a mutable `[]Term`) and writing the hole at the end.
No buffer of the whole String, no recursion over its length, one block per
Char as the emitter's own literal has. `string_append` pushes `a`, then:

- `b` is a chain → it becomes the last node's tail, **moved, not copied**
  (`base.bend`'s `String.repeat` grows its result in `b`, so copying `b` would
  make it quadratic in `n`);
- `b` is a `.str` → its Chars are decoded into nodes too, because a `.str` tail
  is a tail no `match` can read;
- `a` empty → the answer is `b` itself (`append(SNil{}, b) = b`, as the def says);
- both empty → `zig_ctr_at(s0)`, the rodata `SNil{}`.

Return: a **chain** (tag `scon`), always.

**Ownership (no new rule)**: `b` is the caller's linear owner, moved into the
answer — the same move any def makes of an argument, so no `heap_retain` is
needed and none is emitted. `a`'s spine is **rebuilt, never relinked**: a
String here can share cells with another (a `String.drop` tail does), so
writing through `a` would corrupt the other owner. The old spine is left to
`zig_entry`'s reset — the documented second rule, not a third one.

### `String.eq` — `ZIG: "string_eq($0, $1, $N, $C, $T, $F)"`

**Base def** (`base.bend:2149`–`2172`): `SNil`/`SNil` → `True`; one side `SNil` →
`False`; else compare heads (`Char.is_eq`) and recurse.
**JS lane**: `($0 === $1)`.
**Emitted**: `string_eq(a, b, s0, scon, t_tag, f_tag) -> Term` (a `Bool`).

Two `StrCur` cursors advance together; both must end on the same step. Works
across shapes (`chain_of([0xE9])` equals the `.str` `"é"`), which is the case
that matters because `U32.show` answers with a `.str` and `Nat.show` with a
chain. Empty/empty → `True`, empty/`"a"` → `False`.

### `String.length` — `ZIG: "string_length($0, $N, $C)"`

**Base def** (`base.bend:2174`): `SNil` → `0n`, `SCon{h, t}` → `1n + length(t)`.
**JS lane**: `[...str_out($0)].length` — codepoints.
**Emitted**: `string_length(t, s0, scon) -> Term` (a `Nat`), the cursor's count.
Measured: `"bananaé"` (8 UTF-8 bytes) is `7`, and the Zig answer equals the JS
lane's for the same program.

### `String.contains` — `ZIG: "string_contains_term($0, $1, $N, $C, $T, $F)"`

**Base def** (`base.bend:2274`–`2309`): walk `s`; at each Char ask whether `p`
starts there (`String.contains.at` → `String.contains.pre`, Char by Char). The
`SNil` case is `String.is_empty(p)`.
**JS lane**: `string_contains($0, $1)` — `s.startsWith(p, at)` at Char
boundaries, an empty `p` matches.
**Emitted**: `string_contains_term(s, p, s0, scon, t_tag, f_tag) -> Term`.

A match may only start at a Char (the cursor guarantees it), an empty `p`
matches anywhere, and an empty `s` contains only an empty `p` — the three
lanes agree on all of it. The pattern cursor is a **value**, so each start
position gets a fresh copy and the text cursor advances one Char per attempt:
no re-walk of `s` from its head, no buffer. (The name keeps `string_contains`,
the existing `[]const u8` predicate and its test, untouched.)

## 4. `zig test bend2/zig/runtime.zig`

`All 40 tests passed.` — 36 before, 4 new, one per function:

| test | what it pins |
|---|---|
| `string_length counts Chars in both String shapes` | `.str` and chain; `"aé€𝄞"` is 10 bytes and **4** Chars; `SNil` is 0; the answer is a `.nat` |
| `string_eq compares Chars across both String shapes` | equal / differing / different lengths; empty cases; chain vs `.str`; a Char is a codepoint on both sides |
| `string_contains starts at a Char, and an empty pattern matches` | Char-boundary starts (`"\xa9"` is not one); empty `p` matches; empty `s`; chain text with `.str` pattern and the reverse |
| `string_append answers with a chain, and decodes a str operand` | chain answer + tag; `.str` operands decoded; `.str` on the RIGHT decoded; `append(SNil, b) = b` (same pointer); `append(a, SNil)` ends in the rodata `SNil` |

The tests use tags 25/26/24 and 1/2, the same numbers the `io_bytes` test uses;
the runtime never hard-codes them.

## 5. The four refusals are gone, and what the 20 tests do now

`gates/coverage.ts` reads `OPERATIONS` statically; re-running only its table
step over the new `comp.ts` gives

```
String.append   C: false JS: true ZIG: true   "string_append($0, $1, $N, $C, $H)"
String.eq       C: false JS: true ZIG: true   "string_eq($0, $1, $N, $C, $T, $F)"
String.length   C: false JS: true ZIG: true   "string_length($0, $N, $C)"
String.contains C: false JS: true ZIG: true   "string_contains_term($0, $1, $N, $C, $T, $F)"
C&&JS&&!ZIG gaps: 16   (unchanged; the String keys were never in it)
```

A sweep of the emitter over `tests/run/*.bend` (emit only, no gate) finds **no
test refusing with a `String.*` cause**, and `git archive HEAD` gives exactly
the 20 the issue counts. Their state after this change, measured by emitting,
`zig build-exe -target wasm32-freestanding` and running under
`tools/run_zig_wasm.mjs` one test at a time:

| verdict | tests | why |
|---|---|---|
| **PASS (9)** | `array_get_unchecked_boxed`, `concat_operator_sugar`, `float_printing`, `fn_capture_owns`, `fork_held_family`, `list_string_lookups`, `nat_add_infix`, `spare_reuse`, `string_algorithms` | the four ops, end to end, against their `#|` lines |
| TRAP, pre-existing **multi-effect do-block** (3) | `f32_fixed_text`, `fork_shared_flat`, `literal_sugar` | a `do IO<Unit>` block with **two or more** effects traps on `HEAD` too: `IO.print("a")` + `IO.print("b")` traps on `git archive HEAD` (measured). Not a String bug: `IO.write(String.append("hi","\n"))` alone prints `hi` |
| TRAP, entry ABI (1) | `string_walk_char_widths` | its `main` returns `Pair(U32,U32)`, and `bend_entry` fail-stops a non-scalar answer (MB-12, by design). `def main(): (1,2)` traps on `HEAD` too |
| TRAP, heap size (1) | `string_contains_long` | it builds `repeat(21n, "a")` = **2^21 Chars**. A chain Char is 5 cells (SCon 3 + Chr 2) and the heap is `1<<16` cells, so it holds ~13,000 Chars: n=13 (8,192 Chars) passes, n=14 (16,384) exhausts. Even a flat 2 MiB `.str` would not fit the 1.5 MiB heap |
| REFUSED by another gap (6) | `evening_program`, `list_map_fold_ops`, `morning_program` (a match with no scrutinee slot); `map_set_ops` (`Map.bit`); `f32_read_round_once`, `f32_read_whitespace` (the `it.C` `TypeError` in `zig_expr`); `string_contains_lent` (`IO.args` needs the native tier, #53) | the String refusal was simply the first one the walk hit |

So the four refusals are gone and 9 of the 20 now pass; the other 11 are
blocked by lane gaps that this change does not touch.

**No C or JS emission change**: `.c` and `.mjs` for all 9 passing tests
(`string_algorithms`, `concat_operator_sugar`, `nat_add_infix`,
`list_string_lookups`, `float_printing`, `fork_held_family`, `spare_reuse`,
`array_get_unchecked_boxed`, `fn_capture_owns` — 18 files) are
**byte-identical** to the same files emitted from `git archive HEAD`. Only
`-o x.zig` output changes (it embeds `runtime.zig`).

## 6. What is left

- `string_contains_long` needs a String that fits 2^21 Chars. That is a heap
  question (a bigger `HEAP_CELLS`, or a flat `.str` with an owner so it can be
  released), not a `String.contains` question — `contains` itself allocates
  nothing.
- A `do IO<Unit>` block with two effects still traps; it masks `literal_sugar`,
  `f32_fixed_text` and `fork_shared_flat` (and most `IO` tests). It is the
  largest single blocker left on the lane, and it is not a String bug.
- `String.append` copies `a` and leaves `a`'s old spine to the entry reset. That
  is the documented safe rule, but a long chain of appends to a growing string
  (not the pattern `String.repeat` uses) would pay 5 cells per copied Char
  against a 65,536-cell heap. Releasing `a`'s spine as it is copied is **not**
  safe here: `a`'s top block can have another owner (a `String.drop` tail
  shares its cells), so walking into the tail after releasing the top block
  would release cells this call does not own.
