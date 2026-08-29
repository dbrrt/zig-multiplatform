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
 * event loop (or a host-supplied dispatcher) and calls `on_done`. This is
 * the ONE path every platform uses: Swift/Kotlin hand over a genuine C
 * function pointer; a JS host uses the wasm bridge below to get one. */
void zmp_ledger_settle(zmp_handle h, zmp_settle_completion_fn on_done, void *ctx);

void zmp_ledger_set_listener(zmp_handle h, zmp_sync_listener_fn listener, void *ctx);

/* ---- wasm-only callback bridge --------------------------------------------
 * On wasm32 a C function pointer IS an index into the module's indirect
 * function table, so the module supplies the pointers itself: these two
 * exports (present only in the wasm build) return the table indices of
 * in-module trampolines. A JS host calls each getter once, passes the
 * index where the C ABI wants a function pointer (plus a small integer
 * id as `ctx`), and supplies two mandatory `env` imports the trampolines
 * forward into:
 *
 *   env.zmp_host_settle_done(err, receipt_ptr, ctx)
 *   env.zmp_host_sync_event(event_ptr, ctx)
 *
 * Rules for the JS handlers: decode EAGERLY (both pointers are
 * stack-locals that die when the import returns), and never call back
 * into the module synchronously — the listener fires while the handle
 * lock is held; deliver to user code via a microtask.
 *
 * This replaced the former zmp_ledger_settle_sync / enable_event_queue /
 * drain_event workarounds, which existed only because the bridge didn't:
 * the web target now drives the same settle/set_listener path as every
 * native platform. */
size_t zmp_wasm_settle_on_done(void);  /* wasm build only */
size_t zmp_wasm_sync_listener(void);   /* wasm build only */

/* Raw allocate/free pair: lets a host with no native heap of its own
 * (the browser) stage bytes into this module's memory before calling in.
 * Runtime-allocated out params are freed via the paired free function —
 * never by the host's own allocator. */
uint8_t *zmp_alloc(size_t len);
void zmp_free(uint8_t *ptr, size_t len);

/* Drains pending async work (settle completions registered via
 * zmp_ledger_settle; listeners fire synchronously inside the call that
 * caused the event, no draining involved). A real native build drives
 * this from a platform-appropriate scheduler; the wasm/web build calls
 * it explicitly after starting async work — the bridge above removed
 * the callback workaround, not the need to pump. */
void zmp_run_event_loop(void);

#ifdef __cplusplus
}
#endif

#endif /* ZMP_LEDGER_ABI_H */
