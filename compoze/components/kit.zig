//! The compoze component kit: reusable UI components as pure functions
//! over the frozen 10-kind primitive vocabulary. No new node kinds, no
//! adapter changes — which is exactly why every component here is
//! consistent across desktop (GTK4), web, and any future adapter by
//! CONSTRUCTION: a composite can only render what the primitives render,
//! and the primitives' mappings are the verified part of each adapter.
//!
//! Every component takes (c: *Ctx(Msg), args-struct) and returns a
//! Node(Msg). Strings are borrowed (the Ctx builders dupe into the frame
//! arena); handlers are ?Msg, exactly like the primitives' own.

const std = @import("std");
const compoze = @import("../compoze.zig");

pub fn Kit(comptime Msg: type) type {
    return struct {
        const C = compoze.Ctx(Msg);
        const N = compoze.Node(Msg);

        pub const Option = struct { id: []const u8, label: []const u8 };
        pub const ToggleItem = struct { id: []const u8, label: []const u8, on: bool };
        pub const Action = struct { key: []const u8, label: []const u8, enabled: bool = true, tone: compoze.Tone = .normal, msg: ?Msg = null };
        pub const Pair = struct { label: []const u8, value: []const u8 };
        /// The badge's own tone set — named apart from `compoze.Tone` (the
        /// button-emphasis wire enum) because they are different tokens
        /// mapping onto different surfaces (badge -> TextStyle).
        pub const BadgeTone = enum { neutral, err };

        /// A titled container — the section primitive given the kit's name
        /// for it, so every screen groups content the same way.
        pub fn card(c: *C, title: []const u8, children: []const N) N {
            return c.section(.{ .title = title }, children);
        }

        /// A caption above a text input.
        pub fn labeledField(c: *C, args: struct {
            key: []const u8,
            label: []const u8,
            value: []const u8 = "",
            placeholder: []const u8 = "",
            keyboard: compoze.Keyboard = .text,
            enabled: bool = true,
            on_change: ?Msg = null,
            on_submit: ?Msg = null,
        }) N {
            // The caption gets a derived key: its sibling (the control) is
            // keyed, and siblings are all-keyed or all-unkeyed.
            return c.column(.{ .spacing = 3 }, &.{
                c.text(.{ .key = c.fmt("{s}!label", .{args.key}), .value = args.label, .style = .muted }),
                c.field(.{
                    .key = args.key,
                    .value = args.value,
                    .placeholder = args.placeholder,
                    .keyboard = args.keyboard,
                    .enabled = args.enabled,
                    .on_change = args.on_change,
                    .on_submit = args.on_submit,
                }),
            });
        }

        /// A caption above a single-select built from an options slice.
        pub fn selectField(c: *C, args: struct {
            key: []const u8,
            label: []const u8,
            options: []const Option,
            selected_id: []const u8 = "",
            enabled: bool = true,
            on_select: ?Msg = null,
        }) N {
            const opts = c.slots(args.options.len);
            for (args.options, 0..) |o, i|
                opts[i] = c.option(.{ .key = o.id, .option_id = o.id, .label = o.label });
            return c.column(.{ .spacing = 3 }, &.{
                c.text(.{ .key = c.fmt("{s}!label", .{args.key}), .value = args.label, .style = .muted }),
                c.select(.{ .key = args.key, .selected_id = args.selected_id, .enabled = args.enabled, .on_select = args.on_select }, opts),
            });
        }

        /// A column of keyed toggles sharing one handler; Event.node_key
        /// says which item fired.
        pub fn toggleGroup(c: *C, args: struct {
            items: []const ToggleItem,
            enabled: bool = true,
            on_toggle: ?Msg = null,
        }) N {
            const rows = c.slots(args.items.len);
            for (args.items, 0..) |it, i|
                rows[i] = c.toggle(.{ .key = it.id, .label = it.label, .checked = it.on, .enabled = args.enabled, .on_toggle = args.on_toggle });
            return c.column(.{ .spacing = 3 }, rows);
        }

        /// A horizontal run of keyed buttons.
        pub fn buttonRow(c: *C, items: []const Action) N {
            const buttons = c.slots(items.len);
            for (items, 0..) |a, i|
                buttons[i] = c.button(.{ .key = a.key, .label = a.label, .enabled = a.enabled, .tone = a.tone, .on_click = a.msg });
            return c.row(.{}, buttons);
        }

        /// Label/value pairs, values in mono so columns of them line up.
        pub fn keyValueList(c: *C, items: []const Pair) N {
            const rows = c.slots(items.len);
            for (items, 0..) |p, i|
                rows[i] = c.row(.{ .key = p.label, .spacing = 12 }, &.{
                    c.text(.{ .value = p.label }),
                    c.text(.{ .value = p.value, .style = .mono }),
                });
            return c.column(.{ .spacing = 3 }, rows);
        }

        /// One big number with a caption under it.
        pub fn stat(c: *C, value: []const u8, caption: []const u8) N {
            return c.column(.{ .spacing = 3 }, &.{
                c.text(.{ .value = value, .style = .heading }),
                c.text(.{ .value = caption }),
            });
        }

        /// A short status marker. The kit's tones map onto the closed
        /// TextStyle surface (v0 has no color vocabulary beyond it).
        pub fn badge(c: *C, label: []const u8, tone: BadgeTone) N {
            return c.text(.{ .value = label, .style = switch (tone) {
                .neutral => .mono,
                .err => .err,
            } });
        }

        /// A list row: title left, mono detail right.
        pub fn listItem(c: *C, args: struct {
            key: []const u8,
            title: []const u8,
            detail: []const u8 = "",
        }) N {
            return c.row(.{ .key = args.key, .spacing = 12 }, &.{
                c.text(.{ .value = args.title }),
                c.text(.{ .value = args.detail, .style = .mono }),
            });
        }

        /// What an empty list says instead of nothing.
        pub fn emptyState(c: *C, message: []const u8) N {
            return c.text(.{ .value = message, .style = .mono });
        }

        /// A heading with actions beside it.
        pub fn toolbar(c: *C, title: []const u8, actions: []const Action) N {
            const children = c.slots(actions.len + 1);
            // keyed like its action siblings (all-keyed or all-unkeyed)
            children[0] = c.text(.{ .key = "!title", .value = title, .style = .heading });
            for (actions, 0..) |a, i|
                children[i + 1] = c.button(.{ .key = a.key, .label = a.label, .enabled = a.enabled, .tone = a.tone, .on_click = a.msg });
            return c.row(.{ .spacing = 12 }, children);
        }
    };
}

// --- shape tests: each component's subtree, asserted structurally --------

const testing = std.testing;
const TestMsg = enum { go };
const K = Kit(TestMsg);
const TC = compoze.Ctx(TestMsg);

fn testCtx(arena: *std.heap.ArenaAllocator) TC {
    return TC.init(arena.allocator());
}

test "labeledField: text caption above a wired field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var c = testCtx(&arena);
    const n = K.labeledField(&c, .{ .key = "name", .label = "Name", .value = "x", .on_change = .go });
    try testing.expectEqual(compoze.NodeKind.column, n.kind());
    try testing.expectEqual(@as(usize, 2), n.children.len);
    try testing.expectEqualStrings("Name", n.children[0].props.text.value);
    try testing.expectEqual(compoze.TextStyle.muted, n.children[0].props.text.style);
    try testing.expectEqualStrings("name", n.children[1].key.?);
    try testing.expectEqual(TestMsg.go, n.children[1].props.text_field.on_change.?);
}

test "selectField: options become keyed option children with stable ids" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var c = testCtx(&arena);
    const n = K.selectField(&c, .{
        .key = "cur",
        .label = "Currency",
        .options = &.{ .{ .id = "usd", .label = "USD" }, .{ .id = "eur", .label = "EUR" } },
        .selected_id = "eur",
        .on_select = .go,
    });
    const sel = n.children[1];
    try testing.expectEqual(compoze.NodeKind.select, sel.kind());
    try testing.expectEqualStrings("eur", sel.props.select.selected_id);
    try testing.expectEqual(@as(usize, 2), sel.children.len);
    try testing.expectEqualStrings("usd", sel.children[0].props.option.option_id);
    try testing.expectEqualStrings("usd", sel.children[0].key.?);
}

test "toggleGroup / buttonRow / toolbar: keyed children sharing one handler" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var c = testCtx(&arena);

    const tg = K.toggleGroup(&c, .{ .items = &.{ .{ .id = "a", .label = "A", .on = true }, .{ .id = "b", .label = "B", .on = false } }, .on_toggle = .go });
    try testing.expectEqual(@as(usize, 2), tg.children.len);
    try testing.expect(tg.children[0].props.toggle.checked);
    try testing.expect(!tg.children[1].props.toggle.checked);
    try testing.expectEqualStrings("b", tg.children[1].key.?);

    const br = K.buttonRow(&c, &.{ .{ .key = "ok", .label = "OK", .tone = .primary, .msg = .go }, .{ .key = "no", .label = "Cancel", .enabled = false } });
    try testing.expectEqual(compoze.NodeKind.row, br.kind());
    try testing.expect(!br.children[1].props.button.enabled);
    try testing.expectEqual(@as(?TestMsg, null), br.children[1].props.button.on_click);
    // tone flows through to the wire prop; unset stays at the default
    try testing.expectEqual(compoze.Tone.primary, br.children[0].props.button.tone);
    try testing.expectEqual(compoze.Tone.normal, br.children[1].props.button.tone);

    const tb = K.toolbar(&c, "Ledger", &.{.{ .key = "settle", .label = "Settle", .msg = .go }});
    try testing.expectEqual(compoze.TextStyle.heading, tb.children[0].props.text.style);
    try testing.expectEqualStrings("Settle", tb.children[1].props.button.label);
}

test "stat / badge / listItem / keyValueList / emptyState / card shapes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var c = testCtx(&arena);

    const s = K.stat(&c, "42", "answers");
    try testing.expectEqual(compoze.TextStyle.heading, s.children[0].props.text.style);

    const b = K.badge(&c, "FAILED", .err);
    try testing.expectEqual(compoze.TextStyle.err, b.props.text.style);
    try testing.expectEqual(compoze.TextStyle.mono, K.badge(&c, "ok", .neutral).props.text.style);

    const li = K.listItem(&c, .{ .key = "r1", .title = "Alice", .detail = "50.00 USD" });
    try testing.expectEqualStrings("r1", li.key.?);
    try testing.expectEqual(compoze.TextStyle.mono, li.children[1].props.text.style);

    const kv = K.keyValueList(&c, &.{ .{ .label = "abi", .value = "1" }, .{ .label = "ops", .value = "32B" } });
    try testing.expectEqual(@as(usize, 2), kv.children.len);
    try testing.expectEqualStrings("abi", kv.children[0].key.?);

    try testing.expectEqual(compoze.NodeKind.text, K.emptyState(&c, "nothing yet").kind());

    const cd = K.card(&c, "People", &.{K.emptyState(&c, "none")});
    try testing.expectEqualStrings("People", cd.props.section.title);
    try testing.expectEqual(@as(usize, 1), cd.children.len);
}
