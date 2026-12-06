# bend2/zig — the Zig target's entry contract

A host links ONE object: the Bend runtime (`runtime.zig`) plus the generated
module. The generated module exports exactly one entry symbol, `bend_main`.

Its signature is fixed by `contract.zig`:

    arity 0:   export fn bend_main() callconv(.c) c_int
    arity > 0: export fn bend_main(argc: c_int, argv: [*]const [*]const u8, lens: [*]const usize) callconv(.c) c_int

`ENTRY`, `ARITY`, `ARGV_ENCODING` and `RESULT` are emitted as `pub const`s, so a
host reads the contract out of the module instead of guessing it.

## argv encoding

`utf8-bytes-len-prefixed` when arity > 0, `none` when arity is 0. Each word is
UTF-8 bytes, NOT NUL-terminated, with its byte length supplied next to the
pointer. Length 0 is an empty word; a 0x00 byte inside a word is data, not an
end. Decode only through `argv.zig` (`word`, `count`, `decode`).

## Build

    # native object
    zig build-obj bend2/zig/runtime.zig -O ReleaseFast -femit-bin=bend-runtime.o
    # wasm module (wasm32-freestanding)
    zig build-lib bend2/zig/runtime.zig -target wasm32-freestanding -O ReleaseFast \
        -femit-bin=bend-runtime.wasm

Check the contract: `zig test bend2/zig/argv.zig`.
