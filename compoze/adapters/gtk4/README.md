# compoze GTK4 adapter

The app-agnostic Linux adapter: consumes the compoze op stream
(`../../abi/compoze_abi.h`, asserted at attach: record size 32, abi
version 2) and maintains a registry of GTK4 widgets keyed by node id. A
host needs three calls: `compoze_gtk_attach(handle, window)` (applies
already-pending mount ops), `compoze_gtk_pump(adapter)` from a ~50 ms
GLib timeout (drives `compoze_tick`), `compoze_gtk_detach(adapter)` at
teardown. Input is internal: the adapter connects GTK signals itself and
feeds `compoze_dispatch_event`, applying resulting ops synchronously.
`compoze_gtk_dump_tree(adapter, FILE*)` prints an indented kind+props
tree for e2e assertions.

## Widget mapping

| compoze kind | GTK4 | notes |
|---|---|---|
| `column` | `GtkBox` vertical | `spacing` prop (default 6); `padding` (abi v2) via `gtk_widget_set_margin_*` — GTK4 has no widget padding API, margins inset the box in its slot |
| `row` | `GtkBox` horizontal | same |
| `scroll` | `GtkScrolledWindow{vexpand}` wrapping `GtkListBox(SELECTION_NONE)` | children go into rows **we** create (`GtkListBoxRow`, activatable off) — never GtkListBox's implicit row wrapping, else `remove_child` can't find the row |
| `section` | `GtkFrame(title)` wrapping `GtkBox(vertical, 6)` with 6px margins | the ledger shell's proven `titled_frame()` shape |
| `text` | `GtkLabel` xalign 0, wrap on | `style`: 1=heading→`title-2`, 2=mono→`monospace`, 3=err→`error`, 4=muted→`dim-label` CSS class |
| `button` | `GtkButton` | `clicked` → `CLICK`; `tone` (abi v2): 1=primary→`suggested-action`, 2=destructive→`destructive-action` class, swap-exclusive |
| `text_field` | `GtkEntry` hexpand | `changed` → `TEXT_CHANGED`, `activate` → `SUBMIT`; `keyboard` → input purpose (1=NUMBER, 2=DIGITS) |
| `toggle` | `GtkCheckButton` | `toggled` → `TOGGLED` ival 0/1 |
| `select` | `GtkDropDown` over `GtkStringList` | `notify::selected` → `SELECTION_CHANGED` with the stable option_id as text; `GTK_INVALID_LIST_POSITION` ignored |
| `option` | **no widget** | data-only registry entry; routed to the parent select (below) |

`enabled` → `gtk_widget_set_sensitive` on any kind carrying it.

## The GtkBox no-insert-at-index finding

`insert_child` carries an index into the host's child list as of that
point in the stream, but GtkBox has no insert-at-index API — only
`gtk_box_insert_child_after(box, child, sibling)`. So the adapter keeps
its **own** ordered child vector (`GPtrArray` of node ids) per node and
resolves `sibling` as the outer widget of `children[index-1]` (NULL =
prepend). Ordering is load-bearing: insert into GTK **first**, then
insert into the vector — the other way around, `children[index-1]`
resolves to the node currently being inserted. GtkListBox parents use
`gtk_list_box_insert(list, row, index)` directly. `destroy_node`
recursion also walks this vector, never GTK's widget tree.

## move_child (abi v2)

Same-parent reorder, wire index post-removal. GtkBox parents use
`gtk_box_reorder_child_after` — it never unparents, so **focus and caret
survive** (the op's whole point). GtkListBox has no reorder API: the
adapter refs the row, `gtk_list_box_remove` + `gtk_list_box_insert` — the
row and wrapped widget instance survive (entry text intact) but keyboard
focus may drop across the unparent. select/option children are data-only,
so the model rebuild *is* the move. As with insert, the sibling resolves
from the adapter's own child vector, spliced **before** resolution so
`children[index-1]` is the true post-removal predecessor.

## The two mandatory guards

1. **Signal blocking around every programmatic write.**
   `set_active`, `set_selected`, `set_text`, and the string-list splice
   all re-fire their change signal. Unblocked, applying the app's own
   state change dispatches a phantom event back into the core from
   inside apply — an infinite host→core→host feedback loop. Every such
   write is wrapped in `g_signal_handler_block`/`unblock` over the
   node's recorded handler ids.
2. **GtkEntry compare-and-skip + cursor save/restore.** A controlled
   input echoes each keystroke back as a `value` set_prop. Rewriting the
   identical text resets the caret to position 0 on every keystroke, so
   the adapter compares `gtk_editable_get_text` first and skips when
   equal; on a genuine change it saves and restores the cursor position.

There is additionally a re-entrancy guard (`applying` flag): any signal
that fires mid-apply is dropped, because the drained op buffer pointer
is invalid after any other compoze call on the handle.

## Option routing

`select` takes `option` children on the wire, but GtkDropDown is
model-driven and index-based. Option nodes therefore get no widget: they
live in the registry as data-only records (kind, label, option_id), and
every option-affecting op (insert, remove, label or option_id set_prop)
rebuilds the parent select's `GtkStringList` plus a parallel owned
`option_ids` array translating stable option_id ⇄ dropdown index. The
rebuild splices with signals blocked, then re-asserts the app's desired
`selected_id` (unknown/empty id ⇒ `GTK_INVALID_LIST_POSITION`).
`SELECTION_CHANGED` crosses back with `option_ids[index]` as text — an
index never touches the wire in either direction.

## Memory

The adapter takes `g_object_ref_sink` on every widget it creates and a
ref on each select's model, so a node record outlives GTK's unparent
(remove_child) until `destroy_node` frees it: disconnect handlers, unref
widget/model, free option_id strings and the child vector. The op stream
guarantees remove-before-destroy.

## Verified vs not

**Verified:** `gcc -fsyntax-only -std=c11 -Wall -Wextra` against GTK4
headers passes clean for the adapter and the counter host; the design
follows the op-application rules in `compoze_abi.h` (which the Zig test
oracle enforces on the producing side, 130/130).

**Not verified:** no compiled/linked binary has run yet — runtime
behavior (real clicks, list insert ordering under churn, dropdown
selection re-assertion, entry caret behavior, leak-freedom under
valgrind) awaits the build wiring and an e2e run of the counter host.
