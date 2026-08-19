//! Android platform implementation. Linux kernel, but not the Linux
//! platform: bionic libc, a JNIEnv in every process, app-sandboxed
//! storage, logcat instead of stderr. The .so naming matches Linux; the
//! capabilities do not.
//!
//! Phase 2/3 scope that lands here later, per the design doc (§5.2):
//! cached JNIEnv access for the zmp-std modules that need platform
//! services (app dirs, keystore, connectivity), and ALooper integration
//! feeding the core event loop.

const std = @import("std");
const shared = @import("shared.zig");

pub const name = "android";

pub const caps = @import("platform.zig").Capabilities{
    .has_jni = true,
    .has_objc_runtime = false,
    .has_threads = true,
    .blocking_forbidden = false,
    .has_native_wall_clock = true,
};

pub fn nowMs() i64 {
    // Same raw syscall as linux.zig — bionic vs glibc doesn't matter when
    // libc isn't involved at all.
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.REALTIME, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return shared.posixSoName(base);
}
