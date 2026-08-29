// Runs the GENERATED TypeScript binding (src/generated/ledger.generated.ts,
// produced by tools/gen-ts/generate.mjs from zmp.abi.json) against the
// real compiled ledger_core.wasm — no hand-written glue in this file at
// all. This is the test that upgrades the TS binding from "illustrative"
// to "real, run": every offset the generated file uses came from
// tools/genabi reflecting wire.zig, and this script is what proves those
// offsets actually match what the compiled binary expects.
//
// Node's default type-stripping mode (no build step, no tsc) is enough
// to import the generated .ts file directly — see tools/gen-ts/generate.mjs
// for the one syntax constraint that mode imposes on the generator.
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { strict as assert } from "node:assert";
import { Ledger, setCoreLoader, zmpCallbackImports } from "../src/generated/ledger.generated.ts";

const wasmPath = fileURLToPath(new URL("../ledger_core.wasm", import.meta.url));
const bytes = await readFile(wasmPath);

setCoreLoader(() =>
  WebAssembly.instantiate(bytes, { env: { zmp_host_now_ms: () => Date.now(), ...zmpCallbackImports() } }).then((r) => r.instance),
);

console.log("loading generated binding against:", wasmPath);

const ledger = await Ledger.create("trip");
console.log("✓ Ledger.create (generated): constructed via generated init() marshaling");

await ledger.addPerson({ id: "alice", display_name: "Alice" });
console.log("✓ addPerson (generated): record marshaled via genabi-reflected offsets");

await ledger.addExpense(
  { id: "alice", display_name: "Alice" },
  { cents: 100n, currency: "usd" },
  [{ id: "alice", display_name: "Alice" }],
);
console.log("✓ addExpense (generated): nested record + list-of-records marshaled");

const balance = await ledger.balanceOf({ id: "alice", display_name: "Alice" });
assert.equal(balance.cents, 0n, "alice paid 100 and owes a 100/1 share, net balance should be 0");
assert.equal(balance.currency, "usd", "enum wire code decoded back to the right case name");
console.log("✓ balanceOf (generated): alice's balance =", balance.cents.toString(), balance.currency);

// The unknown-person path, decoded through the generated LedgerError class
// (kebab-case code derived mechanically from the manifest's PascalCase
// error case names, not hand-picked per case).
try {
  await ledger.balanceOf({ id: "ghost", display_name: "?" });
  throw new Error("expected LedgerError to be thrown");
} catch (err) {
  assert.equal(err.constructor.name, "LedgerError");
  assert.equal(err.code, "unknown-person");
  console.log("✓ generated LedgerError: code =", err.code);
}

// settle() genuinely works: the generator drives the SAME zmp_ledger_settle
// C export every native platform uses, through the wasm callback bridge
// (the module's own trampoline + a ctx id routed via zmpCallbackImports),
// then pumps zmp_run_event_loop — see the bridge section in zmp_abi.h.
const receipt = await ledger.settle();
assert.equal(receipt.settlement_id, "settlement-1");
assert.ok(receipt.settled_at_unix_ms > 1_500_000_000_000n, "settled_at_unix_ms came from the real Date.now host import");
console.log("✓ settle (generated): receipt =", receipt.settlement_id, receipt.settled_at_unix_ms.toString());

// Settling twice must report AlreadySettled — proves this isn't just
// returning a cached/fake receipt.
try {
  await ledger.settle();
  throw new Error("expected LedgerError(already-settled)");
} catch (err) {
  assert.equal(err.code, "already-settled");
  console.log("✓ settle twice: correctly reports already-settled, not a stale receipt");
}

// onSync genuinely delivers events: the listener is registered through
// zmp_ledger_set_listener via the bridge trampoline, fires synchronously
// inside the causing call, and is delivered to JS on a microtask (the
// awaits below yield, so the events are visible by assertion time).
const events = [];
const ledger2 = await Ledger.create("trip-2");
await ledger2.onSync((event) => events.push(event));
await ledger2.addPerson({ id: "bob", display_name: "Bob" });
await ledger2.addExpense(
  { id: "bob", display_name: "Bob" },
  { cents: 200n, currency: "eur" },
  [{ id: "bob", display_name: "Bob" }],
);
assert.equal(events.length, 1);
assert.equal(events[0].kind, "expense-added");
assert.equal(events[0].by.id, "bob");
assert.equal(events[0].amount.cents, 200n);
console.log("✓ onSync (generated): expense-added event delivered with correct data");

await ledger2.settle();
assert.equal(events.length, 2);
assert.equal(events[1].kind, "settled");
assert.equal(events[1].settlement_id, "settlement-1");
console.log("✓ onSync (generated): settled event delivered after settle()");

console.log("\nAll assertions passed against the GENERATED TypeScript binding.");
