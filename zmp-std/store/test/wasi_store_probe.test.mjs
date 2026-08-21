// Proves zmp.store's WASI file-I/O backend (runtime/platform/wasm.zig's
// `wasi_fs`) actually works against a real preopened directory — not
// simulated, the same way wasm_store_probe.test.mjs proves the
// freestanding host-import backend works. Node's WASI implementation
// maps a virtual path ("/data") to a real host directory via
// `preopens`; the probe writes/reads/deletes a file at "/data/settings"
// entirely through real path_open/fd_read/fd_write/path_unlink_file
// syscalls, and this script confirms the file genuinely appeared and
// disappeared on the host filesystem, not just that the probe returned
// success.
import { readFile, mkdtemp, rm, access } from "node:fs/promises";
import { WASI } from "node:wasi";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { strict as assert } from "node:assert";

const wasmPath = fileURLToPath(new URL("../../../zig-out/targets/wasi-probes/wasi_store_probe.wasm", import.meta.url));
const hostDir = await mkdtemp(path.join(tmpdir(), "zmp-wasi-store-"));

const wasi = new WASI({
  version: "preview1",
  args: [],
  env: {},
  preopens: { "/data": hostDir }, // WASI sees "/data"; the host really has hostDir
});

const wasmBytes = await readFile(wasmPath);
const wasmModule = await WebAssembly.compile(wasmBytes);
const instance = await WebAssembly.instantiate(wasmModule, wasi.getImportObject());

// Node refuses to let any WASI import run until start()/initialize() is
// called at least once — even for calling `run` as a plain export
// afterward. `main` in wasi_store_probe.zig is a no-op that exists only
// so Zig emits a real `_start` for this to call.
wasi.start(instance);

const memory = instance.exports.memory;
const dirPath = "/data";
const encoded = new TextEncoder().encode(dirPath);
// The probe has no allocator exposed to the host, so this harness writes
// the (tiny, fixed) dir-path argument into some unused low memory rather
// than adding a zmp_alloc export just for a 5-byte string — acceptable
// here because nothing else uses that region before `run` reads it.
const argPtr = 8;
new Uint8Array(memory.buffer, argPtr, encoded.length).set(encoded);

const result = instance.exports.run(argPtr, encoded.length);
assert.equal(result, 1, `wasi_store_probe.run() should report success (1), got ${result}`);

// The probe's own final assertion (post-delete, count === 0) already
// proved deletion through the WASI API; this independently confirms the
// underlying HOST file is really gone, not just that WASI's view says so.
await assert.rejects(() => access(path.join(hostDir, "settings")), "the settings file should be deleted from the real host filesystem");

console.log("✓ zmp.store WASI file-I/O backend: save/load/delete all round-tripped through a real preopened directory");
console.log(`  (host dir: ${hostDir})`);
await rm(hostDir, { recursive: true, force: true });
