# {{PROJECT_NAME}}

A ZMP project, scaffolded by `zmp init`. This is the "Counter" starter
domain — small on purpose, so there's the least possible amount to read
before you replace it with your own.

```
core/
  api.zig          your public API — the file `zmp bindings` reflects on
  counter.zig      plain Zig logic, no FFI awareness (rename this)
  wire.zig         the C ABI's wire types (extend when api.zig grows)
  lib.zig          the C ABI implementation
  counter_abi.h    the C header every platform binding is built on
vendor/zmp/        a vendored copy of the ZMP runtime + zmp-std, taken at
                   scaffold time — see build.zig's top comment
build.zig
```

## Get started

```
zig build test       # run counter.zig's + the runtime's unit tests
zig build            # build the native static library
zig build bindings   # regenerate zmp.abi.json from core/api.zig
```

## Extending this

1. Rename the domain: `counter.zig` → your logic, `Counter` → your type,
   in `api.zig`, `lib.zig`, and `counter_abi.h` together — see how
   examples/ledger/{api,ledger,lib}.zig do it in the ZMP repo for a
   fuller example with records, lists, async methods, and callbacks.
2. Once `api.zig` is stable, point one of ZMP's generators at your
   `zmp.abi.json` (`tools/gen-ts`, `tools/gen-swift`, `tools/gen-kotlin`
   in the ZMP repo) to produce a real platform binding instead of
   hand-writing one.
3. Add a wasm32-freestanding build target and a cross-compile matrix the
   way the ZMP repo's own `build.zig` does, once you're ready to ship to
   more than one platform.
