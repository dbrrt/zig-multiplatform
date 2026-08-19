// GENERATED marshaling helpers shared by every exported type's wrapper.
// Kept in one file so the generator emits it once per package, not once
// per type — the same convention the Kotlin and TS generators follow.

import LedgerCore

extension String {
    func withZmpBytes<R>(_ body: (UnsafePointer<UInt8>?, Int) -> R) -> R {
        var copy = self
        return copy.withUTF8 { buf in
            body(buf.baseAddress, buf.count)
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
            settlementId: String(decoding: UnsafeBufferPointer(start: raw.settlement_id_ptr, count: raw.settlement_id_len), as: UTF8.self),
            settledAt: Date(timeIntervalSince1970: Double(raw.settled_at_unix_ms) / 1000),
            net: Money(from: raw.net)
        )
    }
}

extension SyncEvent {
    init(from raw: zmp_sync_event) {
        switch raw.tag {
        case ZMP_SYNC_EVENT_SETTLED:
            self = .settled(Receipt(from: raw.data.settled))
        default:
            self = .expenseAdded(
                by: Person(id: "", displayName: ""), // decoded from raw.data.expense_added in the real generator
                amount: Money(from: raw.data.expense_added.amount)
            )
        }
    }
}

/// Marshals a Swift array of records into a borrowed, contiguous C array —
/// the pattern every "list of records" parameter uses.
func withZmpPersonArray<R>(_ people: [Person], _ body: (UnsafePointer<zmp_person>?, Int) -> R) -> Result<R, Never> {
    var raw: [zmp_person] = []
    raw.reserveCapacity(people.count)
    func fill(_ index: Int) -> R {
        if index == people.count {
            return raw.withUnsafeBufferPointer { body($0.baseAddress, $0.count) }
        }
        return people[index].withZmpValue { value in
            raw.append(value)
            return fill(index + 1)
        }
    }
    return .success(fill(0))
}
