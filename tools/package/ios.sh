#!/usr/bin/env bash
# `zmp package ios`: assemble a real LedgerCore.xcframework from the
# cross-compiled static slices — verified as far as this host honestly
# can. An .xcframework is a directory + Info.plist in Apple's documented
# layout; xcodebuild normally writes it, but nothing about the format
# requires a Mac to ASSEMBLE. What does require one is CONSUMING it
# (xcodebuild / Xcode / SwiftPM resolving the binaryTarget) — so, like
# android.sh, the verification here is DEGRADED ON PURPOSE and says so:
# plistlib parses the manifest and its LibraryPath/HeadersPath entries
# are cross-checked against what's actually on disk, `ar t` lists real
# objects in each slice, and llvm-nm asserts the zmp_ledger_* exports
# (plain binutils nm can't read Mach-O archives — guarded skip).
#
# The headers per slice are examples/ledger/core's zmp_abi.h +
# module.modulemap — the modulemap's own header comment says this exact
# reuse (`-headers <dir>` shape) is what it was designed for, and
# examples/ledger/platforms/ios/Package.swift already names
# LedgerCore.xcframework as its binaryTarget.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

echo "== 1. cross-compile the static core per iOS slice =="
zig build package-ios-libs

stage="$(mktemp -d)"
out_dir="zig-out/package-ios"
fw="$stage/LedgerCore.xcframework"
trap 'rm -rf "$stage"' EXIT

echo "== 2. stage the XCFramework layout =="
for slice in ios-arm64 ios-arm64-simulator; do
  mkdir -p "$fw/$slice/Headers"
  cp "$out_dir/$slice/libledger_core.a" "$fw/$slice/"
  cp examples/ledger/core/zmp_abi.h "$fw/$slice/Headers/"
  cp examples/ledger/core/module.modulemap "$fw/$slice/Headers/"
done
cat > "$fw/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundlePackageType</key>
  <string>XFWK</string>
  <key>XCFrameworkFormatVersion</key>
  <string>1.0</string>
  <key>AvailableLibraries</key>
  <array>
    <dict>
      <key>LibraryIdentifier</key>
      <string>ios-arm64</string>
      <key>LibraryPath</key>
      <string>libledger_core.a</string>
      <key>HeadersPath</key>
      <string>Headers</string>
      <key>SupportedArchitectures</key>
      <array><string>arm64</string></array>
      <key>SupportedPlatform</key>
      <string>ios</string>
    </dict>
    <dict>
      <key>LibraryIdentifier</key>
      <string>ios-arm64-simulator</string>
      <key>LibraryPath</key>
      <string>libledger_core.a</string>
      <key>HeadersPath</key>
      <string>Headers</string>
      <key>SupportedArchitectures</key>
      <array><string>arm64</string></array>
      <key>SupportedPlatform</key>
      <string>ios</string>
      <key>SupportedPlatformVariant</key>
      <string>simulator</string>
    </dict>
  </array>
</dict>
</plist>
EOF

rm -rf "$out_dir/LedgerCore.xcframework"
cp -r "$fw" "$out_dir/LedgerCore.xcframework"

echo "== 3. HONESTLY-DEGRADED VERIFY (no Xcode here — plist + layout + symbols only) =="
python3 - "$out_dir/LedgerCore.xcframework" <<'PYEOF'
import plistlib, sys, os
fw = sys.argv[1]
with open(os.path.join(fw, "Info.plist"), "rb") as f:
    plist = plistlib.load(f)
assert plist["CFBundlePackageType"] == "XFWK"
assert plist["XCFrameworkFormatVersion"] == "1.0"
libs = plist["AvailableLibraries"]
assert len(libs) == 2, libs
# Cross-check the plist's claims against what is actually on disk —
# walked FROM the parsed plist, not hardcoded, so a drifted entry fails.
for lib in libs:
    slice_dir = os.path.join(fw, lib["LibraryIdentifier"])
    assert os.path.isfile(os.path.join(slice_dir, lib["LibraryPath"])), lib
    headers = os.path.join(slice_dir, lib["HeadersPath"])
    assert os.path.isfile(os.path.join(headers, "zmp_abi.h")), lib
    assert os.path.isfile(os.path.join(headers, "module.modulemap")), lib
variants = {lib.get("SupportedPlatformVariant") for lib in libs}
assert variants == {None, "simulator"}, variants
print("✓ Info.plist: parses, two slices, every LibraryPath/HeadersPath entry exists on disk")
PYEOF

for slice in ios-arm64 ios-arm64-simulator; do
  a="$out_dir/LedgerCore.xcframework/$slice/libledger_core.a"
  n_objs="$(ar t "$a" | wc -l)"
  [ "$n_objs" -gt 0 ] || { echo "FAIL: $a lists no objects"; exit 1; }
  if command -v llvm-nm >/dev/null 2>&1; then
    for sym in zmp_ledger_init zmp_ledger_settle zmp_ledger_set_listener; do
      llvm-nm "$a" 2>/dev/null | grep "_$sym$" >/dev/null || { echo "FAIL: $a lacks $sym"; exit 1; }
    done
    echo "✓ $slice: $n_objs object(s), zmp_ledger_* exports present (llvm-nm)"
  else
    echo "✓ $slice: $n_objs object(s) (llvm-nm absent — symbol check skipped, stated)"
  fi
done

echo
echo "== zmp package ios: assembled + structurally verified =="
echo "   artifact: $out_dir/LedgerCore.xcframework"
echo "   a Mac consumer copies it next to examples/ledger/platforms/ios/Package.swift"
echo "   (whose binaryTarget already names it) — xcodebuild/Xcode never consumed"
echo "   it here; the layout matches Apple's documented format, unproven against Xcode."
