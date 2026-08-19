# justfile — convenience wrapper around `./tools/zmp` and `zig build`.
# Nothing here is magic: every recipe is a thin call into tools/zmp or
# `zig build <step>` (see tools/zmp and build.zig for the source of truth).
# Run `just` with no args to list recipes.

set shell := ["bash", "-euo", "pipefail", "-c"]

# List available recipes
default:
    @just --list

# Run runtime, core, and zmp-std unit tests + native conformance test
test:
    ./tools/zmp test

# Build the native static library
build:
    ./tools/zmp build

# Cross-compile the core for every platform/arch row
matrix:
    ./tools/zmp matrix

# Build the wasm32-freestanding web target
wasm:
    ./tools/zmp wasm

# Build & run the native C ABI conformance test
conformance:
    ./tools/zmp conformance

# Build & run the zmp.store wasm host-import probe
store-test:
    ./tools/zmp store-test

# Build the wasm target and run it end-to-end in Node
web-test:
    ./tools/zmp web-test

# Regenerate zmp.abi.json (host layout)
bindings:
    ./tools/zmp bindings

# Regenerate zmp.abi.json and fail if it drifts from the committed copy
bindings-check:
    ./tools/zmp bindings --check

# Regenerate the wasm32-correct manifest used by tools/gen-ts
bindings-wasm32:
    ./tools/zmp bindings-wasm32

# Generate bindings for one target: ts | swift | kotlin | all
gen TARGET:
    ./tools/zmp gen {{TARGET}}

# Scaffold a standalone ZMP project at DIR
init NAME DIR:
    ./tools/zmp init {{NAME}} {{DIR}}

# Assemble, pack, install, and verify the web npm package
package-web:
    ./tools/zmp package web

# Run the generated (not hand-written) TS binding test against the compiled wasm
web-generated-test:
    node examples/ledger/platforms/web/test/generated.test.mjs

# Everything CI should check: bindings drift + full test suite + web tests
ci: bindings-check test web-test store-test

# Remove build outputs
clean:
    rm -rf zig-out .zig-cache

# Format all Zig source files in place
fmt:
    zig fmt runtime zmp-std examples build.zig tools/genabi tools/gen-ts tools/gen-swift tools/gen-kotlin

# Check formatting without modifying files
fmt-check:
    zig fmt --check runtime zmp-std examples build.zig tools/genabi tools/gen-ts tools/gen-swift tools/gen-kotlin
