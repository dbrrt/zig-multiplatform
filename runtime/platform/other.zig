//! Fallback for targets ZMP has no dedicated platform file for (BSDs,
//! Haiku, exotic embedded). Assumes a working posix-ish std; anything
//! that genuinely needs platform services should check `caps` and take
//! the conservative path. Promoting a target out of this file and into
//! its own is exactly how a new platform gets first-class support.

const std = @import("std");
const shared = @import("shared.zig");

pub const name = "other";

pub const caps = @import("platform.zig").Capabilities{
    .has_jni = false,
    .has_objc_runtime = false,
    .has_threads = true,
    .blocking_forbidden = false,
    .has_native_wall_clock = true,
    .has_file_io = true,
};

pub const readFileAlloc = shared.libc_fs.readFileAlloc;
pub const writeFileAll = shared.libc_fs.writeFileAll;
pub const deleteFile = shared.libc_fs.deleteFile;
pub const logLine = shared.libc_fs.logLine;

pub fn nowMs() i64 {
    // Portable-ish libc path; a target that can't satisfy this deserves
    // its own platform file rather than a deeper pile of fallbacks here.
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return shared.posixSoName(base);
}
