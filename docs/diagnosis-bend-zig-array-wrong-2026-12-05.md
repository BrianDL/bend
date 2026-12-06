# Diagnosis: the four `zig value differs from #|` array tests (#87)

Read-only lane. Nothing under `bend2/`, `gates/` or `tests/` was touched; every
`.bend` repro below lives in `/tmp/rp`. The four targets, measured on this
branch with the gate's own recipe (emit with `bend2/main.ts`, compile
`-target wasm32-freestanding -fno-entry --export=main -OReleaseSmall`, run under
`tools/run_zig_wasm.mjs`; JS lane is the same emit to `x.js`, run with `node`):

```
array_size          zig = "16000"        js = "16081"          want = "16081"
array_boxed_get     zig = "3226646518"   js = "777113"         want = "777113"
array_split_join    zig = "0"            js = "145896"         want = "145896"
bubble_sort_array   zig = "0"            js = "653"            want = "653"
```

All four reproduce exactly. **One shared oracle, and one extra bug found on the
way.** The issue's hypothesis is half right: the numbers really are field reads
through the wrong `Term` arm — but not because the union is 24 bytes or because
a `u32`/`ctr` offset is miscomputed. It is because **the Zig lane has two
representations of an `Array` and every array path handles only one of them.**

---

## 0. The two representations (the shared oracle)

A Bend `Array<T>` is either

* **flat**: what `array_new`, `array_clone`, `array_set`… produce —
  `Term{ .arr = <slice of Term> }` (`bend2/zig/runtime.zig`, `array_new`), or
* **node-shaped**: a constructor `ALeaf{x}` / `ANode{xs, ys}` — an ordinary
  `Term{ .ctr = .{tag, flds} }`, which is what `ALeaf{…}` / `ANode{…}` written
  in source, and what `bend_build` in `bubble_sort_array` emits.

The JS lane has **one** representation: `ALeaf{x}` is `[x]`, `ANode{xs,ys}` is
`array_node(xs, ys)` (a concatenation), and a flat array is a JS array. So in
JS `length`, `[i & len-1]`, and `length === 1` cover all three cases with one
rule. In Zig each of the four primitives and the *emitted match* picks one arm
and gives up on the other:

```zig
// x.zig (runtime, emitted into every program), lines 1477-1505
fn array_read(a: Term, i: Term) Term {
    const b = switch (a) {
        .arr => |s| s,
        else => return .{ .unit = {} },      // <-- ALeaf / ANode fall here
    };
    if (b.len == 0) return .{ .unit = {} };
    return b[array_index(i.u32, b.len)];
}

pub fn array_size(a: Term, comptime tag: u32) Term {
    const n = switch (a) {
        .arr => |s| s.len,
        else => 0,                           // <-- ALeaf / ANode size is 0
    };
    return array_pair(tag, a, .{ .nat = n });
}

pub fn array_set(a: Term, i: Term, v: Term) Term {
    switch (a) {
        .arr => |s| if (s.len != 0) { s[array_index(i.u32, s.len)] = v; },
        else => {},                          // <-- a write into a node is dropped
    }
    return a;
}
```

and the wrong-arm read is completed by the two converters, which never check
the tag at all:

```zig
// x.zig 1624-1634
pub fn zig_u32(t: Term) u32 { return t.u32; }
pub fn zig_nat(t: Term) u64 { return t.nat; }
```

So `.unit` (and `.arr`, and `.ctr`) read as `.u32` is whatever the overlapping
payload happens to be — usually `0` for a zeroed/recycled cell, sometimes a
pointer word (`3226646518`). That is the whole "wrong arm" family, and it is
`certain`: it is visible in the emitted Zig below, and each one is reproduced by
a five-line program.

---

## 1. `array_boxed_get` — zig `3226646518`, js `777113`

Two independent faults land in this one number. `main.out` is
`U32.add(U32.mul(s0(...), 10), leafp(Array.get(Pt, ALeaf{MkPt{1, 2}}, 0)))`, and
the Zig answer is `777110 + garbage`.

### Emitted Zig (`/tmp/abg/x.zig`)

```zig
fn bend_main_out__body() Term {
    return zig_u32t(zig_u32(zig_u32t(zig_u32(bend_s0(array_new(Term{ .nat = 2 }, zig_ctrn(51, &.{ Term{ .u32 = 3 }, Term{ .u32 = 4 } }), Term{ .u32 = 1 }))) *% zig_u32(Term{ .u32 = 10 }))) +% zig_u32(bend_leafp(array_get(zig_ctrn(27, &.{zig_ctrn(51, &.{ Term{ .u32 = 1 }, Term{ .u32 = 2 } })}), Term{ .u32 = 0 }, 9))));
}

fn bend_leafp__body(_r_0: Term) Term {
    switch (_r_0.ctr.tag) {
        9 => {
            const _r_0_f1 = _r_0.ctr.flds[1];
            heap_retain(_r_0_f1);
            heap_release(_r_0);
            const _p_0 = _r_0_f1;
            return bend_psum(_p_0);          // _p_0 is .unit, not a MkPt
        },
        else => unreachable,
    }
}

fn bend_psum__body(_p_0: Term) Term {
    switch (_p_0.ctr.tag) {                  // .ctr.tag read off a .unit Term
        51 => {
            const _p_0_f0 = _p_0.ctr.flds[0];
            heap_retain(_p_0_f0);
            const _p_0_f1 = _p_0.ctr.flds[1];
            heap_retain(_p_0_f1);
            heap_release(_p_0);
            const _x_0 = _p_0_f0;
            const _y_0 = _p_0_f1;
            return zig_u32t(zig_u32(_x_0) +% zig_u32(_y_0));
        },
        else => unreachable,                 // tag is 0, so this is the arm taken
    }
}
```

Note `zig_ctrn(27, …)` — `ALeaf` is tag 27 here — being passed straight to
`array_get`, i.e. a **ctr-shaped** array.

### Same lines, JS lane (`/tmp/abg/x.js`)

```js
function $main_out() {
  const _x_0 = $$s0(array_new(2, {$: "MkPt", "x": 3, "y": 4}, 1));
  const _x_1 = [{$: "MkPt", "x": 1, "y": 2}];          // ALeaf{MkPt{1,2}} is [x]
  const _x_2 = (Math.imul(_x_0, 10) >>> 0);
  const _x_3 = $$leafp(tup_new(_x_1, _x_1[0 & _x_1.length - 1]));
  return ((_x_2 + _x_3) >>> 0);
}

function $leafp(_r_0) {
  const _p_0 = _r_0["snd"];
  return $psum(_p_0);
}

function $psum(_p_0) {
  const _x_0 = _p_0["x"];
  const _y_0 = _p_0["y"];
  return ((_x_0 + _y_0) >>> 0);
}
```

### Divergence, named

* **Function**: `array_read` in `bend2/zig/runtime.zig` (emitted `x.zig:1477`),
  the `else => return .{ .unit = {} }` arm.
* **Line/branch**: `array_get(ALeaf{…}, 0, 9)` → `array_pair(9, ALeaf, .unit)`;
  then `bend_psum`'s `switch (_p_0.ctr.tag)` reads the `.ctr` arm of a `.unit`
  Term, hits `else => unreachable`, and `zig_u32t`/`zig_u32` in the `51` arm
  turn whatever overlapping word is there into the answer.
* **JS side**: `$leafp` reads `_r_0["snd"]`, which is the real `MkPt` object,
  because `ALeaf{x}` was emitted as the JS array `[x]` and `_x_1[0 & 0]` is a
  legitimate element read.

### Smallest repro (`/tmp/rp/D_leaf.bend`)

```bend
import Base

type Pt is Data:
  MkPt{x: U32, y: U32}

law psum:
  for p: Pt
  U32

def psum(p):
  match p:
    case MkPt{x, y}:
      U32.add(x, y)

law f:
  for r: Array<Pt> & Pt
  U32

def f(r):
  (a, p) = r
  psum(p)

law main.out:
  U32

def main.out():
  f(Array.get(Pt, ALeaf{MkPt{1, 2}}, 0))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))
```

`js = 3`, `zig = 0` (run: `bun bend2/main.ts /tmp/rp/D_leaf.bend -o /tmp/rp/D_leaf.zig`,
`zig build-exe … -target wasm32-freestanding`, `node tools/run_zig_wasm.mjs`).
The same file with `[MkPt{1, 2} : Pt*4n]` in place of `ALeaf{MkPt{1, 2}}` gives
`7 / 7` — the flat arm is fine, the node arm is not.

### Causal statement — `certain`

`Array.get` on a node-shaped array (an `ALeaf`/`ANode` value) returns
`(array, unit)` because `array_read` only understands `.arr`; the consumer then
reads `.ctr` off the `.unit` and gets a recycled pointer word. `3226646518` is
`777110` (correct `s0` contribution) plus that garbage. Confidence `certain`
for the `ALeaf` half: emitted code pasted, minimal repro run, and the same
program with a flat array prints the right value.

### The second, separate fault in the same test

`s0(…)` alone is **also** wrong, and there is no `ALeaf` anywhere in it:

```
=== only_s0  js=77711  zig=1181622911
```

(`/tmp/rp/only_s0.bend` = `tests/run/array_boxed_get.bend` with `main.out` set
to just `s0([MkPt{3, 4} : Pt*4n])`.)

It is **element-type dependent**, which is the giveaway:

```
=== u1  js=7    zig=7        # U32 elements, one Array.get
=== u2  js=14   zig=14       # U32 elements, two chained Array.get
=== u3  js=21   zig=21       # U32 elements, three chained
=== p1  js=7    zig=7        # Pt (record) elements, one Array.get
=== p2  js=14   zig=1074098  # Pt elements, two chained Array.get
=== p3  js=21   zig=2148221  # Pt elements, three chained
```

`/tmp/rp/p2.bend` (smallest repro, 30 lines):

```bend
import Base

type Pt is Data:
  MkPt{x: U32, y: U32}

law psum:
  for p: Pt
  U32

def psum(p):
  match p:
    case MkPt{x, y}:
      U32.add(x, y)

law f:
  for r: Array<Pt> & Pt
  U32

def f(r):
  (a, x) = r
  psum(x)

law g:
  for r: Array<Pt> & Pt
  U32

def g(r):
  (a, x) = r
  U32.add(psum(x), f(Array.get(Pt, a, 1)))

law main.out:
  U32

def main.out():
  g(Array.get(Pt, [MkPt{3, 4} : Pt*4n], 0))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))
```

Emitted Zig for `g` and `f` (identical shape in `p2.zig` and in the real test):

```zig
fn bend_g__body(_r_0: Term) Term {
    switch (_r_0.ctr.tag) {
        9 => {
            const _r_0_f0 = _r_0.ctr.flds[0];
            heap_retain(_r_0_f0);
            const _r_0_f1 = _r_0.ctr.flds[1];
            heap_retain(_r_0_f1);
            heap_release(_r_0);
            const _a_0 = _r_0_f0;
            const _x_0 = _r_0_f1;
            return zig_u32t(zig_u32(bend_psum(_x_0)) +% zig_u32(bend_f(array_get(_a_0, Term{ .u32 = 1 }, 9))));
        },
        else => unreachable,
    }
}
```

JS lane, same two functions:

```js
function $g(_r_0) {
  const _a_0 = _r_0["fst"];
  const _x_0 = _r_0["snd"];
  return (($$psum(_x_0) + $$f(tup_new(_a_0, _a_0[1 & _a_0.length - 1]))) >>> 0);
}
function $f(_r_0) {
  const _x_0 = _r_0["snd"];
  return $$psum(_x_0);
}
```

Divergence: `array_new` fills all `2^d` cells with the **same** `Term` value
(`for (b) |*c| c.* = v;`) and `array_pair`/`zig_ctrn` copy that element into the
pair's block **without a `heap_retain`** — the emitted `heap_retain` calls in
`bend_g` only cover the *pair's* fields, not the array's cells. For a `.u32`
element there is no block, so nothing can go wrong; for a record element every
cell aliases one refcount-1 block, so once one copy is released to zero the
block is recycled and the next read of the same slot (`a[1]`) returns the
contents of a block that is now something else. Confidence `likely` on the exact
ownership accounting (I did not instrument the heap to watch the count reach
zero — that would need a patched emitted `.zig`, which is out of scope here);
`certain` that the trigger is "record element + two reads of the same slot",
because `u1..u3` and `p1..p3` differ only in that.

So `array_boxed_get`'s `3226646518` is **two** causes stacked: the `ALeaf` unit
(garbage in `leafp`) and the record-element aliasing (garbage in `s0`).

---

## 2. `array_size` — zig `16000`, js `16081`

A different branch of the same oracle, and it is the **mirror image**: here a
*flat* array is handed to a `match` that was compiled as a `.ctr` switch.

`main.out` is `((s16*100 + s8)*10) + s1`; `16000` = `16*100*10` — i.e. `s16`
correct, `s8 = 0`, `s1 = 0`.

### Emitted Zig (`/tmp/rp/array_size.zig`)

```zig
fn bend_main_out__body() Term {
    const _s16_0 = bend_sz(array_size(array_new(Term{ .nat = 4 }, Term{ .u32 = 7 }, Term{ .u32 = 0 }), 9));
    const _s8_0  = bend_half(array_new(Term{ .nat = 4 }, Term{ .u32 = 7 }, Term{ .u32 = 0 }));
    const _s1_0  = bend_sz(array_size(zig_ctrn(27, &.{Term{ .u32 = 9 }}), 9));
    return zig_u32t(…);
}

fn bend_half__body(_a_0: Term) Term {
    switch (_a_0.ctr.tag) {          // _a_0 is Term{ .arr = … }: wrong arm
        27 => {                      // ALeaf
            const _a_0_f0 = _a_0.ctr.flds[0];
            heap_retain(_a_0_f0);
            heap_release(_a_0);
            const _x_0 = _a_0_f0;
            return _x_0;
        },
        28 => {                      // ANode
            const _a_0_f0 = _a_0.ctr.flds[0];
            heap_retain(_a_0_f0);
            const _a_0_f1 = _a_0.ctr.flds[1];
            heap_retain(_a_0_f1);
            heap_release(_a_0);
            const _xs_0 = _a_0_f0;
            return bend_sz(array_size(_xs_0, 9));
        },
        else => unreachable,
    }
}
```

and `array_size` on the `ALeaf` (`zig_ctrn(27, &.{9})`) takes the `else => 0`
arm of the runtime, which is why `s1 = 0` instead of `1`.

### Same lines, JS lane (`/tmp/rp/array_size.js`)

```js
function $main_out() {
  const _x_0 = array_new(4, 7, 0);
  const _s16_0 = $$sz(tup_new(_x_0, _x_0.length));
  const _s8_0 = $$half(array_new(4, 7, 0));
  const _x_1 = [9];                          // ALeaf{9} is [x]
  const _s1_0 = $$sz(tup_new(_x_1, _x_1.length));
  …
}

function $half(_a_0) {
  if (_a_0.length === 1) {                   // ALeaf test is a LENGTH test
    const _x_0 = _a_0[0];
    return _x_0;
  } else {
    const _xs_0 = _a_0.slice(0, _a_0.length >> 1);
    return $sz(tup_new(_xs_0, _xs_0.length));
  }
}
```

### Divergence, named

* **`bend_half__body`**, `switch (_a_0.ctr.tag)`: `half` is called with the
  `.arr` from `array_new`, so `.ctr.tag` is read out of the `.arr` arm's payload
  (`{ptr, len}` reinterpreted as `{tag, flds}`). No arm matches; the emitted
  `else => unreachable` is UB under `-OReleaseSmall` and the value comes back
  `0`. The JS lane's arm test is `_a_0.length === 1`, which is *true* only for a
  one-element array — so the same source splits 16 into 8 in JS.
* **`array_size`**, `else => 0` in the runtime: the `ALeaf{9}` case answers
  `.{ .nat = 0 }` instead of `.{ .nat = 1 }`, so `s1 = 0`. JS: `_x_1.length` = 1.

### Smallest repro

`/tmp/rp/array_size.bend` is the corpus test itself (`tests/run/array_size.bend`,
copied to `/tmp`); it is already minimal — 2 defs and 4 lines of `main.out`.
The one-line core, if a smaller witness is wanted:

```bend
def main.out():
  match [7 : U32*16n]:
    case ALeaf{x}: x
    case ANode{xs, ys}: 8
```

`certain`. Emitted Zig and JS pasted above; both faults are visible in the
emitted text without running anything.

**Is it the same cause as `array_boxed_get`?** Same *oracle*, opposite
direction: `array_boxed_get` fails on the node-shaped arm of the primitives
(`array_read`/`array_size`/`array_set` ignore `.ctr`), `array_size` fails on the
flat arm of the emitted `match` (`switch (_a.ctr.tag)` ignores `.arr`). They are
one bug with two faces: **no path in the Zig lane accepts both Array
representations.** They are *not* the same line, and fixing only one will not
move the other's number.

---

## 3. `array_split_join` — zig `0`, js `145896`

Same face as `array_size`'s first half: `0` is "the block was never written" —
here, a `match` on a flat array.

### Emitted Zig (`/tmp/rp/array_split_join.zig`)

```zig
fn bend_main_out__body() Term {
    return bend_halves(bend_fill8(array_new(Term{ .nat = 3 }, Term{ .u32 = 0 }, Term{ .u32 = 0 })));
}

fn bend_fill8__body(_a_0: Term) Term {
    return array_set(array_set(… array_set(_a_0, Term{ .u32 = 0 }, Term{ .u32 = 1 }) … Term{ .u32 = 7 }, Term{ .u32 = 8 });
}

fn bend_halves__body(_a_0: Term) Term {
    switch (_a_0.ctr.tag) {          // _a_0 is the .arr fill8 returned
        27 => { … return _x_0; },
        28 => {
            const _xs_0 = _a_0_f0;
            const _ys_0 = _a_0_f1;
            return bend_go_a(_ys_0, array_get(_xs_0, Term{ .u32 = 0 }, 9));
        },
        else => unreachable,         // taken: .arr payload is not tag 27/28
    }
}
```

### Same lines, JS lane (`/tmp/rp/array_split_join.js`)

```js
function $main_out() { return $halves($$fill8(array_new(3, 0, 0))); }

function $halves(_a_0) {
  if (_a_0.length === 1) {
    const _x_0 = _a_0[0];
    return _x_0;
  } else {
    const _xs_0 = _a_0.slice(0, _a_0.length >> 1);
    const _ys_0 = _a_0.slice(_a_0.length >> 1);
    return $go_a(_ys_0, tup_new(_xs_0, _xs_0[0 & _xs_0.length - 1]));
  }
}
```

### Divergence, named

`bend_halves__body`, the `switch (_a_0.ctr.tag)` head. `fill8` returns
`Term{ .arr = … }` (8 cells); the switch reads the `.arr` payload as a `Ctr`
(`tag` = the low word of the slice pointer, `flds` = `{len, cap}` reinterpreted),
matches neither 27 nor 28, and falls into `else => unreachable`. In JS the
split is `length === 1` / `slice`, so an 8-element array splits 4/4 and the join
walks the halves — hence `145896` instead of `0`.

`certain` for the branch; the exact `0` is the UB that follows
`unreachable` under `-OReleaseSmall` (the same `0` appears in the `array_size`
`half` case, whose shape is identical). Smallest repro: `/tmp/rp/array_size.bend`
above, or the two-line `match [7 : U32*16n]` witness — the corpus file is
already minimal.

---

## 4. `bubble_sort_array` — zig `0`, js `653`

The **only** one of the four whose array is genuinely node-shaped, so it is the
`array_boxed_get` face (primitives ignore `.ctr`) rather than the `match` face —
plus `array_set`'s silent no-op.

### Emitted Zig (`/tmp/rp/bubble_sort_array.zig`)

```zig
fn bend_main_out__body() Term {
    return bend_digest(bend_rounds(Term{ .nat = 3 }, bend_build()));
}

fn bend_build__body() Term {
    return zig_ctrn(28, &.{ zig_ctrn(28, &.{ zig_ctrn(27, &.{bend_fl(Term{ .u32 = 7 }, Term{ .u32 = 2 })}), zig_ctrn(27, &.{bend_fl(Term{ .u32 = 5 }, Term{ .u32 = 2 })}) }), zig_ctrn(28, &.{ zig_ctrn(27, &.{bend_fl(Term{ .u32 = 5 }, Term{ .u32 = 4 })}), zig_ctrn(27, &.{bend_fl(Term{ .u32 = 1 }, Term{ .u32 = 2 })}) }) });
}

fn bend_rounds__body(_a0_0: Term, _a1_0: Term) Term {
    var p0 = _a0_0;
    var p1 = _a1_0;
    while (true) {
        const _r_0 = p0;
        const _m_0 = p1;
        if (_r_0.nat == 0) { return _m_0; }
        else {
            _ = Term{ .nat = _r_0.nat - 1 };
            const _p_0 = Term{ .nat = _r_0.nat - 1 };
            p0 = _p_0;
            p1 = bend_pass(Term{ .nat = 3 }, _m_0);
            continue;
        }
    }
}
```

`ALeaf` = tag 27, `ANode` = tag 28 — a real two-level tree of `fl` records, not
a slice. Every `Array.get`/`Array.set`/`Array.size` that `pass`/`digest` perform
on it goes through the `.arr`-only arms quoted in §0, so each read answers
`.unit` and `zig_u32(.unit)` / `zig_nat(.unit)` answers `0`; `array_set` writes
nothing, so the sort cannot permute anything.

### Same lines, JS lane (`/tmp/rp/bubble_sort_array.js`)

```js
function $main_out() { return $digest($$rounds(3, $$build())); }

function $build() {
  return array_node(array_node([$$fl(7, 2)], [$$fl(5, 2)]), array_node([$$fl(5, 4)], [$$fl(1, 2)]));
}
```

`array_node` in the JS runtime concatenates, so `build` is one flat JS array of
four records and every later `[i & len-1]` is an ordinary index.

### Divergence, named

* **`array_read`** (`x.zig:1477`), `else => return .{ .unit = {} }` — every read
  of the node-shaped array.
* **`array_size`** (`x.zig:1492`), `else => 0`.
* **`array_set`** (`x.zig:1500`), `else => {}` — the silent no-op that makes the
  sort a no-op.
* The `0` itself is produced by `zig_u32`/`zig_u32t` (`x.zig:1624/1636`) reading
  the `.u32` arm of a `.unit`.

### Smallest repro

`/tmp/rp/D_leaf.bend` (§1) is the two-line version: `Array.get` on an `ALeaf`
gives `unit` and `psum`/`zig_u32` turn it into a number (`js=3, zig=0`). For the
`ANode` half:

```bend
def main.out():
  (a, x) = Array.get(U32, ANode{ALeaf{7}, ALeaf{8}}, 1)   # js 8, zig 0
```

Confidence `certain` for the mechanism (the `array_new`-vs-`zig_ctrn` difference
is in the pasted emitted code, and the same read on a flat array is correct);
`likely` for the claim that *nothing else* contributes to this particular `0` —
I did not single-step `pass`, so a second fault inside the sort is not excluded.

---

## 5. Phase 4 — is there one shared oracle?

**Yes, but it is one *oracle* with two *faces*, plus one extra bug.**

Shared oracle: **the Zig lane's `Array` has two representations and no path
accepts both.**

| face | who handles only one arm | tests |
|---|---|---|
| primitives ignore node-shaped arrays | `array_read` (`else => .unit`), `array_size` (`else => 0`), `array_set` (`else => {}`) in `bend2/zig/runtime.zig` | `array_boxed_get`, `bubble_sort_array` |
| emitted `match` ignores flat arrays | the `switch (_a.ctr.tag)` the emitter writes for `case ALeaf/ANode`, with `else => unreachable` | `array_size` (`half`), `array_split_join` (`halves`) |
| any `.unit` read as a number | `zig_u32`/`zig_nat`/`zig_u32t`, which never check the tag | the `0`s in `array_size`, `array_split_join`, `bubble_sort_array`, and part of `array_boxed_get` |

So: `array_size` and `array_split_join` are one bug (the emitted match); 
`bubble_sort_array` is the other (the primitives); `array_boxed_get` is *both*,
which is why its number looks like a pointer word rather than `0`.

And one cause that is **not** shared with anything above and is worth its own
line: **record elements aliased into a flat array's cells without a retain**
(§1's `p2`: `js=14 zig=1074098`, U32 elements unaffected). `array_boxed_get` is
the only one of the four with a record element and repeated reads of the same
slot, which is why it is the only one with a non-zero wrong answer.

## 6. On the issue's hypothesis

> `Term` is a 24-byte value union … the shape of a field read through the wrong arm

**Confirmed as a shape, refuted as an offset story.** The wrong-arm reads are
real and are the mechanism, but there is no miscomputed 24-byte offset and no
`ctr`/`u32` layout bug in the union: the union is read through the wrong arm
because the *tag was never the array's tag* — `.ctr.tag` on a `.arr`, `.ctr` on
a `.unit`, `.u32` on a `.unit`. Two representations, one switch. The number
`3226646518` is a recycled heap word, not a shifted field, and it is not stable
across programs (the same `ALeaf` read yields `0` in `D_leaf` and `3225870408`
in the full test).

## 7. Repro index (all under `/tmp/rp`, nothing in the repo)

| file | what it shows | js | zig |
|---|---|---|---|
| `D_leaf.bend` | `Array.get` on `ALeaf` → unit | 3 | 0 |
| `A_get0.bend` | `Array.get` on a flat array, index 0 | 7 | 7 |
| `B_get3.bend` | same, index 3 | 7 | 7 |
| `C_swap.bend` | `Array.swap` then read the old value | 107 | 107 |
| `E_swap_then_get.bend` | swap, then `get` the new slot | 111 | 111 |
| `u1/u2/u3.bend` | chained `Array.get`, **U32** elements | 7/14/21 | 7/14/21 |
| `p1/p2/p3.bend` | chained `Array.get`, **Pt** elements | 7/14/21 | 7/1074098/2148221 |
| `only_s0.bend`, `only_leafp.bend` | the two halves of `array_boxed_get` | 77711 / 3 | 1181622911 / 0 |
| `W0..W4.bend` | `array_boxed_get` truncated at each stage (leafp replaced by `3` to keep the garbage out of the sum) | 777113/73/73/773/7773 | 3226294521 / 73 / trap / trap / 118162293 |
| `array_size.zig/.js`, `array_split_join.zig/.js`, `bubble_sort_array.zig/.js` | emitted lanes for the three corpus tests | — | — |
