const std = @import("std");

// A standalone project scaffolded by `zmp init`. `vendor/zmp/` is a copy
// of the ZMP runtime and zmp-std taken at scaffold time — this project
// has no external dependency to fetch, and builds with nothing but this
// directory and a Zig toolchain. (A real package-manager-based `zmp`
// would let a project depend on a versioned ZMP release instead of
// vendoring a copy; that's `zmp build.zig.zon` integration, still
// roadmap — see the ZMP repo's README.)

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

    const api = b.createModule(.{
        .root_source_file = b.path("core/api.zig"),
        .target = target,
        .optimize = optimize,
    });
    api.addImport("zmp", zmp);

    const lib_root = b.createModule(.{
        .root_source_file = b.path("core/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_root.addImport("zmp", zmp);
    lib_root.addImport("api", api);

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
    genabi_root.addImport("target_wire", genabi_wire);
    const genabi = b.addExecutable(.{ .name = "genabi", .root_module = genabi_root });
    const genabi_run = b.addRunArtifact(genabi);
    const genabi_step = b.step("bindings", "Regenerate zmp.abi.json from core/api.zig");
    genabi_step.dependOn(&genabi_run.step);

    // --- tests ---
    const counter_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("core/counter.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const runtime_tests = b.addTest(.{ .root_module = zmp });
    const test_step = b.step("test", "Run counter and runtime unit tests");
    test_step.dependOn(&b.addRunArtifact(counter_tests).step);
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
}
