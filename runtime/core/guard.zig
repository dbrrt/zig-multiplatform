//! A type-erased lock/unlock pair — the mechanism that finally closes
//! the one documented gap left in §4.3's threading contract: `HandleTable`
//! (handle.zig) and `EventLoop` (event_loop.zig) are both genuinely
//! thread-safe, but a task POSTED to the event loop and executed later
//! — `settle()`'s completion, concretely — used to run without holding
//! the object's own lock at all, because domain logic (ledger.zig)
//! has no `Handle` or `HandleTable` to lock in the first place, and
//! shouldn't need one; that knowledge belongs at the C ABI boundary
//! (lib.zig), not in application logic.
//!
//! `Guard` is how that boundary knowledge crosses into domain code
//! without domain code needing to know what's on the other side of it:
//! lib.zig builds one closing over its own `HandleTable` + `Handle`,
//! hands it to `api.Ledger.settle`, which passes it straight through to
//! `ledger.Ledger.settleAsync`'s posted task — the same `ctx +
//! function pointer` shape `Callback` already uses for the reverse
//! direction (Zig calling into the host), applied here to Zig calling
//! into Zig across an async boundary instead.
const std = @import("std");
const testing = std.testing;

pub const Guard = struct {
    ctx: ?*anyopaque,
    lockFn: *const fn (ctx: ?*anyopaque) void,
    unlockFn: *const fn (ctx: ?*anyopaque) void,

    pub fn lock(self: Guard) void {
        self.lockFn(self.ctx);
    }

    pub fn unlock(self: Guard) void {
        self.unlockFn(self.ctx);
    }
};

test "Guard forwards lock/unlock to the closed-over functions with the right ctx" {
    var counter: i32 = 0;
    const Impl = struct {
        fn lock(ctx: ?*anyopaque) void {
            const c: *i32 = @ptrCast(@alignCast(ctx.?));
            c.* += 1;
        }
        fn unlock(ctx: ?*anyopaque) void {
            const c: *i32 = @ptrCast(@alignCast(ctx.?));
            c.* += 100;
        }
    };
    const g = Guard{ .ctx = &counter, .lockFn = Impl.lock, .unlockFn = Impl.unlock };
    g.lock();
    try testing.expectEqual(@as(i32, 1), counter);
    g.unlock();
    try testing.expectEqual(@as(i32, 101), counter);
}
