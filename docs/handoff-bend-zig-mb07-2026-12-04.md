# Handoff — MB-07: a closure's env is its own heap block (2026-12-04)

Issue: #26. Audit entry: `docs/memory-bugs-2026-12-03.md`, **MB-07**.
Files: `bend2/comp.ts` (`zig_lam`), `bend2/zig/runtime.zig` (`zig_clo_env`,
`NO_ENV`), this handoff. `zig_match`, `heap_release` and the constructor
release path are untouched (MB-02's region).

## 1. What was wrong

Every lambda site emitted one mutable static box at file scope:

```zig
const ZigEnv_0 = struct { f0: Term };
var zig_env_0: ZigEnv_0 = undefined;          // ONE box per SITE
const zig_clo_0 = Clo{ .f = zig_lam_0, .env = &zig_env_0 };
fn zig_mk_0(c0: Term) Term { zig_env_0.f0 = c0; return Term{ .clo = zig_clo_0 }; }
```

Two silent consequences:

1. two closures created at the same site share the box, so the second
   creation overwrites the first one's captures;
2. a zero-capture closure stored `undefined` in `Clo.env`.

## 2. The fix

The env is allocated from the heap the runtime already has, exactly the way
`zig_ctrn` allocates a constructor's fields. Nothing new was invented.

`bend2/zig/runtime.zig`:

```zig
var no_env_cell: Term = .{ .unit = {} };
pub const NO_ENV: *anyopaque = @ptrCast(&no_env_cell);

pub fn zig_clo_env(f: *const fn (*anyopaque, Term) anyerror!Step, flds: []const Term) Term {
    if (flds.len == 0) return .{ .clo = .{ .f = f, .env = NO_ENV } };
    const owned = arena().alloc(flds.len) catch return .{ .unit = {} };
    @memcpy(owned, flds);
    return .{ .clo = .{ .f = f, .env = @ptrCast(owned.ptr) } };
}
```

`bend2/comp.ts` — `zig_lam` now emits only the synthesised function, and the
creation point is one uniform call for every closure:

```zig
fn zig_lam_0(env: *anyopaque, x: Term) anyerror!Step {
    const e: [*]const Term = @ptrCast(@alignCast(env));   // the env IS a slice
    const zc0_0 = e[0];
    ...
}
...
zig_ctrn(52, &.{ zig_clo_env(zig_lam_0, &.{_k_0}), _acc_0 })
```

The `ZigEnv_N` struct, `var zig_env_N`, `const zig_clo_N` and `zig_mk_N` are
gone. Zero captures emit `zig_clo_env(zig_lam_0, &.{})`, i.e. `NO_ENV` — a
real, aligned, zero-filled `Term` the synthesised function ignores. It is a
documented null, never `undefined`.

**Why nothing is released eagerly.** A `Clo` is not a value a `match`
consumes: it can be stored, copied, passed and applied many times, so no point
the emitter can see is its last use. The block's lifetime is the entry;
`zig_entry`'s `reset` (#24) reclaims it. That is the arena shape — a
deliberate, documented leak within one call, which is safe. Emitting
`heap_release` for a closure env would turn that leak into a use-after-free.
(This is the opposite failure from MB-02, which is a release that happens too
early.)

## 3. The probe, before and after

One lambda site, executed twice, both closures kept, each applied to `0n`:

```bend
import Base

type Chain is Type:
  ChNil{}
  ChCons{f: Nat -> Nat, t: Chain}

def use(c: Chain, +x: Nat) -> Nat:
  match c:
    case ChNil{}:
      0n
    case ChCons{f, t}:
      Nat.add(f(x), use(t, x))

def build(+n: Nat, acc: Chain) -> Nat:
  match n:
    case 0n:
      use(acc, 0n)
    case 1n+p:
      k : Nat = n
      build(p, ChCons{x => Nat.add(x, k), acc})

law main:
  IO(Unit)

def main():
  do IO<Unit>:
    IO.print(U32.show(U32.from_nat(build(2n, ChNil{}))))
```

The accumulator is passed as an argument, so the closure site runs twice
inside one function body (a `$pc` loop) and both `ChCons` blocks stay live
until `use` walks them.

```
before (HEAD):  zig=2   js=3
after (this):   zig=3   js=3
```

`zig=2` is the bug in one number: both closures saw the *last* write (`k=1`),
so `1 + 1`. After the fix each closure has its own block (`k=2` and `k=1`), so
`2 + 1`.

Zero-capture closure, applied:

```bend
def main():
  f : Nat -> Nat = x => Nat.add(x, 1n)
  do IO<Unit>:
    IO.print(U32.show(U32.from_nat(f(41n))))
```

```
zig=42  js=42
```

and the emitted creation is `zig_clo_env(zig_lam_0, &.{})` — `NO_ENV`, no
`undefined` anywhere in the emitted closure.

## 4. The canary

`queens` uses closures. Both emitter lanes are byte-identical to the baseline
reproduced from `HEAD:bend2/comp.ts` (`JS_OK`, `C_OK` after every edit), and
the JS lane still answers **2063750025**.

The Zig lane answers `2119232319` — **before and after** this change. That
divergence is pre-existing (measured on a `git archive HEAD` copy in `/tmp`,
not in the tree) and is not MB-07. What matters here is that it did not move.

## 5. The counters, read not reasoned

On the probe, with `heap_top/live/peak/exh` appended to a `/tmp` copy:

```
stdout="3\n" top=0 live=0 peak=4 exh=0
```

`peak=4` = two `ChCons` blocks + two closure env blocks. `live=0`/`top=0`
after the entry is `zig_entry`'s reset reclaiming everything — the deliberate
leak is bounded by the call, as designed. No `heap_release` is emitted for an
env, so nothing can dangle.

## 6. Regression

- 34/34 benchmark files (17 × `.c` + `.mjs`) byte-identical to the baseline
  built from `HEAD:bend2/comp.ts` (`bench/runtime/_pin_/` is not a benchmark
  and was excluded).
- `zig test bend2/zig/runtime.zig` — **25/25** (was 24). The new test is
  `each closure creation gets its own env block (MB-07)`: two creations from
  one function pointer get distinct blocks and read their own captures, the
  zero-capture creation stores `NO_ENV` and applies to the right value, and
  `arena().reset()` is what returns `live` to zero.
- `zig fmt --check` clean on the emitted probe, the zero-capture probe and
  `queens.zig`, and on `runtime.zig`.
- `zig build-exe -target wasm32-freestanding -fno-entry --export=main` output
  grepped for `error:` (zig exits 0 when it prints one).

## 7. What I found on the way (not fixed here)

- **Capture detection is by Var index, and a `+` (Many) binder is duplicated
  into the lambda with a fresh index.** A probe that captured the duplicable
  `+n` directly emitted `_n_0` out of scope. The probe above captures a
  let-bound `k : Nat = n` instead, which has one index and captures correctly.
  This is a separate emitter bug, not MB-07.
- **The Array region release in a def wrapper reclaims a returned heap
  constructor.** `bend_*` wraps its body with `array_mark` /
  `array_release_to` unless the returned term contains an Array, so a
  recursive def that *returns* a field-bearing constructor (e.g. `build(n)`
  returning a `ChCons`) has the inner block reclaimed and the next allocation
  reuses it — infinite recursion. That is the MB-02/MB-04 class and is why the
  probe threads an accumulator instead of returning the chain. Out of scope
  here; do not paper over it.

## 8. Skipped / expected

- `bun gates/test.ts` needs a 48-mini cluster — **skipped**.
- `gates/repo.ts` needs `ttok`, not installed — **skipped**.
- `media/` and `paper/` are absent from this workspace; their `git status`
  deleted lines are expected and were never staged.
- No emitted `.zig` or benchmark result was patched by hand; every number
  above came from the emitter's own output.
- Zig build scratch (`b/ h/ o/ z/`) that `zig build-exe` drops in the CWD was
  removed; later runs used `--cache-dir /tmp/zc`.
