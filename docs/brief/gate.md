# gate.md — the gate of record, the corpus, and what a lane runs

Current state only. Numbers are the ones measured on `master @ 95871860` (the merged tree, upstream v2.0.41 + the Zig backend).

## The gate of record

The measurement harness no longer lives in the repository: it is `u/admin/zig_gate` in the Windmill workspace. The repository keeps the *local* gates (`gates/`), which is why a lane can verify itself without the workspace.

`u/admin/zig_gate` takes `forgejo`, `repo` (default `bend2zig/bend`), `ref`, `glob` (default `*`), `pin`, `timeout_ms` (default 1800000), `tail_lines`, `overlay_ref`, `overlay_paths`, and returns `{repo, ref, sha, pin, overlay{ref, applied}, exit, duration_s, counts, score, in_scope, out_of_scope, bucket, causes, tail, harness_chars, pass}`.

Three rules that are not negotiable, each learned by breaking it:

1. **`ref` is a branch name, never a sha.** A sha fails.
2. **The `pin` identifies the instrument.** The harness is written from a pinned commit — `81690155883f78833860c4306b3a8c2a564b0ac2`, 23 110 characters — and the pin is never bumped to make a lane look better. A tree measured by a different harness is not comparable.
3. **Gate serially.** Two gates run at once both reported `TIMEOUT zig build-exe exceeded 30 s`; the same branches gated alone measured in 24 s and 7 s. The harness's per-test build budget is 30 s wall and a second gate starves it.

Measured durations on this corpus: **65 s** (`zig@899ef642`) and **78 s** (`master@95871860`). A full pass is under two minutes, not fifteen.

## Corpus and buckets

The corpus is `tests/run` (`gates/zig_local.ts:76`). Each test carries its expected output in a `#|` block. A test is classified:

| bucket | meaning |
|---|---|
| `PASS` | emitted, compiled, ran, and its value equals both the `#|` block and the JS lane |
| `WRONG` | it ran and printed something else |
| `TRAP` | emit or `zig build-exe` failed, or the program trapped |
| `REFUSED` | the emitter declined by name — a deliberate, named refusal, not a crash |
| `TIMEOUT` | emit or build exceeded the 30 s budget |
| `NO_ORACLE` | no `#|` block to compare against, or the block is a failure transcript rather than a value |

The numbers of record on `master @ 95871860`:

```
PASS 122  WRONG 0  TRAP 0  REFUSED 4  NO_ORACLE 8
in_scope 126   out_of_scope 8
```

**The denominator rule.** `REFUSED` and `NO_ORACLE` are not counted. `in_scope` is 126 — every test that has a usable oracle — and 4 of those are refusals, so the score of record is **122/122**. The harness prints `122/126 (97%)` because it keeps `REFUSED` in its own denominator; that 97 % is the instrument's arithmetic, not the project's target.

Cause rows on `master`:

```
  8  failure-transcript oracle
  3  main's type @n:Nat -> Nat cannot be printed (a function, a Type, an erased or dependent field)
  1  main's type @c:Cmp -> Cmp cannot be printed (a function, a Type, an erased or dependent field)
```

## The four refusals and the eight no-oracle tests

**Four `REFUSED`, all `harness_cache_*`.** They are the `law main: for n: Nat` shape: a `main` that still takes arguments, whose type the printer cannot name. Two are `harness_cache_purity_shrink` (`@n:Nat -> Nat`) and `harness_cache_stats_flip` (`@c:Cmp -> Cmp`); the causes above account for all four, and `comp.ts:4554` names this family as the reason the refusal exists. They are out of the fires, not out of the count.

**Eight `NO_ORACLE`.** Their `#|` block is a failure transcript, not a value — `nat_overflow` and `nat_overflow_wide` say `bend: a Nat past the largest immediate 2^48-1`. Comparing stdout against a transcript would measure the wrong thing, so they are excluded from `in_scope` rather than converted into tests.

A refusal is only acceptable while it is **named**: the emitter's `die(...)` carries the reason and the gate attributes it. An unattributed failure is a `TRAP`, and a trap is never acceptable.

## What a lane runs before it asks for a gate of record

```bash
bun gates/zig_local.ts                # the whole corpus
bun gates/zig_local.ts <glob>         # one family, for a decision
```

One test gets 30 s for emit, compile and both lanes, four at a time (`zig_local.ts:103-109`). Per test it does exactly three things, which is the definition of the measurement:

```bash
bun bend2/main.ts <test>.bend -o x.zig
zig build-exe x.zig -target wasm32-freestanding -fno-entry --export=main \
  -OReleaseSmall -femit-bin=x.wasm --cache-dir <c> --global-cache-dir <gc>
node tools/run_zig_wasm.mjs x.wasm --expect <oracle>
```

`zig build-exe` can exit 0 after printing `error:`, so the harness treats the **output file** as the signal, not the exit status (`zig_local.ts:395-411`). The wasm host supplies the six `env` imports and reports a pure `main`'s return value on stderr (`run_zig_wasm: main() -> …`); an IO `main` prints and is compared on stdout.

## The other gates

| gate | what it proves | needs |
|---|---|---|
| `gates/repo.ts` | the allow list and the `ttok` token caps — comp.ts must not grow past its budget | `bun`, `ttok==0.3` |
| `gates/coverage.ts` | which parity keys have a test | `bun` |
| `gates/perf.ts` | throughput on the bench corpus | `bun` |
| `gates/ping.ts` | the probe/budget harness | `bun` |
| `gates/test.ts`, `gates/_lib.ts`, `gates/_run.ts` | the repo's own test harness and helpers | `bun` |
| `gates/safe*.ts` | the safe-API diagnostics | `bun` |

CI is **`repo.ts` only** (`.github/workflows/repo-gate.yml`): it checks out `gates/` from `main` over the PR's tree and runs `bun gates/repo.ts` with `bun 1.4.0` + `pipx install ttok==0.3`. It never compiles Zig, so a green GitHub check says nothing about the Zig target.

## Fold simulation — the overlay

`overlay_ref` + `overlay_paths` lay another ref's files over the clone, so the **merged** tree can be measured without merging anything:

```jsonc
{ "ref": "<the base, a branch>", "overlay_ref": "<the PR head>",
  "overlay_paths": ["bend2/comp.ts", "bend2/effs/"] }   // exactly the PR's touched files
```

Read `overlay.applied` before believing a green run: a path the overlay ref does not have comes back as `"<p> (NOT APPLIED — absent from <ref>)"`, and a simulation that applied nothing has measured the base alone. A git-clean merge can still be semantically broken — one fold took PASS 111 to 98 with fifteen new traps — so a fold is never merged on the strength of the two branches' own scores.

## Still open

- **No native lane.** `gates/zig_local.ts:397` compiles `wasm32-freestanding` only. The native entry exists (`comp.ts:4619-4627`) and is unverified per test, and native `IO.args` (Linux `/proc/self/cmdline`) is exercised by no test.
- **Six upstream tests are outside the corpus.** The merge added `tests/io/build_stop.bend`, `tests/io/runtime_gpu_huge.bend`, `tests/io/u32_host_export.bend`, `tests/gfx/window_scale.bend` and `tests/reg/array_open_element_import.bend` (+ their `.js` expectations) — none of them is in `tests/run`, so parity does not cover them.
- **No `zig` version is pinned** anywhere in the repo (`zig_local.ts:101` calls the bare name), so two machines can measure different compilers.
