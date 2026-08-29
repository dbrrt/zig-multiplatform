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
    .has_raw_sockets = true,
    // No single obvious readiness-polling syscall for this fallback's
    // wide range of possible targets (unlike epoll on Linux) — a real
    // platform file promoted out of this fallback (see this file's own
    // module doc comment) is where a real backend belongs, the same way
    // its file I/O/sockets already work through the generic libc path.
    .has_reactor = false,
    .has_db = false,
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

pub const Reactor = void;
pub fn reactorCreate() !Reactor {
    return error.NotImplementedOnThisPlatform;
}
pub fn reactorAdd(r: Reactor, fd: i32, interest: @import("platform.zig").ReactorInterest) !void {
    _ = r;
    _ = fd;
    _ = interest;
    return error.NotImplementedOnThisPlatform;
}
pub fn reactorRemove(r: Reactor, fd: i32) !void {
    _ = r;
    _ = fd;
    return error.NotImplementedOnThisPlatform;
}
pub fn reactorWait(r: Reactor, out: []@import("platform.zig").ReadyEvent, timeout_ms: i32) !usize {
    _ = r;
    _ = out;
    _ = timeout_ms;
    return error.NotImplementedOnThisPlatform;
}
pub fn reactorClose(r: Reactor) void {
    _ = r;
}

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
