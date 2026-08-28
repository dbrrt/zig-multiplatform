//! MockTree: the test oracle. An in-memory host that applies encoded op
//! buffers exactly the way a real adapter would — and, unlike a real
//! adapter, VALIDATES every precondition and reports a violation as an
//! error instead of tolerating it. It is written independently of the
//! differ (and was written first) so the two cannot share a bug: the
//! invariant test "apply(diff(A,B)) onto A yields exactly B" only means
//! something if the applier is not shaped by the differ.

const std = @import("std");
const ops = @import("ops.zig");
const node_mod = @import("node.zig");
const NodeKind = node_mod.NodeKind;
const PropKey = node_mod.PropKey;

pub const ApplyError = error{
    BadMagic,
    UnknownOpcode,
    UnknownNode,
    LiveIdReused,
    BadIndex,
    AlreadyAttached,
    NotAChild,
    DestroyWhileAttached,
    StringOutOfRange,
    OutOfMemory,
};

pub const MockNode = struct {
    kind: NodeKind,
    str_props: std.AutoHashMapUnmanaged(PropKey, []u8) = .empty,
    int_props: std.AutoHashMapUnmanaged(PropKey, i64) = .empty,
    children: std.ArrayListUnmanaged(u32) = .empty,
    parent: u32 = 0, // 0 = detached
};

pub const MockTree = struct {
    alloc: std.mem.Allocator,
    nodes: std.AutoHashMapUnmanaged(u32, MockNode) = .empty,
    root: u32 = 0,

    pub fn init(alloc: std.mem.Allocator) MockTree {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *MockTree) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |n| self.freeNode(n);
        self.nodes.deinit(self.alloc);
    }

    fn freeNode(self: *MockTree, n: *MockNode) void {
        var sit = n.str_props.valueIterator();
        while (sit.next()) |s| self.alloc.free(s.*);
        n.str_props.deinit(self.alloc);
        n.int_props.deinit(self.alloc);
        n.children.deinit(self.alloc);
    }

    fn get(self: *MockTree, id: u32) ApplyError!*MockNode {
        return self.nodes.getPtr(id) orelse error.UnknownNode;
    }

    /// Applies one encoded buffer, validating every op.
    pub fn apply(self: *MockTree, buf: []const u8) ApplyError!void {
        if (buf.len < 16) return error.BadMagic;
        const header = std.mem.bytesToValue(ops.Header, buf[0..16]);
        if (header.magic != ops.magic) return error.BadMagic;
        var i: u32 = 0;
        while (i < header.op_count) : (i += 1) {
            const op = ops.opAt(buf, i);
            switch (op.opcode) {
                @intFromEnum(ops.Opcode.create_node) => {
                    if (self.nodes.contains(op.node)) return error.LiveIdReused;
                    try self.nodes.put(self.alloc, op.node, .{ .kind = @enumFromInt(op.key) });
                },
                @intFromEnum(ops.Opcode.destroy_node) => {
                    const n = try self.get(op.node);
                    if (n.parent != 0 or self.root == op.node) return error.DestroyWhileAttached;
                    self.destroyRecursive(op.node);
                },
                @intFromEnum(ops.Opcode.insert_child) => {
                    const child = try self.get(op.node);
                    if (child.parent != 0) return error.AlreadyAttached;
                    const parent = try self.get(op.parent);
                    if (op.index > parent.children.items.len) return error.BadIndex;
                    try parent.children.insert(self.alloc, op.index, op.node);
                    child.parent = op.parent;
                },
                @intFromEnum(ops.Opcode.remove_child) => {
                    const child = try self.get(op.node);
                    if (child.parent != op.parent) return error.NotAChild;
                    const parent = try self.get(op.parent);
                    const idx = std.mem.indexOfScalar(u32, parent.children.items, op.node) orelse return error.NotAChild;
                    _ = parent.children.orderedRemove(idx);
                    child.parent = 0;
                },
                @intFromEnum(ops.Opcode.move_child) => {
                    const child = try self.get(op.node);
                    if (child.parent != op.parent) return error.NotAChild;
                    const parent = try self.get(op.parent);
                    const idx = std.mem.indexOfScalar(u32, parent.children.items, op.node) orelse return error.NotAChild;
                    // The wire index is against the list AFTER the node's
                    // own removal, so the valid range is 0 ..= len-1 —
                    // checked BEFORE mutating, so a rejected frame leaves
                    // the mock untouched (check-then-mutate, like the
                    // other arms).
                    if (op.index >= parent.children.items.len) return error.BadIndex;
                    _ = parent.children.orderedRemove(idx);
                    try parent.children.insert(self.alloc, op.index, op.node);
                    // child.parent unchanged: move_child is same-parent only.
                },
                @intFromEnum(ops.Opcode.set_prop_str) => {
                    if (op.str_off < 16 or @as(u64, op.str_off) + op.str_len > buf.len) return error.StringOutOfRange;
                    const n = try self.get(op.node);
                    const copy = try self.alloc.dupe(u8, ops.opString(buf, op));
                    const entry = try n.str_props.getOrPut(self.alloc, @enumFromInt(op.key));
                    if (entry.found_existing) self.alloc.free(entry.value_ptr.*);
                    entry.value_ptr.* = copy;
                },
                @intFromEnum(ops.Opcode.set_prop_int), @intFromEnum(ops.Opcode.set_prop_bool) => {
                    const n = try self.get(op.node);
                    try n.int_props.put(self.alloc, @enumFromInt(op.key), op.ival);
                },
                @intFromEnum(ops.Opcode.set_root) => {
                    _ = try self.get(op.node);
                    self.root = op.node;
                },
                else => return error.UnknownOpcode,
            }
        }
    }

    fn destroyRecursive(self: *MockTree, id: u32) void {
        var n = self.nodes.fetchRemove(id).?.value;
        for (n.children.items) |child_id| {
            // detach first so the recursive destroy's attached-check passes
            if (self.nodes.getPtr(child_id)) |c| c.parent = 0;
            self.destroyRecursive(child_id);
        }
        self.freeNode(&n);
    }

    /// Structural equality against a compoze tree: kinds, wire prop values
    /// (defaults included — a prop absent in the mock must equal the
    /// variant struct's default), child order, and node ids.
    pub fn expectEquals(self: *MockTree, comptime Msg: type, expected: *const node_mod.Node(Msg)) !void {
        if (self.root == 0) return error.TestExpectedEqual;
        try self.expectNode(Msg, self.root, expected);
    }

    fn expectNode(self: *MockTree, comptime Msg: type, id: u32, expected: *const node_mod.Node(Msg)) !void {
        const t = std.testing;
        try t.expectEqual(expected.id, id);
        const actual = self.nodes.getPtr(id) orelse return error.TestExpectedEqual;
        try t.expectEqual(expected.kind(), actual.kind);

        switch (expected.props) {
            inline else => |p| {
                const P = @TypeOf(p);
                const defaults: P = .{};
                inline for (@typeInfo(P).@"struct".fields) |f| {
                    switch (comptime node_mod.classifyField(Msg, f.type, f.name)) {
                        .identity, .handler => {},
                        .str => |pk| {
                            const want = @field(p, f.name);
                            const got = actual.str_props.get(pk) orelse @field(defaults, f.name);
                            try t.expectEqualStrings(want, got);
                        },
                        .int, .boolean => |pk| {
                            const want = node_mod.intValue(@field(p, f.name));
                            const got = actual.int_props.get(pk) orelse node_mod.intValue(@field(defaults, f.name));
                            try t.expectEqual(want, got);
                        },
                    }
                }
            },
        }

        try t.expectEqual(expected.children.len, actual.children.items.len);
        // Child ids are read out first: expectNode recurses and may grow the
        // node map... it doesn't (expect only reads), but keep it robust.
        for (expected.children, 0..) |*child, i| {
            try self.expectNode(Msg, actual.children.items[i], child);
        }
    }
};

const testing = std.testing;

test "validator rejects each malformed frame it claims to reject" {
    var b = ops.OpBuffer.init(testing.allocator);
    defer b.deinit();

    // live id reuse
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.createNode(1, 0);
        try testing.expectError(error.LiveIdReused, m.apply(try b.bytes()));
    }
    // insert with a bad index
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.createNode(2, 4);
        try b.insertChild(1, 2, 5);
        try testing.expectError(error.BadIndex, m.apply(try b.bytes()));
    }
    // insert a node that is already attached
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.createNode(2, 0);
        try b.createNode(3, 4);
        try b.insertChild(1, 3, 0);
        try b.insertChild(2, 3, 0);
        try testing.expectError(error.AlreadyAttached, m.apply(try b.bytes()));
    }
    // destroy while attached
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.createNode(2, 4);
        try b.insertChild(1, 2, 0);
        try b.destroyNode(2);
        try testing.expectError(error.DestroyWhileAttached, m.apply(try b.bytes()));
    }
    // set_prop on an unknown node
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.setPropInt(9, 6, 1);
        try testing.expectError(error.UnknownNode, m.apply(try b.bytes()));
    }
    // remove_child with the wrong parent
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.createNode(2, 0);
        try b.createNode(3, 4);
        try b.insertChild(1, 3, 0);
        try b.removeChild(2, 3);
        try testing.expectError(error.NotAChild, m.apply(try b.bytes()));
    }
    // move_child of an unknown node
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.moveChild(1, 9, 0);
        try testing.expectError(error.UnknownNode, m.apply(try b.bytes()));
    }
    // move_child with the wrong parent (cross-parent moves are a
    // protocol violation: move_child is same-parent only)
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.createNode(2, 0);
        try b.createNode(3, 4);
        try b.insertChild(1, 3, 0);
        try b.moveChild(2, 3, 0);
        try testing.expectError(error.NotAChild, m.apply(try b.bytes()));
    }
    // move_child with index == len: the wire index is post-removal, so
    // the valid range is 0 ..= len-1
    {
        var m = MockTree.init(testing.allocator);
        defer m.deinit();
        b.clear();
        try b.createNode(1, 0);
        try b.createNode(2, 4);
        try b.createNode(3, 4);
        try b.insertChild(1, 2, 0);
        try b.insertChild(1, 3, 1);
        try b.moveChild(1, 3, 2);
        try testing.expectError(error.BadIndex, m.apply(try b.bytes()));
    }
}

test "move_child reorders in place and keeps the node record" {
    var m = MockTree.init(testing.allocator);
    defer m.deinit();
    var b = ops.OpBuffer.init(testing.allocator);
    defer b.deinit();

    try b.createNode(1, @intFromEnum(NodeKind.column));
    try b.createNode(2, @intFromEnum(NodeKind.text));
    try b.setPropStr(2, @intFromEnum(PropKey.value), "a");
    try b.createNode(3, @intFromEnum(NodeKind.text));
    try b.setPropStr(3, @intFromEnum(PropKey.value), "b");
    try b.createNode(4, @intFromEnum(NodeKind.text));
    try b.setPropStr(4, @intFromEnum(PropKey.value), "c");
    try b.insertChild(1, 2, 0);
    try b.insertChild(1, 3, 1);
    try b.insertChild(1, 4, 2);
    try b.setRoot(1);
    try m.apply(try b.bytes());

    // [a,b,c] -> move c to the front -> [c,a,b]
    b.clear();
    try b.moveChild(1, 4, 0);
    try m.apply(try b.bytes());

    const root = m.nodes.getPtr(1).?;
    try testing.expectEqualSlices(u32, &.{ 4, 2, 3 }, root.children.items);
    // The moved node's record (its props, its identity) survived — the
    // whole point of move_child vs remove+insert.
    try testing.expectEqualStrings("c", m.nodes.getPtr(4).?.str_props.get(.value).?);
    try testing.expectEqual(@as(u32, 1), m.nodes.getPtr(4).?.parent);
}

test "a well-formed frame builds the expected structure" {
    var m = MockTree.init(testing.allocator);
    defer m.deinit();
    var b = ops.OpBuffer.init(testing.allocator);
    defer b.deinit();

    try b.createNode(1, @intFromEnum(NodeKind.column));
    try b.createNode(2, @intFromEnum(NodeKind.text));
    try b.setPropStr(2, @intFromEnum(PropKey.value), "hello");
    try b.insertChild(1, 2, 0);
    try b.setRoot(1);
    try m.apply(try b.bytes());

    try testing.expectEqual(@as(u32, 1), m.root);
    const root = m.nodes.getPtr(1).?;
    try testing.expectEqual(@as(usize, 1), root.children.items.len);
    const child = m.nodes.getPtr(2).?;
    try testing.expectEqualStrings("hello", child.str_props.get(.value).?);

    // remove + destroy round-trip
    b.clear();
    try b.removeChild(1, 2);
    try b.destroyNode(2);
    try m.apply(try b.bytes());
    try testing.expectEqual(@as(usize, 0), root.children.items.len);
    try testing.expect(!m.nodes.contains(2));
}
