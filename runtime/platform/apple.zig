//! Apple platform implementation — macOS, iOS, tvOS, watchOS, visionOS
//! as one family (§5.1): they share Foundation, the Obj-C runtime, GCD,
//! and .dylib/.framework packaging. Per-OS differences (UIKit vs AppKit,
//! app-sandbox specifics) belong in the zmp-std modules that hit them,
//! switched on `builtin.target.os.tag` locally, not in a separate
//! platform file per Apple OS.
//!
//! Phase 2/3 scope that lands here later, per the design doc: the typed
//! comptime objc_msgSend wrapper (§5.1) and a GCD-source-backed reactor
//! feeding the core event loop (§7).

const std = @import("std");

pub const name = "apple";

pub const caps = @import("platform.zig").Capabilities{
    .has_jni = false,
    .has_objc_runtime = true,
    .has_threads = true,
    .blocking_forbidden = false,
    .has_native_wall_clock = true,
};

pub fn nowMs() i64 {
    return std.time.milliTimestamp();
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return "lib" ++ base ++ ".dylib";
}
