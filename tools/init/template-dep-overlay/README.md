# {{PROJECT_NAME}}

A ZMP project, scaffolded by `zmp init --dep`. This is the "Counter"
starter domain — small on purpose, so there's the least possible amount
to read before you replace it with your own. Unlike the default
`zmp init` (which vendors a frozen copy of the ZMP runtime), this
project depends on ZMP as a real `build.zig.zon` package dependency —
see `build.zig.zon`'s own comment on what that currently means (a local
`path` dependency, not yet a versioned registry/URL one).

```
core/
  api.zig          your public API — the file `zmp bindings` reflects on
  counter.zig      plain Zig logic, no FFI awareness (rename this)
  wire.zig         the C ABI's wire types (extend when api.zig grows)
  lib.zig          the C ABI implementation
  counter_abi.h    the C header every platform binding is built on
build.zig            depends on ZMP via b.dependency("zmp", ...) — no vendor/ directory
build.zig.zon        declares the ZMP dependency as a path to the checkout `zmp init --dep` ran from
```

## Get started

```
zig build test       # run counter.zig's + the ZMP dependency's own unit tests
zig build            # build the native static library
zig build bindings   # regenerate zmp.abi.json from core/api.zig
```

## A real limitation of this mode, stated plainly

The `zmp` dependency in `build.zig.zon` is a `path`, computed relative to
this project's location at scaffold time — it points at the ZMP
checkout `zmp init --dep` was run from. Moving either this project or
that checkout breaks the path, the same way any local `path` dependency
in the Zig package manager does. That's real, not a bug: ZMP doesn't yet
publish versioned releases at a URL a `hash` could pin against (see the
main ZMP repo's README, Phase 2 of its roadmap) — once it does, replace
the `.path` entry with `.url`+`.hash` via `zig fetch --save <url>`, no
other changes needed here.

## Extending this

1. Rename the domain: `counter.zig` → your logic, `Counter` → your type,
   in `api.zig`, `lib.zig`, and `counter_abi.h` together.
2. Once `api.zig` is stable, point one of ZMP's generators (in the ZMP
   repo: `tools/gen-ts`, `tools/gen-swift`, `tools/gen-kotlin`) at your
   `zmp.abi.json` to produce a real platform binding.
3. Add a wasm32-freestanding build target and a cross-compile matrix the
   way the ZMP repo's own `build.zig` does, once you're ready to ship to
   more than one platform.
