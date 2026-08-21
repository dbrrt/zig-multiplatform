//! v0 of the "small ZMP event loop" from §7: a plain FIFO of deferred
//! work. This file is the *platform-independent* queue; the design doc's
//! real per-platform reactors (epoll/kqueue/GCD-source/JS-microtask,
//! §5/§7) belong in runtime/platform/<os>.zig when Phase 2/3 builds them,
//! feeding ready work into this queue — the queue itself never learns
//! what an fd or a dispatch source is. What's real today: `post` + `run`
//! genuinely decouple "schedule work" from "when it executes", which is
//! what lets `settle()` in the ledger example return before its
//! completion callback fires, matching the boundary shape every host
//! binding depends on.
//!
//! `EventLoop` is a SINGLETON shared across every object in a process
//! (examples/ledger/core/lib.zig has exactly one `event_loop` var, not
//! one per `Ledger`) — unlike `HandleTable`'s per-object lock, there was
//! no synchronization here at all until this file's own doc comment
//! stopped being honest about it. `post`/`run` now lock a single mutex
//! per queue operation (not for the whole drain — a task itself may
//! call `post` reentrantly, exactly what the test below exercises, and
//! holding the lock across `run`'s full loop would deadlock that case
//! when the loop and the reentrant post share a thread, or serialize
//! needlessly when they don't).

const std = @import("std");
const testing = std.testing;

pub const EventLoop = struct {
    alloc: std.mem.Allocator,
    queue: std.ArrayListUnmanaged(*const fn (ctx: ?*anyopaque) void) = .empty,
    ctxs: std.ArrayListUnmanaged(?*anyopaque) = .empty,
    mutex: std.atomic.Mutex = .unlocked,

    pub fn init(alloc: std.mem.Allocator) EventLoop {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *EventLoop) void {
        self.queue.deinit(self.alloc);
        self.ctxs.deinit(self.alloc);
    }

    fn lock(self: *EventLoop) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn post(self: *EventLoop, ctx: ?*anyopaque, task: *const fn (ctx: ?*anyopaque) void) !void {
        self.lock();
        defer self.mutex.unlock();
        try self.queue.append(self.alloc, task);
        try self.ctxs.append(self.alloc, ctx);
    }

    /// Drains every currently-queued task, one at a time: lock, pop the
    /// front item, unlock, invoke it — so a task that calls `post`
    /// reentrantly (the test below) or a second thread calling `run`
    /// concurrently both see a consistent queue, and neither can observe
    /// a task mid-removal. Tasks posted during a drain are picked up in
    /// the same call, since each iteration re-checks the queue fresh
    /// rather than snapshotting a length up front.
    pub fn run(self: *EventLoop) void {
        while (true) {
            self.lock();
            if (self.queue.items.len == 0) {
                self.mutex.unlock();
                return;
            }
            const task = self.queue.orderedRemove(0);
            const ctx = self.ctxs.orderedRemove(0);
            self.mutex.unlock();
            task(ctx);
        }
    }
};

test "event loop drains tasks posted during a drain" {
    var loop = EventLoop.init(testing.allocator);
    defer loop.deinit();

    var count: i32 = 0;
    const State = struct {
        loop: *EventLoop,
        count: *i32,
        fn secondTask(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count.* += 1;
        }
        fn firstTask(ctx: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.count.* += 1;
            self.loop.post(self, secondTask) catch unreachable;
        }
    };
    var state = State{ .loop = &loop, .count = &count };
    try loop.post(&state, State.firstTask);
    loop.run();
    try testing.expectEqual(@as(i32, 2), count);
}

test "concurrent post from multiple threads is genuinely safe, not just fast" {
    // Before this file had a lock at all, N threads posting concurrently
    // raced on plain ArrayListUnmanaged appends — the same class of bug
    // runtime/core/handle.zig's own concurrency test caught for
    // per-object state, just for the event loop's shared queue instead.
    var loop = EventLoop.init(testing.allocator);
    defer loop.deinit();

    var counter: std.atomic.Value(i64) = std.atomic.Value(i64).init(0);
    const Incrementer = struct {
        fn task(ctx: ?*anyopaque) void {
            const c: *std.atomic.Value(i64) = @ptrCast(@alignCast(ctx.?));
            _ = c.fetchAdd(1, .monotonic);
        }
    };

    const thread_count = 8;
    const posts_per_thread = 2000;
    const Poster = struct {
        fn run(l: *EventLoop, ctr: *std.atomic.Value(i64)) void {
            var i: usize = 0;
            while (i < posts_per_thread) : (i += 1) {
                l.post(ctr, Incrementer.task) catch unreachable;
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, Poster.run, .{ &loop, &counter });
    }
    for (threads) |th| th.join();

    loop.run();
    try testing.expectEqual(@as(i64, thread_count * posts_per_thread), counter.load(.monotonic));
}
