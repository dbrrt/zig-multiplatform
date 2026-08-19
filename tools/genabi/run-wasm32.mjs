#!/usr/bin/env node
// Runs the wasm32-wasi build of genabi (zig build bindings-wasm32) under
// Node's built-in WASI implementation and captures its stdout — the
// manifest whose `wire` field actually reflects wasm32's 4-byte pointers,
// as opposed to the host-native genabi's 8-byte-pointer layout.
//
// This exists because of a real bug, not on spec: a manifest built by
// the native genabi told the TS generator that `Person` is 32 bytes;
// the actual compiled wasm32 binary lays it out in 16. Every offset in
// that manifest was silently wrong for the one target the manifest was
// for. See the comment on `writeStdout` in tools/genabi/main.zig and on
// the wasi_target block in build.zig.
import { readFile, writeFile, mkdtemp } from "node:fs/promises";
import { WASI } from "node:wasi";
import { tmpdir } from "node:os";
import path from "node:path";

const wasmPath = path.join(import.meta.dirname, "..", "..", "zig-out", "targets", "genabi-wasi", "genabi.wasm");
const outPath = process.argv[2];
if (!outPath) {
  console.error("usage: node run-wasm32.mjs <out.json>   (build the .wasm first: zig build bindings-wasm32)");
  process.exit(1);
}

// genabi writes its manifest to fd 1 (stdout) via a raw fd_write — Node's
// WASI implementation maps that straight to this process's real stdout,
// so redirect it to a file descriptor WASI can inherit instead of trying
// to intercept the bytes in-process.
const { openSync, closeSync } = await import("node:fs");
const tmpDir = await mkdtemp(path.join(tmpdir(), "zmp-genabi-"));
const capturePath = path.join(tmpDir, "capture.json");
const captureFd = openSync(capturePath, "w");

const wasi = new WASI({
  version: "preview1",
  args: ["genabi"],
  env: {},
  stdout: captureFd,
});

const wasmBytes = await readFile(wasmPath);
const wasmModule = await WebAssembly.compile(wasmBytes);
const instance = await WebAssembly.instantiate(wasmModule, wasi.getImportObject());

try {
  wasi.start(instance);
} finally {
  closeSync(captureFd);
}

const manifest = await readFile(capturePath, "utf8");
await writeFile(outPath, manifest);
console.log(`wrote ${outPath} (wasm32-wasi wire layout)`);
