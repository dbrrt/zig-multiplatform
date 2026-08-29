const std = @import("std");

/// The cross-compile matrix (`zig build matrix`): every platform/arch pair
/// the ledger core is expected to build for, each landing in its own
/// isolated output directory under zig-out/targets/<name>/. This is the
/// §5 "platform backends" table made executable — a platform is supported
/// exactly when its row here compiles.
///
/// All rows compile as *static libraries* from a Linux host with no
/// platform SDK: Zig is the cross-compiler (§1). What still needs the
/// real platform: linking a .dylib/XCFramework against Apple system libs
/// (Mac + Xcode), packaging an AAR (Android SDK), signing — i.e. the
/// steps after compilation, exactly as the design doc scopes it.
const matrix_targets = [_]struct { name: []const u8, query: std.Target.Query }{
    .{ .name = "linux-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux } },
    .{ .name = "linux-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux } },
    .{ .name = "windows-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .windows } },
    .{ .name = "macos-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos } },
    .{ .name = "macos-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos } },
    .{ .name = "ios-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios } },
    .{ .name = "ios-sim-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .abi = .simulator } },
    .{ .name = "android-aarch64", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android } },
    .{ .name = "android-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .android } },
};

/// Pairs vendor/sqlite/sqlite3.c with one zmp_std module instance exactly
/// on the targets whose platform file declares `caps.has_db = true` —
/// the two MUST stay in agreement or has_db targets hit undefined
/// `sqlite3_*` symbols at final link (and a linked-but-flagged-false
/// target would carry dead weight). The pairing, in both places:
///   true:  linux-non-android (zig bundles glibc/musl headers) and
///          macos (zig bundles Apple's libc headers) —
///          runtime/platform/linux.zig + apple.zig's macos arm
///   false: android (bionic headers ship with the NDK, which zig does
///          not bundle — sqlite3.c can't even find <stdio.h> here),
///          ios (Apple SDK headers, same story), windows (can't be
///          run-verified here, the platform's own honesty rule), wasm,
///          other
/// Accepted cost: `zig build matrix` compiles sqlite3.c once per has_db
/// row — flagged in vendor/sqlite/README.md; no -Ddb=off knob, which
/// would decouple exactly this pairing.
fn attachSqlite(zmp_std: *std.Build.Module, b: *std.Build, target: std.Build.ResolvedTarget) void {
    const os = target.result.os.tag;
    const has_db = (os == .linux and !target.result.abi.isAndroid()) or os == .macos;
    if (!has_db) return;
    zmp_std.link_libc = true;
    zmp_std.addIncludePath(b.path("vendor/sqlite"));
    zmp_std.addCSourceFile(.{
        .file = b.path("vendor/sqlite/sqlite3.c"),
        // Flag rationale lives in vendor/sqlite/README.md.
        .flags = &.{ "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_THREADSAFE=1" },
    });
}

/// Wires the three-module dependency chain (zmp <- zmp_std <- ledger core)
/// for one resolved target. Each target gets its own module instances —
/// modules carry their target, so they cannot be shared across rows.
fn coreModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) struct {
    zmp: *std.Build.Module,
    zmp_std: *std.Build.Module,
    api: *std.Build.Module,
    lib_root: *std.Build.Module,
    // Returned only so a caller that needs to set a module-wide flag on
    // the whole graph (see `setPic` and the Swift step) can reach it;
    // nothing imports it directly.
    abihash: *std.Build.Module,
} {
    const zmp = b.createModule(.{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = target,
        .optimize = optimize,
    });
    const zmp_std = b.createModule(.{
        .root_source_file = b.path("zmp-std/std.zig"),
        .target = target,
        .optimize = optimize,
    });
    zmp_std.addImport("zmp", zmp);
    attachSqlite(zmp_std, b, target);
    const api = b.createModule(.{
        .root_source_file = b.path("examples/ledger/core/api.zig"),
        .target = target,
        .optimize = optimize,
    });
    api.addImport("zmp", zmp);
    api.addImport("zmp_std", zmp_std);
    const lib_root = b.createModule(.{
        .root_source_file = b.path("examples/ledger/core/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_root.addImport("zmp", zmp);
    lib_root.addImport("zmp_std", zmp_std);
    lib_root.addImport("api", api);
    // The same comptime structural fingerprint genabi embeds in
    // zmp.abi.json's `abi_hash` field, exported here for real as
    // `zmp_abi_hash()` — see abihash.zig's doc comment for why sharing
    // this one function (not genabi's full reflection machinery) is
    // what keeps the two values guaranteed to agree.
    const abihash = b.createModule(.{
        .root_source_file = b.path("tools/genabi/abihash.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_root.addImport("abihash", abihash);
    return .{ .zmp = zmp, .zmp_std = zmp_std, .api = api, .lib_root = lib_root, .abihash = abihash };
}

/// Builds `genabi` for one target. Compiling it more than once (see
/// `build`'s host + wasm32-wasi calls) is what makes the manifest's
/// `wire` layout correct per-target instead of silently host-shaped.
fn buildGenabi(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const mods = coreModules(b, target, optimize);
    const root = b.createModule(.{
        .root_source_file = b.path("tools/genabi/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("target_api", mods.api);
    // The SAME file as target_api's root, as embeddable source: genabi
    // scans it for parameter names (@typeInfo has none). Wired adjacent
    // to the module import so retargeting one cannot silently leave the
    // other stale.
    root.addAnonymousImport("target_api_source", .{ .root_source_file = b.path("examples/ledger/core/api.zig") });
    const wire_mod = b.createModule(.{
        .root_source_file = b.path("examples/ledger/core/wire.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("target_wire", wire_mod);
    return b.addExecutable(.{ .name = "genabi", .root_module = root });
}

/// Assembles the compoze ABI layer (compoze/abi/root.zig) bound to one
/// app module for one target: the module graph zmp <- compoze <- abi with
/// `compoze_app` mapped to the app's root file. Every compoze host
/// artifact — native static lib for GTK, wasm executable for the DOM —
/// is one of these plus a wrapper.
fn compozeAbiModule(b: *std.Build, app_root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return compozeAbiModuleImpl(b, app_root, target, optimize, false);
}

/// `pic = true` variant for the Swift binding, same reason as
/// `swift_mods.pic = true` on the ledger core below: the Swift driver
/// links PIE executables, so the default (non-PIC) static lib fails with
/// R_X86_64_32S relocation errors, and PIC is what an iOS framework needs
/// anyway.
fn compozeAbiModuleImpl(b: *std.Build, app_root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, pic: bool) *std.Build.Module {
    const zmp = b.createModule(.{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = target,
        .optimize = optimize,
    });
    const compoze = b.createModule(.{
        .root_source_file = b.path("compoze/compoze.zig"),
        .target = target,
        .optimize = optimize,
    });
    const app = b.createModule(.{
        .root_source_file = b.path(app_root),
        .target = target,
        .optimize = optimize,
    });
    app.addImport("compoze", compoze);
    // Apps that drive a zmp core directly (the ledger demo) get the same
    // zmp + api modules the ledger's own tests use; the counter ignores
    // them. Unused imports cost nothing.
    app.addImport("zmp", zmp);
    const zmp_std = b.createModule(.{
        .root_source_file = b.path("zmp-std/std.zig"),
        .target = target,
        .optimize = optimize,
    });
    zmp_std.addImport("zmp", zmp);
    attachSqlite(zmp_std, b, target);
    const api = b.createModule(.{
        .root_source_file = b.path("examples/ledger/core/api.zig"),
        .target = target,
        .optimize = optimize,
    });
    api.addImport("zmp", zmp);
    api.addImport("zmp_std", zmp_std);
    app.addImport("api", api);
    const abi = b.createModule(.{
        .root_source_file = b.path("compoze/abi/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    abi.addImport("zmp", zmp);
    abi.addImport("compoze", compoze);
    abi.addImport("compoze_app", app);
    if (pic) {
        inline for (.{ zmp, compoze, app, zmp_std, api, abi }) |mod| {
            mod.pic = true;
        }
    }
    return abi;
}

/// Locates the JDK's `<jni.h>`/`<jni_md.h>` for the Android JNI bridge's
/// host build (compoze/adapters/android/jni/compoze_jni.c): resolved
/// from wherever `javac` is on PATH, not JAVA_HOME, since this host uses
/// sdkman's `current` symlink rather than that env var. Best-effort:
/// callers get `null` (and skip the whole android-jni step) when no JDK
/// is on PATH — the same lazy-discipline as the `gtk` step's pkg-config
/// check, so a JDK-less machine is unaffected by every other step.
fn findJniIncludeDirs(b: *std.Build) ?struct { base: []const u8, platform: []const u8 } {
    // Not realpath-resolved: sdkman's `.../current/bin/javac` is itself a
    // symlink to the versioned JDK, but `.../current/include/jni.h`
    // resolves through that same symlink at compile time regardless —
    // no need to canonicalize just to find JAVA_HOME's sibling dir.
    const javac_path = b.findProgram(&.{"javac"}, &.{}) catch return null;
    const bin_dir = std.fs.path.dirname(javac_path) orelse return null; // .../bin
    const home = std.fs.path.dirname(bin_dir) orelse return null; // JAVA_HOME
    const base = std.fs.path.join(b.allocator, &.{ home, "include" }) catch return null;
    // The per-OS subdirectory holding jni_md.h — this repo's JNI host
    // verification only ever runs on Linux (the environment this file's
    // own target-detection already assumes for the `gtk` step). Missing
    // headers surface as a C compile error when the step actually runs,
    // same lazy-failure discipline as `gtk`'s pkg-config.
    const platform = std.fs.path.join(b.allocator, &.{ base, "linux" }) catch return null;
    return .{ .base = base, .platform = platform };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- Phase 2: what a consuming project's build.zig actually gets
    // via `b.dependency("zmp", .{}).module("zmp")` /
    // `.module("zmp_std")`, per build.zig.zon. `b.addModule` (not
    // `coreModules`'s internal `b.createModule`) is what makes a module
    // visible outside this build.zig at all — registered exactly once,
    // here, for the target/optimize the CONSUMER asked for (not
    // `coreModules`'s many other internal calls, one per matrix row/
    // wasm target/genabi build, which stay build-local via
    // `createModule` since a consumer never needs those).
    const public_zmp = b.addModule("zmp", .{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = target,
        .optimize = optimize,
    });
    const public_zmp_std = b.addModule("zmp_std", .{
        .root_source_file = b.path("zmp-std/std.zig"),
        .target = target,
        .optimize = optimize,
    });
    public_zmp_std.addImport("zmp", public_zmp);
    attachSqlite(public_zmp_std, b, target);

    // compoze: the multiplatform UI library (compoze/README.md). Pure Zig,
    // platform-independent by construction — it imports nothing, not even
    // zmp (only the ABI layer under compoze/abi/ needs zmp's HandleTable).
    const public_compoze = b.addModule("compoze", .{
        .root_source_file = b.path("compoze/compoze.zig"),
        .target = target,
        .optimize = optimize,
    });
    _ = public_compoze;

    // --- host-native static library (default `zig build`) ---
    const host_mods = coreModules(b, target, optimize);
    const core_lib = b.addLibrary(.{
        .name = "ledger_core",
        .linkage = .static,
        .root_module = host_mods.lib_root,
    });
    b.installArtifact(core_lib);

    // --- binding-conformance test (§8.2): a real C program exercising the
    // native static library through the actual zmp_abi.h C ABI, running
    // the same sequence of operations examples/ledger/platforms/web/test/
    // generated.test.mjs runs against the wasm build through the
    // generated TS binding. This is what proves §1's "one binary
    // semantics everywhere" claim rather than just asserting it — and,
    // separately, the first test of any kind that calls lib.zig's
    // exported C functions on the native target at all.
    const conformance_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    conformance_mod.addCSourceFile(.{ .file = b.path("examples/ledger/core/conformance.c"), .flags = &.{"-std=c11"} });
    conformance_mod.addIncludePath(b.path("examples/ledger/core"));
    conformance_mod.linkLibrary(core_lib);
    const conformance_exe = b.addExecutable(.{
        .name = "conformance",
        .root_module = conformance_mod,
    });
    const run_conformance = b.addRunArtifact(conformance_exe);
    const conformance_step = b.step("conformance", "Run the native C ABI conformance test against the host static library");
    conformance_step.dependOn(&run_conformance.step);

    // --- Linux GTK4 desktop shell (examples/ledger/platforms/linux-gtk) ---
    // The same shape as the conformance module above — a C host consuming
    // the host static lib through zmp_abi.h — but a real GUI application:
    // GTK4 from the system (pkg-config), so it needs libgtk-4-dev
    // installed. Deliberately NOT in the default install or the test
    // step: build-graph laziness means pkg-config only runs when the
    // `gtk` step itself is requested, keeping every other step working
    // on machines without GTK headers.
    const gtk_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    gtk_mod.addCSourceFile(.{ .file = b.path("examples/ledger/platforms/linux-gtk/main.c"), .flags = &.{"-std=c11"} });
    gtk_mod.addIncludePath(b.path("examples/ledger/core"));
    gtk_mod.linkLibrary(core_lib);
    // pkg-config resolves gtk4's whole flag closure (glib, cairo, pango
    // include dirs) — the raw-path fallback below it can't; tools/zmp's
    // `desktop` case pre-checks `pkg-config --exists gtk4` so a missing
    // dev package fails with instructions instead of a linker error.
    gtk_mod.linkSystemLibrary("gtk4", .{});
    const gtk_exe = b.addExecutable(.{ .name = "ledger-gtk", .root_module = gtk_mod });
    const install_gtk = b.addInstallArtifact(gtk_exe, .{ .dest_dir = .{ .override = .{ .custom = "desktop" } } });
    const gtk_step = b.step("gtk", "Build the Linux GTK4 desktop shell (requires gtk4 via pkg-config)");
    gtk_step.dependOn(&install_gtk.step);
    const run_gtk = b.addRunArtifact(gtk_exe);
    const gtk_run_step = b.step("gtk-run", "Build and launch the Linux GTK4 desktop shell");
    gtk_run_step.dependOn(&run_gtk.step);

    // --- compoze hosts (compoze/adapters/*) -------------------------------
    // Same lazy discipline as `gtk`: pkg-config only runs when a compoze
    // GTK step is requested, so GTK-less machines are unaffected.
    {
        const demos = [_]struct { name: []const u8, app: []const u8, main_c: []const u8 }{
            .{ .name = "compoze-counter-gtk", .app = "compoze/examples/counter/app.zig", .main_c = "compoze/examples/counter/host_gtk/main.c" },
            .{ .name = "compoze-ledger-gtk", .app = "compoze/examples/ledger-ui/app.zig", .main_c = "compoze/examples/ledger-ui/host_gtk/main.c" },
            .{ .name = "compoze-explorer-gtk", .app = "compoze/explorer/app.zig", .main_c = "compoze/explorer/host_gtk/main.c" },
        };
        inline for (demos) |demo| {
            const app_lib = b.addLibrary(.{
                .name = demo.name ++ "-core",
                .linkage = .static,
                .root_module = compozeAbiModule(b, demo.app, target, optimize),
            });
            const host_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
            host_mod.addCSourceFile(.{ .file = b.path("compoze/adapters/gtk4/compoze_gtk.c"), .flags = &.{"-std=c11"} });
            host_mod.addCSourceFile(.{ .file = b.path(demo.main_c), .flags = &.{"-std=c11"} });
            host_mod.addIncludePath(b.path("compoze/abi"));
            host_mod.linkLibrary(app_lib);
            host_mod.linkSystemLibrary("gtk4", .{});
            const exe = b.addExecutable(.{ .name = demo.name, .root_module = host_mod });
            const install = b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .{ .custom = "desktop" } } });
            const step = b.step(demo.name, "Build the " ++ demo.name ++ " demo (requires gtk4 via pkg-config)");
            step.dependOn(&install.step);
            const run = b.addRunArtifact(exe);
            const run_step = b.step(demo.name ++ "-run", "Build and launch " ++ demo.name);
            run_step.dependOn(&run.step);
        }
    }

    // compoze-web: the counter compiled to wasm32-freestanding plus the DOM
    // adapter and host page staged into zig-out/compoze-web/, ready for
    // `node tools/compoze/serve.mjs zig-out/compoze-web 8731` or the Node
    // fake-DOM test (compoze/adapters/web/test/dom-adapter.test.mjs).
    {
        const wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
        const counter_wasm = b.addExecutable(.{
            .name = "compoze_counter",
            .root_module = compozeAbiModule(b, "compoze/examples/counter/app.zig", wasm_target, optimize),
        });
        counter_wasm.entry = .disabled;
        counter_wasm.rdynamic = true;
        const web_step = b.step("compoze-web", "Build the compoze counter wasm + stage the web demo into zig-out/compoze-web/");
        web_step.dependOn(&b.addInstallArtifact(counter_wasm, .{ .dest_dir = .{ .override = .{ .custom = "compoze-web" } } }).step);
        web_step.dependOn(&b.addInstallFileWithDir(b.path("compoze/adapters/web/index.html"), .{ .custom = "compoze-web" }, "index.html").step);
        web_step.dependOn(&b.addInstallFileWithDir(b.path("compoze/adapters/web/compoze-dom.mjs"), .{ .custom = "compoze-web" }, "compoze-dom.mjs").step);

        // The ledger demo, same adapter, second page.
        const ledger_wasm = b.addExecutable(.{
            .name = "compoze_ledger",
            .root_module = compozeAbiModule(b, "compoze/examples/ledger-ui/app.zig", wasm_target, optimize),
        });
        ledger_wasm.entry = .disabled;
        ledger_wasm.rdynamic = true;
        web_step.dependOn(&b.addInstallArtifact(ledger_wasm, .{ .dest_dir = .{ .override = .{ .custom = "compoze-web" } } }).step);
        web_step.dependOn(&b.addInstallFileWithDir(b.path("compoze/adapters/web/ledger.html"), .{ .custom = "compoze-web" }, "ledger.html").step);

        // The component explorer, same adapter, third page (responsive —
        // it is also the suite's mobile story).
        const explorer_wasm = b.addExecutable(.{
            .name = "compoze_explorer",
            .root_module = compozeAbiModule(b, "compoze/explorer/app.zig", wasm_target, optimize),
        });
        explorer_wasm.entry = .disabled;
        explorer_wasm.rdynamic = true;
        web_step.dependOn(&b.addInstallArtifact(explorer_wasm, .{ .dest_dir = .{ .override = .{ .custom = "compoze-web" } } }).step);
        web_step.dependOn(&b.addInstallFileWithDir(b.path("compoze/adapters/web/explorer.html"), .{ .custom = "compoze-web" }, "explorer.html").step);
    }

    // --- Swift binding sample (examples/ledger/platforms/ios) ------------
    // Compiles the REAL hand-written Swift binding (Sources/Ledger/*.swift)
    // together with a console sample, and links it against the core static
    // library — `import LedgerCore` resolves through
    // examples/ledger/core/module.modulemap here and through the
    // XCFramework's own module map on iOS, from the identical source line.
    //
    // Not SwiftPM: the package's `binaryTarget` XCFramework is
    // Apple-platform-only and doesn't exist in this repo, and branching
    // Package.swift for Linux would stop it describing what an iOS app
    // actually consumes. `swiftc` directly is also the honest analogue of
    // how the GTK shell is built — build.zig plus the platform toolchain,
    // no second build system.
    //
    // Its own PIC library instance: the Swift driver links PIE
    // executables, so the default (non-PIC) libledger_core.a fails with
    // R_X86_64_32S relocation errors. A separate instance keeps the
    // default lib and the C conformance test byte-identical to before, and
    // PIC is what an iOS framework needs anyway.
    {
        const swift_mods = coreModules(b, target, optimize);
        inline for (.{ swift_mods.zmp, swift_mods.zmp_std, swift_mods.api, swift_mods.lib_root, swift_mods.abihash }) |mod| {
            mod.pic = true;
        }
        const swift_core_lib = b.addLibrary(.{
            .name = "ledger_core_pic",
            .linkage = .static,
            .root_module = swift_mods.lib_root,
        });

        const ios = "examples/ledger/platforms/ios/";
        // -swift-version 5, deliberately: Swift 6's strict concurrency
        // checking rejects the Unmanaged/@convention(c) trampolines the C
        // ABI requires, and 5 is the language mode Package.swift's
        // swift-tools-version:5.9 gives the real iOS build — so this
        // checks the binding under the same rules Xcode would.
        const swiftc = b.addSystemCommand(&.{ "swiftc", "-swift-version", "5" });
        swiftc.addArg("-Xcc");
        swiftc.addPrefixedFileArg("-fmodule-map-file=", b.path("examples/ledger/core/module.modulemap"));
        swiftc.addArg("-Xcc");
        swiftc.addPrefixedDirectoryArg("-I", b.path("examples/ledger/core"));
        swiftc.addFileArg(b.path(ios ++ "Sources/Ledger/Ledger.swift"));
        swiftc.addFileArg(b.path(ios ++ "Sources/Ledger/Marshal.swift"));
        swiftc.addFileArg(b.path(ios ++ "Sources/Ledger/Runtime.swift"));
        swiftc.addFileArg(b.path(ios ++ "Sample/Console/Verify.swift"));
        swiftc.addFileArg(swift_core_lib.getEmittedBin());
        swiftc.addArg("-o");
        const swift_bin = swiftc.addOutputFileArg("ledger-swift-sample");

        const install_swift = b.addInstallFileWithDir(swift_bin, .{ .custom = "swift" }, "ledger-swift-sample");
        const swift_sample_step = b.step("swift-sample", "Compile the iOS Swift binding + console sample against the core static lib (requires swiftc)");
        swift_sample_step.dependOn(&install_swift.step);

        // The SwiftUI sample can't be *compiled* anywhere in this repo —
        // `import SwiftUI` needs the Apple SDK — but it can be parsed, and
        // that is enough to keep it from rotting into syntax errors
        // unnoticed. Syntax only: no type checking, no SDK.
        const swift_parse = b.addSystemCommand(&.{ "swiftc", "-parse", "-swift-version", "5" });
        swift_parse.addFileArg(b.path(ios ++ "Sample/App/LedgerApp.swift"));
        swift_parse.addFileArg(b.path(ios ++ "Sample/App/ContentView.swift"));
        swift_parse.addFileArg(b.path(ios ++ "Sample/App/LedgerViewModel.swift"));
        swift_sample_step.dependOn(&swift_parse.step);

        // Step.Run.create rather than addSystemCommand: argv[0] is the
        // swiftc-produced binary itself, which only exists as a lazy path.
        const run_swift = std.Build.Step.Run.create(b, "run ledger-swift-sample");
        run_swift.addFileArg(swift_bin);
        const swift_test_step = b.step("swift-test", "Run the Swift console sample: the binding's marshaling exercised against the real core");
        swift_test_step.dependOn(&run_swift.step);

        // --- the GENERATED Swift binding, compiled and run ---------------
        // Same shape as swift-test above but over tools/gen-swift's output
        // (Sources/Ledger/Generated/*.swift, checked in) plus
        // VerifyGenerated.swift — the same assertion sequence adapted to
        // the generated unlabeled-parameter surface. This is what upgrades
        // gen-swift from "emits types that compile" to "emits marshaling
        // that runs": a generator bug fails here, on this host, not on the
        // first device build. Its own PIC lib instance, same reason as
        // swift_core_lib's.
        const gen_swift_mods = coreModules(b, target, optimize);
        inline for (.{ gen_swift_mods.zmp, gen_swift_mods.zmp_std, gen_swift_mods.api, gen_swift_mods.lib_root, gen_swift_mods.abihash }) |mod| {
            mod.pic = true;
        }
        const gen_swift_core_lib = b.addLibrary(.{
            .name = "ledger_core_pic_gen",
            .linkage = .static,
            .root_module = gen_swift_mods.lib_root,
        });
        const gen_swiftc = b.addSystemCommand(&.{ "swiftc", "-swift-version", "5" });
        gen_swiftc.addArg("-Xcc");
        gen_swiftc.addPrefixedFileArg("-fmodule-map-file=", b.path("examples/ledger/core/module.modulemap"));
        gen_swiftc.addArg("-Xcc");
        gen_swiftc.addPrefixedDirectoryArg("-I", b.path("examples/ledger/core"));
        gen_swiftc.addFileArg(b.path(ios ++ "Sources/Ledger/Generated/Ledger.generated.swift"));
        gen_swiftc.addFileArg(b.path(ios ++ "Sources/Ledger/Generated/Marshal.generated.swift"));
        gen_swiftc.addFileArg(b.path(ios ++ "Sources/Ledger/Generated/Runtime.generated.swift"));
        gen_swiftc.addFileArg(b.path(ios ++ "Sample/Console/VerifyGenerated.swift"));
        gen_swiftc.addFileArg(gen_swift_core_lib.getEmittedBin());
        gen_swiftc.addArg("-o");
        const gen_swift_bin = gen_swiftc.addOutputFileArg("ledger-swift-generated-sample");

        const install_gen_swift = b.addInstallFileWithDir(gen_swift_bin, .{ .custom = "swift" }, "ledger-swift-generated-sample");
        const gen_swift_sample_step = b.step("swift-generated-sample", "Compile the GENERATED Swift binding + verifier against the core static lib (requires swiftc)");
        gen_swift_sample_step.dependOn(&install_gen_swift.step);

        const run_gen_swift = std.Build.Step.Run.create(b, "run ledger-swift-generated-sample");
        run_gen_swift.addFileArg(gen_swift_bin);
        const gen_swift_test_step = b.step("swift-generated-test", "Run the generated-binding verifier: gen-swift's marshaling exercised against the real core");
        gen_swift_test_step.dependOn(&run_gen_swift.step);
    }

    // --- compoze iOS/Swift binding (compoze/adapters/uikit) ----------------
    // Same split as the ledger Swift sample just above: CompozeCore.swift
    // has no UIKit dependency, so it and Verify.swift actually COMPILE AND
    // RUN here against a real (PIC) compoze static library — the decode
    // layer a UIKit adapter would build on is proven, not just written.
    // CompozeUIKit.swift imports UIKit and needs the Apple SDK, so it only
    // gets `-parse` (syntax only, same reasoning as the ledger SwiftUI
    // sample's ContentView.swift).
    {
        const compoze_swift_lib = b.addLibrary(.{
            .name = "compoze_counter_pic",
            .linkage = .static,
            .root_module = compozeAbiModuleImpl(b, "compoze/examples/counter/app.zig", target, optimize, true),
        });

        const uikit = "compoze/adapters/uikit/";
        const compoze_swiftc = b.addSystemCommand(&.{ "swiftc", "-swift-version", "5" });
        compoze_swiftc.addArg("-Xcc");
        compoze_swiftc.addPrefixedFileArg("-fmodule-map-file=", b.path("compoze/abi/compoze_module.modulemap"));
        compoze_swiftc.addArg("-Xcc");
        compoze_swiftc.addPrefixedDirectoryArg("-I", b.path("compoze/abi"));
        compoze_swiftc.addFileArg(b.path(uikit ++ "CompozeCore.swift"));
        compoze_swiftc.addFileArg(b.path(uikit ++ "Verify.swift"));
        compoze_swiftc.addFileArg(compoze_swift_lib.getEmittedBin());
        compoze_swiftc.addArg("-o");
        const compoze_swift_bin = compoze_swiftc.addOutputFileArg("compoze-swift-verify");

        const install_compoze_swift = b.addInstallFileWithDir(compoze_swift_bin, .{ .custom = "swift" }, "compoze-swift-verify");
        const compoze_swift_sample_step = b.step("compoze-swift-sample", "Compile the compoze Swift decode layer + verifier against the counter app's static lib (requires swiftc)");
        compoze_swift_sample_step.dependOn(&install_compoze_swift.step);

        const compoze_swift_parse = b.addSystemCommand(&.{ "swiftc", "-parse", "-swift-version", "5" });
        compoze_swift_parse.addFileArg(b.path(uikit ++ "CompozeUIKit.swift"));
        compoze_swift_parse.addFileArg(b.path(uikit ++ "Sample/CompozeViewController.swift"));
        compoze_swift_parse.addFileArg(b.path(uikit ++ "Sample/CompozeCounterApp.swift"));
        compoze_swift_parse.addFileArg(b.path(uikit ++ "Sample/CompozeLedgerApp.swift"));
        compoze_swift_parse.addFileArg(b.path(uikit ++ "Sample/CompozeExplorerApp.swift"));
        compoze_swift_sample_step.dependOn(&compoze_swift_parse.step);

        const run_compoze_swift = std.Build.Step.Run.create(b, "run compoze-swift-verify");
        run_compoze_swift.addFileArg(compoze_swift_bin);
        const compoze_swift_test_step = b.step("compoze-swift-test", "Run the compoze Swift verifier: mount/click/drain against the real counter app");
        compoze_swift_test_step.dependOn(&run_compoze_swift.step);

        // --- link smoke, all three apps -------------------------------
        // CompozeCore.swift is app-agnostic (fixed C symbol names, no
        // per-app types), so LinkSmoke.swift links and runs against
        // WHICHEVER app's PIC lib it's built with — the iOS-side
        // counterpart of the GTK4 `demos` loop and the wasm/DOM adapter's
        // three pages: same three apps, same adapter, proven to link and
        // mount here, not just Verify.swift's one (the counter, exercised
        // in full detail above).
        const compoze_ios_apps = [_]struct { name: []const u8, app: []const u8 }{
            .{ .name = "counter", .app = "compoze/examples/counter/app.zig" },
            .{ .name = "ledger", .app = "compoze/examples/ledger-ui/app.zig" },
            .{ .name = "explorer", .app = "compoze/explorer/app.zig" },
        };
        inline for (compoze_ios_apps) |demo| {
            const lib = b.addLibrary(.{
                .name = "compoze_" ++ demo.name ++ "_pic",
                .linkage = .static,
                .root_module = compozeAbiModuleImpl(b, demo.app, target, optimize, true),
            });
            const smoke_swiftc = b.addSystemCommand(&.{ "swiftc", "-swift-version", "5" });
            smoke_swiftc.addArg("-Xcc");
            smoke_swiftc.addPrefixedFileArg("-fmodule-map-file=", b.path("compoze/abi/compoze_module.modulemap"));
            smoke_swiftc.addArg("-Xcc");
            smoke_swiftc.addPrefixedDirectoryArg("-I", b.path("compoze/abi"));
            smoke_swiftc.addFileArg(b.path(uikit ++ "CompozeCore.swift"));
            smoke_swiftc.addFileArg(b.path(uikit ++ "LinkSmoke.swift"));
            smoke_swiftc.addFileArg(lib.getEmittedBin());
            smoke_swiftc.addArg("-o");
            const smoke_bin = smoke_swiftc.addOutputFileArg("compoze-" ++ demo.name ++ "-swift-smoke");

            const install_smoke = b.addInstallFileWithDir(smoke_bin, .{ .custom = "swift" }, "compoze-" ++ demo.name ++ "-swift-smoke");
            compoze_swift_sample_step.dependOn(&install_smoke.step);

            const run_smoke = std.Build.Step.Run.create(b, "run compoze-" ++ demo.name ++ "-swift-smoke");
            run_smoke.addFileArg(smoke_bin);
            const smoke_step = b.step("compoze-" ++ demo.name ++ "-swift-smoke-test", "Link-and-mount smoke test: the compoze Swift decode layer against the " ++ demo.name ++ " app");
            smoke_step.dependOn(&run_smoke.step);
            compoze_swift_test_step.dependOn(&run_smoke.step);
        }
    }

    // --- compoze Android/JNI bridge (compoze/adapters/android) -------------
    // Same "decode layer compiles and runs here, widget layer doesn't"
    // split as the Swift binding above, but the decode layer's proof is
    // one step further removed from real Android: there is no NDK/SDK on
    // this host, so what actually gets built and run is a HOST-target
    // (linux-x86_64) shared library — ../jni/compoze_jni.c linked
    // against the compoze core, loaded by a plain desktop JVM through
    // System.load(<absolute path>) (build.zig passes it via the
    // -Dcompoze.jni.lib system property; a real Android app instead
    // packages the NDK-cross-compiled .so and calls System.loadLibrary
    // normally). The JNI glue and the Java decode layer
    // (CompozeCore.java) are otherwise EXACTLY what a real Android build
    // would use — same package, same class, same native method names —
    // so what this proves (marshaling, op decode, the mount/click/drain
    // cycle) is the same proof CompozeCore.swift's host run is for iOS.
    //
    // CompozeAndroidView.kt, the actual View-mapping adapter, is a
    // sketch only: unlike CompozeUIKit.swift there is no `kotlinc` on
    // this host to even syntax-check it (see compoze/adapters/android/
    // README.md) — unverified by any compiler in this repo, a strictly
    // lower confidence bar than the UIKit adapter's `-parse` step.
    if (findJniIncludeDirs(b)) |jni_inc| {
        const android = "compoze/adapters/android/";
        const java_dir = android ++ "java/dev/zmp/compoze/";

        const compoze_android_test_step = b.step("compoze-android-test", "Run the compoze Java/JNI verifier + link smoke test against all three apps (requires a JDK)");

        const compoze_android_apps = [_]struct { name: []const u8, app: []const u8 }{
            .{ .name = "counter", .app = "compoze/examples/counter/app.zig" },
            .{ .name = "ledger", .app = "compoze/examples/ledger-ui/app.zig" },
            .{ .name = "explorer", .app = "compoze/explorer/app.zig" },
        };
        inline for (compoze_android_apps) |demo| {
            const jni_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
            jni_mod.addCSourceFile(.{ .file = b.path(android ++ "jni/compoze_jni.c"), .flags = &.{"-std=c11"} });
            jni_mod.addIncludePath(b.path("compoze/abi"));
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
            jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
            jni_mod.linkLibrary(b.addLibrary(.{
                .name = "compoze_" ++ demo.name ++ "_android_pic",
                .linkage = .static,
                .root_module = compozeAbiModuleImpl(b, demo.app, target, optimize, true),
            }));
            const jni_lib = b.addLibrary(.{
                .name = "compoze_" ++ demo.name ++ "_jni",
                .linkage = .dynamic,
                .root_module = jni_mod,
            });

            // One javac invocation per app: CompozeCore.java's native
            // decls are app-agnostic, but Verify.java/LinkSmoke.java's
            // .class files are cheap enough to just rebuild per app
            // rather than plumb a shared classes dir across the
            // `inline for` (each iteration is its own Step subgraph).
            const javac = b.addSystemCommand(&.{ "javac", "-d" });
            const classes_dir = javac.addOutputDirectoryArg(demo.name ++ "-classes");
            javac.addFileArg(b.path(java_dir ++ "CompozeCore.java"));
            javac.addFileArg(b.path(java_dir ++ "Verify.java"));
            javac.addFileArg(b.path(java_dir ++ "LinkSmoke.java"));

            const is_counter = comptime std.mem.eql(u8, demo.name, "counter");
            const main_class = if (is_counter) "dev.zmp.compoze.Verify" else "dev.zmp.compoze.LinkSmoke";
            const run_java = b.addSystemCommand(&.{"java"});
            run_java.addArg("-cp");
            run_java.addDirectoryArg(classes_dir);
            run_java.addPrefixedFileArg("-Dcompoze.jni.lib=", jni_lib.getEmittedBin());
            run_java.addArg(main_class);
            run_java.step.dependOn(&javac.step);

            const run_step = b.step("compoze-" ++ demo.name ++ "-android-test", "Run the compoze Java/JNI " ++ (if (is_counter) "verifier" else "link smoke test") ++ " against the " ++ demo.name ++ " app (requires a JDK)");
            run_step.dependOn(&run_java.step);
            compoze_android_test_step.dependOn(&run_java.step);
        }
    }

    // --- the GENERATED Kotlin binding, compiled and run ---------------------
    // The Kotlin counterpart of swift-generated-test, one toolchain harder:
    // the generated JNI glue (tools/gen-kotlin emits it next to the .kt) +
    // a PIC core become a real host shared library, kotlinc compiles the
    // generated binding + the VerifyGenerated.kt harness into a runnable
    // jar (stdlib embedded via -include-runtime, so no kotlinx dependency),
    // and a desktop JVM runs the whole thing — the same execution bar
    // compoze-android-test set, now for the ledger binding. Registered only
    // when a JDK is present (the glue includes <jni.h>); `zmp
    // kotlin-generated-test` additionally guards on kotlinc.
    if (findJniIncludeDirs(b)) |jni_inc| {
        const gen_kt_dir = "examples/ledger/platforms/android/ledger/src/main/kotlin/com/example/ledger/Generated/";

        const kt_mods = coreModules(b, target, optimize);
        inline for (.{ kt_mods.zmp, kt_mods.zmp_std, kt_mods.api, kt_mods.lib_root, kt_mods.abihash }) |mod| {
            mod.pic = true;
        }
        const kt_core_lib = b.addLibrary(.{
            .name = "ledger_core_pic_kt",
            .linkage = .static,
            .root_module = kt_mods.lib_root,
        });
        const kt_jni_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        kt_jni_mod.addCSourceFile(.{ .file = b.path(gen_kt_dir ++ "LedgerJni.generated.c"), .flags = &.{"-std=c11"} });
        kt_jni_mod.addIncludePath(b.path("examples/ledger/core"));
        kt_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.base });
        kt_jni_mod.addIncludePath(.{ .cwd_relative = jni_inc.platform });
        kt_jni_mod.linkLibrary(kt_core_lib);
        const kt_jni_lib = b.addLibrary(.{
            .name = "ledger_generated_jni",
            .linkage = .dynamic,
            .root_module = kt_jni_mod,
        });

        const kotlinc = b.addSystemCommand(&.{ "kotlinc", "-include-runtime", "-d" });
        const verify_jar = kotlinc.addOutputFileArg("verify-generated.jar");
        kotlinc.addFileArg(b.path(gen_kt_dir ++ "Ledger.generated.kt"));
        kotlinc.addFileArg(b.path("examples/ledger/platforms/android/verify/VerifyGenerated.kt"));

        const run_kt = b.addSystemCommand(&.{"java"});
        run_kt.addPrefixedFileArg("-Dzmp.native.lib=", kt_jni_lib.getEmittedBin());
        run_kt.addArg("-cp");
        run_kt.addFileArg(verify_jar);
        run_kt.addArg("VerifyGeneratedKt");

        const kt_test_step = b.step("kotlin-generated-test", "Run the generated-Kotlin verifier: gen-kotlin's binding + JNI glue executed on a desktop JVM against the real core (requires kotlinc + a JDK)");
        kt_test_step.dependOn(&run_kt.step);
    }

    // --- package libs: the cross-compiled artifacts zmp package android/ios assemble ---
    // Android: a SHARED core per ABI (an AAR's jni/<abi>/ wants .so, the
    // matrix builds static only). Pure-Zig dynamic — no libc, no NDK:
    // lib.zig uses raw syscalls on the android family, so the .so links
    // against nothing and bionic's loader can dlopen it. What CANNOT be
    // built here is the generated JNI glue (LedgerJni.generated.c needs
    // bionic's <string.h>/<stdlib.h> and <jni.h>, which ship with the
    // NDK zig doesn't bundle) — so the AAR carries the plain C-ABI core
    // and tools/package/android.sh states that residual out loud.
    {
        const android_rows = [_]struct { abi_dir: []const u8, query: std.Target.Query }{
            .{ .abi_dir = "arm64-v8a", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android } },
            .{ .abi_dir = "x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .android } },
        };
        const android_libs_step = b.step("package-android-libs", "Cross-compile the shared C-ABI core for every Android ABI (for zmp package android)");
        inline for (android_rows) |row| {
            const row_target = b.resolveTargetQuery(row.query);
            const mods = coreModules(b, row_target, optimize);
            inline for (.{ mods.zmp, mods.zmp_std, mods.api, mods.lib_root, mods.abihash }) |mod| {
                mod.pic = true; // a .so is PIC by definition
            }
            const lib = b.addLibrary(.{
                .name = "ledger_core",
                .linkage = .dynamic,
                .root_module = mods.lib_root,
            });
            const install = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = "package-android/jni/" ++ row.abi_dir } } });
            android_libs_step.dependOn(&install.step);
        }

        // iOS: two STATIC slices (valid in an XCFramework) — the same
        // queries the matrix already proves compile.
        const ios_rows = [_]struct { slice: []const u8, query: std.Target.Query }{
            .{ .slice = "ios-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios } },
            .{ .slice = "ios-arm64-simulator", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .abi = .simulator } },
        };
        const ios_libs_step = b.step("package-ios-libs", "Cross-compile the static core per iOS slice (for zmp package ios)");
        inline for (ios_rows) |row| {
            const row_target = b.resolveTargetQuery(row.query);
            const mods = coreModules(b, row_target, optimize);
            const lib = b.addLibrary(.{
                .name = "ledger_core",
                .linkage = .static,
                .root_module = mods.lib_root,
            });
            const install = b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = .{ .custom = "package-ios/" ++ row.slice } } });
            ios_libs_step.dependOn(&install.step);
        }
    }

    // --- benchmarks (Phase 6's "measured, not projected") ---
    // Always ReleaseFast regardless of -Doptimize: benchmarking a Debug
    // build measures safety checks and unoptimized code, not the
    // framework — a number nobody should compare against anything.
    {
        const bench_mods = coreModules(b, target, .ReleaseFast);
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("tools/bench/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        });
        bench_mod.addImport("zmp", bench_mods.zmp);
        bench_mod.addImport("zmp_std", bench_mods.zmp_std);
        const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = bench_mod });
        const run_bench = b.addRunArtifact(bench_exe);
        const bench_step = b.step("bench", "Run the runtime/http benchmark suite (ReleaseFast)");
        bench_step.dependOn(&run_bench.step);
    }

    // --- cross-compile matrix: one isolated output dir per platform/arch ---
    const matrix_step = b.step("matrix", "Cross-compile the core static lib for every supported platform/arch");
    inline for (matrix_targets) |row| {
        const row_target = b.resolveTargetQuery(row.query);
        const row_mods = coreModules(b, row_target, optimize);
        const row_lib = b.addLibrary(.{
            .name = "ledger_core",
            .linkage = .static,
            .root_module = row_mods.lib_root,
        });
        const install = b.addInstallArtifact(row_lib, .{
            .dest_dir = .{ .override = .{ .custom = "targets/" ++ row.name } },
        });
        matrix_step.dependOn(&install.step);
    }

    // --- wasm32-freestanding build for the web target (§5.3) ---
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_mods = coreModules(b, wasm_target, optimize);
    const wasm_lib = b.addExecutable(.{
        .name = "ledger_core",
        .root_module = wasm_mods.lib_root,
    });
    wasm_lib.entry = .disabled;
    wasm_lib.rdynamic = true;
    const install_wasm = b.addInstallArtifact(wasm_lib, .{ .dest_dir = .{ .override = .{ .custom = "targets/wasm32-web" } } });

    const wasm_step = b.step("wasm", "Build the wasm32-freestanding core for the web target");
    wasm_step.dependOn(&install_wasm.step);

    // --- zmp.store's wasm host-import backend: a standalone probe ---
    // Nothing in examples/ledger calls Store, so this is what actually
    // proves zmp_host_store_get/_set/_delete work end to end — see
    // zmp-std/store/wasm_store_probe.zig and the Node harness that runs it.
    const store_probe_zmp = b.createModule(.{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    const store_probe_mod = b.createModule(.{
        .root_source_file = b.path("zmp-std/store/wasm_store_probe.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    store_probe_mod.addImport("zmp", store_probe_zmp);
    const store_probe_exe = b.addExecutable(.{ .name = "store_probe", .root_module = store_probe_mod });
    store_probe_exe.entry = .disabled;
    store_probe_exe.rdynamic = true;
    const install_store_probe = b.addInstallArtifact(store_probe_exe, .{ .dest_dir = .{ .override = .{ .custom = "targets/wasm32-web" } } });
    const store_probe_step = b.step("store-probe-wasm", "Build the wasm32-freestanding zmp.store host-import probe");
    store_probe_step.dependOn(&install_store_probe.step);

    // --- zmp.store's WASI file-I/O backend: a standalone probe ---
    // Proves the real path_open/fd_read/fd_write/path_unlink_file
    // plumbing in runtime/platform/wasm.zig's `wasi_fs` against an
    // actual preopened directory (see the Node harness that runs this
    // with node:wasi and a real --preopens mapping).
    const wasi_probe_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const wasi_store_probe_zmp = b.createModule(.{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = wasi_probe_target,
        .optimize = optimize,
    });
    const wasi_store_probe_mod = b.createModule(.{
        .root_source_file = b.path("zmp-std/store/wasi_store_probe.zig"),
        .target = wasi_probe_target,
        .optimize = optimize,
    });
    wasi_store_probe_mod.addImport("zmp", wasi_store_probe_zmp);
    const wasi_store_probe_exe = b.addExecutable(.{ .name = "wasi_store_probe", .root_module = wasi_store_probe_mod });
    wasi_store_probe_exe.rdynamic = true; // keep `run` exported alongside the real `_start`
    const install_wasi_store_probe = b.addInstallArtifact(wasi_store_probe_exe, .{ .dest_dir = .{ .override = .{ .custom = "targets/wasi-probes" } } });
    const wasi_store_probe_step = b.step("wasi-store-probe", "Build the wasm32-wasi zmp.store file-I/O probe");
    wasi_store_probe_step.dependOn(&install_wasi_store_probe.step);

    // --- zmp.log's wasm host-import backend: a standalone probe ---
    // Nothing in examples/ledger calls zmp.log either — same reasoning
    // as the store probe above, for zmp_host_log this time.
    const log_probe_zmp = b.createModule(.{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    const log_probe_zmp_std = b.createModule(.{
        .root_source_file = b.path("zmp-std/std.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    log_probe_zmp_std.addImport("zmp", log_probe_zmp);
    const log_probe_mod = b.createModule(.{
        .root_source_file = b.path("zmp-std/log/wasm_log_probe.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    log_probe_mod.addImport("zmp_std", log_probe_zmp_std);
    const log_probe_exe = b.addExecutable(.{ .name = "log_probe", .root_module = log_probe_mod });
    log_probe_exe.entry = .disabled;
    log_probe_exe.rdynamic = true;
    const install_log_probe = b.addInstallArtifact(log_probe_exe, .{ .dest_dir = .{ .override = .{ .custom = "targets/wasm32-web" } } });
    const log_probe_step = b.step("log-probe-wasm", "Build the wasm32-freestanding zmp.log host-import probe");
    log_probe_step.dependOn(&install_log_probe.step);

    // --- zmp.crypto.randomBytes's wasm host-import backend: a standalone probe ---
    // Nothing in examples/ledger calls zmp.crypto.randomBytes either —
    // same reasoning as the store/log probes above, for
    // zmp_host_random_bytes this time.
    const random_probe_zmp = b.createModule(.{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    const random_probe_zmp_std = b.createModule(.{
        .root_source_file = b.path("zmp-std/std.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    random_probe_zmp_std.addImport("zmp", random_probe_zmp);
    const random_probe_mod = b.createModule(.{
        .root_source_file = b.path("zmp-std/crypto/wasm_random_probe.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    random_probe_mod.addImport("zmp_std", random_probe_zmp_std);
    const random_probe_exe = b.addExecutable(.{ .name = "random_probe", .root_module = random_probe_mod });
    random_probe_exe.entry = .disabled;
    random_probe_exe.rdynamic = true;
    const install_random_probe = b.addInstallArtifact(random_probe_exe, .{ .dest_dir = .{ .override = .{ .custom = "targets/wasm32-web" } } });
    const random_probe_step = b.step("random-probe-wasm", "Build the wasm32-freestanding zmp.crypto.randomBytes host-import probe");
    random_probe_step.dependOn(&install_random_probe.step);

    // --- genabi: comptime-reflects api.zig, emits zmp.abi.json (§3.1) ---
    //
    // Built for TWO targets, not one, because wire layout is target-
    // dependent: a Person is 32 bytes with 8-byte pointers (every 64-bit
    // platform — Swift/iOS, Kotlin/arm64 Android, native) but 16 bytes
    // with wasm32's 4-byte pointers. A manifest genabi computed only for
    // the host would silently hand the TS generator the wrong offsets —
    // which is exactly the bug that motivated adding the wasm32-wasi
    // build below (see tools/genabi/run-wasm32.mjs and the comment on
    // `writeStdout` in tools/genabi/main.zig).
    const genabi_host = buildGenabi(b, b.graph.host, optimize);
    const genabi_run = b.addRunArtifact(genabi_host);
    if (b.args) |args| genabi_run.addArgs(args);
    const genabi_step = b.step("bindings", "Regenerate zmp.abi.json (host layout: Swift/Kotlin/native) from examples/ledger/core/api.zig");
    genabi_step.dependOn(&genabi_run.step);

    const wasi_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const genabi_wasi = buildGenabi(b, wasi_target, optimize);
    const install_genabi_wasi = b.addInstallArtifact(genabi_wasi, .{ .dest_dir = .{ .override = .{ .custom = "targets/genabi-wasi" } } });
    const genabi_wasi_step = b.step("bindings-wasm32", "Build genabi for wasm32-wasi (run it via tools/genabi/run-wasm32.mjs for the real wasm32 wire layout)");
    genabi_wasi_step.dependOn(&install_genabi_wasi.step);

    // --- tests: runtime, ledger core, api surface, zmp-std ---
    const test_step = b.step("test", "Run runtime, core, and zmp-std unit tests");

    const test_mods = coreModules(b, target, optimize);
    const runtime_tests = b.addTest(.{ .root_module = test_mods.zmp });
    const std_tests = b.addTest(.{ .root_module = test_mods.zmp_std });
    const api_tests = b.addTest(.{ .root_module = test_mods.api });

    const ledger_mod = b.createModule(.{
        .root_source_file = b.path("examples/ledger/core/ledger.zig"),
        .target = target,
        .optimize = optimize,
    });
    ledger_mod.addImport("zmp", test_mods.zmp);
    ledger_mod.addImport("zmp_std", test_mods.zmp_std);
    const core_tests = b.addTest(.{ .root_module = ledger_mod });

    // compoze: the differ's exact-op-sequence tables, the ~300-seed fuzz
    // invariant against the MockTree oracle, and the headless counter app.
    // Pure Zig, no toolchain — this is compoze's trust anchor and it runs
    // on every machine, always.
    const compoze_test_mod = b.createModule(.{
        .root_source_file = b.path("compoze/compoze.zig"),
        .target = target,
        .optimize = optimize,
    });
    const compoze_tests = b.addTest(.{ .root_module = compoze_test_mod });

    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    test_step.dependOn(&b.addRunArtifact(std_tests).step);
    test_step.dependOn(&b.addRunArtifact(api_tests).step);
    test_step.dependOn(&b.addRunArtifact(compoze_tests).step);

    // The counter app's own test, with `compoze` resolved as a module.
    const counter_test_mod = b.createModule(.{
        .root_source_file = b.path("compoze/examples/counter/app.zig"),
        .target = target,
        .optimize = optimize,
    });
    counter_test_mod.addImport("compoze", compoze_test_mod);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = counter_test_mod })).step);

    // Compile checks of the ABI layer bound to the counter app, native and
    // wasm32-freestanding — the comptime layout asserts in ops.zig fire on
    // both, which is what keeps the op record byte-identical across
    // targets without a separate probe. Cheap, toolchain-free, in `test`.
    const compoze_abi_native = b.addLibrary(.{
        .name = "compoze_counter",
        .linkage = .static,
        .root_module = compozeAbiModule(b, "compoze/examples/counter/app.zig", target, optimize),
    });
    test_step.dependOn(&compoze_abi_native.step);
    const compoze_abi_wasm = b.addExecutable(.{
        .name = "compoze_counter",
        .root_module = compozeAbiModule(b, "compoze/examples/counter/app.zig", b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }), optimize),
    });
    compoze_abi_wasm.entry = .disabled;
    compoze_abi_wasm.rdynamic = true;
    test_step.dependOn(&compoze_abi_wasm.step);

    // The ledger demo, driven headlessly through the real Runtime and the
    // MockTree oracle: mount -> add people -> expense -> +50/-50 balances
    // -> settle through the app's own EventLoop. No GUI, no toolchain.
    {
        const ledger_ui_mod = b.createModule(.{
            .root_source_file = b.path("compoze/examples/ledger-ui/app_test.zig"),
            .target = target,
            .optimize = optimize,
        });
        ledger_ui_mod.addImport("compoze", compoze_test_mod);
        ledger_ui_mod.addImport("zmp", test_mods.zmp);
        ledger_ui_mod.addImport("api", test_mods.api);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = ledger_ui_mod })).step);

        // The component explorer, headless: clicks through the whole
        // catalog (a kitchen-sink sweep of the vocabulary through the
        // real differ) and exercises the interactive stories + log.
        const explorer_mod = b.createModule(.{
            .root_source_file = b.path("compoze/explorer/explorer_test.zig"),
            .target = target,
            .optimize = optimize,
        });
        explorer_mod.addImport("compoze", compoze_test_mod);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = explorer_mod })).step);
    }
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    test_step.dependOn(&run_conformance.step);

    // abihash.zig is imported by both genabi (main.zig, same directory,
    // no module wiring needed) and lib_root (as the "abihash" module
    // above) — neither call site's own test aggregator reaches its
    // tests (lib.zig calls `computeAbiHash` but has no `test { _ = ...
    // }` discarding it, the same gap dns.zig hit under http.zig before
    // this exact fix), so it gets its own direct addTest here instead.
    const abihash_mod = b.createModule(.{
        .root_source_file = b.path("tools/genabi/abihash.zig"),
        .target = target,
        .optimize = optimize,
    });
    const abihash_tests = b.addTest(.{ .root_module = abihash_mod });
    test_step.dependOn(&b.addRunArtifact(abihash_tests).step);

    // Same direct-addTest reasoning for paramnames.zig (genabi's
    // parameter-name scanner): only genabi imports it, and genabi is an
    // executable with no test aggregation. Its tests also embed the real
    // api.zig so a formatting change that breaks the scanner fails here,
    // not as a silent arg{d} regression in the manifest.
    const paramnames_mod = b.createModule(.{
        .root_source_file = b.path("tools/genabi/paramnames.zig"),
        .target = target,
        .optimize = optimize,
    });
    paramnames_mod.addAnonymousImport("real_api_source", .{ .root_source_file = b.path("examples/ledger/core/api.zig") });
    const paramnames_tests = b.addTest(.{ .root_module = paramnames_mod });
    test_step.dependOn(&b.addRunArtifact(paramnames_tests).step);
}
