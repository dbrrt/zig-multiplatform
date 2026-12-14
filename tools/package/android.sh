#!/usr/bin/env bash
# `zmp package android`: assemble a real AAR from the cross-compiled
# shared C-ABI cores — and verify it as far as this host honestly can.
#
# web.sh's doctrine is assemble → pack → install into a disposable
# consumer → RUN. The run half needs Gradle/AGP and a device, neither of
# which exists here, so this script's verification is DEGRADED ON
# PURPOSE and says so: structural asserts on the zip layout, a stdlib
# XML parse of the manifest (no xmllint — GitHub's Ubuntu image does
# not ship it), readelf/nm on every packed .so (right machine, DYN type,
# the zmp_ledger_* exports actually present), and a class listing of
# classes.jar when kotlinc built one. Never consumed by Gradle, never
# run on a device — that is the stated residual, not a hidden one.
#
# Two more residuals stated up front:
#  - the .so is the plain C-ABI core, NOT the JNI glue: the generated
#    LedgerJni.generated.c needs bionic's libc headers and <jni.h>, which
#    ship with the NDK zig doesn't bundle. A consumer compiles that one
#    file with the NDK against this .so (it's shipped in the AAR under
#    jni-src/ so the AAR is self-describing).
#  - classes.jar (the generated Kotlin binding) is kotlinc-guarded, and a
#    real AAR would declare kotlin-stdlib as a Maven dep via a POM this
#    offline artifact has no resolver to exercise.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

echo "== 1. cross-compile the shared C-ABI core for every Android ABI =="
zig build package-android-libs

stage="$(mktemp -d)"
out_dir="zig-out/package-android"
trap 'rm -rf "$stage"' EXIT

echo "== 2. stage the AAR layout =="
mkdir -p "$stage/aar/jni/arm64-v8a" "$stage/aar/jni/x86_64" "$stage/aar/jni-src"
cp "$out_dir/jni/arm64-v8a/libledger_core.so" "$stage/aar/jni/arm64-v8a/"
cp "$out_dir/jni/x86_64/libledger_core.so" "$stage/aar/jni/x86_64/"
# The glue a consumer compiles with the NDK (see the header comment).
cp examples/ledger/platforms/android/ledger/src/main/kotlin/com/example/ledger/Generated/LedgerJni.generated.c "$stage/aar/jni-src/"
cp examples/ledger/core/zmp_abi.h "$stage/aar/jni-src/"
cat > "$stage/aar/AndroidManifest.xml" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="com.example.ledger" />
EOF
: > "$stage/aar/R.txt"

if command -v kotlinc >/dev/null 2>&1; then
  echo "== 2b. classes.jar: the generated Kotlin binding, compiled by kotlinc =="
  kotlinc examples/ledger/platforms/android/ledger/src/main/kotlin/com/example/ledger/Generated/Ledger.generated.kt \
    -d "$stage/aar/classes.jar"
  echo "   (note: a consumer must supply kotlin-stdlib — a real AAR declares it via a Maven POM)"
else
  echo "== 2b. classes.jar SKIPPED: kotlinc not found (hosted CI has one) =="
fi

echo "== 3. zip the AAR =="
(cd "$stage/aar" && zip -qr "$stage/ledger.aar" .)
mkdir -p "$out_dir"
cp "$stage/ledger.aar" "$out_dir/ledger.aar"

echo "== 4. HONESTLY-DEGRADED VERIFY (no Gradle/device here — structure + symbols only) =="
listing="$(unzip -l "$out_dir/ledger.aar")"
for entry in "AndroidManifest.xml" "jni/arm64-v8a/libledger_core.so" "jni/x86_64/libledger_core.so" "jni-src/LedgerJni.generated.c" "jni-src/zmp_abi.h"; do
  echo "$listing" | grep -q "$entry" || { echo "FAIL: $entry missing from the AAR"; exit 1; }
done
echo "✓ zip layout: manifest + both ABI .so files + the NDK-compilable glue source"

python3 - "$stage/aar/AndroidManifest.xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
pkg = root.attrib.get("package")
if pkg != "com.example.ledger":
    raise SystemExit(f"FAIL: AndroidManifest.xml package is {pkg!r}")
print("✓ AndroidManifest.xml: well-formed, right package")
PY

check_so() {
  local so="$1" machine="$2"
  readelf -h "$so" | grep -q "Machine:.*$machine" || { echo "FAIL: $so is not $machine"; exit 1; }
  readelf -h "$so" | grep -q "Type:.*DYN" || { echo "FAIL: $so is not a shared object"; exit 1; }
  for sym in zmp_ledger_init zmp_ledger_add_expense zmp_ledger_settle zmp_ledger_set_listener zmp_run_event_loop; do
    nm -D --defined-only "$so" | grep " $sym\$" >/dev/null || { echo "FAIL: $so does not export $sym"; exit 1; }
  done
}
check_so "$stage/aar/jni/arm64-v8a/libledger_core.so" "AArch64"
check_so "$stage/aar/jni/x86_64/libledger_core.so" "X86-64"
echo "✓ both .so files: right ELF machine, DYN, the zmp_ledger_* C ABI actually exported"

if [ -f "$stage/aar/classes.jar" ]; then
  unzip -l "$stage/aar/classes.jar" | grep -q "com/example/ledger/generated/Ledger.class" \
    || { echo "FAIL: classes.jar lacks the generated binding classes"; exit 1; }
  echo "✓ classes.jar: the generated Kotlin binding classes are inside"
fi

echo
echo "== zmp package android: assembled + structurally verified =="
echo "   artifact: $out_dir/ledger.aar"
echo "   residuals (stated, not hidden): never opened by Gradle, never run on a"
echo "   device; the JNI glue in jni-src/ needs an NDK compile on the consumer's"
echo "   side; classes.jar needs kotlin-stdlib from Maven."
