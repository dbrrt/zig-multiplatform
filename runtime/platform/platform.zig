//! The platform dispatch point (§3.2) — ZMP's replacement for KMP's
//! expect/actual, as files rather than a language feature. Exactly one of
//! the sibling files in this directory is compiled into any given build;
//! the switch below is resolved at comptime, so dead platforms are never
//! even analyzed for the current target.
//!
//! Every platform file must export the same surface (`name`, `caps`,
//! `nowMs`, `sharedLibFileName`) — the comptime block at the bottom is
//! the "expect" side of the contract: adding a platform file that misses
//! a declaration is a compile error on that platform, not a runtime
//! surprise. This is the file-per-platform convention the design doc
//! describes for library authors; runtime/core/* must never import
//! anything from this directory's siblings directly.

const builtin = @import("builtin");

/// Which platform family is this build for? Broad families, not triples:
/// code that needs the exact CPU or OS version reads `builtin.target`
/// directly; this enum exists for the coarse-grained switching app and
/// library code actually wants (§3.2).
pub const Platform = enum {
    apple, // macOS, iOS, tvOS, watchOS, visionOS — one Foundation-shaped world
    android,
    linux,
    windows,
    wasm, // browser (freestanding) and WASI both land here
    other,
};

pub const current: Platform = switch (builtin.target.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos => .apple,
    .linux => if (builtin.target.abi.isAndroid()) .android else .linux,
    .freestanding, .wasi => if (builtin.target.cpu.arch.isWasm()) .wasm else .other,
    .windows => .windows,
    else => .other,
};

/// The one compiled-in platform implementation. Everything platform-shaped
/// in the runtime and zmp-std goes through this import.
pub const impl = switch (current) {
    .apple => @import("apple.zig"),
    .android => @import("android.zig"),
    .linux => @import("linux.zig"),
    .windows => @import("windows.zig"),
    .wasm => @import("wasm.zig"),
    .other => @import("other.zig"),
};

/// What a platform is capable of — the flags library authors gate features
/// on, the way KMP's intermediate source sets (nativeMain, appleMain) get
/// used in practice, but as ordinary comptime data with compile errors
/// instead of unresolved-reference surprises.
pub const Capabilities = struct {
    /// A JNIEnv exists in-process (Android, or JVM-server via the JNI shell).
    has_jni: bool,
    /// objc_msgSend and the Foundation C surface are linkable.
    has_objc_runtime: bool,
    /// OS threads exist and blocking a worker is acceptable.
    has_threads: bool,
    /// Blocking the calling thread is forbidden (browser main thread).
    blocking_forbidden: bool,
    /// std.time can read a wall clock without host support.
    has_native_wall_clock: bool,
    /// `readFileAlloc`/`writeFileAll`/`deleteFile` are real on this
    /// platform, not `NotImplementedOnThisPlatform` stubs.
    has_file_io: bool,
    /// `tcpConnect`/`tcpSend`/`tcpRecv`/`tcpClose` are real syscalls here,
    /// not `NotImplementedOnThisPlatform` stubs. False on wasm (neither
    /// freestanding — no raw sockets in a browser sandbox at all — nor
    /// WASI preview1, which has no general-purpose socket API to open a
    /// new outbound connection with) and on Windows (Winsock's
    /// `WSAStartup` init dance is real but, like its file I/O, has no way
    /// to be verified here).
    has_raw_sockets: bool,
    /// `reactorCreate`/`reactorAdd`/`reactorRemove`/`reactorWait`/
    /// `reactorClose` are a real readiness-polling backend here (`epoll`
    /// on Linux/Android), not `NotImplementedOnThisPlatform` stubs. This
    /// is Phase 3's foundation primitive (§7's "real epoll/kqueue/GCD
    /// event loop", not yet wired into `EventLoop` itself — seeing
    /// whether a fd is ready is a different, smaller claim than "the
    /// event loop dispatches from it," and this capability is only the
    /// first one. False everywhere a real per-fd readiness-wait syscall
    /// doesn't exist yet: Apple (kqueue — a real, plannable next step,
    /// just not this one), Windows (IOCP is a different *shape* of API
    /// entirely, not a drop-in epoll-alike), and both sides of wasm (no
    /// arbitrary fd to poll in a browser sandbox; WASI preview1 has no
    /// multi-fd readiness call).
    has_reactor: bool,
    /// `zmp.db` is real here: build.zig's `attachSqlite` links the
    /// vendored sqlite3.c (vendor/sqlite/) into every artifact whose
    /// target this flag is true for — the flag and the link decision are
    /// a PAIRING (see attachSqlite's why-comment), not two independent
    /// facts, because a true flag without the linked C source is
    /// undefined `sqlite3_*` symbols at final link. True where zig can
    /// actually compile sqlite3.c from this host: linux-non-android
    /// (bundled glibc/musl headers; run-verified) and macos (bundled
    /// Apple libc headers; matrix-proven to build). False on android
    /// and ios — sqlite would run fine there, but compiling it needs
    /// the NDK's / Apple SDK's libc headers, which zig does not bundle
    /// (link sqlite in the platform build instead); false on Windows
    /// (can't be run-verified here, the same honesty rule as its file
    /// I/O) and both sides of wasm (no libc/VFS). Deliberately NOT
    /// reusing has_file_io: this flag makes a build-pairing claim file
    /// I/O doesn't.
    has_db: bool,
};

pub const caps: Capabilities = impl.caps;

/// Milliseconds since the Unix epoch, from wherever this platform keeps
/// its wall clock. On wasm-freestanding this is a host import (the JS
/// glue provides Date.now) — the concrete case that forces this to be a
/// per-platform function at all.
pub const nowMs = impl.nowMs;

/// The file name a shared library gets on this platform ("libx.so",
/// "x.dll", "libx.dylib") — comptime string math, used by packaging.
pub const sharedLibFileName = impl.sharedLibFileName;

/// Whole-file read/write/delete — the backend `zmp.store` persists
/// through (§6). `NotImplementedOnThisPlatform` is a real, honest
/// outcome, not a placeholder for "should work, untested": Windows
/// returns it today because this codebase has no way to run a Windows
/// binary and verify an ntdll-based implementation, and a *wrong* one
/// would be worse than an explicit gap. `NotFound` on a missing path is
/// not an error condition callers need to handle specially — `zmp.store`
/// treats it as "nothing persisted yet".
pub const FileError = error{
    NotFound,
    Failed,
    NotImplementedOnThisPlatform,
};
pub const readFileAlloc = impl.readFileAlloc;
pub const writeFileAll = impl.writeFileAll;
pub const deleteFile = impl.deleteFile;

/// The `zmp.log` backend (Kermit/Napier's analogue, §6): one already-
/// formatted line out to wherever this platform's structured log goes.
/// Best-effort by design, like every real logging library — there's no
/// error return, because a logging failure should never be the thing
/// that takes down the caller. Native targets write to stderr; wasm
/// forwards to a host import (`console.log`/`warn`/`error` in a real
/// browser); Windows is a documented no-op for the same
/// can't-verify-it-here reason as its file I/O.
pub const LogLevel = enum { debug, info, warn, err };
pub const logLine = impl.logLine;

/// The "timers" half of §7's "small event loop plus a structured task
/// API" — a real blocking sleep, one real syscall per platform family:
/// `nanosleep` on Linux/Android/Apple/`other.zig`, `Sleep` on Windows,
/// WASI's `poll_oneoff` with a clock subscription. On wasm-freestanding
/// there is no blocking-wait syscall to call at all — a browser tab has
/// no thread of its own to suspend without freezing the page — so that
/// impl instead busy-spins against the same `zmp_host_now_ms` host
/// import the clock uses: technically correct (the timing comes out
/// right) but exactly the kind of thing `caps.blocking_forbidden` exists
/// to warn callers away from before they reach for this function there.
pub const sleepMs = impl.sleepMs;

/// Fills `buf` with cryptographically secure random bytes — the one
/// piece of `zmp.crypto`'s "delegate to platform" half (§6) that turns
/// out to need only an OS entropy syscall, not a full crypto library:
/// `getrandom` on Linux/Android (raw syscall), `getentropy` via libc on
/// Apple/`other.zig`, `SystemFunction036`/`RtlGenRandom` from advapi32 on
/// Windows, WASI's own `random_get`, and a host import on
/// wasm-freestanding (`crypto.getRandomValues` in a real browser) — a
/// browser tab has no OS-level entropy syscall to call directly any more
/// than it has a filesystem or a blocking wait.
pub const randomBytes = impl.randomBytes;

/// A minimal, plain (non-TLS) TCP client — what `zmp.http` (§6) builds
/// its HTTP/1.1 request/response handling on top of. Deliberately
/// IPv4-address-in, not hostname-in — see `udpConnect`/`zmp.http`'s
/// hand-rolled DNS resolver below for why that's a *different* protocol
/// on top of this same layer, not a missing feature here.
/// `caps.has_raw_sockets` tells a caller whether these are real here at
/// all before it tries.
pub const TcpError = error{
    ConnectFailed,
    SendFailed,
    RecvFailed,
    /// A non-blocking `tcpRecv` (see `tcpSetNonBlocking` below) found no
    /// data *right now* — the real, expected outcome a caller pairs
    /// with `Reactor.reactorWait` to avoid blocking a thread on I/O at
    /// all: try the op, and only if this comes back does it actually
    /// wait for readiness first. Never returned by a still-blocking
    /// connection — those keep blocking the same as before
    /// `tcpSetNonBlocking` existed at all. `tcpSend` does NOT use this
    /// tag (see its own doc comment for why a plain `usize` return is
    /// the honest signal there instead).
    WouldBlock,
    NotImplementedOnThisPlatform,
};
pub const TcpConnection = impl.TcpConnection;
pub const tcpConnect = impl.tcpConnect;
/// Returns the number of bytes ACTUALLY written, which can be less than
/// `data.len` with no error at all on a non-blocking connection (some
/// bytes accepted, then the kernel's send buffer genuinely has no more
/// room right now) — the caller resumes from `data[written..]` on a
/// later call, the same partial-write contract a raw POSIX `write()`
/// itself already has. Deliberately NOT `TcpError.WouldBlock` for this
/// case (unlike `tcpRecv`): an earlier version returned `!void` and
/// mapped a partial-then-blocked write straight to `error.WouldBlock`,
/// silently discarding how many bytes had already gone out — a real bug
/// an adversarial review of this codebase's async HTTP code caught,
/// since a caller retrying the same full buffer after that error would
/// resend already-sent bytes, corrupting the stream with duplicated
/// data. A still-blocking connection always returns `data.len` (the
/// underlying loop only exits at full completion or a real error, never
/// a partial return, when nothing can make it stop blocking early).
pub const tcpSend = impl.tcpSend;
pub const tcpRecv = impl.tcpRecv;
pub const tcpClose = impl.tcpClose;
/// Toggles `O_NONBLOCK` on an already-`tcpConnect`ed connection — the
/// other half of `Reactor` actually being useful: pairing a *blocking*
/// socket with `reactorWait` still risks a rare block on the read/send
/// call itself (edge cases in exactly-how-much-is-ready), where a
/// non-blocking one instead returns `error.WouldBlock` immediately and
/// lets the caller genuinely never block a thread. Not yet used by
/// anything in this codebase beyond its own tests — wiring a real async
/// `zmp.http`/`EventLoop` op on top of `WouldBlock` + `Reactor` together
/// is the next real step this enables, not something this function
/// claims to have done itself.
pub const tcpSetNonBlocking = impl.tcpSetNonBlocking;
/// The two halves of the standard POSIX non-blocking-connect dance —
/// what a fully non-blocking client (no thread ever parked in
/// `connect(2)`) uses instead of `tcpConnect`: `tcpConnectNonBlocking`
/// sets `O_NONBLOCK` *before* connecting and treats `EINPROGRESS` as
/// "pending, not failed" (the returned socket is already non-blocking);
/// the caller then waits for WRITABLE readiness (e.g. via
/// `ReactorPump.registerWrite`) and calls `tcpConnectCheck`, which reads
/// the kernel's real verdict from `SO_ERROR` — required because a
/// REFUSED connection also reports writable, so writability alone only
/// ever proves the connect *finished*, never that it *succeeded*.
pub const tcpConnectNonBlocking = impl.tcpConnectNonBlocking;
pub const tcpConnectCheck = impl.tcpConnectCheck;

/// The UDP counterpart, used for exactly one thing so far: `zmp.http`'s
/// DNS resolver sends a query and reads back a reply on it. `connect`ing
/// a UDP socket to one peer (real, standard BSD sockets usage — not a
/// TCP-only trick) lets `udpSend`/`udpRecv` reuse plain `write`/`read`
/// under the hood exactly like `tcpSend`/`tcpRecv` do, no separate
/// `sendto`/`recvfrom` machinery needed. `udpRecv` takes an explicit
/// timeout because UDP has no connection to notice has died — a
/// non-responding resolver otherwise blocks forever, unlike a TCP peer
/// that at least sends a RST or lets a read return EOF on close.
pub const UdpError = error{
    ConnectFailed,
    SendFailed,
    RecvFailed,
    Timeout,
    NotImplementedOnThisPlatform,
};
pub const UdpConnection = impl.UdpConnection;
pub const udpConnect = impl.udpConnect;
pub const udpSend = impl.udpSend;
pub const udpRecv = impl.udpRecv;
pub const udpClose = impl.udpClose;

/// Phase 3's foundation primitive (§7): "is this fd ready for I/O yet",
/// answered by blocking on potentially MANY fds at once — the piece the
/// current `EventLoop` (a plain FIFO drain, see its own doc comment)
/// doesn't have at all, and the one a real epoll/kqueue-backed reactor
/// needs before `EventLoop` itself can dispatch from real I/O readiness
/// instead of only from `post`ed callbacks. Deliberately NOT wired into
/// `EventLoop` yet — that's real, separate follow-on work (a reactor
/// that can tell you a fd is readable is a different, smaller claim than
/// "the event loop drives async I/O from one"), and rushing that wiring
/// in the same step as proving the primitive itself works would risk
/// getting both wrong at once. `caps.has_reactor` tells a caller whether
/// this is real here before it tries.
pub const ReactorError = error{
    CreateFailed,
    RegisterFailed,
    WaitFailed,
    NotImplementedOnThisPlatform,
};
pub const Reactor = impl.Reactor;
/// What a caller wants to be notified about for one fd. At least one of
/// `readable`/`writable` must be true — asking for neither is a caller
/// bug (nothing to wait for), not a real "wait for nothing" use case.
pub const ReactorInterest = struct {
    readable: bool = false,
    writable: bool = false,
};
/// What actually became ready. `err_or_hup` surfaces `EPOLLERR`/
/// `EPOLLHUP` (a peer that reset the connection, e.g.) as its own
/// signal, since treating it as "readable" would have a caller's normal
/// read path discover the error indirectly instead of being told
/// directly what happened.
pub const ReadyEvent = struct {
    fd: i32,
    readable: bool,
    writable: bool,
    err_or_hup: bool,
};
pub const reactorCreate = impl.reactorCreate;
pub const reactorAdd = impl.reactorAdd;
pub const reactorRemove = impl.reactorRemove;
/// `timeout_ms`: `-1` blocks until at least one fd is ready (or forever,
/// if none ever is), `0` polls without blocking at all, matching
/// `epoll_wait`'s own convention exactly rather than inventing a
/// different one this layer would have to translate. Returns the number
/// of `ReadyEvent`s actually written into `out` (which may be `0` on a
/// timeout — that's a real, non-error outcome, not a `WaitFailed`).
pub const reactorWait = impl.reactorWait;
pub const reactorClose = impl.reactorClose;

comptime {
    // The "expect" side of expect/actual: every platform file must honor
    // the full contract. A new platform file that forgets one of these
    // fails here, at the declaration site, for exactly the target it broke.
    if (!@hasDecl(impl, "name")) @compileError("platform impl missing `name`");
    if (!@hasDecl(impl, "caps")) @compileError("platform impl missing `caps`");
    if (!@hasDecl(impl, "nowMs")) @compileError("platform impl missing `nowMs`");
    if (!@hasDecl(impl, "sharedLibFileName")) @compileError("platform impl missing `sharedLibFileName`");
    if (!@hasDecl(impl, "readFileAlloc")) @compileError("platform impl missing `readFileAlloc`");
    if (!@hasDecl(impl, "writeFileAll")) @compileError("platform impl missing `writeFileAll`");
    if (!@hasDecl(impl, "deleteFile")) @compileError("platform impl missing `deleteFile`");
    if (!@hasDecl(impl, "logLine")) @compileError("platform impl missing `logLine`");
    if (!@hasDecl(impl, "sleepMs")) @compileError("platform impl missing `sleepMs`");
    if (!@hasDecl(impl, "randomBytes")) @compileError("platform impl missing `randomBytes`");
    if (!@hasDecl(impl, "TcpConnection")) @compileError("platform impl missing `TcpConnection`");
    if (!@hasDecl(impl, "tcpConnect")) @compileError("platform impl missing `tcpConnect`");
    if (!@hasDecl(impl, "tcpSend")) @compileError("platform impl missing `tcpSend`");
    if (!@hasDecl(impl, "tcpRecv")) @compileError("platform impl missing `tcpRecv`");
    if (!@hasDecl(impl, "tcpClose")) @compileError("platform impl missing `tcpClose`");
    if (!@hasDecl(impl, "tcpSetNonBlocking")) @compileError("platform impl missing `tcpSetNonBlocking`");
    if (!@hasDecl(impl, "tcpConnectNonBlocking")) @compileError("platform impl missing `tcpConnectNonBlocking`");
    if (!@hasDecl(impl, "tcpConnectCheck")) @compileError("platform impl missing `tcpConnectCheck`");
    if (!@hasDecl(impl, "UdpConnection")) @compileError("platform impl missing `UdpConnection`");
    if (!@hasDecl(impl, "udpConnect")) @compileError("platform impl missing `udpConnect`");
    if (!@hasDecl(impl, "udpSend")) @compileError("platform impl missing `udpSend`");
    if (!@hasDecl(impl, "udpRecv")) @compileError("platform impl missing `udpRecv`");
    if (!@hasDecl(impl, "udpClose")) @compileError("platform impl missing `udpClose`");
    if (!@hasDecl(impl, "Reactor")) @compileError("platform impl missing `Reactor`");
    if (!@hasDecl(impl, "reactorCreate")) @compileError("platform impl missing `reactorCreate`");
    if (!@hasDecl(impl, "reactorAdd")) @compileError("platform impl missing `reactorAdd`");
    if (!@hasDecl(impl, "reactorRemove")) @compileError("platform impl missing `reactorRemove`");
    if (!@hasDecl(impl, "reactorWait")) @compileError("platform impl missing `reactorWait`");
    if (!@hasDecl(impl, "reactorClose")) @compileError("platform impl missing `reactorClose`");
}

const std = @import("std");

test "current platform resolves and honors the contract" {
    // Whatever host runs the tests, the dispatcher must have picked a real
    // impl whose capability data is coherent.
    try std.testing.expect(current != .other or builtin.target.os.tag == .other);
    if (caps.blocking_forbidden) try std.testing.expect(!caps.has_threads);
    try std.testing.expect(impl.name.len > 0);
}

test "sleepMs actually blocks for approximately the requested duration" {
    // "Approximately", not "at least": this genuinely measures wall-clock
    // time elapsing around a real call — the same real-syscall-or-nothing
    // standard as the file I/O and clock tests here, not a mock. Loose
    // bounds (an OS scheduler can legitimately run this thread late) but
    // tight enough to catch a `sleepMs` that's actually a no-op (would
    // read as ~0ms elapsed) or badly miscalculated (off by 1000x from a
    // ms/ns mixup, the exact class of bug this file's own nanosleep/
    // poll_oneoff timespec conversions could introduce).
    const requested_ms = 50;
    const start = nowMs();
    sleepMs(requested_ms);
    const elapsed = nowMs() - start;
    try std.testing.expect(elapsed >= requested_ms - 5); // small slack for clock granularity
    try std.testing.expect(elapsed < requested_ms * 20); // generous upper bound, not a no-op or a 1000x unit error
}

test "file I/O round-trips a real file where the platform supports it" {
    if (!caps.has_file_io) return error.SkipZigTest;
    const path = "/tmp/zmp_platform_file_io_test.bin";
    defer deleteFile(path) catch {};

    try writeFileAll(path, "hello from zmp.platform");
    const read_back = try readFileAlloc(std.testing.allocator, path);
    defer std.testing.allocator.free(read_back);
    try std.testing.expectEqualStrings("hello from zmp.platform", read_back);

    try deleteFile(path);
    try std.testing.expectError(error.NotFound, readFileAlloc(std.testing.allocator, path));
}

test "tcpConnect/tcpSend/tcpRecv round-trip a real loopback TCP connection where the platform supports it" {
    if (!caps.has_raw_sockets) return error.SkipZigTest;
    // This test IS the platform's own listening peer — no external
    // server process, no mocking: a raw `std.os.linux` listening socket
    // (this sandbox only ever runs this test natively on Linux) accepts
    // one connection on a worker thread and echoes back whatever it
    // reads, while the main thread drives the exact same `tcpConnect`/
    // `tcpSend`/`tcpRecv`/`tcpClose` calls `zmp.http` builds on.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const port: u16 = 19288;

    const listen_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const listen_fd: i32 = @intCast(@as(isize, @bitCast(listen_fd_raw)));
    try std.testing.expect(listen_fd >= 0);
    defer _ = linux.close(listen_fd);

    const reuse: c_int = 1;
    _ = linux.setsockopt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));

    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 }; // INADDR_ANY
    const bind_rc: isize = @bitCast(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
    try std.testing.expect(bind_rc == 0);
    const listen_rc: isize = @bitCast(linux.listen(listen_fd, 1));
    try std.testing.expect(listen_rc == 0);

    const Server = struct {
        fn acceptAndEcho(fd: i32) void {
            const conn_raw = linux.accept(fd, null, null);
            const conn: i32 = @intCast(@as(isize, @bitCast(conn_raw)));
            if (conn < 0) return;
            defer _ = linux.close(conn);
            var buf: [64]u8 = undefined;
            const n: isize = @bitCast(linux.read(conn, &buf, buf.len));
            if (n <= 0) return;
            _ = linux.write(conn, buf[0..@intCast(n)].ptr, @intCast(n)); // echo it straight back
        }
    };
    const server_thread = try std.Thread.spawn(.{}, Server.acceptAndEcho, .{listen_fd});
    defer server_thread.join();

    const conn = try tcpConnect(.{ 127, 0, 0, 1 }, port);
    defer tcpClose(conn);
    _ = try tcpSend(conn, "ping-over-a-real-loopback-socket"); // blocking send: always fully drains
    var recv_buf: [64]u8 = undefined;
    const got = try tcpRecv(conn, &recv_buf);
    try std.testing.expectEqualStrings("ping-over-a-real-loopback-socket", recv_buf[0..got]);
}

test "udpConnect/udpSend/udpRecv round-trip a real loopback UDP datagram where the platform supports it" {
    if (!caps.has_raw_sockets) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const port: u16 = 19290;

    const server_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    const server_fd: i32 = @intCast(@as(isize, @bitCast(server_fd_raw)));
    try std.testing.expect(server_fd >= 0);
    defer _ = linux.close(server_fd);

    const reuse: c_int = 1;
    _ = linux.setsockopt(server_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try std.testing.expect(@as(isize, @bitCast(linux.bind(server_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) == 0);

    const Server = struct {
        fn echoOneDatagram(fd: i32) void {
            var buf: [64]u8 = undefined;
            var from: linux.sockaddr.in = undefined;
            var from_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
            const n: isize = @bitCast(linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &from_len));
            if (n <= 0) return;
            _ = linux.sendto(fd, buf[0..@intCast(n)].ptr, @intCast(n), 0, @ptrCast(&from), from_len);
        }
    };
    const server_thread = try std.Thread.spawn(.{}, Server.echoOneDatagram, .{server_fd});
    defer server_thread.join();

    const conn = try udpConnect(.{ 127, 0, 0, 1 }, port);
    defer udpClose(conn);
    try udpSend(conn, "a-real-udp-datagram");
    var recv_buf: [64]u8 = undefined;
    const got = try udpRecv(conn, &recv_buf, 2000);
    try std.testing.expectEqualStrings("a-real-udp-datagram", recv_buf[0..got]);
}

test "udpRecv reports a real Timeout when the peer receives but never answers" {
    if (!caps.has_raw_sockets) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // Deliberately NOT "send to a port with nobody listening": on Linux,
    // a connected UDP socket sending there gets back a prompt
    // `ECONNREFUSED` (the kernel delivers the ICMP port-unreachable to
    // it almost immediately) — a real, different, and already-covered
    // failure mode, not the timeout this test means to exercise.
    // Confirmed by hand against this exact sandbox before writing this
    // test (a Python probe sending to a closed port got ECONNREFUSED in
    // under a millisecond, never a timeout). A real listener that
    // receives the datagram and silently drops it is what genuinely
    // exercises `udpRecv`'s timeout path — the actual failure mode a
    // non-responding DNS resolver would trigger for `zmp.http`.
    const port: u16 = 19291;
    const linux = std.os.linux;
    const server_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
    const server_fd: i32 = @intCast(@as(isize, @bitCast(server_fd_raw)));
    try std.testing.expect(server_fd >= 0);
    defer _ = linux.close(server_fd);
    const reuse: c_int = 1;
    _ = linux.setsockopt(server_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try std.testing.expect(@as(isize, @bitCast(linux.bind(server_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) == 0);

    const Server = struct {
        fn receiveAndDrop(fd: i32) void {
            var buf: [64]u8 = undefined;
            var from: linux.sockaddr.in = undefined;
            var from_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
            _ = linux.recvfrom(fd, &buf, buf.len, 0, @ptrCast(&from), &from_len); // received, deliberately never replied to
        }
    };
    const server_thread = try std.Thread.spawn(.{}, Server.receiveAndDrop, .{server_fd});
    defer server_thread.join();

    const conn = try udpConnect(.{ 127, 0, 0, 1 }, port);
    defer udpClose(conn);
    try udpSend(conn, "the peer will receive this and never reply");
    var recv_buf: [64]u8 = undefined;
    try std.testing.expectError(error.Timeout, udpRecv(conn, &recv_buf, 200));
}

test "reactorWait genuinely blocks until a real fd becomes readable, not before" {
    if (!caps.has_reactor) return error.SkipZigTest;
    if (!caps.has_raw_sockets) return error.SkipZigTest;
    // The actual claim this primitive makes: `reactorWait` reports a fd
    // ready ONLY once there's real data to read, and reports NONE before
    // that — proven with a real loopback TCP connection (the same
    // self-hosted-peer approach this file's own TCP/UDP tests use) and a
    // deliberately-delayed send from a worker thread, not a mock of
    // "readiness" that could pass by always saying yes.
    const linux = std.os.linux;
    const port: u16 = 19292;

    const listen_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const listen_fd: i32 = @intCast(@as(isize, @bitCast(listen_fd_raw)));
    try std.testing.expect(listen_fd >= 0);
    defer _ = linux.close(listen_fd);
    const reuse: c_int = 1;
    _ = linux.setsockopt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try std.testing.expect(@as(isize, @bitCast(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) == 0);
    try std.testing.expect(@as(isize, @bitCast(linux.listen(listen_fd, 1))) == 0);

    const Server = struct {
        fn acceptThenDelaySend(fd: i32) void {
            const conn_raw = linux.accept(fd, null, null);
            const conn: i32 = @intCast(@as(isize, @bitCast(conn_raw)));
            if (conn < 0) return;
            defer _ = linux.close(conn);
            sleepMs(150); // long enough that an immediate reactorWait below genuinely observes "not ready yet"
            _ = linux.write(conn, "now-ready", 9);
        }
    };
    const server_thread = try std.Thread.spawn(.{}, Server.acceptThenDelaySend, .{listen_fd});
    defer server_thread.join();

    const client = try tcpConnect(.{ 127, 0, 0, 1 }, port);
    defer tcpClose(client);

    const reactor = try reactorCreate();
    defer reactorClose(reactor);
    try reactorAdd(reactor, client, .{ .readable = true });

    // Immediately after connecting, the server hasn't sent anything yet
    // (it's still inside its own 150ms sleep) — a real "not ready" result.
    var events: [4]ReadyEvent = undefined;
    const n_immediate = try reactorWait(reactor, &events, 0); // 0 = poll, don't block
    try std.testing.expectEqual(@as(usize, 0), n_immediate);

    // Now block (a generous but bounded 2s timeout) until the server's
    // delayed write actually lands.
    const n_ready = try reactorWait(reactor, &events, 2000);
    try std.testing.expectEqual(@as(usize, 1), n_ready);
    try std.testing.expectEqual(client, events[0].fd);
    try std.testing.expect(events[0].readable);

    // The reactor's "ready" signal corresponds to real, actually-readable
    // data, not just a flag — prove it by reading it for real.
    var buf: [16]u8 = undefined;
    const got = try tcpRecv(client, &buf);
    try std.testing.expectEqualStrings("now-ready", buf[0..got]);

    try reactorRemove(reactor, client);
}

test "reactorWait with a zero timeout on a fd that never becomes ready returns promptly with zero events" {
    if (!caps.has_reactor) return error.SkipZigTest;
    if (!caps.has_raw_sockets) return error.SkipZigTest;
    // A real registered fd (not a dangling/invalid one) that genuinely
    // never has anything to read — a UDP socket with no peer ever
    // sending it anything — proves a 0ms poll returns immediately with
    // an honest "nothing ready" rather than blocking or erroring.
    const conn = try udpConnect(.{ 127, 0, 0, 1 }, 19293);
    defer udpClose(conn);
    const reactor = try reactorCreate();
    defer reactorClose(reactor);
    try reactorAdd(reactor, conn, .{ .readable = true });

    var events: [4]ReadyEvent = undefined;
    const start = nowMs();
    const n = try reactorWait(reactor, &events, 0);
    const elapsed = nowMs() - start;
    try std.testing.expectEqual(@as(usize, 0), n);
    try std.testing.expect(elapsed < 100); // "promptly" — not silently blocking despite the 0 timeout
}

test "tcpSetNonBlocking + Reactor together: a real never-blocks read path" {
    if (!caps.has_reactor) return error.SkipZigTest;
    if (!caps.has_raw_sockets) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // The actual point of both primitives existing together: a caller
    // that never blocks a thread on this connection at all — `tcpRecv`
    // returns `error.WouldBlock` immediately when there's genuinely
    // nothing to read yet (not a timeout, not a hang), `reactorWait`
    // tells it when to try again, and a second `tcpRecv` after that
    // succeeds for real. Same self-hosted-peer approach as this file's
    // other TCP tests.
    const linux = std.os.linux;
    const port: u16 = 19294;

    const listen_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const listen_fd: i32 = @intCast(@as(isize, @bitCast(listen_fd_raw)));
    try std.testing.expect(listen_fd >= 0);
    defer _ = linux.close(listen_fd);
    const reuse: c_int = 1;
    _ = linux.setsockopt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try std.testing.expect(@as(isize, @bitCast(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) == 0);
    try std.testing.expect(@as(isize, @bitCast(linux.listen(listen_fd, 1))) == 0);

    const Server = struct {
        fn acceptThenDelaySend(fd: i32) void {
            const conn_raw = linux.accept(fd, null, null);
            const conn: i32 = @intCast(@as(isize, @bitCast(conn_raw)));
            if (conn < 0) return;
            defer _ = linux.close(conn);
            sleepMs(150);
            _ = linux.write(conn, "delayed-payload", 15);
        }
    };
    const server_thread = try std.Thread.spawn(.{}, Server.acceptThenDelaySend, .{listen_fd});
    defer server_thread.join();

    const client = try tcpConnect(.{ 127, 0, 0, 1 }, port);
    defer tcpClose(client);
    try tcpSetNonBlocking(client, true);

    // Nothing sent yet — a blocking `tcpRecv` here would hang for
    // ~150ms; a non-blocking one must return WouldBlock right away.
    var buf: [32]u8 = undefined;
    const start = nowMs();
    try std.testing.expectError(error.WouldBlock, tcpRecv(client, &buf));
    try std.testing.expect(nowMs() - start < 50); // genuinely didn't block

    const reactor = try reactorCreate();
    defer reactorClose(reactor);
    try reactorAdd(reactor, client, .{ .readable = true });
    var events: [4]ReadyEvent = undefined;
    const n_ready = try reactorWait(reactor, &events, 2000);
    try std.testing.expectEqual(@as(usize, 1), n_ready);

    const got = try tcpRecv(client, &buf);
    try std.testing.expectEqualStrings("delayed-payload", buf[0..got]);
}

test "tcpSend reports a real partial-write count instead of erroring, when a non-blocking send can't finish" {
    if (!caps.has_raw_sockets) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // The regression test for the real bug an adversarial review of
    // this session's own async HTTP code caught: an earlier `tcpSend`
    // returned `!void`, mapping a partial-then-would-block write
    // straight to a bare `error.WouldBlock` with no way to know how
    // many bytes, if any, had already reached the kernel — silently
    // discarding that count would make a caller retry the FULL buffer
    // and resend already-sent bytes, corrupting the stream. This test
    // shrinks the client's own send buffer (`SO_SNDBUF`) so a large
    // write reliably can't fully complete without needing a truly huge
    // buffer, then sends into a connection whose peer never reads at
    // all — forcing a genuine, reproducible partial (or zero) write.
    // Note what this test's own control flow already proves before any
    // assertion runs: under the OLD (bare `!void`) contract, this same
    // scenario would have made `try tcpSend(...)` itself propagate
    // `error.WouldBlock` and fail the test right there, never reaching
    // the "written < data.len" check below at all.
    const linux = std.os.linux;
    const port: u16 = 19298;

    const listen_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const listen_fd: i32 = @intCast(@as(isize, @bitCast(listen_fd_raw)));
    try std.testing.expect(listen_fd >= 0);
    defer _ = linux.close(listen_fd);
    const reuse: c_int = 1;
    _ = linux.setsockopt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try std.testing.expect(@as(isize, @bitCast(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) == 0);
    try std.testing.expect(@as(isize, @bitCast(linux.listen(listen_fd, 1))) == 0);

    // The server accepts and then genuinely never reads — the whole
    // point is to let the client's send buffer actually fill up.
    const Server = struct {
        fn acceptAndHold(fd: i32, done: *std.atomic.Value(bool)) void {
            const conn_raw = linux.accept(fd, null, null);
            const conn: i32 = @intCast(@as(isize, @bitCast(conn_raw)));
            if (conn < 0) return;
            while (!done.load(.acquire)) sleepMs(20);
            _ = linux.close(conn);
        }
    };
    var done = std.atomic.Value(bool).init(false);
    const server_thread = try std.Thread.spawn(.{}, Server.acceptAndHold, .{ listen_fd, &done });
    defer {
        done.store(true, .release);
        server_thread.join();
    }

    const client = try tcpConnect(.{ 127, 0, 0, 1 }, port);
    defer tcpClose(client);
    try tcpSetNonBlocking(client, true);

    // Shrink the send buffer so a multi-megabyte write can't possibly
    // all fit — the kernel is free to round this up, but never down
    // past what we asked, so a big-enough write still can't finish.
    const small_sndbuf: c_int = 4096;
    _ = linux.setsockopt(client, linux.SOL.SOCKET, linux.SO.SNDBUF, @ptrCast(&small_sndbuf), @sizeOf(c_int));

    const big_buf = try std.testing.allocator.alloc(u8, 8 * 1024 * 1024);
    defer std.testing.allocator.free(big_buf);
    @memset(big_buf, 'x');

    const written = try tcpSend(client, big_buf); // must NOT error — see the test's own doc comment above
    try std.testing.expect(written < big_buf.len);
}

test "tcpConnectNonBlocking + writable-wait + tcpConnectCheck: the full dance succeeds against a real listener" {
    if (!caps.has_raw_sockets or !caps.has_reactor) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const port: u16 = 19301;

    const listen_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const listen_fd: i32 = @intCast(@as(isize, @bitCast(listen_fd_raw)));
    try std.testing.expect(listen_fd >= 0);
    defer _ = linux.close(listen_fd);
    const reuse: c_int = 1;
    _ = linux.setsockopt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try std.testing.expect(@as(isize, @bitCast(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) == 0);
    try std.testing.expect(@as(isize, @bitCast(linux.listen(listen_fd, 1))) == 0);

    const conn = try tcpConnectNonBlocking(.{ 127, 0, 0, 1 }, port);
    defer tcpClose(conn);

    // Wait for WRITABLE via the same Reactor a real caller would use —
    // never a blocking connect anywhere in this test.
    const reactor = try reactorCreate();
    defer reactorClose(reactor);
    try reactorAdd(reactor, conn, .{ .writable = true });
    var events: [4]ReadyEvent = undefined;
    const n = try reactorWait(reactor, &events, 2000);
    try std.testing.expect(n >= 1);
    try std.testing.expectEqual(conn, events[0].fd);

    // The second half: SO_ERROR must be 0 for a genuinely accepted
    // connection.
    try tcpConnectCheck(conn);

    // And the connection must actually WORK — prove it end to end with
    // a real byte through the accepted socket, not just a clean verdict.
    const accepted_raw = linux.accept(listen_fd, null, null);
    const accepted: i32 = @intCast(@as(isize, @bitCast(accepted_raw)));
    try std.testing.expect(accepted >= 0);
    defer _ = linux.close(accepted);
    const sent = try tcpSend(conn, "hi");
    try std.testing.expectEqual(@as(usize, 2), sent);
    var buf: [2]u8 = undefined;
    try std.testing.expect(@as(isize, @bitCast(linux.read(accepted, &buf, 2))) == 2);
    try std.testing.expectEqualStrings("hi", &buf);
}

test "tcpConnectCheck reports a real failure for a refused connection — writable alone is not success" {
    if (!caps.has_raw_sockets or !caps.has_reactor) return error.SkipZigTest;
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // The classic non-blocking-connect bug this function exists to
    // prevent: connect to a port nothing is listening on. The kernel
    // still reports the socket writable once the connect FINISHES
    // (refused counts as finished!) — only `SO_ERROR` distinguishes
    // "finished: connected" from "finished: refused." Port 19302 is
    // never bound by anything in this test suite.
    const conn = try tcpConnectNonBlocking(.{ 127, 0, 0, 1 }, 19302);
    defer tcpClose(conn);

    const reactor = try reactorCreate();
    defer reactorClose(reactor);
    // A refused connect may surface as writable OR as err_or_hup
    // (EPOLLERR) depending on timing — register for writable; epoll
    // always reports error conditions regardless of the requested
    // interest mask, so the wait below wakes either way.
    try reactorAdd(reactor, conn, .{ .writable = true });
    var events: [4]ReadyEvent = undefined;
    const n = try reactorWait(reactor, &events, 2000);
    try std.testing.expect(n >= 1);

    // The whole point: the socket became "ready," but the verdict is a
    // real failure. A version of tcpConnectCheck that skipped the
    // SO_ERROR read would pass here — this expectError is what catches
    // that regression.
    try std.testing.expectError(error.ConnectFailed, tcpConnectCheck(conn));
}

test "logLine is callable without crashing (best-effort: no return value to assert on)" {
    // formatLogLine in shared.zig is where the actual formatting gets a
    // real assertion; this just proves the per-platform write path
    // (stderr, a host import, or Windows's documented no-op) doesn't
    // panic or hang for any of the levels a real caller would use.
    //
    // The real write(2) to fd 2 still happens (silenceRealStderr only
    // retargets where fd 2 points, never fakes the call) — but with it
    // pointed at /dev/null instead of the terminal, `zig build test`'s
    // own test runner doesn't see this passing test's stdout+stderr as
    // non-empty. Without this, zig 0.16's build runner unconditionally
    // dumps the captured text back out AND prints a stale, unrelated
    // "failed command: ..." line for the step — a real toolchain quirk
    // (result_stderr.len > 0 triggers error-message printing regardless
    // of pass/fail, and result_failed_command is set before every spawn
    // and only ever cleared on the fuzz path) that reads exactly like a
    // failure even though the test passed and the build exits 0.
    silenceRealStderr(struct {
        fn run() void {
            logLine(.debug, "platform-test", "hello from a debug line");
            logLine(.info, "platform-test", "hello from an info line");
            logLine(.warn, "platform-test", "hello from a warn line");
            logLine(.err, "platform-test", "hello from an error line");
        }
    }.run);
}

/// Runs `run` with the process's real fd 2 pointed at /dev/null instead
/// of wherever it normally goes, restoring it afterward — so a test that
/// wants to prove a real write(2)-to-stderr path doesn't crash can do so
/// without the bytes reaching the terminal (see the test above for why
/// that matters for `zig build test`'s own output). Linux-only: falls
/// back to running unredirected everywhere else, since every other
/// native target this repo tests on natively is Linux.
fn silenceRealStderr(run: fn () void) void {
    if (builtin.os.tag != .linux) {
        run();
        return;
    }
    const linux = std.os.linux;
    const devnull_raw = linux.open("/dev/null", linux.O{ .ACCMODE = .WRONLY }, 0);
    const devnull_fd: isize = @bitCast(devnull_raw);
    if (devnull_fd < 0) {
        run(); // best-effort: couldn't open /dev/null, fall back to the real fd
        return;
    }
    const saved_raw = linux.dup(2);
    const saved_fd: isize = @bitCast(saved_raw);
    if (saved_fd < 0) {
        _ = linux.close(@intCast(devnull_fd));
        run();
        return;
    }
    _ = linux.dup2(@intCast(devnull_fd), 2);
    run();
    _ = linux.dup2(@intCast(saved_fd), 2);
    _ = linux.close(@intCast(saved_fd));
    _ = linux.close(@intCast(devnull_fd));
}

test "randomBytes actually produces different output across calls, not a zeroed/constant stub" {
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    randomBytes(&a);
    randomBytes(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    // Also rule out the degenerate "always all-zero" stub directly, since
    // two independently-zeroed buffers would otherwise slip past the
    // inequality check above.
    const zero = [_]u8{0} ** 16;
    try std.testing.expect(!std.mem.eql(u8, &a, &zero));
}

test "shared library naming follows the platform convention" {
    const name = sharedLibFileName("ledger_core");
    switch (current) {
        .windows => try std.testing.expectEqualStrings("ledger_core.dll", name),
        .apple => try std.testing.expectEqualStrings("libledger_core.dylib", name),
        .wasm => try std.testing.expectEqualStrings("ledger_core.wasm", name),
        else => try std.testing.expectEqualStrings("libledger_core.so", name),
    }
}
