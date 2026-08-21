// Proves zmp.crypto.randomBytes's wasm host-import backend
// (runtime/platform/wasm.zig) actually works, the same way
// wasm_log_probe.test.mjs proves the log host import works: compile for
// the real target, run under a real host-import shim (a genuine CSPRNG
// call — Node's own `crypto.getRandomValues`, exactly what a real web
// binding's runtime glue would provide via the Web Crypto API), assert
// on what was captured.
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { strict as assert } from "node:assert";
import { webcrypto } from "node:crypto";

const wasmPath = fileURLToPath(new URL("../../../zig-out/targets/wasm32-web/random_probe.wasm", import.meta.url));
const bytes = await readFile(wasmPath);

let memory;
const hostImports = {
  env: {
    zmp_host_random_bytes: (ptr, len) => {
      const view = new Uint8Array(memory.buffer, ptr, len);
      webcrypto.getRandomValues(view); // the real entropy source, not a mock
    },
  },
};

const { instance } = await WebAssembly.instantiate(bytes, hostImports);
memory = instance.exports.memory;

const len = instance.exports.bufLen();
const aPtr = instance.exports.fillA();
const a = new Uint8Array(memory.buffer, aPtr, len).slice();
const bPtr = instance.exports.fillB();
const b = new Uint8Array(memory.buffer, bPtr, len).slice();

assert.equal(a.length, 16);
assert.equal(b.length, 16);
assert.ok(!a.every((byte) => byte === 0), "expected non-zero random bytes, not a zeroed stub");
assert.notDeepEqual(Array.from(a), Array.from(b), "two independent randomBytes calls should not produce identical output");

console.log("✓ zmp.crypto.randomBytes wasm host-import backend: two real, distinct 16-byte draws");
console.log(`  a = ${Buffer.from(a).toString("hex")}`);
console.log(`  b = ${Buffer.from(b).toString("hex")}`);
