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
    .has_file_io = true,
    .has_raw_sockets = true,
    .has_reactor = true,
    .has_db = false, // sqlite3.c needs bionic's libc headers, which ship
    // with the NDK zig doesn't bundle — build it there, not here
};

/// Real, but the *path* a caller passes in matters more here than on
/// desktop Linux: Android's app-sandbox means only paths under this
/// app's own data directory are writable, and getting that directory
/// needs the cached-JNIEnv access this file's module doc already flags
/// as Phase 2/3 scope. v0's `zmp.store` takes a caller-supplied path, so
/// that's the caller's problem to solve today, not this function's.
pub const readFileAlloc = shared.linux_syscall_fs.readFileAlloc;
pub const writeFileAll = shared.linux_syscall_fs.writeFileAll;
pub const deleteFile = shared.linux_syscall_fs.deleteFile;
/// Writes to stderr, which lands in logcat when this runs inside an
/// Android process (logcat captures a process's stdio) — real output,
/// even though a dedicated `__android_log_print` call would be the more
/// idiomatic Android-specific path (JNI-adjacent, Phase 2/3 scope).
pub const logLine = shared.linux_syscall_fs.logLine;
pub const sleepMs = shared.linux_syscall_fs.sleepMs;
pub const randomBytes = shared.linux_syscall_fs.randomBytes;
/// Real, same raw syscalls as linux.zig — but a caller's `AndroidManifest.xml`
/// still needs the `android.permission.INTERNET` declaration for these to
/// succeed inside an actual app sandbox; that's the caller's manifest to
/// write, not something this function can grant itself.
pub const TcpConnection = shared.linux_syscall_fs.TcpConnection;
pub const tcpConnect = shared.linux_syscall_fs.tcpConnect;
pub const tcpSend = shared.linux_syscall_fs.tcpSend;
pub const tcpRecv = shared.linux_syscall_fs.tcpRecv;
pub const tcpClose = shared.linux_syscall_fs.tcpClose;
pub const tcpSetNonBlocking = shared.linux_syscall_fs.tcpSetNonBlocking;
pub const tcpConnectNonBlocking = shared.linux_syscall_fs.tcpConnectNonBlocking;
pub const tcpConnectCheck = shared.linux_syscall_fs.tcpConnectCheck;
pub const UdpConnection = shared.linux_syscall_fs.UdpConnection;
pub const udpConnect = shared.linux_syscall_fs.udpConnect;
pub const udpSend = shared.linux_syscall_fs.udpSend;
pub const udpRecv = shared.linux_syscall_fs.udpRecv;
pub const udpClose = shared.linux_syscall_fs.udpClose;
pub const Reactor = shared.linux_syscall_fs.Reactor;
pub const reactorCreate = shared.linux_syscall_fs.reactorCreate;
pub const reactorAdd = shared.linux_syscall_fs.reactorAdd;
pub const reactorRemove = shared.linux_syscall_fs.reactorRemove;
pub const reactorWait = shared.linux_syscall_fs.reactorWait;
pub const reactorClose = shared.linux_syscall_fs.reactorClose;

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
