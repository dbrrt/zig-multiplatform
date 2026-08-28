// compoze-dom.mjs — the compoze web/DOM adapter.
//
// Zero dependencies, plain ES module. Decodes the compoze op protocol
// (see compoze/abi/compoze_abi.h — that header is the source of truth)
// and applies it to real DOM elements. The document is injected so the
// Node test rig can pass a fake DOM: the browser passes
// globalThis.document, tests pass fake-dom.mjs. The full method surface
// the adapter uses on that document/elements is documented in
// test/fake-dom.mjs — THAT LIST IS THE ADAPTER'S DOM CONTRACT.
//
// Protocol facts encoded here (asserted where possible):
//   - header: 16 bytes { magic u32, op_count u32, ops_off u32, blob_off u32 }
//   - op: 32 bytes, pointer-free, all little-endian:
//       opcode u16 @0, key u16 @2, node u32 @4, parent u32 @8, index u32 @12,
//       ival i64 @16, str_off u32 @24, str_len u32 @28
//   - strings are NOT NUL-terminated; (str_off, str_len) from buffer start
//   - the ops pointer is invalid after ANY other compoze call: we decode
//     and apply everything, then compoze_ops_consume, before calling back in.

const MAGIC = 0x315a5043; // "CPZ1" little-endian
const OP_SIZE = 32;
const HEADER_SIZE = 16;

// opcodes (compoze_opcode)
const OP_CREATE_NODE = 1;
const OP_DESTROY_NODE = 2;
const OP_INSERT_CHILD = 3;
const OP_REMOVE_CHILD = 4;
const OP_SET_PROP_STR = 5;
const OP_SET_PROP_INT = 6;
const OP_SET_PROP_BOOL = 7;
const OP_SET_ROOT = 8;
const OP_MOVE_CHILD = 11; // abi v2: same-parent reorder, index post-removal

// node kinds (compoze_node_kind)
const KIND_COLUMN = 0;
const KIND_ROW = 1;
const KIND_SCROLL = 2;
const KIND_SECTION = 3;
const KIND_TEXT = 4;
const KIND_BUTTON = 5;
const KIND_TEXT_FIELD = 6;
const KIND_TOGGLE = 7;
const KIND_SELECT = 8;
const KIND_OPTION = 9;

// prop keys (compoze_prop_key)
const PROP_LABEL = 1;
const PROP_VALUE = 2;
const PROP_PLACEHOLDER = 3;
const PROP_TITLE = 4;
const PROP_CHECKED = 5;
const PROP_ENABLED = 6;
const PROP_SELECTED_ID = 7;
const PROP_OPTION_ID = 8;
const PROP_SPACING = 9;
const PROP_KEYBOARD = 10;
const PROP_STYLE = 11;
const PROP_PADDING = 12; // int: column, row — inset around the stack
const PROP_TONE = 13; // int: button; 0=normal 1=primary 2=destructive

// event kinds (compoze_event_kind)
const EV_CLICK = 0;
const EV_TEXT_CHANGED = 1;
const EV_SUBMIT = 2;
const EV_TOGGLED = 3;
const EV_SELECTION_CHANGED = 4;

const TEXT_STYLE_CLASSES = { 1: "cz-heading", 2: "cz-mono", 3: "cz-err", 4: "cz-muted" };
const TONE_CLASSES = { 1: "cz-primary", 2: "cz-destructive" };

export class DomAdapter {
  /**
   * @param {WebAssembly.Exports} wasmExports - the compoze wasm exports
   * @param {Element} rootElement - the host container (set_root targets it)
   * @param {bigint} handle - the compoze_handle (u64, so a BigInt)
   * @param {Document} doc - globalThis.document in the browser, the fake in tests
   */
  constructor(wasmExports, rootElement, handle, doc) {
    this.exports = wasmExports;
    this.root = rootElement;
    this.handle = typeof handle === "bigint" ? handle : BigInt(handle);
    this.doc = doc;
    // Startup asserts — see compoze_abi.h: a drifted record layout or a
    // protocol bump must fail loudly at construction, not corrupt the DOM.
    if (wasmExports.compoze_op_record_size() !== OP_SIZE) {
      throw new Error(
        `compoze_op_record_size() = ${wasmExports.compoze_op_record_size()}, expected ${OP_SIZE}`,
      );
    }
    if (wasmExports.compoze_abi_version() !== 2) {
      throw new Error(
        `compoze_abi_version() = ${wasmExports.compoze_abi_version()}, expected 2`,
      );
    }
    /** @type {Map<number, {kind:number, outer:Element, inner:Element, control:Element, childIds:number[], desiredValue?:string}>} */
    this.nodes = new Map();
    this.decoder = new TextDecoder();
    this.encoder = new TextEncoder();
  }

  // ---- frame cycle --------------------------------------------------------

  mount() {
    if (this.exports.compoze_mount(this.handle)) this.drain();
  }

  /** The host's periodic pump (the demo page calls it every 50 ms). */
  tick() {
    if (this.exports.compoze_tick(this.handle)) this.drain();
  }

  /**
   * Drain the pending op buffer and apply every op, in order, then consume.
   *
   * IMPORTANT: a FRESH DataView is constructed over exports.memory.buffer
   * on EVERY drain. Any wasm call may memory.grow, which DETACHES every
   * existing ArrayBuffer view — the repo shipped a real bug of this class
   * (a cached view over pre-grow memory reading zeros/garbage). Never
   * cache a DataView/Uint8Array over wasm memory across calls.
   */
  drain() {
    const ex = this.exports;
    for (;;) {
      const len = ex.compoze_ops_len(this.handle);
      if (len === 0) return;
      const base = ex.compoze_ops_ptr(this.handle);
      const dv = new DataView(ex.memory.buffer); // fresh — see comment above
      const magic = dv.getUint32(base, true);
      if (magic !== MAGIC) {
        throw new Error(
          `compoze op buffer bad magic 0x${magic.toString(16)}, expected 0x${MAGIC.toString(16)}`,
        );
      }
      const opCount = dv.getUint32(base + 4, true);
      const opsOff = dv.getUint32(base + 8, true); // always 16
      for (let i = 0; i < opCount; i++) {
        const o = base + opsOff + i * OP_SIZE;
        const opcode = dv.getUint16(o + 0, true);
        const key = dv.getUint16(o + 2, true);
        const node = dv.getUint32(o + 4, true);
        const parent = dv.getUint32(o + 8, true);
        const index = dv.getUint32(o + 12, true);
        const ival = dv.getBigInt64(o + 16, true);
        const strOff = dv.getUint32(o + 24, true);
        const strLen = dv.getUint32(o + 28, true);
        // strings: NOT NUL-terminated, (str_off, str_len) from buffer start
        const str = () =>
          this.decoder.decode(new Uint8Array(ex.memory.buffer, base + strOff, strLen));
        this.applyOp(opcode, key, node, parent, index, ival, str);
      }
      // The ops pointer is invalid after any other compoze call; we only
      // consume now that everything is applied.
      ex.compoze_ops_consume(this.handle);
    }
  }

  // ---- op application -----------------------------------------------------

  applyOp(opcode, key, node, parent, index, ival, str) {
    switch (opcode) {
      case OP_CREATE_NODE:
        this.createNode(node, key); // key = node kind for create_node
        break;
      case OP_DESTROY_NODE:
        this.destroyNode(node); // recursive; already detached from parent
        break;
      case OP_INSERT_CHILD: {
        const p = this.entry(parent);
        const c = this.entry(node);
        // index is into the host's child list AS OF THIS POINT in the stream
        p.inner.insertBefore(c.outer, p.inner.children[index] ?? null);
        p.childIds.splice(index, 0, node);
        // a select's selected_id may have arrived before its options did;
        // re-assert it once the option is actually in the DOM.
        if (p.kind === KIND_SELECT && p.desiredValue !== undefined) {
          p.control.value = p.desiredValue;
        }
        break;
      }
      case OP_REMOVE_CHILD: {
        const p = this.entry(parent);
        this.entry(node).outer.remove();
        const i = p.childIds.indexOf(node);
        if (i >= 0) p.childIds.splice(i, 1);
        break;
      }
      case OP_MOVE_CHILD: {
        // Same-parent reorder; index is against the child list AFTER the
        // node's own removal. The element instance MUST survive — that
        // state preservation (focus, caret, scroll) is the op's contract.
        const p = this.entry(parent);
        const c = this.entry(node);
        const i = p.childIds.indexOf(node);
        if (i >= 0) p.childIds.splice(i, 1);
        p.childIds.splice(index, 0, node);
        // moveBefore (Chrome 133+) moves atomically, preserving focus and
        // selection; insertBefore of an attached node is the universal
        // fallback (element identity, input value, scroll offsets survive;
        // focus may blur). The wire index is post-removal, but both APIs
        // take a still-attached reference element — so resolve it against
        // the child list WITH the moved element filtered out, which IS the
        // post-removal view.
        const ref =
          Array.from(p.inner.children).filter((el) => el !== c.outer)[index] ?? null;
        if (typeof p.inner.moveBefore === "function") {
          p.inner.moveBefore(c.outer, ref);
        } else {
          p.inner.insertBefore(c.outer, ref);
        }
        break;
      }
      case OP_SET_PROP_STR:
        this.setStrProp(this.entry(node), key, str());
        break;
      case OP_SET_PROP_INT:
        this.setIntProp(this.entry(node), key, Number(ival));
        break;
      case OP_SET_PROP_BOOL:
        this.setBoolProp(this.entry(node), key, ival !== 0n);
        break;
      case OP_SET_ROOT:
        this.root.appendChild(this.entry(node).outer);
        break;
      default:
        throw new Error(`compoze: unknown opcode ${opcode}`);
    }
  }

  entry(id) {
    const e = this.nodes.get(id);
    if (!e) throw new Error(`compoze: op references unknown node id ${id}`);
    return e;
  }

  // ---- node creation (the 10-kind vocabulary -> DOM mapping) ---------------

  createNode(id, kind) {
    const d = this.doc;
    let outer, inner, control;
    switch (kind) {
      case KIND_COLUMN:
        outer = d.createElement("div");
        outer.className = "cz-column";
        inner = control = outer;
        break;
      case KIND_ROW:
        outer = d.createElement("div");
        outer.className = "cz-row";
        inner = control = outer;
        break;
      case KIND_SCROLL:
        outer = d.createElement("div");
        outer.className = "cz-scroll";
        inner = control = outer;
        break;
      case KIND_SECTION: {
        outer = d.createElement("fieldset");
        outer.className = "cz-section";
        const legend = d.createElement("legend");
        outer.appendChild(legend);
        inner = d.createElement("div");
        inner.className = "cz-body";
        outer.appendChild(inner);
        control = legend; // title prop targets the legend
        break;
      }
      case KIND_TEXT:
        outer = d.createElement("div");
        outer.className = "cz-text";
        inner = control = outer;
        break;
      case KIND_BUTTON:
        outer = d.createElement("button");
        inner = control = outer;
        outer.addEventListener("click", () => {
          this.dispatch(id, EV_CLICK, "", 0);
        });
        break;
      case KIND_TEXT_FIELD:
        outer = d.createElement("input");
        outer.type = "text";
        inner = control = outer;
        outer.addEventListener("input", (ev) => {
          this.dispatch(id, EV_TEXT_CHANGED, ev.target.value, 0);
        });
        outer.addEventListener("keydown", (ev) => {
          if (ev.key === "Enter") this.dispatch(id, EV_SUBMIT, ev.target.value, 0);
        });
        break;
      case KIND_TOGGLE: {
        outer = d.createElement("label");
        outer.className = "cz-toggle";
        control = d.createElement("input");
        control.type = "checkbox";
        const span = d.createElement("span"); // label text lives here
        outer.appendChild(control);
        outer.appendChild(span);
        inner = span;
        control.addEventListener("change", (ev) => {
          this.dispatch(id, EV_TOGGLED, "", ev.target.checked ? 1 : 0);
        });
        break;
      }
      case KIND_SELECT:
        outer = d.createElement("select");
        inner = control = outer;
        outer.addEventListener("change", (ev) => {
          this.dispatch(id, EV_SELECTION_CHANGED, ev.target.value, 0);
        });
        break;
      case KIND_OPTION:
        outer = d.createElement("option");
        inner = control = outer;
        break;
      default:
        throw new Error(`compoze: unknown node kind ${kind}`);
    }
    // the browser check asserts on this
    outer.dataset.czId = String(id);
    this.nodes.set(id, { kind, outer, inner, control, childIds: [] });
  }

  /** destroy_node is RECURSIVE: drop the whole subtree from the registry.
   *  DOM listeners die with their elements — nothing to unhook. */
  destroyNode(id) {
    const e = this.nodes.get(id);
    if (!e) return;
    for (const childId of e.childIds) this.destroyNode(childId);
    this.nodes.delete(id);
  }

  // ---- prop application -----------------------------------------------------
  // Defaults are NOT sent on create (enabled=true, spacing=6, style=0/body,
  // checked=false, empty strings) — the CSS in index.html supplies the
  // visual defaults, and fresh elements already match the boolean ones.

  setStrProp(e, key, s) {
    switch (key) {
      case PROP_LABEL:
        if (e.kind === KIND_TOGGLE) e.inner.textContent = s; // the span
        else e.outer.textContent = s; // button, option
        break;
      case PROP_VALUE:
        if (e.kind === KIND_TEXT_FIELD) {
          // Guard: reassigning an equal value moves the caret in a live input.
          if (e.control.value !== s) e.control.value = s;
        } else {
          e.outer.textContent = s; // text
        }
        break;
      case PROP_PLACEHOLDER:
        e.control.placeholder = s;
        break;
      case PROP_TITLE:
        e.control.textContent = s; // the section's legend
        break;
      case PROP_SELECTED_ID:
        e.desiredValue = s; // re-asserted after option inserts
        if (e.control.value !== s) e.control.value = s;
        break;
      case PROP_OPTION_ID:
        e.outer.value = s;
        break;
      default:
        throw new Error(`compoze: unknown str prop key ${key}`);
    }
  }

  setIntProp(e, key, v) {
    switch (key) {
      case PROP_SPACING:
        e.outer.style.gap = `${v}px`;
        break;
      case PROP_KEYBOARD:
        // 0=text 1=decimal 2=integer
        if (v === 1) e.control.setAttribute("inputmode", "decimal");
        else if (v === 2) e.control.setAttribute("inputmode", "numeric");
        else e.control.setAttribute("inputmode", "text");
        break;
      case PROP_STYLE: {
        // 0=body 1=heading 2=mono 3=err 4=muted — a closed set, swap-exclusive
        for (const cls of Object.values(TEXT_STYLE_CLASSES)) e.outer.classList.remove(cls);
        const cls = TEXT_STYLE_CLASSES[v];
        if (cls) e.outer.classList.add(cls);
        break;
      }
      case PROP_PADDING:
        e.outer.style.padding = `${v}px`;
        break;
      case PROP_TONE: {
        // 0=normal 1=primary 2=destructive — swap-exclusive, like style
        for (const cls of Object.values(TONE_CLASSES)) e.outer.classList.remove(cls);
        const cls = TONE_CLASSES[v];
        if (cls) e.outer.classList.add(cls);
        break;
      }
      default:
        throw new Error(`compoze: unknown int prop key ${key}`);
    }
  }

  setBoolProp(e, key, b) {
    switch (key) {
      case PROP_CHECKED:
        e.control.checked = b;
        break;
      case PROP_ENABLED:
        e.control.disabled = !b;
        break;
      default:
        throw new Error(`compoze: unknown bool prop key ${key}`);
    }
  }

  // ---- events (host -> compoze) ---------------------------------------------

  /**
   * Marshal an event into compoze_dispatch_event and drain the resulting
   * frame synchronously. Text is staged through compoze_alloc/compoze_free;
   * the Uint8Array over wasm memory is created AFTER the alloc call (which
   * may grow memory — see drain()'s comment).
   */
  dispatch(nodeId, kind, text, ival) {
    const ex = this.exports;
    let ptr = 0;
    let len = 0;
    if (text && text.length > 0) {
      const bytes = this.encoder.encode(text);
      len = bytes.length;
      ptr = ex.compoze_alloc(len);
      new Uint8Array(ex.memory.buffer, ptr, len).set(bytes);
    }
    const pending = ex.compoze_dispatch_event(
      this.handle,
      nodeId,
      kind,
      ptr,
      len,
      BigInt(ival), // i64 crosses as BigInt
    );
    if (ptr !== 0) ex.compoze_free(ptr, len);
    if (pending) this.drain();
  }
}
