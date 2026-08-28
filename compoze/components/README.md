# The compoze component kit

Reusable UI components as pure Zig functions over compoze's 10 primitive
node kinds, plus a story catalog, browsed in a Storybook-lite **component
explorer** that is itself a compoze app.

## Consistency, precisely

Every component here is consistent across desktop (GTK4), web, and any
future adapter **by construction, not by effort**: a composite is a pure
function returning a tree of primitives, and the primitives' mappings are
the verified part of each adapter. There is no per-platform component
code anywhere in this directory — nothing to drift.

"Mobile" is the web page at phone width: `explorer.html` carries the
responsive rules (below 640px every row stacks), verified in Chrome at a
390px viewport. Native iOS/Android adapters remain future work.

## The kit (`kit.zig`)

| component | built from | one-line contract |
|---|---|---|
| `card` | section | the titled container |
| `labeledField` | text + text_field | caption (`.muted`, abi v2) above an input |
| `selectField` | text + select/option | caption (`.muted`) above a single-select; options by stable id |
| `toggleGroup` | column of toggles | keyed toggles sharing one handler (`Event.node_key` says which) |
| `buttonRow` | row of buttons | keyed actions; each `Action` carries a `tone` (normal/primary/destructive, abi v2) |
| `keyValueList` | rows of text+mono text | label/value pairs |
| `stat` | heading + body text | one big number with a caption |
| `badge` | styled text | status marker; its own `BadgeTone` set maps onto TextStyle (distinct from the button-emphasis `compoze.Tone`) |
| `listItem` | row of text+mono text | title left, detail right |
| `emptyState` | mono text | what an empty list says |
| `toolbar` | row: heading + buttons | a titled action bar |

One rule the kit had to learn (from the framework's own debug assertion,
during the explorer's first headless run): **within one parent, siblings
are all-keyed or all-unkeyed.** A composite that keys its control must
key its caption too — `labeledField`/`selectField` derive `<key>!label`.

## The explorer (`../explorer/`)

Left: one nav button per catalog entry (the selected one rendered
disabled — the "you are here" marker with zero styling vocabulary
spent). Right: every story of the selected component, stacked, then the
**Actions** pane: every event an interactive story fires is logged as
`<node key>: <detail>` — Storybook's actions log. Interactive stories
share one Env (a text value, two flags, a selection), so typing, toggling
and selecting genuinely work on every platform.

Run it:

```
just compoze-explorer                # native GTK4 window
just compoze-web-serve               # then open http://localhost:8731/explorer.html
```

## Adding a component

1. One function in `kit.zig` (+ a shape test at the bottom of the file).
2. One `Entry` with at least one story in `stories.zig`.

That is all: the explorer discovers it from the catalog, and the
explorer's headless test (`../explorer/explorer_test.zig`, part of
`zig build test`) automatically clicks through it and validates every
resulting frame against the MockTree oracle — the catalog sweep doubles
as a kitchen-sink test of the whole vocabulary. `stories.zig`'s own test
fails if a component has no story.

## What is verified, and where

- `zig build test`: every kit component's subtree shape; the catalog
  count; the explorer clicking through the entire catalog with every
  frame oracle-validated; interactive stories updating state and the log.
- Live GTK4 (nested X server, xdotool): the explorer renders, per-
  keystroke events land in the Actions log with the caret intact, nav
  switching works, the badge error tone is genuinely red.
- Live Chrome: the same assertions on the DOM, plus the phone-width check
  (390px viewport → the media query fires, the layout stacks, no
  horizontal overflow).

Not verified: pixel fidelity between platforms (compoze has no layout
engine and does not promise it) and native mobile.
