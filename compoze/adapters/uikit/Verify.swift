// The Swift decode layer, exercised for real against the compoze counter
// app — CompozeCore.swift's counterpart of examples/ledger/platforms/ios/
// Sample/Console/Verify.swift, and to CompozeCore.swift what
// core/runtime.zig's headless counter test is to the Zig core itself: the
// same "mount, click, assert the text" story, driven through
// CompozeHandle instead of the raw C exports.
//
// It applies the decoded ops onto a tiny in-process mirror rather than
// real UIKit widgets — CompozeUIKit.swift needs the Apple SDK and cannot
// run here — but the op decode, the string-blob slicing, and the
// dispatch-then-drain cycle are BYTE-IDENTICAL to what CompozeUIKit.swift
// does with the same buffer, so a bug in the decode layer shows up here.
//
// `@main struct Verify` rather than top-level statements: a top-level `let`/
// `check(...)` sequence is only legal in a file literally named
// main.swift, and this file's name documents what it is (the ledger
// sample's Sample/Console/Verify.swift sets the same precedent).

import CompozeABI
import Foundation

var failures = 0

func check(_ condition: Bool, _ message: String) {
    if condition {
        print("PASS: \(message)")
    } else {
        print("FAIL: \(message)")
        failures += 1
    }
}

/// The smallest possible op-application oracle: one label's text and one
/// button's node id, exactly what `examples/counter/app.zig` builds.
/// Mirrors `MockTree` in spirit (core/model.zig) — an independent
/// re-implementation of "apply an op", so a decode bug here cannot hide
/// behind a matching bug in the thing being tested.
final class MiniTree {
    private var labelText: [UInt32: String] = [:]
    private var buttonNode: UInt32?
    private(set) var root: UInt32?

    func apply(_ ops: [CompozeOp]) {
        for op in ops {
            switch op.opcode {
            case .createNode:
                if op.key == CompozeNodeKind.button.rawValue { buttonNode = op.node }
            case .setPropStr:
                if op.key == CompozePropKey.value.rawValue { labelText[op.node] = op.str }
            case .setRoot:
                root = op.node
            default:
                break
            }
        }
    }

    func text(of node: UInt32) -> String? { labelText[node] }
    var button: UInt32? { buttonNode }
}

@main
struct Verify {
    static func main() {
        print("compoze_abi_version: \(compoze_abi_version())")
        print("compoze_op_record_size: \(compoze_op_record_size())")
        check(compoze_abi_version() == 1, "compoze_abi_version() == 1")
        check(compoze_op_record_size() == 32, "compoze_op_record_size() == 32")

        let handle = CompozeHandle()
        let tree = MiniTree()

        check(handle.mount(), "mount() reports ops pending on the first frame")
        do {
            let ops = try handle.drain()
            check(!ops.isEmpty, "drain() decoded a non-empty op list")
            tree.apply(ops)
        } catch {
            check(false, "drain() after mount (threw \(error))")
        }

        check(tree.root != nil, "the mounted tree has a root")
        guard let button = tree.button else {
            check(false, "the mounted tree contains a button node")
            print("SOME CHECKS FAILED.")
            exit(1)
        }

        // Every text node's initial value should read "count: 0" — find the
        // one that does, the same way a real adapter would just set every
        // text node's label and let the user's eyes find the counter.
        func findText(_ needle: String) -> Bool {
            (0..<64).contains { node in tree.text(of: UInt32(node)) == needle }
        }
        check(findText("count: 0"), "initial render reads \"count: 0\"")

        for i in 1...3 {
            let pending = handle.dispatch(node: button, kind: .click)
            check(pending, "dispatch(.click) #\(i) reports ops pending")
            do {
                tree.apply(try handle.drain())
            } catch {
                check(false, "drain() after click #\(i) (threw \(error))")
            }
        }
        check(findText("count: 3"), "three clicks later the label reads \"count: 3\" (got \((0..<64).compactMap { tree.text(of: UInt32($0)) }))")

        // A stale event (unknown node id) must be a no-op, not a crash —
        // the same property core/runtime.zig's stale-event test asserts
        // natively.
        check(!handle.dispatch(node: 999_999, kind: .click), "dispatch on an unknown node id is a no-op")

        print("")
        print(failures == 0 ? "All compoze Swift binding checks passed." : "SOME CHECKS FAILED.")
        exit(failures == 0 ? 0 : 1)
    }
}
