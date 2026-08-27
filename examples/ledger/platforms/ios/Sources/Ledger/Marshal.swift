// GENERATED marshaling helpers shared by every exported type's wrapper.
// Kept in one file so the generator emits it once per package, not once
// per type — the same convention the Kotlin and TS generators follow.

import Foundation
import LedgerCore

/// Decodes a borrowed (pointer, length) pair from the ABI into a Swift
/// String, copying as it goes. Every string that arrives in a callback
/// points into memory the core owns for the duration of that callback
/// only, so decoding here — not retaining the pointer — is the rule.
/// Also the single place the null-pointer case is handled: lib.zig's
/// error-path receipt carries a zero-length settlement id.
@inline(__always)
func zmpString(_ ptr: UnsafePointer<UInt8>?, _ len: Int) -> String {
    guard let ptr, len > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: ptr, count: len), as: UTF8.self)
}

extension String {
    /// The body takes a NON-optional pointer on purpose: every pointer
    /// parameter on the Zig side is `[*]const u8`, which is non-optional
    /// there and gets sliced as `ptr[0..len]`, so handing across `nil`
    /// is never valid — and `withUTF8` yields a nil `baseAddress` for the
    /// empty string. Keeping the signature non-optional makes the
    /// compiler reject any future variant that reintroduces that path.
    func withZmpBytes<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        var copy = self
        return copy.withUTF8 { buf in
            if let base = buf.baseAddress {
                return body(base, buf.count)
            }
            var zero: UInt8 = 0
            return withUnsafePointer(to: &zero) { body($0, 0) }
        }
    }
}

extension Person {
    /// Borrowed *pointer*, valid only for the duration of the call that
    /// receives it — records cross the boundary by const pointer, not by
    /// value (see the comment on `zmp_handle` in zmp_abi.h): struct-by-value
    /// lowering differs across wasm32/AArch64/x86-64 C ABIs in ways that
    /// would otherwise leak into every generator, this one included.
    func withZmpValue<R>(_ body: (UnsafePointer<zmp_person>) -> R) -> R {
        id.withZmpBytes { idPtr, idLen in
            displayName.withZmpBytes { namePtr, nameLen in
                var raw = zmp_person(id_ptr: idPtr, id_len: idLen, display_name_ptr: namePtr, display_name_len: nameLen)
                return withUnsafePointer(to: &raw) { body($0) }
            }
        }
    }

    init(from raw: zmp_person) {
        self.init(id: zmpString(raw.id_ptr, raw.id_len),
                  displayName: zmpString(raw.display_name_ptr, raw.display_name_len))
    }
}

extension Money {
    /// Same borrowed-pointer convention as `Person.withZmpValue` above.
    func withZmpValue<R>(_ body: (UnsafePointer<zmp_money>) -> R) -> R {
        var raw = zmp_money(cents: cents, currency: currency.zmpValue)
        return withUnsafePointer(to: &raw) { body($0) }
    }
    init(from raw: zmp_money) {
        self.init(cents: raw.cents, currency: Currency(from: raw.currency))
    }
}

extension Currency {
    var zmpValue: zmp_currency {
        switch self {
        case .usd: return ZMP_CURRENCY_USD
        case .eur: return ZMP_CURRENCY_EUR
        case .chf: return ZMP_CURRENCY_CHF
        }
    }
    init(from raw: zmp_currency) {
        switch raw {
        case ZMP_CURRENCY_EUR: self = .eur
        case ZMP_CURRENCY_CHF: self = .chf
        default: self = .usd
        }
    }
}

extension Receipt {
    init(from raw: zmp_receipt) {
        self.init(
            settlementId: zmpString(raw.settlement_id_ptr, raw.settlement_id_len),
            settledAt: Date(timeIntervalSince1970: Double(raw.settled_at_unix_ms) / 1000),
            net: Money(from: raw.net)
        )
    }
}

extension SyncEvent {
    /// `zmp_sync_event` is deliberately NOT a C union: `by`/`amount` and
    /// `receipt` are separate, always-present top-level fields (see the
    /// comment on the struct in zmp_abi.h — one fixed alignment across
    /// every target's C ABI, at the cost of some wasted space). Read
    /// `tag` first; only the fields that variant defines are meaningful.
    ///
    /// Everything is decoded to Swift values here and now: `raw` and every
    /// pointer inside it are stack-lived in the core's callback bridge.
    init(from raw: zmp_sync_event) {
        switch raw.tag {
        case ZMP_SYNC_EVENT_SETTLED:
            self = .settled(Receipt(from: raw.receipt))
        default:
            self = .expenseAdded(by: Person(from: raw.by), amount: Money(from: raw.amount))
        }
    }
}

/// Marshals a Swift array of records into a borrowed, contiguous C array —
/// the pattern every "list of records" parameter uses.
///
/// The recursion is load-bearing, not style: each `Person`'s UTF-8 buffers
/// are only valid inside its own `withZmpValue` scope, so all N scopes
/// must still be open when the assembled array is handed across. Each
/// level appends the *pointee* — a copy of the flat record whose interior
/// pointers stay live precisely because every enclosing scope is open.
func withZmpPersonArray<R>(_ people: [Person], _ body: (UnsafePointer<zmp_person>, Int) -> R) -> R {
    var raw: [zmp_person] = []
    raw.reserveCapacity(people.count)
    func fill(_ index: Int) -> R {
        if index == people.count {
            return raw.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    return body(base, buf.count)
                }
                // Same non-null rule as withZmpBytes. Note that an empty
                // split_among is not a *legal* call regardless: ledger.zig
                // divides the amount by its length, so callers validate
                // (Ledger.addExpense preconditions on it). This branch
                // only keeps the ABI contract honest.
                var empty = zmp_person()
                return withUnsafePointer(to: &empty) { body($0, 0) }
            }
        }
        return people[index].withZmpValue { valuePtr in
            raw.append(valuePtr.pointee)
            return fill(index + 1)
        }
    }
    return fill(0)
}
