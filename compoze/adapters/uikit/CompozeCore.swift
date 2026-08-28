// The Swift decode layer over compoze_abi.h — the direct analogue of
// Marshal.swift next to the ledger binding, except there is only one
// "record type" to decode here (the 32-byte op) because the whole compoze
// wire protocol is one flat table, not a generated-per-type surface. This
// file has NO UIKit dependency, so unlike CompozeUIKit.swift it compiles
// and RUNS on this Linux host (`zig build compoze-swift-test`) — see
// Verify.swift, which is to this file what Sample/Console/Verify.swift is
// to the ledger binding: proof a real compiler has looked at it.
//
// One binary = one app (compoze/abi/root.zig's own comment): the C symbol
// names (`compoze_init`, `compoze_mount`, ...) are fixed, not per-app, so
// exactly one compoze app can be linked into a given Swift binary. Which
// app is decided by build.zig picking the app.zig that
// libcompoze_*_pic.a was built from — same shape as the GTK/wasm hosts.

import CompozeABI
import Foundation

// ---- the op table, decoded ------------------------------------------------

/// One decoded compoze op. `str` is always populated (empty when the op
/// carries no string) — decoding eagerly here, before `consume()`, is what
/// makes it safe to keep this value around past the point where the
/// underlying buffer pointer dies (valid only until the next compoze call
/// on the handle, and `consume()` itself is one).
public struct CompozeOp: Sendable {
    public enum Opcode: UInt16, Sendable {
        case createNode = 1
        case destroyNode = 2
        case insertChild = 3
        case removeChild = 4
        case setPropStr = 5
        case setPropInt = 6
        case setPropBool = 7
        case setRoot = 8
        /// abi v2: same-parent reorder — detach `node` from `parent`'s
        /// child list and re-insert at `index` (interpreted AFTER the
        /// removal), keeping the same native view instance.
        case moveChild = 11
    }

    public let opcode: Opcode
    /// prop key (`CompozePropKey`) for a `setProp*`/`insertChild`-unrelated
    /// op; the node KIND (`CompozeNodeKind`) for `createNode`.
    public let key: UInt16
    public let node: UInt32
    public let parent: UInt32
    public let index: UInt32
    public let ival: Int64
    public let str: String
}

public enum CompozeNodeKind: UInt16, Sendable {
    case column = 0, row = 1, scroll = 2, section = 3, text = 4
    case button = 5, textField = 6, toggle = 7, select = 8, option = 9
}

public enum CompozePropKey: UInt16, Sendable {
    case label = 1, value = 2, placeholder = 3, title = 4, checked = 5
    case enabled = 6, selectedId = 7, optionId = 8, spacing = 9
    case keyboard = 10, style = 11
    case padding = 12 // int: column, row — inset around the stack
    case tone = 13 // int: button; 0=normal 1=primary 2=destructive
}

public enum CompozeEventKind: UInt32, Sendable {
    case click = 0, textChanged = 1, submit = 2, toggled = 3, selectionChanged = 4
}

enum CompozeDecodeError: Error {
    case badMagic(UInt32)
}

/// Little-endian, byte-at-a-time reads — deliberately not a typed
/// `load(fromByteOffset:as:)`: the drained buffer carries no alignment
/// guarantee (compoze_abi.h says so explicitly), and this is the Swift
/// counterpart of compoze_op_at()'s memcpy and the JS adapter's
/// DataView(little-endian) reads. Three decoders, one op table.
private enum LE {
    static func u16(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }
    static func u32(_ b: UnsafeRawBufferPointer, _ o: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { acc, i in acc | (UInt32(b[o + i]) << (8 * i)) }
    }
    static func i64(_ b: UnsafeRawBufferPointer, _ o: Int) -> Int64 {
        let bits = (0..<8).reduce(UInt64(0)) { acc, i in acc | (UInt64(b[o + i]) << (8 * i)) }
        return Int64(bitPattern: bits)
    }
}

/// Wraps one `compoze_handle`. Not `Sendable`: like the core's own
/// per-handle lock, nothing here promises thread safety beyond "call it
/// from one queue" — the UIKit adapter drives it from the main queue,
/// exactly like `LedgerRuntime` pumps `zmp_run_event_loop()` there.
public final class CompozeHandle {
    private var handle: compoze_handle = 0

    public init() {
        assert(compoze_op_record_size() == 32,
               "compoze_op_record_size() \(compoze_op_record_size()) != 32 — header/encoder drift")
        assert(compoze_abi_version() == 2,
               "compoze_abi_version() \(compoze_abi_version()) != 2 — rebuild against the new header")
        var h: compoze_handle = 0
        compoze_init(&h)
        handle = h
    }

    deinit {
        compoze_release(handle)
    }

    /// First frame, from empty. Call once, then `drain()`.
    @discardableResult
    public func mount() -> Bool {
        compoze_mount(handle)
    }

    @discardableResult
    public func tick() -> Bool {
        compoze_tick(handle)
    }

    /// `text` is borrowed for the duration of this call only, same rule as
    /// `String.withZmpBytes` in the ledger binding.
    @discardableResult
    public func dispatch(node: UInt32, kind: CompozeEventKind, text: String = "", ival: Int64 = 0) -> Bool {
        var copy = text
        return copy.withUTF8 { buf -> Bool in
            if let base = buf.baseAddress {
                return compoze_dispatch_event(handle, node, kind.rawValue, base, buf.count, ival)
            }
            var zero: UInt8 = 0
            return compoze_dispatch_event(handle, node, kind.rawValue, &zero, 0, ival)
        }
    }

    /// Decodes every pending op into owned Swift values, THEN consumes —
    /// the ops pointer is dead after any other compoze call, so decoding
    /// must finish first (this is this binding's "apply, then consume";
    /// the UIKit adapter's "apply" is really "decode into CompozeOp array
    /// and hand to the widget-mutation switch", which happens to be free
    /// once this returns).
    public func drain() throws -> [CompozeOp] {
        let len = compoze_ops_len(handle)
        guard len >= 16 else { return [] }
        guard let ptr = compoze_ops_ptr(handle) else { return [] }

        var ops: [CompozeOp] = []
        let buf = UnsafeRawBufferPointer(start: ptr, count: Int(len))

        let magic = LE.u32(buf, 0)
        guard magic == 0x315A_5043 else { throw CompozeDecodeError.badMagic(magic) } // "CPZ1" LE
        let opCount = Int(LE.u32(buf, 4))
        let opsOff = Int(LE.u32(buf, 8))

        ops.reserveCapacity(opCount)
        for i in 0..<opCount {
            let base = opsOff + i * 32
            let opcodeRaw = LE.u16(buf, base + 0)
            guard let opcode = CompozeOp.Opcode(rawValue: opcodeRaw) else { continue }
            let key = LE.u16(buf, base + 2)
            let node = LE.u32(buf, base + 4)
            let parent = LE.u32(buf, base + 8)
            let index = LE.u32(buf, base + 12)
            let ival = LE.i64(buf, base + 16)
            let strOff = Int(LE.u32(buf, base + 24))
            let strLen = Int(LE.u32(buf, base + 28))
            let str: String
            if strLen > 0 {
                let bytes = UnsafeRawBufferPointer(rebasing: buf[strOff..<(strOff + strLen)])
                str = String(decoding: bytes, as: UTF8.self)
            } else {
                str = ""
            }
            ops.append(CompozeOp(opcode: opcode, key: key, node: node, parent: parent,
                                 index: index, ival: ival, str: str))
        }

        compoze_ops_consume(handle)
        return ops
    }
}
