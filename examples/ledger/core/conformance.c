/*
 * The binding-conformance test (§8.2): exercises the SAME sequence of
 * operations against the native static library, through the real C ABI
 * (zmp_abi.h), that examples/ledger/platforms/web/test/generated.test.mjs
 * exercises against the wasm build through the generated TypeScript
 * binding. Two different languages, two different compiled artifacts,
 * one core — this is the concrete test of the design doc's "one binary
 * semantics everywhere" claim (§1): the class of bug where identical
 * source behaves differently on two targets should not exist here.
 *
 * Also the first test of any kind for the native C ABI surface itself —
 * `zig build test` exercises ledger.zig's domain logic directly, and the
 * wasm harness exercises lib.zig's exported functions, but only on wasm.
 * Nothing previously called zmp_ledger_init/add_person/... as a real C
 * caller would. This program is that caller.
 *
 * Unlike the wasm target, native callers get the REAL callback-based
 * zmp_ledger_settle — a C function pointer is a C function pointer here,
 * no bridge needed — so this test exercises that path instead of the
 * wasm-only zmp_ledger_settle_sync.
 */
#include "zmp_abi.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static int failures = 0;

#define CHECK(cond, msg) \
    do { \
        if (!(cond)) { \
            fprintf(stderr, "FAIL: %s (%s:%d)\n", msg, __FILE__, __LINE__); \
            failures++; \
        } else { \
            printf("PASS: %s\n", msg); \
        } \
    } while (0)

static zmp_person person(const char *id, const char *name) {
    zmp_person p;
    p.id_ptr = (const uint8_t *)id;
    p.id_len = strlen(id);
    p.display_name_ptr = (const uint8_t *)name;
    p.display_name_len = strlen(name);
    return p;
}

/* Events observed via the real native callback path (§4.1's Callback
 * mechanism, exercised for real here — the wasm test can only reach this
 * behavior through the polling event-queue workaround, since a JS host
 * can't supply a genuine C function pointer). */
static int events_seen = 0;
static void on_sync_event(const zmp_sync_event *event, void *ctx) {
    (void)ctx;
    events_seen++;
    if (event->tag == ZMP_SYNC_EVENT_EXPENSE_ADDED) {
        printf("  event: expense_added by=%.*s amount=%lld\n",
               (int)event->by.id_len, (const char *)event->by.id_ptr,
               (long long)event->amount.cents);
    } else {
        printf("  event: settled id=%.*s\n",
               (int)event->receipt.settlement_id_len, (const char *)event->receipt.settlement_id_ptr);
    }
}

static int settle_done = 0;
static zmp_ledger_error settle_err;
static zmp_receipt settle_receipt;
static void on_settle_done(zmp_ledger_error err, const zmp_receipt *receipt, void *ctx) {
    (void)ctx;
    settle_done = 1;
    settle_err = err;
    settle_receipt = *receipt;
}

int main(void) {
    zmp_handle handle;
    zmp_ledger_error err;

    err = zmp_ledger_init((const uint8_t *)"trip", 4, &handle);
    CHECK(err == ZMP_LEDGER_OK, "zmp_ledger_init succeeds");

    zmp_person alice = person("alice", "Alice");
    err = zmp_ledger_add_person(handle, &alice);
    CHECK(err == ZMP_LEDGER_OK, "zmp_ledger_add_person succeeds");

    zmp_ledger_set_listener(handle, on_sync_event, NULL);

    zmp_money amount = { .cents = 100, .currency = ZMP_CURRENCY_USD };
    err = zmp_ledger_add_expense(handle, &alice, &amount, &alice, 1);
    CHECK(err == ZMP_LEDGER_OK, "zmp_ledger_add_expense succeeds");
    CHECK(events_seen == 1, "listener fired synchronously for add_expense (native callback path)");

    zmp_money balance;
    err = zmp_ledger_balance_of(handle, &alice, &balance);
    CHECK(err == ZMP_LEDGER_OK, "zmp_ledger_balance_of succeeds");
    CHECK(balance.cents == 0, "alice paid 100 and owes a 100/1 share: net balance is 0");
    /* Exactly the same assertion generated.test.mjs makes against the wasm
     * build — same source, same arithmetic, same result. */

    zmp_person ghost = person("ghost", "?");
    err = zmp_ledger_balance_of(handle, &ghost, &balance);
    CHECK(err == ZMP_LEDGER_ERR_UNKNOWN_PERSON, "balance_of for an unknown person reports UnknownPerson");

    /* Real callback-based settle — the path native platforms actually use. */
    zmp_ledger_settle(handle, on_settle_done, NULL);
    CHECK(!settle_done, "settle() does not resolve inline: proves the async boundary decouples call-returns from result-ready");
    zmp_run_event_loop();
    CHECK(settle_done, "on_done fires once the event loop is drained");
    CHECK(settle_err == ZMP_LEDGER_OK, "settle succeeds");
    CHECK(strncmp((const char *)settle_receipt.settlement_id_ptr, "settlement-1", settle_receipt.settlement_id_len) == 0,
          "settlement_id is \"settlement-1\" — identical to the wasm target's result");
    CHECK(events_seen == 2, "listener fired again for the settled event");

    /* Settling twice must report AlreadySettled, not a stale receipt —
     * the same assertion generated.test.mjs makes on the wasm side. */
    settle_done = 0;
    zmp_ledger_settle(handle, on_settle_done, NULL);
    zmp_run_event_loop();
    CHECK(settle_done && settle_err == ZMP_LEDGER_ERR_ALREADY_SETTLED, "settling twice reports AlreadySettled");

    /* Lifecycle: a released handle must fail the generation check —
     * exactly the property examples/ledger/platforms/web/test/run.mjs
     * and generated.test.mjs both verify on wasm. */
    zmp_ledger_release(handle);
    err = zmp_ledger_balance_of(handle, &alice, &balance);
    CHECK(err == ZMP_LEDGER_ERR_UNKNOWN_PERSON, "a released handle is unusable (generation check works natively too)");

    printf("\n%s\n", failures == 0 ? "All native C ABI conformance checks passed." : "SOME CHECKS FAILED.");
    return failures == 0 ? 0 : 1;
}
