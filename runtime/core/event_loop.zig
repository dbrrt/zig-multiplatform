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

const std = @import("std");
const testing = std.testing;

pub const EventLoop = struct {
    alloc: std.mem.Allocator,
    queue: std.ArrayListUnmanaged(*const fn (ctx: ?*anyopaque) void) = .empty,
    ctxs: std.ArrayListUnmanaged(?*anyopaque) = .empty,

    pub fn init(alloc: std.mem.Allocator) EventLoop {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *EventLoop) void {
        self.queue.deinit(self.alloc);
        self.ctxs.deinit(self.alloc);
    }

    pub fn post(self: *EventLoop, ctx: ?*anyopaque, task: *const fn (ctx: ?*anyopaque) void) !void {
        try self.queue.append(self.alloc, task);
        try self.ctxs.append(self.alloc, ctx);
    }

    /// Drains every currently-queued task. Tasks that post more work
    /// during the drain are picked up in the same call — the loop keeps
    /// going until it's genuinely empty, not just "empty as of when we
    /// started".
    pub fn run(self: *EventLoop) void {
        var i: usize = 0;
        while (i < self.queue.items.len) : (i += 1) {
            self.queue.items[i](self.ctxs.items[i]);
        }
        self.queue.clearRetainingCapacity();
        self.ctxs.clearRetainingCapacity();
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
