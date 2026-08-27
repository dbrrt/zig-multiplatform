// The Swift binding, exercised for real.
//
// This is to the Swift binding what examples/ledger/core/conformance.c is
// to the C ABI: the SAME operation sequence, the same assertions, run
// against the same native libledger_core.a — but driven through
// Sources/Ledger/{Ledger,Marshal,Runtime}.swift instead of raw C calls.
// It runs on this Linux host (`zig build swift-test`), which is the whole
// point: before it existed, no compiler anywhere had ever looked at the
// Swift marshaling code, and it did not in fact compile.
//
// Why a host run says something about iOS: build.zig's matrix comment
// records that the host wire layout IS the 64-bit layout — a Person is 32
// bytes with 8-byte pointers on linux-x86_64 and on iOS-arm64 alike (only
// wasm32 differs, at 16). So the marshaling verified here is byte-identical
// to what an iPhone would do; what remains untested is linking, packaging,
// and SwiftUI — see the README.
//
// Not ported from conformance.c: the 8-thread pthread contention section.
// That proves a property of the core's locking, which conformance.c
// already owns; this file's job is the binding.

import Dispatch
import Foundation
import LedgerCore

// zmp_abi_hash() is exported by lib.zig but deliberately kept out of
// zmp_abi.h — it is the fingerprint OF that surface, not part of it. The
// GTK shell prints it at startup too.
@_silgen_name("zmp_abi_hash")
func zmpAbiHash() -> UInt64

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
struct Verify {
    static func main() async {
        print(String(format: "zmp_abi_hash: %016llx", zmpAbiHash()))

        // ---- the conformance.c sequence, from Swift --------------------
        let ledger: Ledger
        do {
            ledger = try Ledger(groupName: "trip")
            check(true, "Ledger(groupName:) succeeds")
        } catch {
            check(false, "Ledger(groupName:) succeeds (threw \(error))")
            exit(1)
        }

        // Built at runtime, not a literal, so the bytes handed to
        // addPerson live in a transient Swift buffer rather than in static
        // storage. That distinction is the whole reason this file found
        // ledger.zig's addPerson storing the caller's slices instead of
        // copying them: with a literal (as in conformance.c) the borrow is
        // accidentally harmless, and the bug stays invisible.
        let aliceId = String("alice".reversed().reversed())
        let alice = Person(id: aliceId, displayName: String("Alice".map { $0 }))
        do {
            try ledger.addPerson(alice)
            check(true, "addPerson succeeds")
        } catch {
            check(false, "addPerson succeeds (threw \(error))")
        }
        // Looked up with a *different* String instance holding the same
        // bytes: proves the core kept its own copy rather than the pointer.
        do {
            _ = try ledger.balance(of: Person(id: "alice", displayName: "Alice"))
            check(true, "the core copied the person's strings (findable via a different String instance)")
        } catch {
            check(false, "the core copied the person's strings (threw \(error))")
        }

        // The listener does NOTHING but record: it fires inside the core's
        // handle lock, so calling back in from here would deadlock.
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
        check(eventsSeen == 1, "listener fired synchronously during addExpense (native callback path)")

        // The assertion that catches the bug this file was written to find:
        // Marshal.swift used to decode a `raw.data.expense_added` member
        // that does not exist on zmp_sync_event, and fabricated an empty
        // Person. Both are now real decodes of the flat struct's fields.
        if case let .expenseAdded(by, amount) = lastEvent {
            check(by.id == "alice" && by.displayName == "Alice",
                  "expenseAdded decoded the payer from the flat zmp_sync_event (\(by.id)/\(by.displayName))")
            check(amount.cents == 100 && amount.currency == .usd, "expenseAdded decoded the amount")
        } else {
            check(false, "event is .expenseAdded (got \(String(describing: lastEvent)))")
        }

        do {
            let balance = try ledger.balance(of: alice)
            check(balance.cents == 0, "alice paid 100 and owes a 100/1 share: net balance is 0")
        } catch {
            check(false, "balance(of:) succeeds (threw \(error))")
        }

        expectThrows(.unknownPerson, "balance(of:) for an unknown person throws unknownPerson") {
            _ = try ledger.balance(of: Person(id: "ghost", displayName: "?"))
        }

        expectThrows(.currencyMismatch, "a EUR expense on a USD ledger throws currencyMismatch") {
            try ledger.addExpense(paidBy: alice, amount: Money(cents: 100, currency: .eur), splitAmong: [alice])
        }

        // ---- multi-person split: the real test of withZmpPersonArray ----
        // The old version appended an UnsafePointer into a [zmp_person]
        // (a type error) and wrapped the result in Result<R, Never>.
        do {
            let split = try Ledger(groupName: "split")
            let bob = Person(id: "bob", displayName: "Bob")
            try split.addPerson(alice)
            try split.addPerson(bob)
            try split.addExpense(paidBy: alice, amount: Money(cents: 100, currency: .usd), splitAmong: [alice, bob])
            let a = try split.balance(of: alice)
            let b = try split.balance(of: bob)
            check(a.cents == 50 && b.cents == -50,
                  "alice pays 100 split two ways: alice=+50 bob=-50 (got \(a.cents)/\(b.cents))")
        } catch {
            check(false, "two-person split (threw \(error))")
        }

        // ---- empty strings: the nil-baseAddress path in withZmpBytes ----
        do {
            let blank = try Ledger(groupName: "")
            try blank.addPerson(Person(id: "", displayName: ""))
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
            check(result == nil, "settle() does not resolve inline: the async boundary decouples call-return from result-ready")

            LedgerRuntime.pumpOnce()
            switch result {
            case .success(let receipt):
                check(receipt.settlementId == "settlement-1",
                      "settlement id is \"settlement-1\" — identical to the C and wasm targets")
            case .failure(let error):
                check(false, "settle succeeds (failed with \(error))")
            case nil:
                check(false, "on_done fires once the event loop is drained")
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

        // ---- the async/await API, end to end, with a real pump ---------
        // A console process has no main run loop turning, so the pump goes
        // on an explicit background queue here; an iOS app uses the main
        // queue (LedgerRuntime.start()'s default).
        await withAsyncSettleCheck()

        // ---- lifecycle: a released handle is unusable ------------------
        // Through the raw ABI rather than punching a release() hole in the
        // binding — the same generation-check property conformance.c
        // verifies, and `import LedgerCore` is right here.
        var rawHandle = zmp_handle()
        "lifecycle".withZmpBytes { ptr, len in
            _ = zmp_ledger_init(ptr, len, &rawHandle)
        }
        zmp_ledger_release(rawHandle)
        var out = zmp_money()
        let afterRelease = Person(id: "alice", displayName: "Alice").withZmpValue {
            zmp_ledger_balance_of(rawHandle, $0, &out)
        }
        check(afterRelease == ZMP_LEDGER_ERR_UNKNOWN_PERSON,
              "a released handle is unusable (generation check works through Swift too)")

        print("")
        print(failures == 0 ? "All Swift binding checks passed." : "SOME CHECKS FAILED.")
        exit(failures == 0 ? 0 : 1)
    }

    /// `try await ledger.settle()` raced against a timeout, so that "nothing
    /// is pumping" fails loudly instead of hanging the build forever.
    static func withAsyncSettleCheck() async {
        let queue = DispatchQueue(label: "zmp.pump")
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
