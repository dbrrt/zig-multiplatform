//! `zmp bench` — Phase 6's "not projected, measured": real numbers for
//! the runtime primitives every ZMP app sits on, measured on the machine
//! that runs them, printed plainly. This is a measurement harness, not a
//! test: nothing here asserts a threshold (a number that fails CI on a
//! slow laptop is noise, not protection) — regressions are caught by
//! comparing runs, humans reading numbers, not exit codes.
//!
//! What's measured and why exactly these:
//!   1. HandleTable create/get/release — the cost every single C ABI
//!      call pays to resolve a handle to an object.
//!   2. HandleTable per-object lock under REAL contention (N threads
//!      hammering one handle) — the §4.3 "externally synchronized by
//!      default" contract's actual price, on the same spin-lock path
//!      the conformance test proves correct.
//!   3. EventLoop post+drain — the queue every async completion in the
//!      framework flows through (settle(), ReactorPump posts).
//!   4. http.get round-trips over real loopback TCP — the full
//!      blocking-client stack (connect/send/recv/parse) per request.
//!   5. http.getAsync round-trips through the real epoll ReactorPump —
//!      the full async pipeline (non-blocking connect dance, send,
//!      readiness-driven read, Future resolution) per request.
//!
//! Timing uses std.time.nanoTimestamp (wall clock, ns resolution) —
//! zmp.platform.nowMs is deliberately NOT used: millisecond resolution
//! is useless for sub-microsecond primitives. Build with -Doptimize
//! (the `bench` build step defaults to ReleaseFast) — benchmarking a
//! Debug build measures the safety checks, not the framework.

const std = @import("std");
const zmp = @import("zmp");
const zmp_std = @import("zmp_std");
const builtin = @import("builtin");

/// Monotonic nanoseconds via a raw `clock_gettime(CLOCK_MONOTONIC)`
/// syscall — `std.time.nanoTimestamp`/`Timer` moved behind the `std.Io`
/// runtime abstraction in this Zig release (the same migration the
/// platform layer's doc comments describe for file I/O), and
/// `zmp.platform.nowMs` is millisecond-resolution, useless for
/// sub-microsecond primitives. Raw syscall keeps this dependency-free;
/// it's also why the whole benchmark is Linux-only today (see `main`).
fn nowNs() i128 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn printRate(name: []const u8, ops: u64, elapsed_ns: i128) void {
    const elapsed_f: f64 = @floatFromInt(@max(elapsed_ns, 1));
    const ops_f: f64 = @floatFromInt(ops);
    const ns_per_op = elapsed_f / ops_f;
    const ops_per_s: u64 = @intFromFloat(ops_f * @as(f64, std.time.ns_per_s) / elapsed_f);
    std.debug.print("  {s:<44} {d:>10} ops  {d:>10.1} ns/op  {d:>12} ops/s\n", .{ name, ops, ns_per_op, ops_per_s });
}

const Widget = struct { value: u64 };

fn benchHandleTable(alloc: std.mem.Allocator) !void {
    std.debug.print("\n== HandleTable (runtime/core/handle.zig) ==\n", .{});

    var table = zmp.HandleTable(Widget).init(alloc);
    defer table.deinit();

    // create+release round trips: exercises the free-list reuse path
    // (after the first iteration every create pops the slot the release
    // just pushed), which is the steady-state shape of a real app
    // creating and dropping objects — not the append-only growth path.
    {
        const ops: u64 = 1_000_000;
        const start = nowNs();
        var i: u64 = 0;
        while (i < ops) : (i += 1) {
            const h = try table.create(.{ .value = i });
            table.release(h);
        }
        printRate("create+release (free-list steady state)", ops, nowNs() - start);
    }

    // get: the hot path of literally every exported method call.
    // Guarded against the optimizer two ways, because a first version
    // of this exact loop got fully hoisted (LLVM proved `get(h)` pure
    // for a loop-invariant handle and reported an absurd 0.2ns/op —
    // caught by reading the number, the exact reason this harness
    // exists): the handle cycles through 16 live slots so the resolve
    // is never loop-invariant, and every resolved pointer is fed to
    // doNotOptimizeAway INSIDE the loop, not just a sum afterward.
    {
        var hs: [16]zmp.Handle = undefined;
        for (&hs, 0..) |*h, i| h.* = try table.create(.{ .value = i });
        defer for (hs) |h| table.release(h);
        const ops: u64 = 10_000_000;
        const start = nowNs();
        var i: u64 = 0;
        while (i < ops) : (i += 1) {
            const w = table.get(hs[i & 15]) orelse unreachable;
            std.mem.doNotOptimizeAway(w);
        }
        printRate("get (generation-checked resolve)", ops, nowNs() - start);
    }

    // Contended lock/unlock: N real threads, one handle — the exact
    // shape the C ABI conformance test proves correct (8 threads x
    // 2000 ops); here it's measured instead. The spin-lock's known
    // inefficiency under heavy contention (see the Slot.mutex doc
    // comment — no futex wait in this Zig release) is precisely what
    // this number makes visible.
    {
        const h = try table.create(.{ .value = 0 });
        defer table.release(h);
        const threads = 8;
        const ops_per_thread: u64 = 100_000;
        const Worker = struct {
            fn run(t: *zmp.HandleTable(Widget), handle: zmp.Handle, n: u64) void {
                var i: u64 = 0;
                while (i < n) : (i += 1) {
                    t.lock(handle);
                    const w = t.get(handle) orelse unreachable;
                    w.value +%= 1;
                    t.unlock(handle);
                }
            }
        };
        const start = nowNs();
        var handles: [threads]std.Thread = undefined;
        for (&handles) |*th| th.* = try std.Thread.spawn(.{}, Worker.run, .{ &table, h, ops_per_thread });
        for (handles) |th| th.join();
        const elapsed = nowNs() - start;
        const total_ops = threads * ops_per_thread;
        // Sanity: the lock actually held (this is a benchmark, but a
        // benchmark of a broken lock would be measuring garbage).
        const w = table.get(h) orelse unreachable;
        if (w.value != total_ops) {
            std.debug.print("  !! lost updates: {d} != {d} — numbers below are invalid\n", .{ w.value, total_ops });
        }
        printRate("lock+mutate+unlock, 8 threads / 1 handle", total_ops, elapsed);
    }
}

fn benchEventLoop(alloc: std.mem.Allocator) !void {
    std.debug.print("\n== EventLoop (runtime/core/event_loop.zig) ==\n", .{});
    var loop = zmp.EventLoop.init(alloc);
    defer loop.deinit();

    const Counter = struct {
        var count: u64 = 0;
        fn bump(ctx: ?*anyopaque) void {
            _ = ctx;
            count += 1;
        }
    };

    // post+drain in batches: the realistic shape (a reactor posts a few
    // completions, the app thread drains them) rather than one giant
    // million-entry queue nothing real ever builds up.
    const batches: u64 = 10_000;
    const per_batch: u64 = 100;
    const start = nowNs();
    var b: u64 = 0;
    while (b < batches) : (b += 1) {
        var i: u64 = 0;
        while (i < per_batch) : (i += 1) try loop.post(null, Counter.bump);
        loop.run();
    }
    const elapsed = nowNs() - start;
    if (Counter.count != batches * per_batch) {
        std.debug.print("  !! dropped tasks: {d} != {d}\n", .{ Counter.count, batches * per_batch });
    }
    printRate("post+drain (batches of 100)", batches * per_batch, elapsed);
}

/// One accept-loop server thread answering every request with a fixed
/// Content-Length response and closing — the peer both http benchmarks
/// talk to. Real loopback TCP, same self-hosted-peer approach as the
/// test suite.
const BenchServer = struct {
    listen_fd: i32,
    thread: std.Thread,
    stop_flag: std.atomic.Value(bool),

    fn acceptLoop(listen_fd: i32, stop_flag: *std.atomic.Value(bool)) void {
        const linux = std.os.linux;
        while (true) {
            const conn_raw = linux.accept(listen_fd, null, null);
            // Check the flag AFTER accept returns, not before it blocks:
            // the shutdown path wakes this thread by CONNECTING to it
            // (see stopServer) — closing the listen fd does NOT wake a
            // thread already blocked in accept(2) on Linux, a real hang
            // this benchmark hit for real (the whole process sat in this
            // join until an external timeout killed it) before the
            // wake-by-connect was added.
            if (stop_flag.load(.acquire)) {
                const conn: i32 = @intCast(@as(isize, @bitCast(conn_raw)));
                if (conn >= 0) _ = linux.close(conn);
                return;
            }
            const conn: i32 = @intCast(@as(isize, @bitCast(conn_raw)));
            if (conn < 0) return;
            var req: [1024]u8 = undefined;
            _ = linux.read(conn, &req, req.len);
            const response = "HTTP/1.1 200 OK\r\nContent-Length: 13\r\n\r\nbench-payload";
            _ = linux.write(conn, response.ptr, response.len);
            _ = linux.close(conn);
        }
    }
};

fn startServer(port: u16, stop_flag: *std.atomic.Value(bool)) !struct { fd: i32, thread: std.Thread } {
    const linux = std.os.linux;
    const fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const fd: i32 = @intCast(@as(isize, @bitCast(fd_raw)));
    if (fd < 0) return error.SocketFailed;
    const reuse: c_int = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    if (@as(isize, @bitCast(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) != 0) return error.BindFailed;
    if (@as(isize, @bitCast(linux.listen(fd, 64))) != 0) return error.ListenFailed;
    const thread = try std.Thread.spawn(.{}, BenchServer.acceptLoop, .{ fd, stop_flag });
    return .{ .fd = fd, .thread = thread };
}

/// The only reliable way to stop a thread blocked in accept(2): set the
/// flag, then make one throwaway connection so accept RETURNS and the
/// loop can see the flag. See acceptLoop's own comment for the hang the
/// close-the-listener-only version actually caused.
fn stopServer(port: u16, fd: i32, thread: std.Thread, stop_flag: *std.atomic.Value(bool)) void {
    stop_flag.store(true, .release);
    if (zmp.platform.tcpConnect(.{ 127, 0, 0, 1 }, port)) |wake| {
        zmp.platform.tcpClose(wake);
    } else |_| {}
    thread.join();
    _ = std.os.linux.close(fd);
}

fn benchHttpGet(alloc: std.mem.Allocator) !void {
    std.debug.print("\n== zmp_std.http.get (blocking, real loopback TCP) ==\n", .{});
    const port: u16 = 19310;
    var stop_flag = std.atomic.Value(bool).init(false);
    const server = try startServer(port, &stop_flag);
    defer stopServer(port, server.fd, server.thread, &stop_flag);

    const ops: u64 = 2_000;
    const start = nowNs();
    var i: u64 = 0;
    while (i < ops) : (i += 1) {
        const resp = try zmp_std.http.get(alloc, .{ 127, 0, 0, 1 }, port, "bench.invalid", "/");
        defer resp.deinit(alloc);
        if (resp.status != 200) return error.BadResponse;
    }
    printRate("full GET round trip (connect..parse)", ops, nowNs() - start);
}

fn benchHttpGetAsync(alloc: std.mem.Allocator) !void {
    std.debug.print("\n== zmp_std.http.getAsync (epoll ReactorPump pipeline) ==\n", .{});
    if (!zmp.platform.caps.has_reactor) {
        std.debug.print("  (skipped: no reactor on this platform)\n", .{});
        return;
    }
    const port: u16 = 19311;
    var stop_flag = std.atomic.Value(bool).init(false);
    const server = try startServer(port, &stop_flag);
    defer stopServer(port, server.fd, server.thread, &stop_flag);

    var loop = zmp.EventLoop.init(alloc);
    defer loop.deinit();
    var pump = try zmp.ReactorPump.init(alloc, &loop);
    defer pump.deinit();
    try pump.start();

    // Sequential round trips (one in flight at a time): measures the
    // full pipeline latency — connect dance, send, readiness wake-up
    // through the pump thread, EventLoop drain, parse, Future resolve —
    // not peak concurrent throughput (that's a different benchmark, and
    // a caller-visible one would need a connection pool this module
    // deliberately doesn't have).
    const ops: u64 = 1_000;
    const start = nowNs();
    var i: u64 = 0;
    while (i < ops) : (i += 1) {
        const future = try zmp_std.http.getAsync(alloc, &pump, .{ 127, 0, 0, 1 }, port, "bench.invalid", "/");
        while (future.result == null) loop.run();
        const resp = try future.result.?;
        resp.deinit(alloc);
        future.deinit();
        alloc.destroy(future);
    }
    printRate("full async GET round trip (Future resolved)", ops, nowNs() - start);
}

pub fn main() !void {
    if (builtin.target.os.tag != .linux) {
        std.debug.print("zmp bench requires Linux today (raw clock_gettime + loopback servers).\n", .{});
        return;
    }
    // smp_allocator: the thread-safe general-purpose allocator meant for
    // release builds in this Zig version (GeneralPurposeAllocator was
    // renamed DebugAllocator, which says exactly what benchmarking with
    // it would measure).
    const alloc = std.heap.smp_allocator;

    std.debug.print("zmp bench — {s}-{s}, {s} build\n", .{
        @tagName(builtin.target.cpu.arch),
        @tagName(builtin.target.os.tag),
        @tagName(builtin.mode),
    });

    try benchHandleTable(alloc);
    try benchEventLoop(alloc);
    if (zmp.platform.caps.has_raw_sockets and builtin.target.os.tag == .linux) {
        try benchHttpGet(alloc);
        try benchHttpGetAsync(alloc);
    } else {
        std.debug.print("\n(http benchmarks skipped: raw sockets unavailable on this platform)\n", .{});
    }
}
