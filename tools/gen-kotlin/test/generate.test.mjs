// gen-kotlin's structural test — the honest half of a verification story
// whose other half (kotlinc) does not exist on this host: plain Node,
// zero dependencies, runs in `zmp ci`.
//
// What it proves: the generator output is COMPLETE (no TODO stubs — the
// exact regression that motivated rewriting the bodies), STABLE (matches
// the checked-in copy byte for byte, which doubles as the drift check
// `zmp gen --check` runs across all generators), and structurally sound
// (the external surface and the class both exist, records flatten, the
// suspend boundary is present). What it cannot prove: that kotlinc
// accepts it (hosted CI's kotlinc step) or that it runs (nothing yet —
// needs generated JNI glue; see the generator's header).

import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { resolve, dirname, join } from "node:path";

import { generate } from "../generate.mjs";

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
const manifest = join(repoRoot, "tools/genabi/sample-output.json");
const checkedIn = join(
  repoRoot,
  "examples/ledger/platforms/android/ledger/src/main/kotlin/com/example/ledger/Generated/Ledger.generated.kt",
);

async function generateFresh() {
  const dir = mkdtempSync(join(tmpdir(), "gen-kotlin-"));
  try {
    const outPath = await generate(manifest, dir);
    return readFileSync(outPath, "utf8");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("no TODO stubs remain anywhere in the output", async () => {
  const out = await generateFresh();
  assert.ok(!out.includes("TODO("), "generator regressed to stubbed bodies");
  assert.ok(!out.includes("fatalError"), "no Swift-isms leaked in");
});

test("output matches the checked-in copy (drift check)", async () => {
  const out = await generateFresh();
  const committed = readFileSync(checkedIn, "utf8");
  assert.equal(out, committed, "regenerate with `./tools/zmp gen kotlin` and commit the diff");
});

test("structural spot checks: surface, flattening, async boundary", async () => {
  const out = await generateFresh();
  // valid-Kotlin external surface: `external` on each fun, never on the object
  assert.ok(out.includes("private object LedgerNative {"), "the native surface object");
  assert.ok(!out.includes("private external object"), "the invalid `private external object` construct must not come back");
  // record params flatten to leaves; lists to parallel arrays
  assert.ok(/external fun addPerson\(handle: Long, .*: String, .*: String\): LedgerError\?/.test(out));
  assert.ok(out.includes("Array<String>"), "list-of-record crosses as parallel arrays");
  // the async boundary is a suspend fun over a flattened completion
  assert.ok(out.includes("suspend fun settle"), "async method is a suspend fun");
  assert.ok(out.includes("suspendCoroutine"), "suspendCoroutine bridges the callback");
  // errors delegate, never TODO
  assert.ok(out.includes("?.let { throw it }"), "throwing methods delegate the nullable error");
  // Cleaner-driven release
  assert.ok(out.includes("CLEANER.register"), "lifetime rides a Cleaner");
});
