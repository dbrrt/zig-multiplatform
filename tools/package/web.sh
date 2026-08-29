#!/usr/bin/env bash
# `zmp package web` (§8.1/§8.3, the design doc's `zmp package`): assembles
# a real, installable npm package for the ledger web binding.
#
# The package ships PLAIN JAVASCRIPT as `main`, not the raw .ts source —
# a real constraint this script found by trying the source-only approach
# first: Node's own built-in type-stripping explicitly refuses to run
# under node_modules (`ERR_UNSUPPORTED_NODE_MODULES_TYPE_STRIPPING`), so
# an installed dependency can't lean on it the way a project's own local
# files can. The fix uses Node's own public `node:module`
# `stripTypeScriptTypes()` API to strip the generated .ts at pack time —
# no external tsc, still the same "no build step our own toolchain can't
# perform" honesty this project holds itself to elsewhere, just a
# different Node API than the one that works for local source files.
# The original .ts ships alongside for source-level/bundler consumers.
#
# This script does not just assemble files and declare victory — it packs
# a real tarball with `npm pack`, installs THAT tarball into a disposable
# scratch project, and imports from the installed copy to prove the
# package is actually consumable, not merely present.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

web_dir="examples/ledger/platforms/web"
stage_dir="$(mktemp -d)"

echo "== 1. ensure fresh artifacts =="
zig build wasm
cp zig-out/targets/wasm32-web/ledger_core.wasm "$web_dir/ledger_core.wasm"
zig build bindings-wasm32
node tools/genabi/run-wasm32.mjs tools/genabi/sample-output.wasm32.json
node tools/gen-ts/generate.mjs tools/genabi/sample-output.wasm32.json "$web_dir/src/generated/ledger.generated.ts"

echo "== 2. stage the package (strip types for main, keep .ts for source consumers) =="
cp "$web_dir/package.json" "$stage_dir/package.json"
cp "$web_dir/ledger_core.wasm" "$stage_dir/ledger_core.wasm"
cp "$web_dir/src/generated/ledger.generated.ts" "$stage_dir/ledger.generated.ts"
node -e "
const { stripTypeScriptTypes } = require('node:module');
const fs = require('node:fs');
const src = fs.readFileSync('$stage_dir/ledger.generated.ts', 'utf8');
const js = stripTypeScriptTypes(src, { mode: 'strip', sourceMap: false });
fs.writeFileSync('$stage_dir/ledger.generated.js', js);
" 2>&1 | grep -v ExperimentalWarning | grep -v trace-warnings || true

echo "== 3. npm pack =="
tarball="$(cd "$stage_dir" && npm pack --silent)"
tarball_path="$stage_dir/$tarball"
echo "packed: $tarball_path"

echo "== 4. install the packed tarball into a disposable consumer project and prove it actually works =="
consumer_dir="$(mktemp -d)"
(
  cd "$consumer_dir"
  npm init -y > /dev/null 2>&1
  npm install "$tarball_path" --silent > /dev/null 2>&1
)

cat > "$consumer_dir/verify.mjs" <<'EOF'
// Imports the INSTALLED package (node_modules/@zmp/ledger-web), not the
// source tree — the real proof this package works standalone.
import { readFile } from "node:fs/promises";
import { strict as assert } from "node:assert";
import { Ledger, setCoreLoader, zmpCallbackImports } from "@zmp/ledger-web";

const wasmPath = new URL("./node_modules/@zmp/ledger-web/ledger_core.wasm", import.meta.url);
const bytes = await readFile(wasmPath);
setCoreLoader(() =>
  WebAssembly.instantiate(bytes, { env: { zmp_host_now_ms: () => Date.now(), ...zmpCallbackImports() } }).then((r) => r.instance),
);

const ledger = await Ledger.create("trip");
await ledger.addPerson({ id: "alice", display_name: "Alice" });
await ledger.addExpense(
  { id: "alice", display_name: "Alice" },
  { cents: 100n, currency: "usd" },
  [{ id: "alice", display_name: "Alice" }],
);
const balance = await ledger.balanceOf({ id: "alice", display_name: "Alice" });
assert.equal(balance.cents, 0n);
const receipt = await ledger.settle();
assert.equal(receipt.settlement_id, "settlement-1");
console.log("✓ installed @zmp/ledger-web package works: balance =", balance.cents.toString(), "settlement =", receipt.settlement_id);
EOF

node "$consumer_dir/verify.mjs"

rm -rf "$stage_dir" "$consumer_dir"
echo "== zmp package web: OK =="
