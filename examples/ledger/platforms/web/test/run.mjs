// Real end-to-end proof of the web target (§5.3): loads the actual
// wasm32-freestanding build of the ledger core (../ledger_core.wasm, the
// output of `zig build wasm`) into Node, exercises it through the raw C
// ABI, and asserts on the result — no mocking, no simulated WASM.
//
// The wire layout below (handle as a bare i64, every record passed by
// const pointer rather than by value) mirrors examples/ledger/core/zmp_abi.h —
// see that file's comment on `zmp_handle` for why records are never
// passed by value: wasm32/AArch64/x86-64 lower small structs-by-value
// differently (register-splitting vs. indirect), which is exactly the
// class of bug this script found the first time it ran against the
// original by-value ABI (a `RuntimeError: unreachable` inside
// `fromWireCurrency`, from a struct field landing at the wrong offset).
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { strict as assert } from "node:assert";

const wasmPath = fileURLToPath(new URL("../ledger_core.wasm", import.meta.url));
const bytes = await readFile(wasmPath);

// The browser build has no wall clock of its own: runtime/platform/wasm.zig
// declares `env.zmp_host_now_ms` as a wasm import — and lib.zig's wasm
// callback bridge adds env.zmp_host_settle_done / env.zmp_host_sync_event
// (see zmp_abi.h's bridge section). Instantiation FAILS here if the host
// doesn't provide them — a loud error at load time instead of a silently
// wrong timestamp or a callback into nowhere.
await WebAssembly.instantiate(bytes, {}).then(
  () => {
    throw new Error("instantiation without the host imports should have failed");
  },
  () => {
    console.log("✓ platform contract: instantiation without the env host imports is rejected");
  },
);

// The bridge handlers used by the settle/listener sections below. Both
// decode EAGERLY: the pointers are stack-locals on the wasm side.
let settleDone = null; // { err, settlementId, settledAtUnixMs } | null
const syncEvents = [];
const hostImports = {
  env: {
    zmp_host_now_ms: () => Date.now(),
    zmp_host_settle_done: (err, receiptPtr, ctx) => {
      const view = new DataView(memory.buffer);
      const idPtr = view.getUint32(receiptPtr + 0, true);
      const idLen = view.getUint32(receiptPtr + 4, true);
      settleDone = {
        err,
        ctx,
        settlementId: new TextDecoder().decode(new Uint8Array(memory.buffer, idPtr, idLen)),
        settledAtUnixMs: view.getBigInt64(receiptPtr + 8, true),
      };
    },
    zmp_host_sync_event: (eventPtr, ctx) => {
      const view = new DataView(memory.buffer);
      syncEvents.push({ tag: view.getInt32(eventPtr + 0, true), ctx });
    },
  },
};
const { instance } = await WebAssembly.instantiate(bytes, hostImports);
const exports = instance.exports;
const memory = exports.memory;

function writeString(str) {
  const encoded = new TextEncoder().encode(str);
  const ptr = exports.zmp_alloc(encoded.length);
  new Uint8Array(memory.buffer, ptr, encoded.length).set(encoded);
  return { ptr, len: encoded.length };
}

// zmp_person: { id_ptr: u32, id_len: u32, display_name_ptr: u32, display_name_len: u32 } — 16 bytes
function writePerson(id, displayName) {
  const idBuf = writeString(id);
  const nameBuf = writeString(displayName);
  const structPtr = exports.zmp_alloc(16);
  const view = new DataView(memory.buffer);
  view.setUint32(structPtr + 0, idBuf.ptr, true);
  view.setUint32(structPtr + 4, idBuf.len, true);
  view.setUint32(structPtr + 8, nameBuf.ptr, true);
  view.setUint32(structPtr + 12, nameBuf.len, true);
  return structPtr;
}

// zmp_money: { cents: i64, currency: i32 } — 16 bytes (8-byte aligned)
function writeMoney(cents, currency) {
  const ptr = exports.zmp_alloc(16);
  const view = new DataView(memory.buffer);
  view.setBigInt64(ptr, BigInt(cents), true);
  view.setInt32(ptr + 8, currency, true);
  return ptr;
}
function readMoney(ptr) {
  const view = new DataView(memory.buffer);
  return { cents: view.getBigInt64(ptr, true), currency: view.getInt32(ptr + 8, true) };
}

const OK = 0;
const ERR_UNKNOWN_PERSON = 1;
const currencyUsd = 0;

console.log("loading wasm module:", wasmPath);
console.log("exports:", Object.keys(exports).filter((k) => k.startsWith("zmp_")).join(", "));

// --- zmp_ledger_init(group_name_ptr, group_name_len, *out_handle) -> handle is a bare i64 out-param ---
const groupName = writeString("trip");
const handleOutPtr = exports.zmp_alloc(8);
const initErr = exports.zmp_ledger_init(groupName.ptr, groupName.len, handleOutPtr);
assert.equal(initErr, OK, `zmp_ledger_init failed with code ${initErr}`);
const handle = new DataView(memory.buffer).getBigUint64(handleOutPtr, true);
console.log("✓ zmp_ledger_init: handle =", handle);

// --- zmp_ledger_add_person(handle, *person) ---
const alicePtr = writePerson("alice", "Alice");
const addPersonErr = exports.zmp_ledger_add_person(handle, alicePtr);
assert.equal(addPersonErr, OK, `zmp_ledger_add_person failed with code ${addPersonErr}`);
console.log("✓ zmp_ledger_add_person: alice added");

// --- zmp_ledger_add_expense(handle, *paid_by, *amount, split_ptr, split_len): alice pays 100 cents ---
const paidByPtr = writePerson("alice", "Alice");
const moneyPtr = writeMoney(100, currencyUsd);
const splitPersonPtr = writePerson("alice", "Alice"); // one-element contiguous zmp_person array
const addExpenseErr = exports.zmp_ledger_add_expense(handle, paidByPtr, moneyPtr, splitPersonPtr, 1);
assert.equal(addExpenseErr, OK, `zmp_ledger_add_expense failed with code ${addExpenseErr}`);
console.log("✓ zmp_ledger_add_expense: 100 cents recorded");

// --- zmp_ledger_balance_of(handle, *person, *out_money) ---
const balanceOutPtr = exports.zmp_alloc(16);
const balancePersonPtr = writePerson("alice", "Alice");
const balanceErr = exports.zmp_ledger_balance_of(handle, balancePersonPtr, balanceOutPtr);
assert.equal(balanceErr, OK, `zmp_ledger_balance_of failed with code ${balanceErr}`);
const balance = readMoney(balanceOutPtr);
assert.equal(balance.cents, 0n, "alice paid 100 and owes a 100/1 share, net balance should be 0");
console.log("✓ zmp_ledger_balance_of: alice's balance =", balance.cents.toString(), "cents");

// --- the listener, through the SAME zmp_ledger_set_listener path as native ---
// The bridge getter returns the module's own trampoline's table index;
// the expense above fired BEFORE registration, so register now and fire
// another to prove synchronous delivery inside the causing call.
const listenerFnIdx = exports.zmp_wasm_sync_listener();
exports.zmp_ledger_set_listener(handle, listenerFnIdx, 42);
const expense2PaidByPtr = writePerson("alice", "Alice");
const expense2MoneyPtr = writeMoney(50, currencyUsd);
const expense2SplitPtr = writePerson("alice", "Alice"); // one-element contiguous zmp_person array
assert.equal(exports.zmp_ledger_add_expense(handle, expense2PaidByPtr, expense2MoneyPtr, expense2SplitPtr, 1), OK);
assert.equal(syncEvents.length, 1, "the listener fired synchronously inside add_expense");
assert.equal(syncEvents[0].tag, 0, "tag 0 = expense_added");
assert.equal(syncEvents[0].ctx, 42, "ctx round-tripped through the trampoline");
console.log("✓ wasm bridge: listener fired synchronously via zmp_ledger_set_listener (conformance.c's exact path)");

// --- zmp_ledger_settle: the fire-and-callback boundary, THROUGH the bridge ---
// Mirrors conformance.c: settle does not resolve inline (the async
// boundary decouples call-return from result-ready), then one
// zmp_run_event_loop() pump fires the completion through the module's
// own trampoline into env.zmp_host_settle_done.
const settleFnIdx = exports.zmp_wasm_settle_on_done();
exports.zmp_ledger_settle(handle, settleFnIdx, 7);
assert.equal(settleDone, null, "settle() must not resolve inline");
exports.zmp_run_event_loop();
assert.notEqual(settleDone, null, "the completion fires from inside zmp_run_event_loop");
assert.equal(settleDone.err, OK);
assert.equal(settleDone.ctx, 7, "ctx round-tripped through the trampoline");
assert.equal(settleDone.settlementId, "settlement-1", "identical to every other target's result");
assert.ok(settleDone.settledAtUnixMs > 0n);
console.log("✓ wasm bridge: settle resolved via zmp_ledger_settle + pump (conformance.c's exact path):", settleDone.settlementId);

// --- zmp_ledger_release: lifecycle proof — the generation check works across the wasm boundary too ---
exports.zmp_ledger_release(handle);
const secondBalanceErr = exports.zmp_ledger_balance_of(handle, balancePersonPtr, balanceOutPtr);
assert.equal(secondBalanceErr, ERR_UNKNOWN_PERSON, "a released handle must not resolve to a live object");
console.log("✓ zmp_ledger_release: handle is unusable after release (generation check works in wasm too)");

console.log("\nAll web-target assertions passed against the real wasm32-freestanding build.");
