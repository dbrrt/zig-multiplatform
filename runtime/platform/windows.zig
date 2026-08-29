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
    .has_raw_sockets = false,
    // IOCP is Windows's real answer here, but it's a fundamentally
    // different *shape* of API from epoll/kqueue (completion-based —
    // "tell me an operation finished" — rather than readiness-based —
    // "tell me an fd is ready to read/write") — not a drop-in
    // implementation of this same `Reactor` contract, so it isn't
    // attempted as one. A real Windows async backend deserves its own
    // completion-based design, not a forced fit into this shape.
    .has_reactor = false,
    .has_db = false,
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

/// Real, unlike the file I/O and logging gaps above — `Sleep` is a
/// single, trivially simple kernel32 call with essentially no room to
/// get wrong, unlike the ntdll object-attributes dance file I/O needs,
/// so the same "stays undone rather than shipped unverified" reasoning
/// doesn't clear the bar here the way it does above. Still genuinely
/// unverified: this codebase has no way to run a compiled Windows binary.
extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;

pub fn sleepMs(ms: u64) void {
    Sleep(@intCast(@min(ms, std.math.maxInt(u32))));
}

/// Real, for the same reason `Sleep` above is: `RtlGenRandom` (exported
/// from advapi32.dll under its historical name `SystemFunction036`) is a
/// single flat call with a buffer and a length, no object-attributes
/// dance and no separate provider handle to open/close the way
/// `CryptGenRandom`/`BCryptGenRandom` need — simple enough to implement
/// with confidence despite this codebase having no way to run a compiled
/// Windows binary and verify it. Microsoft documents it as safe to call
/// this way despite the undocumented-sounding legacy name (Microsoft's
/// own `rand_s` CRT function is implemented on top of it).
extern "advapi32" fn SystemFunction036(RandomBuffer: [*]u8, RandomBufferLength: u32) callconv(.winapi) u8;

pub fn randomBytes(buf: []u8) void {
    // The documented max per call is 2^32-1 bytes, far past anything a
    // caller here would ever request in one shot, so no chunking loop is
    // needed the way `getentropy`'s 256-byte cap requires on Apple/other.
    _ = SystemFunction036(buf.ptr, @intCast(buf.len));
}

/// Genuinely not implemented, not a "should work, untested" guess — same
/// reasoning as the file I/O gap above: Winsock needs a real
/// `WSAStartup`/`WSACleanup` lifecycle around every socket call (unlike
/// POSIX sockets, which need no such per-process init step at all), and
/// this codebase has no way to run a compiled Windows binary to verify
/// that dance was done correctly. `caps.has_raw_sockets = false` lets a
/// caller (`zmp.http`) check before calling instead of only discovering
/// the gap from this error.
pub const TcpConnection = void;
pub fn tcpConnect(ipv4: [4]u8, port: u16) !TcpConnection {
    _ = ipv4;
    _ = port;
    return error.NotImplementedOnThisPlatform;
}
pub fn tcpSend(conn: TcpConnection, data: []const u8) !usize {
    _ = conn;
    _ = data;
    return error.NotImplementedOnThisPlatform;
}
pub fn tcpRecv(conn: TcpConnection, buf: []u8) !usize {
    _ = conn;
    _ = buf;
    return error.NotImplementedOnThisPlatform;
}
pub fn tcpClose(conn: TcpConnection) void {
    _ = conn;
}

pub fn tcpSetNonBlocking(conn: TcpConnection, nonblocking: bool) !void {
    _ = conn;
    _ = nonblocking;
    return error.NotImplementedOnThisPlatform;
}
pub fn tcpConnectNonBlocking(ipv4: [4]u8, port: u16) !TcpConnection {
    _ = ipv4;
    _ = port;
    return error.NotImplementedOnThisPlatform;
}
pub fn tcpConnectCheck(conn: TcpConnection) !void {
    _ = conn;
    return error.NotImplementedOnThisPlatform;
}

/// Same gap, same reason — see `tcpConnect`'s doc comment above.
pub const UdpConnection = void;
pub fn udpConnect(ipv4: [4]u8, port: u16) !UdpConnection {
    _ = ipv4;
    _ = port;
    return error.NotImplementedOnThisPlatform;
}
pub fn udpSend(conn: UdpConnection, data: []const u8) !void {
    _ = conn;
    _ = data;
    return error.NotImplementedOnThisPlatform;
}
pub fn udpRecv(conn: UdpConnection, buf: []u8, timeout_ms: u32) !usize {
    _ = conn;
    _ = buf;
    _ = timeout_ms;
    return error.NotImplementedOnThisPlatform;
}
pub fn udpClose(conn: UdpConnection) void {
    _ = conn;
}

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
