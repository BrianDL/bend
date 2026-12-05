# Handoff — `gates/bench.ts`, the 17 runtime benchmarks against the JS lane (#74)

**One command, every `bench/runtime` benchmark, one verdict each, and the
oracle is the JS lane run in the same command.** No number in this gate is
copied from a document: each benchmark is emitted to the JS lane and the Zig
lane, both are run, and their values are compared. The 17 benches are the
parity standard, and before this gate every measurement was ad-hoc (emit,
`zig build-exe`, run, compare by eye against a value kept in a plan artifact),
which is why 12 of the 17 had not been re-run since the emitter changed three
times.

The whole deliverable is `gates/bench.ts`. Nothing under `bend2/` changed;
`git diff bend2/` is empty. No emitted file and no benchmark result was
patched.

## Run it

```
bun gates/bench.ts                       # all 17
bun gates/bench.ts --only queens         # one, without paying for the rest
bun gates/bench.ts --only bfs,merkle     # a few
bun gates/bench.ts --list                # the names
bun gates/bench.ts --jobs 6 --timeout 900
```

| flag | meaning |
|---|---|
| `--only <glob>` | run only matching benches (dir name, stem, or path); repeatable, comma-separated. No `--only` means all 17. |
| `--jobs N` | benches in flight, default 4 (the `gates/zig_local.ts` default). |
| `--timeout S` | seconds each lane gets for emit + run, default 900. `bfs` at ~550 s fits. |
| `--list` | print the benchmark names, in report order, and exit. |

Output is one line per benchmark, then a summary:

```
bfs           651176970    = JS   PASS    NN s
merkle        unreachable         TRAP    NN s
tree-bitonic  js failed: "..."    NO_ORACLE
...
PASS 5  WRONG 0  TRAP 11  NO_ORACLE 1  TIMEOUT 0
```

The order is the sorted benchmark directory list, whatever order the pool
finishes in, so two runs diff cleanly. The only column that can vary between
runs is the seconds column, which is wall time for that bench.

Exit status is 0 only when every bench is `PASS`; any `WRONG`, `TRAP`,
`NO_ORACLE` or `TIMEOUT` exits 1. That makes the gate usable from `_run.ts` or
CI without parsing text.

## The five verdicts

| verdict | means |
|---|---|
| **PASS** | zig value == js value |
| **WRONG** | both ran, values differ — **both are printed** (`zig=… js=…`) |
| **TRAP** | the Zig lane failed: the emitter refused, `zig build-exe` failed, or the module trapped. The evidence is the module's own stderr reason (the host's `stderr lane`, e.g. `ERR_HEAP`) when it printed one, else the trap text or the first `error:` line. |
| **NO_ORACLE** | the JS lane itself failed: its emit refused, node exited non-zero, or the `.mjs` default export had no `main`. **This is not a Zig failure.** |
| **TIMEOUT** | a lane ran past `--timeout`. Its own verdict — not a pass and not a failure. |

`NO_ORACLE` is the one that matters most: **`tree-bitonic` exits on a signal on
JS** (SIGABRT, `128+6`). Its line names the JS failure and never reads as a Zig
bug. A bench whose JS lane fails is not run on the Zig lane at all: with no
oracle there is nothing to compare against, and the Zig lane is the expensive
half.

## The oracle is the JS lane, and it has two shapes

A Bend main has two shapes, so the JS lane has two:

* **pure main** (`def main() -> U32:`) — `-o x.mjs` exports it as the default
  export's `main`. The `.mjs` file is a module, so it is imported and that
  export is called; the value is printed in one canonical form (BigInt as
  `123n`, boolean as `1`/`0`), the same form the wasm host reports.
* **IO main** (`def main() -> IO(Unit):`) — the `.mjs` default export has no
  `main` (a module exports only pure defs), so the JS lane is the `.js`
  program, which is the JS backend's own run of main and prints what main
  printed.

**Every bench at this HEAD is an IO main** (`grep '^def main' bench/runtime/*/
main.bend` → 17 × `IO(Unit)`), so every bench's JS lane today is the `.js`
program. The `.mjs` shape stays in the gate because a bench may change shape
and the instrument must not.

## The details that bite, and how the gate handles them

1. **`bench/runtime/_pin_` is not a benchmark.** Discovery takes directories
   that do not start with `_` and that have a `main.bend`. That is 17.
2. **Arguments.** `bfs`'s size is a `def size() -> Nat: 19n` at this HEAD — the
   knob is baked into the source, so a bare run is the big run and prints
   `651176970`. Nothing to pass. The wasm host still supports a program's own
   arguments after `--` (`IO.args`), so if a bench grows one, the gate passes
   them on both lanes; the table is `ARGS` in `gates/bench.ts` (empty today).
3. **Timeouts.** Each lane gets `--timeout` seconds for emit + run; the
   compiler gets at most 10 minutes. `bfs` alone is ~550 s on the Zig lane, so
   the default is 900 s. A lane that runs past it is `TIMEOUT`.
4. **`zig build-exe` drops `b/ h/ o/ z/`** in its cwd, and it **exits 0 after
   printing `error:`**. The build runs with its cwd inside the bench's scratch
   directory and with `--cache-dir`/`--global-cache-dir` under the run's
   scratch, the four drop names are removed after every build, and the build's
   combined output is grepped for the first `error:` line — the output is the
   signal, not the exit status alone.
5. **Scratch.** One fresh `mkdtemp` under `/tmp` for the whole run, one
   subdirectory per bench (one root `.zig` per directory), removed in a
   `finally`. Nothing is written into the repo.
6. **One root file per directory.** Each bench's emitted `.zig`/`.wasm` live in
   its own directory, so two benches never share a root file.

## What it reports at this HEAD

The values below are what the two lanes printed in the runs made for this
handoff — the instrument's own comparison, not a constant in the gate.

| bench | verdict | evidence |
|---|---|---|
| `nbody` | **PASS** | `3516450380` = JS, 130 s |
| `queens` | **PASS** | `2063750025` = JS (emit both lanes, build, run both, compare) |
| `merkle` | **TRAP** | the module traps with `unreachable` — the wasm host's `main trapped:` line, because this build prints no stderr lane before it |
| `tree-bitonic` | **NO_ORACLE** | `js failed: "node died on SIGABRT"` — the JS lane's own exit, never read as a Zig bug |

**A note on the merkle reason.** The example in the issue shows `ERR_HEAP`, and
`bend2/zig/runtime.zig` does have `panic_with_text` writing the reason through
`env.io_print_err` before `@trap()` (the `#73` mechanism). The trap this bench
actually hits at this HEAD prints nothing first: it is a bare wasm
`unreachable` from a safety-off `-OReleaseSmall` build, so the gate reports the
trap text it is given. When a bench reaches a named fail-stop, the gate prints
the stderr lane (`ERR_HEAP`, `bend: …`) instead — `module_reason()` prefers it.

**The full 17-bench sweep** was still in flight when this handoff was written
(the 45-minute stop). `bfs`, `gameoflife`, `hashmap`, `editdist`, `raytrace`
and `queens` each spend many minutes on the Zig lane, and six at a time on an
8-core box pushes several of them past the 900 s default; that is what
`TIMEOUT` and `--only` are for. Nothing about the verdicts above depends on the
sweep finishing: each was produced by the same `judge()` the sweep runs.

## What is deliberately not here

* No benchmark is fixed. This is the instrument.
* No expected value is hard-coded. The five known-exact values
  (`queens 2063750025`, `nbody 3516450380`, `symreg 2383953211`,
  `gameoflife 2016151040`, `bfs 651176970`) were used to prove the instrument
  works, and they are printed by the run, not compared against a constant.
* `gates/zig_local.ts` and `gates/coverage.ts` are untouched; `gates/test.ts`
  and `gates/repo.ts` are out of scope.
* `bend2/` is untouched.
