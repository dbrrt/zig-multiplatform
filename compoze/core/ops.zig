//! The mutation wire protocol: the ONLY thing that crosses from compoze to
//! a host. One buffer per drain: a 16-byte header, then `op_count` 32-byte
//! op records, then a UTF-8 string blob addressed by (str_off, str_len)
//! measured from the START of the buffer. Strings are not NUL-terminated.
//!
//! The one rule that makes this protocol dead simple to consume: **no
//! pointers, no usize, no C-ABI enums — only fixed-width little-endian
//! integers.** The repo has already shipped a real bug from a wire struct
//! whose layout differed between wasm32 (4-byte pointers) and the host
//! (8-byte) — see the doc comment on `zmp_handle` in zmp_abi.h. An op
//! record with only fixed-width fields is byte-identical on every target,
//! so the C header, the JS DataView decoder, and this encoder share one
//! offset table, and that bug class is closed by construction. The
//! comptime asserts below fire on every compilation of this module,
//! including the wasm32-freestanding build.

const std = @import("std");

pub const Opcode = enum(u16) {
    create_node = 1, // node, key = NodeKind
    destroy_node = 2, // node; RECURSIVE: the host drops the whole subtree
    insert_child = 3, // parent, node, index (into the host's list as of this point in the stream)
    remove_child = 4, // parent, node
    set_prop_str = 5, // node, key, str_off/str_len
    set_prop_int = 6, // node, key, ival
    set_prop_bool = 7, // node, key, ival in {0,1}
    set_root = 8, // node: the host attaches it to its window/root container
    // move_child (abi v2): detach `node` from its current position in
    // `parent`'s child list and re-insert it at `index`, where `index` is
    // interpreted against the list AFTER the removal. Same-parent only —
    // the differ matches keyed children per parent, so a cross-parent
    // move can never be wanted, and restricting the op keeps every
    // adapter's implementation one vector splice plus one native reorder
    // call. The host MUST keep the same native widget instance: that
    // identity preservation (focus, caret, scroll position) is the entire
    // contract of this op vs remove+insert.
    move_child = 11,
    _,
};

/// 32 bytes, every field naturally aligned, every field fixed-width.
pub const Op = extern struct {
    opcode: u16, //  0
    key: u16, //  2  PropKey; NodeKind for create_node; else 0
    node: u32, //  4
    parent: u32, //  8  insert_child/remove_child/move_child only
    index: u32, // 12  insert_child/move_child only
    ival: i64, // 16  set_prop_int / set_prop_bool (0|1)
    str_off: u32, // 24  from buffer start; set_prop_str only
    str_len: u32, // 28
};

/// 16 bytes.
pub const Header = extern struct {
    magic: u32, // 0x315A5043 = "CPZ1" little-endian
    op_count: u32,
    ops_off: u32, // always 16
    blob_off: u32, // 16 + op_count * 32
};

pub const magic: u32 = 0x315A5043;

comptime {
    if (@sizeOf(Op) != 32) @compileError("compoze Op must be 32 bytes on every target");
    if (@offsetOf(Op, "ival") != 16 or @offsetOf(Op, "str_off") != 24)
        @compileError("compoze Op layout drift");
    if (@sizeOf(Header) != 16) @compileError("compoze Header must be 16 bytes");
    if (@import("builtin").cpu.arch.endian() != .little)
        @compileError("compoze's op encoding is little-endian; a big-endian target needs a byte-swapping encoder");
}

/// Accumulates ops + strings across one or more frames (a host may
/// dispatch twice before draining), then lays them out as one contiguous
/// buffer on demand. `str_off` is stored blob-relative while building and
/// rebased to buffer-relative in `bytes()`.
pub const OpBuffer = struct {
    alloc: std.mem.Allocator,
    ops: std.ArrayListUnmanaged(Op) = .empty,
    blob: std.ArrayListUnmanaged(u8) = .empty,
    finalized: std.ArrayListUnmanaged(u8) = .empty,

    pub fn init(alloc: std.mem.Allocator) OpBuffer {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *OpBuffer) void {
        self.ops.deinit(self.alloc);
        self.blob.deinit(self.alloc);
        self.finalized.deinit(self.alloc);
    }

    /// Clears everything; the host calls this (via compoze_ops_consume)
    /// after applying a drained buffer.
    pub fn clear(self: *OpBuffer) void {
        self.ops.clearRetainingCapacity();
        self.blob.clearRetainingCapacity();
        self.finalized.clearRetainingCapacity();
    }

    pub fn count(self: *const OpBuffer) u32 {
        return @intCast(self.ops.items.len);
    }

    pub fn createNode(self: *OpBuffer, id: u32, kind: u16) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.create_node), .key = kind, .node = id, .parent = 0, .index = 0, .ival = 0, .str_off = 0, .str_len = 0 });
    }
    pub fn destroyNode(self: *OpBuffer, id: u32) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.destroy_node), .key = 0, .node = id, .parent = 0, .index = 0, .ival = 0, .str_off = 0, .str_len = 0 });
    }
    pub fn insertChild(self: *OpBuffer, parent: u32, id: u32, index: u32) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.insert_child), .key = 0, .node = id, .parent = parent, .index = index, .ival = 0, .str_off = 0, .str_len = 0 });
    }
    pub fn removeChild(self: *OpBuffer, parent: u32, id: u32) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.remove_child), .key = 0, .node = id, .parent = parent, .index = 0, .ival = 0, .str_off = 0, .str_len = 0 });
    }
    pub fn moveChild(self: *OpBuffer, parent: u32, id: u32, index: u32) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.move_child), .key = 0, .node = id, .parent = parent, .index = index, .ival = 0, .str_off = 0, .str_len = 0 });
    }
    pub fn setPropStr(self: *OpBuffer, id: u32, key: u16, s: []const u8) !void {
        const off: u32 = @intCast(self.blob.items.len);
        try self.blob.appendSlice(self.alloc, s);
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.set_prop_str), .key = key, .node = id, .parent = 0, .index = 0, .ival = 0, .str_off = off, .str_len = @intCast(s.len) });
    }
    pub fn setPropInt(self: *OpBuffer, id: u32, key: u16, v: i64) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.set_prop_int), .key = key, .node = id, .parent = 0, .index = 0, .ival = v, .str_off = 0, .str_len = 0 });
    }
    pub fn setPropBool(self: *OpBuffer, id: u32, key: u16, v: bool) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.set_prop_bool), .key = key, .node = id, .parent = 0, .index = 0, .ival = @intFromBool(v), .str_off = 0, .str_len = 0 });
    }
    pub fn setRoot(self: *OpBuffer, id: u32) !void {
        try self.ops.append(self.alloc, .{ .opcode = @intFromEnum(Opcode.set_root), .key = 0, .node = id, .parent = 0, .index = 0, .ival = 0, .str_off = 0, .str_len = 0 });
    }

    /// Lays out header + ops (str_off rebased) + blob. The returned slice
    /// is invalidated by ANY subsequent call on this buffer — the host
    /// contract is apply-then-consume before calling back in.
    pub fn bytes(self: *OpBuffer) ![]const u8 {
        self.finalized.clearRetainingCapacity();
        const n: u32 = @intCast(self.ops.items.len);
        const blob_off: u32 = 16 + n * 32;
        const header = Header{ .magic = magic, .op_count = n, .ops_off = 16, .blob_off = blob_off };
        try self.finalized.appendSlice(self.alloc, std.mem.asBytes(&header));
        for (self.ops.items) |op| {
            var rebased = op;
            if (op.opcode == @intFromEnum(Opcode.set_prop_str)) rebased.str_off += blob_off;
            try self.finalized.appendSlice(self.alloc, std.mem.asBytes(&rebased));
        }
        try self.finalized.appendSlice(self.alloc, self.blob.items);
        return self.finalized.items;
    }
};

/// Decodes op `i` out of a finalized buffer — the Zig mirror of what the C
/// header's compoze_op_at() and the JS DataView decoder do. Used by the
/// MockTree oracle and by tests.
pub fn opAt(buf: []const u8, i: u32) Op {
    return std.mem.bytesToValue(Op, buf[16 + i * 32 ..][0..32]);
}

pub fn opString(buf: []const u8, op: Op) []const u8 {
    return buf[op.str_off..][0..op.str_len];
}

const testing = std.testing;

test "golden bytes: a hand-built 3-op frame" {
    var b = OpBuffer.init(testing.allocator);
    defer b.deinit();
    try b.createNode(1, 4); // text
    try b.setPropStr(1, 2, "hi"); // value = "hi"
    try b.setRoot(1);

    const buf = try b.bytes();
    try testing.expectEqual(@as(usize, 16 + 3 * 32 + 2), buf.len);

    const h = std.mem.bytesToValue(Header, buf[0..16]);
    try testing.expectEqual(magic, h.magic);
    try testing.expectEqual(@as(u32, 3), h.op_count);
    try testing.expectEqual(@as(u32, 16 + 96), h.blob_off);

    const op0 = opAt(buf, 0);
    try testing.expectEqual(@intFromEnum(Opcode.create_node), op0.opcode);
    try testing.expectEqual(@as(u16, 4), op0.key);
    const op1 = opAt(buf, 1);
    try testing.expectEqual(@as(u32, 16 + 96), op1.str_off);
    try testing.expectEqualStrings("hi", opString(buf, op1));
}

test "clear resets and the buffer accumulates across pushes" {
    var b = OpBuffer.init(testing.allocator);
    defer b.deinit();
    try b.setPropStr(7, 1, "abc");
    try b.setPropStr(7, 2, "de");
    const buf = try b.bytes();
    try testing.expectEqualStrings("abc", opString(buf, opAt(buf, 0)));
    try testing.expectEqualStrings("de", opString(buf, opAt(buf, 1)));
    b.clear();
    try testing.expectEqual(@as(u32, 0), b.count());
    try testing.expectEqual(@as(usize, 16), (try b.bytes()).len);
}
