# Handoff — `FL.js` boolean → three-way `FL.tgt` (issue #1, Phase 1)

Behaviour-preserving refactor of `bend2/comp.ts` only. No `zig_*` emitter, no
`RUNTIME_ZIG`, no `.zig` branch in `bend2/main.ts`, no `tpl_ops` change, and
`bend2/bend.ts` / `bend2/safe.ts` are untouched.

Branch: `agent/01a2352f-4647-e07a-bd3f-42f3563950ff` (cut from `master`).
Only `bend2/comp.ts` and this file are modified.

## 1. The mode

Added next to `let FL: File;`:

- `export type Tgt = "c" | "js" | "zig";` — line 305
- `const TGT_EXT: Record<Tgt, string> = { c: ".c", js: ".js", zig: ".zig" };` — line 308
- `function is_c()` — line 312, `function is_js()` — line 316,
  `function is_zig()` — line 320 (each is a one-line read of `FL.tgt`)
- `FL.tgt: Tgt` replaces `FL.js: boolean`; the `File` type is still
  `ReturnType<typeof file_new>`, so no separate declaration changed.
- `function file_new(book: Bend.Book, tgt: Tgt)` — line 1187; it stores `tgt`
  and refuses the unwired lane (see §5).

`grep -c 'FL\.js' bend2/comp.ts` → **0**
`grep -c 'FL\.tgt' bend2/comp.ts` → **15**

The 15 `FL.tgt` lines are: the three predicates (312/316/320), `targets()`
(579), `TGT_EXT[FL.tgt]` in `effect_src` (2742), the four `die()` messages that
name the lane (2583, 2715, 2730, 2737), the two stub messages (2963, 2968), and
the mode's doc block above the type (300–303). The 14 transformed sites
themselves spell their lane tests with `is_c()/is_js()/is_zig()` exactly as the
issue's tables require; `grep -c` counts lines, and a `? :` chain keeps both
`is_js()` and `is_zig()` on one line, so the site count alone cannot reach 14.

## 2. The 14 sites (final line numbers)

Line numbers are `bend2/comp.ts` **after** the edit.

### Kind A — C only

| # | master | final | transformation applied |
|---|---|---|---|
| 1 | 1219 | **1269** | `if (!FL.js) {` → `if (is_c()) {` (in `file_book`, the `ty_srcs` scan the comment already calls C-only) |
| 2 | 2628 | **2685** | `if (FL.js) { return; }` → `if (!is_c()) { return; }` (in `emit_chain`; JS and Zig take no alloc-sharing path) |
| 3 | 2684 | **2753** | `if (!FL.js) c_ids(...)` → `if (is_c()) c_ids(...)` (only the C lane scans effect sources for `CID`/`FID`) |

### Kind B — two-form choice, now three-way

| # | master | final | transformation applied |
|---|---|---|---|
| 4 | 550 | **591** | `intr_of`: `it && (FL.js ? it.JS : it.C !== undefined) ? it : undefined` → `it && targets(k).some((t) => has(t, it)) ? it : undefined`; `targets()` at 577, `has()` at 585 |
| 5 | 555 | **598–601** | `op_bare`: `!(FL.js && s.$ === "Ctr" && …)` → `!((is_js() \|\| is_zig()) && s.$ === "Ctr" && …)` |
| 6 | 1974 | **2024** | `emit_hold`: `${FL.js ? "const" : lay_c(…)}` → `${is_js() \|\| is_zig() ? "const" : lay_c(…)}` |
| 7 | 2545 | **2600** | `emit_tab` key: `is_js() ? js_word(k, v) : is_zig() ? zig_word(k, v) : v + "ull"` |
| 8 | 2547 | **2603** | `emit_tab` access: `is_js() ? \`${tab}[Math.min(…)]\` : is_zig() ? zig_tab(tab, s, n) : \`TAB_AT(…)\`` (same order as the issue) |
| 9 | 2654 | **2717** | `c_ids`: `src.replace(is_js() ? ID_WORDS : is_zig() ? ID_ZIG : ID_C, …)` |
| 10 | 2656 | **2719** | private-name test: `!p \|\| ((is_js() \|\| is_zig()) && src[at - 1] === "#")` |
| 11 | 2666 | **2729–2731** | `is_js() ? JSON.stringify(…) : is_zig() ? die("…has no id form yet") (2730) : name_id(…)` |
| 12 | 2672 | **2739** | miss message: `is_js() ? "a foreign def without a .js import: " : is_zig() ? "a foreign def without a .zig import: " : "no .c import: "` |
| 13 | 2674 | **2742** | `x.endsWith(FL.js ? ".js" : ".c")` → `x.endsWith(TGT_EXT[FL.tgt])` |
| 14 | 2682 | **2750** | backslash-newline splice: `is_js() \|\| is_zig() ? raw : raw.replace(/\\[ \t]*(\r\n?\|\n)/g, "")` |

`file_new` call sites (final): 1770, 2857, 2887, 3169.

### One deliberate deviation from the issue's table: line 1720 → 1770

The issue says 1720 becomes `"c"`. At master that call site is **not**
`file_new(book, false)`; it is `FL = file_new(book, whole);` inside
`main_pure(book, whole = false)`, and `whole` **is** the old `js` flag:
`js_book` calls `main_pure(book, true)`, i.e. the JS lane.

- Exact translation of the old boolean: `file_new(book, whole ? "js" : "c")`
  (applied at line 1770).
- Hard-coding `"c"` there flips `FL.tgt` to `"c"` for the duration of
  `main_pure` during every JS build. It happens to move no bytes on the 17
  benchmarks (I ran the gate both ways: 34/34 PASS either way), but it is a
  real change of lane for a code path the old code ran as JS, so it is not
  behaviour-preserving in general.

The other three call sites are literal booleans and follow the issue exactly:
2788→2857 `"c"`, 2818→2887 `"c"`, 3089→3169 `"js"`.

## 3. `targets(name)` / `has(t, it)` semantics

```ts
// The targets a name is considered on: the lane being emitted. The name is
// passed so Phase 3 can narrow this per def, once a def may declare zig only.
function targets(name: Name): Tgt[] {
  void name;
  return [FL.tgt];
}

function has(t: Tgt, it: Intr): boolean {
  return t === "c" ? it.C !== undefined
    : t === "js" ? it.JS !== undefined
    : it.ZIG !== undefined;
}
```

- `targets(name)` is the single place that answers "which targets do we ask
  about for this name". Today a name is only ever emitted into the file being
  built, so the list is `[FL.tgt]`. The `name` parameter is threaded through
  deliberately: Phase 3 makes the answer per def (a def may declare `zig` only),
  and every caller already passes it. It is `void`ed so the intent is explicit.
- `intr_of` therefore keeps its old meaning: the intrinsic is returned when the
  lane currently being emitted declares it, and `undefined` otherwise. Because
  `targets()` returns exactly one lane, `.some(has)` is `has(FL.tgt, it)`, which
  for `"c"` and `"js"` is bit-for-bit the old `FL.js ? it.JS !== undefined :
  it.C !== undefined`.
- `has()` tests **field presence**, not truthiness. This matters because
  `C?: string | string[] | null` uses `null` to mean *"the op exists on this
  target but has no inline template"* (e.g. `js_expr` checks
  `intr_of(...)?.C === null` to pass an extra length argument). Under a
  truthiness test `C: null` would read as "unavailable" and silently drop such
  an op from the C lane. `C: null` ⇒ present (`!== undefined` is true);
  `C: undefined` (or the key absent) ⇒ absent. `ZIG?: string | null` is typed
  the same way so a future Zig op can also exist without an inline template.

`tpl_ops` is unchanged: it still fills only `{ C, JS }`, so no `ZIG` field is
ever produced in this phase (three-way intrinsics are Phase 5).

## 4. Baseline (captured before any edit)

`bench/runtime/` holds 18 directories; `_pin_/` has no `main.bend` (it holds
`apple_m4.txt` / `apple_m4_max.txt`), so 17 programs × 2 outputs.

**Count: 34 files. Exclusions: none — every program emitted both targets at
baseline with no error.**

```
bfs.c            bfs.mjs
editdist.c       editdist.mjs
gameoflife.c     gameoflife.mjs
hashmap.c        hashmap.mjs
histogram.c      histogram.mjs
kmeans.c         kmeans.mjs
lexer.c          lexer.mjs
mandelbrot.c     mandelbrot.mjs
merkle.c         merkle.mjs
nbody.c          nbody.mjs
queens.c         queens.mjs
raytrace.c       raytrace.mjs
symreg.c         symreg.mjs
terrain.c        terrain.mjs
tree-bitonic.c   tree-bitonic.mjs
tree-matmul.c    tree-matmul.mjs
tree-radix.c     tree-radix.mjs
```

Baseline was written to `/tmp/base` with
`bun bend2/main.ts <dir>/main.bend -o /tmp/base/<name>.{c,mjs}`; the post-change
run wrote `/tmp/after` the same way and each pair was compared with `cmp -s`.

## 5. `die()` guards — why the Zig arm is unreachable

`file_new` is the only writer of `FL.tgt` and it refuses the lane outright:

- **1188–1191**: `if (tgt === "zig") die("the zig target is not wired yet:
  there is no zig_* emitter");` — so no `File` is ever created with
  `tgt === "zig"`, `is_zig()` is always false at runtime, and no public entry
  point (`compile_book`, `js_book`, `js_lib`, `io_run`) can reach a Zig form.
  This is the primary guard; everything below is defence in depth for the day
  someone relaxes it.

Per-site guards where a Zig arm would otherwise borrow another lane's form:

- **2582–2584** (`row_val`): a zig row must not run the JS constant folder —
  `die("the zig target has no row folder yet")`.
- **2713–2716** (`c_ids` entry): `die("…has no id splicer yet")`, so the
  `ID_ZIG` select at 2717 can never run (hence `const ID_ZIG = ID_C` at 2711 is
  a totality placeholder, not a C fallback).
- **2730** (`c_ids` result, in the return opened at 2729): the zig arm is `die("…has no id form yet")` instead
  of `name_id` (the C form).
- **2735–2738** (`effect_src` entry): `die("…cannot import a foreign def yet")`,
  so the three-way miss message at 2739 and `TGT_EXT[FL.tgt]` at 2742 are never
  reached with `"zig"`; a `.zig` import is never read as C.
- **2603** (`emit_tab`): the zig arm is `zig_tab(...)`, which dies.
- **2962–2965** `zig_word(k, v)` and **2967–2970** `zig_tab(tab, s, n)`: the two
  stubs that keep the three-way selects total; both `die()` and return `never`.

No Zig path can emit C (or JS) text: every arm that lacks a `zig_*` sibling
either dies or is guarded by an entry-level `die()`.

## 6. Byte-identical comparison — verbatim

`cmp -s /tmp/base/<f> /tmp/after/<f>`, one line per file:

```
PASS bfs.c
PASS bfs.mjs
PASS editdist.c
PASS editdist.mjs
PASS gameoflife.c
PASS gameoflife.mjs
PASS hashmap.c
PASS hashmap.mjs
PASS histogram.c
PASS histogram.mjs
PASS kmeans.c
PASS kmeans.mjs
PASS lexer.c
PASS lexer.mjs
PASS mandelbrot.c
PASS mandelbrot.mjs
PASS merkle.c
PASS merkle.mjs
PASS nbody.c
PASS nbody.mjs
PASS queens.c
PASS queens.mjs
PASS raytrace.c
PASS raytrace.mjs
PASS symreg.c
PASS symreg.mjs
PASS terrain.c
PASS terrain.mjs
PASS tree-bitonic.c
PASS tree-bitonic.mjs
PASS tree-matmul.c
PASS tree-matmul.mjs
PASS tree-radix.c
PASS tree-radix.mjs
```

34/34 PASS, 0 FAIL.

## 7. End-to-end checks

```
$ bun bend2/main.ts bench/runtime/merkle/main.bend -o /tmp/m.mjs
JS EMIT OK                                   # exit 0
$ bun bend2/main.ts bench/runtime/merkle/main.bend -o /tmp/m.c
$ cmp -s /tmp/m.c /tmp/base/merkle.c
MERKLE C IDENTICAL                           # byte-identical to pre-change
$ bun bend2/main.ts tests/run/nat_add_infix.bend
6n
```

## 8. Scope

```
$ git status --porcelain | grep -v '^ D media/\|^ D paper/'
 M bend2/comp.ts
?? docs/

$ ls docs/
handoff-bend-tgt-refactor-2026-12-01.md
```

`media/` and `paper/` are absent from this workspace (excluded from the upload)
and their `D` entries are pre-existing; they are not staged and nothing in them
was touched. `bend2/main.ts` arrived with the executable bit stripped, which
showed up as a mode-only `M`; it was restored with `chmod +x` so the tree names
only `bend2/comp.ts` plus this handoff. `git diff --stat` over
`bend2/comp.ts bend2/bend.ts bend2/safe.ts` reports `bend2/comp.ts` only.

## 9. `gates/test.ts` — not run

`bun gates/test.ts` is the cluster gate: it takes node slots from
`/tmp/bend-cluster-slots` and ssh's every shard to a `cluster-NN` mini. There is
no local mode in this environment (no cluster, no slots), so it was **not run**.
The gate for this change is the byte-identical comparison in §6, which is the
acceptance criterion in issue #1. The suite must be run on the 48-mini cluster
before merge.
