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
};

pub fn nowMs() i64 {
    return std.time.milliTimestamp();
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return shared.posixSoName(base);
}
