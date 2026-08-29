// The GENERATED Swift binding, exercised for real — the same assertion
// sequence Verify.swift runs against the hand-written binding, adapted to
// the generated surface (labeled parameters from genabi's source-scanned
// names — `addExpense(paidBy:amount:splitAmong:)` — and
// `settledAtUnixMs: Int64` where the hand-tuned surface has a `Date`). Compiled together with
// Sources/Ledger/Generated/*.swift against the same native
// libledger_core.a by `zig build swift-generated-test`.
//
// This file is what upgrades tools/gen-swift from "emits types that
// compile" to "emits marshaling that runs": every withZmpValue scope,
// the completion trampoline, the listener trampoline, and the error
// bridge below execute against the real core, so a generator bug fails
// here instead of on the first device build.

import Dispatch
import Foundation
import LedgerCore

var failures = 0

func check(_ condition: Bool, _ message: String) {
    if condition {
        print("PASS: \(message)")
    } else {
        print("FAIL: \(message)")
        failures += 1
    }
}

func expectThrows(_ expected: LedgerError, _ message: String, _ body: () throws -> Void) {
    do {
        try body()
        check(false, "\(message) (nothing thrown)")
    } catch let error as LedgerError {
        check(String(describing: error) == String(describing: expected),
              "\(message) (threw \(error))")
    } catch {
        check(false, "\(message) (threw unexpected \(error))")
    }
}

@main
struct VerifyGenerated {
    static func main() async {
        // ---- the conformance sequence, through the GENERATED binding ----
        let ledger: Ledger
        do {
            ledger = try Ledger(groupName: "trip")
            check(true, "Ledger(groupName:) succeeds")
        } catch {
            check(false, "Ledger(groupName:) succeeds (threw \(error))")
            exit(1)
        }

        // Runtime-built strings, not literals — the same transient-buffer
        // discipline that caught the core's addPerson borrow bug from the
        // hand-written binding's verify program.
        let aliceId = String("alice".reversed().reversed())
        let alice = Person(id: aliceId, displayName: String("Alice".map { $0 }))
        do {
            try ledger.addPerson(person: alice)
            check(true, "addPerson succeeds")
        } catch {
            check(false, "addPerson succeeds (threw \(error))")
        }
        do {
            _ = try ledger.balanceOf(person: Person(id: "alice", displayName: "Alice"))
            check(true, "the core copied the person's strings (findable via a different String instance)")
        } catch {
            check(false, "the core copied the person's strings (threw \(error))")
        }

        // Listener: record only — it fires inside the core's handle lock.
        var eventsSeen = 0
        var lastEvent: SyncEvent?
        ledger.onSync { event in
            eventsSeen += 1
            lastEvent = event
        }

        do {
            try ledger.addExpense(paidBy: alice, amount: Money(cents: 100, currency: .usd), splitAmong: [alice])
            check(true, "addExpense succeeds")
        } catch {
            check(false, "addExpense succeeds (threw \(error))")
        }
        check(eventsSeen == 1, "listener fired synchronously during addExpense")

        if case let .expenseAdded(by, amount) = lastEvent {
            check(by.id == "alice" && by.displayName == "Alice",
                  "expenseAdded decoded the payer (\(by.id)/\(by.displayName))")
            check(amount.cents == 100 && amount.currency == .usd, "expenseAdded decoded the amount")
        } else {
            check(false, "event is .expenseAdded (got \(String(describing: lastEvent)))")
        }

        do {
            let balance = try ledger.balanceOf(person: alice)
            check(balance.cents == 0, "alice paid 100 and owes a 100/1 share: net balance is 0")
        } catch {
            check(false, "balanceOf succeeds (threw \(error))")
        }

        expectThrows(.unknownPerson, "balanceOf for an unknown person throws unknownPerson") {
            _ = try ledger.balanceOf(person: Person(id: "ghost", displayName: "?"))
        }

        expectThrows(.currencyMismatch, "a EUR expense on a USD ledger throws currencyMismatch") {
            try ledger.addExpense(paidBy: alice, amount: Money(cents: 100, currency: .eur), splitAmong: [alice])
        }

        // ---- multi-person split: the generated withZmpPersonArray ------
        do {
            let split = try Ledger(groupName: "split")
            let bob = Person(id: "bob", displayName: "Bob")
            try split.addPerson(person: alice)
            try split.addPerson(person: bob)
            try split.addExpense(paidBy: alice, amount: Money(cents: 100, currency: .usd), splitAmong: [alice, bob])
            let a = try split.balanceOf(person: alice)
            let b = try split.balanceOf(person: bob)
            check(a.cents == 50 && b.cents == -50,
                  "alice pays 100 split two ways: alice=+50 bob=-50 (got \(a.cents)/\(b.cents))")
        } catch {
            check(false, "two-person split (threw \(error))")
        }

        // ---- empty strings: the nil-baseAddress path --------------------
        do {
            let blank = try Ledger(groupName: "")
            try blank.addPerson(person: Person(id: "", displayName: ""))
            check(true, "empty group name and empty person id survive the empty-string pointer path")
        } catch {
            check(false, "empty strings (threw \(error))")
        }

        // ---- settle: the async boundary, observed rather than raced ----
        do {
            let s = try Ledger(groupName: "settle")
            var settleEvents = 0
            s.onSync { _ in settleEvents += 1 }

            var result: Result<Receipt, Error>?
            s.settle { result = $0 }
            check(result == nil, "settle() does not resolve inline")

            LedgerRuntime.pumpOnce()
            switch result {
            case .success(let receipt):
                check(receipt.settlementId == "settlement-1",
                      "settlement id is \"settlement-1\" — identical to every other target")
                check(receipt.settledAtUnixMs > 0, "settledAtUnixMs decoded (generated keeps the raw i64; Date is hand-tuned ergonomics)")
            case .failure(let error):
                check(false, "settle succeeds (failed with \(error))")
            case nil:
                check(false, "completion fires once the event loop is drained")
            }
            check(settleEvents == 1, "the settled sync event also reached the listener")

            var second: Result<Receipt, Error>?
            s.settle { second = $0 }
            LedgerRuntime.pumpOnce()
            if case .failure(let error as LedgerError) = second,
               String(describing: error) == String(describing: LedgerError.alreadySettled) {
                check(true, "settling twice reports alreadySettled")
            } else {
                check(false, "settling twice reports alreadySettled (got \(String(describing: second)))")
            }
        } catch {
            check(false, "settle sequence (threw \(error))")
        }

        // ---- the settled tagged-union arm, decoded ----------------------
        do {
            let s = try Ledger(groupName: "settle-event")
            var settledEvent: SyncEvent?
            s.onSync { settledEvent = $0 }
            s.settle { _ in }
            LedgerRuntime.pumpOnce()
            if case let .settled(settlementId, settledAtUnixMs, net) = settledEvent {
                check(settlementId == "settlement-1", "settled event decoded the nested receipt's id")
                check(settledAtUnixMs > 0 && net.cents == 0, "settled event decoded timestamp and net")
            } else {
                check(false, "settled event arrived and decoded (got \(String(describing: settledEvent)))")
            }
        } catch {
            check(false, "settled-event sequence (threw \(error))")
        }

        // ---- the async/await API, end to end, with a real pump ---------
        await withAsyncSettleCheck()

        print("")
        print(failures == 0 ? "All GENERATED Swift binding checks passed." : "SOME CHECKS FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    static func withAsyncSettleCheck() async {
        let queue = DispatchQueue(label: "zmp.pump.generated")
        LedgerRuntime.shared.start(on: queue, every: .milliseconds(10))
        defer { LedgerRuntime.shared.stop() }

        do {
            let s = try Ledger(groupName: "async")
            let receipt: Receipt? = await withTaskGroup(of: Receipt?.self) { group in
                group.addTask { try? await s.settle() }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let receipt {
                check(receipt.settlementId == "settlement-1",
                      "await settle() resolves through the timer pump (LedgerRuntime.start)")
            } else {
                check(false, "await settle() resolved within 3s — nothing is pumping zmp_run_event_loop()")
            }
        } catch {
            check(false, "async settle sequence (threw \(error))")
        }
    }
}
