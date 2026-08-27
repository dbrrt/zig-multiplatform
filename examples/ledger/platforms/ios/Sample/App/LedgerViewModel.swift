// ILLUSTRATIVE — not compiled by any step in this repo (it needs the
// Apple SDK). The binding it drives, however, is compiled and executed
// on the host by `zig build swift-test`; see ../Console/Verify.swift.

import Foundation
import SwiftUI

@MainActor
final class LedgerViewModel: ObservableObject {
    @Published var people: [Person] = []
    @Published var balances: [(person: Person, money: Money)] = []
    @Published var logLines: [String] = []
    @Published var receiptText: String = ""
    @Published var statusText: String = ""
    @Published var isSettling = false

    // form state
    @Published var nameDraft: String = ""
    @Published var payerIndex: Int = 0
    @Published var amountText: String = ""
    @Published var currency: Currency = .usd
    @Published var splitSelection: Set<String> = []

    private let ledger: Ledger

    init() throws {
        ledger = try Ledger(groupName: "ios-demo")
        ledger.onSync { [weak self] event in
            // This closure runs SYNCHRONOUSLY inside the call that caused
            // the event, while the core still holds this handle's lock
            // (lib.zig locks for the whole exported call; ledger.zig fires
            // listeners from inside addExpense). The lock is not
            // recursive, so touching `ledger` from here — refreshing
            // balances, say — deadlocks this thread against itself.
            //
            // So: hand the event off and return. The Task's job is
            // enqueued behind the currently-running MainActor job, so it
            // cannot start until the call that fired this event has
            // returned and released the lock. This is the Swift
            // counterpart of the GTK shell's g_idle_add.
            //
            // Do NOT "simplify" this to MainActor.assumeIsolated,
            // DispatchQueue.main.sync, or a direct self?.apply(event) —
            // each of those runs inline and brings the deadlock back.
            Task { @MainActor [weak self] in self?.apply(event) }
        }
    }

    func addPerson() {
        let name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { statusText = "Enter a name first"; return }
        let person = Person(id: name.lowercased(), displayName: name)
        do {
            try ledger.addPerson(person)
        } catch {
            statusText = Self.describe(error)
            return
        }
        people.append(person)
        splitSelection.insert(person.id)
        nameDraft = ""
        statusText = ""
        refreshBalances()
    }

    func addExpense() {
        guard people.indices.contains(payerIndex) else {
            statusText = "Add a person first"
            return
        }
        guard let cents = Self.cents(from: amountText), cents > 0 else {
            statusText = "Amount must be a positive number"
            return
        }
        let split = people.filter { splitSelection.contains($0.id) }
        // ledger.zig divides the amount by split_among.len, so an empty
        // list panics the core rather than returning an error.
        guard !split.isEmpty else {
            statusText = "Pick at least one person to split among"
            return
        }
        do {
            try ledger.addExpense(paidBy: people[payerIndex],
                                  amount: Money(cents: cents, currency: currency),
                                  splitAmong: split)
            statusText = ""
            // No refresh here: the sync-event listener already scheduled one.
        } catch {
            statusText = Self.describe(error)
        }
    }

    func settle() async {
        isSettling = true
        receiptText = "Settling…"
        defer { isSettling = false }
        do {
            let receipt = try await ledger.settle()
            receiptText = "Receipt \(receipt.settlementId) — settled \(receipt.settledAt.formatted()), net \(Self.format(receipt.net))"
        } catch {
            receiptText = "Settle failed: \(Self.describe(error))"
        }
    }

    // MARK: - internals

    private func apply(_ event: SyncEvent) {
        switch event {
        case let .expenseAdded(by, amount):
            logLines.append("expense_added: \(by.displayName) paid \(Self.format(amount))")
        case let .settled(receipt):
            logLines.append("settled: \(receipt.settlementId) (net \(Self.format(receipt.net)))")
        }
        // Safe here, unlike inside the listener: by now the call that fired
        // the event has returned and the handle's lock is free.
        refreshBalances()
    }

    private func refreshBalances() {
        balances = people.map { person in
            (person, (try? ledger.balance(of: person)) ?? Money(cents: 0, currency: currency))
        }
    }

    /// Integer cents, parsed from the text — never a Double round-trip, in
    /// a demo whose whole point is that the arithmetic is identical on
    /// every target.
    static func cents(from text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard let whole = Int64(parts[0].isEmpty ? "0" : String(parts[0])) else { return nil }
        guard parts.count == 2, !parts[1].isEmpty else { return whole * 100 }
        let fraction = String(parts[1].prefix(2)).padding(toLength: 2, withPad: "0", startingAt: 0)
        guard let fractionValue = Int64(fraction) else { return nil }
        return whole * 100 + fractionValue
    }

    static func format(_ money: Money) -> String {
        let sign = money.cents < 0 ? "-" : ""
        let magnitude = abs(money.cents)
        return "\(sign)\(magnitude / 100).\(String(format: "%02d", magnitude % 100)) \(String(describing: money.currency).uppercased())"
    }

    static func describe(_ error: Error) -> String {
        guard let ledgerError = error as? LedgerError else { return "\(error)" }
        switch ledgerError {
        case .unknownPerson: return "Unknown person"
        case .currencyMismatch: return "Currency mismatch"
        case .insufficientFunds: return "Insufficient funds"
        case .alreadySettled: return "Already settled"
        case let .unexpected(code): return "Unexpected error \(code)"
        }
    }
}
