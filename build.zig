const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zmp_mod = b.addModule("zmp", .{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = target,
        .optimize = optimize,
    });

    const core_mod = b.addModule("ledger_core", .{
        .root_source_file = b.path("examples/core/api.zig"),
        .target = target,
        .optimize = optimize,
    });
    core_mod.addImport("zmp", zmp_mod);

    // --- native static/shared library, the artifact iOS/Android/desktop bind against ---
    const core_lib = b.addLibrary(.{
        .name = "ledger_core",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/core/lib.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    core_lib.root_module.addImport("zmp", zmp_mod);
    core_lib.root_module.addImport("api", core_mod);
    b.installArtifact(core_lib);

    // --- wasm32-freestanding build for the web target (§5.3) ---
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_zmp_mod = b.addModule("zmp_wasm", .{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    const wasm_core_mod = b.addModule("ledger_core_wasm", .{
        .root_source_file = b.path("examples/core/api.zig"),
        .target = wasm_target,
        .optimize = optimize,
    });
    wasm_core_mod.addImport("zmp", wasm_zmp_mod);

    const wasm_lib = b.addExecutable(.{
        .name = "ledger_core",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/core/lib.zig"),
            .target = wasm_target,
            .optimize = optimize,
        }),
    });
    wasm_lib.root_module.addImport("zmp", wasm_zmp_mod);
    wasm_lib.root_module.addImport("api", wasm_core_mod);
    wasm_lib.entry = .disabled;
    wasm_lib.rdynamic = true;
    const install_wasm = b.addInstallArtifact(wasm_lib, .{ .dest_dir = .{ .override = .{ .custom = "www" } } });

    const wasm_step = b.step("wasm", "Build the wasm32-freestanding core for the web target");
    wasm_step.dependOn(&install_wasm.step);

    // --- genabi: comptime-reflects api.zig, emits zmp.abi.json (§3.1) ---
    const genabi = b.addExecutable(.{
        .name = "genabi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/genabi/main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    // genabi reflects on api.zig as data, so it imports it as a module too.
    const genabi_api_mod = b.addModule("target_api", .{
        .root_source_file = b.path("examples/core/api.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    const genabi_zmp_mod = b.addModule("target_zmp", .{
        .root_source_file = b.path("runtime/zmp.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    genabi_api_mod.addImport("zmp", genabi_zmp_mod);
    genabi.root_module.addImport("target_api", genabi_api_mod);

    const genabi_run = b.addRunArtifact(genabi);
    if (b.args) |args| genabi_run.addArgs(args);
    const genabi_step = b.step("bindings", "Regenerate zmp.abi.json from examples/core/api.zig");
    genabi_step.dependOn(&genabi_run.step);

    // --- tests ---
    const runtime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/zmp.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const core_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/core/ledger.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    core_tests.root_module.addImport("zmp", zmp_mod);
    const api_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/core/api.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    api_tests.root_module.addImport("zmp", zmp_mod);

    const std_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("zmp-std/std.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const test_step = b.step("test", "Run runtime, core, and zmp-std unit tests");
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);
    test_step.dependOn(&b.addRunArtifact(core_tests).step);
    test_step.dependOn(&b.addRunArtifact(api_tests).step);
    test_step.dependOn(&b.addRunArtifact(std_tests).step);
}
