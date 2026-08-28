//! The explorer, driven headlessly: mount it, click through EVERY catalog
//! entry, and interact with the interactive stories — each frame applied
//! to and validated by the MockTree oracle. Because the catalog covers
//! every kit component, this test doubles as a kitchen-sink sweep of the
//! whole primitive vocabulary through the real differ, with no GUI and no
//! toolchain.

const std = @import("std");
const compoze = @import("compoze");
const app = @import("app.zig");

const testing = std.testing;
const S = compoze.Stories(app.Msg);
const N = compoze.Node(app.Msg);

const Driver = struct {
    rt: compoze.Runtime(app),
    mock: compoze.MockTree,

    fn init() !Driver {
        return .{
            .rt = try compoze.Runtime(app).init(testing.allocator),
            .mock = compoze.MockTree.init(testing.allocator),
        };
    }
    fn deinit(self: *Driver) void {
        self.rt.deinit();
        self.mock.deinit();
    }
    fn sync(self: *Driver) !void {
        try self.mock.apply(try self.rt.opsBytes());
        try self.mock.expectEquals(app.Msg, self.rt.retained.?);
        try self.rt.opsConsume();
    }
    fn findByKey(self: *Driver, key: []const u8) ?*N {
        return findIn(self.rt.retained.?, key);
    }
    fn findIn(n: *N, key: []const u8) ?*N {
        if (n.key) |k| if (std.mem.eql(u8, k, key)) return n;
        for (n.children) |*child| if (findIn(child, key)) |hit| return hit;
        return null;
    }
    fn dispatch(self: *Driver, key: []const u8, kind: compoze.EventKind, text: []const u8, ival: i64) !void {
        const node = self.findByKey(key) orelse return error.NodeNotFound;
        _ = try self.rt.dispatch(node.id, kind, text, ival);
        try self.sync();
    }
};

test "explorer: nav lists every component; clicking through the whole catalog survives the oracle" {
    var d = try Driver.init();
    defer d.deinit();
    _ = try d.rt.mount();
    try d.sync();

    // every catalog entry has a nav button, findable by its key
    inline for (&S.catalog) |*entry| {
        try testing.expect(d.findByKey(entry.name) != null);
    }

    // click through every component; each selection is a full frame the
    // oracle validates (kitchen-sink sweep of the vocabulary)
    inline for (&S.catalog) |*entry| {
        try d.dispatch(entry.name, .click, "", 0);
        // the selected entry's nav button is the disabled one
        const btn = d.findByKey(entry.name).?;
        try testing.expect(!btn.props.button.enabled);
    }
}

test "explorer: interactive stories update state and feed the actions log" {
    var d = try Driver.init();
    defer d.deinit();
    _ = try d.rt.mount();
    try d.sync();

    // type into the labeledField story (labeledField is the default view)
    try d.dispatch("story-lf", .text_changed, "Ada", 0);
    const field = d.findByKey("story-lf").?;
    try testing.expectEqualStrings("Ada", field.props.text_field.value);
    try testing.expectEqual(@as(usize, 1), d.rt.state.log.items.len);
    try testing.expect(std.mem.indexOf(u8, d.rt.state.log.items[0].text, "Ada") != null);

    // Enter fires the action handler
    try d.dispatch("story-lf", .submit, "", 0);
    try testing.expect(std.mem.endsWith(u8, d.rt.state.log.items[1].text, "activated"));

    // toggle a flag in the toggleGroup story
    try d.dispatch("toggleGroup", .click, "", 0);
    try d.dispatch("flag-b", .toggled, "", 1);
    try testing.expect(d.rt.state.flag_b);

    // change the selectField story's selection by stable id
    try d.dispatch("selectField", .click, "", 0);
    try d.dispatch("story-sf", .selection_changed, "chf", 0);
    try testing.expectEqualStrings("chf", d.rt.state.selection);
    const sel = d.findByKey("story-sf").?;
    try testing.expectEqualStrings("chf", sel.props.select.selected_id);

    // clear the log
    try testing.expect(d.rt.state.log.items.len >= 4);
    try d.dispatch("clear", .click, "", 0);
    try testing.expectEqual(@as(usize, 0), d.rt.state.log.items.len);
}

test "explorer: the keyed-reorder story rotates via move_child with stable node ids" {
    var d = try Driver.init();
    defer d.deinit();
    _ = try d.rt.mount();
    try d.sync();

    // open the listItem entry (hosts the rotate story) and type into the
    // rotating field so there is state worth preserving
    try d.dispatch("listItem", .click, "", 0);
    try d.dispatch("rot-field", .text_changed, "kept", 0);
    const field_id = d.findByKey("rot-field").?.id;
    const a_id = d.findByKey("rot-a").?.id;
    const c_id = d.findByKey("rot-c").?.id;

    // rotate three times: every frame is oracle-validated in sync(), so a
    // malformed move_child (bad index, wrong parent, moved-while-detached)
    // would fail here. Three rotations also bring the list back to its
    // original order — a full cycle.
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        try d.dispatch("rot!btn", .click, "", 0);
        // node ids survive every rotation: the differ emitted moves,
        // never destroy+create (a recreated node would get a fresh id)
        try testing.expectEqual(field_id, d.findByKey("rot-field").?.id);
        try testing.expectEqual(a_id, d.findByKey("rot-a").?.id);
        try testing.expectEqual(c_id, d.findByKey("rot-c").?.id);
        // and the field's value rode along
        try testing.expectEqualStrings("kept", d.findByKey("rot-field").?.props.text_field.value);
    }
}
