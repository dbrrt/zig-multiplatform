//! The builder surface an app's `view` function uses. Every builder
//! deep-copies its string props, its key, and its children slice into the
//! frame arena — which is what makes `&.{ ... }` child literals and
//! state-borrowed strings safe: an array literal in a nested expression
//! dies with the enclosing block, and app state may be freed or realloc'd
//! between frames, but the retained tree must survive until the NEXT
//! frame's diff reads it. (This is the same bug class as ledger.zig's old
//! addPerson storing caller slices — see that file's comment.)
//!
//! Builders never fail: allocation failure panics, exactly as ledger.zig's
//! `catch @panic("OOM")` does. Dead simple over graceful.

const std = @import("std");
const node_mod = @import("node.zig");

pub fn Ctx(comptime Msg: type) type {
    const P = node_mod.Props(Msg);
    return struct {
        const Self = @This();
        pub const N = node_mod.Node(Msg);

        arena: std.mem.Allocator,

        pub fn init(arena: std.mem.Allocator) Self {
            return .{ .arena = arena };
        }

        fn own(self: *Self, s: []const u8) []const u8 {
            return self.arena.dupe(u8, s) catch @panic("OOM");
        }

        fn make(self: *Self, props: P, children: []const N) N {
            switch (props) {
                inline else => |p, tag| {
                    var copy = p;
                    inline for (@typeInfo(@TypeOf(p)).@"struct".fields) |f| {
                        switch (comptime node_mod.classifyField(Msg, f.type, f.name)) {
                            .str => @field(copy, f.name) = self.own(@field(p, f.name)),
                            .identity => if (@field(p, f.name)) |k| {
                                @field(copy, f.name) = self.own(k);
                            },
                            else => {},
                        }
                    }
                    return .{
                        .key = copy.key,
                        .props = @unionInit(P, @tagName(tag), copy),
                        .children = self.arena.dupe(N, children) catch @panic("OOM"),
                    };
                },
            }
        }

        // containers
        pub fn column(self: *Self, p: P.Stack, children: []const N) N {
            return self.make(.{ .column = p }, children);
        }
        pub fn row(self: *Self, p: P.Stack, children: []const N) N {
            return self.make(.{ .row = p }, children);
        }
        pub fn scroll(self: *Self, p: @FieldType(P, "scroll"), children: []const N) N {
            return self.make(.{ .scroll = p }, children);
        }
        pub fn section(self: *Self, p: @FieldType(P, "section"), children: []const N) N {
            return self.make(.{ .section = p }, children);
        }
        pub fn select(self: *Self, p: @FieldType(P, "select"), options: []const N) N {
            return self.make(.{ .select = p }, options);
        }

        // leaves: no children parameter at all — a compile-time guarantee
        pub fn text(self: *Self, p: @FieldType(P, "text")) N {
            return self.make(.{ .text = p }, &.{});
        }
        pub fn button(self: *Self, p: @FieldType(P, "button")) N {
            return self.make(.{ .button = p }, &.{});
        }
        pub fn field(self: *Self, p: @FieldType(P, "text_field")) N {
            return self.make(.{ .text_field = p }, &.{});
        }
        pub fn toggle(self: *Self, p: @FieldType(P, "toggle")) N {
            return self.make(.{ .toggle = p }, &.{});
        }
        pub fn option(self: *Self, p: @FieldType(P, "option")) N {
            return self.make(.{ .option = p }, &.{});
        }

        /// N uninitialized child slots for building lists in a loop; the
        /// slice is arena memory, so it goes straight into a container
        /// builder (which will copy it once more — cheap, and uniform).
        pub fn slots(self: *Self, n: usize) []N {
            return self.arena.alloc(N, n) catch @panic("OOM");
        }

        /// Arena-backed formatting for labels built from state.
        pub fn fmt(self: *Self, comptime f: []const u8, args: anytype) []const u8 {
            return std.fmt.allocPrint(self.arena, f, args) catch @panic("OOM");
        }
    };
}

const testing = std.testing;

test "builders deep-copy strings, keys, and children into the arena" {
    const TestMsg = enum { ping };
    var arena_impl = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_impl.deinit();
    var c = Ctx(TestMsg).init(arena_impl.allocator());

    var transient = "hello".*; // mutable buffer we scribble over below
    const n = c.column(.{}, &.{
        c.text(.{ .key = "k1", .value = &transient }),
        c.button(.{ .label = "Go", .on_click = .ping }),
    });
    @memset(&transient, 'x');

    try testing.expectEqual(@as(usize, 2), n.children.len);
    try testing.expectEqualStrings("hello", n.children[0].props.text.value);
    try testing.expectEqualStrings("k1", n.children[0].key.?);
    try testing.expectEqualStrings("Go", n.children[1].props.button.label);
    try testing.expectEqual(TestMsg.ping, n.children[1].props.button.on_click.?);
}
