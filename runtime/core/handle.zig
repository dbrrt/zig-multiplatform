//! Exported-object identity (§4.1): the opaque handle and the refcounted
//! slab it addresses. Platform-independent by construction — nothing in
//! this file may import runtime/platform/*; it must compile identically
//! for every target in the build matrix.

const std = @import("std");
const testing = std.testing;

/// Opaque handle to an exported object instance: a slot index plus a
/// generation counter. A stale handle (freed slot reused for something
/// else) fails the generation check in `HandleTable.get` instead of
/// aliasing a live object — the use-after-free-becomes-an-error property
/// promised in §4.1.
pub const Handle = extern struct {
    index: u32,
    generation: u32,

    pub fn invalid() Handle {
        return .{ .index = std.math.maxInt(u32), .generation = 0 };
    }
};

pub const HandleError = error{
    StaleHandle,
    OutOfMemory,
};

/// A refcounted slab of `T`, addressed by `Handle`. One instance of this
/// backs every exported type; the generated wrappers call `retain`/
/// `release` from their host GC hooks (Swift `deinit`, Kotlin `Cleaner`,
/// JS `FinalizationRegistry`) — application code never touches it.
pub fn HandleTable(comptime T: type) type {
    return struct {
        const Self = @This();
        const Slot = struct {
            value: T,
            generation: u32,
            refcount: u32,
            alive: bool,
            /// §4.3's "exported objects are externally synchronized by
            /// default" contract, made real: see `lock`/`unlock` below.
            /// `std.Thread.Mutex` doesn't exist in this Zig release (it
            /// moved behind the new `std.Io` runtime-instance
            /// abstraction, same migration that affected file I/O — see
            /// zmp-std/store's doc comment); this uses the still-plain
            /// `std.atomic.Mutex` compare-and-swap primitive with a
            /// yield-loop wait in `lock` below instead of a futex-based
            /// blocking wait. Correct, just not wait-efficient under
            /// heavy contention — a real gap, not glossed over.
            mutex: std.atomic.Mutex = .unlocked,
        };

        alloc: std.mem.Allocator,
        slots: std.ArrayListUnmanaged(Slot) = .empty,
        free_list: std.ArrayListUnmanaged(u32) = .empty,

        pub fn init(alloc: std.mem.Allocator) Self {
            return .{ .alloc = alloc };
        }

        pub fn deinit(self: *Self) void {
            self.slots.deinit(self.alloc);
            self.free_list.deinit(self.alloc);
        }

        /// Boxes `value`, returns a fresh handle with refcount 1.
        pub fn create(self: *Self, value: T) !Handle {
            if (self.free_list.pop()) |index| {
                const slot = &self.slots.items[index];
                slot.value = value;
                slot.refcount = 1;
                slot.alive = true;
                return .{ .index = index, .generation = slot.generation };
            }
            try self.slots.append(self.alloc, .{
                .value = value,
                .generation = 0,
                .refcount = 1,
                .alive = true,
            });
            return .{ .index = @intCast(self.slots.items.len - 1), .generation = 0 };
        }

        /// Live-object lookup: null on a stale or out-of-range handle.
        pub fn get(self: *Self, h: Handle) ?*T {
            if (h.index >= self.slots.items.len) return null;
            const slot = &self.slots.items[h.index];
            if (!slot.alive or slot.generation != h.generation) return null;
            return &slot.value;
        }

        pub fn retain(self: *Self, h: Handle) void {
            if (h.index >= self.slots.items.len) return;
            const slot = &self.slots.items[h.index];
            if (slot.alive and slot.generation == h.generation) slot.refcount += 1;
        }

        /// Decrements the refcount; at zero, calls `T.deinit` if present,
        /// frees the slot, and bumps the generation so any handle still
        /// pointing at this index reads as stale forever.
        pub fn release(self: *Self, h: Handle) void {
            if (h.index >= self.slots.items.len) return;
            const slot = &self.slots.items[h.index];
            if (!slot.alive or slot.generation != h.generation) return;
            slot.refcount -= 1;
            if (slot.refcount == 0) {
                if (@hasDecl(T, "deinit")) slot.value.deinit();
                slot.alive = false;
                slot.generation +%= 1;
                self.free_list.append(self.alloc, h.index) catch {};
            }
        }

        /// Locks the object behind `h` for the duration of one call —
        /// this is what makes §4.3's default threading contract real
        /// rather than aspirational. Every generated wrapper's call into
        /// an exported method brackets it with `lock`/`unlock` (see
        /// examples/ledger/core/lib.zig), so two threads calling the
        /// same object's methods concurrently serialize instead of
        /// racing. `zmp.exported(T)` marked with `zmp.threadsafe` (an
        /// opt-out §4.3 names for objects that manage their own
        /// synchronization) would skip this lock entirely — that
        /// opt-out attribute itself is not yet implemented, only the
        /// default path is.
        ///
        /// Silently a no-op on a stale/out-of-range handle: the caller's
        /// own `get()` check is what reports that, not this function —
        /// locking a handle that turns out to be dead would just mean
        /// the subsequent `get()` returns null and no lock is ever held,
        /// which is what already happens today by construction.
        ///
        /// Scope note: this serializes calls to the SAME object. It does
        /// NOT make `create`/`release`/table growth thread-safe across
        /// DIFFERENT objects — that would need a table-level lock (or a
        /// lock-free slot allocator) guarding `slots`/`free_list`
        /// mutation, which is a separate, undone concern.
        pub fn lock(self: *Self, h: Handle) void {
            if (h.index >= self.slots.items.len) return;
            const slot = &self.slots.items[h.index];
            // `std.atomic.spinLoopHint`, not `std.Thread.yield`: yield
            // calls into `std.posix.errno`, which doesn't exist on
            // wasm32-freestanding (no OS there at all) — a real target
            // this codebase actually ships to, and this is core/*, which
            // must compile identically on every one of them (see this
            // file's own doc comment). A pure CPU hint has no such
            // dependency and needs no OS underneath it.
            while (!slot.mutex.tryLock()) {
                std.atomic.spinLoopHint();
            }
        }

        pub fn unlock(self: *Self, h: Handle) void {
            if (h.index >= self.slots.items.len) return;
            self.slots.items[h.index].mutex.unlock();
        }

        pub fn count(self: *Self) usize {
            var n: usize = 0;
            for (self.slots.items) |s| {
                if (s.alive) n += 1;
            }
            return n;
        }
    };
}

test "handle table create/get/release with generation bump" {
    const Widget = struct { n: i32 };
    var table = HandleTable(Widget).init(testing.allocator);
    defer table.deinit();

    const h1 = try table.create(.{ .n = 1 });
    try testing.expect(table.get(h1) != null);
    try testing.expectEqual(@as(i32, 1), table.get(h1).?.n);

    table.release(h1);
    try testing.expect(table.get(h1) == null); // stale now

    const h2 = try table.create(.{ .n = 2 }); // reuses the freed slot
    try testing.expectEqual(h1.index, h2.index);
    try testing.expect(h2.generation != h1.generation);
    try testing.expect(table.get(h1) == null); // h1 must NOT alias h2's slot
    try testing.expectEqual(@as(i32, 2), table.get(h2).?.n);
}

test "handle table refcounting: release only frees at zero" {
    const Widget = struct { n: i32 };
    var table = HandleTable(Widget).init(testing.allocator);
    defer table.deinit();

    const h = try table.create(.{ .n = 7 });
    table.retain(h);
    table.release(h); // refcount 2 -> 1, still alive
    try testing.expect(table.get(h) != null);
    table.release(h); // refcount 1 -> 0, freed
    try testing.expect(table.get(h) == null);
}

test "lock/unlock genuinely serialize concurrent calls to the same handle" {
    // The point of this test: WITHOUT the lock, N threads each doing
    // "read value, increment, write value" M times on the same object
    // race — some increments get lost when two threads read the same
    // value before either writes back. Real std.Thread.spawn, not a
    // simulation, so a regression here (removing the lock, or locking
    // the wrong slot) has a real chance of being caught by a failing
    // count rather than passing by luck.
    const Widget = struct { n: i64 = 0 };
    var table = HandleTable(Widget).init(testing.allocator);
    defer table.deinit();
    const h = try table.create(.{});

    const thread_count = 8;
    const increments_per_thread = 5000;

    const Worker = struct {
        fn run(t: *HandleTable(Widget), handle: Handle) void {
            var i: usize = 0;
            while (i < increments_per_thread) : (i += 1) {
                t.lock(handle);
                const obj = t.get(handle).?;
                const current = obj.n;
                std.Thread.yield() catch {}; // widen the race window on purpose
                obj.n = current + 1;
                t.unlock(handle);
            }
        }
    };

    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, Worker.run, .{ &table, h });
    }
    for (threads) |th| th.join();

    try testing.expectEqual(@as(i64, thread_count * increments_per_thread), table.get(h).?.n);
}

test "handle table calls deinit exactly once at refcount zero" {
    const Counter = struct {
        var deinit_calls: u32 = 0;
        n: i32,
        pub fn deinit(self: *@This()) void {
            _ = self;
            deinit_calls += 1;
        }
    };
    var table = HandleTable(Counter).init(testing.allocator);
    defer table.deinit();
    const h = try table.create(.{ .n = 1 });
    table.release(h);
    try testing.expectEqual(@as(u32, 1), Counter.deinit_calls);
}
