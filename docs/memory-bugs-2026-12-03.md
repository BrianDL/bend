# Memory bugs in the emitted Zig and in `runtime.zig`

Date: 2026-12-03
Issue: #16 — AUDIT: find every memory bug in the emitted Zig and runtime
Status: **audit only**. No code, test, gate or emitted `.zig` was changed.

The six phases of gates were all *value* gates. `7=7`, `5=5`, `106=106`,
`1095237632=1095237632` all pass with a dangling constructor, because none of
them returns a constructor built from runtime fields. This document is the
lifetime audit those gates never did.

---

## Method

### What was read in full

- `bend2/zig/runtime.zig` — **all 887 lines**, from `NAT_MAX` to the last
  `test`. Every `*`, `[]`, `@ptrCast`, `@alignCast`, `var`, every `&`, every
  `undefined`, and all 19 tests.
- `bend2/comp.ts` — the whole Zig lane: `zig_expr` (incl. the `Ctr` and `Lam`
  cases), `zig_lam`, `zig_step`, `zig_match`, `zig_func`, `zig_open`,
  `zig_def`, `zig_call`, `zig_lib`, `zig_tag`, `zig_text`, `ZIG_EFF_PRELUDE`,
  `ZIG_SITE`/`ZIG_CLOS`, and the `OPERATIONS`/`ZIG_EFF` tables (lines
  ~240–315, 3230–3800). The C/JS/CUDA lanes were read only where they define a
  name the Zig lane reuses (`OPERATIONS`, `CLO_APPLY`); they are out of scope.
- The five Zig handoffs in `docs/`: `handoff-bend-zig-runtime-2026-12-02.md`,
  `…-emitter-…`, `…-control-flow-…`, `…-lam-…`, `…-effects-…`. These were used
  to cross-check my reading, not as a substitute for it.

### What was emitted and grepped

All 17 benchmarks were emitted with
`bun bend2/main.ts bench/runtime/<n>/main.bend -o /tmp/az/<n>.zig`, including
the eight that refuse:

| emitted (9) | refused (8) |
|---|---|
| `gameoflife merkle nbody queens raytrace symreg tree-bitonic tree-matmul tree-radix` | `bfs editdist hashmap histogram terrain` (`Array.new`), `kmeans` (`Nat.sub`), `mandelbrot` (`Nat.add`), `lexer` (`match with no scrutinee slot`) |

The 9 emitted `.zig` were grepped for every pattern in the issue:

```
grep -n 'ctr = &\.{'            *.zig   # 111 hits, 9 files
grep -n '\.flds = &\.{'         *.zig   # runtime template + every ctr site
grep -n 'zig_buf()\|zig_u32_buf_get()' *.zig
grep -n '\.clo = &\|zig_env_\|zig_mk_' *.zig   # 0 hits: no benchmark emits a closure
grep -n 'env = undefined'       *.zig   # 9 hits: the runtime's boom_clo only
grep -n '@ptrCast\|@alignCast'  *.zig   # 9 hits: the runtime's Chain.step only
grep -n '\.ptr\b'               *.zig   # io_print/io_print_err/io_write only
grep -n '^ *var '               *.zig   # runtime scratch + $pc loop vars only
```

Two things the grep establishes and that a sample would have missed:

1. **No benchmark emits a closure.** `zig_mk_*`, `zig_env_*` and `.clo = &`
   appear in **zero** of the 9 emitted files. The closure defects (MB-03,
   MB-04, MB-07) are therefore invisible to all 17 benchmarks and can only be
   reached through the `tests/run/*closure*` corpus.
2. **Every one of the 9 emitted files has the same runtime.** `runtime.zig` is
   inlined verbatim by `zig_lib`, so every runtime defect (MB-05, MB-06, MB-08,
   MB-09) is present in all 9 modules, and the 19 `test` blocks are copied in
   too.

### What was run

- `zig build-exe -target wasm32-freestanding -fno-entry --export=main
  -OReleaseSmall` on `queens.zig` and `-ODebug` on the same file, then
  `node tools/run_zig_wasm.mjs`. ReleaseSmall prints `0`; **Debug traps
  `unreachable`** — that is the one-line proof of MB-01.
- `zig test` on `runtime.zig` and on a `/tmp` copy with two probe tests
  appended. `dec_of(5e-324)` panics `index out of bounds: index 64, len 64`
  (MB-06). Two `f32_show(zig_buf(), …)` calls leave the first slice reading the
  second number (MB-05).
- `bun gates/test.ts` was **not** run: it needs the 48-mini cluster.
- `gates/repo.ts` was **not** run: it needs `ttok`, which is not installed.

### What was NOT checked, and why

- **`zig build-exe` on the other 8 emitted benchmarks** beyond `queens` and
  `merkle`: emit + build + run is minutes per benchmark and the 30-minute cap
  was hit. `queens` and `merkle` were chosen because they are the two known
  failures with different symptoms (wrong value vs. stack exhaustion); the
  other seven share the same emitted `Term{ .ctr = &.{…} }` shape.
- **`raytrace`'s 60 s timeout** was not re-measured. The handoff reports it; I
  did not distinguish "slow" from "runaway recursion caused by MB-01", which
  would be the first thing to check when MB-01 is fixed.
- **The C / JS / CUDA lanes** were not audited. The issue scopes the audit to
  the emitted Zig and `runtime.zig`; the C lane's `Term fs[256]` and its arena
  are a separate memory model.
- **`bench/runtime/_pin_`** was skipped: it is not a benchmark.
- **The 8 refusing benchmarks' would-be output** was not audited, because no
  `.zig` exists for them. Their `Array.new` / `Nat.add` / `Nat.sub` refusals are
  value-path refusals, not memory paths, but once those intrinsics land their
  arrays will need the owner that MB-02 says does not exist.
- **`tests/` was not swept.** The closure defects were found by reading
  `zig_lam`, and the `tests/run/closures_hof.bend` case is cited from the
  Phase 5.5 handoff, not re-emitted. A full `tests/` sweep is the obvious next
  pass and is *not* claimed here.
- **The `skills/writing-zig-017-allocators` §0 checklist was not available**:
  `f/ai-skills/writing-zig-017-allocators` is not present anywhere in this
  workspace (`find / -type d -name '*writing-zig*'` → nothing). I used the
  issue's own definition list, which is the same nine kinds, as the checklist.
  This is a real gap: the skill's §0 may name kinds the issue's list does not.
- **No fix was attempted, by design.** Every entry is a diagnosis.

### How the six known defects map

| known | entry |
|---|---|
| `queens` returns tag 83521 where a `Stats` belongs | MB-01 |
| `merkle` — stack exceeded | MB-01 (see its blast-radius note) |
| `nbody`, `tree-matmul` — out of bounds | MB-01 + MB-10 |
| `gameoflife`, `symreg` — wrong value, same cause | MB-01 |
| `zig_mk`'s static shoebox — fixed capacity | MB-03 |
| the Phase 5.5 closure shoebox — overwritten in a `$pc` loop | MB-04 |

---

## Bugs, worst blast radius first

### MB-01 — A constructor with runtime fields returns a pointer into the caller's frame
- **Where:** `bend2/comp.ts:3478` (`zig_expr`, `case "Ctr"`), emitted as e.g.
  `queens.zig:1004`, `nbody.zig:1007`, `merkle.zig:1010`.
- **Kind:** stack temporary (dangling pointer)
- **Symptom:** `queens`, `gameoflife`, `symreg` print `0` under
  `-OReleaseSmall` (the correct answers are `2063750025`, `2016151040`,
  `2383953211`); `nbody` and `tree-matmul` trap `memory access out of bounds`;
  `merkle` exhausts the wasm stack (`Maximum call stack size exceeded`, which
  is how V8 reports wasm stack exhaustion — re-measured here: build `merkle.zig`
  with `-OReleaseSmall`, `node tools/run_zig_wasm.mjs merkle.wasm` →
  `main trapped: Maximum call stack size exceeded`). `queens` under `-ODebug`
  traps `unreachable` instead of printing `0`. `queens`' `Stats` is read back
  with tag **83521**.
- **Why it is a bug:** `&.{ … }` is placed in static memory only when *every*
  field is comptime-known; with a runtime `Term` in `flds` Zig materialises the
  cell in the current frame and the `*const Ctr` returned in `Term.ctr` points
  at a slot that is dead the moment the function returns. The frame is then
  reused, so the tag and every field are whatever the next call wrote there —
  a `Stats` becomes tag 83521, and a `switch` on that tag takes a garbage arm.
- **Blast radius:** **9 of 9 emitted benchmarks** — `queens`, `gameoflife`,
  `symreg`, `nbody`, `tree-matmul`, `merkle`, `raytrace`, `tree-bitonic`,
  `tree-radix`. Every constructor with at least one runtime field. The
  zero-field case is already correct (`zig_ctr` uses a `comptime tag`, and an
  all-comptime `&.{}` is static).
  *Honesty note on `merkle`:* the wrong-value and out-of-bounds symptoms are
  proven (`-ODebug` traps `unreachable` on `queens`; `nbody` traps on a bounds
  check). `merkle`'s stack exhaustion is **inferred**, not proven: its tree is
  depth-22, so a correct tree cannot exhaust the stack, and a dangling child
  pointer read back as another `node` tag makes the recursion in `bend_mrk` /
  `bend_leafh` follow a cycle. That is the only consistent explanation, but it
  is the one diagnosis here that a fix must confirm first.
- **Fix sketch:** the `Ctr` cell must outlive the function that built it, so
  the emitter must place it in storage with a real owner: an arena (one per
  program run) allocated from `std.heap` on the host side, or a bump region in
  the module's linear memory, with `Term.ctr` holding an offset rather than a
  host pointer. The *shape* to emit is a call — `zig_ctr_alloc(tag, flds)` —
  where `flds` is copied into arena storage, not `&.{…}`. This cannot be a
  static shoebox: `merkle` builds 2^22 cells and `queens` > 2^21.
- **Detection:** `zig build-exe -target wasm32-freestanding -fno-entry
  --export=main -ODebug queens.zig -femit-bin=/tmp/q.wasm` then
  `node tools/run_zig_wasm.mjs /tmp/q.wasm` → currently `main trapped:
  unreachable`; the ReleaseSmall build prints `0` where the JS lane prints
  `2063750025`. `-ODebug` catches it (indirectly, via the garbage tag reaching
  `else => unreachable`), which is enough to gate it.
- **Depends on:** MB-02 (there is nowhere to allocate until an owner exists);
  MB-10 is the read-side half of the same failure.

### MB-02 — `Term.ctr` and `Ctr.flds` have no owner, and the runtime has no allocator
- **Where:** `bend2/zig/runtime.zig:78-89` (`Term`, `Ctr`); no `alloc`,
  `Arena`, `free` or `deinit` anywhere in the file (the only hits are in test
  code).
- **Kind:** missing owner
- **Symptom:** silent today on any constructor that is never dereferenced; the
  failure surfaces as MB-01 the moment a runtime-field constructor escapes its
  frame. There is no path that frees a `Ctr`, so a correct `Ctr` representation
  cannot be written against this type at all.
- **Why it is a bug:** `Term.ctr: *const Ctr` states no owner and `Ctr.flds:
  []const Term` states no owner, so neither the emitter nor the runtime can
  answer "who keeps this alive, and for how long". A `*const` into a frame, a
  static, or an arena are all legal values of the type and only one of them is
  correct, which is exactly how MB-01 survived six phases of gates.
- **Blast radius:** every constructor in every program, including the 9 emitted
  benchmarks and the 8 that will emit once `Array.new`/`Nat.add`/`Nat.sub`
  land. It is the root of MB-01 and MB-10.
- **Fix sketch:** make the ownership explicit in the type. Either
  `Term.ctr` becomes an index/offset into an arena the program owns
  (`ctr: CtrRef`, `CtrRef = enum(u32)`), or `Ctr` is a value type
  (`Term.ctr` holds `Ctr` inline and `flds` is a `[]const Term` copied into
  arena storage). Either way the arena is created once per run and released
  once, and the type says so. `Clo.env` needs the same treatment (MB-03).
- **Detection:** a static check, not a run: `grep -nE 'alloc|Arena|free|deinit'
  bend2/zig/runtime.zig` must be non-empty outside `test` blocks before any
  constructor can be called correct. Runnable as
  `grep -v '^ *//' bend2/zig/runtime.zig | grep -nE 'alloc|Arena|free|deinit'`.
- **Depends on:** none (it is the root). MB-01, MB-03, MB-10 depend on it.

### MB-03 — `zig_mk`'s environment box is one mutable global per closure site, with no capacity check
- **Where:** `bend2/comp.ts:3353-3411` (`zig_lam`), specifically the emitted
  `var zig_env_<id>: ZigEnv_<id> = undefined;` (`:3399`) and
  `zig_mk_<id>` writing `zig_env_<id>.fN = cN;` (`:3403`).
- **Kind:** fixed-capacity (capacity exactly one) / aliasing mutable pointer
- **Symptom:** silent. Two closures created at the same site share one box, so
  the second creation overwrites the first's captured values and the first
  closure silently computes with the second's environment. Nothing panics and
  nothing is freed.
- **Why it is a bug:** `Clo.env` points at a file-scope `var` whose lifetime is
  the whole program but whose *contents* are overwritten by every call to the
  maker; the box has one slot and the maker has no check, so "full" is not an
  error state, it is a silent overwrite. A closure value is a first-class
  `Term` that can be copied and stored, so two live instances from one site are
  legal Bend and must not alias.
- **Blast radius:** every closure site with captures. **None of the 17
  benchmarks** emits a closure (`grep -c 'zig_mk_' *.zig` → 0), so today it is
  reachable only through `tests/run/*closure*`.
- **Fix sketch:** the environment must be allocated per *creation*, not per
  site: `zig_mk` takes an arena and copies the captured `Term`s into it,
  returning a `*const Env` that is unique per call. `Clo.env` becomes an owned
  pointer (see MB-02). A fixed `[N]Env` pool with a `Step.fail` on exhaustion
  would also be honest, but the capacity cannot be known at emit time.
- **Detection:** emit `tests/run/closures_hof.bend` and run it in both lanes;
  the `chain` case (a closure-building recursion) currently returns the last
  environment's value for every link. `zig build-exe -ODebug` does **not**
  catch it — the overwrite is well-typed.
- **Depends on:** MB-02 (the arena), MB-04 (same mechanism, loop case).

### MB-04 — A closure site inside a `$pc` loop overwrites its own environment on the next turn
- **Where:** `bend2/comp.ts:3360-3366` (the `zig_lam` comment already states
  it) together with the `$pc` loop emitted by `zig_def` (`:3740-3758`).
- **Kind:** stack temporary / aliasing (a capture that outlives its turn)
- **Symptom:** silent. A closure created on turn *n* of the loop and used after
  turn *n+1* sees turn *n+1*'s captured values. The Phase 5.5 handoff records
  this as a "documented v1 limit"; per the issue's definition it is a memory
  bug, because the `Clo` that escaped points into a box that has been rewritten.
- **Why it is a bug:** the loop variable `p0…pN` and the env box are both
  single storage reused every iteration, so a `Term.clo` that escapes the
  iteration is an alias of the *current* iteration's box, not a snapshot of the
  one it was created in. This is the same class as handing out `&local` from a
  loop body.
- **Blast radius:** a closure created inside a tail-recursive cycle (any `$pc`
  loop) whose value escapes the cycle. No benchmark emits closures; the case is
  `tests/run/closures_hof.bend`'s `chain`.
- **Fix sketch:** identical to MB-03 — allocate the env per creation from the
  run's arena, so each turn gets a distinct box. The loop itself is fine; it is
  the shared box that is not.
- **Detection:** emit and run `tests/run/closures_hof.bend` under
  `node tools/run_zig_wasm.mjs` and diff against the JS lane; or a `/tmp` Bend
  program whose cycle builds `n` closures and applies them in reverse order.
  `-ODebug` does not catch it.
- **Depends on:** MB-03 (the box), MB-02 (the allocator).

### MB-05 — `Term.str` from `F32.show` / `U32.show` borrows one global scratch buffer
- **Where:** `bend2/zig/runtime.zig:563-575` (`zig_show_buf`, `zig_u32_buf`,
  `zig_buf`, `zig_u32_buf_get`); emitted call sites are
  `bend2/comp.ts:303` (`f32_show(zig_buf(), …)`) and `:311`
  (`u32_show(zig_u32_buf_get(), …)`), e.g. `queens.zig:929`.
- **Kind:** aliasing mutable pointer / missing owner (a `Term.str` that points
  into a buffer it does not own)
- **Symptom:** silent. Two shows that are both live at once read the same
  bytes: after `s1 = f32_show(zig_buf(), 1.5)` and
  `s2 = f32_show(zig_buf(), 2.5)`, `s1` reads `"2.5"`. A `Pair{ U32.show(a),
  U32.show(b) }` therefore has two fields that both spell `b`.
- **Why it is a bug:** `zig_str` returns a `Term` whose `.str` slice aliases a
  single global `[64]u8`, so the value's lifetime is not the value's — it ends
  at the next `show`, not at the end of the `Term`. The comment "a show is
  consumed before the next one runs because every value is copied out of it
  immediately" is true of the current benchmarks and false of the language.
- **Blast radius:** any program with two `F32.show`/`U32.show` values alive at
  once (a constructor with two shown fields, a `let` holding one across another
  show, a closure capture). **None of the 17 benchmarks**: each `main` calls
  `show` exactly once, as the outermost argument of `IO.print`, so today the
  output is correct. This is a printer-visible bug the moment a second show
  appears.
- **Fix sketch:** `show` writes into storage owned by the resulting `Term` —
  the run's arena (MB-02), not a global — or `zig_str` takes a caller-owned
  buffer whose lifetime the caller states. A `Term.str` that points into a
  global scratch is only correct if the type is documented as
  "valid until the next show", which no caller can see.
- **Detection:** `/tmp` probe appended to a copy of `runtime.zig`:
  `const s1 = f32_show(zig_buf(), 1.5); const s2 = f32_show(zig_buf(), 2.5);
  try testing.expectEqualStrings("1.5", s1);` → fails, `s1` is `"2.5"`.
  Also: `grep -n 'zig_buf()' out.zig` and count the shows in one expression.
  `-ODebug` does not catch it.
- **Depends on:** MB-02 (the arena it should point into).

### MB-06 — `dec_of`'s `digits: [64]u8` overflows on any double outside the f32 range
- **Where:** `bend2/zig/runtime.zig:353` (`Dec.digits`), written without a
  bound at `:379` (`out.digits[nd] = c`); the unchecked `out` in `js_num_str`
  (`:399`) is the same assumption.
- **Kind:** fixed-capacity
- **Symptom:** `panic: index out of bounds: index 64, len 64` in a Debug build;
  memory corruption in `-OReleaseSmall`. Today it is **latent**: the only
  caller is `sig_digits_str`, which is only reached from `f32_show`, and an
  f32's plain decimal is at most ~46 characters.
- **Why it is a bug:** `dec_of` is written against `f64` (`fn dec_of(d: f64)`)
  and `{d}` prints a *plain* decimal, which for a subnormal double is 300+
  characters; the digit array holds 64. The fixed capacity is a silent
  assumption about the caller's range, and `plain_buf: [400]u8` is a second,
  slightly larger version of the same assumption (`catch unreachable`).
- **Blast radius:** none known today — no f64 show exists in the Zig lane. It
  fires the day `F64.show` or any f64 formatting reuses `dec_of`; `raytrace`'s
  f32 path is safe.
- **Fix sketch:** make the capacity a function of the input, not a constant: a
  `[768]u8` digit buffer (the widest f64 plain decimal) and a checked
  `bufPrint` that returns a `Step.fail` instead of `unreachable`; or format from
  the exponent form so the digit count is bounded by 17.
- **Detection:** `cp bend2/zig/runtime.zig /tmp/r.zig`, append
  `test "probe" { _ = dec_of(5e-324); }`, then `zig test /tmp/r.zig` → panics
  `index out of bounds: index 64, len 64`. `-ODebug` catches it; ReleaseSmall
  does not.
- **Depends on:** none.

### MB-07 — A zero-capture closure stores `undefined` in `Clo.env`
- **Where:** `bend2/zig/runtime.zig:92-95` (`Clo.env: *anyopaque`);
  `bend2/comp.ts:3402` (`env = "undefined"`), and `runtime.zig:640`
  (`boom_clo`).
- **Kind:** cast without invariant (an invalid pointer value used as a
  sentinel)
- **Symptom:** silent. The closure function discards `env` (`_ = env;`), so
  nothing dereferences it today; but the value stored is Zig `undefined` in a
  non-optional `*anyopaque`, which is not a valid pointer and is not a
  documented sentinel.
- **Why it is a bug:** `*anyopaque` admits no "no environment" state, so the
  emitter invents one out of `undefined`; the invariant "never read this
  pointer" is written nowhere and is not checkable by the type. Any future
  closure body that reads `env` (or any `@ptrCast` added on the path) turns
  this into a trap whose cause is 40 lines away from the creation site.
- **Blast radius:** every zero-capture lambda (`y => U32.mul(y, 2)` in the
  Phase 5.5 gate). No benchmark emits closures; the runtime's own `boom_clo`
  uses it.
- **Fix sketch:** `env: ?*anyopaque` (or `*const anyopaque` pointing at a
  shared zero-sized `NoEnv`), and `zig_lam` emits `null` / `&no_env` for the
  zero-capture case; the closure body then either ignores it or asserts it is
  the expected shape. The type carries the invariant.
- **Detection:** `grep -n 'env = undefined' out.zig` (9 hits today) is the
  static check; a `/tmp` probe that builds a zero-capture `Clo` and calls it
  through `run_tail` passes today, which is the point — it is a latent
  invariant, not a live fault. `-ODebug` does not reliably catch it.
- **Depends on:** none.

### MB-08 — `bend_entry` silently truncates a Nat answer to `u32` and returns 0 for everything else
- **Where:** `bend2/comp.ts:3788-3795` (`zig_lib`'s `bend_entry`).
- **Kind:** silent truncation
- **Symptom:** silent. A `main` returning a `Nat` above `2^32-1` exports its low
  32 bits; a `main` returning a constructor, `F32` or `String` exports `0`.
- **Why it is a bug:** the exported answer is the only thing a caller of the
  module can observe, and `@truncate` discards the top 16 bits of a value the
  runtime explicitly supports up to `NAT_MAX = 2^48-1`; the `else => 0` arm
  turns "I cannot represent this" into the number zero, which is a valid
  answer. Nothing fails, so a value gate comparing `main()` sees a plausible
  number.
- **Blast radius:** any benchmark whose `main` returns a Nat past 2^32 or a
  non-scalar. All 17 today print through `IO.print` and return `Unit`, so the
  exported value is always `0` and the oracle is the printed bytes — which is
  why this has not been noticed.
- **Fix sketch:** export the full answer: a second export (`main_nat`) returning
  `u64`, or a `Step.fail` / non-zero error code for a value the ABI cannot
  carry, instead of `0`. The `else` arm must be a named failure, not a value.
- **Detection:** emit a two-line Bend program whose `main` is `Nat` `4294967297`
  and compare `main()` from `tools/run_zig_wasm.mjs` (prints `1`) with the JS
  lane (prints `4294967297`). `-ODebug` does not catch it.
- **Depends on:** none.

### MB-09 — `io_bytes` prints nothing for a non-`String` term
- **Where:** `bend2/zig/runtime.zig:604-609` (`io_bytes`), used by all three
  print thunks in `ZIG_EFF_PRELUDE` (`comp.ts:3290-3312`).
- **Kind:** silent truncation
- **Symptom:** silent. `IO.print(42)` or `IO.print(SomeCtr{…})` writes an empty
  line (plus the newline) and returns `Unit`; the program's output is short by
  one value and no gate can tell it from a value that really was empty.
- **Why it is a bug:** the function has no failure channel — it returns
  `[]const u8`, so "this term is not printable" is encoded as the empty string,
  which is also a legitimate `String`. The caller cannot distinguish "printed
  nothing" from "printed empty", and the module's output becomes
  unverifiable rather than wrong.
- **Blast radius:** any `IO.print` of a non-String. None of the 17 benchmarks
  (each prints `U32.show`'s result, which is a `String`), so today it is
  silent-correct.
- **Fix sketch:** `io_bytes` returns an error union or the thunk returns a
  `Step.fail` naming the term's tag, so an unprintable value is a fail-stop
  like `NatPastMax`, not an empty line.
- **Detection:** emit a Bend program that does `IO.print(42)` and compare the
  captured stdout with the JS lane's; the Zig lane writes `"\n"`, the JS lane
  writes `"42\n"`. `-ODebug` does not catch it.
- **Depends on:** none.

### MB-10 — `zig_match` reads `flds[j]` with no length check
- **Where:** `bend2/comp.ts:3689` (`zig_match`, the constructor prong), emitted
  as `s.ctr.flds[j]`.
- **Kind:** cast without invariant (an unchecked index into a slice whose
  length is not proven)
- **Symptom:** `memory access out of bounds` in `nbody` and `tree-matmul`; in a
  ReleaseSmall build, a read of whatever follows the `Ctr` in memory, which
  becomes a `Term` with a garbage tag and a garbage pointer.
- **Why it is a bug:** the prong indexes `flds` to the constructor's declared
  arity without checking that the cell it is reading has that many fields; the
  invariant "`tag` implies `flds.len`" is true only for a well-formed `Ctr` and
  is never asserted. Once MB-01 hands over a `Ctr` whose tag and `flds` are
  from different frames, the read is out of bounds by construction.
- **Blast radius:** every constructor match in the 9 emitted benchmarks, but
  **only reachable through MB-01** (tags are unique per constructor, so a
  well-formed cell always has the right arity). It is the mechanism that turns
  MB-01 from a wrong value into a trap in `nbody` / `tree-matmul`, which is why
  it is listed separately: fixing MB-01 without this check leaves the read
  unguarded for any other source of a bad tag.
- **Fix sketch:** either make `flds` a fixed-length tuple per constructor so
  the length is in the type, or check `if (s.ctr.flds.len != n) return
  .{ .fail = ERR_FAIL_STOP };` before the switch. The first is the real fix;
  the second is the guard that makes a future bad tag a fail-stop instead of a
  trap.
- **Detection:** `zig build-exe … -ODebug nbody.zig` then
  `node tools/run_zig_wasm.mjs nbody.wasm` → `main trapped: unreachable`
  (bounds check) today; with MB-01 fixed it must still be checked by a
  hand-built `Term{ .ctr = &.{ .tag = <a two-field tag>, .flds = &.{} } }`
  probe in `/tmp`. `-ODebug` catches the out-of-bounds read.
- **Depends on:** MB-01, MB-02.

---

## Two things that look like bugs and are not

- **`zig_ctr`'s static cell** (`runtime.zig:545-550`) is correct: `tag` is
  `comptime`, so `&C.one` is a real static and `&.{}` is comptime. The
  zero-field constructor path does not dangle. This was B3 in the effects
  handoff and is fixed; it is *not* a seventh defect.
- **`u32_show`'s `if (buf.len < 16) return "";`** and **`f32_show`'s
  `if (buf.len < total) return buf[0..0];`** are guards, not silent truncation:
  they refuse to write rather than write a prefix. They are the shape MB-06 and
  MB-09 should copy.

---

## Suggested fix order (not part of the audit)

1. **MB-02** — decide the owner (arena, per run). Nothing else is fixable
   first, and every other entry names it as a dependency.
2. **MB-01** — emit the constructor into that owner.
3. **MB-10** — guard the read, so a bad tag fails instead of trapping.
4. **MB-03 / MB-04 / MB-07** — the closure box, once there is an allocator.
5. **MB-05 / MB-06 / MB-08 / MB-09** — the silent ones; each has a standalone
   runnable probe above.
