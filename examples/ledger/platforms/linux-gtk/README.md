# Linux GTK4 desktop shell

A real Linux desktop application (GTK4) over the same native static
library (`libledger_core.a`) that `conformance.c` tests, consumed
through the same generated C ABI (`../../core/zmp_abi.h`). Where the
conformance test proves the ABI's semantics, this shell proves its
ergonomics from a real GUI host: user-driven call ordering, the native
function-pointer callback path (`zmp_ledger_set_listener`,
`zmp_ledger_settle`), and the zmp event loop driven from a platform
scheduler (a GLib timeout) instead of explicit post-await pumping.

## Prerequisites

GTK4 development headers, resolved via pkg-config:

```
sudo apt install libgtk-4-dev     # Debian/Ubuntu
sudo dnf install gtk4-devel       # Fedora
```

Nothing else — no vendored dependencies; `build.zig`'s `gtk` step links
the system gtk4 through `pkg-config`.

## Build & run

```
just desktop        # or: ./tools/zmp desktop      → zig-out/desktop/ledger-gtk
just desktop-run    # or: ./tools/zmp desktop --run
```

`zmp ci` compiles (only) this shell when gtk4 headers are present and
prints an explicit "skipped" line when they aren't; no other build step
touches GTK.

## Threading model

The core spawns no threads, so every callback lands on a thread the
host controls:

- **Sync events** (`zmp_ledger_set_listener`) fire synchronously on the
  thread that made the mutating call — here, always the GTK main
  thread, since every zmp call happens in a signal handler.
- **Settle completions** fire from inside `zmp_run_event_loop()`, which
  this app pumps from a 50 ms GLib timeout on the GTK main thread —
  the "platform-appropriate scheduler" `zmp_abi.h` asks a native build
  to supply.

Both therefore run on the GTK main thread and update widgets directly,
with no `g_idle_add` marshaling. That is a property of the current
synchronous FIFO event loop: if the runtime grows a threaded reactor
backend (roadmap Phase 2/3), completion delivery moves off this thread
and the callbacks in `main.c` must start marshaling.

## Do not re-enter a handle from a callback

`lib.zig` takes the handle's lock for the duration of every exported
call and fires callbacks *inside* that critical section. The lock is not
recursive, so calling any `zmp_ledger_*` function for the same handle
from inside a callback deadlocks the UI thread on a lock its own caller
is holding. This shell hit it immediately — the natural reaction to
`expense_added` is to re-read the balances — and the fix is to defer that
work out of the callback: `on_sync_event` appends to the activity log
inline (pure GTK, safe) and schedules `refresh_balances` with
`g_idle_add`, which runs on the next main-loop iteration, after the call
that fired the event has returned.

This is true of **both** callback kinds, which matters because the second
one is easy to miss:

- **Sync-event listeners** — `ledger.zig`'s `addExpense` invokes the
  listener before returning, still holding the lock.
- **Settle completions** — `ledger.zig`'s settle task locks the guard for
  its whole body and calls `future.resolve(receipt)` inside it, and
  `zmp.Future.resolve` fires its waiters *inline*, so `on_settle_done`
  runs under the lock too. It is correct here only because it touches
  nothing but widgets; adding a `zmp_ledger_balance_of` to refresh the
  balances from the receipt would deadlock exactly like the listener did.

Strings inside callback structs are stack-lived in the core's bridge —
`main.c` formats (copies) them before returning, never stores the
pointers. Person id/name buffers passed *in* are app-owned heap copies
kept alive for the process, since the core retains what `add_person`
hands it and there is no "list people" ABI call anyway.
