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
    // RtlGetSystemTimePrecise: 100ns ticks since the Windows epoch
    // (1601-01-01); std.time.epoch.windows is that epoch's offset from
    // Unix time in seconds (negative).
    const ticks: i64 = std.os.windows.ntdll.RtlGetSystemTimePrecise();
    const windows_epoch_ms: i64 = std.time.epoch.windows * std.time.ms_per_s;
    return @divTrunc(ticks, 10_000) + windows_epoch_ms;
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return base ++ ".dll";
}
