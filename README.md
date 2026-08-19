# ZMP — Zig Multiplatform

A working v0 slice of the framework laid out in the design doc: one Zig
core, shared across platforms through a generated-C-ABI boundary, with a
comptime-reflection manifest generator standing in for a separate IDL.

This README says plainly what's real, what's illustrative, and what's
still roadmap — so nothing here reads as more finished than it is.

## What's real (compiles and runs in this repo, today)

Run it yourself:

```
./tools/zmp test       # 18/18 unit tests: runtime, ledger core, api, zmp-std
./tools/zmp build      # native static lib: zig-out/lib/libledger_core.a
./tools/zmp wasm       # wasm32-freestanding: examples/web/ledger_core.wasm
./tools/zmp bindings   # comptime-reflects api.zig -> zmp.abi.json (prints to stdout)
./tools/zmp web-test   # loads the real .wasm into Node and exercises it end-to-end
```

* **`runtime/zmp.zig`** — the handle table (generation-counted, refcounted,
  calls `deinit` at zero), `Callback`, a callback-driven `Future`, and a
  single-threaded `EventLoop`. Six unit tests, including one that proves a
  freed-and-reused handle slot never aliases the old handle.
* **`examples/core/{api,ledger}.zig`** — a real expense-splitting engine
  (the same domain the design doc's Phase 0 names) with its own test
  suite, including a test that asserts `settle()` does *not* resolve
  until the event loop is drained — the actual proof that the async
  boundary decouples "call returns" from "result ready".
* **`tools/genabi/main.zig`** — walks `api.zig` via `@typeInfo` (no
  parser, no IDL) and emits `zmp.abi.json`: every record, object, error
  set, and method signature, with async methods and callback-registration
  methods flagged. This is the concrete proof of the design doc's central
  claim in §3.1.
* **`examples/core/lib.zig`** — the C ABI implementation
  (`examples/core/zmp_abi.h`) backing both the native static library and
  the wasm build, from one source file.
* **`examples/web/test/run.mjs`** — loads the actual compiled
  `ledger_core.wasm` into Node and drives it through the raw C ABI:
  init → add person → add expense → balance query → release, asserting a
  released handle is provably unusable afterward. This script is also
  what caught a real bug: an earlier draft of the ABI passed small
  records *by value*, which Zig's wasm32 C ABI lowers differently than
  its native-target ABIs (register-splitting vs. indirect-by-pointer,
  chosen by struct size) — silently reading garbage on one target. The
  fix (§4.1 restated precisely): **records cross by const pointer, and
  the handle is a bare `u64`**, never a struct passed by value. See the
  comment on `zmp_handle` in `zmp_abi.h`.
* **`zmp-std/{time,serde_json}.zig`** — two of the eight §6 modules,
  picked to exercise different reflection paths (pure computation vs.
  comptime struct-field derivation), not for domain coverage. `serde_json`
  is the concrete proof that `toJson`/`fromJson` need no annotation or
  registration step — the kotlinx.serialization-without-a-compiler-plugin
  claim from §6.

## What's illustrative (real code, not built or tested in this sandbox)

* **`examples/ios/`** (Swift) and **`examples/android/`** (Kotlin + JNI
  C glue) — written by hand to the exact shape a Swift/Kotlin generator
  would produce from `zmp.abi.json`, and updated to match the corrected
  pointer-passing ABI above. This sandbox has no Xcode or Android
  SDK/NDK, so these aren't compiled or run here — they're the target
  the real generators (not yet written) need to hit.
* **`examples/web/src/ledger.ts`** — same idea for TypeScript; its
  marshaling internals are `declare`d rather than implemented, because
  `run.mjs` already implements and *runs* the same logic concretely.
  Read `run.mjs` for the version that's actually proven correct.

## What's still roadmap (not attempted here)

* The Swift/Kotlin/TypeScript **generators themselves** — `tools/genabi`
  produces the manifest they'd consume, but the manifest → source-code
  step is still the hand-written illustrative files above, not a program.
* Real platform builds: an actual XCFramework, AAR, or npm package — this
  sandbox can't invoke Xcode or the Android toolchain to produce them.
* `zmp package`, `zmp init`, the binding-conformance test suite, and
  everything in the design doc's Phase 3/4 (zmp.http, zmp.store, zmp.db,
  a real epoll/kqueue/GCD-backed event loop, per-object locking for the
  §4.3 threading contract).

## Repo layout

```
runtime/zmp.zig          the ZMP runtime: Handle, HandleTable, Callback, Future, EventLoop, Platform
tools/genabi/main.zig    comptime-reflects an api module into zmp.abi.json
tools/zmp                the CLI (a thin wrapper over `zig build` steps)
examples/core/           the shared ledger core: api.zig (IDL-as-Zig), ledger.zig (logic), lib.zig (C ABI), zmp_abi.h
examples/ios/            illustrative generated-Swift output
examples/android/        illustrative generated-Kotlin + JNI output
examples/web/            wasm32 build + real Node test harness + illustrative generated-TS output
zmp-std/                 time.zig, serde_json.zig — a v0 subset of §6's portability layer
build.zig                wires every target above; `zig build test` / `bindings` / `wasm`
```
