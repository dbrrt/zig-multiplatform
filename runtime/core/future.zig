//! A single-threaded, callback-driven completion cell for the async
//! boundary (§7). Deliberately not built on Zig's own async, which is
//! still stabilizing — the boundary contract is plain callback-shaped
//! data so a future `std.Io`-based implementation slots in underneath
//! without changing what crosses the C ABI.
//! Platform-independent — must not import runtime/platform/*.

const std = @import("std");
const testing = std.testing;

pub fn Future(comptime T: type) type {
    return struct {
        const Self = @This();
        const Waiter = struct { call: *const fn (ctx: ?*anyopaque, value: T) void, ctx: ?*anyopaque };

        alloc: std.mem.Allocator,
        result: ?T = null,
        waiters: std.ArrayListUnmanaged(Waiter) = .empty,

        pub fn init(alloc: std.mem.Allocator) Self {
            return .{ .alloc = alloc };
        }

        pub fn deinit(self: *Self) void {
            self.waiters.deinit(self.alloc);
        }

        /// Resolves the future, firing every waiter immediately (or, if
        /// resolved from inside `EventLoop.run`, on the next drain — see
        /// `EventLoop.post`). Resolving twice is a programmer error, not a
        /// recoverable one: it would silently mean a second completion
        /// callback fires with a stale context on the host side.
        pub fn resolve(self: *Self, value: T) void {
            std.debug.assert(self.result == null);
            self.result = value;
            for (self.waiters.items) |w| w.call(w.ctx, value);
            self.waiters.clearRetainingCapacity();
        }

        pub fn onComplete(self: *Self, ctx: ?*anyopaque, call: *const fn (ctx: ?*anyopaque, value: T) void) !void {
            if (self.result) |v| {
                call(ctx, v);
                return;
            }
            try self.waiters.append(self.alloc, .{ .call = call, .ctx = ctx });
        }
    };
}

test "future resolves waiters registered before and after resolution" {
    var fut = Future(i32).init(testing.allocator);
    defer fut.deinit();

    var before: i32 = 0;
    const Sink = struct {
        fn call(ctx: ?*anyopaque, value: i32) void {
            const out: *i32 = @ptrCast(@alignCast(ctx.?));
            out.* = value;
        }
    };
    try fut.onComplete(&before, Sink.call);
    fut.resolve(99);
    try testing.expectEqual(@as(i32, 99), before);

    var after: i32 = 0;
    try fut.onComplete(&after, Sink.call); // already resolved: fires immediately
    try testing.expectEqual(@as(i32, 99), after);
}
