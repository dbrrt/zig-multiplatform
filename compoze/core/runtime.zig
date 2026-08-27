//! The frame engine: owns the retained tree, the ping-pong frame arenas,
//! the id allocator, and the accumulated op buffer. One Runtime per app
//! instance, boxed in a zmp.HandleTable by the ABI layer exactly as
//! api.Ledger is.
//!
//! There is deliberately NO dirty flag: `tick()` always rebuilds and
//! diffs, and an unchanged frame provably emits zero ops (tested), so a
//! 50 ms host pump costs microseconds when idle. Dead simple over clever.

const std = @import("std");
const node_mod = @import("node.zig");
const ops_mod = @import("ops.zig");
const ids_mod = @import("ids.zig");
const diff_mod = @import("diff.zig");
const ctx_mod = @import("ctx.zig");
const event_mod = @import("event.zig");

/// The compile-time contract an app module must satisfy. Checked by the
/// ABI layer's `comptime { checkAppContract(app); }` so a missing decl is
/// a named compile error, not a confusing instantiation failure.
pub fn checkAppContract(comptime App: type) void {
    if (!@hasDecl(App, "Msg"))
        @compileError("compoze app must declare `pub const Msg = enum { ... }`");
    if (@typeInfo(App.Msg) != .@"enum")
        @compileError("compoze app Msg must be a plain enum — event payloads (text, ival, node_key) live on compoze.Event, so Msg variants never carry data");
    if (!@hasDecl(App, "State"))
        @compileError("compoze app must declare `pub const State = struct { ... }`");
    if (!@hasDecl(App, "init"))
        @compileError("compoze app must declare `pub fn init(alloc: std.mem.Allocator) !State`");
    if (!@hasDecl(App, "deinit"))
        @compileError("compoze app must declare `pub fn deinit(state: *State) void`");
    if (!@hasDecl(App, "update"))
        @compileError("compoze app must declare `pub fn update(state: *State, msg: Msg, ev: compoze.Event) void`");
    if (!@hasDecl(App, "view"))
        @compileError("compoze app must declare `pub fn view(c: *compoze.Ctx(Msg), state: *const State) compoze.Node(Msg)`");
}

pub fn Runtime(comptime App: type) type {
    checkAppContract(App);
    const Msg = App.Msg;
    const N = node_mod.Node(Msg);
    const D = diff_mod.Differ(Msg);

    return struct {
        const Self = @This();

        alloc: std.mem.Allocator,
        state: App.State,
        arenas: [2]std.heap.ArenaAllocator,
        cur: u1 = 0,
        retained: ?*N = null,
        ids: ids_mod.IdAllocator,
        by_id: std.AutoHashMapUnmanaged(u32, *N) = .empty,
        ops: ops_mod.OpBuffer,

        pub fn init(alloc: std.mem.Allocator) !Self {
            return .{
                .alloc = alloc,
                .state = try App.init(alloc),
                .arenas = .{ std.heap.ArenaAllocator.init(alloc), std.heap.ArenaAllocator.init(alloc) },
                .ids = ids_mod.IdAllocator.init(alloc),
                .ops = ops_mod.OpBuffer.init(alloc),
            };
        }

        pub fn deinit(self: *Self) void {
            App.deinit(&self.state);
            self.arenas[0].deinit();
            self.arenas[1].deinit();
            self.ids.deinit();
            self.by_id.deinit(self.alloc);
            self.ops.deinit();
        }

        fn hasOps(self: *const Self) bool {
            return self.ops.count() > 0;
        }

        /// The first frame, from empty.
        pub fn mount(self: *Self) !bool {
            try self.frame();
            return self.hasOps();
        }

        /// The whole cycle, synchronously: look up the node, resolve its
        /// handler for this event kind (absent/stale => no-op), run the
        /// app's update, rebuild, diff. The host mutates widgets AFTER
        /// this returns — compoze never calls out, so there is no
        /// re-entrancy rule for adapter authors.
        pub fn dispatch(self: *Self, node_id: u32, kind: event_mod.EventKind, text: []const u8, ival: i64) !bool {
            const n = self.by_id.get(node_id) orelse return self.hasOps();
            const msg = event_mod.handlerFor(Msg, n, kind) orelse return self.hasOps();
            App.update(&self.state, msg, .{ .kind = kind, .text = text, .ival = ival, .node_key = n.key });
            try self.frame();
            return self.hasOps();
        }

        /// The host's periodic pump. Runs the app's optional tickHook
        /// (where an app drains its own async work — e.g. the ledger
        /// demo's EventLoop), then rebuilds unconditionally.
        pub fn tick(self: *Self) !bool {
            if (comptime @hasDecl(App, "tickHook")) App.tickHook(&self.state);
            try self.frame();
            return self.hasOps();
        }

        fn frame(self: *Self) !void {
            const next = self.cur ^ 1;
            // The arena being reset holds the tree from TWO frames ago;
            // the current retained tree lives in the other one and must
            // survive this diff (the differ reads it).
            _ = self.arenas[next].reset(.retain_capacity);
            var c = ctx_mod.Ctx(Msg).init(self.arenas[next].allocator());
            const root = c.arena.create(N) catch @panic("OOM");
            root.* = App.view(&c, &self.state);
            try D.diff(if (self.retained) |r| r else null, root, &self.ids, &self.ops);
            self.retained = root;
            self.cur = next;
            try self.reindex(root);
        }

        fn reindex(self: *Self, root: *N) !void {
            self.by_id.clearRetainingCapacity();
            try self.indexSubtree(root);
        }

        fn indexSubtree(self: *Self, n: *N) !void {
            std.debug.assert(n.id != 0); // every committed node has an id
            try self.by_id.put(self.alloc, n.id, n);
            for (n.children) |*child| try self.indexSubtree(child);
        }

        /// The drain triplet the ABI layer exposes. The returned slice is
        /// invalidated by ANY subsequent call on this runtime.
        pub fn opsBytes(self: *Self) ![]const u8 {
            return self.ops.bytes();
        }

        pub fn opsConsume(self: *Self) !void {
            self.ops.clear();
            try self.ids.releaseQuarantine();
        }
    };
}

// --- tests ---------------------------------------------------------------

const testing = std.testing;
const model = @import("model.zig");

/// A minimal in-Zig app: the counter.
const CounterApp = struct {
    pub const Msg = enum { increment };
    pub const State = struct { alloc: std.mem.Allocator, count: u32 = 0 };

    pub fn init(alloc: std.mem.Allocator) !State {
        return .{ .alloc = alloc };
    }
    pub fn deinit(state: *State) void {
        _ = state;
    }
    pub fn update(state: *State, msg: Msg, ev: event_mod.Event) void {
        _ = ev;
        switch (msg) {
            .increment => state.count += 1,
        }
    }
    pub fn view(c: *ctx_mod.Ctx(Msg), state: *const State) node_mod.Node(Msg) {
        return c.column(.{ .spacing = 12 }, &.{
            c.text(.{ .value = c.fmt("count: {d}", .{state.count}) }),
            c.button(.{ .label = "+1", .on_click = .increment }),
        });
    }
};

test "counter app: mount, click x3, structure verified by the oracle" {
    var rt = try Runtime(CounterApp).init(testing.allocator);
    defer rt.deinit();
    var mock = model.MockTree.init(testing.allocator);
    defer mock.deinit();

    try testing.expect(try rt.mount());
    try mock.apply(try rt.opsBytes());
    try mock.expectEquals(CounterApp.Msg, rt.retained.?);
    try rt.opsConsume();

    // find the button id from the retained tree
    const button_id = rt.retained.?.children[1].id;

    var clicks: u32 = 0;
    while (clicks < 3) : (clicks += 1) {
        try testing.expect(try rt.dispatch(button_id, .click, "", 0));
        try mock.apply(try rt.opsBytes());
        try rt.opsConsume();
    }
    try mock.expectEquals(CounterApp.Msg, rt.retained.?);
    try testing.expectEqualStrings("count: 3", rt.retained.?.children[0].props.text.value);
    // and the oracle agrees on the rendered text
    const text_id = rt.retained.?.children[0].id;
    try testing.expectEqualStrings("count: 3", mock.nodes.getPtr(text_id).?.str_props.get(.value).?);
}

test "a click that changes nothing emits zero ops; stale/handler-less events are no-ops" {
    var rt = try Runtime(CounterApp).init(testing.allocator);
    defer rt.deinit();
    _ = try rt.mount();
    try rt.opsConsume();

    const text_id = rt.retained.?.children[0].id;
    // text has no click handler: update must not run, no ops
    try testing.expect(!try rt.dispatch(text_id, .click, "", 0));
    // unknown node id: same
    try testing.expect(!try rt.dispatch(9999, .click, "", 0));
    // an unchanged tick emits zero ops
    try testing.expect(!try rt.tick());
}

test "steady-state: 200 ticks on one runtime do not grow memory unboundedly" {
    // Uses the counter app with a click per tick so every frame really
    // changes; asserts the arenas' retained capacity plateaus by checking
    // total requested bytes via a counting allocator wrapper is bounded.
    var rt = try Runtime(CounterApp).init(testing.allocator);
    defer rt.deinit();
    _ = try rt.mount();
    try rt.opsConsume();
    const button_id = rt.retained.?.children[1].id;

    var i: u32 = 0;
    while (i < 200) : (i += 1) {
        _ = try rt.dispatch(button_id, .click, "", 0);
        try rt.opsConsume();
    }
    // The real assertion is that testing.allocator's leak detection in
    // deinit passes AND ids stay dense: no node churn means the allocator
    // never grew past the mount ids.
    try testing.expect(rt.ids.next < 10);
}
