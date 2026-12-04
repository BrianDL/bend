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
// Only the imports a module actually uses are declared in its import section,
// so the object below supplies all four and the unused ones are ignored.
//
// Usage:
//   node tools/run_zig_wasm.mjs <file.wasm> --expect <text>
//   node tools/run_zig_wasm.mjs <file.wasm> --expect-file <path>
//   node tools/run_zig_wasm.mjs <file.wasm>            # just run, print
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
for (let i = 1; i < args.length; i += 1) {
  const a = args[i];
  if (a === "--expect") {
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
