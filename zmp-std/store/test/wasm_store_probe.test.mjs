// Proves zmp.store's wasm host-import backend (runtime/platform/wasm.zig)
// actually works, the same way examples/ledger/platforms/web/test/run.mjs
// proves the clock's host import works: compile for the real target, run
// under a real host-import shim (here, a JS Map standing in for the
// browser's localStorage — the shim itself is what a real web binding's
// runtime glue would supply), assert on the result.
//
// Nothing in the ledger example calls Store, so store_probe.wasm (built
// by `zig build store-probe-wasm` from wasm_store_probe.zig) is the only
// thing that exercises this path end to end.
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { strict as assert } from "node:assert";

const wasmPath = fileURLToPath(new URL("../../../zig-out/targets/wasm32-web/store_probe.wasm", import.meta.url));
const bytes = await readFile(wasmPath);

const backingStore = new Map(); // stands in for localStorage/IndexedDB

function readKey(memory, ptr, len) {
  return new TextDecoder().decode(new Uint8Array(memory.buffer, ptr, len));
}

const hostImports = {
  env: {
    // Two-call protocol (see the doc comment in wasm.zig): out_cap === 0
    // probes the length; a real call with a big-enough buffer fills it.
    zmp_host_store_get: (keyPtr, keyLen, outPtr, outCap) => {
      const key = readKey(instanceRef.exports.memory, keyPtr, keyLen);
      const value = backingStore.get(key);
      if (value === undefined) return -1;
      const encoded = new TextEncoder().encode(value);
      if (outCap === 0) return encoded.length;
      new Uint8Array(instanceRef.exports.memory.buffer, outPtr, outCap).set(encoded.subarray(0, outCap));
      return encoded.length;
    },
    zmp_host_store_set: (keyPtr, keyLen, valPtr, valLen) => {
      const key = readKey(instanceRef.exports.memory, keyPtr, keyLen);
      const value = new TextDecoder().decode(new Uint8Array(instanceRef.exports.memory.buffer, valPtr, valLen));
      backingStore.set(key, value);
    },
    zmp_host_store_delete: (keyPtr, keyLen) => {
      const key = readKey(instanceRef.exports.memory, keyPtr, keyLen);
      backingStore.delete(key);
    },
  },
};

const { instance } = await WebAssembly.instantiate(bytes, hostImports);
let instanceRef = instance; // the closures above capture this by reference, set after instantiation resolves the circular need

const result = instance.exports.run();
assert.equal(result, 1, "wasm_store_probe.run() should report success (1), got " + result);
// "settings" is the *path* zmp.store saved to, holding one serialized
// blob for the whole map (count + length-prefixed key/value pairs) —
// not a per-key entry in the JS backing store. "to-delete" should be
// gone entirely: the probe calls zmp.platform.deleteFile on it.
assert.deepEqual([...backingStore.keys()], ["settings"], "only the saved path should remain; the deleted path must be gone");
console.log("✓ zmp.store wasm host-import backend: save/load/delete all round-tripped through the JS shim");
console.log("  (backing store after run: " + JSON.stringify([...backingStore.keys()]) + ")");
