# iOS / Swift host

The Swift binding over the same ledger core every other host uses,
through the same generated C ABI (`../../core/zmp_abi.h`), plus a SwiftUI
sample app and a console sample that runs for real on this machine.

## What is verified here, and what isn't

`./tools/zmp swift-test` compiles `Sources/Ledger/{Ledger,Marshal,Runtime}.swift`
with `swiftc` (Swift 5 language mode) and runs
`Sample/Console/Verify.swift` against the real `libledger_core.a`. That
exercises, for real: string marshaling in both directions, records
crossing by const pointer, the contiguous `[Person]` array nesting, the
flat `zmp_sync_event` decode, the C-enum error mapping, the native
function-pointer listener and settle-completion trampolines, the event
loop pump, and `retain`/`release` from `deinit`. It asserts the same
numbers `../../core/conformance.c` asserts, from Swift.

Why a Linux run says anything about iOS: `build.zig`'s matrix comment
records that the host wire layout **is** the 64-bit layout — a `Person`
is 32 bytes with 8-byte pointers on `linux-x86_64` and on `ios-arm64`
alike (only wasm32 differs, at 16). So the marshaling checked here is
byte-identical to what a device would do.

`Sample/App/*` gets a weaker check, and it is worth being precise about
how weak: `zig build swift-sample` runs `swiftc -parse` over the three
SwiftUI files, which catches syntax errors and nothing else — no type
checking, no name resolution, no SDK. It keeps the sample from rotting
unnoticed; it does not mean the sample compiles.

**Not** verified anywhere in this repo: that `Sample/App/*` type-checks or
builds at all (SwiftUI needs the Apple SDK), `Package.swift`'s XCFramework
`binaryTarget` resolution, `xcodebuild -create-xcframework`, execution on
a device or simulator, and the main-queue pump against a real
`CFRunLoop` (the console sample pumps on a background queue, because a
console process has no main run loop turning).

## Prerequisites

A Swift toolchain, nothing else:

```
brew install swift          # Homebrew, including on Linux
```

or Xcode on macOS, or the swift.org Ubuntu tarball. `zmp ci` prints an
explicit "skipped" line when `swiftc` is absent.

## Build & run

```
just swift-test             # or: ./tools/zmp swift-test
```

The result lands in `zig-out/swift/ledger-swift-sample`. There is no
magic in the step — it is one `swiftc` call, shaped like this (run from
the repo root; `zig build` first, then substitute the default
`zig-out/lib/libledger_core.a` for the cached PIC copy the step builds
for itself, and add `-Xlinker -no-pie`):

```
swiftc -swift-version 5 \
  -Xcc -fmodule-map-file=examples/ledger/core/module.modulemap \
  -Xcc -Iexamples/ledger/core \
  examples/ledger/platforms/ios/Sources/Ledger/{Ledger,Marshal,Runtime}.swift \
  examples/ledger/platforms/ios/Sample/Console/Verify.swift \
  zig-out/lib/libledger_core.a -Xlinker -no-pie \
  -o /tmp/ledger-swift-sample
```

Swift 5 language mode is deliberate: Swift 6's strict concurrency
checking rejects the `Unmanaged`/`@convention(c)` trampolines a C ABI
requires, and 5 is what `Package.swift`'s `swift-tools-version:5.9`
gives the real iOS build — so the host check runs the same rules Xcode
would. The step links its own PIC build of the core, because the Swift
driver produces PIE executables.

## One `import LedgerCore`, two platforms

`Ledger.swift` and `Marshal.swift` say `import LedgerCore` and never
change between platforms. On iOS that module comes from the
XCFramework's own module map; here it comes from
`../../core/module.modulemap`, which sits next to `zmp_abi.h` because
Clang resolves a module map's header paths against the map's own
directory — and because that header + map pair is exactly what
`xcodebuild -create-xcframework -headers` needs in order to expose the
module. One artifact, both paths.

## Driving the event loop

Nothing pumps it by default, and that is a deliberate choice.
`zmp_ledger_settle` returns immediately; its completion fires only from
inside `zmp_run_event_loop()`. So `await ledger.settle()` with nothing
pumping never resumes — `Runtime.swift` prints a warning when it detects
that, and the console sample asserts against it with a timeout rather
than hanging.

- **Apps**: `LedgerRuntime.shared.start()` — a `DispatchSourceTimer` on
  the main queue, the counterpart of the GTK shell's
  `g_timeout_add(50, pump_zmp, ...)`. `LedgerApp.swift` starts it and
  stops it on `.background`.
- **Tests and tools**: `LedgerRuntime.pumpOnce()`, the direct analogue of
  `conformance.c` calling `zmp_run_event_loop()` by hand.

The pump belongs to the app, not to `Ledger.init`, for three reasons: the
loop is process-global (N ledgers, one loop, so a timer per handle is the
wrong cardinality); only the app knows when it is suspended, and a
library holding a repeating timer in the background spends the app's
budget for nothing; and a hidden always-on pump would make "settle has
not resolved yet" unobservable, which is the single most useful
assertion about the async boundary.

## Do not re-enter a handle from a callback

`lib.zig` takes the handle's lock for the duration of every exported call
and fires callbacks **inside** that critical section. The lock is not
recursive, so calling any `zmp_ledger_*` for the same handle from inside
a callback deadlocks the thread against itself. This applies to both
callback kinds:

- **Sync-event listeners** — `ledger.zig`'s `addExpense` invokes the
  listener before returning, still holding the lock.
- **Settle completions** — less obvious, and worth stating plainly:
  `ledger.zig`'s settle task locks the guard for its whole body and calls
  `future.resolve(receipt)` inside it, and `zmp.Future.resolve` fires its
  waiters *inline*, so the host completion runs under the lock too.

The sample's fix is to publish and defer: the listener closure hands the
event to `Task { @MainActor in ... }` and returns, so the refresh — which
does call back into the handle — runs on a later turn, after the lock is
released. That is the Swift counterpart of the GTK shell's `g_idle_add`.
Do not "simplify" it to `MainActor.assumeIsolated`,
`DispatchQueue.main.sync`, or a direct call: each runs inline and brings
the deadlock back.

## Memory rules

- **Strings arriving in callbacks** point into memory the core owns for
  the duration of that callback only. `SyncEvent(from:)` decodes them to
  Swift `String`s immediately; never retain the pointers.
- **Records passed in are borrowed for the duration of the call**, and the
  core copies whatever it keeps — so `withZmpValue`'s scoped buffers are
  the right and only tool. That was not true until this sample went
  looking: `ledger.zig`'s `addPerson` stored the caller's slices (its
  `balances` entry aliases `person.id`) where `init` duped `group_name`,
  so a Swift `withUTF8` buffer — valid only inside its closure — left the
  core holding dangling pointers and the person silently unfindable one
  call later. `Sample/Console/Verify.swift` caught it by passing a
  runtime-built `String` rather than a literal, and it is now fixed in the
  core, with a ledger.zig test that fails if the copying regresses. C
  callers passing literals and hosts keeping their own roster alive (the
  GTK shell) never saw it.
- **An empty `splitAmong` panics the core** (`ledger.zig` divides the
  amount by its length), so `addExpense` preconditions on it and the view
  model validates before calling.

## Dropping `Sample/App/` into Xcode

Untested here — no Xcode on this machine — but the steps are:

1. `zig build matrix` → `zig-out/targets/ios-aarch64/libledger_core.a`
   and `.../ios-sim-aarch64/libledger_core.a`.
2. Build the XCFramework, pointing `-headers` at a directory holding
   `zmp_abi.h` **and** `module.modulemap` (both from
   `examples/ledger/core/`):
   ```
   xcodebuild -create-xcframework \
     -library zig-out/targets/ios-aarch64/libledger_core.a -headers <dir> \
     -library zig-out/targets/ios-sim-aarch64/libledger_core.a -headers <dir> \
     -output LedgerCore.xcframework
   ```
   Place it next to `Package.swift`, where the `binaryTarget` expects it.
3. Add this directory to an iOS app target as a local Swift package
   dependency, add the three `Sample/App/*.swift` files to the app
   target, and `import Ledger`.

`zmp package ios` does not exist yet — see the roadmap in the root
README.
