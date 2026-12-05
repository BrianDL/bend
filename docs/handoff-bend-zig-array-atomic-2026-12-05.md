# Handoff — `Array.atomic.*` × 9 and `Array.clone` in the Zig lane (#64)

Nine `ZIG:` entries in `bend2/comp.ts`, ten runtime functions in
`bend2/zig/runtime.zig` (one test each), and one latent tag fix found on the
way. No C or JS emission changed: every one of the 18 `bench/runtime/*/main.bend`
programs emits a byte-identical `.c` and `.js` under the patched emitter and
under `HEAD:bend2/comp.ts`.

## The shape

Every op answers the book's pair — the array and the OLD value — as the same
`Sigma`/`Tuple` constructor `Array.get`/`Array.size`/`Array.swap` already use.
The C lane returns a C multi-value (`["$0", "a32_*"]`); the JS lane returns
`array_swap($0, $1, <new cell>)`; the Zig lane is one runtime call whose last
argument is `$S`, the book's pair-constructor tag.

**Threading.** The gate is single-threaded, so each Zig function is the plain
read-modify-write the C helper performs once its CAS loop has won. The
`atomic` in the name is the JS lane's `Atomics.*` API; the tests assert the
VALUE and the cell state, not a concurrency model. No mutex, spin loop or fence
was added.

## Per key

| key | C lane | JS lane | ZIG text | Zig observed vs `#|` |
|---|---|---|---|---|---|
| `Array.atomic.add` | `a32_add(ptr, (u32)$2)`, returns old | `($o + $2) >>> 0` via `array_swap` | `array_atomic_add($0, $1, $2, $S)` | `4294967295 0` = `#|4294967295 0` ✅ |
| `Array.atomic.and` | `a32_and` | `($o & $2) >>> 0` | `array_atomic_and($0, $1, $2, $S)` | `4294967295 2147483648` = `#|` ✅ |
| `Array.atomic.or` | `a32_or` | `($o \| $2) >>> 0` | `array_atomic_or($0, $1, $2, $S)` | `2147483648 4294967295` = `#|` ✅ |
| `Array.atomic.xor` | `a32_xor` | `($o ^ $2) >>> 0` | `array_atomic_xor($0, $1, $2, $S)` | `4294967295 0` = `#|` ✅ |
| `Array.atomic.min` | `a32_min` | `Math.min($o, $2)` | `array_atomic_min($0, $1, $2, $S)` | `5 5 9 7` = `#|` ✅ |
| `Array.atomic.max` | `a32_max` | `Math.max($o, $2)` | `array_atomic_max($0, $1, $2, $S)` | `5 7 9 9` = `#|` ✅ |
| `Array.atomic.exch` | `a32_exch` | `$2` | `array_atomic_exch($0, $1, $2, $S)` | `11 22` = `#|` ✅ |
| `Array.atomic.cas` | `a32_cmpx(ptr, (u32)$2, (u32)$3)`: no write unless the cell is `$2`, returns the old cell | `$o === $2 ? $3 : $o` | `array_atomic_cas($0, $1, $2, $3, $S)` | `7070709` = `#|` ✅ |
| `Array.atomic.fadd` | `a32_fadd` = `f32_rewrap(f32_unbox(o) + f32_unbox(v))` | `Math.fround($o + $2)` | `array_atomic_fadd($0, $1, $2, $S)` | see below |
| `Array.clone` | `["$0", "blk_copy(e, $0)"]` — pair (original, copy) | `tup_new($0, $0.slice())` | `array_clone($0, $S)` | runtime test: independent blocks ✅ |

`$o` in the JS column is `$0[$1 & $0.length - 1]` (`AT`).

### `fadd` — the value is right, the test file traps on a pre-existing IO shape

`array_atomic_fadd` adds two `f32`s, so the result is rounded to binary32:
`2^24 + 1` stays `16777216`, never `16777217`. The dedicated rounding test
proves it:

```
tests/run/array_atomic_fadd_rounding.bend   ->  16777216 16777216  = #|  ✅
```

`tests/run/array_atomic_fadd.bend` itself has a `do IO<Unit>` block with a bind
and two `IO.print`s in `s1`. That shape already traps on `master` (documented in
`docs/handoff-bend-zig-f32-nat-cmp-2026-12-05.md` §3.2): a tier-1 effect is
emitted eagerly as a `Term.unit`, and `IO.bind` then applies it as a closure.
It is an effects bug, explicitly out of scope here. The two `#|` values were
checked by replacing only that two-print `do` block with a single print (a
scratch copy in `/tmp`, never the test):

```
old value  -> 68        = #|68        ✅
fold       -> 2448.25   = #|2448.25   ✅
```

So `Array.atomic.fadd` contributes the right values; the test's verdict moves
REFUSED → TRAP for the unrelated IO reason, exactly as the three `F32.read`
tests did in #63.

## The one extra fix: `$S` is `Tuple`, not `Sigma`

`base.bend` declares `type Sigma<a, b, …> is … : Tuple{fst: A, snd: B(fst)}`.
The TYPE is `Sigma`; the CONSTRUCTOR is `Tuple`. `zig_tag` keys on constructors,
so `zig_tag("Sigma")` is `-1 + 1 = 0` — a tag no match arm can ever name. It had
been latent because `-OReleaseSmall` treats `else => unreachable` as UB and
often removes the switch; `array_atomic_fadd.bend` is the first program where
the check survived and trapped. `zig_call` now substitutes `zig_tag("Tuple")`
(Zig-only; `$S` appears only in `ZIG:` text). Every Array pair and
`Nat.divmod`'s pair now carries the tag their matches read.

## Verification

```
zig test bend2/zig/runtime.zig      ->  All 58 tests passed (10 new)
```

Per-test emission, build (`wasm32-freestanding`, `-OReleaseSmall`) and run
against the `#|` oracle: nine of the ten files PASS with the exact oracle text;
`array_atomic_fadd.bend` traps on the pre-existing multi-effect `do` block, and
its two values were checked separately (above).

C/JS regression: all 18 `bench/runtime/*/main.bend` emitted with
`HEAD:bend2/comp.ts` and with the patched `comp.ts`; every `.c` and `.js` is
byte-identical (`cmp` clean). `lexer`'s Zig emission still refuses with the same
pre-existing "match with no scrutinee slot" message on both trees.
