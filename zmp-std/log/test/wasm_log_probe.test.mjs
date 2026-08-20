// Proves zmp.log's wasm host-import backend (runtime/platform/wasm.zig)
// actually works, the same way wasm_store_probe.test.mjs proves the
// store's host import works: compile for the real target, run under a
// real host-import shim (mapping ZMP's log levels onto console.debug/
// info/warn/error — what a real web binding's runtime glue would do),
// assert on what was captured.
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { strict as assert } from "node:assert";

const wasmPath = fileURLToPath(new URL("../../../zig-out/targets/wasm32-web/log_probe.wasm", import.meta.url));
const bytes = await readFile(wasmPath);

const LEVEL_NAMES = ["debug", "info", "warn", "error"]; // matches zmp.platform.LogLevel's declaration order
const captured = [];

function readStr(memory, ptr, len) {
  return new TextDecoder().decode(new Uint8Array(memory.buffer, ptr, len));
}

const hostImports = {
  env: {
    zmp_host_log: (level, tagPtr, tagLen, msgPtr, msgLen) => {
      captured.push({
        level: LEVEL_NAMES[level] ?? `unknown(${level})`,
        tag: readStr(instance.exports.memory, tagPtr, tagLen),
        message: readStr(instance.exports.memory, msgPtr, msgLen),
      });
    },
  },
};

const { instance } = await WebAssembly.instantiate(bytes, hostImports);
instance.exports.run();

assert.equal(captured.length, 4, "expected exactly 4 log calls (debug/info/warn/error)");
assert.deepEqual(captured.map((c) => c.level), ["debug", "info", "warn", "error"]);
assert.equal(captured[0].tag, "probe");
assert.equal(captured[1].message, "info line, n=7", "comptime fmt + runtime args formatted correctly through the host import");
assert.equal(captured[3].message, "error line: boom");

console.log("✓ zmp.log wasm host-import backend: all 4 levels captured with correct tag/message");
for (const c of captured) console.log(`  [${c.level}] ${c.tag}: ${c.message}`);
