// A generic, app-agnostic link smoke test: CompozeCore.swift never
// references anything app-specific (it only calls the fixed C symbols
// compoze_init/mount/dispatch/tick/drain), so this file proves the decode
// layer links and runs against WHICHEVER app's PIC static library it is
// built with — unlike Verify.swift, which asserts the counter app's
// exact tree shape ("count: N", one button) and so only makes sense
// linked against libcompoze_counter_pic.a.
//
// build.zig links this against each of the counter/ledger-ui/explorer
// PIC libs in turn (compoze-<name>-swift-smoke-test) — the iOS-side
// counterpart of the GTK4 adapter's three demos and the wasm/DOM
// adapter's three pages: same three apps, same adapter, proven to link
// and mount on every host.

import CompozeABI
import Foundation

@main
struct LinkSmoke {
    static func main() {
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if condition {
                print("PASS: \(message)")
            } else {
                print("FAIL: \(message)")
                failures += 1
            }
        }

        check(compoze_abi_version() == 2, "compoze_abi_version() == 2")
        check(compoze_op_record_size() == 32, "compoze_op_record_size() == 32")

        let handle = CompozeHandle()
        check(handle.mount(), "mount() reports ops pending on the first frame")
        do {
            let ops = try handle.drain()
            check(!ops.isEmpty, "drain() decoded a non-empty op list (\(ops.count) ops)")
            check(ops.contains { $0.opcode == .setRoot }, "the mounted frame sets a root")
        } catch {
            check(false, "drain() after mount (threw \(error))")
        }
        // A second tick on an unchanged app must report nothing pending —
        // the same zero-ops-on-unchanged-frame property core/runtime.zig
        // tests natively, exercised here through the real Swift/C link.
        check(!handle.tick(), "tick() on an unchanged frame reports nothing pending")

        print("")
        print(failures == 0 ? "Link smoke test passed." : "SOME CHECKS FAILED.")
        exit(failures == 0 ? 0 : 1)
    }
}
