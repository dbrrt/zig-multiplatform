const std = @import("std");

// A standalone project scaffolded by `zmp init --dep`: unlike the
// default `zmp init` (which vendors a frozen copy of the ZMP runtime
// under vendor/zmp/), this depends on ZMP as a real, versioned
// `build.zig.zon` package — `b.dependency("zmp", ...)` below resolves
// exactly the way any other Zig package dependency does. See
// build.zig.zon's own comment on the `path`-dependency limitation this
// mode currently has (no registry/URL yet — that's ZMP's own Phase 2
// roadmap, not this scaffold's).

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zmp_dep = b.dependency("zmp", .{ .target = target, .optimize = optimize });
    const zmp = zmp_dep.module("zmp");
    const zmp_std = zmp_dep.module("zmp_std");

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
    // Same `zmp_abi_hash()` export the vendored template has — reaching
    // into the dependency's own file tree for `abihash.zig` via
    // `zmp_dep.path(...)`, since a `path` dependency's package.zig.zon
    // `paths` entry (in the ZMP repo's own build.zig.zon) already
    // includes it, exactly as it includes runtime/ and zmp-std/.
    const abihash = b.createModule(.{
        .root_source_file = zmp_dep.path("tools/genabi/abihash.zig"),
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
    // Same idea as the vendored template's genabi wiring, but every ZMP
    // source file (main.zig, the zmp/zmp_std modules genabi's own
    // reflection needs) comes from the dependency's tree via
    // `zmp_dep.path(...)` instead of a local `vendor/` copy.
    const genabi_api = b.createModule(.{
        .root_source_file = b.path("core/api.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const genabi_zmp = b.createModule(.{
        .root_source_file = zmp_dep.path("runtime/zmp.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    genabi_api.addImport("zmp", genabi_zmp);
    const genabi_zmp_std = b.createModule(.{
        .root_source_file = zmp_dep.path("zmp-std/std.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    genabi_zmp_std.addImport("zmp", genabi_zmp);
    genabi_api.addImport("zmp_std", genabi_zmp_std);
    const genabi_wire = b.createModule(.{
        .root_source_file = b.path("core/wire.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const genabi_root = b.createModule(.{
        .root_source_file = zmp_dep.path("tools/genabi/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    genabi_root.addImport("target_api", genabi_api);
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
    // `zmp`/`zmp_std` are the DEPENDENCY's own modules — testing them
    // here doesn't recompile ZMP's own test suite (that already ran in
    // the ZMP repo itself); this proves THIS project's actual dependency
    // edge compiles and its runtime types work, the same reason the
    // README's "real dependency" check exercises a real HandleTable and
    // a real SHA-256, not just an import statement.
    const runtime_tests = b.addTest(.{ .root_module = zmp });
    const std_tests = b.addTest(.{ .root_module = zmp_std });
    const abihash_tests = b.addTest(.{ .root_module = abihash });
    const test_step = b.step("test", "Run counter, runtime, and zmp-std unit tests");
    test_step.dependOn(&b.addRunArtifact(counter_tests).step);
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    test_step.dependOn(&b.addRunArtifact(std_tests).step);
    test_step.dependOn(&b.addRunArtifact(abihash_tests).step);
}
