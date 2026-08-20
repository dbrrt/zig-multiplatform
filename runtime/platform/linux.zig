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
    .has_file_io = true,
};

pub const readFileAlloc = shared.linux_syscall_fs.readFileAlloc;
pub const writeFileAll = shared.linux_syscall_fs.writeFileAll;
pub const deleteFile = shared.linux_syscall_fs.deleteFile;
pub const logLine = shared.linux_syscall_fs.logLine;

pub fn nowMs() i64 {
    // Direct syscall — no libc dependency, so the static lib links into
    // anything. (Zig 0.16 moved the portable clock behind std.Io, which
    // wants an Io instance; the platform layer is exactly where the raw
    // per-OS call belongs instead.)
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.REALTIME, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return shared.posixSoName(base);
}
