#!/usr/bin/env node
// Run a Bend-emitted wasm32-freestanding module under a host that supplies the
// tier-1 effects, then check the value it produced against the JS lane.
//
// A freestanding module has no imports unless it declares them, so the emitter
// prints an `extern "env"` declaration for each tier-1 effect
// (`bend2/comp.ts`, `ZIG_EFF_PRELUDE`) and this file is the other half of that
// contract. The shape is pointer/length over the module's own linear memory,
// with no Zig types in the ABI:
//
//     extern "env" fn io_print(ptr: [*]const u8, len: usize) void;
//     extern "env" fn io_print_err(ptr: [*]const u8, len: usize) void;
//     extern "env" fn io_write(ptr: [*]const u8, len: usize) void;
//     extern "env" fn io_random_u32() u32;
//
// The two tier-2 effects that need a host but no operating system are the same
// shape, and are declared in `bend2/zig/runtime.zig` rather than in the
// emitter's prelude (`IO.now` needs a clock and `IO.args` needs argv, and
// `wasm32-freestanding` has neither):
//
//     extern "env" fn io_now_ms() u64;
//     extern "env" fn io_args_blob(buf: [*]u8, cap: usize) usize;
//
// Neither is wired into the emitter's `ZIG_EFF` table yet, so no module that
// runs today imports them. Only the imports a module actually uses are
// declared in its import section, so the object below supplies all six and the
// unused ones are ignored — which is what lets these two land before the
// emitter knows about them.
//
// Usage:
//   node tools/run_zig_wasm.mjs <file.wasm> --expect <text>
//   node tools/run_zig_wasm.mjs <file.wasm> --expect-file <path>
//   node tools/run_zig_wasm.mjs <file.wasm>            # just run, print
//   node tools/run_zig_wasm.mjs <file.wasm> -- a b      # IO.args: prog, a, b
//
// The captured stdout is written to this process's stdout so the caller can
// diff it; diagnostics go to stderr. Exit status is 1 when the captured output
// differs from `--expect`, 2 on a usage or instantiation error, 0 otherwise.

import { readFileSync } from "node:fs";

function usage(msg) {
  process.stderr.write(`run_zig_wasm: ${msg}\n`);
  process.exit(2);
}

const args = process.argv.slice(2);
const wasmPath = args[0];
if (!wasmPath) {
  usage("no .wasm given");
}

let expect;
let expectGiven = false;
// Arguments after `--` are the program's own: they become `IO.args`'s tail.
let extra = [];
for (let i = 1; i < args.length; i += 1) {
  const a = args[i];
  if (a === "--") {
    extra = args.slice(i + 1);
    break;
  } else if (a === "--expect") {
    expect = args[i + 1];
    if (expect === undefined) usage("--expect needs a value");
    expectGiven = true;
    i += 1;
  } else if (a === "--expect-file") {
    const p = args[i + 1];
    if (p === undefined) usage("--expect-file needs a path");
    expect = readFileSync(p, "utf8");
    expectGiven = true;
    i += 1;
  } else {
    usage(`unknown argument ${a}`);
  }
}

const bytes = readFileSync(wasmPath);

// `IO.args`'s value, built once: the module as invoked, then any argument the
// caller passed after `--`, NUL-separated with no trailing NUL. The harness
// passes none, so this is the program alone, which is what `tests/io/args.bend`
// expects (`True 0`).
const argBlob = new TextEncoder().encode([wasmPath, ...extra].join("\u0000"));

// The three output effects each keep their own stream so a mismatch can say
// which one it came from; `--expect` is compared against stdout alone, the way
// the JS lane's `console.log`-free `io_out(stdout, ...)` behaves.
const out = [];
const err = [];
let memory = null;
let seed = 0x9e3779b9;

const decoder = new TextDecoder("utf-8", { fatal: false });

// A view is made per call: `memory.buffer` is detached and replaced when the
// module grows its memory, so a cached view would go stale.
function text(ptr, len) {
  if (memory === null) throw new Error("an effect ran before instantiation");
  const view = new Uint8Array(memory.buffer, ptr >>> 0, len >>> 0);
  return decoder.decode(view);
}

const importObject = {
  env: {
    io_print(ptr, len) {
      out.push(text(ptr, len));
    },
    io_print_err(ptr, len) {
      err.push(text(ptr, len));
    },
    io_write(ptr, len) {
      out.push(text(ptr, len));
    },
    // A freestanding module has no entropy source, so the host is one. The
    // sequence is a seeded xorshift32: reproducible, which is what a gate
    // needs, and never zero.
    io_random_u32() {
      seed ^= seed << 13;
      seed >>>= 0;
      seed ^= seed >>> 17;
      seed ^= seed << 5;
      seed >>>= 0;
      return seed === 0 ? 0x1 : seed;
    },
    // `IO.now`: a monotonic clock in milliseconds. A freestanding module has no
    // clock, so the host is one. The answer is an `i64` on the wire, which a JS
    // import must return as a BigInt; `performance.now()` is monotonic and
    // fractional, and flooring it is what the JS lane's `io_now` does.
    io_now_ms() {
      const now = globalThis.performance?.now;
      const ms = now === undefined ? Date.now() : now.call(performance);
      return BigInt(Math.floor(ms));
    },
    // `IO.args`: the program's arguments as `argv[0]\0argv[1]\0…`, written
    // into the module's own memory. `cap` is honoured, and the return is the
    // blob's TOTAL length, so a call with `cap` 0 reports the size and the
    // runtime allocates exactly once before asking again. `argv[0]` is the
    // module as invoked, which is the C lane's `io_argv[0]` and the JS lane's
    // `cli_args[0]`; anything after `--` follows it in order.
    io_args_blob(ptr, cap) {
      const room = cap >>> 0;
      const n = Math.min(argBlob.length, room);
      if (n > 0) new Uint8Array(memory.buffer, ptr >>> 0, n).set(
        argBlob.subarray(0, n));
      return argBlob.length;
    },
  },
};

let instance;
try {
  ({ instance } = await WebAssembly.instantiate(bytes, importObject));
} catch (e) {
  usage(`instantiate failed: ${e && e.message ? e.message : e}`);
}

memory = instance.exports.memory ?? null;
if (typeof instance.exports.main !== "function") {
  usage("the module exports no `main` function");
}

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

const stdout = out.join("");
process.stdout.write(stdout);
if (err.length > 0) {
  process.stderr.write(`run_zig_wasm: stderr lane: ${JSON.stringify(err.join(""))}\n`);
}
process.stderr.write(`run_zig_wasm: main() -> ${value}\n`);

if (!expectGiven) {
  process.exit(0);
}
if (stdout !== expect) {
  process.stderr.write("run_zig_wasm: MISMATCH\n");
  process.stderr.write(`  expected ${JSON.stringify(expect)}\n`);
  process.stderr.write(`  actual   ${JSON.stringify(stdout)}\n`);
  process.exit(1);
}
process.stderr.write("run_zig_wasm: OK\n");
process.exit(0);
