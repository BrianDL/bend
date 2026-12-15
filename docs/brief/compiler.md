# compiler.md — the Zig backend's emitter

Current state only. Where two historical sources disagreed, the later date won and the earlier claim is gone. Identifiers are quoted from `master`.

## Shape

`bend2/main.ts` fixes the output format from the file name before anything is emitted: `cli_emit` sends `.zig` to `Comp.zig_lib(book)` (`main.ts:444-445`). There is no target flag — the suffix decides.

`bend2/comp.ts` carries the target in `FL.tgt`, a three-way `"c" | "js" | "zig"` with `is_c()`, `is_js()`, `is_zig()`; it replaced a boolean `FL.js` and the replacement is total — no `FL.js` survives in `comp.ts`. `zig_lib` asserts its own precondition: `if (FL.tgt !== "zig") die("zig_lib must emit the zig target")` (`comp.ts:4514-4517`).

Two entry rewrites precede emission. `File` is allocated as `file_new(book, "zig")` (`comp.ts:4515`, again at `4525` after the rewrite); a JS book is still what `js_lib` allocates, and nothing in the Zig path reuses it. When `entry_show(book0)` holds, the book is replaced by `main_pure(book0)` (`comp.ts:4524`) — the same `main.show` walker the C and JS lanes use, so the `#|` text of a pure `main` is identical on all three lanes rather than an `io_bytes on a value that is not a String` trap.

`zig_lib` is a pure function of one book: it reads `bend2/zig/runtime.zig` from disk at emit time (`comp.ts:4539`) and prints runtime, prelude, program, entry as one source file. The output has no `@import`; the runtime travels inside it.

## Emitters

All of these live in `bend2/comp.ts`, in one numbering space shared with the C and JS emitters.

| function | owns |
|---|---|
| `zig_lib(book0)` (`4514`) | the whole file: preamble, `zig_jump_defs()`, every def, every closure, the entry, the runtime text |
| `zig_def(k, def)` (`4389`) | one top-level def: its signature, its params, the body |
| `zig_region(fn, sig, params, …)` (`4376`) | one function's frame around a body: signature, params, the region those params bound |
| `zig_func` (`4121`) | a function value in expression position, including the params it binds |
| `zig_match` (`4195`) | pattern-match dispatch, including the order arms are tried in |
| `zig_expr(tm, ty0)` (`3805`) | the term walker proper: one `Term` node to a Zig expression |
| `zig_step` (`3633`) / `zig_step_call` (`3618`) | a tail step: what `run_loop` consumes instead of a call |
| `zig_lam` (`3656`) | a `Lam` to a function plus, when it captures, a `Clo` |
| `zig_mat_clo` (`3741`) | matching on a closure |
| `zig_clo_env` | a closure's environment block: one owned block of `Term` per closure, `env_len` in the `Clo` |
| `zig_call` (`3999`) | a saturated call; unsaturated ones stay values |
| `zig_dup` (`4087`) / `zig_open` (`4097`) | duplication and `let` in the statement list |
| `zig_intr` (`3979`) | intrinsics |
| `zig_word` (`3153`) / `zig_text` (`3356`) / `zig_tag` (`3368`) | a `Word` bit pattern, a string literal, a constructor tag number |
| `zig_nest` (`3561`) / `zig_lines` (`3565`) | indentation and rendering of emitted blocks |

Counters reset per emit: `ZIG_UID`, `ZIG_BLK`, `ZIG_SITE`, `ZIG_CLOS` (`comp.ts:4527-4530`), plus `ZIG_JUMPS` at `4534`. `zig_lib` clears `PROBES` to a single entry (`4541`).

## Effects

`ZIG_EFF` (`comp.ts:3398`) maps an effect name to the Zig that implements it. `zig_eff_prelude()` (`3450`) renders the selected fragments ahead of the program, as data not as code. `zig_tier2(k)` (`3440`) is the named refusal for an effect with no Zig implementation.

Effects split by what they need from the world, and the split is in the fragment, not in the emitter: every file in `bend2/effs/*.zig` opens with `if (comptime builtin.os.tag == .freestanding)` and takes its host path (`@extern(.{ .library_name = "env" })`) there, and its native path from `std` otherwise. The emitter emits the same fragment for both targets; only the target's `builtin` decides.

- Compiled in, both classes: `print`, `print_err`, `write`, `random_u32`, `now`, `args` — `bend2/effs/{print,print_err,write,random_u32,now,args}.zig`. Native `print` writes fd 1 through `std.Io.File.stdout()` and `writeStreamingAll`, unbuffered, so a trap still leaves its output; a failed write is the named fail-stop `io_lost`, not a signal. Native `args` reads `/proc/self/cmdline` into a static buffer; a platform without that file answers `Nil`.
- Compiled in, but `Closure~apply` at the head of the chain: the closure application the tail-position Step rule exists for (see below).
- Refused by name: the file, socket, process and thread effects — `zig_tier2`, "needs the native (cpu) tier". 57 corpus refusals are of this shape.

`io_print` is not an import on the native link and not a `host.c` symbol anywhere: the fragment supplies its own writer per class.

## Control flow and tail calls

`wasm32` has no tail calls, and `@call(.always_tail)` will not compile for it. The runtime therefore has no recursion in tail position at all: `run_loop` is a `while` over `Step` that reuses one frame (`runtime.zig:184`), `run_val` (`220`) enters that loop and takes the value, and a tail step returns `.tail` for the loop to consume instead of recursing. One million consecutive tail steps are covered by a test.

The emitter decides which defs need that shape before printing any of them: `ZIG_JUMPS = zig_jump_defs()` (`comp.ts:3594`, assigned at `4534`) is the set of defs whose tail calls **transitively** reach a closure application. The return type of a function is printed after the set is known, which is why the set is computed first.

The scoping the parentheses above are about: a def whose tail calls stay inside its own cycle is a `$pc` loop over one frame; one that leaves is an ordinary call; only a def whose tail calls reach `Clo~apply` gets a `Step` body. The rule applies at tail positions and nowhere else. Applied at every call site it produced the wrong answer and two new cause rows, so the restriction is load-bearing, not a style.

`Clo` itself is a bare function pointer plus an environment: `env` and `env_len` (`runtime.zig:158`). No wrapper exists to re-enter, so `run_tail` needs no self-jump check. When a closure is applied, `run_loop` releases exactly one env owner per application (`runtime.zig:195-201`), and the heap's `.clo` arms in `release_term` (`540`, `739`) and `heap_retain` are what make that legal.

## Values

- **`string`** — UTF-8 bytes, not JS's packed `Char` chains. `str_out`/`str_in` (the lone-surrogate re-encoding JS needs) are deliberately absent from the runtime: the string representation is bytes and the invariant belongs to the encoder, not the term.
- **`u32`** — a `u32` field on the term, not a bit list. `word_to_u32`/`u32_to_word` are deliberately not ported: there is no chain to walk and none to build. Arithmetic routes through `ZIG_U32`/`ZIG_CMP` (`comp.ts:247-248`).
- **`f32`** — one `f32` field; `ZIG_F32`/`ZIG_FCMP`/`ZIG_MATH` (`comp.ts:289-291`).
- **`Nat`** — an immediate with a **48-bit ceiling**, past which the value is a successful `bend_fail` path in the C lane and a named refusal here. The entry widens a `Nat` only to `u32`; past that it is `ERR_ENTRY_NAT`, a named fail-stop, never a truncation — the low 32 bits are a plausible, wrong number.
- **`Unit`** — a zero-field constructor, `EMPTY_CTRS` at comptime, no heap cell, and answered as `.unit` rather than handed to the printer.
- **Intrinsics** — `zig_intr` (`3979`); the arithmetic, comparison and math intrinsics above are its table.
- **Partial application** — an unsaturated call stays a value; it becomes a `Clo` when its last argument arrives.

## Still open

- `main` with arguments under an IO type is refused by name: "the zig target does not handle a main with arguments yet" (`comp.ts:4559`).
- `main` whose type is a function still reaches the refusal `main's type … cannot be printed` (`4561-4562`) — the four `harness_cache_*` corpus files, three `@n:Nat -> Nat` and one `@c:Cmp -> Cmp`.
- A pure `main` whose value the exit code cannot carry is printed and answered `0`; anything else is `ERR_ENTRY_VALUE`.
- File, socket, process and thread effects have no implementation for either target class.
- `bend_main` with an argv ABI (`bend2/zig/contract.zig`) is a contract, not a wiring: the emitter prints its own `bend_entry`/`pub fn main`, and `contract.zig`'s header says it is not called from `comp.ts`.
