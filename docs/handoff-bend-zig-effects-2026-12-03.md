# Handoff — Zig emitter: effects, tier 1 (Phase 6, merge gate)

Date: 2026-12-03
Issue: #13 — Zig emitter: effects, tier 1 — `IO.print` and the host-import
harness

## Headline

The three pieces the issue asks for are in and work: the emitted Zig declares
the host import, the host supplies it from a committed harness, and `IO.print`
is routed to the call instead of to `die`. `Error: a foreign def without a .zig
import: IO.print` is gone from all 17 benchmarks.

**But the table does not fill in with `PASS`.** With the effect in place, the
17 benchmarks stop refusing on `IO.print` and start refusing on **nine other,
pre-existing gaps** in the Zig lane that the issue's premise ("all 17 refuse on
exactly one thing") hid, plus **two codegen bugs that only a running program
could show**. None of them is an effect. They are listed row by row below and
are the real remaining work before a merge.

The 34-file `.c`/`.mjs` regression is clean and `runtime.zig` is 19/19.

## The 17-row table

Measured as: emit `.zig` → `zig fmt --check` → `zig build-exe -target
wasm32-freestanding -fno-entry --export=main -OReleaseSmall` (grep for
`error:`, since the compiler exits 0 when it prints one) → run under
`tools/run_zig_wasm.mjs` with a 60 s cap → compare the bytes the module printed
against the JS lane's stdout (`.cjs` form, 150 s cap).


One verdict per line:

| verdict | benchmark | detail |
|---|---|---|
| `REFUSED` | `bfs` | `the zig target does not handle the intrinsic Array.new yet` |
| `REFUSED` | `editdist` | `the zig target does not handle the intrinsic Array.new yet` |
| `REFUSED` | `hashmap` | `the zig target does not handle the intrinsic Array.new yet` |
| `REFUSED` | `histogram` | `the zig target does not handle the intrinsic Array.new yet` |
| `REFUSED` | `terrain` | `the zig target does not handle the intrinsic Array.new yet` |
| `REFUSED` | `kmeans` | `the zig target does not handle the intrinsic Nat.sub yet` |
| `REFUSED` | `mandelbrot` | `the zig target does not handle the intrinsic Nat.add yet` |
| `REFUSED` | `lexer` | `the zig target does not handle a match with no scrutinee slot yet` |
| `REFUSED` | `tree-radix` | `zig build-exe`: `local constant '_a_0' shadows function parameter from outer scope` |
| `WRONG` | `queens` | `zig=0 js=2063750025` — constructors with fields dangle (see B2) |
| `WRONG` | `gameoflife` | `zig=0 js=2016151040` |
| `WRONG` | `symreg` | `zig=0 js=2383953211` |
| `TRAP` | `merkle` | `Maximum call stack size exceeded` |
| `TRAP` | `nbody` | `memory access out of bounds` |
| `TRAP` | `tree-matmul` | `memory access out of bounds` |
| `TIMEOUT` | `raytrace` | 60 s in the wasm lane; `js=1924309504` |
| `NO_ORACLE` | `tree-bitonic` | the JS lane itself aborts (exit 134), so there is nothing to compare |

`WRONG`, `TRAP`, `TIMEOUT` are not among the three verdicts the acceptance
criteria list. They are used because they are what happened: the module emits,
`zig fmt --check` passes, it compiles, and it runs — it just does not produce
the JS lane's value. Collapsing those rows into `REFUSED` would hide the two
bugs below, and calling them `PASS` would be false.

**Trap #2 in the brief is stale.** Re-measured: `bfs`, `editdist`,
`gameoflife` and `lexer` all complete in the JS lane now (`651176970`,
`2229810577`, `2016151040`, `2401049475`) — the timeouts are gone once the lane
is not run 8-way in parallel. The only `NO_ORACLE` is `tree-bitonic`, whose JS
lane aborts.

## The import shape

Four imports, one module, `env`, pointer/length over the module's own linear
memory and no Zig types in the ABI:

```zig
extern "env" fn io_print(ptr: [*]const u8, len: usize) void;
extern "env" fn io_print_err(ptr: [*]const u8, len: usize) void;
extern "env" fn io_write(ptr: [*]const u8, len: usize) void;
extern "env" fn io_random_u32() u32;
```

`ptr`/`len` rather than a `[*:0]const u8` because a Bend `String` is already a
`[]const u8` in this lane (`Term.str`), so the call passes `s.ptr, s.len` and
neither side needs a NUL terminator or a copy. The host decodes UTF-8.

The declarations and four one-line thunks are emitted by `zig_lib` as
`ZIG_EFF_PRELUDE`, between the runtime and the program:

```zig
fn io_print_term(t: Term) Term {
    const s = io_bytes(t);
    io_print(s.ptr, s.len);
    io_print(&io_nl, io_nl.len);   // IO.print appends the newline, as print.js does
    return Term{ .unit = {} };
}
```

`io_write` does not append the newline (`write.c` does not). Only the imports a
module uses reach the import section: `queens.wasm` imports `io_print` alone.

## How the harness supplies it

`tools/run_zig_wasm.mjs` — a committed file, not a one-liner:

```
node tools/run_zig_wasm.mjs <file.wasm> --expect <text>
node tools/run_zig_wasm.mjs <file.wasm> --expect-file <path>
node tools/run_zig_wasm.mjs <file.wasm>          # run only, print what it printed
```

It instantiates with an `importObject` whose `env` supplies all four names (the
unused ones are ignored), decodes each `(ptr, len)` through a **fresh**
`Uint8Array` over `instance.exports.memory.buffer` (the buffer is detached when
the module grows its memory, so a cached view goes stale), calls
`instance.exports.main()`, writes the captured stdout to its own stdout and the
returned u32 to stderr, and **exits 1 when the captured stdout differs from
`--expect`**, printing both sides. `io_random_u32` is a seeded xorshift32 — a
gate needs a reproducible sequence, and a freestanding module has no entropy
source of its own.

The comparison is on the printed bytes rather than on `main`'s return value
because tier-1 effects are emitted **eagerly**: the Bend call site becomes the
host call, and `main` returns `Unit`. There is no IO runtime on the far side of
a freestanding module, so there is no continuation to hand back. Every one of
the 17 benchmarks' `main` ends in exactly one effect, which is what makes
dropping the continuation sound here; a program that sequences two effects
would need the `IO` monad lowered properly, and that is Phase 7 work.

## What changed

`bend2/comp.ts`

- `ZIG_EFF` — the four tier-1 names mapped to their thunk (`IO.print`,
  `IO.print_err`, `IO.write`, `IO.random_u32`), plus `zig_tier2`, plus
  `ZIG_EFF_PRELUDE` (the `extern` declarations and the thunks).
- `zig_lib` — prints `ZIG_EFF_PRELUDE` between the runtime and the program, and
  drops the empty strings a skipped def returns (they were leaving triple blank
  lines that `zig fmt --check` rejects).
- `zig_call` — a tier-1 effect name emits its thunk applied to the call's
  arguments instead of `bend_<name>(…)`.
- `zig_expr`'s `App` case — a tier-1 effect is applied to one argument fewer
  than its def has doms (the last one is the continuation), so `term_spine`
  leaves `m.k` null. That arm now routes to `zig_call` rather than dying on
  "a partial application".
- `file_book` — the Zig lane reads **no** foreign source at all. Tier 1 is a
  host import; tier 2 dies with `"<effect> needs the native (cpu) tier"` instead
  of `"a foreign def without a .zig import"`. This is the only place the Zig
  lane can refuse an effect, so the message is the same wherever the effect is
  reached from.
- `zig_def` — a foreign def prints nothing for tier 1 (it is emitted at the
  call site) and calls `zig_tier2` for everything else. The old
  `"does not handle a foreign def yet"` is gone.
- `OPERATIONS["U32.show"]` — added with a `ZIG` field only, no `C` and no `JS`,
  so `has()` is false for those lanes and they keep the `base.bend` def. The
  Zig lane needs it because `U32.show` builds a cons-list of `Char` and this
  lane holds a `String` as a `[]const u8`.

`bend2/zig/runtime.zig`

- `u32_show(buf, x)` — plain decimal, `0` → `"0"`, in its own 16-byte buffer
  (`zig_u32_buf_get()`) so a `U32.show` nested in an `F32.show` cannot clobber
  the f32 scratch.
- `io_bytes(t)` — a `Term` to the bytes an effect writes; a `String` is
  `[]const u8`, anything else writes nothing rather than dying.

## The tier-2 message

```
$ bun bend2/main.ts /tmp/t2.bend -o /tmp/t2.zig
Error: File.open needs the native (cpu) tier

$ bun bend2/main.ts /tmp/t5.bend -o /tmp/t5.zig
Error: IO.get_env needs the native (cpu) tier
```

Both are the `import`-carrying def in `base.bend` (`File.open` →
`effs/file_open.c`, `IO.get_env` → `effs/get_env.c`), so the name in the message
is the def the program wrote, not the file. Never "unsupported", never a silent
zero: `zig_tier2` is a `die`, so no `.zig` is written at all.

## Two codegen bugs found by running the benchmarks (not fixed here)

Both are pre-existing and outside tier 1. Both are now fixed **only** where the
fix is a one-liner with no design in it; the third is left alone.

**B1 — `U32.shln` / `U32.shrn` read the wrong union field. FIXED.**
`shln(a: U32, n: Nat)`; the ZIG template read the count with `zig_u32($1)`,
i.e. `.u32` out of a `.nat` Term. In `-OReleaseSmall` that reads the low word of
the Nat and looks right; in a Debug build it traps (`access of union field 'u32'
while field 'nat' is active`) on `queens`' `full = U32.sub(U32.shln(1,
U32.to_nat(n)), 1)`. Now `zig_nat($1)`. Emitted `.zig` only — the C and JS lanes
are untouched.

**B2 — a constructor with runtime fields returns a dangling pointer. NOT
FIXED.** `Term{ .ctr = &.{ .tag = 52, .flds = &.{ _s1_0, _n1_0 } } }`: `&.{ … }`
is only placed in static memory when **every** field is comptime-known, so with
runtime fields Zig builds the cell in the caller's frame and the returned
pointer dangles. `queens`' `Stats{…}` came back with tag 83521 — whatever the
stack held next — which is why `queens`, `gameoflife` and `symreg` print `0` and
`nbody` / `tree-matmul` trap on memory. This needs real memory management
(reference counting or a real arena with reclamation) — a static shoebox was
tried and does not work: `merkle` builds 2^22 constructor cells, `queens` more
than 2^21, so a bump arena without frees either blows the module's memory or
panics. That is Phase 7. The fix does **not** belong in a tier-1 effects PR.

**B3 — `zig_ctr` / `zig_bool` took a runtime tag. FIXED, same root cause as
B2.** `zig_ctr(tag: u32)` returned `&.{ .tag = tag, .flds = &.{} }`, so the
zero-field case dangled too, and `zig_bool` always passes a runtime tag. Now
`comptime tag` (the per-tag cell is a real static) and `zig_bool` picks between
two comptime calls. Before this, `b2u(zig_bool(...))` saw tag 83521 and hit
`else => unreachable`.

**B4 — `} if (` instead of `} else if (` in a two-row Nat match. FIXED.**
Semantically the same to Zig, but `zig fmt` splits it, so `zig fmt --check`
failed on `merkle`, `raytrace`, `symreg`, `tree-bitonic`, `tree-matmul` and
`tree-radix`. Only the formatting of the emitted `.zig` changed.

## Baseline reproduction

```
$ cd /tmp/bun/workspace/bend2zig/bend
$ git show HEAD:bend2/comp.ts > /tmp/comp_head.ts
$ diff /tmp/comp_head.ts bend2/comp.ts   # at session start: no output
```

The 34 baseline artifacts were generated from that tree before any edit:

```
for d in bench/runtime/*/; do n=$(basename "$d"); \
  bun bend2/main.ts "$d/main.bend" -o "/tmp/base/$n.c"; \
  bun bend2/main.ts "$d/main.bend" -o "/tmp/base/$n.mjs"; done
```

## The 34-file regression

Re-emitted after every edit and compared with `cmp` against `/tmp/base`:

```
34 files, 34 byte-identical, 0 differing
```

No `FAIL` line. `bench/runtime/_pin_` is not a benchmark and was skipped, as in
the baseline.

`zig test bend2/zig/runtime.zig`:

```
19/19 runtime.test.* ... OK
All 19 tests passed.
```

## Caveats

- **`bun gates/test.ts` skipped** — it needs the 48-mini cluster, which is not
  available here.
- **`gates/repo.ts` skipped** — it needs `ttok`, which is not installed.
- `media/` and `paper/` show as deleted in `git status`. Expected: they are not
  in this workspace. Not staged, not restored.
- All scratch work is in `/tmp` (`/tmp/base`, `/tmp/after`, `/tmp/t`,
  `/tmp/q.zig`, …). The `b/`, `h/`, `o/`, `z/` cache dirs that
  `bend2/main.ts` writes next to the repo were removed at the end of the run;
  they are regenerated by any invocation.
- No emitted `.zig` was patched to make a gate pass. Every verdict above comes
  from `bun bend2/main.ts … -o <out>.zig` unmodified.
- `IO.random_u32`'s import returns the raw `u32`; `base.bend` types it
  `IO(Result<…, U32>)`, so the `Ok` wrapper is not applied. No benchmark uses
  it — noted so the gap is not mistaken for done.

## What a follow-up needs, in order

1. **B2** — a constructor representation that does not dangle. Nothing else can
   pass until this is right.
2. `Nat.add`, `Nat.sub`, `Array.new` in the ZIG intrinsic table (9 of the 17
   refuse on these three).
3. `lexer`'s `a match with no scrutinee slot` — `zig_match` needs the empty-args
   path.
4. `tree-radix`'s shadowed local — `name_local` must avoid a name already bound
   in an enclosing scope of the same def.
5. `raytrace` — 60 s is not enough for the current emitted code; profile before
   calling it slow.
