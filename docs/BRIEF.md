# BRIEF.md — the Zig backend, current state

One brief per area. Each is **current state only**: the later source date wins and a claim the code overturned is gone, not explained. Read the brief for an area, not the 46 handoffs behind it.

| brief | covers |
|---|---|
| [`docs/brief/compiler.md`](brief/compiler.md) | the term walker and emitter: `FL.tgt`, `zig_lib` and the seven emitter functions, `ZIG_EFF`, the tail-position Step rule, `string`/`u32`/`f32`/`Nat` |
| [`docs/brief/memory.md`](brief/memory.md) | `Term` layout, `HEAP_CELLS`, `heap_retain`/`release_term` and the `.clo` arm, the arena, the two `Array` shapes, the atomic set |
| [`docs/brief/gate.md`](brief/gate.md) | the gate of record and its pinned harness, the six buckets, the denominator rule, what a lane runs, the overlay fold simulation |

## The numbers that matter

```
PASS 122  WRONG 0  TRAP 0  REFUSED 4  NO_ORACLE 8
in_scope 126   score 122/122
```

Measured on `master @ 95871860` — upstream v2.0.41 with the Zig backend merged in — by `u/admin/zig_gate` at harness pin `81690155883f78833860c4306b3a8c2a564b0ac2`, in 78 s. `REFUSED` and `NO_ORACLE` are not in the denominator; `in_scope` is every test with a usable oracle.

Other fixed points: the corpus is `tests/run`; the runtime is `wasm32-freestanding` with a fixed heap of `1 << 19` cells; the emitter prints `bend2/zig/runtime.zig` into every output file, so one `.zig` is a complete module; the gate's per-test budget is 30 s and only `gates/repo.ts` runs in CI.

## What is open

Four named refusals (`harness_cache_*`: a `main` that takes arguments), eight tests with no usable oracle, no native test lane, six upstream tests outside the corpus, and no pinned `zig` version. File, socket, process and thread effects have no implementation for either target class.

