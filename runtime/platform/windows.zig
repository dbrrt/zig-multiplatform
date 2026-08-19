//! Windows platform implementation (§5.4): .dll packaging, no posix
//! naming conventions. std.time reads the wall clock through ntdll, so
//! no platform-specific clock code is needed — what earns Windows its
//! own file is packaging conventions now, and an IOCP-backed reactor for
//! the core event loop when Phase 3 builds one.

const std = @import("std");

pub const name = "windows";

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
    return base ++ ".dll";
}
