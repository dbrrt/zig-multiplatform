//! Ordinary Zig application logic — no FFI awareness beyond taking the
//! runtime's `EventLoop`/`Future`/`Callback` primitives as plain generic
//! types. This is the part of the pitch: business logic never sees a
//! handle, a JNIEnv, or a wasm import. `api.zig` is the only file that
//! knows this code is exported.

const std = @import("std");
const zmp = @import("zmp");
const zstd = @import("zmp_std");
const api = @import("api.zig");

const Balance = struct {
    person_id: []const u8,
    cents: i64,
};

pub const Ledger = struct {
    alloc: std.mem.Allocator,
    group_name: []const u8,
    people: std.ArrayListUnmanaged(api.Person) = .empty,
    balances: std.ArrayListUnmanaged(Balance) = .empty,
    currency: ?api.Currency = null,
    settled: bool = false,
    listener: ?zmp.Callback(api.SyncEvent) = null,
    settlement_seq: u32 = 0,

    pub fn init(alloc: std.mem.Allocator, group_name: []const u8) !Ledger {
        return .{ .alloc = alloc, .group_name = try alloc.dupe(u8, group_name) };
    }

    pub fn deinit(self: *Ledger) void {
        // Frees the copies addPerson made. `balances[i].person_id` aliases
        // `people[i].id`, so it is freed here exactly once, via people.
        for (self.people.items) |p| {
            self.alloc.free(p.id);
            self.alloc.free(p.display_name);
        }
        self.people.deinit(self.alloc);
        self.balances.deinit(self.alloc);
        self.alloc.free(self.group_name);
    }

    /// Copies the person's strings, like `init` does with `group_name`.
    ///
    /// This is the one call whose record outlives it — the roster and the
    /// balances entry both keep it — so borrowing the caller's bytes would
    /// mean holding pointers into memory the caller is free to reuse the
    /// moment this returns. `zmp_abi.h` says records copy; this is the one
    /// place that was taking the caller's word for their lifetime instead.
    ///
    /// Found from Swift, where the natural way to hand a String across the
    /// ABI is `withUTF8`, whose buffer is valid only inside its closure:
    /// the person went in, `addPerson` returned ok, and the next
    /// `balanceOf` couldn't find them. C callers passing string literals
    /// (conformance.c) and hosts keeping their own roster alive (the GTK
    /// shell) never saw it.
    pub fn addPerson(self: *Ledger, person: api.Person) !void {
        const id = try self.alloc.dupe(u8, person.id);
        errdefer self.alloc.free(id);
        const display_name = try self.alloc.dupe(u8, person.display_name);
        errdefer self.alloc.free(display_name);
        try self.people.append(self.alloc, .{ .id = id, .display_name = display_name });
        errdefer _ = self.people.pop();
        try self.balances.append(self.alloc, .{ .person_id = id, .cents = 0 });
    }

    pub fn addExpense(
        self: *Ledger,
        paid_by: api.Person,
        amount: api.Money,
        split_among: []const api.Person,
    ) api.LedgerError!void {
        if (self.currency) |c| {
            if (c != amount.currency) return error.CurrencyMismatch;
        } else {
            self.currency = amount.currency;
        }
        if (!self.knows(paid_by.id)) return error.UnknownPerson;

        const share = @divTrunc(amount.cents, @as(i64, @intCast(split_among.len)));
        for (split_among) |person| {
            if (!self.knows(person.id)) return error.UnknownPerson;
            self.adjust(person.id, -share);
        }
        self.adjust(paid_by.id, amount.cents);

        if (self.listener) |cb| {
            cb.invoke(.{ .expense_added = .{ .by = paid_by, .amount = amount } });
        }
    }

    pub fn balanceOf(self: *Ledger, person: api.Person) api.LedgerError!api.Money {
        for (self.balances.items) |b| {
            if (std.mem.eql(u8, b.person_id, person.id)) {
                return .{ .cents = b.cents, .currency = self.currency orelse .usd };
            }
        }
        return error.UnknownPerson;
    }

    /// Posts the actual settlement work onto the event loop rather than
    /// resolving inline — proving the `Future` genuinely separates "call
    /// returns" from "result is ready", the property every host binding's
    /// async wrapper depends on (§7). The allocated Future outlives this
    /// call; ownership crosses to whichever generated wrapper awaits it.
    ///
    /// `guard`, if given, is locked around the posted task's entire body
    /// — this is what closes §4.3's last documented gap: the task runs
    /// later, from inside `zmp_run_event_loop`, decoupled from whatever
    /// call originally posted it, so without a guard it would mutate
    /// `self` (`settled`, `listener.invoke`) with no lock held at all,
    /// racing a concurrent `addExpense`/`balanceOf` on the same object.
    /// This file stays domain logic either way — it has no `Handle` or
    /// `HandleTable` to lock itself, and doesn't need one; `zmp.Guard`
    /// (runtime/core/guard.zig) is exactly the type-erased seam that
    /// lets `lib.zig` supply that locking without `ledger.zig` knowing
    /// what's on the other side of it.
    pub fn settleAsync(self: *Ledger, loop: *zmp.EventLoop, guard: ?zmp.Guard) *zmp.Future(api.LedgerError!api.Receipt) {
        const fut = self.alloc.create(zmp.Future(api.LedgerError!api.Receipt)) catch @panic("OOM");
        fut.* = zmp.Future(api.LedgerError!api.Receipt).init(self.alloc);

        const Task = struct {
            ledger: *Ledger,
            future: *zmp.Future(api.LedgerError!api.Receipt),
            guard: ?zmp.Guard,
            fn run(ctx: ?*anyopaque) void {
                const self_task: *@This() = @ptrCast(@alignCast(ctx.?));
                defer self_task.ledger.alloc.destroy(self_task);
                if (self_task.guard) |g| g.lock();
                defer if (self_task.guard) |g| g.unlock();

                const l = self_task.ledger;
                if (l.settled) {
                    self_task.future.resolve(error.AlreadySettled);
                    return;
                }
                l.settled = true;
                l.settlement_seq += 1;
                const receipt = api.Receipt{
                    .settlement_id = "settlement-1", // v0: fixed id, real build allocates a uuid
                    // Stamped through zmp-std -> zmp.platform: std.time on
                    // native targets, a Date.now host import on the browser
                    // build (runtime/platform/wasm.zig).
                    .settled_at_unix_ms = zstd.time.Instant.now().unix_ms,
                    .net = .{ .cents = 0, .currency = l.currency orelse .usd },
                };
                self_task.future.resolve(receipt);
                if (l.listener) |cb| cb.invoke(.{ .settled = receipt });
            }
        };
        const task = self.alloc.create(Task) catch @panic("OOM");
        task.* = .{ .ledger = self, .future = fut, .guard = guard };
        loop.post(task, Task.run) catch @panic("OOM");
        return fut;
    }

    pub fn setListener(self: *Ledger, listener: zmp.Callback(api.SyncEvent)) void {
        self.listener = listener;
    }

    fn knows(self: *Ledger, id: []const u8) bool {
        for (self.people.items) |p| {
            if (std.mem.eql(u8, p.id, id)) return true;
        }
        return false;
    }

    fn adjust(self: *Ledger, id: []const u8, delta: i64) void {
        for (self.balances.items) |*b| {
            if (std.mem.eql(u8, b.person_id, id)) {
                b.cents += delta;
                return;
            }
        }
    }
};

const testing = std.testing;

test "addPerson copies the caller's strings instead of borrowing them" {
    // The roster outlives the call, so the caller must be free to reuse
    // its buffer the instant addPerson returns. Before addPerson duped,
    // this test found the person unknown (or read scribbled bytes): the
    // stored slice still pointed at `buf`. A Swift host hits this
    // immediately, because `String.withUTF8`'s buffer is valid only
    // inside its closure — see examples/ledger/platforms/ios.
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();

    var buf = "alice".*;
    var name_buf = "Alice".*;
    try l.addPerson(.{ .id = &buf, .display_name = &name_buf });
    @memset(&buf, 'x');
    @memset(&name_buf, 'x');

    const balance = try l.balanceOf(.{ .id = "alice", .display_name = "Alice" });
    try testing.expectEqual(@as(i64, 0), balance.cents);
    try testing.expectEqualStrings("alice", l.people.items[0].id);
    try testing.expectEqualStrings("Alice", l.people.items[0].display_name);
}

test "add expense splits evenly and updates payer/payee balances" {
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();
    try l.addPerson(.{ .id = "alice", .display_name = "Alice" });
    try l.addPerson(.{ .id = "bob", .display_name = "Bob" });
    try l.addPerson(.{ .id = "cara", .display_name = "Cara" });

    try l.addExpense(
        .{ .id = "alice", .display_name = "Alice" },
        .{ .cents = 3000, .currency = .usd },
        &.{
            .{ .id = "alice", .display_name = "Alice" },
            .{ .id = "bob", .display_name = "Bob" },
            .{ .id = "cara", .display_name = "Cara" },
        },
    );

    const alice_balance = try l.balanceOf(.{ .id = "alice", .display_name = "Alice" });
    const bob_balance = try l.balanceOf(.{ .id = "bob", .display_name = "Bob" });
    try testing.expectEqual(@as(i64, 2000), alice_balance.cents); // paid 3000, owes 1000 share
    try testing.expectEqual(@as(i64, -1000), bob_balance.cents);
}

test "add expense rejects unknown person" {
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();
    try l.addPerson(.{ .id = "alice", .display_name = "Alice" });

    const result = l.addExpense(
        .{ .id = "ghost", .display_name = "?" },
        .{ .cents = 100, .currency = .usd },
        &.{.{ .id = "alice", .display_name = "Alice" }},
    );
    try testing.expectError(error.UnknownPerson, result);
}

test "add expense rejects mismatched currency" {
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();
    try l.addPerson(.{ .id = "alice", .display_name = "Alice" });
    try l.addExpense(
        .{ .id = "alice", .display_name = "Alice" },
        .{ .cents = 100, .currency = .usd },
        &.{.{ .id = "alice", .display_name = "Alice" }},
    );
    const result = l.addExpense(
        .{ .id = "alice", .display_name = "Alice" },
        .{ .cents = 100, .currency = .eur },
        &.{.{ .id = "alice", .display_name = "Alice" }},
    );
    try testing.expectError(error.CurrencyMismatch, result);
}

test "settle runs asynchronously through the event loop, not inline" {
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();
    try l.addPerson(.{ .id = "alice", .display_name = "Alice" });

    const fut = l.settleAsync(&loop, null);
    defer {
        fut.deinit();
        testing.allocator.destroy(fut);
    }
    try testing.expect(fut.result == null); // not resolved yet: proves it didn't run inline
    loop.run();
    try testing.expect(fut.result != null);
    const receipt = try fut.result.?;
    try testing.expectEqualStrings("settlement-1", receipt.settlement_id);
}

test "settle twice reports AlreadySettled on the second attempt" {
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();

    const fut1 = l.settleAsync(&loop, null);
    loop.run();
    _ = try fut1.result.?;
    fut1.deinit();
    testing.allocator.destroy(fut1);

    const fut2 = l.settleAsync(&loop, null);
    defer {
        fut2.deinit();
        testing.allocator.destroy(fut2);
    }
    loop.run();
    try testing.expectError(error.AlreadySettled, fut2.result.?);
}

test "settleAsync's posted task locks and unlocks a supplied guard around its whole body" {
    // Proves the fix for §4.3's last documented gap: the settle
    // completion task, which runs later from inside `loop.run()`
    // rather than synchronously, actually takes the guard — not just
    // that the API compiles with an extra parameter. `already_locked`
    // additionally proves lock/unlock bracket the ENTIRE body (both the
    // "already settled" early-return path and the normal path have to
    // reach unlock, or this would still show 1 lock / 0 unlocks).
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();

    const Counts = struct { locks: i32 = 0, unlocks: i32 = 0 };
    var counts = Counts{};
    const GuardImpl = struct {
        fn lock(ctx: ?*anyopaque) void {
            const c: *Counts = @ptrCast(@alignCast(ctx.?));
            c.locks += 1;
        }
        fn unlock(ctx: ?*anyopaque) void {
            const c: *Counts = @ptrCast(@alignCast(ctx.?));
            c.unlocks += 1;
        }
    };
    const guard = zmp.Guard{ .ctx = &counts, .lockFn = GuardImpl.lock, .unlockFn = GuardImpl.unlock };

    const fut1 = l.settleAsync(&loop, guard);
    loop.run();
    _ = try fut1.result.?;
    fut1.deinit();
    testing.allocator.destroy(fut1);
    try testing.expectEqual(@as(i32, 1), counts.locks);
    try testing.expectEqual(@as(i32, 1), counts.unlocks);

    // The AlreadySettled early-return path must ALSO lock/unlock once —
    // it's a different branch inside the same task body.
    const fut2 = l.settleAsync(&loop, guard);
    defer {
        fut2.deinit();
        testing.allocator.destroy(fut2);
    }
    loop.run();
    try testing.expectError(error.AlreadySettled, fut2.result.?);
    try testing.expectEqual(@as(i32, 2), counts.locks);
    try testing.expectEqual(@as(i32, 2), counts.unlocks);
}

test "onSync listener fires on expense and on settle" {
    var loop = zmp.EventLoop.init(testing.allocator);
    defer loop.deinit();
    var l = try Ledger.init(testing.allocator, "trip");
    defer l.deinit();
    try l.addPerson(.{ .id = "alice", .display_name = "Alice" });

    var events_seen: u32 = 0;
    const Sink = struct {
        fn call(ctx: ?*anyopaque, event: api.SyncEvent) void {
            const counter: *u32 = @ptrCast(@alignCast(ctx.?));
            counter.* += 1;
            _ = event;
        }
    };
    l.setListener(.{ .ctx = &events_seen, .call = Sink.call });

    try l.addExpense(
        .{ .id = "alice", .display_name = "Alice" },
        .{ .cents = 100, .currency = .usd },
        &.{.{ .id = "alice", .display_name = "Alice" }},
    );
    try testing.expectEqual(@as(u32, 1), events_seen);

    const fut = l.settleAsync(&loop, null);
    defer {
        fut.deinit();
        testing.allocator.destroy(fut);
    }
    loop.run();
    try testing.expectEqual(@as(u32, 2), events_seen);
}
