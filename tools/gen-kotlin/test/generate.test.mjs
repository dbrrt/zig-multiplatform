// gen-kotlin's structural test: plain Node, zero dependencies, runs in
// `zmp ci` on every host — the fast half of a verification story whose
// slow half is `zmp kotlin-generated-test` (kotlinc + a desktop JVM
// executing the binding against the real core, where kotlinc exists).
//
// What it proves: BOTH generator outputs (the Kotlin binding AND its JNI
// glue) are complete (no TODO stubs — the exact regression that motivated
// rewriting the bodies), stable (byte-identical to the checked-in copies,
// doubling as the drift check `zmp gen --check` runs across all
// generators), and structurally sound (primitives-only external surface,
// flattened lists/callbacks, the suspend boundary, glue symbols in the
// generated package).

import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { resolve, dirname, join } from "node:path";

import { generate } from "../generate.mjs";

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
const manifest = join(repoRoot, "tools/genabi/sample-output.json");
const checkedInDir = join(
  repoRoot,
  "examples/ledger/platforms/android/ledger/src/main/kotlin/com/example/ledger/Generated",
);

async function generateFresh() {
  const dir = mkdtempSync(join(tmpdir(), "gen-kotlin-"));
  try {
    await generate(manifest, dir);
    return {
      kt: readFileSync(join(dir, "Ledger.generated.kt"), "utf8"),
      c: readFileSync(join(dir, "LedgerJni.generated.c"), "utf8"),
    };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("no TODO stubs remain anywhere in either output", async () => {
  const { kt, c } = await generateFresh();
  assert.ok(!kt.includes("TODO("), "the Kotlin regressed to stubbed bodies");
  assert.ok(!c.includes("elided"), "the glue regressed to the hand-written file's elisions");
});

test("both outputs match the checked-in copies (drift check)", async () => {
  const { kt, c } = await generateFresh();
  assert.equal(kt, readFileSync(join(checkedInDir, "Ledger.generated.kt"), "utf8"),
    "regenerate with `./tools/zmp gen kotlin` and commit the diff");
  assert.equal(c, readFileSync(join(checkedInDir, "LedgerJni.generated.c"), "utf8"),
    "regenerate with `./tools/zmp gen kotlin` and commit the diff");
});

test("Kotlin structural spot checks: primitives-only surface, flattening, async boundary", async () => {
  const { kt } = await generateFresh();
  // `external` on each fun, never on the object
  assert.ok(kt.includes("internal object LedgerNative {"), "the native surface object");
  assert.ok(!kt.includes("private external object"), "the invalid `private external object` construct must not come back");
  // primitives-only: error codes cross as Int, never as constructed objects
  assert.ok(/external fun addPerson\(handle: Long, personId: String, personDisplayName: String\): Int/.test(kt),
    "throwing methods return an Int error code, with REAL flattened names (genabi param extraction)");
  // real parameter names on the class surface, not arg0/arg1
  assert.ok(kt.includes("fun addExpense(paidBy: Person, amount: Money, splitAmong: List<Person>)"),
    "class methods carry source-scanned parameter names");
  assert.ok(kt.includes("splitAmongIds"), "flattened list leaves derive from the real name");
  assert.ok(!/external fun \w+\([^)]*\): LedgerError\?/.test(kt), "no external constructs a LedgerError");
  // record returns via a LongArray out param
  assert.ok(/external fun balanceOf\(.*out: LongArray\): Int/.test(kt), "record returns via LongArray");
  assert.ok(kt.includes("Array<String>"), "list-of-record crosses as parallel arrays");
  // the async boundary is a suspend fun over a flattened completion
  assert.ok(kt.includes("suspend fun settle"), "async method is a suspend fun");
  assert.ok(kt.includes("suspendCoroutine"), "suspendCoroutine bridges the callback");
  assert.ok(kt.includes("?.let { throw it }"), "throwing methods delegate the nullable error");
  assert.ok(kt.includes("CLEANER.register"), "lifetime rides a Cleaner");
  assert.ok(kt.includes("fun pumpOnce()"), "the runtime pump exists");
});

test("JNI glue spot checks: generated-package symbols, complete surface", async () => {
  const { c } = await generateFresh();
  // every external fun has a glue export, bound to the GENERATED package
  for (const sym of ["init", "release", "addPerson", "addExpense", "balanceOf", "settle", "setListener", "runEventLoop"]) {
    assert.ok(c.includes(`Java_com_example_ledger_generated_LedgerNative_${sym}`), `glue exports ${sym}`);
  }
  // callbacks go through global refs + the recovered env
  assert.ok(c.includes("NewGlobalRef"), "callbacks hold a global ref");
  assert.ok(c.includes("GetJavaVM"), "trampolines recover the env via the VM");
  // strings are copied, never assumed NUL-terminated
  assert.ok(c.includes("make_string"), "core strings are copied to NUL-terminated buffers");
});
