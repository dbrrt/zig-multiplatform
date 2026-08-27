// dom-adapter.test.mjs — the web adapter's Node test rig. Zero dependencies:
// node:test + node:assert + the hand-written fake DOM. Loads the REAL
// counter wasm (zig-out/compoze-web/compoze_counter.wasm) and drives the
// full pipeline: init -> mount -> drain -> fake-DOM widgets -> fire events
// -> dispatch -> drain -> assert.
//
// Run: node --test compoze/adapters/web/test/dom-adapter.test.mjs
// If the wasm artifact has not been built yet, the wasm-backed tests skip
// with a message; the fake-DOM self-tests always run.

import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { resolve, dirname } from "node:path";

import { DomAdapter } from "../compoze-dom.mjs";
import { createDocument, fire } from "./fake-dom.mjs";

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../../../..");
const wasmPath = resolve(repoRoot, "zig-out/compoze-web/compoze_counter.wasm");
const haveWasm = existsSync(wasmPath);
const skipMsg = haveWasm
  ? false
  : `wasm artifact not built: ${wasmPath} — build the compoze web counter first`;

// ---- fake-DOM self-tests (always run) --------------------------------------

test("fake-dom: insertBefore at 0 / middle / end", () => {
  const d = createDocument();
  const parent = d.createElement("div");
  const a = d.createElement("span");
  const b = d.createElement("span");
  const c = d.createElement("span");
  parent.insertBefore(b, null); // end (empty)
  parent.insertBefore(a, b); // at 0
  parent.insertBefore(c, null); // end
  assert.deepEqual(parent.children, [a, b, c]);
  const m = d.createElement("span");
  parent.insertBefore(m, b); // middle
  assert.deepEqual(parent.children, [a, m, b, c]);
  assert.equal(m.parentNode, parent);
});

test("fake-dom: removeChild and remove()", () => {
  const d = createDocument();
  const parent = d.createElement("div");
  const a = d.createElement("span");
  const b = d.createElement("span");
  parent.appendChild(a);
  parent.appendChild(b);
  parent.removeChild(a);
  assert.deepEqual(parent.children, [b]);
  assert.equal(a.parentNode, null);
  b.remove();
  assert.deepEqual(parent.children, []);
  assert.throws(() => parent.removeChild(a));
});

test("fake-dom: setting textContent clears children", () => {
  const d = createDocument();
  const parent = d.createElement("div");
  const child = d.createElement("span");
  child.textContent = "inner";
  parent.appendChild(child);
  assert.equal(parent.textContent, "inner");
  parent.textContent = "flat";
  assert.deepEqual(parent.children, []);
  assert.equal(child.parentNode, null);
  assert.equal(parent.textContent, "flat");
});

test("fake-dom: listeners and fire()", () => {
  const d = createDocument();
  const btn = d.createElement("button");
  const seen = [];
  btn.addEventListener("click", (ev) => seen.push(ev));
  btn.addEventListener("keydown", (ev) => seen.push(ev.key));
  fire(btn, "click");
  fire(btn, "keydown", { key: "Enter" });
  assert.equal(seen.length, 2);
  assert.equal(seen[0].target, btn);
  assert.equal(seen[0].type, "click");
  assert.equal(seen[1], "Enter");
});

test("fake-dom: classList add/remove/contains", () => {
  const d = createDocument();
  const el = d.createElement("div");
  el.className = "cz-text";
  el.classList.add("cz-err");
  assert.ok(el.classList.contains("cz-text"));
  assert.ok(el.classList.contains("cz-err"));
  el.classList.remove("cz-err");
  assert.ok(!el.classList.contains("cz-err"));
  assert.equal(el.className, "cz-text");
});

// ---- wasm-backed adapter tests ----------------------------------------------

async function makeAdapter() {
  const bytes = readFileSync(wasmPath);
  let instance;
  try {
    ({ instance } = await WebAssembly.instantiate(bytes, {}));
  } catch {
    ({ instance } = await WebAssembly.instantiate(bytes, {
      env: { zmp_host_now_ms: () => Date.now() },
    }));
  }
  const exports = instance.exports;
  const outPtr = exports.compoze_alloc(8);
  const err = exports.compoze_init(outPtr);
  assert.equal(err, 0, "compoze_init");
  const handle = new DataView(exports.memory.buffer).getBigUint64(outPtr, true);
  exports.compoze_free(outPtr, 8);
  const doc = createDocument();
  const root = doc.createElement("div");
  const adapter = new DomAdapter(exports, root, handle, doc);
  return { adapter, root };
}

function findCounterWidgets(root) {
  assert.equal(root.children.length, 1, "root has exactly the mounted tree");
  const column = root.children[0];
  assert.ok(column.classList.contains("cz-column"), "root child is a cz-column");
  const textDiv = column.children.find(
    (c) => c.tagName === "DIV" && c.classList.contains("cz-text"),
  );
  const button = column.children.find((c) => c.tagName === "BUTTON");
  assert.ok(textDiv, "column contains a div.cz-text");
  assert.ok(button, "column contains a button");
  return { column, textDiv, button };
}

test("counter: mount renders column > [text 'count: 0', button '+1']", { skip: skipMsg }, async () => {
  const { adapter, root } = await makeAdapter();
  adapter.mount();
  const { column, textDiv, button } = findCounterWidgets(root);
  assert.equal(textDiv.textContent, "count: 0");
  assert.equal(button.textContent, "+1");
  // every outer element carries its compoze node id
  assert.equal(typeof column.dataset.czId, "string");
  assert.equal(typeof textDiv.dataset.czId, "string");
  assert.equal(typeof button.dataset.czId, "string");
});

test("counter: three clicks -> 'count: 3'; an idle tick changes nothing", { skip: skipMsg }, async () => {
  const { adapter, root } = await makeAdapter();
  adapter.mount();
  const { textDiv, button } = findCounterWidgets(root);

  fire(button, "click");
  fire(button, "click");
  fire(button, "click");
  assert.equal(textDiv.textContent, "count: 3");

  // an unchanged frame emits zero ops: nothing in the tree may move
  const before = {
    text: textDiv.textContent,
    czId: textDiv.dataset.czId,
    childCount: root.children[0].children.length,
  };
  adapter.tick();
  assert.equal(textDiv.textContent, before.text);
  assert.equal(textDiv.dataset.czId, before.czId);
  assert.equal(root.children[0].children.length, before.childCount);
});
