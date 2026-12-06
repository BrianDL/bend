# Handoff — dropping `gates/` from the repository

Issue: #102 — *Delete gates/ from the repo — the measurement is the operator's,
not the project's*.

The measurement harness now lives outside the repository (`u/admin/zig_gate`).
Nothing in the repository measured with it, so the in-repo copy was deleted
whole. `tests/run/*.bend` and every `#|` block are untouched: only the runner
left.

## 1. Paths deleted

All twelve files of `gates/`, and the directory itself:

```
gates/_lib.ts
gates/_run.ts
gates/bench.ts
gates/coverage.ts
gates/perf.ts
gates/ping.ts
gates/repo.ts
gates/safe.ts
gates/safe_diag.ts
gates/safe_node.ts
gates/test.ts
gates/zig_local.ts
```

Deleted with `git rm -r gates` (so the deletions are staged).

## 2. Import references found

Grep used (from the repository root), as specified by the issue:

```
grep -rn 'gates/' --include='*.ts' --include='*.mjs' --include='*.json' . \
  | grep -v '^./docs/' | grep -v '^./tests/'
```

Before the change it returned hits in two groups.

### 2a. Hits inside `gates/` — went away with the directory

Self-references only (usage lines and comment paths):

```
gates/zig_local.ts:8,20,128
gates/safe_node.ts:136
gates/ping.ts:415
gates/safe_diag.ts:4
gates/safe.ts:16,35,46,61
gates/coverage.ts:2,30,35,489,505,609
gates/perf.ts:235
gates/bench.ts:21,27,504,586
```

No action beyond the deletion.

### 2b. Hits outside `gates/` — dangling imports, fixed

Two files, both in `bend2/`, plus one non-code mention in a config file:

| Path | Reference | Action |
| --- | --- | --- |
| `bend2/docs/gen_pins.ts:26` | `import { BUILD, CC, FLAGS, MEMORY, MODES } from "../../gates/perf.ts";` | **Import removed.** The five constants were inlined verbatim (same values, same order) into the `Constants` section of `gen_pins.ts`, so the script's behaviour is unchanged. Two comment lines that pointed at `gates/perf.ts` (lines 5 and 10) were reworded to point at the local constants. No logic changed. |
| `bend2/pack/tsconfig.json:19` | `"../../gates"` in `compilerOptions.include` | **Removed** from the `include` list. `include` is now just `[".."]`. |
| `.github/workflows/repo-gate.yml:3,36,37` | `bun gates/repo.ts`, `git checkout FETCH_HEAD -- gates/` | **Not edited — out of the allowed paths** (`gates`, `bend2`, `tools`, `docs`). See §4. |

### 2c. `tests/` — not touched

The issue told us not to touch `tests/`, and the grep (which excludes `./tests/`)
found nothing there to begin with. `git diff --stat -- tests` is empty and
`ls tests/run | wc -l` is 136 before and after.

## 3. Verification

Run from the repository root (`workspace/bend2zig/bend`):

```
$ ls gates
ls: cannot access 'gates': No such file or directory

$ grep -rn 'gates/' --include='*.ts' --include='*.mjs' --include='*.json' . \
    | grep -v '^./docs/' | grep -v '^./tests/'
(no output)

$ ls tests/run | wc -l
136          # unchanged: 136 before the change, 136 after

$ git diff --stat -- tests
(empty)

$ git status --porcelain
 M bend2/docs/gen_pins.ts
 M bend2/pack/tsconfig.json
D  gates/_lib.ts
D  gates/_run.ts
D  gates/bench.ts
D  gates/coverage.ts
D  gates/perf.ts
D  gates/ping.ts
D  gates/repo.ts
D  gates/safe.ts
D  gates/safe_diag.ts
D  gates/safe_node.ts
D  gates/test.ts
D  gates/zig_local.ts
```

No build and no test was run.

## 4. Left behind on purpose — follow-up needed

These still *mention* `gates/`, but none of them is an import in a `.ts`,
`.mjs` or `.json` file, and none is inside a path this change was allowed to
edit. They are listed here so the follow-up is a decision, not a surprise.

1. **`.github/workflows/repo-gate.yml`** — a real dangling runner reference.
   The `repo-gate` job does `git checkout FETCH_HEAD -- gates/` and then
   `bun gates/repo.ts`. It restores the gate from `main` today, so it keeps
   working while `main` still has `gates/`; the moment this change lands on
   `main` that step fails. The whole workflow should be deleted (the repo gate
   is the operator's tooling, same argument as `gates/` itself). Not done here
   because `.github/` is outside the allowed edit paths.
2. **`AGENTS.md`** (lines 9, 30–40, 50) — documents `gates/test.ts`,
   `gates/perf.ts`, `gates/repo.ts`, `gates/ping.ts`, `gates/safe.ts`,
   `gates/_run.ts` as the repo layout. Should lose that section. Not done here
   because it is a top-level doc outside the allowed edit paths.
3. **`bench/runtime/_pin_/apple_m4.txt`, `bench/checker/_pin_/apple_m4.txt`** —
   provenance comment lines ("`bun gates/perf.ts --pin`") inside pinned data
   files. Historical record of how the numbers were produced; leave as is.
4. **`bend2/docs/gen_gifs.ts`, `bend2/docs/gen_charts.ts`** — only mention
   `gen_pins.ts` in comments; they never imported `gates/`. Untouched.
5. `bend2/zig/runtime.zig:48` matches "gates" only inside the word "delegates"
   — a false positive, untouched.
