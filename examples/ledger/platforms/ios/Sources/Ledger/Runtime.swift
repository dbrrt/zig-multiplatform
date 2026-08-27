// Drives the zmp event loop.
//
// zmp_abi.h says of zmp_run_event_loop(): "A real native build drives
// this from a platform-appropriate scheduler." Nothing in the Swift
// binding did, which meant `await ledger.settle()` could never resume —
// its completion only fires from inside that function. This file is the
// Swift/iOS counterpart of what the GTK shell does with
// `g_timeout_add(50, pump_zmp, ...)` (examples/ledger/platforms/linux-gtk/main.c).
//
// Why the pump is started by the app rather than hidden inside
// `Ledger.init`:
//
//   1. The event loop is process-global, not per-handle — lib.zig has one
//      loop and `zmp_run_event_loop()` takes no handle. A timer per
//      Ledger would be the wrong cardinality.
//   2. Only the app knows its lifecycle. An iOS app must not hold a
//      repeating timer while suspended; a library that started one at
//      init would spend the app's background budget on nothing. The GTK
//      shell owns its tick and tears it down with the window; an iOS app
//      owns this one and stops it on `.background`.
//   3. Tests need determinism. `pumpOnce()` is what lets a test assert
//      "settle has *not* completed yet" before draining — the single most
//      valuable observation about the async boundary, and an always-on
//      implicit pump would destroy it.

import Dispatch
import Foundation
import LedgerCore

public final class LedgerRuntime {
    public static let shared = LedgerRuntime()

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?

    private init() {}

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    /// Starts draining the zmp event loop on `queue`.
    ///
    /// Defaults to the main queue, which is what keeps the threading model
    /// simple: every settle completion and every sync event then arrives
    /// on the main thread, so UI code can touch views directly with no
    /// cross-thread marshaling — the same property the GTK shell gets by
    /// pumping from the GTK main loop. Pump on a background queue and
    /// callbacks arrive there instead; a view model must then hop.
    ///
    /// Note that a plain console process has no main run loop turning, so
    /// tools and tests should pass an explicit background queue (or call
    /// `pumpOnce()`).
    public func start(on queue: DispatchQueue = .main,
                      every interval: DispatchTimeInterval = .milliseconds(50)) {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval)
        source.setEventHandler { zmp_run_event_loop() }
        source.resume()
        timer = source
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        timer?.cancel()
        timer = nil
    }

    /// One explicit drain — the direct analogue of conformance.c calling
    /// `zmp_run_event_loop()` by hand, and what a test uses instead of a
    /// timer so completion timing is observable rather than racy.
    public static func pumpOnce() {
        zmp_run_event_loop()
    }

    /// Turns "my await never returned" into a message, once, on stderr.
    /// Cheap insurance against the most likely first mistake with this
    /// binding: calling `await settle()` with nothing pumping.
    static func warnIfNotPumping() {
        guard !shared.isRunning else { return }
        warnOnce
    }

    private static let warnOnce: Void = {
        FileHandle.standardError.write(Data("""
            zmp warning: settle() awaited with no pump running. Its completion \
            only fires from inside zmp_run_event_loop(); call \
            LedgerRuntime.shared.start() (app) or LedgerRuntime.pumpOnce() \
            (test) or this will never resume.

            """.utf8))
    }()
}
