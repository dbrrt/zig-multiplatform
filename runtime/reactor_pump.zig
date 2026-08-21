//! Bridges `zmp.platform.Reactor` (real per-platform readiness polling)
//! into `zmp.EventLoop` (the platform-independent work queue) — the
//! actual "the event loop dispatches from real I/O readiness" step
//! `core/event_loop.zig`'s own doc comment names as still Phase 2/3.
//! Lives here, not in `core/` (which must stay platform-independent and
//! can never import `platform/*`) and not inside a single
//! `runtime/platform/<os>.zig` file (this is generic glue built ON TOP
//! of the platform dispatcher's uniform `Reactor` interface, not a
//! per-OS raw implementation) — real cross-platform application code
//! belongs at this level, between the two, same as `zmp.exported`
//! itself already does.
//!
//! Runs one background OS thread that loops calling `reactorWait`. On
//! each ready fd, it POSTS a task to the `EventLoop` — it never calls
//! the registered callback directly from the pump thread — so
//! completion always happens through the same queue-drain point every
//! other posted task in this codebase already does (`settle()`'s
//! completion task, the `HandleGuardBox`-locked async path in
//! examples/ledger). A caller's own `loop.run()` is still what actually
//! executes it, keeping "the app controls when queued work runs" true
//! for reactor-driven work too, not just `post`ed-by-hand work.
//!
//! Deliberately NOT a real async `zmp.http`/`Future`-returning operation
//! built on top yet — this proves "a real fd's readiness reaches the
//! event loop through a real background thread", which a real async I/O
//! API needs underneath it, but is a separate, larger claim this file
//! doesn't make.

const std = @import("std");
const platform = @import("platform/platform.zig");
const EventLoop = @import("core/event_loop.zig").EventLoop;
const testing = std.testing;

pub const ReactorPump = struct {
    reactor: platform.Reactor,
    loop: *EventLoop,
    alloc: std.mem.Allocator,
    running: std.atomic.Value(bool),
    thread: ?std.Thread = null,
    mutex: std.atomic.Mutex = .unlocked,
    entries: std.AutoHashMapUnmanaged(i32, Entry) = .empty,
    /// Set (under `mutex`) by `deinit`, checked (under the same mutex)
    /// by every registration — the close half of the quiescing protocol
    /// `deinit`'s doc comment describes. Once true, `registerRead`/
    /// `registerWrite` fail with `error.PumpClosed` instead of touching
    /// `entries` (already deinitialized) or the reactor fd (already
    /// closed) — turning what used to be a use-after-free/closed-fd race
    /// into a clean, named error a callback can route to its own
    /// teardown path.
    closed: bool = false,

    const Entry = struct {
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque) void,
        on_cancel: ?*const fn (ctx: ?*anyopaque) void,
    };

    pub fn init(alloc: std.mem.Allocator, loop: *EventLoop) !ReactorPump {
        return .{
            .reactor = try platform.reactorCreate(),
            .loop = loop,
            .alloc = alloc,
            .running = std.atomic.Value(bool).init(false),
        };
    }

    /// The close/quiesce protocol, in the order the code below actually
    /// performs it: (1) `stop()` joins the pump's own background thread
    /// — after this, nothing new gets captured from the reactor; (2)
    /// under `mutex`, set `closed`, fire `on_cancel` for every row
    /// still pending, and tear down `entries` — serialized against any
    /// concurrent registration, which takes the same mutex and checks
    /// `closed` first; (3) only after the lock is released,
    /// `reactorClose` — safe because a registration that lost the lock
    /// race sees `closed` and never touches the reactor fd, and one that
    /// won it was already cancelled inside step 2. What used to be
    /// disclosed here as an unfixed use-after-free/closed-fd race (a
    /// callback re-registering concurrently with teardown, exactly what
    /// `zmp_std.http.getAsync`'s re-arm does) is now a clean
    /// `error.PumpClosed` the callback routes to its own error path.
    ///
    /// What genuinely remains the caller's responsibility — narrower
    /// than before, and stated plainly: (a) the `ReactorPump` struct's
    /// own MEMORY must stay alive until no callback can possibly call
    /// into it anymore (the protocol above serializes access, it cannot
    /// resurrect a freed struct — keep the struct in scope until the
    /// loop is drained); (b) a callback already POSTED to the
    /// `EventLoop` but not yet run is NOT cancelled here (see the
    /// boundary note below) — but it is no longer leaked either: when
    /// the loop eventually drains it, any re-registration it attempts
    /// gets `error.PumpClosed` and its own error path (e.g. `getAsync`'s
    /// `finish`) cleans up. Drain the loop after `deinit` if orphaned
    /// posts must resolve rather than sit queued.
    ///
    /// A second, related gap this one now closes: any `entries` row
    /// still pending at `deinit` time used to be simply dropped — its
    /// `ctx` never freed, and (for `zmp_std.http.getAsync` specifically)
    /// the caller's `Future` never resolved, hanging forever. Since
    /// `ReactorPump` only ever sees `ctx` as `?*anyopaque`, it has no way
    /// to free or even identify what a pending registration's context
    /// actually owns on its own — so `registerRead` now takes an
    /// optional per-registration `on_cancel` callback, and `deinit` calls
    /// it (with the same `ctx`, never the fired `callback`) for every
    /// row still pending, exactly the "this will never fire, clean
    /// yourself up" signal a caller like `getAsync` needs. A caller that
    /// passes `null` still gets the old, silent-drop behavior for that
    /// registration — this is opt-in, not a new obligation on every
    /// existing caller.
    ///
    /// `on_cancel`'s coverage boundary, stated precisely: it covers rows
    /// still IN `entries` — a callback `pumpLoop` has already captured
    /// and POSTED to the `EventLoop` but which hasn't run yet has left
    /// `entries`, so `deinit` cannot see it to cancel it; its `ctx` is
    /// owned by a queue entry only draining the loop can reach (and,
    /// with `closed` now set, draining is enough — see point (b) above).
    /// Found for real, not by inspection: an http test that slept
    /// without ever driving `loop.run()` between `getAsync` and
    /// `pump.deinit()` orphaned the connect-phase callback exactly this
    /// way — no `on_cancel`, no send, a server thread blocked forever in
    /// `read(2)` on a request that never came.
    pub fn deinit(self: *ReactorPump) void {
        self.stop();
        // Move the pending map OUT under the lock, then invoke the
        // `on_cancel`s unlocked — a cancel handler is arbitrary caller
        // code (it resolves Futures, which can run `onComplete` waiters)
        // and this mutex is a non-reentrant spinlock: invoking it while
        // holding the lock would deadlock the moment any cancel path
        // called back into this pump. Moving rather than iterating in
        // place keeps step 2's guarantee intact: from any concurrent
        // registration's perspective, `closed` and "the pending rows are
        // gone" become true in the same critical section.
        self.lock();
        self.closed = true;
        var pending = self.entries;
        self.entries = .empty;
        self.mutex.unlock();
        var it = pending.valueIterator();
        while (it.next()) |entry| {
            if (entry.on_cancel) |on_cancel| on_cancel(entry.ctx);
        }
        pending.deinit(self.alloc);
        platform.reactorClose(self.reactor);
    }

    pub fn start(self: *ReactorPump) !void {
        self.running.store(true, .release);
        self.thread = try std.Thread.spawn(.{}, pumpLoop, .{self});
    }

    /// Safe to call even if `start` was never called, or `stop` already
    /// was — `deinit` always calls this, and a caller that already
    /// stopped explicitly shouldn't have to track that to call `deinit`
    /// safely too.
    pub fn stop(self: *ReactorPump) void {
        self.running.store(false, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn lock(self: *ReactorPump) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    /// Registers `fd` for readability; once ready, `callback(ctx)` is
    /// posted to the `EventLoop` exactly once, then `fd` is
    /// automatically dropped from the reactor's watch set — a caller
    /// wanting to keep watching the same fd (a long-lived connection
    /// expecting more than one read) re-registers from inside its own
    /// callback, the same "level-triggered, one-shot per readiness"
    /// contract a caller of raw `epoll` already has to handle itself.
    /// See `registerInterest` below for the concurrency guarantees this
    /// (and `registerWrite`) actually rely on.
    pub fn registerRead(
        self: *ReactorPump,
        fd: i32,
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque) void,
        on_cancel: ?*const fn (ctx: ?*anyopaque) void,
    ) !void {
        return self.registerInterest(fd, ctx, callback, on_cancel, .{ .readable = true });
    }

    /// The writable-readiness counterpart to `registerRead` — same
    /// one-shot-per-readiness contract (re-register from inside the
    /// callback to keep watching), same `on_cancel`-on-teardown
    /// guarantee, same concurrency guarantees (see `registerInterest`).
    /// What `zmp_std.http.getAsync` registers for while a non-blocking
    /// request send hasn't fully drained yet: `tcpSend` returning fewer
    /// bytes than given (no error) means "the kernel's send buffer is
    /// full right now," and writable-readiness is exactly the signal
    /// that stops being true.
    pub fn registerWrite(
        self: *ReactorPump,
        fd: i32,
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque) void,
        on_cancel: ?*const fn (ctx: ?*anyopaque) void,
    ) !void {
        return self.registerInterest(fd, ctx, callback, on_cancel, .{ .writable = true });
    }

    /// The shared body behind both `registerRead` and `registerWrite` —
    /// everything below applies to both.
    ///
    /// The whole body runs under `self.mutex` — not just the
    /// `entries.put` — for a real reason, found by an adversarial review
    /// of this exact file, not by inspection: an earlier version called
    /// `platform.reactorAdd` (arming `fd` in the real epoll set) BEFORE
    /// taking the lock, leaving a window where `pumpLoop` could wake for
    /// an already-readable `fd` (e.g. a socket with data buffered from
    /// before this call), find no `entries` row yet (this call hadn't
    /// reached `entries.put`), and — believing that a real, honest "not
    /// registered" case — `reactorRemove` the fd and silently drop the
    /// event. The caller's `entries.put` would then land moments later,
    /// recording the fd as watched even though it had just been
    /// deregistered from the actual reactor: no future readiness event
    /// for that fd would ever arrive again, hanging whatever was
    /// waiting on it (a `zmp_std.http.getAsync` `Future`, e.g.) forever
    /// with no error. Holding the lock across both calls closes the
    /// window: `pumpLoop`'s own capture-and-post section (below) takes
    /// the same lock, so it can never observe "armed in epoll, no
    /// `entries` row" as a real state — either this call hasn't reached
    /// `reactorAdd` yet (pumpLoop can't have woken for it) or it's
    /// already fully registered (both the epoll arm and the bookkeeping
    /// row exist together, atomically, from `pumpLoop`'s perspective).
    ///
    /// Also rolls the `reactorAdd` back on an `entries.put` failure
    /// (allocator OOM growing the hashmap, the one way `put` can fail)
    /// — without this, a failed registration would leave `fd` armed
    /// in the live reactor forever with no bookkeeping row to ever
    /// deregister it, a real leaked kernel-level registration the
    /// caller has no way to know exists from an error return alone.
    ///
    /// `on_cancel`, if non-null, is called with `ctx` (never `callback`)
    /// if this registration is still pending when `deinit` runs instead
    /// of ever firing for real — see `deinit`'s doc comment for why this
    /// exists. Pass `null` for a registration with nothing to clean up.
    fn registerInterest(
        self: *ReactorPump,
        fd: i32,
        ctx: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque) void,
        on_cancel: ?*const fn (ctx: ?*anyopaque) void,
        interest: platform.ReactorInterest,
    ) !void {
        self.lock();
        defer self.mutex.unlock();
        // The registration half of the close protocol (see `deinit`):
        // once `closed` is set — under this same lock — no registration
        // may touch the reactor fd (already or about to be closed) or
        // `entries` (already moved out). A named error, not a silent
        // no-op: the caller's error path is what cleans up its own
        // context, exactly like any other registration failure.
        if (self.closed) return error.PumpClosed;
        try platform.reactorAdd(self.reactor, fd, interest);
        self.entries.put(self.alloc, fd, .{ .ctx = ctx, .callback = callback, .on_cancel = on_cancel }) catch |err| {
            platform.reactorRemove(self.reactor, fd) catch {};
            return err;
        };
    }

    /// Returns `true` only if `fd` was genuinely deregistered before it
    /// could fire — `false` means either it was never registered, or
    /// (the case worth being explicit about) `pumpLoop` had *already*
    /// captured it and posted its callback to the `EventLoop` by the
    /// time this call took the lock. `false` is not "safe to ignore":
    /// a caller that unconditionally frees `ctx` on any `unregisterRead`
    /// return, believing it always means "cancelled," can free memory
    /// the posted callback is about to run against — this return value
    /// exists so a caller can tell the two cases apart instead of
    /// guessing. `pumpLoop`'s capture-and-post now happens under the
    /// same lock this function takes (see its own comment), so a `true`
    /// here is a real guarantee, not just an optimistic one.
    pub fn unregisterRead(self: *ReactorPump, fd: i32) bool {
        self.lock();
        defer self.mutex.unlock();
        platform.reactorRemove(self.reactor, fd) catch {};
        return self.entries.remove(fd);
    }

    fn pumpLoop(self: *ReactorPump) void {
        var events: [16]platform.ReadyEvent = undefined;
        while (self.running.load(.acquire)) {
            // A short, bounded timeout — not `-1`/forever — so this
            // thread actually notices `running` going false and stops,
            // instead of blocking in the kernel until the next fd event
            // no matter how long that takes.
            const n = platform.reactorWait(self.reactor, &events, 100) catch continue;
            for (events[0..n]) |ev| {
                // Capture, deregister, AND post all under the SAME lock
                // `registerRead`/`unregisterRead` take — not just
                // capture-and-remove — for two reasons, both found by
                // adversarial review of an earlier version that only
                // locked the `entries` access: (1) it's the other half
                // of `registerRead`'s own atomicity fix above (pumpLoop
                // must never observe/act on a fd between `reactorAdd`
                // and `entries.put`); (2) it closes `unregisterRead`'s
                // race window too — without the post happening under the
                // lock, `unregisterRead` could return `true` (having
                // raced `entries.remove` a moment ahead of `pumpLoop`'s
                // own) while `pumpLoop` had, in fact, already decided to
                // post moments before, so the caller's `true` would be a
                // lie and it would free memory a still-pending post was
                // about to run against. Locking the whole capture+post
                // sequence means `entries.remove` (here or in
                // `unregisterRead`) and "will this fd's callback run" are
                // decided by the exact same atomic step.
                self.lock();
                const entry = self.entries.get(ev.fd);
                _ = self.entries.remove(ev.fd);
                if (entry) |e| {
                    self.loop.post(e.ctx, e.callback) catch {};
                }
                self.mutex.unlock();
                // The other half of "one-shot per readiness" —
                // `registerRead`'s doc comment already promised this,
                // but an earlier version only dropped `ev.fd` from this
                // struct's OWN bookkeeping map here, never from the
                // underlying epoll instance itself. Caught for real, not
                // by inspection: a caller re-`registerRead`ing the same
                // fd after a `WouldBlock` (exactly what `zmp.http`'s
                // `getAsync` does) hit a real `EEXIST` from
                // `EPOLL_CTL_ADD` on a still-registered fd, surfacing as
                // a genuine `RegisterFailed` resolving the caller's
                // future instead of the real data ever arriving — found
                // by a test deliberately forcing a real multi-chunk
                // response (a single-write response never re-registers
                // at all, so never hit this). Safe to leave outside the
                // lock: it only touches the kernel's epoll instance, not
                // `entries`.
                platform.reactorRemove(self.reactor, ev.fd) catch {};
            }
        }
    }
};

test "a real fd's readiness reaches the EventLoop through a real background thread, not a direct call" {
    if (!platform.caps.has_reactor or !platform.caps.has_raw_sockets) return error.SkipZigTest;
    const builtin = @import("builtin");
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // Real self-hosted loopback peer, same approach as
    // runtime/platform/platform.zig's own reactor/non-blocking tests —
    // but this time the MAIN test thread never calls `reactorWait` or a
    // blocking `tcpRecv` itself at all before the pump signals
    // readiness; it only ever touches the socket after the posted task
    // has actually run. That's the property this file exists to prove.
    const linux = std.os.linux;
    const port: u16 = 19295;

    const listen_fd_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const listen_fd: i32 = @intCast(@as(isize, @bitCast(listen_fd_raw)));
    try testing.expect(listen_fd >= 0);
    defer _ = linux.close(listen_fd);
    const reuse: c_int = 1;
    _ = linux.setsockopt(listen_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try testing.expect(@as(isize, @bitCast(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) == 0);
    try testing.expect(@as(isize, @bitCast(linux.listen(listen_fd, 1))) == 0);

    const Server = struct {
        fn acceptThenDelaySend(fd: i32) void {
            const conn_raw = linux.accept(fd, null, null);
            const conn: i32 = @intCast(@as(isize, @bitCast(conn_raw)));
            if (conn < 0) return;
            defer _ = linux.close(conn);
            platform.sleepMs(150);
            _ = linux.write(conn, "pumped", 6);
        }
    };
    const server_thread = try std.Thread.spawn(.{}, Server.acceptThenDelaySend, .{listen_fd});
    defer server_thread.join();

    var loop = EventLoop.init(testing.allocator);
    defer loop.deinit();
    var pump = try ReactorPump.init(testing.allocator, &loop);
    defer pump.deinit();
    try pump.start();

    const client = try platform.tcpConnect(.{ 127, 0, 0, 1 }, port);
    defer platform.tcpClose(client);
    try platform.tcpSetNonBlocking(client, true);

    const State = struct {
        client: platform.TcpConnection,
        received: ?[6]u8 = null,
        fn onReadable(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var buf: [6]u8 = undefined;
            const n = platform.tcpRecv(self.client, &buf) catch return;
            if (n == 6) self.received = buf;
        }
    };
    var state = State{ .client = client };
    try pump.registerRead(client, &state, State.onReadable, null);

    // The test thread's only role from here on: wait for the posted
    // task to show up, then drain it — never touch the socket directly.
    const deadline = platform.nowMs() + 2000;
    while (state.received == null and platform.nowMs() < deadline) {
        loop.run();
        platform.sleepMs(10);
    }

    try testing.expect(state.received != null);
    try testing.expectEqualStrings("pumped", &state.received.?);
}

test "registerRead can re-arm the same fd after it fires once, not just register it the first time" {
    if (!platform.caps.has_reactor or !platform.caps.has_raw_sockets) return error.SkipZigTest;
    const builtin = @import("builtin");
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // The direct regression test for the real bug this file's own
    // `pumpLoop` doc comment describes catching: an earlier version
    // only dropped a fired fd from this struct's bookkeeping map, never
    // from the underlying epoll instance, so a second `registerRead` on
    // the SAME fd (exactly what a caller re-arming after `WouldBlock`
    // does) failed with a real `EEXIST` from `EPOLL_CTL_ADD` on a
    // still-registered fd. Proven with two real, separate datagrams
    // sent to the SAME registered UDP socket, each requiring its own
    // `registerRead` call — the second one is the one that used to fail.
    const port: u16 = 19297;
    const server_fd_raw = std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.DGRAM, 0);
    const server_fd: i32 = @intCast(@as(isize, @bitCast(server_fd_raw)));
    try testing.expect(server_fd >= 0);
    defer _ = std.os.linux.close(server_fd);
    const reuse: c_int = 1;
    _ = std.os.linux.setsockopt(server_fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = std.os.linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try testing.expect(@as(isize, @bitCast(std.os.linux.bind(server_fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.in)))) == 0);

    var loop = EventLoop.init(testing.allocator);
    defer loop.deinit();
    var pump = try ReactorPump.init(testing.allocator, &loop);
    defer pump.deinit();
    try pump.start();

    // `server_fd` — not the client — is the fd that actually becomes
    // readable when a datagram arrives, so it's the one registered with
    // the pump. `client` only ever sends; it's never read from.
    const client = try platform.udpConnect(.{ 127, 0, 0, 1 }, port);
    defer platform.udpClose(client);

    var fire_count: u32 = 0;
    const State = struct {
        server_fd: i32,
        count: *u32,
        pump: *ReactorPump,
        fn onReadable(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            var buf: [16]u8 = undefined;
            _ = platform.udpRecv(self.server_fd, &buf, 0) catch {};
            self.count.* += 1;
            // Re-arm for the NEXT datagram — the exact call that used
            // to fail with EEXIST once this same fd had already fired
            // once before.
            if (self.count.* < 2) {
                self.pump.registerRead(self.server_fd, self, onReadable, null) catch {};
            }
        }
    };
    var state = State{ .server_fd = server_fd, .count = &fire_count, .pump = &pump };
    try pump.registerRead(server_fd, &state, State.onReadable, null);

    try platform.udpSend(client, "first");
    const deadline1 = platform.nowMs() + 2000;
    while (fire_count < 1 and platform.nowMs() < deadline1) {
        loop.run();
        platform.sleepMs(10);
    }
    try testing.expectEqual(@as(u32, 1), fire_count);

    // The real proof: a SECOND datagram, requiring the SECOND
    // `registerRead` call on the same fd to have actually succeeded.
    try platform.udpSend(client, "second");
    const deadline2 = platform.nowMs() + 2000;
    while (fire_count < 2 and platform.nowMs() < deadline2) {
        loop.run();
        platform.sleepMs(10);
    }
    try testing.expectEqual(@as(u32, 2), fire_count);
}

test "deinit calls on_cancel for a registration that never fired, instead of silently dropping it" {
    if (!platform.caps.has_reactor or !platform.caps.has_raw_sockets) return error.SkipZigTest;
    const builtin = @import("builtin");
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // The direct regression test for the second disclosed gap this file
    // used to name in `deinit`'s own doc comment: a still-pending
    // registration used to be dropped with no way for its owner to ever
    // find out — the exact shape of the leak `zmp_std.http.getAsync`
    // would hit if a `ReactorPump` were torn down mid-request. A UDP
    // socket that's registered but never sent to stays pending for the
    // whole test — nothing ever makes it readable — so `deinit` is
    // guaranteed to find this exact row still outstanding.
    const port: u16 = 19298;
    const server_fd_raw = std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.DGRAM, 0);
    const server_fd: i32 = @intCast(@as(isize, @bitCast(server_fd_raw)));
    try testing.expect(server_fd >= 0);
    defer _ = std.os.linux.close(server_fd);
    const reuse: c_int = 1;
    _ = std.os.linux.setsockopt(server_fd, std.os.linux.SOL.SOCKET, std.os.linux.SO.REUSEADDR, @ptrCast(&reuse), @sizeOf(c_int));
    var addr = std.os.linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try testing.expect(@as(isize, @bitCast(std.os.linux.bind(server_fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.in)))) == 0);

    var loop = EventLoop.init(testing.allocator);
    defer loop.deinit();
    var pump = try ReactorPump.init(testing.allocator, &loop);
    try pump.start();

    const State = struct {
        cancelled: bool = false,
        fired: bool = false,
        fn onReadable(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.fired = true;
        }
        fn onCancel(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.cancelled = true;
        }
    };
    var state = State{};
    try pump.registerRead(server_fd, &state, State.onReadable, State.onCancel);

    // Give the pump thread a real chance to have already woken up and
    // observed the fd — proves this isn't just "never got far enough to
    // register," but a genuinely still-outstanding registration at the
    // moment `deinit` runs.
    platform.sleepMs(50);
    try testing.expect(!state.fired);

    pump.deinit();

    try testing.expect(state.cancelled);
    try testing.expect(!state.fired);
}

test "registerRead after deinit fails with a clean PumpClosed, never touching the closed reactor" {
    if (!platform.caps.has_reactor or !platform.caps.has_raw_sockets) return error.SkipZigTest;
    const builtin = @import("builtin");
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // The direct test of the close protocol's registration half: after
    // `deinit`, a late registration attempt (the shape of a callback
    // re-arming after teardown — the exact race `deinit`'s doc comment
    // used to disclose as an unfixed use-after-free/closed-fd hazard)
    // gets a named error instead of an epoll_ctl call against a closed
    // fd or a put into a torn-down map.
    const port: u16 = 19303;
    const fd_raw = std.os.linux.socket(std.os.linux.AF.INET, std.os.linux.SOCK.DGRAM, 0);
    const fd: i32 = @intCast(@as(isize, @bitCast(fd_raw)));
    try testing.expect(fd >= 0);
    defer _ = std.os.linux.close(fd);
    var addr = std.os.linux.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    try testing.expect(@as(isize, @bitCast(std.os.linux.bind(fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.in)))) == 0);

    var loop = EventLoop.init(testing.allocator);
    defer loop.deinit();
    var pump = try ReactorPump.init(testing.allocator, &loop);
    try pump.start();
    pump.deinit();

    const State = struct {
        fn onReadable(ctx: ?*anyopaque) void {
            _ = ctx;
        }
    };
    try testing.expectError(error.PumpClosed, pump.registerRead(fd, null, State.onReadable, null));
}
