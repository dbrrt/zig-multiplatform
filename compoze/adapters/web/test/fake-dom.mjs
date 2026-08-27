// fake-dom.mjs — a minimal hand-written DOM for testing compoze-dom.mjs
// under bare Node with zero dependencies.
//
// ============================================================================
// THIS METHOD LIST IS THE ADAPTER'S DOM CONTRACT.
// compoze-dom.mjs uses exactly this surface and nothing more; if the adapter
// grows a new DOM dependency, it must be added here (and to this list) or the
// node test rig no longer proves anything.
//
//   document:  createElement(tagName)
//   element:   tagName (upper-cased)
//              textContent (get/set; SETTING CLEARS CHILDREN)
//              className, classList.add/remove/contains
//              children (live array), parentNode
//              value, checked, disabled, placeholder, type
//              dataset (plain object), style (plain object)
//              appendChild(node)
//              insertBefore(node, refOrNull)
//              removeChild(node), remove()
//              setAttribute(name, v), getAttribute(name)
//              addEventListener(type, fn)
//
//   test-only: fire(el, type, eventInit) — invokes the registered listeners
//              with { target: el, type, ...eventInit } (e.g. { key: "Enter" }).
// ============================================================================

class FakeClassList {
  constructor(el) {
    this.el = el;
  }
  #tokens() {
    return this.el.className.split(/\s+/).filter(Boolean);
  }
  add(cls) {
    const t = this.#tokens();
    if (!t.includes(cls)) t.push(cls);
    this.el.className = t.join(" ");
  }
  remove(cls) {
    this.el.className = this.#tokens().filter((c) => c !== cls).join(" ");
  }
  contains(cls) {
    return this.#tokens().includes(cls);
  }
}

export class FakeElement {
  constructor(doc, tagName) {
    this.ownerDocument = doc;
    this.tagName = String(tagName).toUpperCase();
    this.children = []; // live array — mutated in place
    this.parentNode = null;
    this.className = "";
    this.classList = new FakeClassList(this);
    this.value = "";
    this.checked = false;
    this.disabled = false;
    this.placeholder = "";
    this.type = "";
    this.dataset = {};
    this.style = {};
    this._text = "";
    this._attrs = new Map();
    this._listeners = new Map();
  }

  get textContent() {
    if (this.children.length === 0) return this._text;
    return this.children.map((c) => c.textContent).join("");
  }

  /** Setting textContent clears children, like the real DOM. */
  set textContent(s) {
    for (const c of this.children) c.parentNode = null;
    this.children.length = 0;
    this._text = String(s);
  }

  appendChild(node) {
    return this.insertBefore(node, null);
  }

  insertBefore(node, ref) {
    if (node.parentNode) node.parentNode.removeChild(node);
    let i;
    if (ref === null || ref === undefined) {
      i = this.children.length;
    } else {
      i = this.children.indexOf(ref);
      if (i < 0) throw new Error("insertBefore: reference node is not a child");
    }
    this.children.splice(i, 0, node);
    node.parentNode = this;
    this._text = ""; // element children replace any text content
    return node;
  }

  removeChild(node) {
    const i = this.children.indexOf(node);
    if (i < 0) throw new Error("removeChild: node is not a child");
    this.children.splice(i, 1);
    node.parentNode = null;
    return node;
  }

  remove() {
    if (this.parentNode) this.parentNode.removeChild(this);
  }

  setAttribute(name, v) {
    this._attrs.set(name, String(v));
  }

  getAttribute(name) {
    return this._attrs.has(name) ? this._attrs.get(name) : null;
  }

  addEventListener(type, fn) {
    if (!this._listeners.has(type)) this._listeners.set(type, []);
    this._listeners.get(type).push(fn);
  }
}

export class FakeDocument {
  createElement(tagName) {
    return new FakeElement(this, tagName);
  }
}

export function createDocument() {
  return new FakeDocument();
}

/** Test-only: synchronously invoke el's listeners for `type`. */
export function fire(el, type, eventInit = {}) {
  const event = { target: el, type, ...eventInit };
  for (const fn of el._listeners.get(type) ?? []) fn(event);
}
