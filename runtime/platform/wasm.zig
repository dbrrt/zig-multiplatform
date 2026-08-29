//! WebAssembly platform implementation (§5.3) — the platform file that
//! justifies the whole directory existing, because wasm is where the
//! defaults genuinely break:
//!
//! * freestanding (browser) has NO wall clock — the host must inject one.
//!   `zmp_host_now_ms` below is a wasm import the JS glue satisfies with
//!   `Date.now` (see examples/ledger/platforms/web/test/run.mjs). WASI
//!   builds have a real clock through std, so the divergence is handled
//!   here, inside the wasm family, not smeared across the codebase.
//! * blocking is forbidden on the browser main thread, so the
//!   capabilities force async — a zmp-std module that would block reads
//!   `caps.blocking_forbidden` and refuses to compile a sync path.

const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared.zig");

pub const name = "wasm";

const is_wasi = builtin.target.os.tag == .wasi;

pub const caps = @import("platform.zig").Capabilities{
    .has_jni = false,
    .has_objc_runtime = false,
    // Threads exist on wasm only behind SharedArrayBuffer + COOP/COEP
    // headers (§5.3); v0 declares them absent rather than conditionally
    // present, so nothing silently assumes a worker pool.
    .has_threads = false,
    .blocking_forbidden = !is_wasi,
    .has_native_wall_clock = is_wasi,
    // Both freestanding (the host-import backend below) and WASI (the
    // path_open-based `wasi_fs` backend below) have real implementations.
    .has_file_io = true,
    // Neither side of the wasm family gets raw sockets: freestanding has
    // no socket API at all in a browser sandbox (the browser's real
    // equivalent, `fetch`, is a request/response abstraction, not a raw
    // stream this contract could expose honestly), and WASI preview1 has
    // no general-purpose "open an outbound TCP connection" call either
    // (only inherited/pre-opened sockets, which don't fit a caller-chosen
    // address). `zmp.http`'s browser path — Phase 2/3 — would need its
    // own `fetch`-shaped host import here, not this TCP-shaped contract.
    .has_raw_sockets = false,
    // Neither side has an arbitrary-fd readiness-wait syscall to back
    // this with: freestanding has no fd concept at all, and WASI
    // preview1's `poll_oneoff` (already used for `sleepMs` above) only
    // takes clock subscriptions in this codebase's use of it, not a
    // general fd-readiness one usable the way epoll's `EPOLLIN`/
    // `EPOLLOUT` are.
    .has_reactor = false,
    .has_db = false,
};

/// Host-provided wall clock for the browser build. The JS glue must
/// register this under `env.zmp_host_now_ms` at instantiation; a module
/// that reaches a clockless code path without it fails at instantiation
/// (a loud, immediate error) rather than reading a wrong time.
extern "env" fn zmp_host_now_ms() f64;

pub fn nowMs() i64 {
    if (is_wasi) {
        // Direct WASI syscall — this is the `readFileAlloc` file below's
        // clock counterpart: found while wiring `has_file_io` through
        // this file, because tools/genabi's wasm32-wasi build compiles
        // this whole file (api.zig imports zmp, which imports platform)
        // even though genabi never calls `Instant.now()` — so a
        // previous version of this line (`std.time.milliTimestamp()`,
        // an API this Zig release removed) compiled cleanly as dead
        // code and would only have failed the moment something called
        // it under wasm32-wasi.
        var ns: std.os.wasi.timestamp_t = undefined;
        _ = std.os.wasi.clock_time_get(.REALTIME, 1, &ns);
        return @intCast(ns / 1_000_000);
    }
    return @intFromFloat(zmp_host_now_ms());
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return base ++ ".wasm";
}

/// Host-provided key-value store for the browser build (freestanding
/// has no filesystem at all — the browser's real equivalent is
/// localStorage/IndexedDB, which is exactly why this is a host import
/// rather than a syscall, same reasoning as `zmp_host_now_ms` above).
/// `path` doubles as the storage key.
///
/// Two-call protocol for `get`, since the value's length isn't known
/// ahead of a call: passing `out_cap = 0` returns the value's real
/// length (or -1 if the key is missing) without writing anything; the
/// caller then allocates that many bytes and calls again to fill them.
extern "env" fn zmp_host_store_get(key_ptr: [*]const u8, key_len: usize, out_ptr: [*]u8, out_cap: usize) i32;
extern "env" fn zmp_host_store_set(key_ptr: [*]const u8, key_len: usize, val_ptr: [*]const u8, val_len: usize) void;
extern "env" fn zmp_host_store_delete(key_ptr: [*]const u8, key_len: usize) void;

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (is_wasi) return wasi_fs.readFileAlloc(alloc, path);
    var probe: [1]u8 = undefined;
    const needed = zmp_host_store_get(path.ptr, path.len, &probe, 0);
    if (needed < 0) return error.NotFound;
    const len: usize = @intCast(needed);
    const buf = try alloc.alloc(u8, len);
    errdefer alloc.free(buf);
    if (len > 0) _ = zmp_host_store_get(path.ptr, path.len, buf.ptr, buf.len);
    return buf;
}

pub fn writeFileAll(path: []const u8, data: []const u8) !void {
    if (is_wasi) return wasi_fs.writeFileAll(path, data);
    zmp_host_store_set(path.ptr, path.len, data.ptr, data.len);
}

pub fn deleteFile(path: []const u8) !void {
    if (is_wasi) return wasi_fs.deleteFile(path);
    zmp_host_store_delete(path.ptr, path.len);
}

/// A real WASI backend, unlike the store's earlier `NotImplementedOnThisPlatform`:
/// WASI sandboxes filesystem access to explicitly "preopened" directories
/// (the host grants these at instantiation — Node's `--preopens` for
/// `run-wasm32.mjs`-style callers), so every path first needs matching
/// against one via `fd_prestat_get`/`fd_prestat_dir_name` (longest-prefix
/// match, the standard WASI convention) before `path_open` can use it.
const wasi_fs = struct {
    const wasi = std.os.wasi;

    fn findPreopen(path: []const u8) ?struct { fd: wasi.fd_t, rel: []const u8 } {
        var fd: wasi.fd_t = 3; // preopened dirs are conventionally fd 3, 4, 5, ...
        var best: ?struct { fd: wasi.fd_t, prefix_len: usize } = null;
        while (fd < 3 + 64) : (fd += 1) {
            var prestat: wasi.prestat_t = undefined;
            if (wasi.fd_prestat_get(fd, &prestat) != .SUCCESS) continue;
            if (prestat.pr_type != .DIR) continue;
            const name_len = prestat.u.dir.pr_name_len;
            var name_buf: [1024]u8 = undefined;
            if (name_len > name_buf.len) continue;
            if (wasi.fd_prestat_dir_name(fd, &name_buf, name_len) != .SUCCESS) continue;
            const preopen_name = name_buf[0..name_len];
            if (path.len >= preopen_name.len and std.mem.eql(u8, path[0..preopen_name.len], preopen_name)) {
                if (best == null or preopen_name.len > best.?.prefix_len) best = .{ .fd = fd, .prefix_len = preopen_name.len };
            }
        }
        const b = best orelse return null;
        var rel = path[b.prefix_len..];
        if (rel.len > 0 and rel[0] == '/') rel = rel[1..];
        return .{ .fd = b.fd, .rel = rel };
    }

    fn openForRead(path: []const u8) !wasi.fd_t {
        const preopen = findPreopen(path) orelse return error.NotFound;
        var out_fd: wasi.fd_t = undefined;
        const rights = wasi.rights_t{ .FD_READ = true };
        const err = wasi.path_open(preopen.fd, .{}, preopen.rel.ptr, preopen.rel.len, .{}, rights, rights, .{}, &out_fd);
        if (err != .SUCCESS) return error.NotFound;
        return out_fd;
    }

    pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        const fd = try openForRead(path);
        defer _ = wasi.fd_close(fd);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(alloc);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const iov = [1]wasi.iovec_t{.{ .base = &chunk, .len = chunk.len }};
            var nread: usize = 0;
            if (wasi.fd_read(fd, &iov, 1, &nread) != .SUCCESS) return error.Failed;
            if (nread == 0) break;
            try buf.appendSlice(alloc, chunk[0..nread]);
        }
        return buf.toOwnedSlice(alloc);
    }

    pub fn writeFileAll(path: []const u8, data: []const u8) !void {
        const preopen = findPreopen(path) orelse return error.Failed;
        var out_fd: wasi.fd_t = undefined;
        const rights = wasi.rights_t{ .FD_WRITE = true };
        const oflags = wasi.oflags_t{ .CREAT = true, .TRUNC = true };
        const err = wasi.path_open(preopen.fd, .{}, preopen.rel.ptr, preopen.rel.len, oflags, rights, rights, .{}, &out_fd);
        if (err != .SUCCESS) return error.Failed;
        defer _ = wasi.fd_close(out_fd);

        var written: usize = 0;
        while (written < data.len) {
            const iov = [1]wasi.ciovec_t{.{ .base = data[written..].ptr, .len = data.len - written }};
            var nwritten: usize = 0;
            if (wasi.fd_write(out_fd, &iov, 1, &nwritten) != .SUCCESS) return error.Failed;
            if (nwritten == 0) return error.Failed;
            written += nwritten;
        }
    }

    pub fn deleteFile(path: []const u8) !void {
        const preopen = findPreopen(path) orelse return error.NotFound;
        if (wasi.path_unlink_file(preopen.fd, preopen.rel.ptr, preopen.rel.len) != .SUCCESS) return error.NotFound;
    }
};

/// Host-provided logging for the browser build — `console.log`/`warn`/
/// `error`, chosen by `level`, is the real destination; there is no
/// stderr in a browser tab at all. WASI, unlike the store above, has a
/// straightforward `fd_write`-to-stderr path already proven in
/// tools/genabi/main.zig's `writeStdout`, so it gets a real
/// implementation here rather than another `NotImplementedOnThisPlatform`.
extern "env" fn zmp_host_log(level: i32, tag_ptr: [*]const u8, tag_len: usize, msg_ptr: [*]const u8, msg_len: usize) void;

pub fn logLine(level: @import("platform.zig").LogLevel, tag: []const u8, message: []const u8) void {
    if (is_wasi) {
        var buf: [1024]u8 = undefined;
        const line = shared.formatLogLine(&buf, level, tag, message);
        const iov = [1]std.os.wasi.ciovec_t{.{ .base = line.ptr, .len = line.len }};
        var nwritten: usize = 0;
        _ = std.os.wasi.fd_write(2, &iov, 1, &nwritten);
        return;
    }
    zmp_host_log(@intFromEnum(level), tag.ptr, tag.len, message.ptr, message.len);
}

/// WASI has a genuine blocking-wait syscall (`poll_oneoff` with a single
/// relative-clock subscription) — real, not a spin — since a WASI
/// process is a normal OS process underneath, unlike a browser tab.
pub fn sleepMs(ms: u64) void {
    if (is_wasi) {
        const sub = std.os.wasi.subscription_t{
            .userdata = 0,
            .u = .{
                .tag = .CLOCK,
                .u = .{
                    .clock = .{
                        .id = .REALTIME,
                        .timeout = ms * 1_000_000, // ms -> ns
                        .precision = 0,
                        .flags = 0, // relative timeout, not SUBSCRIPTION_CLOCK_ABSTIME
                    },
                },
            },
        };
        var ev: std.os.wasi.event_t = undefined;
        var n: usize = 0;
        _ = std.os.wasi.poll_oneoff(&sub, &ev, 1, &n);
        return;
    }
    // freestanding: no blocking-wait syscall exists at all — a browser
    // tab has no thread of its own to suspend without freezing the
    // page. This busy-spins against the same host clock import the
    // clock itself uses: the elapsed time comes out correct, which is
    // exactly why `caps.blocking_forbidden` (not a silently-wrong
    // result) is what should stop a caller from reaching for this here.
    const start = nowMs();
    while (nowMs() - start < @as(i64, @intCast(ms))) {
        std.atomic.spinLoopHint();
    }
}

/// Host-provided CSPRNG for the browser build — the JS glue satisfies
/// this with `crypto.getRandomValues` (the actual Web Crypto entropy
/// source; `Math.random` is explicitly not cryptographically secure and
/// has no place here), same host-import shape as the clock/store/log
/// imports above. WASI gets a direct syscall instead, same as its clock.
extern "env" fn zmp_host_random_bytes(ptr: [*]u8, len: usize) void;

pub fn randomBytes(buf: []u8) void {
    if (is_wasi) {
        _ = std.os.wasi.random_get(buf.ptr, buf.len);
        return;
    }
    zmp_host_random_bytes(buf.ptr, buf.len);
}

/// Genuinely not implemented on either side of this family — see
/// `caps.has_raw_sockets`'s doc comment above for why neither browser
/// freestanding nor WASI preview1 can honestly support a
/// caller-chosen-address TCP `connect` the way native platforms do.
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
