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
const builtin = @import("builtin");
const shared = @import("shared.zig");

pub const name = "apple";

pub const caps = @import("platform.zig").Capabilities{
    .has_jni = false,
    .has_objc_runtime = true,
    .has_threads = true,
    .blocking_forbidden = false,
    .has_native_wall_clock = true,
    .has_file_io = true,
    .has_raw_sockets = true,
    // A real kqueue-backed reactor (shared.apple_kqueue) — the BSD-family
    // analogue of the Linux/Android epoll one, its own dedicated
    // implementation since kqueue's API shape (per-filter kevent records,
    // not epoll's single combined bitmask — see apple_kqueue's doc
    // comment) is different enough to have deserved one. Matrix-proven
    // to cross-compile from this host; NOT run-verified — there is no
    // Mac in this sandbox, the same honesty gap `has_db`'s ios/android
    // split states for a different capability.
    .has_reactor = true,
    .has_db = builtin.target.os.tag == .macos, // zig bundles Apple libc
    // headers for macos only; ios/tvos/watchos need the real SDK's
};

pub const readFileAlloc = shared.libc_fs.readFileAlloc;
pub const writeFileAll = shared.libc_fs.writeFileAll;
pub const deleteFile = shared.libc_fs.deleteFile;
pub const logLine = shared.libc_fs.logLine;
pub const sleepMs = shared.libc_fs.sleepMs;
pub const randomBytes = shared.libc_fs.randomBytes;
pub const TcpConnection = shared.libc_fs.TcpConnection;
pub const tcpConnect = shared.libc_fs.tcpConnect;
pub const tcpSend = shared.libc_fs.tcpSend;
pub const tcpRecv = shared.libc_fs.tcpRecv;
pub const tcpClose = shared.libc_fs.tcpClose;
pub const tcpSetNonBlocking = shared.libc_fs.tcpSetNonBlocking;
pub const tcpConnectNonBlocking = shared.libc_fs.tcpConnectNonBlocking;
pub const tcpConnectCheck = shared.libc_fs.tcpConnectCheck;
pub const UdpConnection = shared.libc_fs.UdpConnection;
pub const udpConnect = shared.libc_fs.udpConnect;
pub const udpSend = shared.libc_fs.udpSend;
pub const udpRecv = shared.libc_fs.udpRecv;
pub const udpClose = shared.libc_fs.udpClose;

pub const Reactor = shared.apple_kqueue.Reactor;
pub const reactorCreate = shared.apple_kqueue.reactorCreate;
pub const reactorAdd = shared.apple_kqueue.reactorAdd;
pub const reactorRemove = shared.apple_kqueue.reactorRemove;
pub const reactorWait = shared.apple_kqueue.reactorWait;
pub const reactorClose = shared.apple_kqueue.reactorClose;

pub fn nowMs() i64 {
    // Through libSystem's clock_gettime — on Apple platforms libSystem is
    // always present, and as an extern call it costs the static archive
    // nothing until the app links it on the Mac side.
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return "lib" ++ base ++ ".dylib";
}
