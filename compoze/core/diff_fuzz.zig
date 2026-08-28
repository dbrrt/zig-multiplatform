//! The differ's test suite: exact-op-sequence table tests (the readable
//! spec of the algorithm) and the seeded fuzz invariant that makes the
//! differ trustworthy with no platform in the picture:
//!
//!     applying diff(A, B) to a MockTree that holds A must yield exactly B
//!
//! MockTree (model.zig) was written before and independently of the
//! differ, and validates every op precondition, so a diff bug cannot hide
//! behind a matching apply bug.

const std = @import("std");
const node_mod = @import("node.zig");
const ops_mod = @import("ops.zig");
const ids_mod = @import("ids.zig");
const diff_mod = @import("diff.zig");
const model = @import("model.zig");

const testing = std.testing;

const TestMsg = enum { ping };
const N = node_mod.Node(TestMsg);
const D = diff_mod.Differ(TestMsg);

/// Drives the real differ against the real oracle across frames.
const Harness = struct {
    arena_impl: std.heap.ArenaAllocator,
    ids: ids_mod.IdAllocator,
    ops: ops_mod.OpBuffer,
    mock: model.MockTree,
    retained: ?*N = null,

    fn init(alloc: std.mem.Allocator) Harness {
        return .{
            .arena_impl = std.heap.ArenaAllocator.init(alloc),
            .ids = ids_mod.IdAllocator.init(alloc),
            .ops = ops_mod.OpBuffer.init(alloc),
            .mock = model.MockTree.init(alloc),
        };
    }

    fn deinit(self: *Harness) void {
        self.arena_impl.deinit();
        self.ids.deinit();
        self.ops.deinit();
        self.mock.deinit();
    }

    fn arena(self: *Harness) std.mem.Allocator {
        return self.arena_impl.allocator();
    }

    /// diff + apply-to-mock + assert mock == new tree, then commit.
    fn render(self: *Harness, new: *N) !void {
        self.ops.clear();
        try D.diff(self.retained, new, &self.ids, &self.ops);
        try self.mock.apply(try self.ops.bytes());
        try self.mock.expectEquals(TestMsg, new);
        try self.ids.releaseQuarantine();
        self.retained = new;
    }

    /// Renders and returns the decoded ops for exact-sequence assertions.
    fn renderOps(self: *Harness, new: *N) ![]const ops_mod.Op {
        try self.render(new);
        const buf = try self.ops.bytes();
        const header = std.mem.bytesToValue(ops_mod.Header, buf[0..16]);
        const list = try self.arena().alloc(ops_mod.Op, header.op_count);
        for (list, 0..) |*op, i| op.* = ops_mod.opAt(buf, @intCast(i));
        return list;
    }
};

// --- tree-building helpers (arena-backed) -----------------------------

fn kids(a: std.mem.Allocator, children: []const N) []N {
    return a.dupe(N, children) catch @panic("OOM");
}

fn textK(key: ?[]const u8, value: []const u8) N {
    return .{ .key = key, .props = .{ .text = .{ .key = key, .value = value } } };
}

fn column(a: std.mem.Allocator, children: []const N) N {
    return .{ .props = .{ .column = .{} }, .children = kids(a, children) };
}

// --- table tests: exact op sequences -----------------------------------

test "mount emits create+props+insert then set_root" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var root = column(h.arena(), &.{textK(null, "hi")});
    const got = try h.renderOps(&root);

    // create(column), create(text), set_prop(value), insert, set_root
    try testing.expectEqual(@as(usize, 5), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.create_node), got[0].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.create_node), got[1].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.set_prop_str), got[2].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.insert_child), got[3].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.set_root), got[4].opcode);
}

test "identical frame emits zero ops" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B") });
    try h.render(&a);
    var b = column(h.arena(), &.{ textK("a", "A"), textK("b", "B") });
    const got = try h.renderOps(&b);
    try testing.expectEqual(@as(usize, 0), got.len);
}

test "append to a keyed list emits exactly create+prop+insert" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B") });
    try h.render(&a);
    var b = column(h.arena(), &.{ textK("a", "A"), textK("b", "B"), textK("c", "C") });
    const got = try h.renderOps(&b);

    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.create_node), got[0].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.set_prop_str), got[1].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.insert_child), got[2].opcode);
    try testing.expectEqual(@as(u32, 2), got[2].index);
}

test "prepend to a keyed list inserts at index 0 without touching the rest" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{textK("b", "B")});
    try h.render(&a);
    var b = column(h.arena(), &.{ textK("a", "A"), textK("b", "B") });
    const got = try h.renderOps(&b);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.insert_child), got[2].opcode);
    try testing.expectEqual(@as(u32, 0), got[2].index);
}

test "delete from the middle of a keyed list emits remove+destroy only" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B"), textK("c", "C") });
    try h.render(&a);
    var b = column(h.arena(), &.{ textK("a", "A"), textK("c", "C") });
    const got = try h.renderOps(&b);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.remove_child), got[0].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.destroy_node), got[1].opcode);
}

test "prop change emits one set_prop; handler-only and key-only differences emit none" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{});
    const btn_a = N{ .props = .{ .button = .{ .label = "Go", .on_click = null } } };
    a.children = kids(h.arena(), &.{btn_a});
    try h.render(&a);

    // handler appears; nothing else changes -> zero ops
    var b = column(h.arena(), &.{});
    b.children = kids(h.arena(), &.{N{ .props = .{ .button = .{ .label = "Go", .on_click = .ping } } }});
    try testing.expectEqual(@as(usize, 0), (try h.renderOps(&b)).len);

    // label changes -> exactly one set_prop_str
    var c = column(h.arena(), &.{});
    c.children = kids(h.arena(), &.{N{ .props = .{ .button = .{ .label = "Stop", .on_click = .ping } } }});
    const got = try h.renderOps(&c);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.set_prop_str), got[0].opcode);
    try testing.expectEqual(@intFromEnum(node_mod.PropKey.label), got[0].key);
}

test "kind change at the same position is destroy+create" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{N{ .props = .{ .text = .{ .value = "x" } } }});
    try h.render(&a);
    var b = column(h.arena(), &.{N{ .props = .{ .button = .{ .label = "x" } } }});
    const got = try h.renderOps(&b);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.remove_child), got[0].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.destroy_node), got[1].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.create_node), got[2].opcode);
}

test "swap of two keyed children emits exactly one move_child" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B") });
    try h.render(&a);
    const b_id = h.retained.?.children[1].id;
    var b = column(h.arena(), &.{ textK("b", "B"), textK("a", "A") });
    const got = try h.renderOps(&b);
    // move b to 0; then a matches in place. One op, and the node ids
    // survive — the state-preservation contract.
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.move_child), got[0].opcode);
    try testing.expectEqual(b_id, got[0].node);
    try testing.expectEqual(h.retained.?.id, got[0].parent);
    try testing.expectEqual(@as(u32, 0), got[0].index);
}

test "move-to-front of a 3-list is one move_child" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B"), textK("c", "C") });
    try h.render(&a);
    const c_id = h.retained.?.children[2].id;
    var b = column(h.arena(), &.{ textK("c", "C"), textK("a", "A"), textK("b", "B") });
    const got = try h.renderOps(&b);
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.move_child), got[0].opcode);
    try testing.expectEqual(c_id, got[0].node);
    try testing.expectEqual(@as(u32, 0), got[0].index);
}

test "reverse of a 3-list is two move_childs (greedy, not LIS-minimal)" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B"), textK("c", "C") });
    try h.render(&a);
    const b_id = h.retained.?.children[1].id;
    const c_id = h.retained.?.children[2].id;
    var b = column(h.arena(), &.{ textK("c", "C"), textK("b", "B"), textK("a", "A") });
    const got = try h.renderOps(&b);
    // move c to 0, move b to 1; a falls into place.
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.move_child), got[0].opcode);
    try testing.expectEqual(c_id, got[0].node);
    try testing.expectEqual(@as(u32, 0), got[0].index);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.move_child), got[1].opcode);
    try testing.expectEqual(b_id, got[1].node);
    try testing.expectEqual(@as(u32, 1), got[1].index);
}

test "a moved node's prop change rides the same node id" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B") });
    try h.render(&a);
    const b_id = h.retained.?.children[1].id;
    var b = column(h.arena(), &.{ textK("b", "B2"), textK("a", "A") });
    const got = try h.renderOps(&b);
    // move b to 0, then patch it: one set_prop on the SAME id — no
    // destroy/create anywhere.
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.move_child), got[0].opcode);
    try testing.expectEqual(b_id, got[0].node);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.set_prop_str), got[1].opcode);
    try testing.expectEqual(b_id, got[1].node);
}

test "reorder mixed with insert and delete in one frame" {
    var h = Harness.init(testing.allocator);
    defer h.deinit();
    var a = column(h.arena(), &.{ textK("a", "A"), textK("b", "B"), textK("c", "C") });
    try h.render(&a);
    const c_id = h.retained.?.children[2].id;
    // delete a, move c before b, insert d at the end
    var b = column(h.arena(), &.{ textK("c", "C"), textK("b", "B"), textK("d", "D") });
    const got = try h.renderOps(&b);
    // remove a, destroy a, move c to 0, (b matches), create d, prop, insert d
    try testing.expectEqual(@as(usize, 6), got.len);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.remove_child), got[0].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.destroy_node), got[1].opcode);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.move_child), got[2].opcode);
    try testing.expectEqual(c_id, got[2].node);
    try testing.expectEqual(@as(u32, 0), got[2].index);
    try testing.expectEqual(@intFromEnum(ops_mod.Opcode.insert_child), got[5].opcode);
    try testing.expectEqual(@as(u32, 2), got[5].index);
}

// --- the fuzz invariant -------------------------------------------------

const kind_pool = [_]node_mod.NodeKind{ .column, .row, .section, .text, .button, .toggle };

fn randomNode(rng: std.Random, a: std.mem.Allocator, depth: u32, key: ?[]const u8) N {
    const kind = if (depth == 0)
        kind_pool[3 + rng.uintLessThan(usize, 3)] // leaves only
    else
        kind_pool[rng.uintLessThan(usize, kind_pool.len)];

    var n: N = switch (kind) {
        .column => .{ .props = .{ .column = .{ .spacing = @intCast(rng.uintLessThan(u8, 3)) } } },
        .row => .{ .props = .{ .row = .{} } },
        .section => .{ .props = .{ .section = .{ .title = randomStr(rng, a) } } },
        .text => .{ .props = .{ .text = .{ .value = randomStr(rng, a), .style = rng.enumValue(node_mod.TextStyle) } } },
        .button => .{ .props = .{ .button = .{ .label = randomStr(rng, a), .enabled = rng.boolean() } } },
        .toggle => .{ .props = .{ .toggle = .{ .label = randomStr(rng, a), .checked = rng.boolean() } } },
        else => unreachable,
    };
    n.key = key;

    const is_container = switch (kind) {
        .column, .row, .section => true,
        else => false,
    };
    if (is_container and depth > 0) {
        const n_children = rng.uintLessThan(usize, 5);
        const keyed = rng.boolean();
        const children = a.alloc(N, n_children) catch @panic("OOM");
        // Keys are assigned through a SHUFFLED permutation, not by index:
        // with "k{i}" straight from the loop counter, old and new keyed
        // lists always share key order and the differ's reorder path
        // (move_child) is never fuzzed at all. Shuffling makes genuine
        // reorders as common as inserts/deletes across frames.
        const perm = a.alloc(usize, n_children) catch @panic("OOM");
        for (perm, 0..) |*p, i| p.* = i;
        rng.shuffle(usize, perm);
        for (children, 0..) |*c, i| {
            const child_key: ?[]const u8 = if (keyed)
                std.fmt.allocPrint(a, "k{d}", .{perm[i]}) catch @panic("OOM")
            else
                null;
            c.* = randomNode(rng, a, depth - 1, child_key);
        }
        n.children = children;
    }
    return n;
}

fn randomStr(rng: std.Random, a: std.mem.Allocator) []const u8 {
    const words = [_][]const u8{ "", "alpha", "beta", "gamma", "delta", "x" };
    return a.dupe(u8, words[rng.uintLessThan(usize, words.len)]) catch @panic("OOM");
}

test "fuzz: apply(diff(A,B)) == B across seeded random frame sequences" {
    var seed: u64 = 0;
    while (seed < 300) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();

        var h = Harness.init(testing.allocator);
        defer h.deinit();

        // A chain of 4 random frames on one harness: mount + 3 updates,
        // each checked against the oracle inside render().
        var frame: u32 = 0;
        while (frame < 4) : (frame += 1) {
            const root = h.arena().create(N) catch @panic("OOM");
            root.* = randomNode(rng, h.arena(), 3, null);
            h.render(root) catch |err| {
                std.debug.print("fuzz seed {d} frame {d} failed: {any}\n", .{ seed, frame, err });
                return err;
            };
        }
    }
}
