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
    .has_file_io = false,
};

/// Genuinely not implemented, not a "should work, untested" guess: a
/// correct implementation needs the ntdll NtCreateFile/NtReadFile/
/// NtWriteFile object-attributes dance (the same layer `nowMs` above
/// already uses for the clock), and this codebase has no way to run a
/// compiled Windows binary to verify one. `caps.has_file_io = false`
/// lets a caller (`zmp.store`) check before calling instead of only
/// discovering the gap from this error.
pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) !([]u8) {
    _ = alloc;
    _ = path;
    return error.NotImplementedOnThisPlatform;
}
pub fn writeFileAll(path: []const u8, data: []const u8) !void {
    _ = path;
    _ = data;
    return error.NotImplementedOnThisPlatform;
}
pub fn deleteFile(path: []const u8) !void {
    _ = path;
    return error.NotImplementedOnThisPlatform;
}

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

/// A silent no-op, not an error return: `zmp.platform.logLine` has no
/// error channel at all (see its doc comment — a logging call should
/// never be able to fail its caller), so there's no honest way to
/// surface "not implemented" here the way file I/O does. Real output
/// via `WriteFile(GetStdHandle(STD_ERROR_HANDLE), ...)` is
/// straightforward Win32, genuinely simpler than the file-I/O gap above
/// — but still unverifiable without a way to run a compiled Windows
/// binary in this codebase, so it stays undone rather than shipped
/// unverified.
pub fn logLine(level: @import("platform.zig").LogLevel, tag: []const u8, message: []const u8) void {
    _ = level;
    _ = tag;
    _ = message;
}
