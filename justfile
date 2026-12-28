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

# Build the Linux GTK4 desktop shell (needs libgtk-4-dev)
desktop:
    ./tools/zmp desktop

# Build and launch the Linux GTK4 desktop shell
desktop-run:
    ./tools/zmp desktop --run

# compoze: headless suite (differ tables + fuzz + demos + Node DOM adapter)
compoze-test:
    ./tools/zmp compoze-test

# compoze: build the GTK4 demos (needs libgtk-4-dev)
compoze-desktop:
    ./tools/zmp compoze-desktop

# compoze: launch the ledger demo on GTK4
compoze-ledger:
    ./tools/zmp compoze-desktop --run-ledger

# compoze: launch the component explorer (Storybook-lite) on GTK4
compoze-explorer:
    ./tools/zmp compoze-desktop --run-explorer

# compoze: build the web demos and run the Node DOM-adapter test against the wasm
compoze-web:
    ./tools/zmp compoze-web

# compoze: stage the web demos and serve them on :8731
compoze-web-serve:
    ./tools/zmp compoze-web-serve

# compoze: compile + run the Swift decode layer against all three demo apps (needs swiftc)
compoze-swift-test:
    ./tools/zmp compoze-swift-test

# compoze: run the JNI bridge + Java decode layer on a desktop JVM (needs a JDK)
compoze-android-test:
    ./tools/zmp compoze-android-test

# Compile the iOS Swift binding and run its console sample against the native static lib
swift-test:
    ./tools/zmp swift-test

# Compile + run the GENERATED Swift binding against the native static lib (needs swiftc)
swift-generated-test:
    ./tools/zmp swift-generated-test

# Run the generated Kotlin binding + JNI glue on a desktop JVM (needs kotlinc + a JDK)
kotlin-generated-test:
    ./tools/zmp kotlin-generated-test

# Run the benchmark suite (ReleaseFast): HandleTable, EventLoop, http clients
bench:
    ./tools/zmp bench

# Build & run the zmp.store wasm host-import probe
store-test:
    ./tools/zmp store-test

# Build & run the zmp.store real WASI file-I/O probe
wasi-store-test:
    ./tools/zmp wasi-store-test

# Build & run the zmp.log wasm host-import probe
log-test:
    ./tools/zmp log-test

# Build & run the zmp.crypto.randomBytes wasm host-import probe
random-test:
    ./tools/zmp random-test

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

# Regenerate all bindings into a temp dir and fail if any drifts from the checked-in copy
gen-check:
    ./tools/zmp gen --check

# Scaffold a standalone ZMP project at DIR
init NAME DIR:
    ./tools/zmp init {{NAME}} {{DIR}}

# Assemble, pack, install, and verify the web npm package
package-web:
    ./tools/zmp package web

# Assemble + structurally verify the Android AAR (needs a JDK; kotlinc optional)
package-android:
    ./tools/zmp package android

# Assemble + structurally verify the iOS XCFramework
package-ios:
    ./tools/zmp package ios

# Run the generated (not hand-written) TS binding test against the compiled wasm
web-generated-test:
    node examples/ledger/platforms/web/test/generated.test.mjs

# Build wasm, regenerate the TS binding, and run its walkthrough against the real compiled binary
demo:
    ./tools/zmp demo

# The full verification sweep: test, matrix, bindings drift, every probe, generated binding, package, init round-trip
ci:
    ./tools/zmp ci

# Remove build outputs
clean:
    rm -rf zig-out .zig-cache

# Format all Zig source files in place
fmt:
    zig fmt runtime zmp-std examples compoze build.zig tools/genabi tools/gen-ts tools/gen-swift tools/gen-kotlin

# Check formatting without modifying files
fmt-check:
    zig fmt --check runtime zmp-std examples compoze build.zig tools/genabi tools/gen-ts tools/gen-swift tools/gen-kotlin

# Run the presentation site (site/, Astro) in dev mode
site-dev:
    cd site && npm run dev

# Build the presentation site to site/dist
site-build:
    cd site && npm run build

# Rebuild the compoze app that the presentation site runs (site/public/demo)
site-demo:
    zig build compoze-web -Doptimize=ReleaseSmall
    install -m 644 zig-out/compoze-web/compoze_ledger.wasm site/public/demo/ledger.wasm

# Preview the documentation (docs/, needs omint: https://github.com/dbrrt/openmint)
docs-dev:
    omint dev docs

# Check the documentation: pages, links and contrast
docs-check:
    omint validate docs
    omint broken-links docs --check-anchors
    omint a11y docs
