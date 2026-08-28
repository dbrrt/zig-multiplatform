// The GENERATED Kotlin binding, exercised for real on a desktop JVM — the
// Kotlin counterpart of VerifyGenerated.swift: the same assertion sequence
// conformance.c established, driven through the generated binding
// (Ledger.generated.kt) and its generated JNI glue (LedgerJni.generated.c)
// against the real native core, loaded via -Dzmp.native.lib.
//
// Run by `zig build kotlin-generated-test` (via `zmp kotlin-generated-test`,
// kotlinc-guarded): kotlinc compiles this + the generated binding, the glue
// + a PIC core become a host shared library, and java runs the result. No
// Android SDK anywhere — the same desktop-JVM proof compoze-android-test
// established for the compoze adapter, now for the LEDGER binding too.
//
// The suspend boundary is exercised with stdlib-only coroutines
// (startCoroutine + a hand-rolled Continuation) so the harness needs no
// kotlinx-coroutines dependency.

import com.example.ledger.generated.Currency
import com.example.ledger.generated.Ledger
import com.example.ledger.generated.LedgerError
import com.example.ledger.generated.LedgerRuntime
import com.example.ledger.generated.Money
import com.example.ledger.generated.Person
import com.example.ledger.generated.Receipt
import com.example.ledger.generated.SyncEvent
import kotlin.coroutines.Continuation
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.startCoroutine
import kotlin.system.exitProcess

var failures = 0

fun check(condition: Boolean, message: String) {
    if (condition) {
        println("PASS: $message")
    } else {
        println("FAIL: $message")
        failures++
    }
}

inline fun expectThrows(expected: LedgerError, message: String, body: () -> Unit) {
    try {
        body()
        check(false, "$message (nothing thrown)")
    } catch (e: LedgerError) {
        check(e == expected, "$message (threw $e)")
    }
}

/** Drives one suspend fun to completion via the pump — stdlib only. */
fun settleBlocking(ledger: Ledger): Result<Receipt>? {
    var result: Result<Receipt>? = null
    suspend { ledger.settle() }.startCoroutine(object : Continuation<Receipt> {
        override val context = EmptyCoroutineContext
        override fun resumeWith(r: Result<Receipt>) { result = r }
    })
    return result // null until something pumps — asserted by the caller
}

fun main() {
    // ---- the conformance sequence, through the GENERATED binding --------
    val ledger = Ledger.create("trip")
    check(true, "Ledger.create succeeds")

    // Runtime-built strings, not literals — the transient-buffer discipline
    // that caught the core's addPerson borrow bug from the Swift side.
    val aliceId = "alice".reversed().reversed()
    val alice = Person(aliceId, String(charArrayOf('A', 'l', 'i', 'c', 'e')))
    ledger.addPerson(alice)
    check(true, "addPerson succeeds")
    ledger.balanceOf(Person("alice", "Alice"))
    check(true, "the core copied the person's strings (findable via a different String instance)")

    // Listener: record only — it fires inside the core's handle lock.
    var eventsSeen = 0
    var lastEvent: SyncEvent? = null
    ledger.onSync { event ->
        eventsSeen++
        lastEvent = event
    }

    ledger.addExpense(alice, Money(100, Currency.USD), listOf(alice))
    check(true, "addExpense succeeds")
    check(eventsSeen == 1, "listener fired synchronously during addExpense (through the generated JNI trampoline)")

    val ev = lastEvent
    if (ev is SyncEvent.ExpenseAdded) {
        check(ev.by.id == "alice" && ev.by.displayName == "Alice",
              "expenseAdded decoded the payer (${ev.by.id}/${ev.by.displayName})")
        check(ev.amount.cents == 100L && ev.amount.currency == Currency.USD, "expenseAdded decoded the amount")
    } else {
        check(false, "event is ExpenseAdded (got $ev)")
    }

    val balance = ledger.balanceOf(alice)
    check(balance.cents == 0L, "alice paid 100 and owes a 100/1 share: net balance is 0")

    expectThrows(LedgerError.UnknownPerson, "balanceOf for an unknown person throws UnknownPerson") {
        ledger.balanceOf(Person("ghost", "?"))
    }
    expectThrows(LedgerError.CurrencyMismatch, "a EUR expense on a USD ledger throws CurrencyMismatch") {
        ledger.addExpense(alice, Money(100, Currency.EUR), listOf(alice))
    }

    // ---- multi-person split: the parallel-array JNI path ----------------
    run {
        val split = Ledger.create("split")
        val bob = Person("bob", "Bob")
        split.addPerson(alice)
        split.addPerson(bob)
        split.addExpense(alice, Money(100, Currency.USD), listOf(alice, bob))
        val a = split.balanceOf(alice)
        val b = split.balanceOf(bob)
        check(a.cents == 50L && b.cents == -50L,
              "alice pays 100 split two ways: alice=+50 bob=-50 (got ${a.cents}/${b.cents})")
    }

    // ---- empty strings ----------------------------------------------------
    run {
        val blank = Ledger.create("")
        blank.addPerson(Person("", ""))
        check(true, "empty group name and empty person id survive the JNI string path")
    }

    // ---- settle: the async boundary through suspendCoroutine --------------
    run {
        val s = Ledger.create("settle")
        var settledEvent: SyncEvent? = null
        s.onSync { settledEvent = it }

        var result: Result<Receipt>? = null
        suspend { s.settle() }.startCoroutine(object : Continuation<Receipt> {
            override val context = EmptyCoroutineContext
            override fun resumeWith(r: Result<Receipt>) { result = r }
        })
        check(result == null, "settle() does not resolve inline: the async boundary decouples call-return from result-ready")

        LedgerRuntime.pumpOnce()
        val r = result
        if (r != null && r.isSuccess) {
            val receipt = r.getOrThrow()
            check(receipt.settlementId == "settlement-1",
                  "settlement id is \"settlement-1\" — identical to every other target")
            check(receipt.settledAtUnixMs > 0, "settledAtUnixMs decoded through the flattened completion")
        } else {
            check(false, "settle resolves after one pump (got $r)")
        }

        val se = settledEvent
        if (se is SyncEvent.Settled) {
            check(se.settlementId == "settlement-1" && se.net.cents == 0L,
                  "settled event decoded through the flattened listener")
        } else {
            check(false, "the settled sync event reached the listener (got $se)")
        }

        var second: Result<Receipt>? = null
        suspend { s.settle() }.startCoroutine(object : Continuation<Receipt> {
            override val context = EmptyCoroutineContext
            override fun resumeWith(r2: Result<Receipt>) { second = r2 }
        })
        LedgerRuntime.pumpOnce()
        val err = second?.exceptionOrNull()
        check(err == LedgerError.AlreadySettled, "settling twice reports AlreadySettled (got $err)")
    }

    println()
    println(if (failures == 0) "All GENERATED Kotlin binding checks passed." else "SOME CHECKS FAILED.")
    exitProcess(if (failures == 0) 0 else 1)
}
