//! `zmp.task` — the kotlinx.coroutines analogue §6 names as "partial",
//! because it is: structured concurrency's cancellation half
//! (`spawn`, cancellation tokens, scopes that cancel their children —
//! §7's own description), built on the `EventLoop`/`Callback`/`Future`
//! primitives already in `runtime/core/`, not a coroutine runtime of its
//! own. What's missing from the kotlinx comparison — actual suspension
//! points, structured `async`/`await` — needs real language-level
//! coroutines or a `std.Io`-style runtime; this is the scheduling and
//! cancellation layer underneath that, which is what §7 actually
//! promises today.
//!
//! Cancellation here is COOPERATIVE, not preemptive: this v0 event loop
//! has no threads it can interrupt mid-task, so a cancelled task that's
//! already running keeps running to completion — only a task still
//! *queued* gets skipped. Every spawned task should check
//! `token.isCancelled()` itself if it does meaningfully cancellable work
//! (a loop, a multi-step operation); `spawn`'s own skip-if-cancelled
//! check only covers the common case of "cancelled before it even started".

const std = @import("std");
const zmp = @import("zmp");
const testing = std.testing;

/// A cancellation flag that also sees its parent's cancellation — this
/// is the mechanism behind `Scope.child`'s "cancelling the parent
/// cancels every child" guarantee: a child token never needs the parent
/// to reach back into it, it just asks its own parent link each check.
pub const CancelToken = struct {
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    parent: ?*const CancelToken = null,

    pub fn cancel(self: *CancelToken) void {
        self.cancelled.store(true, .release);
    }

    pub fn isCancelled(self: *const CancelToken) bool {
        if (self.cancelled.load(.acquire)) return true;
        if (self.parent) |p| return p.isCancelled();
        return false;
    }
};

/// Owns a set of child tokens and cancels all of them together —
/// §7's "scopes that cancel children". A `Scope` going out of use
/// should have `deinit` called to free the child tokens it allocated;
/// it does NOT cancel them itself (a scope going away isn't the same
/// operation as a scope being cancelled — see the test below).
pub const Scope = struct {
    alloc: std.mem.Allocator,
    token: CancelToken = .{},
    children: std.ArrayListUnmanaged(*CancelToken) = .empty,

    pub fn init(alloc: std.mem.Allocator) Scope {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Scope) void {
        for (self.children.items) |c| self.alloc.destroy(c);
        self.children.deinit(self.alloc);
    }

    /// A fresh token whose cancellation follows this scope's, for a
    /// task (or nested scope) spawned "under" it.
    pub fn child(self: *Scope) !*CancelToken {
        const t = try self.alloc.create(CancelToken);
        t.* = .{ .parent = &self.token };
        try self.children.append(self.alloc, t);
        return t;
    }

    pub fn cancel(self: *Scope) void {
        self.token.cancel();
    }

    pub fn isCancelled(self: *const Scope) bool {
        return self.token.isCancelled();
    }
};

/// Posts `func(ctx)` onto `loop`, skipping the call entirely if `token`
/// is already cancelled by the time the loop actually drains it. Not a
/// method on `EventLoop` itself — `EventLoop.post` stays a plain,
/// cancellation-oblivious primitive; this is the layer that adds
/// structured concurrency's semantics on top, matching the "small event
/// loop plus a structured task API" split §7 describes.
pub fn spawn(
    loop: *zmp.EventLoop,
    alloc: std.mem.Allocator,
    token: *const CancelToken,
    ctx: anytype,
    comptime func: fn (@TypeOf(ctx)) void,
) !void {
    const Ctx = @TypeOf(ctx);
    const Wrapper = struct {
        alloc: std.mem.Allocator,
        token: *const CancelToken,
        ctx: Ctx,

        fn trampoline(erased: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(erased.?));
            defer self.alloc.destroy(self);
            if (self.token.isCancelled()) return;
            func(self.ctx);
        }
    };
    const w = try alloc.create(Wrapper);
    w.* = .{ .alloc = alloc, .token = token, .ctx = ctx };
    try loop.post(w, Wrapper.trampoline);
}

test "spawn runs on the event loop, not inline" {
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var scope = Scope.init(testing.allocator);
    defer scope.deinit();

    var ran = false;
    const Fn = struct {
        fn run(flag: *bool) void {
            flag.* = true;
        }
    };
    try spawn(&loop, testing.allocator, &scope.token, &ran, Fn.run);
    try testing.expect(!ran); // not yet — spawn only queues it
    loop.run();
    try testing.expect(ran);
}

test "cancelling the token before the loop drains skips the task" {
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var scope = Scope.init(testing.allocator);
    defer scope.deinit();

    var ran = false;
    const Fn = struct {
        fn run(flag: *bool) void {
            flag.* = true;
        }
    };
    try spawn(&loop, testing.allocator, &scope.token, &ran, Fn.run);
    scope.cancel();
    loop.run();
    try testing.expect(!ran); // skipped: cancelled before the loop reached it
}

test "cancelling a scope cascades to every child token, without touching each one" {
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var scope = Scope.init(testing.allocator);
    defer scope.deinit();

    const child_a = try scope.child();
    const child_b = try scope.child();

    var ran_a = false;
    var ran_b = false;
    const Fn = struct {
        fn run(flag: *bool) void {
            flag.* = true;
        }
    };
    try spawn(&loop, testing.allocator, child_a, &ran_a, Fn.run);
    try spawn(&loop, testing.allocator, child_b, &ran_b, Fn.run);

    scope.cancel(); // cancels the SCOPE, not child_a/child_b directly
    loop.run();

    try testing.expect(!ran_a);
    try testing.expect(!ran_b);
}

test "an uncancelled scope runs its spawned tasks normally" {
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var scope = Scope.init(testing.allocator);
    defer scope.deinit();

    const child = try scope.child();
    var ran = false;
    const Fn = struct {
        fn run(flag: *bool) void {
            flag.* = true;
        }
    };
    try spawn(&loop, testing.allocator, child, &ran, Fn.run);
    loop.run();
    try testing.expect(ran); // no cancellation anywhere: runs like a plain post
}

test "creating and freeing a scope's children does not itself imply cancellation" {
    // Freeing a scope's bookkeeping is a different operation from
    // cancelling the work under it — a caller that wants "cancel on
    // scope exit" semantics calls scope.cancel() before scope.deinit(),
    // the same way a `defer`'d cleanup in any language is a separate
    // statement from an explicit cancel. Checked while the scope is
    // still alive: a child's `parent` pointer is only valid for the
    // scope's own lifetime, so this can't be checked after deinit
    // without dangling — deinit's job is exactly to free that pointer's
    // target, not to leave it checkable afterward.
    var scope = Scope.init(testing.allocator);
    defer scope.deinit();
    const child = try scope.child();
    try testing.expect(!child.isCancelled());
    try testing.expect(!scope.isCancelled());
}
