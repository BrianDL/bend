# Handoff — Zig entry contract written as code (Z1, 2026-12-06)

Job: **Z1** of the four-job Zig pivot (issue #100). This job writes the entry
CONTRACT as code and deliberately does **not** emit it. `bend2/comp.ts` is
untouched, so `PASS` is unchanged by this job.

## What exists now

| File | What it is |
| --- | --- |
| `bend2/zig/argv.zig` | The ONE argv decoder. `word(ptr, len)`, `count(argc)`, `decode(ptrs, lens, argc, out)`, `ENCODING`, `ENCODING_NONE`, `encodingFor(arity)`. 7 `zig test` cases. |
| `bend2/zig/contract.zig` | The four contract `pub const`s + `render` / `renderWithEntry`. Compiles standalone under `zig build-obj -fno-emit-bin`. |
| `bend2/zig/README.md` | 28 lines: what a host links, what is exported, the argv encoding, native + wasm build commands. |
| `docs/handoff-zig-contract-2026-12-06.md` | This file. |

## The contract (the whole thing)

```
ENTRY          = "bend_main"
ARITY          = 0
ARGV_ENCODING  = "none"                    // when ARITY == 0
               = "utf8-bytes-len-prefixed" // when ARITY > 0
RESULT         = "int"
```

**The arity rule, stated once:** if arity is 0 the entry takes no argv and
`ARGV_ENCODING` is the literal string `"none"`. If arity is greater than 0,
argv is encoded as **UTF-8 bytes, no NUL terminator, length-prefixed per word**
and `ARGV_ENCODING` is the literal string `"utf8-bytes-len-prefixed"`. There is
no third state and no other spelling.

**Encoding, precisely:** per word the host supplies `(ptr, len)`. `len` is
authoritative; words are not NUL-terminated; a `0x00` byte inside a word is
data; `len == 0` is a legitimate empty word. `argv.decode` clamps to
`min(argc, ptrs.len, lens.len, out.len)`, so a host claiming more words than it
describes loses the surplus words instead of provoking an out-of-bounds read.

## What Z2 must call

Z2 (wiring into the emitter) calls **one** function:

```zig
// bend2/zig/contract.zig
pub fn render(comptime arity: usize, comptime result_shape: []const u8) []const u8
```

e.g. `contract.render(arity, "int")`, whose output is exactly:

```
pub const ENTRY = "bend_main";
pub const ARITY: usize = <arity>;
pub const ARGV_ENCODING = "<none | utf8-bytes-len-prefixed>";
pub const RESULT = "<result_shape>";
```

(one declaration per line, trailing newline). `renderWithEntry(arity, shape)`
additionally appends the `export fn bend_main(...)` signature text if Z2 wants
the signature in the same fragment. Z2 must paste the *rendered text* into
generated code — it must **not** make generated code `@import` `contract.zig`,
because the generated module has to stand alone.

## Anti-drift

`contract.zig` contains a container-level `comptime` block that
`@compileError`s if `contract.ARGV_ENCODING_ARGV != argv.ENCODING`,
`contract.ARGV_ENCODING_NONE != argv.ENCODING_NONE`, or
`contract.ARGV_ENCODING != argv.encodingFor(ARITY)`. That same block
instantiates `render` / `renderWithEntry` so `zig build-obj` actually analyses
them (Zig is lazy; an uninstantiated generic would "compile" while broken).
Verified by mutating a copy of the string in `/tmp` and watching build-obj
report the error.

## Proven (commands run from the repo root)

```
zig test bend2/zig/argv.zig                                        -> 7/7 pass
zig build-obj bend2/zig/contract.zig -fno-emit-bin ...             -> no `error:` lines
zig test bend2/zig/contract.zig                                    -> 11/11 pass (also runs argv's 7)
grep -c '^test ' bend2/zig/argv.zig                                -> 7
wc -l bend2/zig/README.md                                          -> 28
zig test bend2/zig/runtime.zig                                     -> unchanged
```

## Not done, on purpose

- Nothing is wired into `bend2/comp.ts` (that is Z2).
- No entry is emitted for any test; no test result may change here.
- The wasm host path (Z4) is untouched.
