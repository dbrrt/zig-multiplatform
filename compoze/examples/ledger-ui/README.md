# ledger-ui — the five-pane ledger demo as a compoze app

The full-width demo: the SAME screen the hand-written GTK4 shell
(`examples/ledger/platforms/linux-gtk/main.c`) builds widget by widget —
**People / Add expense / Balances / Settlement / Activity** — written once
as a compoze app. One `view(state) -> tree` function, one `update`, and
the real ledger domain core (`examples/ledger/core/api.zig`) called
directly, Zig-to-Zig, with no C ABI in the middle.

What it demonstrates beyond the counter:

- **every node kind in the vocabulary** — sections, scrolls, keyed list
  rows, a select with dynamic options (payer) and static options
  (currency), toggles sharing one `Msg` disambiguated by `node_key`, a
  decimal text field, error-styled status text, mono log lines;
- **keyed diffing on real lists** — people rows, split toggles, payer
  options, balances, and the activity log all key on stable domain ids
  (person id, log sequence number), so adding Bob never rebuilds Alice;
- **the async boundary at UI level** — Settle disables its button, posts
  work to a `zmp.EventLoop`, and the receipt arrives frames later via
  `tickHook` draining the loop (the host's periodic `compoze_tick`);
- **the update-only rule for core calls** — the ledger is mutated ONLY
  from `update`. The `onSync` listener publishes only: it appends a
  formatted log line and sets a dirty flag, never calling back into the
  ledger or into compoze. Direct Zig usage has no lock to deadlock on,
  but lib.zig's exported surface fires listeners while holding the
  object's non-recursive lock — keeping the publish-only contract here
  means this file stays correct verbatim if it ever moves behind the
  C ABI (compare the `g_idle_add` workaround `main.c` needs for the
  same reason).

## Line count vs the hand-written GTK4 shell

| | lines |
|---|---|
| `linux-gtk/main.c` (GTK4, one platform) | 473 |
| `view.zig` + `app.zig` (every compoze host) | 499 |
| — of which `view.zig` (the whole UI) | 140 |

Roughly the same size — but `main.c` is one platform's shell and contains
no domain-independent logic you can reuse, while `app.zig` is mostly
domain/state plumbing shared by every host and `view.zig` (140 lines) is
the entire UI for all of them. Each additional platform costs the GTK
number again in C/Swift/Kotlin; here it costs zero.

## Verified vs not

Verified (headless, real everything):
- `fmt.zig` unit tests: parse/format round-trips, rejection cases;
- `app_test.zig` drives the REAL app through `compoze.Runtime`, applies
  every emitted op buffer to the `compoze.MockTree` oracle (which
  validates every protocol rule), and cross-checks the oracle against
  the retained tree after every stage: mount shape, add-people flow,
  expense + balance/log updates, the pick-someone and bad-amount
  validation paths, async settle (disabled button → tick → receipt),
  and the AlreadySettled second settle.

Not verified here:
- pixels — no adapter is exercised; wiring this app into the GTK/DOM
  adapters is host work, not app work;
- focus/IME behavior of real text fields (protocol-level only);
- multi-frame interleavings other than the ones the test drives.
