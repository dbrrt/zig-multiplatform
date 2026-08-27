//! Node id allocation. Ids are dense u32s starting at 1 (0 means "not yet
//! committed" and is asserted against). A destroyed node's id is NOT
//! immediately reusable: it goes into quarantine and becomes allocatable
//! only when the host confirms it has applied the destroying frame
//! (compoze_ops_consume). Without the quarantine, a destroy_node(7) and a
//! create_node(7) could land in one drained buffer and a host that batches
//! destruction would attach the new node's props to the dead widget — and
//! a stale in-flight host event carrying id 7 could be misrouted to the
//! new node.

const std = @import("std");

pub const IdAllocator = struct {
    alloc: std.mem.Allocator,
    next: u32 = 1,
    free: std.ArrayListUnmanaged(u32) = .empty,
    quarantine: std.ArrayListUnmanaged(u32) = .empty,

    pub fn init(alloc: std.mem.Allocator) IdAllocator {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *IdAllocator) void {
        self.free.deinit(self.alloc);
        self.quarantine.deinit(self.alloc);
    }

    pub fn take(self: *IdAllocator) !u32 {
        if (self.free.pop()) |id| return id;
        const id = self.next;
        self.next += 1;
        return id;
    }

    /// Called by the differ when it emits destroy_node for this id.
    pub fn retire(self: *IdAllocator, id: u32) !void {
        try self.quarantine.append(self.alloc, id);
    }

    /// Called from compoze_ops_consume: the host has applied every op that
    /// referenced the quarantined ids, so they may circulate again.
    pub fn releaseQuarantine(self: *IdAllocator) !void {
        try self.free.appendSlice(self.alloc, self.quarantine.items);
        self.quarantine.clearRetainingCapacity();
    }
};

const testing = std.testing;

test "quarantined ids only become allocatable after release" {
    var ids = IdAllocator.init(testing.allocator);
    defer ids.deinit();

    const a = try ids.take();
    const b = try ids.take();
    try testing.expectEqual(@as(u32, 1), a);
    try testing.expectEqual(@as(u32, 2), b);

    try ids.retire(a);
    // Still quarantined: a fresh id, never 1.
    try testing.expectEqual(@as(u32, 3), try ids.take());

    try ids.releaseQuarantine();
    try testing.expectEqual(a, try ids.take());
}
