// swift-tools-version:5.9
//
// GENERATED package manifest — `zmp package --target ios` emits this
// alongside the XCFramework binary target. App projects add this package
// as a normal SPM dependency; the ledger core underneath is opaque to them.
import PackageDescription

let package = Package(
    name: "Ledger",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "Ledger", targets: ["Ledger"]),
    ],
    targets: [
        // Compiled Zig core, sliced per (arch, OS, simulator) and assembled
        // into an XCFramework by `zmp package`.
        .binaryTarget(name: "LedgerCore", path: "LedgerCore.xcframework"),
        .target(
            name: "Ledger",
            dependencies: ["LedgerCore"],
            path: "Sources/Ledger",
            // Generated/ is `tools/gen-swift` output kept as a reference
            // artifact, not a compile member: it redefines Money, Person,
            // Receipt, Currency, LedgerError, SyncEvent and Ledger, so
            // including it fails the build with duplicate definitions (and
            // its `deinit` calls zmp_ledger_release without importing
            // LedgerCore). Completing those bodies for real is Phase 2+
            // scope; regenerate with `./tools/zmp gen swift`, never by hand.
            exclude: ["Generated"]
        ),
    ]
)
