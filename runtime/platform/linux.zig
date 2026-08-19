//! Linux desktop/server platform implementation. The baseline posix
//! world: native clocks, threads, .so libraries. Android is deliberately
//! NOT this file — it shares the kernel but not the platform (bionic,
//! JNI, app-sandbox paths); see android.zig.

const std = @import("std");
const shared = @import("shared.zig");

pub const name = "linux";

pub const caps = @import("platform.zig").Capabilities{
    .has_jni = false,
    .has_objc_runtime = false,
    .has_threads = true,
    .blocking_forbidden = false,
    .has_native_wall_clock = true,
};

pub fn nowMs() i64 {
    return std.time.milliTimestamp();
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return shared.posixSoName(base);
}
