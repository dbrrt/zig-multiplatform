# compoze UIKit adapter (iOS)

The iOS counterpart of `../gtk4/compoze_gtk.c` and `../web/compoze-dom.mjs`:
consumes the compoze op stream and maintains a registry of real UIKit
views keyed by node id. Split into two files for a reason that matters on
this repo's Linux host:

| file | needs | verified how |
|---|---|---|
| `CompozeCore.swift` | Foundation only | **compiles and runs** here: `zig build compoze-swift-test` links it against a real (PIC) `libcompoze_counter_pic.a` and drives `Verify.swift` — mount, three clicks, drain, assert `"count: 3"`, same story `core/runtime.zig`'s headless counter test tells natively |
| `LinkSmoke.swift` | Foundation only | **compiles and runs**, three times: `zig build compoze-swift-test` also links `CompozeCore.swift` + this file against each of `libcompoze_{counter,ledger,explorer}_pic.a` in turn (`compoze-<name>-swift-smoke-test`) — since the decode layer is app-agnostic (fixed C symbol names, no per-app types), this is what proves it links and mounts against all three apps, not just the counter `Verify.swift` exercises in detail |
| `CompozeUIKit.swift` | `import UIKit` (Apple SDK) | **parse only**: `zig build compoze-swift-sample` runs `swiftc -parse`, same as the ledger sample's `ContentView.swift` — syntax-checked, never type-checked or compiled, because no Apple SDK exists on this host |
| `Sample/CompozeViewController.swift`, `Sample/Compoze{Counter,Ledger,Explorer}App.swift` | `import UIKit`/`SwiftUI` | same parse-only status — a reusable `UIViewController` (and shared `CompozeHostView` SwiftUI wrapper) plus one `App` entry per demo, screen-for-screen the same three demos as the GTK4 `demos` loop (`examples/counter/host_gtk`, `examples/ledger-ui/host_gtk`, `explorer/host_gtk`) and the wasm/DOM adapter's three pages. Which app runs is a link-time decision (which PIC static lib an Xcode target links against) — the Swift source is identical across all three. |

`CompozeCore.swift` decodes the wire format byte-for-byte the way
`compoze_op_at()` and the JS DataView decoder do (little-endian reads at
fixed offsets, no aligned struct cast — the buffer carries no alignment
guarantee) and hands `CompozeUIKit` an owned `[CompozeOp]` array, already
past the "valid only until the next compoze call" pointer-lifetime rule.
Anything a real device build would do with the op stream, `Verify.swift`
already exercises identically up through decode; only the view-mutation
switch in `CompozeUIKit.swift` is unverified by a compiler.

## Widget mapping

| compoze kind | UIKit | notes |
|---|---|---|
| `column` / `row` | `UIStackView` (`.vertical`/`.horizontal`) | `spacing` prop (default 6); `padding` (abi v2) -> `isLayoutMarginsRelativeArrangement` + `layoutMargins` |
| `scroll` | `UIScrollView` wrapping a vertical `UIStackView` | stack pinned to `contentLayoutGuide`, width pinned to `frameLayoutGuide` — grows down only, exactly what compoze's one `scroll` kind needs |
| `section` | a bordered `UIStackView`: title `UILabel` over a content `UIStackView(vertical, 6)` | UIKit has no GroupBox/GtkFrame; built by hand, same visual role as the GTK adapter's `titled_frame()` |
| `text` | `UILabel`, `numberOfLines = 0` | `style`: 1=heading→`.headline` font, 2=mono→monospaced system font, 3=err→`.systemRed`, 4=muted→`.secondaryLabel` |
| `button` | `UIButton(configuration: .plain())` | `.touchUpInside` → `CLICK`; `tone` (abi v2): 1=primary→`.borderedProminent()`, 2=destructive→`.tinted()`+systemRed — a whole configuration swap, title re-read first |
| `text_field` | `UITextField` | `.editingChanged` → `TEXT_CHANGED`, `.editingDidEndOnExit` → `SUBMIT`; `keyboard` → `.keyboardType` (1=`.decimalPad`, 2=`.numberPad`) |
| `toggle` | `UIStackView(horizontal)` of `[UILabel, UISwitch]` | UISwitch carries no label of its own, so the compound is the node's `outer`; `.valueChanged` → `TOGGLED` ival 0/1 |
| `select` | `UIButton` with `showsMenuAsPrimaryAction` + a `UIMenu` | menu items are the options; selecting one → `SELECTION_CHANGED` with the stable `option_id` as text |
| `option` | **no view** | data-only registry entry; routed to the parent select's menu, same as the GTK/DOM adapters route it into a dropdown model |

`enabled` → `.isEnabled` on whichever control kind carries it (button,
text field, the toggle's switch).

## move_child (abi v2)

Same-parent reorder, wire index post-removal. `insertArrangedSubview(_:at:)`
of an **already-arranged** subview moves it in place — UIStackView
documents this — so first-responder status and UITextField state survive.
The adapter deliberately never calls `removeArrangedSubview` first: that
is exactly the state-losing path move_child exists to avoid.

## The guard this platform does NOT need

GTK's `block_handlers`/`unblock_handlers` exists because
`gtk_editable_set_text`, `gtk_check_button_set_active`, and friends
**re-fire their own change signal** — an unblocked programmatic write
dispatches a phantom event back into the core from inside `apply`, an
infinite host→core→host loop. UIKit controls do not do this: setting
`.text =`, `.isOn =`, or `.selected =` never triggers the corresponding
`UIControl.Event` action. There is no equivalent guard in this file
because there is no feedback signal to guard against — a genuine platform
divergence, not an oversight.

## The guard that still applies

A controlled `UITextField`'s value round-trips as `TEXT_CHANGED` → update
→ a `value` set_prop carrying the same string back. Naively reassigning
`.text` on every echoed keystroke moves the caret to the end every time.
`setFieldValue` compares first and skips when equal; on a genuine change
it saves the caret offset (when the field is first responder) and
restores it after the write — the same shape as GTK's compare-and-skip,
minus the signal-blocking half.

## Option routing

`select` takes `option` children on the wire, but `UIMenu` is a snapshot
value type with no persistent index-addressable identity, so — same as
the GTK/DOM adapters — option nodes get no view. They live in the
registry as data-only records (label, `option_id`), and every
option-affecting op (insert, remove, a label or `option_id` set_prop)
rebuilds the parent select's `UIMenu` from the adapter's own child
vector (never UIKit state), marking the `UIAction` whose `option_id`
matches `selected_id` with `.state = .on` and setting the button's title
to that option's label (or a `"Select…"` placeholder when nothing
matches). `SELECTION_CHANGED` crosses back with the tapped action's
`option_id` as text — an index never touches the wire in either
direction.

## Lifecycle

```swift
let handle = CompozeHandle()
let adapter = CompozeUIKit(handle: handle, container: view) // `view` = your VC's view
handle.mount()                       // apply()s the pending mount frame inside init
let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
    adapter.pump()                   // drives compoze_tick, same 50 ms cadence as the GTK/iOS ledger hosts
}
// ... at teardown:
timer.invalidate()
adapter.detach()
```

`setRoot` pins the root node's view to `container.safeAreaLayoutGuide` via
Auto Layout — the UIKit analogue of `gtk_window_set_child`.

## What is verified, and where

- `zig build compoze-swift-test`: `CompozeCore.swift`'s decode layer,
  compiled and run against the real counter app's static library on this
  host — mount, click ×3, stale-event no-op, all through `CompozeHandle` —
  plus a link-and-mount smoke test against all three apps (counter,
  ledger-ui, explorer).
- `zig build compoze-swift-sample`: `CompozeUIKit.swift` and every
  `Sample/*.swift` file parse clean (`swiftc -parse`) — the widget-mapping
  and SwiftUI-hosting code is syntactically valid Swift against the real
  UIKit/SwiftUI API surface as Swift understands it without a linked SDK.

**Not verified:** anything that needs a device or simulator — real
renders, Auto Layout resolving to sane frames, taps landing, caret
behavior, `UIMenu` selection state rendering correctly, leak-freedom
under Instruments. Same gap the ledger's SwiftUI sample documents for
itself.
