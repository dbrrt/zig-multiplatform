# compoze web/DOM adapter

A zero-dependency ES module (`compoze-dom.mjs`) that consumes the compoze op
protocol (source of truth: `compoze/abi/compoze_abi.h`) and applies it to DOM
elements. No bundler, no TypeScript — the browser loads it as a bare module,
and the test rig runs it under bare `node --test` against a hand-written fake
DOM.

## Node kind -> DOM mapping

| kind (wire)     | outer element               | inner (children go here) | control (props/events)  | notes |
|-----------------|-----------------------------|--------------------------|--------------------------|-------|
| 0 column        | `div.cz-column`             | outer                    | outer                    | flex column; `spacing` -> inline `gap` (default 6px via CSS); `padding` (abi v2) -> inline `padding` (default 0) |
| 1 row           | `div.cz-row`                | outer                    | outer                    | flex row |
| 2 scroll        | `div.cz-scroll`             | outer                    | outer                    | `overflow-y: auto; max-height: 16rem` (CSS) |
| 3 section       | `fieldset.cz-section`       | `div.cz-body`            | `legend` (`title` prop)  | |
| 4 text          | `div.cz-text`               | outer                    | outer                    | `style` prop: 1 -> `.cz-heading`, 2 -> `.cz-mono`, 3 -> `.cz-err`, 4 -> `.cz-muted` (swap-exclusive) |
| 5 button        | `button`                    | outer                    | outer                    | `label` -> textContent; `enabled` -> `!disabled`; `tone` (abi v2): 1 -> `.cz-primary`, 2 -> `.cz-destructive`; click -> event 0 |
| 6 text_field    | `input[type=text]`          | outer                    | outer                    | `value` guarded (`if (el.value !== s)` — equal reassignment moves the caret); `keyboard` 1 -> `inputmode=decimal`, 2 -> `numeric`; `input` -> event 1, Enter keydown -> event 2 |
| 7 toggle        | `label.cz-toggle`           | the `span` (label text)  | `input[type=checkbox]`   | checkbox `change` -> event 3 with ival 0/1 |
| 8 select        | `select`                    | outer                    | outer                    | `selected_id` -> `select.value` (re-asserted after each option insert, since the prop can precede the options); `change` -> event 4 with `select.value` |
| 9 option        | `option`                    | outer                    | outer                    | `option_id` -> `value`, `label` -> textContent |

Every **outer** element gets `el.dataset.czId = String(nodeId)` (the browser
check asserts on it). Defaults are never sent on create (`enabled=true`,
`spacing=6`, `style=0/body`, `checked=false`, empty strings) — the CSS in
`index.html` supplies the visual defaults; fresh elements already match the
boolean ones.

## move_child (abi v2)

Same-parent reorder, wire index post-removal. The adapter uses
`Element.moveBefore()` when the browser has it (Chrome 133+ — an atomic
move preserving focus, selection, and iframe state) and falls back to
`insertBefore` of the still-attached element (identity, input value, and
scroll offsets survive; focus may blur). The reference element is
resolved against the child list with the moved element filtered out —
that filtered view *is* the post-removal list the wire index addresses.

## The fresh-DataView rule

A **fresh** `DataView` over `exports.memory.buffer` is constructed on **every**
drain, and every string `Uint8Array` is built at decode time. Any wasm call
may `memory.grow`, which **detaches** all existing ArrayBuffer views — a
cached view silently reads garbage afterward. The repo shipped a real bug of
this class; never cache views over wasm memory across calls. The same rule
applies to event marshalling: the staging `Uint8Array` is created *after*
`compoze_alloc` (which itself may grow memory).

## Op decode offsets (little-endian throughout)

Header (16 bytes at buffer start): `magic u32 @0` (must be `0x315A5043`
"CPZ1"), `op_count u32 @4`, `ops_off u32 @8` (always 16), `blob_off u32 @12`.

Op record (32 bytes, pointer-free):

| field   | type | offset |
|---------|------|--------|
| opcode  | u16  | 0      |
| key     | u16  | 2 (prop key; **node kind** for create_node) |
| node    | u32  | 4      |
| parent  | u32  | 8      |
| index   | u32  | 12     |
| ival    | i64  | 16 (`getBigInt64`) |
| str_off | u32  | 24 (from **buffer start**) |
| str_len | u32  | 28     |

Strings are **not** NUL-terminated: `TextDecoder` over
`new Uint8Array(memory.buffer, opsPtr + str_off, str_len)`.

Application rules honored (per the ABI header): all ops applied in order,
then `compoze_ops_consume`; `insert_child`'s index is into the host child
list *as of that point in the stream*; `destroy_node` drops the whole
registry subtree recursively (DOM listeners die with their elements);
`set_root` appends to the host container. Startup asserts:
`compoze_op_record_size() === 32` and `compoze_abi_version() === 1`.

`compoze_handle` is a u64 and `ival` an i64 — both cross the JS/wasm boundary
as `BigInt`.

## The fake-DOM contract

`test/fake-dom.mjs` implements exactly the DOM surface the adapter touches —
the method list in its header comment **is the adapter's DOM contract**:
`document.createElement`; element `tagName`, `textContent` (setting clears
children), `className`, `classList.add/remove/contains`, `children`,
`parentNode`, `value`, `checked`, `disabled`, `placeholder`, `type`,
`dataset`, `style`, `appendChild`, `insertBefore(node, refOrNull)`,
`removeChild`, `remove`, `setAttribute`/`getAttribute`, `addEventListener`;
plus a test-only `fire(el, type, eventInit)`. If the adapter grows a new DOM
dependency it must be added there, or the test rig proves nothing.

## Running

Browser (needs `compoze_counter.wasm` next to `index.html`, or served from a
dir containing both):

```sh
# copy/serve the built wasm alongside this dir's files, e.g.:
node tools/compoze/serve.mjs zig-out/compoze-web 8080
# then open http://localhost:8080/
```

Node test rig:

```sh
node --test compoze/adapters/web/test/dom-adapter.test.mjs
```

The wasm-backed tests load `zig-out/compoze-web/compoze_counter.wasm` and
**skip with a message** when the artifact is not built; the fake-DOM
self-tests always run.

## Verified vs not

- **Verified**: `node --check` on all `.mjs`; fake-DOM self-tests
  (insertBefore positions, removeChild, textContent-clears-children,
  listener fire, classList) run green under `node --test`.
- **Not verified here**: the wasm-backed tests (the `compoze_counter.wasm`
  artifact was not built in this workspace at authoring time — they are
  written to skip gracefully) and the live-browser path (`index.html` +
  `serve.mjs`), which needs the built wasm served alongside the page.
