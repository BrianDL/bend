# #73 — the host prints the stderr lane on a trap (2026-12-05)

Issue: #73. Files: `tools/run_zig_wasm.mjs` (the trap `catch`), this file.

**Not touched:** `bend2/` (including `comp.ts`), `gates/`, `tests/`, and every
test expectation. This is the instrument only; no trap is fixed here.

## 1. What was wrong

#68 gave every fail-stop a name: the root panic handler in
`bend2/zig/runtime.zig` writes the reason to `env.io_print_err` **before**
trapping. But the host collected that lane into `err` and then, on a trap,
called `usage()` — which writes one line and exits 2 — without ever printing
it. So nineteen traps all read:

```
run_zig_wasm: main trapped: unreachable
```

The text was in `err` the whole time; nothing surfaced it.

## 2. The change

`io_print_err` already pushes into `err` (`err.push(text(ptr, len))`), and
`err.join("")` is already how the success path reports the lane. The trap
`catch` now reads that same array before `usage()` exits:

```js
let value;
try {
  value = instance.exports.main();
} catch (e) {
  // The module's own panic handler writes the reason to the stderr lane
  // BEFORE trapping, so the text exists even though the trap carries none.
  // Print it first: an unnamed trap costs a whole investigation, a named one
  // is a task.
  const why = err.join("");
  if (why.trim()) process.stderr.write(`run_zig_wasm: reason: ${why.trim()}\n`);
  usage(`main trapped: ${e && e.message ? e.message : e}`);
}
```

No new import, sink or dependency: it is the same `err` array and the same
`process.stderr.write` diagnostic shape the file already uses. Printing the
reason **before** `usage()` means `gates/zig_local.ts`'s `first_line(run.err)`
(its TRAP evidence) is now the named reason instead of `main trapped:
unreachable`. Verdicts and gate counts are unchanged — only the evidence text
improves.

## 3. Before/after

Emitted and built exactly as the gate does (`-OReleaseSmall`,
`zig build-exe … --cache-dir /tmp/zc --global-cache-dir /tmp/zgc`), then run
under the pre-change host (`git show HEAD:tools/run_zig_wasm.mjs`) and the
working-tree host.

**Trapping test — `tests/run/family_field_hot.bend`:**

```
===== BEFORE =====
run_zig_wasm: main trapped: unreachable
exit: 2

===== AFTER =====
run_zig_wasm: reason: bend: io_bytes on a value that is not a String
run_zig_wasm: main trapped: unreachable
exit: 2
```

The trap is still a trap (exit 2, same verdict), now with its cause attached.

**Passing test — `tests/run/f32_read.bend`, unchanged:**

```
===== BEFORE =====
1.2345679 16777216 0.1
run_zig_wasm: main() -> 0
exit: 0

===== AFTER =====
1.2345679 16777216 0.1
run_zig_wasm: main() -> 0
exit: 0
```

The `catch` is only on the trap path, so a module that returns never reaches
it.

## 4. Scope

* Only `tools/run_zig_wasm.mjs` (one `catch` block) and this file.
* `bend2/comp.ts`, `bend2/zig/runtime.zig`, `gates/`, `tests/` untouched.
* No test expectation changed. Scratch (emitted `.zig`/`.wasm`, the old host)
  lived in `/tmp/z73`; the repo has no untracked build output and
  `bend2/main.ts` is left non-executable.
