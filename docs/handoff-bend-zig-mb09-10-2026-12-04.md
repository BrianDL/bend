# Handoff — MB-09 + MB-10: show buffers get an owner, `dec_of` names its limit (2026-12-04)

Issue: #27. Audit entries: `docs/memory-bugs-2026-12-03.md`, **MB-09** and
**MB-10**. Branch: `agent/01a23ed1-d615-3c61-ce85-1751b7fdd40b`.

Only `bend2/zig/runtime.zig` changed (`comp.ts` did not need to change: the
emitted text already passes a buffer, `zig_buf()` / `zig_u32_buf_get()`).
`git diff --stat`: `bend2/zig/runtime.zig | 113 ++++++++++ 19 ------`.

## 1. MB-09 — two shows, one array

`F32.show` and `U32.show` each took a buffer, and the emitter handed them
`zig_buf()` / `zig_u32_buf_get()`, which returned `&zig_show_buf` and
`&zig_u32_buf` — two file-scope `var`s. Two shows of the same kind in one
expression therefore returned two slices of the SAME array: the second
overwrote the first, silently.

### The probe, before the fix

`/tmp/mb09/alias.bend` (Bend; the Zig lane has no `String.append`, so the two
shows are alive together as the two fields of one constructor expression and
the first field is what gets printed):

```bend
import Base

type TwoShows is Data:
  TS{a: String, b: String}

def geta(p: TwoShows) -> String:
  match p:
    case TS{a, b}:
      a

def main() -> IO(Unit):
  IO.print(geta(TS{U32.show(1111111), U32.show(2222222)}))
```

Emitted (HEAD), one line, two `zig_u32_buf_get()` calls:

```
bend_geta(zig_ctrn(51, &.{ zig_str(u32_show(zig_u32_buf_get(), …1111111)),
                            zig_str(u32_show(zig_u32_buf_get(), …2222222)) }))
```

| lane | before the fix | after the fix |
|---|---|---|
| Zig (`zig=`) | `2222222` | **`1111111`** |
| JS (`js=`) | `1111111` | `1111111` |

`zig=2222222 js=1111111` is the bug, made visible; `zig=1111111 js=1111111` is
the fix. (Run: `bun bend2/main.ts /tmp/mb09/alias.bend` for the JS lane;
`-o alias.zig`, `zig build-exe -target wasm32-freestanding -fno-entry
--export=main -OReleaseSmall`, `node tools/run_zig_wasm.mjs alias.wasm` for the
Zig lane.)

### The shape: a heap buffer per show, pinned, never released

```zig
fn show_buf(bytes: usize) []u8 {
    const cells = (bytes + @sizeOf(Term) - 1) / @sizeOf(Term);
    const b = arena().alloc_pinned(cells) catch {
        arena().fail(ERR_HEAP);
        return &.{};
    };
    return std.mem.sliceAsBytes(b);
}
pub fn zig_buf() []u8 { return show_buf(64); }           // F32.show
pub fn zig_u32_buf_get() []u8 { return show_buf(16); }   // U32.show
```

* **Allocate, never free.** A `show` result is a `Term.str` that can be stored
  and read long after the expression that produced it; `heap_release` is for
  spent constructors, not for this. The entry reset (`zig_entry` →
  `Heap.reset`, #24) is what reclaims it. A deliberate leak inside one call is
  safe; a slice pointing at reclaimed memory is not.
* **No `threadlocal`.** `wasm32-freestanding` has no TLS, and the two shows are
  on the same thread, so it would not fix the aliasing anyway.
* **Why `alloc_pinned` and not `alloc`.** `zig_region` in `comp.ts` wraps every
  def: mark on entry, and on the way out `array_release_to(zig_mark)` unless the
  escaping value reaches an Array. A `String` does not, so a def returning a
  `show` result releases its region — which rewinds `top` — and a plain heap
  block would be reclaimed under the returned slice. Pinned blocks grow **down**
  from the end of `cells` (`Heap.pin`), where `array_release_to` never reaches;
  `reset` is the only thing that reclaims them. `Heap.alloc` now reserves that
  tail (`top + n > cells.len - pin`), so the two frontiers cannot meet.
  `alloc_pinned` is new; `heap_release`, `zig_match` and the closure env are
  untouched.

The file-scope `var zig_show_buf` / `var zig_u32_buf` are gone.

## 2. MB-10 — `dec_of`'s fixed capacity, and `catch unreachable`

`dec_of` is `RuntimeError!Dec` now:

* `plain_buf: [400]u8` — `std.fmt.bufPrint(…) catch return error.NumberTooWide`
  (was `catch unreachable`, i.e. a panic on a formatting failure).
* `out.digits: [64]u8` — the write is checked: `if (nd >= out.digits.len) return
  error.NumberTooWide;` (was `out.digits[nd] = c`, unchecked). An f64 outside
  the f32 range spells more digits than 64: `5e-324`'s plain decimal is 300+
  characters.

The failure is **named**, not truncated and not a panic:

```zig
pub const ERR_NUM_WIDE: []const u8 =
    "bend: a number whose decimal spelling is wider than the runtime's digit buffer";
// RuntimeError: NumberTooWide, and err_text maps it to ERR_NUM_WIDE
```

`sig_digits_str` and `js_num_str` carry the error (`try dec_of(…)`);
`f32_show` — which is an expression in the emitted code and has no error
channel — catches it and latches `arena().fail(err_text(e))`, returning an
empty slice, which `run_loop` reports as the named fail-stop. An f32's plain
decimal never reaches 64 digits, so that arm is unreachable through
`F32.show`; it is named rather than a trap so it stays deliverable if it ever
is reached.

### The overflow probe

```zig
test "dec_of names a spelling wider than its digit buffer" {
    const d = try dec_of(1.5);
    try testing.expectEqualStrings("15", d.digits[0..d.len]);
    try testing.expectEqual(@as(i32, 1), d.n);
    try testing.expectError(error.NumberTooWide, dec_of(5e-324));
    try testing.expectError(error.NumberTooWide, dec_of(1e-300));
    try testing.expectEqualStrings(ERR_NUM_WIDE, err_text(error.NumberTooWide));
}
```

Before the fix the same call was `panic: index out of bounds: index 64, len 64`
in a Debug build (the audit's detection); now it is `error.NumberTooWide`,
whose text is `ERR_NUM_WIDE`.

## 3. Tests — `zig test bend2/zig/runtime.zig`: 27/27

24 before, plus:

* `two shows in one expression each get their own buffer` — the MB-09 probe as a
  runtime test, for both `f32_show(zig_buf(), …)` and
  `u32_show(zig_u32_buf_get(), …)`.
* `a show buffer survives the region release of the def that made it` — the
  `array_mark`/`array_release_to` hazard above, asserted directly.
* `dec_of names a spelling wider than its digit buffer` — MB-10.

## 4. Canaries

| bench | expected (C/JS lanes) | Zig lane, HEAD | Zig lane, this change |
|---|---|---|---|
| `queens` | `2063750025` | `2119232319` | `2119232319` |
| `mandelbrot` small (`rend!(2n,7n)`) | `887240761` | `3952768319` | `3952768319` |
| `mandelbrot` big (`rend!(18n,its())`) | `3101455856` | not finished in budget | not finished in budget |

**Both benches are already wrong in the Zig lane at this HEAD, and this change
does not move either of them by one digit.** Measured with `-OReleaseSmall`,
the same `zig build-exe` line, and a host that supplies `io_print`:

```
queens          HEAD runtime: "2119232319\n" main=0 top=0 live=0 peak=1 exh=0  95 s
queens          this change : "2119232319\n" main=0 top=0 live=0 peak=1 exh=0  ~95 s
mandelbrot small HEAD runtime: "3952768319\n"  (0.05 s)
mandelbrot small this change : "3952768319\n"  (0.05 s)
```

The heap is **not** exhausted (`exh=0`), so these are not allocation failures —
they are the stale/wrong `Term` class MB-02/MB-07 still own, and they were
present before this change (the `HEAD` column is the working-tree runtime
replaced by `git show HEAD:bend2/zig/runtime.zig` for the emission, then
restored; the diff afterwards was still the same 113/19 lines).

The canary this issue *can* hold is the lane that is correct: the emitted C and
JS are **byte-identical** to the baseline for all 34 files, so
`mandelbrot.c`/`.mjs` and `queens.c`/`.mjs` are unchanged and still produce
`3101455856` / `2063750025`; `diff /tmp/base_queens.mjs …` → `JS_OK`,
`diff /tmp/base_queens.c …` → `C_OK`.

Do not read `2119232319` / `3952768319` as regressions from MB-09/MB-10;
reproduce them on `HEAD`. The float path itself is unchanged digit for digit:
`f32_show matches RuntimeJs on captured values` (25 captured values) still
passes, and the buffer only changed owner, not contents.

## 5. Regression

* 34 files (`bench/runtime/*/main.bend` → `.c` and `.mjs`, 17 benches), against
  a baseline reproduced from `HEAD:bend2/comp.ts`:
  **`IDENTICAL=34 REGRESSION_FAIL=0`**. `comp.ts` is untouched, so this is
  expected, and it is checked rather than assumed.
* `queens` canary: `diff /tmp/base_queens.mjs …` → `JS_OK`;
  `diff /tmp/base_queens.c …` → `C_OK`.
* `zig test bend2/zig/runtime.zig` → **All 27 tests passed**.
* `gates/test.ts` — **skipped** (needs the 48-mini cluster). `gates/repo.ts` —
  **skipped** (needs `ttok`).
* `media/` and `paper/` are not in this workspace; their `git status` `D` lines
  are expected and were not staged.
* `zig build-exe` exits 0 while printing `error:`; every compile was judged by
  grepping. All scratch (probes, emitted `.zig`, `.wasm`, the HEAD-runtime
  baseline copies, and `zig`'s local cache dirs, which must not land in the
  tree) stayed in `/tmp/mb09`; no emitted file and no benchmark result was
  patched.

## 6. Mandelbrot

Measured: the **small** mandelbrot (`rend!(2n, 7n)`, the file's own small pin)
in the Zig lane prints `3952768319` both on `HEAD` and with this change, while
the JS lane prints `887240761`; the big run (`rend!(18n, its())`, ~30+ minutes
under node on this host) was still running when the rest of this work finished
and is **not measured to completion here**. Since the emitted C/JS files are
byte-identical to the baseline, the C/JS `3101455856` cannot have changed.
