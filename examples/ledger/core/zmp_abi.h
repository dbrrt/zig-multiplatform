/*
 * GENERATED — do not edit by hand.
 * Source: examples/ledger/core/api.zig
 * Emitted by: zmp bindings --emit=c-header
 *
 * This is the one artifact every platform binding (Swift, JNI, WASM glue)
 * is built on. Records cross by value in a flat, fixed-layout struct;
 * exported objects cross as an opaque generation-counted handle.
 */
#ifndef ZMP_LEDGER_ABI_H
#define ZMP_LEDGER_ABI_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- records (§4.1: "records copy") ------------------------------------ */

typedef enum zmp_currency {
    ZMP_CURRENCY_USD = 0,
    ZMP_CURRENCY_EUR = 1,
    ZMP_CURRENCY_CHF = 2,
} zmp_currency;

typedef struct zmp_money {
    int64_t cents;
    zmp_currency currency;
} zmp_money;

typedef struct zmp_person {
    const uint8_t *id_ptr;
    size_t id_len;
    const uint8_t *display_name_ptr;
    size_t display_name_len;
} zmp_person;

typedef struct zmp_receipt {
    const uint8_t *settlement_id_ptr;
    size_t settlement_id_len;
    int64_t settled_at_unix_ms;
    zmp_money net;
} zmp_receipt;

/* ---- errors (closed error set -> exhaustive result code) --------------- */

typedef enum zmp_ledger_error {
    ZMP_LEDGER_OK = 0,
    ZMP_LEDGER_ERR_UNKNOWN_PERSON = 1,
    ZMP_LEDGER_ERR_CURRENCY_MISMATCH = 2,
    ZMP_LEDGER_ERR_INSUFFICIENT_FUNDS = 3,
    ZMP_LEDGER_ERR_ALREADY_SETTLED = 4,
} zmp_ledger_error;

/* ---- sync event (tagged union for the callback channel) ---------------- */

typedef enum zmp_sync_event_tag {
    ZMP_SYNC_EVENT_EXPENSE_ADDED = 0,
    ZMP_SYNC_EVENT_SETTLED = 1,
} zmp_sync_event_tag;

/* NOT a real C union, on purpose: `by`/`amount` and `receipt` are
 * separate top-level fields, one per variant, all always present —
 * simple, fixed alignment across every target's C ABI, at the cost of
 * some wasted space when a fired event only populates one of them. Read
 * `tag` first and only the fields that variant defined are meaningful;
 * see wire.ZmpSyncEvent, this struct's Zig-side source of truth. */
typedef struct zmp_sync_event {
    zmp_sync_event_tag tag;
    zmp_person by;         /* meaningful when tag == ZMP_SYNC_EVENT_EXPENSE_ADDED */
    zmp_money amount;      /* meaningful when tag == ZMP_SYNC_EVENT_EXPENSE_ADDED */
    zmp_receipt receipt;    /* meaningful when tag == ZMP_SYNC_EVENT_SETTLED */
} zmp_sync_event;

/* Host-supplied trampoline: `ctx` is an opaque token the host owns
 * (a retained Swift closure box / global JNI ref / JS callback id). */
typedef void (*zmp_sync_listener_fn)(const zmp_sync_event *event, void *ctx);

/* Async completion trampoline for `settle()` (§7: the boundary is plain
 * callback-shaped C regardless of what each host turns it into). */
typedef void (*zmp_settle_completion_fn)(zmp_ledger_error err, const zmp_receipt *receipt, void *ctx);

/* ---- object handle (§4.1: opaque, generation-counted) ------------------ */

/* A generation-counted (index, generation) pair packed into one u64
 * (index in the low 32 bits, generation in the high 32) rather than an
 * extern struct. Records below are passed *by const pointer*, never by
 * value, for the same reason: aggregate-passing conventions for
 * struct-by-value differ across wasm32/AArch64/x86-64 C ABIs (register
 * splitting vs. indirect-by-pointer, chosen by struct size and field
 * layout) in ways that would otherwise leak into every binding generator.
 * A plain integer handle and pointer-passed records sidestep all of it —
 * the same reason real record fields (Money, Person, Receipt) are never
 * passed by value across this boundary either.
 */
typedef uint64_t zmp_handle;

/* Lifetime: retain/release drive the runtime's refcount. Generated wrappers
 * call these from Swift `deinit`, Kotlin `Cleaner`, and JS
 * `FinalizationRegistry` — application code never calls them directly. */
void zmp_ledger_retain(zmp_handle h);
void zmp_ledger_release(zmp_handle h);

/* Constructor. `group_name` is borrowed for the duration of the call. */
zmp_ledger_error zmp_ledger_init(
    const uint8_t *group_name_ptr, size_t group_name_len,
    zmp_handle *out_handle
);

zmp_ledger_error zmp_ledger_add_person(zmp_handle h, const zmp_person *person);

zmp_ledger_error zmp_ledger_add_expense(
    zmp_handle h,
    const zmp_person *paid_by,
    const zmp_money *amount,
    const zmp_person *split_among_ptr,
    size_t split_among_len
);

zmp_ledger_error zmp_ledger_balance_of(zmp_handle h, const zmp_person *person, zmp_money *out_money);

/* Fire-and-callback async: returns immediately, completion runs on the ZMP
 * event loop (or a host-supplied dispatcher) and calls `on_done`. Requires
 * a genuine C function pointer for `on_done` — usable from Swift/Kotlin,
 * not directly from a JS host (see zmp_ledger_settle_sync below). */
void zmp_ledger_settle(zmp_handle h, zmp_settle_completion_fn on_done, void *ctx);

/* A wasm-specific alternative to zmp_ledger_settle: valid ONLY because
 * the current event loop (runtime/core/event_loop.zig) is a synchronous
 * FIFO drain, so by the time this call returns, completion has
 * unconditionally already happened — see the full comment on this
 * function in lib.zig. Starts settle(), drains the event loop, and
 * writes the resolved receipt directly; no callback needed. This export
 * must be removed once a real asynchronous event loop backend lands. */
zmp_ledger_error zmp_ledger_settle_sync(zmp_handle h, zmp_receipt *out_receipt);

void zmp_ledger_set_listener(zmp_handle h, zmp_sync_listener_fn listener, void *ctx);

/* A wasm-specific alternative to zmp_ledger_set_listener, for the same
 * reason zmp_ledger_settle_sync exists alongside zmp_ledger_settle: a JS
 * host cannot supply a genuine C function pointer without a wasm
 * indirect-call-table bridge (Phase 2+ scope). Call
 * zmp_ledger_enable_event_queue once per handle, then poll
 * zmp_ledger_drain_event after any mutating call — every event that
 * fired synchronously during that call is already queued by the time
 * it returns. Mutually exclusive with zmp_ledger_set_listener on the
 * same handle (api.Ledger has exactly one listener slot); this v0
 * does not guard against using both. */
void zmp_ledger_enable_event_queue(zmp_handle h);
bool zmp_ledger_drain_event(zmp_handle h, zmp_sync_event *out_event);

/* Raw allocate/free pair: lets a host with no native heap of its own
 * (the browser) stage bytes into this module's memory before calling in.
 * Runtime-allocated out params are freed via the paired free function —
 * never by the host's own allocator. */
uint8_t *zmp_alloc(size_t len);
void zmp_free(uint8_t *ptr, size_t len);

/* Drains pending async work (settle callbacks registered via
 * zmp_ledger_settle, event listeners fed through the queue below). A
 * real native build drives this from a platform-appropriate scheduler;
 * the wasm/web build calls it explicitly after every host-side await. */
void zmp_run_event_loop(void);

#ifdef __cplusplus
}
#endif

#endif /* ZMP_LEDGER_ABI_H */
