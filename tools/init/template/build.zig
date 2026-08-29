const std = @import("std");

// A standalone project scaffolded by `zmp init`. `vendor/zmp/` is a copy
// of the ZMP runtime and zmp-std taken at scaffold time — this project
// has no external dependency to fetch, and builds with nothing but this
// directory and a Zig toolchain. (A real package-manager-based `zmp`
// would let a project depend on a versioned ZMP release instead of
// vendoring a copy; that's `zmp build.zig.zon` integration, still
// roadmap — see the ZMP repo's README.)

/// Mirrors the ZMP repo's own attachSqlite (see that build.zig for the
/// full why-comment): zmp.db links the vendored sqlite3.c exactly on the
/// targets whose platform caps declare has_db = true — linux-non-android
/// and macos, the targets whose libc headers zig bundles.
fn attachSqlite(zmp_std: *std.Build.Module, b: *std.Build, target: std.Build.ResolvedTarget) void {
    const os = target.result.os.tag;
    const has_db = (os == .linux and !target.result.abi.isAndroid()) or os == .macos;
    if (!has_db) return;
    zmp_std.link_libc = true;
    zmp_std.addIncludePath(b.path("vendor/zmp/vendor/sqlite"));
    zmp_std.addCSourceFile(.{
        .file = b.path("vendor/zmp/vendor/sqlite/sqlite3.c"),
        .flags = &.{ "-DSQLITE_OMIT_LOAD_EXTENSION", "-DSQLITE_THREADSAFE=1" },
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zmp = b.createModule(.{
        .root_source_file = b.path("vendor/zmp/runtime/zmp.zig"),
        .target = target,
        .optimize = optimize,
    });
    const zmp_std = b.createModule(.{
        .root_source_file = b.path("vendor/zmp/zmp-std/std.zig"),
        .target = target,
        .optimize = optimize,
    });
    zmp_std.addImport("zmp", zmp);
    attachSqlite(zmp_std, b, target);

    const api = b.createModule(.{
        .root_source_file = b.path("core/api.zig"),
        .target = target,
        .optimize = optimize,
    });
    api.addImport("zmp", zmp);
    // counter.zig (relative-imported from within api.zig, so it shares
    // api's own module/import graph) uses zmp_std.store for real
    // persistence — see counter.zig's saveTo/loadInto.
    api.addImport("zmp_std", zmp_std);

    const lib_root = b.createModule(.{
        .root_source_file = b.path("core/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_root.addImport("zmp", zmp);
    lib_root.addImport("api", api);
    // The same comptime structural fingerprint genabi embeds in
    // zmp.abi.json's `abi_hash` field, exported for real here as
    // `zmp_abi_hash()` — see vendor/zmp/tools/genabi/abihash.zig's doc
    // comment for why sharing this one function (not genabi's full
    // reflection machinery) is what keeps the two values guaranteed to
    // agree, and the ZMP repo's own README for the real dogfood proof
    // this feature was verified with.
    const abihash = b.createModule(.{
        .root_source_file = b.path("vendor/zmp/tools/genabi/abihash.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_root.addImport("abihash", abihash);

    const core_lib = b.addLibrary(.{
        .name = "counter_core",
        .linkage = .static,
        .root_module = lib_root,
    });
    b.installArtifact(core_lib);

    // --- genabi: comptime-reflects api.zig, emits zmp.abi.json ---
    const genabi_api = b.createModule(.{
        .root_source_file = b.path("core/api.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const genabi_zmp = b.createModule(.{
        .root_source_file = b.path("vendor/zmp/runtime/zmp.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    genabi_api.addImport("zmp", genabi_zmp);
    const genabi_zmp_std = b.createModule(.{
        .root_source_file = b.path("vendor/zmp/zmp-std/std.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    genabi_zmp_std.addImport("zmp", genabi_zmp);
    attachSqlite(genabi_zmp_std, b, b.graph.host);
    genabi_api.addImport("zmp_std", genabi_zmp_std);
    const genabi_wire = b.createModule(.{
        .root_source_file = b.path("core/wire.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const genabi_root = b.createModule(.{
        .root_source_file = b.path("vendor/zmp/tools/genabi/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    genabi_root.addImport("target_api", genabi_api);
    // Parameter names come from a source scan of the same file — see the
    // ZMP repo's buildGenabi for the pairing rule.
    genabi_root.addAnonymousImport("target_api_source", .{ .root_source_file = b.path("core/api.zig") });
    genabi_root.addImport("target_wire", genabi_wire);
    const genabi = b.addExecutable(.{ .name = "genabi", .root_module = genabi_root });
    const genabi_run = b.addRunArtifact(genabi);
    const genabi_step = b.step("bindings", "Regenerate zmp.abi.json from core/api.zig");
    genabi_step.dependOn(&genabi_run.step);

    // --- tests ---
    const counter_test_mod = b.createModule(.{
        .root_source_file = b.path("core/counter.zig"),
        .target = target,
        .optimize = optimize,
    });
    counter_test_mod.addImport("zmp", zmp);
    counter_test_mod.addImport("zmp_std", zmp_std);
    const counter_tests = b.addTest(.{ .root_module = counter_test_mod });
    const runtime_tests = b.addTest(.{ .root_module = zmp });
    // zmp_std has its own test block (zmp-std/std.zig's `test { ... }`
    // referencing every module) — without wiring it in here too, `zmp
    // build test` would silently never run a single test in time/,
    // serde/, store/, log/, task/, or crypto/, despite this project
    // vendoring and depending on all of them.
    const std_tests = b.addTest(.{ .root_module = zmp_std });
    // abihash.zig has its own tests too, and (same reasoning as
    // std_tests above) nothing else in this project's own executed code
    // paths reaches them, so it needs its own direct addTest.
    const abihash_tests = b.addTest(.{ .root_module = abihash });
    const test_step = b.step("test", "Run counter, runtime, and zmp-std unit tests");
    test_step.dependOn(&b.addRunArtifact(counter_tests).step);
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    test_step.dependOn(&b.addRunArtifact(std_tests).step);
    test_step.dependOn(&b.addRunArtifact(abihash_tests).step);
}
