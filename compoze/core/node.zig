//! The node model: a closed 10-kind vocabulary (exactly the set the
//! hand-written GTK4 and SwiftUI ledger UIs already share 1:1), per-kind
//! prop structs in a tagged union so a typo'd prop is a compile error, and
//! comptime field maps so the differ and encoder have zero per-kind code.
//!
//! Three deliberate resolutions of platform divergences, decided here so
//! they never reach the wire:
//!  - there is no error_text kind: it is `text` with `.style = .err`, and
//!    the closed TextStyle enum is the entire styling surface (GTK maps it
//!    to a CSS class, SwiftUI to a foregroundStyle);
//!  - there is no numeric-input kind: it is `text_field` with
//!    `.keyboard = .decimal` and the app parses (GtkSpinButton's
//!    range/step/commit model has no SwiftUI counterpart);
//!  - `select` takes `option` CHILDREN, not an options-list prop, so
//!    options get keys/diffing for free — and selection crosses the wire
//!    as a stable `option_id` string, never an index (GtkDropDown is
//!    index-based, an adapter concern; indexes break on reorder).

const std = @import("std");

/// Wire-stable, append-only: a host decoder switches on these numbers, so
/// values are never reused or reordered — only appended.
pub const NodeKind = enum(u16) {
    column = 0,
    row = 1,
    scroll = 2,
    section = 3,
    text = 4,
    button = 5,
    text_field = 6,
    toggle = 7,
    select = 8,
    option = 9,
};

/// Also wire-stable and append-only. One global namespace so the wire
/// carries a single u16.
pub const PropKey = enum(u16) {
    label = 1,
    value = 2,
    placeholder = 3,
    title = 4,
    checked = 5,
    enabled = 6,
    selected_id = 7,
    option_id = 8,
    spacing = 9,
    keyboard = 10,
    style = 11,
    padding = 12, // int: column, row — inset around the whole stack
    tone = 13, // int: button — semantic emphasis, see Tone
};

/// `muted` (4) appended in abi v2 — enum values on an existing key are
/// append-only like everything else on the wire.
pub const TextStyle = enum(i64) { body = 0, heading = 1, mono = 2, err = 3, muted = 4 };
pub const Keyboard = enum(i64) { text = 0, decimal = 1, integer = 2 };

/// A button's semantic emphasis — a token, not a color: GTK maps it to
/// the suggested-action/destructive-action CSS classes, the DOM to
/// cz-primary/cz-destructive, UIKit to borderedProminent/tinted-red
/// configurations. Three values only: the set every target platform has
/// a native idiom for. Raw colors stay out of the vocabulary on purpose.
pub const Tone = enum(i64) { normal = 0, primary = 1, destructive = 2 };

/// Stable identity among siblings; null = positional. Within one parent,
/// either every child has a key or none does (asserted by the differ).
pub const Key = ?[]const u8;

pub fn Props(comptime Msg: type) type {
    return union(NodeKind) {
        column: Stack,
        row: Stack,
        scroll: struct { key: Key = null },
        section: struct { key: Key = null, title: []const u8 = "" },
        text: struct { key: Key = null, value: []const u8 = "", style: TextStyle = .body },
        button: struct { key: Key = null, label: []const u8 = "", enabled: bool = true, tone: Tone = .normal, on_click: ?Msg = null },
        text_field: struct {
            key: Key = null,
            value: []const u8 = "",
            placeholder: []const u8 = "",
            keyboard: Keyboard = .text,
            enabled: bool = true,
            on_change: ?Msg = null,
            on_submit: ?Msg = null,
        },
        toggle: struct { key: Key = null, label: []const u8 = "", checked: bool = false, enabled: bool = true, on_toggle: ?Msg = null },
        select: struct { key: Key = null, selected_id: []const u8 = "", enabled: bool = true, on_select: ?Msg = null },
        option: struct { key: Key = null, option_id: []const u8 = "", label: []const u8 = "" },

        pub const Stack = struct { key: Key = null, spacing: i64 = 6, padding: i64 = 0 };
    };
}

pub fn Node(comptime Msg: type) type {
    return struct {
        const Self = @This();
        key: Key = null,
        props: Props(Msg),
        children: []Self = &.{},
        /// OUT-field: written by the differ when the node is committed to
        /// the retained tree; 0 means "not yet committed". Apps and
        /// builders never touch it.
        id: u32 = 0,

        pub fn kind(self: *const Self) NodeKind {
            return std.meta.activeTag(self.props);
        }
    };
}

/// How one prop field crosses the wire (or doesn't).
pub const FieldClass = union(enum) {
    str: PropKey,
    int: PropKey, // ints and int-backed enums, via @intFromEnum
    boolean: PropKey,
    identity, // `key` — diff matching, never a prop op
    handler, // `?Msg` — never crosses the wire
};

/// The comptime map from a prop field to its wire class. An unmapped
/// field is a compile error here, which is the guarantee that a future
/// vocabulary addition cannot silently fail to cross the wire.
pub fn classifyField(comptime Msg: type, comptime T: type, comptime name: []const u8) FieldClass {
    if (comptime std.mem.eql(u8, name, "key")) return .identity;
    if (T == ?Msg) return .handler;
    const pk = comptime blk: {
        for (@typeInfo(PropKey).@"enum".fields) |f| {
            if (std.mem.eql(u8, f.name, name)) break :blk @field(PropKey, f.name);
        }
        @compileError("compoze prop field '" ++ name ++ "' has no PropKey — append one (wire values are append-only)");
    };
    return switch (@typeInfo(T)) {
        .pointer => .{ .str = pk }, // []const u8
        .bool => .{ .boolean = pk },
        .int => .{ .int = pk },
        .@"enum" => .{ .int = pk },
        else => @compileError("compoze prop field '" ++ name ++ "' has unsupported type " ++ @typeName(T)),
    };
}

/// Reads a prop's wire value as i64 (ints, enums, bools).
pub fn intValue(v: anytype) i64 {
    return switch (@typeInfo(@TypeOf(v))) {
        .int => @intCast(v),
        .@"enum" => @intFromEnum(v),
        .bool => @intFromBool(v),
        else => unreachable,
    };
}

const testing = std.testing;
const TestMsg = enum { ping };

test "every wire prop field of every kind classifies at comptime" {
    // The assertions here are the @compileErrors in classifyField: if any
    // field is unmapped or has an unsupported type, this test does not
    // compile. The runtime expectations just keep the loop from being
    // optimized into nothing.
    comptime var n_handlers: usize = 0;
    comptime var n_wire: usize = 0;
    inline for (@typeInfo(Props(TestMsg)).@"union".fields) |variant| {
        inline for (@typeInfo(variant.type).@"struct".fields) |f| {
            switch (comptime classifyField(TestMsg, f.type, f.name)) {
                .handler => n_handlers += 1,
                .identity => {},
                else => n_wire += 1,
            }
        }
    }
    try testing.expect(n_handlers == 5); // on_click, on_change, on_submit, on_toggle, on_select
    // 21: Stack's fields count twice (column AND row are Stack), so
    // padding contributes 2; tone contributes 1 (button only).
    try testing.expect(n_wire == 21);
}
