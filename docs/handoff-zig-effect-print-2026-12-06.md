# Handoff — the `IO.print` effect in Zig, compiled in (2026-12-06)

Issue: [#114](https://forge.tensorial.space/bend2zig/bend/issues/114)

One effect, end to end: `IO.print`. Before this, every Zig program needed a
hand-written `host.c`, because the emitter declared all four tier-1 effects
`extern "env"` and the *caller* had to supply them. `IO.print` is now compiled
**into** the module, exactly as `bend2/effs/print.c` is compiled into a C
program, so a program that only prints builds and runs with **no `host.c`**.

The other three tier-1 effects (`print_err`, `write`, `random_u32`) and the two
tier-2 ones (`now`, `args`) are untouched: their `extern "env"` declarations are
byte-for-byte what they were.

## What changed

| File | Change |
| --- | --- |
| `bend2/effs/print.zig` | **new** — the implementation, beside `print.c` and `print.js` |
| `bend2/comp.ts` | `zig_eff_prelude()` concatenates `effs/print.zig` instead of declaring `extern "env" fn io_print`; `zig_lib` emits a native `pub fn main` entry |
| `bend2/zig/runtime.zig` | comments only — `io_print` is no longer described as a host import |
| `docs/handoff-zig-effect-print-2026-12-06.md` | this file |

## What `print.c` does

```c
Term io_print_run(Env e, Term* f, IoWork* w) {
  uint64_t n = 0;
  char* text = io_cstr(e, f[0], &n);   // the String term -> UTF-8 bytes, malloc'd
  text[n] = '\n';                      // append one newline
  io_out(stdout, text, n + 1);         // fwrite to stdout
  free(text);
  return term_pak(CID(Unit), 0);       // IO(Unit): the continuation gets Unit
}

static void __attribute__((constructor)) io_print_use(void) {
  io_eff(CID(IO.print), io_print_run); // register the handler in the effect table
}
```

`print.js` is the same shape: `io_print(text)` writes `text + "\n"` through
`io_std(io_bytes(...))` and answers `{ $: CID(Unit) }`.

The **observable** contract, and the only thing a port must preserve, is: *the
bytes of the string followed by one `'\n'`, on stdout, and `Unit` as the
effect's answer.*

## What `print.zig` does

The Zig lane splits that contract differently, and that is the whole port:

* **The newline is already the prelude's job.** `io_print_term` (emitted by
  `zig_eff_prelude()`) calls `io_bytes(io_print, t, SNil, SCon)` and then
  `io_print(&io_nl, 1)`. So `io_print` is the `io_out` half of `print.c` and
  nothing else — same division the C lane has between `print.c` and `io_out`.
* **The signature is the one the runtime already asks for.** `io_bytes` takes
  `*const fn ([*]const u8, usize) callconv(.c) void`, so:

  ```zig
  fn io_print(ptr: [*]const u8, len: usize) callconv(.c) void
  ```

  No `Env`, no `Term`, no `IoWork`, no continuation: the emitter calls effects
  eagerly (`zig_call`), so there is no work item to hand back and no
  registration table to fill — `ZIG_EFF` in `comp.ts` *is* the table, and it
  already mapped `IO.print` to `io_print_term`. Nothing about that mapping
  changed.
* **No allocation.** `io_cstr` mallocs and `free`s because C needs a contiguous
  buffer with room for the newline. `io_bytes` walks the `SNil`/`SCon` chain
  and hands the sink a slice per Char, so the Zig side owns nothing and frees
  nothing.

### Two writers, one per target class

```zig
if (comptime builtin.os.tag == .freestanding) {
    const host_print = @extern(*const fn ([*]const u8, usize) callconv(.c) void,
        .{ .name = "io_print", .library_name = "env" });
    host_print(ptr, len);
    return;
}
std.Io.File.stdout().writeStreamingAll(std.Options.debug_io, ptr[0..len]) catch
    @panic("bend: a short write on a standard stream");
```

* **freestanding (wasm32):** there is no fd, no `std.fs`, no libc, so the host
  that instantiates the module is the writer. The import is declared *inside*
  the implementation with `@extern` — the same trick `runtime.zig`'s panic path
  uses for `env.io_print_err` — so the module still imports `env.io_print` with
  the same pointer/length shape and `tools/run_zig_wasm.mjs` needs no change.
* **native:** no `host.c`, no `extern "env"`, no `-lc`. `std.Io.File.stdout()`
  is fd 1 and `writeStreamingAll` loops over short writes;
  `std.Options.debug_io` is the statically initialised blocking `Io` that
  `std.debug` uses, so no `Io` instance has to be threaded through an emitted
  program that has nowhere to put one.

## What differs from `print.c`, and why

1. **No libc.** `print.c` writes through a `FILE*` with `fwrite`, so its output
   is *buffered* and only reaches the fd at flush/exit (that is what `io_sync`
   exists for). A `wasm32-freestanding` module has no libc and no `FILE`, and
   the native Zig build links no libc either. The Zig lane therefore writes the
   bytes straight to the fd, unbuffered: nothing to flush, and a program that
   traps still has all of its output.
2. **A failed write is a named fail-stop, not `SIGPIPE`.** `print.c`'s `io_out`
   calls `io_lost`, which re-raises `SIGPIPE` when `errno == EPIPE` and fails
   with `err_fail("a short write on a standard stream")` otherwise. Re-raising a
   signal needs the signal machinery this target does not have, so the Zig side
   `@panic`s with that same text; the runtime's panic handler writes it to the
   stderr lane before trapping (or lets `std.debug` print it natively), which is
   how every other Zig fail-stop names itself.
3. **No constructor / registry.** `print.c` registers its handler with
   `io_eff(CID(IO.print), ...)` from a `__attribute__((constructor))`. In the Zig
   lane the effect table is `ZIG_EFF` in `comp.ts`, already wired to
   `io_print_term`; the implementation only has to be *present* in the module.

## Emission

`zig_eff_prelude()` in `bend2/comp.ts` used to print:

```zig
extern "env" fn io_print(ptr: [*]const u8, len: usize) void;   // gone
extern "env" fn io_print_err(ptr: [*]const u8, len: usize) void;
extern "env" fn io_write(ptr: [*]const u8, len: usize) void;
extern "env" fn io_random_u32() u32;
```

It now reads `bend2/effs/print.zig` (`fs.readFileSync`, the way `zig_lib` reads
`zig/runtime.zig`) and emits it at that spot. `print.zig` is therefore a
*fragment*, not a module: it declares no `@import`s of its own, because it is
concatenated after `runtime.zig`, which already declares `std` and `builtin` —
exactly as `print.c` is concatenated after the C runtime and uses its `Term`,
`io_cstr` and `io_out` without including anything. (Consequence: `print.zig`
cannot be `zig test`ed on its own; it has no `test` blocks and is not a module.)

The prelude emits all four thunks unconditionally, and `bend_entry_body`'s
`else` arm always references `io_print_term`, so `io_print` was already
referenced by every emitted module — which is why every native build needed a
`host.c` even for a program that never printed. Emitting the implementation
unconditionally is therefore no change in reachability, and the wasm import set
is unchanged too.

`zig_lib` also now emits a native entry beside the existing wasm export:

```zig
comptime {
    @export(&bend_entry, .{ .name = "main" });   // the wasm host's entry
}

pub fn main() u8 {
    return @truncate(bend_entry());
}
```

`zig build-exe p.zig` has no `--export=main` and no `-fno-entry`, so
`std.start` looks for a `pub fn main` in the root module; without one the link
fails with `root source file struct 'p' has no member named 'main'` *after* the
effects resolve. Both entries call the same `bend_entry`, so both lanes print
the same value. `std.start` only accepts `void`/`u8`, so the `u32` exit code is
truncated to the byte an exit status carries — the same truncation the kernel
does to a C `main`'s `int`. A freestanding module has no start code, so the
declaration is unused there.

## Verify — with no `host.c` anywhere

Test chosen: `tests/run/array_atomic_add.bend`, whose only effect is `IO.print`
and whose `#|` line is `4294967295 0`.

```sh
cd ./workspace/bend2zig/bend
grep -l 'IO.print' tests/run/*.bend | head -5     # array_atomic_add.bend, ...
grep '^#|' tests/run/array_atomic_add.bend        # #|4294967295 0

bun bend2/main.ts tests/run/array_atomic_add.bend -o /tmp/zw/hw.zig
grep -c 'extern "env" fn io_print\b' /tmp/zw/hw.zig   # 0
grep -n 'fn io_print(ptr' /tmp/zw/hw.zig              # the implementation

cd /tmp/zw                                        # so the binary lands here
zig build-exe /tmp/zw/hw.zig --cache-dir /tmp/zc --global-cache-dir /tmp/zgc
# exit 0, no output: linked with NO host file, and no unresolved extern
/tmp/zw/hw
# 4294967295 0                                    <- the `#|` value, then the newline

zig test bend2/zig/runtime.zig                    # All 64 tests passed.
git status --porcelain | grep -E '^.. (z|o|h|b)/' || echo 'no cache junk'
# no cache junk
```

`zig build-exe` output, verbatim:

```
$ zig build-exe /tmp/zw/hw.zig --cache-dir /tmp/zc --global-cache-dir /tmp/zgc
$ echo $?
0
```

The wasm lane is unchanged and was checked too (the import is now declared by
`print.zig` rather than by the prelude):

```sh
zig build-exe /tmp/zw/hw.zig -target wasm32-freestanding -fno-entry \
  --export=main -OReleaseSmall -femit-bin=/tmp/zw/hw.wasm \
  --cache-dir /tmp/zcw --global-cache-dir /tmp/zgcw
node tools/run_zig_wasm.mjs /tmp/zw/hw.wasm --expect $'4294967295 0\n'
# run_zig_wasm: OK
```

And a program that uses another effect still declares it `extern` (it still
needs a host, as it should):

```sh
bun bend2/main.ts tests/io/print_non_scalar.bend -o /tmp/zw/pe.zig
grep -n 'extern "env" fn' /tmp/zw/pe.zig
# extern "env" fn io_print_err(...)
# extern "env" fn io_write(...)
# extern "env" fn io_random_u32(...)
```

## Follow-up this job cannot do

`gates/repo.ts` allow-lists effect sources with
`/^bend2\/effs\/[a-z0-9_]+\.(c|js)$/`, so the new `bend2/effs/print.zig` is
outside the repo-shape gate until that line learns `.zig`:

```ts
allow(/^bend2\/effs\/[a-z0-9_]+\.(c|js|zig)$/);
```

`gates/` is outside the paths this job may edit, so the one-line change is left
to the reviewer. Nothing else in `gates/` looks at the prelude text: the effect
rows in `gates/coverage.ts` are built from `ZIG_EFF` and the `fn` names in
`comp.ts`, both of which are unchanged.

## Next effects

The pattern is now one file per effect and one deleted `extern` line:

1. add `bend2/effs/<eff>.zig` with the runtime's existing signature,
2. drop that effect's `extern "env"` line from `zig_eff_prelude()` and
   `${}`-interpolate the file in its place.

`io_print_err` is the cheapest next one: it is `io_print` on fd 2
(`std.Io.File.stderr()`, `env.io_print_err` when freestanding).
