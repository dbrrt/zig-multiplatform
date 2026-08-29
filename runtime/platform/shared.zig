//! Helpers shared by more than one platform file, so posix-family
//! platforms don't copy-paste each other. Only platform/*.zig may import
//! this — it is not part of the dispatcher's public surface.

const std = @import("std");

pub fn posixSoName(comptime base: []const u8) []const u8 {
    return "lib" ++ base ++ ".so";
}

const LogLevel = @import("platform.zig").LogLevel;

fn levelLabel(level: LogLevel) []const u8 {
    return switch (level) {
        .debug => "DEBUG",
        .info => "INFO",
        .warn => "WARN",
        .err => "ERROR",
    };
}

/// The pure, testable half of `logLine`: formats one line into `buf`,
/// truncating the message rather than failing if it doesn't fit — a
/// logging call should never be able to crash its caller over a long
/// message. Shared by every native backend's `logLine` (they differ
/// only in how the formatted bytes actually get written out).
pub fn formatLogLine(buf: []u8, level: LogLevel, tag: []const u8, message: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "[{s}] {s}: {s}\n", .{ levelLabel(level), tag, message }) catch buf;
}

const testing = std.testing;

test "formatLogLine formats level, tag, and message on one line" {
    var buf: [128]u8 = undefined;
    const line = formatLogLine(&buf, .warn, "auth", "token expired");
    try testing.expectEqualStrings("[WARN] auth: token expired\n", line);
}

test "formatLogLine truncates rather than failing on an oversized message" {
    var buf: [16]u8 = undefined;
    const line = formatLogLine(&buf, .err, "x", "this message is far too long to fit in the buffer");
    try testing.expect(line.len <= buf.len);
}

/// Whole-file read/write/delete via raw Linux syscalls — no libc
/// dependency, so a static lib built from this links into anything.
/// Shared by linux.zig and android.zig: same kernel, same syscalls, even
/// though the two are deliberately not the same platform file otherwise
/// (see linux.zig's doc comment on why Android gets its own file at all).
pub const linux_syscall_fs = struct {
    fn pathZ(buf: *[std.fs.max_path_bytes:0]u8, path: []const u8) ![*:0]const u8 {
        if (path.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return buf[0..path.len :0];
    }

    pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) !([]u8) {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd_raw = std.os.linux.open(path_z, @bitCast(std.os.linux.O{ .ACCMODE = .RDONLY }), 0);
        const signed_fd: isize = @bitCast(fd_raw);
        if (signed_fd < 0) return error.NotFound;
        const fd: i32 = @intCast(fd_raw);
        defer _ = std.os.linux.close(fd);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(alloc);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = std.os.linux.read(fd, &chunk, chunk.len);
            const signed_n: isize = @bitCast(n);
            if (signed_n < 0) return error.Failed;
            if (signed_n == 0) break;
            try buf.appendSlice(alloc, chunk[0..@intCast(signed_n)]);
        }
        return buf.toOwnedSlice(alloc);
    }

    pub fn writeFileAll(path: []const u8, data: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd_raw = std.os.linux.open(path_z, @bitCast(std.os.linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), 0o644);
        const signed_fd: isize = @bitCast(fd_raw);
        if (signed_fd < 0) return error.Failed;
        const fd: i32 = @intCast(fd_raw);
        defer _ = std.os.linux.close(fd);

        var written: usize = 0;
        while (written < data.len) {
            const n = std.os.linux.write(fd, data[written..].ptr, data.len - written);
            const signed_n: isize = @bitCast(n);
            if (signed_n <= 0) return error.Failed;
            written += @intCast(signed_n);
        }
    }

    pub fn deleteFile(path: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const rc: isize = @bitCast(std.os.linux.unlink(path_z));
        if (rc < 0) return error.NotFound;
    }

    pub fn logLine(level: LogLevel, tag: []const u8, message: []const u8) void {
        var buf: [1024]u8 = undefined;
        const line = formatLogLine(&buf, level, tag, message);
        var written: usize = 0;
        while (written < line.len) {
            const n = std.os.linux.write(2, line[written..].ptr, line.len - written);
            const signed_n: isize = @bitCast(n);
            if (signed_n <= 0) return; // best-effort: a broken stderr fd shouldn't propagate as an error
            written += @intCast(signed_n);
        }
    }

    pub fn sleepMs(ms: u64) void {
        var req = std.os.linux.timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * 1_000_000),
        };
        // A signal can interrupt nanosleep early (EINTR) with the
        // remaining time written back to `req` — loop until the full
        // duration has actually elapsed rather than returning early.
        while (true) {
            var rem: std.os.linux.timespec = undefined;
            const rc: isize = @bitCast(std.os.linux.nanosleep(&req, &rem));
            if (rc == 0) return;
            req = rem;
        }
    }

    /// `getrandom(2)` as a raw syscall — no libc dependency, matching the
    /// rest of this struct. A short read (rare, but real per the man page
    /// for large buffers) or an `EINTR` just means "try again for the
    /// rest"; there's no partial-entropy result worth returning to a
    /// caller who asked for secure random bytes.
    pub fn randomBytes(buf: []u8) void {
        var filled: usize = 0;
        while (filled < buf.len) {
            const n = std.os.linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
            const signed_n: isize = @bitCast(n);
            if (signed_n <= 0) continue; // EINTR or a spurious short read: retry
            filled += @intCast(signed_n);
        }
    }

    /// A connected TCP socket, as a raw file descriptor — `read`/`write`
    /// (already used for files above) work on it exactly like a file
    /// once `connect` succeeds, so `tcpSend`/`tcpRecv` need no separate
    /// `send`/`recv` syscalls at all.
    pub const TcpConnection = i32;

    pub fn tcpConnect(ipv4: [4]u8, port: u16) !TcpConnection {
        const linux = std.os.linux;
        const fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
        const fd: isize = @bitCast(fd_raw);
        if (fd < 0) return error.ConnectFailed;
        const conn: i32 = @intCast(fd);
        errdefer _ = linux.close(conn);

        const addr = linux.sockaddr.in{
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast(ipv4),
        };
        const rc: isize = @bitCast(linux.connect(conn, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
        if (rc != 0) return error.ConnectFailed;
        return conn;
    }

    /// Shared by `tcpSend`/`tcpRecv` (and their UDP counterparts don't
    /// need this — `SO_RCVTIMEO`'s `EAGAIN` already gets its own
    /// dedicated `Timeout` mapping there): a negative raw-syscall return
    /// whose magnitude is `EAGAIN` means "a non-blocking socket had
    /// nothing to give right now", genuinely different from every other
    /// negative return, which means a real failure.
    fn isEagain(signed_n: isize) bool {
        const linux = std.os.linux;
        const errno_num: u16 = @intCast(-signed_n);
        return @as(linux.E, @enumFromInt(errno_num)) == .AGAIN;
    }

    /// A signal delivered to this thread mid-syscall — genuinely
    /// different from a real failure the same way `EAGAIN` is: a
    /// transient, expected condition every OTHER blocking-syscall
    /// wrapper in this file already retries on (`sleepMs`'s `nanosleep`
    /// loop, `randomBytes`'s `getrandom` loop) but which `tcpSend`/
    /// `tcpRecv` didn't, until an adversarial review of this exact file
    /// found the gap: any process that installs a signal handler for
    /// ANY reason (a spawned `std.Thread`'s implicit signals, a
    /// profiler, etc.) could have a real, healthy connection's request
    /// fail outright on a completely unrelated signal.
    fn isEintr(signed_n: isize) bool {
        const linux = std.os.linux;
        const errno_num: u16 = @intCast(-signed_n);
        return @as(linux.E, @enumFromInt(errno_num)) == .INTR;
    }

    /// Returns the number of bytes actually written, which can be LESS
    /// than `data.len` even with no error at all — the real partial-write
    /// outcome a non-blocking `tcpSetNonBlocking(conn, true)` connection
    /// can genuinely produce (some bytes accepted into the kernel's send
    /// buffer, then the next `write` would block). An earlier version
    /// returned `!void`, mapping that case to a bare `error.WouldBlock`
    /// with no way for the caller to know how many bytes, if any, had
    /// already gone out on the wire — a real bug an adversarial review
    /// caught: a caller following the documented "retry the same buffer
    /// after `WouldBlock`" pattern would resend already-sent bytes a
    /// second time, corrupting the stream with duplicated data. The
    /// caller is now the one responsible for resuming from the returned
    /// offset (`data[written..]`) on a subsequent call, exactly the
    /// contract a raw POSIX `write()` itself already has.
    pub fn tcpSend(conn: TcpConnection, data: []const u8) !usize {
        var written: usize = 0;
        while (written < data.len) {
            const n = std.os.linux.write(conn, data[written..].ptr, data.len - written);
            const signed_n: isize = @bitCast(n);
            if (signed_n < 0) {
                if (isEintr(signed_n)) continue; // transient — retry the same call, no bytes lost
                if (isEagain(signed_n)) return written; // real partial progress, if any — not an error
                return error.SendFailed;
            }
            if (signed_n == 0) return error.SendFailed; // a stream socket write() returning 0 isn't a real "sent nothing, try again" case
            written += @intCast(signed_n);
        }
        return written; // == data.len
    }

    pub fn tcpRecv(conn: TcpConnection, buf: []u8) !usize {
        while (true) {
            const n = std.os.linux.read(conn, buf.ptr, buf.len);
            const signed_n: isize = @bitCast(n);
            if (signed_n < 0) {
                if (isEintr(signed_n)) continue;
                if (isEagain(signed_n)) return error.WouldBlock;
                return error.RecvFailed;
            }
            return @intCast(signed_n); // 0 is a real, honest EOF: the peer closed its end
        }
    }

    pub fn tcpClose(conn: TcpConnection) void {
        _ = std.os.linux.close(conn);
    }

    /// `F_GETFL` then `F_SETFL` with `O_NONBLOCK` flipped — the standard
    /// POSIX dance for toggling non-blocking mode on an already-open fd
    /// (there's no dedicated "make this nonblocking" syscall).
    pub fn tcpSetNonBlocking(conn: TcpConnection, nonblocking: bool) !void {
        const linux = std.os.linux;
        const current: isize = @bitCast(linux.fcntl(conn, linux.F.GETFL, 0));
        if (current < 0) return error.ConnectFailed;
        const nonblock_bit: u32 = @bitCast(linux.O{ .NONBLOCK = true });
        var flags: u32 = @intCast(current);
        if (nonblocking) flags |= nonblock_bit else flags &= ~nonblock_bit;
        const rc: isize = @bitCast(linux.fcntl(conn, linux.F.SETFL, flags));
        if (rc < 0) return error.ConnectFailed;
    }

    /// The non-blocking counterpart to `tcpConnect` — the first half of
    /// the standard POSIX non-blocking-connect dance: set `O_NONBLOCK`
    /// BEFORE `connect`, treat `EINPROGRESS` (the normal, expected
    /// return for a non-blocking connect that can't complete instantly)
    /// as "pending, not failed," and hand the caller a socket to wait
    /// for WRITABLE readiness on. Once writable, `tcpConnectCheck` below
    /// is the second half. Returns with the socket already non-blocking
    /// — the caller never needs a separate `tcpSetNonBlocking` call.
    /// A loopback connect genuinely can complete instantly (rc == 0);
    /// that's not an error and not special-cased away — the caller's
    /// writable-wait just fires immediately, same path either way.
    pub fn tcpConnectNonBlocking(ipv4: [4]u8, port: u16) !TcpConnection {
        const linux = std.os.linux;
        const fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
        const fd: isize = @bitCast(fd_raw);
        if (fd < 0) return error.ConnectFailed;
        const conn: i32 = @intCast(fd);
        errdefer _ = linux.close(conn);

        try tcpSetNonBlocking(conn, true);

        const addr = linux.sockaddr.in{
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast(ipv4),
        };
        const rc: isize = @bitCast(linux.connect(conn, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
        if (rc == 0) return conn; // completed instantly (loopback can)
        const errno_num: u16 = @intCast(-rc);
        if (@as(linux.E, @enumFromInt(errno_num)) == .INPROGRESS) return conn; // pending — the normal case
        return error.ConnectFailed;
    }

    /// The second half of the non-blocking-connect dance: once the
    /// socket from `tcpConnectNonBlocking` reports WRITABLE, this reads
    /// `SO_ERROR` — the kernel's actual verdict on how the connect
    /// finished — and maps it: 0 means genuinely connected, anything
    /// else (`ECONNREFUSED`, `ETIMEDOUT`, ...) means the connect failed
    /// for real. Skipping this check is the classic non-blocking-connect
    /// bug: a refused connection ALSO reports writable, so "writable"
    /// alone proves completion, never success.
    pub fn tcpConnectCheck(conn: TcpConnection) !void {
        const linux = std.os.linux;
        var so_error: c_int = 0;
        var optlen: linux.socklen_t = @sizeOf(c_int);
        const rc: isize = @bitCast(linux.getsockopt(conn, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&so_error), &optlen));
        if (rc != 0) return error.ConnectFailed;
        if (so_error != 0) return error.ConnectFailed;
    }

    /// A connected UDP socket, as a raw fd — same `TcpConnection` shape,
    /// since `read`/`write` work on a connected `SOCK.DGRAM` socket too
    /// once `connect` records the one peer it's allowed to exchange
    /// datagrams with.
    pub const UdpConnection = i32;

    pub fn udpConnect(ipv4: [4]u8, port: u16) !UdpConnection {
        const linux = std.os.linux;
        const fd_raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
        const fd: isize = @bitCast(fd_raw);
        if (fd < 0) return error.ConnectFailed;
        const conn: i32 = @intCast(fd);
        errdefer _ = linux.close(conn);

        const addr = linux.sockaddr.in{
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast(ipv4),
        };
        // UDP's `connect` never touches the network (no handshake to
        // fail) — it just records the one peer this socket's
        // `read`/`write` are now allowed to exchange datagrams with. A
        // non-zero return here means a real, local setup error (a bad
        // address family, an ENOMEM), not "the peer is unreachable" —
        // that only becomes visible on the first send/recv.
        const rc: isize = @bitCast(linux.connect(conn, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
        if (rc != 0) return error.ConnectFailed;
        return conn;
    }

    pub fn udpSend(conn: UdpConnection, data: []const u8) !void {
        // A single `write` is correct for UDP (unlike TCP's `tcpSend`
        // loop above): a datagram is sent as one unit or not at all,
        // there's no partial-send concept to retry past.
        const n = std.os.linux.write(conn, data.ptr, data.len);
        const signed_n: isize = @bitCast(n);
        if (signed_n != data.len) return error.SendFailed;
    }

    pub fn udpRecv(conn: UdpConnection, buf: []u8, timeout_ms: u32) !usize {
        const linux = std.os.linux;
        const tv = linux.timeval{
            .sec = @intCast(timeout_ms / 1000),
            .usec = @intCast((timeout_ms % 1000) * 1000),
        };
        _ = linux.setsockopt(conn, linux.SOL.SOCKET, linux.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(linux.timeval));

        const n = linux.read(conn, buf.ptr, buf.len);
        const signed_n: isize = @bitCast(n);
        if (signed_n < 0) {
            // EAGAIN/EWOULDBLOCK is exactly what `SO_RCVTIMEO` turns a
            // would-otherwise-block-forever read into once the timeout
            // elapses — the one negative outcome this function reports
            // as `error.Timeout` rather than the generic `RecvFailed`,
            // since a caller (`zmp.http`'s DNS resolver) genuinely needs
            // to tell "nobody ever answered" apart from "the socket
            // itself broke".
            const errno_num: u16 = @intCast(-signed_n);
            if (@as(linux.E, @enumFromInt(errno_num)) == .AGAIN) return error.Timeout;
            return error.RecvFailed;
        }
        return @intCast(signed_n);
    }

    pub fn udpClose(conn: UdpConnection) void {
        _ = std.os.linux.close(conn);
    }

    /// The epoll fd itself, as a raw i32 — `epoll_create1`'s own return
    /// value, closed like any other fd.
    pub const Reactor = i32;

    pub fn reactorCreate() !Reactor {
        const linux = std.os.linux;
        const fd_raw = linux.epoll_create1(0);
        const fd: isize = @bitCast(fd_raw);
        if (fd < 0) return error.CreateFailed;
        return @intCast(fd);
    }

    fn interestToEpollEvents(interest: @import("platform.zig").ReactorInterest) u32 {
        const linux = std.os.linux;
        var events: u32 = 0;
        if (interest.readable) events |= linux.EPOLL.IN;
        if (interest.writable) events |= linux.EPOLL.OUT;
        return events;
    }

    pub fn reactorAdd(r: Reactor, fd: i32, interest: @import("platform.zig").ReactorInterest) !void {
        const linux = std.os.linux;
        var ev = linux.epoll_event{
            .events = interestToEpollEvents(interest),
            .data = .{ .fd = fd },
        };
        const rc: isize = @bitCast(linux.epoll_ctl(r, linux.EPOLL.CTL_ADD, fd, &ev));
        if (rc != 0) return error.RegisterFailed;
    }

    pub fn reactorRemove(r: Reactor, fd: i32) !void {
        const linux = std.os.linux;
        // `epoll_ctl`'s `CTL_DEL` doesn't read the passed `event` at all
        // (a long-standing kernel quirk — only pre-2.6.9 kernels ever
        // needed a non-null one), but this Zig release's signature still
        // requires a pointer; a zeroed one is never dereferenced for a
        // real read.
        var ev: linux.epoll_event = std.mem.zeroes(linux.epoll_event);
        const rc: isize = @bitCast(linux.epoll_ctl(r, linux.EPOLL.CTL_DEL, fd, &ev));
        if (rc != 0) return error.RegisterFailed;
    }

    /// Fills at most 64 of `out` per call even if it's larger — a fixed
    /// stack buffer, not `out.len`, sizes the actual `epoll_wait` call
    /// (the raw `linux.epoll_event` shape isn't `ReadyEvent`'s shape, so
    /// there's no way to have the kernel write directly into `out`
    /// without a translation pass regardless). A caller wanting more
    /// than 64 ready fds in one logical wait loops calling this again;
    /// real workloads batching that many ready fds at once are rare
    /// enough that this is a real, disclosed limit, not a silent one.
    pub fn reactorWait(r: Reactor, out: []@import("platform.zig").ReadyEvent, timeout_ms: i32) !usize {
        // `out.len == 0` is a real, legitimate "no room right now" call
        // (a caller sizing its buffer dynamically could produce one),
        // not an error — handled explicitly rather than reaching
        // `epoll_wait` with `maxevents=0`, which Linux documents as a
        // hard `EINVAL`, not a clean "0 events" the rest of this
        // function's own contract otherwise promises. Found by
        // adversarial review, not by a failing test.
        if (out.len == 0) return 0;
        const linux = std.os.linux;
        var raw_events: [64]linux.epoll_event = undefined;
        const max = @min(out.len, raw_events.len);
        const n_raw: isize = while (true) {
            const raw = linux.epoll_wait(r, &raw_events, @intCast(max), timeout_ms);
            const signed: isize = @bitCast(raw);
            if (signed < 0) {
                // `EINTR` — a signal delivered to this thread while
                // blocked in the kernel — is exactly as transient and
                // retry-worthy here as it is for `tcpSend`/`tcpRecv`
                // (see their own `isEintr` comment); every other
                // negative return is a real failure.
                const errno_num: u16 = @intCast(-signed);
                if (@as(linux.E, @enumFromInt(errno_num)) == .INTR) continue;
                return error.WaitFailed;
            }
            break signed;
        };
        const n: usize = @intCast(n_raw);
        for (raw_events[0..n], 0..) |ev, i| {
            out[i] = .{
                .fd = ev.data.fd,
                .readable = (ev.events & linux.EPOLL.IN) != 0,
                .writable = (ev.events & linux.EPOLL.OUT) != 0,
                .err_or_hup = (ev.events & (linux.EPOLL.ERR | linux.EPOLL.HUP)) != 0,
            };
        }
        return n;
    }

    pub fn reactorClose(r: Reactor) void {
        _ = std.os.linux.close(r);
    }
};

/// Same contract, implemented against plain libc (`std.c`) — for
/// targets where libc/libSystem is always linked anyway (Apple) or
/// where a raw-syscall implementation has no obvious single target
/// (`other.zig`'s fallback).
pub const libc_fs = struct {
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn nanosleep(rqtp: *const std.c.timespec, rmtp: ?*std.c.timespec) c_int;
    // `getentropy(2)`, not `getrandom(2)`: `libc_fs` backs Apple (and the
    // `other.zig` fallback), and Apple's libSystem has never shipped
    // Linux's `getrandom` — `getentropy` is the one CSPRNG entry point
    // that's actually portable across glibc, macOS/libSystem, and the
    // BSDs this struct's callers might land on. Its one wrinkle: the man
    // page caps a single call at 256 bytes, so callers asking for more
    // need it in a loop (see `randomBytes` below).
    extern "c" fn getentropy(buffer: [*]u8, length: usize) c_int;

    fn pathZ(buf: *[std.fs.max_path_bytes:0]u8, path: []const u8) ![*:0]const u8 {
        if (path.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return buf[0..path.len :0];
    }

    pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (fd < 0) return error.NotFound;
        defer _ = close(fd);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(alloc);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = std.c.read(fd, &chunk, chunk.len);
            if (n < 0) return error.Failed;
            if (n == 0) break;
            try buf.appendSlice(alloc, chunk[0..@intCast(n)]);
        }
        return buf.toOwnedSlice(alloc);
    }

    pub fn writeFileAll(path: []const u8, data: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd = std.c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
        if (fd < 0) return error.Failed;
        defer _ = close(fd);

        var written: usize = 0;
        while (written < data.len) {
            const n = std.c.write(fd, data[written..].ptr, data.len - written);
            if (n <= 0) return error.Failed;
            written += @intCast(n);
        }
    }

    pub fn deleteFile(path: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        if (std.c.unlink(path_z) != 0) return error.NotFound;
    }

    pub fn logLine(level: LogLevel, tag: []const u8, message: []const u8) void {
        var buf: [1024]u8 = undefined;
        const line = formatLogLine(&buf, level, tag, message);
        var written: usize = 0;
        while (written < line.len) {
            const n = std.c.write(2, line[written..].ptr, line.len - written);
            if (n <= 0) return;
            written += @intCast(n);
        }
    }

    pub fn sleepMs(ms: u64) void {
        var req = std.c.timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * 1_000_000),
        };
        while (true) {
            var rem: std.c.timespec = undefined;
            if (nanosleep(&req, &rem) == 0) return;
            req = rem; // EINTR: finish out the remaining time
        }
    }

    // `socket(2)`: nested/private in std.c like `getentropy`/`getrandom`
    // above, so declared locally the same way. `connect` is already
    // `pub` on std.c, unlike `socket` — used directly below instead of
    // re-declared.
    extern "c" fn socket(domain: c_uint, sock_type: c_uint, protocol: c_uint) c_int;

    /// A connected TCP socket as a raw fd — `std.c.read`/`std.c.write`
    /// (already used for files above) work on it exactly like a file
    /// once `connect` succeeds.
    pub const TcpConnection = c_int;

    pub fn tcpConnect(ipv4: [4]u8, port: u16) !TcpConnection {
        const fd = socket(std.c.AF.INET, @intCast(std.c.SOCK.STREAM), 0);
        if (fd < 0) return error.ConnectFailed;
        errdefer _ = close(fd);

        const addr = std.c.sockaddr.in{
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast(ipv4),
        };
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) return error.ConnectFailed;
        return fd;
    }

    /// Same partial-write-count contract as `linux_syscall_fs.tcpSend`
    /// — see its own doc comment for why this returns `usize` (bytes
    /// actually written, possibly less than `data.len`) rather than the
    /// earlier `!void`, which silently discarded that count on
    /// `WouldBlock` and could make a caller resend already-sent bytes.
    pub fn tcpSend(conn: TcpConnection, data: []const u8) !usize {
        var written: usize = 0;
        while (written < data.len) {
            const n = std.c.write(conn, data[written..].ptr, data.len - written);
            if (n < 0) {
                if (std.c.errno(n) == .INTR) continue; // transient — see linux_syscall_fs's isEintr comment
                if (std.c.errno(n) == .AGAIN) return written; // real partial progress, if any — not an error
                return error.SendFailed;
            }
            if (n == 0) return error.SendFailed;
            written += @intCast(n);
        }
        return written;
    }

    pub fn tcpRecv(conn: TcpConnection, buf: []u8) !usize {
        while (true) {
            const n = std.c.read(conn, buf.ptr, buf.len);
            if (n < 0) {
                if (std.c.errno(n) == .INTR) continue;
                if (std.c.errno(n) == .AGAIN) return error.WouldBlock;
                return error.RecvFailed;
            }
            return @intCast(n); // 0 is a real, honest EOF: the peer closed its end
        }
    }

    pub fn tcpClose(conn: TcpConnection) void {
        _ = close(conn);
    }

    /// Same `F_GETFL`/`F_SETFL` dance as the raw-syscall backend above,
    /// through libc's variadic `fcntl` instead.
    pub fn tcpSetNonBlocking(conn: TcpConnection, nonblocking: bool) !void {
        const current = std.c.fcntl(conn, std.c.F.GETFL);
        if (current < 0) return error.ConnectFailed;
        const nonblock_bit: c_int = @bitCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
        var flags: c_int = current;
        if (nonblocking) flags |= nonblock_bit else flags &= ~nonblock_bit;
        if (std.c.fcntl(conn, std.c.F.SETFL, flags) < 0) return error.ConnectFailed;
    }

    /// Same non-blocking-connect first half as `linux_syscall_fs`'s
    /// version — see its doc comment for the full contract (`O_NONBLOCK`
    /// before `connect`, `EINPROGRESS` means pending-not-failed, socket
    /// returned already non-blocking, wait for WRITABLE then call
    /// `tcpConnectCheck`).
    pub fn tcpConnectNonBlocking(ipv4: [4]u8, port: u16) !TcpConnection {
        const fd = socket(std.c.AF.INET, @intCast(std.c.SOCK.STREAM), 0);
        if (fd < 0) return error.ConnectFailed;
        errdefer _ = close(fd);

        try tcpSetNonBlocking(fd, true);

        const addr = std.c.sockaddr.in{
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast(ipv4),
        };
        const rc = std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in));
        if (rc == 0) return fd; // completed instantly (loopback can)
        if (std.c.errno(rc) == .INPROGRESS) return fd; // pending — the normal case
        return error.ConnectFailed;
    }

    /// Same `SO_ERROR` second half as `linux_syscall_fs`'s version —
    /// see its doc comment for why "writable" alone proves completion,
    /// never success.
    pub fn tcpConnectCheck(conn: TcpConnection) !void {
        var so_error: c_int = 0;
        var optlen: std.c.socklen_t = @sizeOf(c_int);
        if (std.c.getsockopt(conn, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&so_error), &optlen) != 0) return error.ConnectFailed;
        if (so_error != 0) return error.ConnectFailed;
    }

    /// Same `TcpConnection`-shaped fd, same "`connect` a `SOCK.DGRAM`
    /// socket so `read`/`write` work on it directly" reasoning as
    /// `linux_syscall_fs`'s UDP counterpart above.
    pub const UdpConnection = c_int;

    pub fn udpConnect(ipv4: [4]u8, port: u16) !UdpConnection {
        const fd = socket(std.c.AF.INET, @intCast(std.c.SOCK.DGRAM), 0);
        if (fd < 0) return error.ConnectFailed;
        errdefer _ = close(fd);
        const addr = std.c.sockaddr.in{
            .port = std.mem.nativeToBig(u16, port),
            .addr = @bitCast(ipv4),
        };
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)) != 0) return error.ConnectFailed;
        return fd;
    }

    pub fn udpSend(conn: UdpConnection, data: []const u8) !void {
        const n = std.c.write(conn, data.ptr, data.len);
        if (n != data.len) return error.SendFailed;
    }

    extern "c" fn setsockopt(sockfd: c_int, level: c_int, optname: c_int, optval: ?*const anyopaque, optlen: std.c.socklen_t) c_int;

    pub fn udpRecv(conn: UdpConnection, buf: []u8, timeout_ms: u32) !usize {
        const tv = std.c.timeval{
            .sec = @intCast(timeout_ms / 1000),
            .usec = @intCast((timeout_ms % 1000) * 1000),
        };
        _ = setsockopt(conn, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval));

        const n = std.c.read(conn, buf.ptr, buf.len);
        if (n < 0) {
            // Same `SO_RCVTIMEO` -> `EAGAIN`/`EWOULDBLOCK` reasoning as
            // `linux_syscall_fs.udpRecv` above, just read through libc's
            // `errno` mechanism (a thread-local the C library sets)
            // instead of a raw syscall's negative-return convention.
            if (std.c.errno(n) == .AGAIN) return error.Timeout;
            return error.RecvFailed;
        }
        return @intCast(n);
    }

    pub fn udpClose(conn: UdpConnection) void {
        _ = close(conn);
    }

    /// `getentropy` caps a single call at 256 bytes (`EIO` past that), so
    /// this chunks; a non-zero return means "retry this chunk" (EINTR is
    /// the only documented transient failure) rather than a partial
    /// result silently short-changing the caller's entropy request.
    pub fn randomBytes(buf: []u8) void {
        var filled: usize = 0;
        while (filled < buf.len) {
            const chunk_len = @min(buf.len - filled, 256);
            if (getentropy(buf[filled..].ptr, chunk_len) == 0) filled += chunk_len;
        }
    }
};

/// The kqueue-backed `Reactor` for the Apple platform family (§7's
/// "epoll/kqueue/GCD event loop" — kqueue is the BSD-family analogue of
/// Linux's epoll: apple.zig's own doc comment names this as the real,
/// plannable next step deliberately deferred out of the epoll pass).
///
/// Not `std.c`: Zig's Darwin C bindings expose only `kevent64` (see
/// `std/c/darwin.zig`), not the plain `kqueue`/`kevent`/`EVFILT_*`
/// surface this uses — hand-declared here, matching the rest of this
/// codebase's house style of hand-declared externs over a header
/// translation (compoze_abi.h, the JNI glue, zmp.db's sqlite3_*). The
/// struct layout and constants are transcribed from Darwin's
/// <sys/event.h>, stable across macOS/iOS/tvOS/watchOS/visionOS.
///
/// The one real shape difference from epoll this comment exists to
/// flag: kqueue reports readable/writable as SEPARATE kevent records
/// (one per filter) even for the same fd, where epoll's single
/// `epoll_event.events` is already a combined bitmask. `reactorWait`
/// below coalesces same-fd records into one `ReadyEvent` so callers see
/// the same one-record-per-fd contract on every platform.
pub const apple_kqueue = struct {
    extern "c" fn kqueue() c_int;
    extern "c" fn kevent(kq: c_int, changelist: [*]const KEvent, nchanges: c_int, eventlist: [*]KEvent, nevents: c_int, timeout: ?*const std.c.timespec) c_int;
    // Redeclaring the same C symbol `libc_fs.close` already declares is
    // harmless (externs aren't namespaced at link time) — a private
    // decl in a sibling struct isn't reachable from here.
    extern "c" fn close(fd: c_int) c_int;

    /// Darwin's `struct kevent` (the 32-bit-`ident`-free, non-`kevent64`
    /// form): ident/filter/flags/fflags/data/udata, 32 bytes on every
    /// 64-bit Apple target. `udata` is unused here (ctx routing happens
    /// by `fd`, exactly like the epoll backend).
    const KEvent = extern struct {
        ident: usize,
        filter: i16,
        flags: u16,
        fflags: u32,
        data: isize,
        udata: ?*anyopaque = null,
    };

    const EVFILT_READ: i16 = -1;
    const EVFILT_WRITE: i16 = -2;
    const EV_ADD: u16 = 0x0001;
    const EV_DELETE: u16 = 0x0002;
    const EV_ENABLE: u16 = 0x0004;
    const EV_ERROR: u16 = 0x4000;

    /// The kqueue fd itself, as a raw i32 — `kqueue()`'s own return
    /// value, closed like any other fd.
    pub const Reactor = i32;

    pub fn reactorCreate() !Reactor {
        const fd = kqueue();
        if (fd < 0) return error.CreateFailed;
        return fd;
    }

    fn change(fd: i32, filter: i16, flags: u16) KEvent {
        return .{ .ident = @intCast(fd), .filter = filter, .flags = flags, .fflags = 0, .data = 0 };
    }

    pub fn reactorAdd(r: Reactor, fd: i32, interest: @import("platform.zig").ReactorInterest) !void {
        var changes: [2]KEvent = undefined;
        var n: usize = 0;
        if (interest.readable) {
            changes[n] = change(fd, EVFILT_READ, EV_ADD | EV_ENABLE);
            n += 1;
        }
        if (interest.writable) {
            changes[n] = change(fd, EVFILT_WRITE, EV_ADD | EV_ENABLE);
            n += 1;
        }
        if (n == 0) return; // caller bug per ReactorInterest's own doc — nothing to register
        // An eventlist with room for every change is what makes a
        // per-filter registration failure surface as EV_ERROR in THAT
        // slot instead of aborting the whole call and losing which of
        // up to two changes actually failed.
        var results: [2]KEvent = undefined;
        var zero_timeout = std.c.timespec{ .sec = 0, .nsec = 0 };
        const rc = kevent(r, &changes, @intCast(n), &results, @intCast(n), &zero_timeout);
        if (rc < 0) return error.RegisterFailed;
        for (results[0..n]) |res| {
            if ((res.flags & EV_ERROR) != 0 and res.data != 0) return error.RegisterFailed;
        }
    }

    pub fn reactorRemove(r: Reactor, fd: i32) !void {
        // `reactorRemove` (like epoll_ctl's CTL_DEL) takes no interest —
        // the caller may have registered read, write, or both. Delete
        // both filters unconditionally; ENOENT on whichever was never
        // added surfaces as EV_ERROR in that slot, which is expected and
        // ignored (mirrors epoll's atomic single-call full removal).
        var changes = [2]KEvent{
            change(fd, EVFILT_READ, EV_DELETE),
            change(fd, EVFILT_WRITE, EV_DELETE),
        };
        var results: [2]KEvent = undefined;
        var zero_timeout = std.c.timespec{ .sec = 0, .nsec = 0 };
        const rc = kevent(r, &changes, 2, &results, 2, &zero_timeout);
        if (rc < 0) return error.RegisterFailed;
    }

    /// Same 64-per-call batching limit as the epoll backend, for the
    /// same reason (a fixed stack buffer, not `out.len`, sizes the real
    /// `kevent` call — see `linux_syscall_fs.reactorWait`'s comment).
    pub fn reactorWait(r: Reactor, out: []@import("platform.zig").ReadyEvent, timeout_ms: i32) !usize {
        if (out.len == 0) return 0;
        var raw: [64]KEvent = undefined;
        const max = @min(out.len, raw.len);

        // kevent's own timeout convention: NULL blocks indefinitely,
        // a zeroed timespec polls without blocking, anything else waits
        // up to that duration — deliberately mapped 1:1 from
        // `reactorWait`'s own `-1`/`0`/`>0` contract rather than
        // reinventing it.
        var ts: std.c.timespec = undefined;
        var timeout_ptr: ?*const std.c.timespec = null;
        if (timeout_ms >= 0) {
            ts = .{ .sec = @intCast(@divTrunc(timeout_ms, 1000)), .nsec = @intCast(@mod(timeout_ms, 1000) * 1_000_000) };
            timeout_ptr = &ts;
        }

        const n_raw: c_int = while (true) {
            const rc = kevent(r, &[0]KEvent{}, 0, &raw, @intCast(max), timeout_ptr);
            if (rc < 0) {
                // EINTR — a signal delivered while blocked in the
                // kernel — is exactly as transient and retry-worthy here
                // as it is for the epoll backend's own `WaitFailed`
                // guard; every other negative return is a real failure.
                if (std.c.errno(rc) == .INTR) continue;
                return error.WaitFailed;
            }
            break rc;
        };

        // Coalesce same-fd records (see this struct's module doc for
        // why kqueue needs this and epoll doesn't): a linear scan is
        // fine at this batch size (<=64), the same reasoning
        // `reactorWait`'s own doc gives for not chasing a larger one.
        var n_out: usize = 0;
        for (raw[0..@intCast(n_raw)]) |ev| {
            const fd: i32 = @intCast(ev.ident);
            const readable = ev.filter == EVFILT_READ;
            const writable = ev.filter == EVFILT_WRITE;
            const err_or_hup = (ev.flags & 0x8000) != 0; // EV_EOF
            var found = false;
            for (out[0..n_out]) |*existing| {
                if (existing.fd == fd) {
                    existing.readable = existing.readable or readable;
                    existing.writable = existing.writable or writable;
                    existing.err_or_hup = existing.err_or_hup or err_or_hup;
                    found = true;
                    break;
                }
            }
            if (!found and n_out < out.len) {
                out[n_out] = .{ .fd = fd, .readable = readable, .writable = writable, .err_or_hup = err_or_hup };
                n_out += 1;
            }
        }
        return n_out;
    }

    pub fn reactorClose(r: Reactor) void {
        _ = close(r);
    }
};
