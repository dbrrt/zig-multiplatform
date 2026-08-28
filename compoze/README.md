# compoze — a dead-simple multiplatform UI library

You write one Zig function, `view(state) -> tree`, over a closed
vocabulary of 10 node kinds. compoze rebuilds that tree every frame,
diffs it against the retained tree, and hands the host a flat byte buffer
of mutation ops. A thin per-platform adapter — a few hundred lines, not a
framework — applies those ops to REAL native widgets: GTK4 widgets on
Linux, DOM elements on the web. No pixel renderer, no codegen step, no
IDL. The core is pure Zig, compiles for every row of the ZMP matrix, and
is fully tested with no platform in the picture (130/130).

Three architectural choices, each picked because it is the simple one:

- **Runtime tree + thin native adapters** (the React Native shape, minus
  the bridge complexity): an adapter maps 10 node kinds onto native
  widgets and is done. Codegen would need a compiler step per platform; a
  pixel renderer would need a layout engine, font stack, and a11y layer
  compoze deliberately does not have.
- **Rebuild + diff** (the Elm shape): no dirty flags, no fine-grained
  subscriptions, no compiler plugin. `tick()` always rebuilds and diffs,
  and an unchanged frame provably emits **zero ops** (tested), so a 50 ms
  host pump costs microseconds when idle. Dead simple over clever.
- **Pull-only protocol**: the host calls in and reads bytes out; compoze
  never invokes a host callback, ever. This is not aesthetics — the
  ledger's callback ABI fires listeners while `lib.zig` holds the
  handle's non-recursive lock across the whole exported call, and that
  deadlocked a real host on day one (the GTK shell's listener queried the
  core it was called from; see the root README). And a wasm host cannot
  supply C function pointers at all. Pull-only closes both by
  construction: there is no re-entrancy rule for adapter authors because
  there is no re-entrancy.

## The vocabulary

10 kinds, closed. Props and defaults are the source of truth in
`core/node.zig` — **a prop at its default value is NOT sent on
`create_node`**, so a host must initialize widgets to these defaults.

| kind | props (default) | events |
|---|---|---|
| `column` (0) | `spacing: i64 (6)`, `padding: i64 (0)` | — |
| `row` (1) | `spacing: i64 (6)`, `padding: i64 (0)` | — |
| `scroll` (2) | — | — |
| `section` (3) | `title: str ("")` | — |
| `text` (4) | `value: str ("")`, `style: int (0=body; 1=heading 2=mono 3=err 4=muted)` | — |
| `button` (5) | `label: str ("")`, `enabled: bool (true)`, `tone: int (0=normal; 1=primary 2=destructive)` | `click` |
| `text_field` (6) | `value: str ("")`, `placeholder: str ("")`, `keyboard: int (0=text; 1=decimal 2=integer)`, `enabled: bool (true)` | `text_changed`, `submit` |
| `toggle` (7) | `label: str ("")`, `checked: bool (false)`, `enabled: bool (true)` | `toggled` |
| `select` (8) | `selected_id: str ("")`, `enabled: bool (true)` | `selection_changed` |
| `option` (9) | `option_id: str ("")`, `label: str ("")` | — |

Every kind also has a `key` (stable identity among siblings, for the
differ — never a prop op) and the interactive kinds carry `?Msg` handler
props (`on_click`, `on_change`, `on_submit`, `on_toggle`, `on_select`)
that never cross the wire.

Three platform divergences are resolved here, in the vocabulary, so they
never reach the wire:

- **There is no `error_text` kind.** It is `text` with `.style = .err`.
  The `TextStyle` enum plus the button `tone` and container `padding`
  props (abi v2) are the entire styling surface — semantic tokens, never
  raw colors: GTK maps them to CSS classes and margins, SwiftUI/UIKit to
  a `foregroundStyle`/button configuration/layout margins.
- **There is no numeric-input kind.** It is `text_field` with
  `.keyboard = .decimal` (or `.integer`) and the app parses the string.
  GtkSpinButton's range/step/commit model has no SwiftUI counterpart, so
  it doesn't get to define the contract.
- **`select` takes `option` children, not an options-list prop**, so
  options get keys and diffing for free — and the selection crosses the
  wire as a stable `option_id` string, **never an index**. GtkDropDown is
  index-based; that is the adapter's problem. Indexes break on reorder.

## The wire protocol

The only thing that crosses from compoze to a host is one buffer per
drain:

```
offset 0                16                    16 + op_count*32
       +----------------+---------------------+------------------+
       | header (16 B)  | op_count × 32 B ops | UTF-8 string blob|
       +----------------+---------------------+------------------+
header:  magic "CPZ1" (0x315A5043 LE) | op_count | ops_off (16) | blob_off
```

Strings are addressed by `(str_off, str_len)` **from the start of the
buffer** and are **NOT NUL-terminated**: `g_strndup`, `"%.*s"`,
`TextDecoder.decode` — never `strcpy`. The buffer has no alignment
guarantee: `memcpy` each record out, don't cast (`compoze_op_at` in the
header does this for you).

The op record is 32 bytes, every field fixed-width little-endian:

| opcode | fields used |
|---|---|
| `create_node` (1) | `node`; `key` = the node **kind** |
| `destroy_node` (2) | `node`; recursive |
| `insert_child` (3) | `parent`, `node`, `index` |
| `remove_child` (4) | `parent`, `node` |
| `set_prop_str` (5) | `node`, `key` = prop key, `str_off`/`str_len` |
| `set_prop_int` (6) | `node`, `key`, `ival` |
| `set_prop_bool` (7) | `node`, `key`, `ival` in {0,1} |
| `set_root` (8) | `node`: attach to the window/root container |
| `move_child` (11) | `parent`, `node`, `index`; same-parent reorder (abi v2) |

Five rules a host must follow — the Zig test oracle enforces all of them
literally, so the stream is guaranteed well-formed:

1. `create_node` (plus its `set_prop_*`s) arrives **before** any op that
   references the node.
2. `insert_child`'s index is into the host's child list **as of that
   point in the stream** — apply ops strictly in order and plain
   list-insert semantics are correct.
3. `destroy_node` is **recursive** (drop the whole subtree) and arrives
   only after the node was detached (`remove_child`, or re-rooted away).
4. `move_child` is **same-parent only**, its `index` is against the child
   list **after** the node's own removal (so remove-then-insert semantics
   are correct), and the host must keep the **same native widget
   instance** — preserving its state (focus, caret, scroll) is the op's
   entire contract vs remove+insert.
5. Strings are not NUL-terminated (above).

The drain contract:

```c
if (compoze_dispatch_event(h, node, kind, text, len, ival)) {
    uint32_t n = compoze_ops_len(h);
    const uint8_t *buf = compoze_ops_ptr(h);
    /* decode and apply ALL n ops, in order */
    compoze_ops_consume(h);
}
```

The pointer is valid only until the **next** compoze call on this handle
— apply, then consume, before calling back in. On wasm, any call may grow
memory and detach cached array views, so re-read the memory buffer every
drain.

Why no pointers in the record: this repo already shipped the bug this
prevents. An early ABI passed a pointer-bearing wire struct whose layout
differed between wasm32 (4-byte pointers) and every 64-bit target — it
silently read garbage on one target (see the `zmp_handle` comment in
`zmp_abi.h`). An op record with only fixed-width integers is
byte-identical everywhere, so the C header, the JS DataView decoder, and
the Zig encoder share one offset table, and that bug class is closed by
construction — `core/ops.zig` comptime-asserts the layout on every
compilation, including the wasm32 build.

## Events

Five kinds, host → compoze, as plain integers:

| kind | source | payload |
|---|---|---|
| `click` (0) | button | — |
| `text_changed` (1) | text_field | `text` = the new value |
| `submit` (2) | text_field | Enter / GTK "activate" |
| `toggled` (3) | toggle | `ival` = 0\|1 |
| `selection_changed` (4) | select | `text` = the chosen `option_id` |

The split that keeps `Msg` a plain enum: the **message** says which
handler fired; the **`compoze.Event` payload** carries what the host
observed (`"alice"`, `"12.50"`, `true`). `Msg` variants never carry data
— `checkAppContract` rejects a non-enum `Msg` at compile time — because
the data was never the app's to begin with; it is what the host saw, and
it arrives on the event. Payload slices are borrowed from the host for
the duration of `update` only: copy what you keep.

`Event.node_key` is the fired node's own key, so N sibling widgets can
share one handler: every split-toggle sends `.split_toggled`, and
`node_key` says which person's toggle it was.

`compoze_dispatch_event(handle, node_id, kind, text_ptr, text_len, ival)`
runs the full update → view → diff cycle **synchronously** and returns
true when ops are pending. A stale node id or a node with no handler for
that kind is a no-op (tested) — a host never needs to worry about racing
a destroy.

## The app contract

Six declarations, checked by `comptime { compoze.checkAppContract(App); }`
so a missing one is a named compile error:

```zig
pub const Msg = enum { ... };            // plain enum, no payloads
pub const State = struct { ... };        // ONE state struct per app
pub fn init(alloc: std.mem.Allocator) !State
pub fn deinit(state: *State) void
pub fn update(state: *State, msg: Msg, ev: compoze.Event) void
pub fn view(c: *compoze.Ctx(Msg), state: *const State) compoze.Node(Msg)
```

Plus an optional `pub fn tickHook(state: *State) void`, run at the top of
every `compoze_tick` — where an app drains its own async work (the ledger
demo pumps its EventLoop there).

The reference app, `examples/counter/app.zig`, complete:

```zig
const std = @import("std");
const compoze = @import("compoze");

pub const Msg = enum { increment };

pub const State = struct {
    count: u32 = 0,
};

pub fn init(alloc: std.mem.Allocator) !State {
    _ = alloc;
    return .{};
}

pub fn deinit(state: *State) void {
    _ = state;
}

pub fn update(state: *State, msg: Msg, ev: compoze.Event) void {
    _ = ev;
    switch (msg) {
        .increment => state.count += 1,
    }
}

pub fn view(c: *compoze.Ctx(Msg), state: *const State) compoze.Node(Msg) {
    return c.column(.{ .spacing = 12 }, &.{
        c.text(.{ .value = c.fmt("count: {d}", .{state.count}), .style = .heading }),
        c.button(.{ .label = "+1", .on_click = .increment }),
    });
}
```

Builders deep-copy every string prop, key, and children slice into the
frame arena — which is what makes `&.{ ... }` child literals and
state-borrowed strings safe across frames. (Same bug class as
`ledger.zig`'s old `addPerson` storing caller slices; see `core/ctx.zig`.)

## Testing

`zig build test` runs the whole core with no GUI and no platform:

- **Exact-op table tests** (`core/diff_fuzz.zig`): the readable spec of
  the differ — each scenario asserts the exact op sequence emitted.
- **The fuzz invariant**: 300 seeded random frame sequences asserting
  `apply(diff(A, B))` onto a tree holding A yields **exactly** B — where
  the applier is `MockTree` (`core/model.zig`), an oracle written before
  and independently of the differ that validates every op precondition
  (create-before-reference, no destroy-while-attached, index bounds,
  string ranges) and errors on any violation. Independent authorship is
  the point: a diff bug cannot hide behind a matching apply bug. This
  invariant caught a real one — destroying the old root before re-rooting,
  a protocol violation — on seed 0.
- **The headless counter** (`core/runtime.zig`): mount, click three
  times, and both the retained tree and the oracle agree the text reads
  "count: 3"; plus zero-ops-on-unchanged-frame, stale-event no-ops, and a
  200-tick steady-state memory check.

`MockTree` is exported (`compoze.MockTree`) precisely so app test suites
can do the same: apply your app's real op buffers to an in-memory tree
and assert structure with no GUI. The counter's own test in
`examples/counter/app.zig` is the pattern.

## What v0 does NOT do

- **No layout engine beyond native stacks.** `column`/`row`/`spacing` map
  to whatever the platform's stack container does. Two adapters will NOT
  be pixel-identical, and compoze does not promise it.
- **No styling beyond semantic tokens** — `TextStyle` (5 values incl.
  `muted`), button `tone` (normal/primary/destructive), and container
  `padding` (abi v2). Still no raw colors, no fonts, no themes: every
  token names an intent, and each adapter renders it natively.
- **No animation, no gestures, no focus management, no a11y** beyond what
  native widgets give for free (which, to be fair, is why the adapters
  target native widgets).
- ~~No `move_child`~~ — **since abi v2, keyed reorders emit `move_child`
  (opcode 11)** and the moved widget instance survives with its state.
  What each adapter preserves: GTK4 boxes keep focus and caret
  (`gtk_box_reorder_child_after` never unparents); the DOM keeps
  everything under `moveBefore` (Chrome 133+) and everything but focus
  under the `insertBefore` fallback; UIKit keeps first-responder status
  (`insertArrangedSubview` moves in place); GtkListBox rows and Android
  Views survive re-insertion but may drop focus. The explorer's "keyed
  reorder (rotate)" story is the live demo: type, rotate, the text and
  caret stay.
- **No virtualization.** A 10,000-row list creates 10,000 nodes.
- **No components, no local state, no memoization.** One `view` function,
  one `State`. If your view is expensive, that is your problem to
  restructure — v0 will not hide it from you.
- The GTK4 and web adapters live in `adapters/`, fully wired and tested.
  An iOS/UIKit adapter (`adapters/uikit/`) is sketched: its Swift decode
  layer compiles and runs against the real core on this host
  (`zig build compoze-swift-test`), but the UIKit widget-mapping code
  needs a device or simulator to actually exercise (`adapters/uikit/
  README.md`). An Android adapter (`adapters/android/`) is sketched one
  notch further out: its JNI bridge and Java decode layer compile and
  run here too (`zig build compoze-android-test`, against a host-built
  `.so`, no NDK), but `CompozeAndroidView.kt` — unlike the UIKit
  file — has not been looked at by any compiler at all, since this host
  has no `kotlinc` (`adapters/android/README.md`).

## Adapter-author guide (one screen)

Startup, before anything else:

```c
assert(compoze_abi_version() == 1);
assert(compoze_op_record_size() == 32);
```

Then: `compoze_init(&h)`, `compoze_mount(h)`, drain. Drain =
`compoze_ops_len` / `compoze_ops_ptr`, apply **all** ops **in order**,
`compoze_ops_consume` — the pointer is dead after any other compoze call.
Wire user input to `compoze_dispatch_event` and drain when it returns
true. Pump `compoze_tick` periodically (the ledger hosts use 50 ms);
unchanged frames return false and cost microseconds.

The application rules, restated: creates precede references;
`insert_child` indices are against your child list as of that point in
the stream, so plain in-order list-insert is correct; `destroy_node` is
recursive and arrives only post-detach; strings are `(off, len)` from
buffer start, never NUL-terminated. Keep one `id -> widget` map; that is
the whole adapter state.

The two pitfalls every retained-widget toolkit sets up (both are
GTK-class, meaning GTK makes them easy to hit, but any toolkit with
change signals has them):

1. **Programmatic-set signal feedback.** Applying `set_prop_str value` to
   an entry, or `set_prop_bool checked` to a switch, fires the toolkit's
   own "changed" signal — which your handler dutifully reports back as an
   event, which re-runs update/view/diff, at best wasting a frame and at
   worst looping. Block or disconnect your signal handlers while applying
   ops (GTK: `g_signal_handler_block` around the setter).
2. **Controlled-input caret preservation.** A `text_field`'s value is
   owned by the app: every keystroke round-trips as `text_changed` →
   update → diff, and if the app kept the text, a `set_prop_str value`
   comes back carrying the same string. Naively resetting the buffer
   moves the caret to position 0 on every keystroke. Compare first and
   skip the set when the text is already equal; when the app genuinely
   rewrote the text, restore the caret as sensibly as you can.

A JS host stages event text into wasm memory through
`compoze_alloc`/`compoze_free`; a native host passes pointers directly.
compoze never calls you back, so apply ops whenever suits your main loop
— there is no re-entrancy to defend against.
