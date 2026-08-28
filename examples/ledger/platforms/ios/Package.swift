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
            // Generated/ is `tools/gen-swift` output — a COMPLETE parallel
            // binding (real marshaling bodies, compiled and run against
            // the native core by `zig build swift-generated-test`), still
            // excluded here because it redefines Money, Person, Receipt,
            // Currency, LedgerError, SyncEvent and Ledger: this target
            // ships the hand-written surface (labeled parameters, Date
            // ergonomics — genabi can't reflect Zig param names yet), and
            // including both fails with duplicate definitions. Regenerate
            // with `./tools/zmp gen swift`, never by hand.
            exclude: ["Generated"]
        ),
    ]
)
