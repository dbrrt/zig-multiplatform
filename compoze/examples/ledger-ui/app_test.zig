//! Headless end-to-end test of the REAL ledger-ui app: the actual
//! compoze.Runtime drives the actual app module (real api.Ledger, real
//! zmp.EventLoop), and every emitted op buffer is applied to the
//! compoze.MockTree oracle — the same validate-everything applier the
//! core's own tests use — then cross-checked against the retained tree.
//! No GUI, no C ABI, no mocks of the domain: this is the whole demo
//! minus the pixels.

const std = @import("std");
const testing = std.testing;
const compoze = @import("compoze");
const app = @import("app.zig");

test {
    _ = @import("fmt.zig"); // run fmt's inline unit tests in this suite
}

const N = compoze.Node(app.Msg);

/// Depth-first search of the retained tree by (kind, key).
fn findByKey(n: *const N, kind: compoze.NodeKind, key: []const u8) ?*const N {
    if (n.kind() == kind) {
        if (n.key) |k| {
            if (std.mem.eql(u8, k, key)) return n;
        }
    }
    for (n.children) |*child| {
        if (findByKey(child, kind, key)) |found| return found;
    }
    return null;
}

const Harness = struct {
    rt: compoze.Runtime(app),
    mock: compoze.MockTree,

    fn init() !Harness {
        return .{
            .rt = try compoze.Runtime(app).init(testing.allocator),
            .mock = compoze.MockTree.init(testing.allocator),
        };
    }

    fn deinit(self: *Harness) void {
        self.rt.deinit();
        self.mock.deinit();
    }

    /// Every stage's tail: apply the ops to the oracle, consume, and
    /// assert the oracle's tree equals the retained tree exactly.
    fn drain(self: *Harness) !void {
        try self.mock.apply(try self.rt.opsBytes());
        try self.rt.opsConsume();
        try self.mock.expectEquals(app.Msg, self.rt.retained.?);
    }

    fn find(self: *Harness, kind: compoze.NodeKind, key: []const u8) !*const N {
        return findByKey(self.rt.retained.?, kind, key) orelse error.NodeNotFound;
    }

    /// Dispatch an event at the node with (kind, key), then drain.
    fn send(self: *Harness, kind: compoze.NodeKind, key: []const u8, ev: compoze.EventKind, text: []const u8, ival: i64) !void {
        const n = try self.find(kind, key);
        _ = try self.rt.dispatch(n.id, ev, text, ival);
        try self.drain();
    }

    fn tick(self: *Harness) !void {
        if (try self.rt.tick()) try self.drain();
    }

    fn addPerson(self: *Harness, name: []const u8) !void {
        try self.send(.text_field, "name", .text_changed, name, 0);
        try self.send(.text_field, "name", .submit, "", 0);
    }

    fn textValue(self: *Harness, key: []const u8) ![]const u8 {
        return (try self.find(.text, key)).props.text.value;
    }

    /// Re-fetched every call: the retained tree (and its arena) is
    /// replaced each frame, so cached subtree pointers go stale.
    fn activityCount(self: *Harness) usize {
        return self.rt.retained.?.children[1].children[2].children[0].children.len;
    }
};

test "mount builds the five panes" {
    var h = try Harness.init();
    defer h.deinit();
    try testing.expect(try h.rt.mount());
    try h.drain();

    const root = h.rt.retained.?;
    try testing.expectEqual(compoze.NodeKind.row, root.kind());
    const left = root.children[0];
    const right = root.children[1];
    try testing.expectEqualStrings("People", left.children[0].props.section.title);
    try testing.expectEqualStrings("Add expense", left.children[1].props.section.title);
    try testing.expectEqualStrings("Balances", right.children[0].props.section.title);
    try testing.expectEqualStrings("Settlement", right.children[1].props.section.title);
    try testing.expectEqualStrings("Activity (sync events)", right.children[2].props.section.title);
}

test "ledger UI end-to-end: people, expense, validation, async settle" {
    var h = try Harness.init();
    defer h.deinit();
    _ = try h.rt.mount();
    try h.drain();

    // --- add Alice and Bob (type into the name field, then submit) -------
    try h.addPerson("Alice");
    try h.addPerson("Bob");

    // two people rows in the People scroll
    const people_scroll = h.rt.retained.?.children[0].children[0].children[0];
    try testing.expectEqual(compoze.NodeKind.scroll, people_scroll.kind());
    try testing.expectEqual(@as(usize, 2), people_scroll.children.len);
    try testing.expectEqualStrings("Alice", (try h.find(.text, "alice")).props.text.value);
    try testing.expectEqualStrings("Bob", (try h.find(.text, "bob")).props.text.value);
    // two split toggles, checked by default
    try testing.expect((try h.find(.toggle, "alice")).props.toggle.checked);
    try testing.expect((try h.find(.toggle, "bob")).props.toggle.checked);
    // the payer select has 2 options and defaults to the first person
    const payer = try h.find(.select, "payer");
    try testing.expectEqual(@as(usize, 2), payer.children.len);
    try testing.expectEqualStrings("alice", payer.props.select.selected_id);

    // --- add a 100 USD expense paid by Alice, split between both ---------
    try h.send(.text_field, "amount", .text_changed, "100", 0);
    try h.send(.button, "add-expense", .click, "", 0);

    try testing.expectEqualStrings("Alice: 50.00 USD", try h.textValue("bal-alice"));
    try testing.expectEqualStrings("Bob: -50.00 USD", try h.textValue("bal-bob"));
    // exactly one activity line, from the sync listener
    try testing.expectEqual(@as(usize, 1), h.activityCount());
    try testing.expectEqualStrings("expense_added: Alice paid 100.00 USD", try h.textValue("log-0"));
    try testing.expectEqualStrings("", try h.textValue("status"));

    // --- untoggle everyone: the expense must be rejected, balances kept --
    try h.send(.toggle, "alice", .toggled, "", 0);
    try h.send(.toggle, "bob", .toggled, "", 0);
    try testing.expect(!(try h.find(.toggle, "alice")).props.toggle.checked);
    try testing.expect(!(try h.find(.toggle, "bob")).props.toggle.checked);
    try h.send(.button, "add-expense", .click, "", 0);
    try testing.expectEqualStrings("Pick at least one person", try h.textValue("status"));
    try testing.expectEqualStrings("Alice: 50.00 USD", try h.textValue("bal-alice"));
    try testing.expectEqualStrings("Bob: -50.00 USD", try h.textValue("bal-bob"));
    try testing.expectEqual(@as(usize, 1), h.activityCount());

    // --- settle: async through the event loop, driven by tick -----------
    try h.send(.button, "settle", .click, "", 0);
    {
        const settle_btn = try h.find(.button, "settle");
        try testing.expect(!settle_btn.props.button.enabled); // disabled while settling
        // and the oracle saw the enabled=false op cross the wire
        try testing.expectEqual(@as(i64, 0), h.mock.nodes.getPtr(settle_btn.id).?.int_props.get(.enabled).?);
        try testing.expectEqualStrings("Settling…", try h.textValue("receipt"));
    }
    var ticks: usize = 0;
    while (h.rt.state.settling) : (ticks += 1) {
        try testing.expect(ticks < 100); // bounded: fail loudly, never hang
        try h.tick();
    }
    const receipt = try h.textValue("receipt");
    try testing.expect(std.mem.startsWith(u8, receipt, "receipt settlement-1"));
    try testing.expect(std.mem.indexOf(u8, receipt, "net 0.00 USD") != null);
    try testing.expect((try h.find(.button, "settle")).props.button.enabled); // re-enabled
    // the listener logged the settled event too
    try testing.expectEqual(@as(usize, 2), h.activityCount());

    // --- settle again: the AlreadySettled path ---------------------------
    try h.send(.button, "settle", .click, "", 0);
    ticks = 0;
    while (h.rt.state.settling) : (ticks += 1) {
        try testing.expect(ticks < 100);
        try h.tick();
    }
    try testing.expectEqualStrings("settle failed: already settled", try h.textValue("receipt"));
}

test "a junk amount is rejected before the domain core is called" {
    var h = try Harness.init();
    defer h.deinit();
    _ = try h.rt.mount();
    try h.drain();

    try h.addPerson("Alice");
    try h.send(.text_field, "amount", .text_changed, "12.345", 0);
    try h.send(.button, "add-expense", .click, "", 0);
    try testing.expectEqualStrings("Amount must be a positive number", try h.textValue("status"));
    try testing.expectEqualStrings("Alice: 0.00 USD", try h.textValue("bal-alice"));
}
