# ZMP — Zig Multiplatform

A working v0 slice of the framework laid out in the design doc: one Zig
core, shared across platforms through a generated-C-ABI boundary, with a
comptime-reflection manifest generator standing in for a separate IDL.

This README says plainly what's real, what's illustrative, and what's
still roadmap — so nothing here reads as more finished than it is.

## What's real (compiles and runs in this repo, today)

Run it yourself:

```
./tools/zmp test              # 22 unit tests + the native conformance test below, all in one step
./tools/zmp build             # host-native static lib: zig-out/lib/libledger_core.a
./tools/zmp matrix            # cross-compiles the core for EVERY platform/arch row:
                              #   ios-aarch64, ios-sim-aarch64, macos-{aarch64,x86_64},
                              #   android-{aarch64,x86_64}, windows-x86_64,
                              #   linux-{aarch64,x86_64} -> zig-out/targets/<row>/
./tools/zmp wasm              # wasm32-freestanding: examples/ledger/platforms/web/ledger_core.wasm
./tools/zmp conformance        # a real C program exercising the native static lib through the
                              # actual C ABI — the same operations generated.test.mjs runs against
                              # wasm, proving §1's "one binary semantics everywhere" for real
./tools/zmp bindings          # comptime-reflects api.zig -> zmp.abi.json (host wire layout)
./tools/zmp bindings-wasm32   # the SAME reflection, but run as wasm32-wasi (Node WASI) so the
                              # wire offsets are correct for the actual wasm32 target — see §3.1a
./tools/zmp web-test          # loads the real .wasm into Node and exercises it end-to-end (hand-written)
./tools/zmp gen ts            # generates examples/ledger/platforms/web/src/generated/ledger.generated.ts
./tools/zmp gen swift         # generates .../ios/Sources/Ledger/Generated/Ledger.generated.swift
./tools/zmp gen kotlin        # generates .../android/.../Generated/Ledger.generated.kt
./tools/zmp gen all           # all three
```

Then to prove the *generated* (not hand-written) TS binding actually works
against the compiled binary:

```
node examples/ledger/platforms/web/test/generated.test.mjs
```

* **`runtime/core/`** — the platform-INDEPENDENT machinery: the handle
  table (generation-counted, refcounted, calls `deinit` at zero),
  `Callback`, a callback-driven `Future`, and the `EventLoop` work queue.
  These files compile identically for every row in the matrix and are
  forbidden from importing `runtime/platform/*`.
* **`runtime/platform/`** — one file per platform family (`apple.zig`,
  `android.zig`, `linux.zig`, `windows.zig`, `wasm.zig`, plus a fallback
  `other.zig`) behind a comptime dispatcher (`platform.zig`) — ZMP's
  expect/actual as files. Each file honors a contract (`name`, `caps`,
  `nowMs`, `sharedLibFileName`) enforced by a `comptime` block, so a
  platform file missing a declaration fails at compile time on exactly
  the target it broke. The clocks are genuinely per-platform: a raw
  `clock_gettime` syscall on Linux/Android (no libc), `ntdll.
  RtlGetSystemTimePrecise` on Windows, libSystem on Apple, and — the case
  that justifies the whole directory — a `Date.now` host import on
  wasm-freestanding, which has no clock at all. The compiled wasm binary
  visibly declares `env.zmp_host_now_ms` as a required import, and the
  web harness asserts that instantiation *without* it is rejected.
* **`examples/ledger/core/{api,ledger}.zig`** — a real expense-splitting engine
  (the same domain the design doc's Phase 0 names) with its own test
  suite, including a test that asserts `settle()` does *not* resolve
  until the event loop is drained — the actual proof that the async
  boundary decouples "call returns" from "result ready".
* **`tools/genabi/main.zig`** — walks `api.zig` via `@typeInfo` (no
  parser, no IDL) and emits `zmp.abi.json`: every record, object, error
  set, and method signature, with async methods and callback-registration
  methods flagged. This is the concrete proof of the design doc's central
  claim in §3.1.
* **`examples/ledger/core/lib.zig`** — the C ABI implementation
  (`zmp_abi.h`) backing the native static library, all nine matrix rows,
  and the wasm build, from one source file.
* **`zig build matrix`** — cross-compiles that core as a static library
  for iOS (device + simulator), macOS (both arches), Android
  (arm64 + x86_64), Windows, and Linux (both arches), from a Linux host
  with no platform SDK installed, each into its own
  `zig-out/targets/<platform-arch>/` directory. Compilation is the part
  Zig owns (§1); linking against Apple system libs, AAR packaging, and
  signing remain platform-side steps, as the design doc scopes them.
* **`examples/ledger/platforms/web/test/run.mjs`** — loads the actual compiled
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
* **`zmp-std/{time/,serde/}`** — two of the eight §6 modules, one
  directory per module so per-platform backends stay inside the module
  that needs them. `time` reads its clock through `zmp.platform.nowMs()`
  — no file in zmp-std switches on the target directly; that's the
  layering rule the platform directory enforces. `serde/json.zig` is the
  concrete proof that `toJson`/`fromJson` need no annotation or
  registration step — the kotlinx.serialization-without-a-compiler-plugin
  claim from §6.
* **`examples/ledger/core/wire.zig`** — the C ABI's wire types
  (`ZmpMoney`, `ZmpPerson`, …) split into their own file so
  **`tools/genabi` reflects on them directly**, via `@offsetOf`/`@sizeOf`,
  and attaches real field offsets, sizes, and enum wire-codes to
  `zmp.abi.json` under each type's `wire` key — computed by Zig's own
  compiler, not hand-copied into a generator. `lib.zig` imports from the
  same file, so the implementation and what the generators see can never
  drift apart.
* **§3.1a — wire layout is target-dependent, and genabi now runs per
  target.** A `Person` is 32 bytes with 8-byte pointers (every 64-bit
  platform: Swift/iOS, Kotlin/Android, native) but 16 bytes with wasm32's
  4-byte pointers. The first version of this reflection only ran genabi
  compiled for the (64-bit) host, so `zmp.abi.json` told the TypeScript
  generator that `Person` was 32 bytes — silently wrong for the actual
  wasm32 binary, and it corrupted memory the moment the generated
  binding was actually run. The fix: **`zig build bindings-wasm32`**
  compiles `genabi` itself for `wasm32-wasi`, and
  **`tools/genabi/run-wasm32.mjs`** runs that binary under Node's
  built-in WASI implementation to capture a wasm32-*correct* manifest.
  `tools/gen-ts` consumes that one; `tools/gen-swift`/`gen-kotlin` use
  the host manifest, correctly, because every Apple/Android target here
  is 64-bit too.
* **`tools/gen-ts/generate.mjs`** — a real code generator, not a
  template dump: it derives every marshaling offset from the manifest's
  `wire` data, generates records, enums (with wire-code tables), an
  exhaustive error class per error set, a real decoder for the
  `SyncEvent` tagged union (reading its flat, inline-tagged wire struct
  at the right nested offsets), and a full `Ledger` class with real
  `zmp_alloc`-based string/record/list marshaling. Its output
  (`ledger.generated.ts`) is proven correct by
  `examples/ledger/platforms/web/test/generated.test.mjs`, which runs it
  — under Node's built-in TypeScript type-stripping, no `tsc`, no build
  step — against the actual compiled `.wasm` binary: construct, add a
  person, add an expense (nested record + list-of-records marshaling),
  query a balance, decode a typed `LedgerError`, **settle the ledger and
  get back a real receipt**, and **receive real `onSync` events** (an
  `expense-added` then a `settled` event, both with correct payload
  data) after adding an expense and settling. Getting this generator's
  first draft *right* took three real, caught-by-running-it bugs: a
  `push()` helper that silently dropped every array element past the
  first (so records showed only their first field), a `core()` that
  re-instantiated the wasm module on every call (destroying the handle
  table between method calls), and the wasm32-wire-layout bug above.
* **`settle()` and `onSync()` genuinely work on the web target**,
  without the wasm function-pointer-table bridge a naive reading of §7
  would assume they need. The reasoning, not a shortcut: this v0's
  `EventLoop` (`runtime/core/event_loop.zig`) is a synchronous FIFO
  drain, so by the time any call that can trigger completion or an
  event *returns*, that outcome has unconditionally already happened.
  `lib.zig` exposes `zmp_ledger_settle_sync` (start + drain + read the
  now-guaranteed-resolved result, in one call) alongside the callback-
  based `zmp_ledger_settle` that native platforms use, and a small
  per-handle event queue (`zmp_ledger_enable_event_queue` /
  `zmp_ledger_drain_event`) that the generated binding drains right
  after every mutating call. Both are explicitly documented in `lib.zig`
  and `zmp_abi.h` as valid *only* because the event loop is synchronous
  today — a real epoll/kqueue/JS-microtask-backed event loop (Phase 2/3)
  removes these exports, not just replaces them with something faster.
* **`examples/ledger/core/conformance.c`** — a real C program, compiled
  by `zig cc` and linked against the native static library, that runs
  the exact same operation sequence as `generated.test.mjs` (construct,
  add a person, add an expense, query a balance, hit the unknown-person
  error, settle, settle again and get `AlreadySettled`, release and
  confirm the handle is dead) through the actual `zmp_abi.h` C ABI —
  the concrete test of §1's "one binary semantics everywhere" claim,
  and the first test of any kind to call `lib.zig`'s exported C
  functions natively at all (`zig build test` exercises `ledger.zig`'s
  domain logic directly; the wasm harness exercises the C ABI, but only
  on wasm). It uses the real callback-based `zmp_ledger_settle` and
  `zmp_ledger_set_listener` — genuine C function pointers, no bridge
  needed on a native target — rather than the wasm-only `_sync`/queue
  workarounds above. Writing it immediately found a real, standing bug:
  `zmp_abi.h` declared `zmp_sync_event` as an actual C `union`, but the
  Zig implementation (`wire.ZmpSyncEvent`) had always been the flat,
  every-field-present struct described in its own comment — the header
  was simply never updated to match. The same pass also found three
  functions (`zmp_run_event_loop`, `zmp_alloc`, `zmp_free`) that existed
  in `lib.zig` but were never declared in the header at all, and one
  (`zmp_receipt_free`) declared but never implemented. All four are
  fixed now. Run it: `./tools/zmp conformance` (also part of
  `./tools/zmp test`).

## What's illustrative (generated or hand-written, not built/tested in this sandbox)

* **`examples/ledger/platforms/ios/Sources/Ledger/Generated/`** and
  **`.../android/.../Generated/`** — real output of `tools/gen-swift`
  and `tools/gen-kotlin`, mechanically derived from the manifest (record
  structs/data classes, exhaustive error enums/sealed classes, the
  object's method surface with correct list/array types and the real
  callback event type). Held to a deliberately lower bar than `gen-ts`:
  method *bodies* that need marshaling are `fatalError`/`TODO`-stubbed
  with a pointer to the hand-authored file's working implementation of
  the same call, rather than guessed at and left silently wrong the way
  gen-ts's first draft briefly was — this sandbox has no Xcode or
  Android SDK/NDK to compile or run generated marshaling code against,
  so there's no compiler here to catch that class of bug the way
  gen-ts's own test did. Completing the marshaling bodies for real is
  Phase 2+ scope.
* **`examples/ledger/platforms/ios/Sources/Ledger/{Ledger,Marshal}.swift`**
  and **`.../android/.../Ledger.kt` + `ledger_jni.c`** — the
  hand-written files the generators above are matched against; these
  are what a completed gen-swift/gen-kotlin needs to reproduce
  mechanically. Updated to match the corrected pointer-passing ABI.
  (The *core* they all bind against does cross-compile for iOS/Android —
  see `zig build matrix`; it's the Swift/Kotlin/JNI shell that can't be
  exercised without the platform toolchains.)
* **`examples/ledger/platforms/web/src/ledger.ts`** (the original,
  hand-written file, distinct from `src/generated/ledger.generated.ts`)
  — kept as a second illustrative reference; its marshaling internals
  are `declare`d rather than implemented, since `run.mjs` and the
  generated binding's own test already implement and *run* the same
  logic concretely.

## What's still roadmap (not attempted here)

* Finishing `tools/gen-swift`/`gen-kotlin`'s method bodies for real —
  the type/record/error generation is mechanical and complete; the
  marshaling calls inside each method are stubbed (see above).
* Real platform builds: an actual XCFramework, AAR, or npm package — this
  sandbox can't invoke Xcode or the Android toolchain to produce them.
* The wasm function-pointer-table bridge for real *reentrant* callbacks
  — not needed for the current single-threaded, synchronous event loop
  (see `zmp_ledger_settle_sync` / the event queue above), but required
  the moment a real async backend lands and completion can no longer be
  assumed to have already happened by the time a call returns.
* `zmp package`, `zmp init`, the binding-conformance test suite, and
  everything in the design doc's Phase 3/4 (zmp.http, zmp.store, zmp.db,
  a real epoll/kqueue/GCD-backed event loop, per-object locking for the
  §4.3 threading contract).

## Repo layout

The organizing rule: **platform-specific code lives in a directory named
for its platform, and nothing outside such a directory may switch on the
target.** Shared code is shared by construction, not by convention.

```
runtime/
  zmp.zig                root module: re-exports core/* and platform/
  core/                  platform-INDEPENDENT: handle.zig, callback.zig,
                         future.zig, event_loop.zig (never import platform/*)
  platform/              one file per platform family behind a comptime dispatcher:
    platform.zig         the dispatcher + the Capabilities contract ("expect")
    apple.zig            macOS/iOS/tvOS/watchOS/visionOS ("actual": libSystem clock, .dylib, objc caps)
    android.zig          bionic world: raw syscall clock, JNI capability
    linux.zig            desktop/server posix baseline
    windows.zig          ntdll clock, .dll naming
    wasm.zig             browser + WASI: Date.now HOST IMPORT for the clock, blocking forbidden
    other.zig            fallback for targets without a dedicated file yet
    shared.zig           helpers shared between platform files only
zmp-std/
  std.zig                module index
  time/time.zig          Instant/Duration; clock via zmp.platform (never switches on target itself)
  serde/json.zig         comptime-derived JSON, no annotations
examples/ledger/
  core/                  the shared core: api.zig (IDL-as-Zig), ledger.zig (logic),
                         lib.zig (C ABI impl), wire.zig (C ABI wire types, genabi reflects
                         these for real byte layout), zmp_abi.h (C header),
                         conformance.c (native C ABI conformance test)
  platforms/
    ios/                 hand-written Ledger.swift/Marshal.swift + Generated/ (gen-swift output)
    android/              hand-written Ledger.kt/ledger_jni.c + Generated/ (gen-kotlin output)
    web/                 hand-written ledger.ts + src/generated/ (gen-ts output, REAL + tested) +
                         ledger_core.wasm + test/run.mjs (hand-written harness) +
                         test/generated.test.mjs (tests the GENERATED binding)
tools/
  genabi/main.zig        comptime-reflects an api + wire module into zmp.abi.json
  genabi/run-wasm32.mjs  runs genabi-for-wasm32 under Node WASI for the wasm32-correct manifest
  gen-common/model.mjs   shared manifest-loading model every generator below uses
  gen-ts/generate.mjs    manifest -> real, tested TypeScript binding
  gen-swift/generate.mjs manifest -> Swift types + stubbed method bodies
  gen-kotlin/generate.mjs manifest -> Kotlin types + stubbed method bodies
  zmp                    the CLI (a thin wrapper over `zig build` steps + the generators)
build.zig                wires it all: `test` / `matrix` / `wasm` / `bindings` / `bindings-wasm32`
```

Adding a platform is mechanical: one new file in `runtime/platform/`
honoring the contract (the `comptime` block in `platform.zig` rejects
partial implementations), one row in `build.zig`'s `matrix_targets`, and —
when it has a host language — one directory under `examples/*/platforms/`.
