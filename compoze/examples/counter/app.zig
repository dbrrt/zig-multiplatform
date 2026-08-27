//! The smallest possible compoze app: a label and a button. This is the
//! first-milestone demo — it exists to prove the whole pipeline (view →
//! diff → ops → adapter → real widgets → events back in) at minimum
//! width, on every host, before any vocabulary is added on top.
//!
//! It is also the reference for the app contract: exactly these five
//! decls (plus optional `tickHook`) are what `compoze.checkAppContract`
//! requires of any app.

const std = @import("std");
const compoze = @import("compoze");

pub const Msg = enum { increment };

pub const State = struct {
    count: u32 = 0,
};

pub fn init(alloc: std.mem.Allocator) !State {
    _ = alloc;
    return .{};
}

pub fn deinit(state: *State) void {
    _ = state;
}

pub fn update(state: *State, msg: Msg, ev: compoze.Event) void {
    _ = ev;
    switch (msg) {
        .increment => state.count += 1,
    }
}

pub fn view(c: *compoze.Ctx(Msg), state: *const State) compoze.Node(Msg) {
    return c.column(.{ .spacing = 12 }, &.{
        c.text(.{ .value = c.fmt("count: {d}", .{state.count}), .style = .heading }),
        c.button(.{ .label = "+1", .on_click = .increment }),
    });
}

test "counter increments through the full runtime + oracle" {
    const testing = std.testing;
    var rt = try compoze.Runtime(@This()).init(testing.allocator);
    defer rt.deinit();
    var mock = compoze.MockTree.init(testing.allocator);
    defer mock.deinit();

    _ = try rt.mount();
    try mock.apply(try rt.opsBytes());
    try rt.opsConsume();

    const button_id = rt.retained.?.children[1].id;
    _ = try rt.dispatch(button_id, .click, "", 0);
    try mock.apply(try rt.opsBytes());
    try rt.opsConsume();

    try mock.expectEquals(Msg, rt.retained.?);
    const text_id = rt.retained.?.children[0].id;
    try testing.expectEqualStrings("count: 1", mock.nodes.getPtr(text_id).?.str_props.get(.value).?);
}
