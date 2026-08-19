//! The reverse-direction FFI channel (§4.1): the host registers a vtable
//! of one function pointer plus an opaque context token; Zig invokes it.
//! Generated wrappers turn this into a native closure/listener parameter
//! and own the trampoline that boxes/unboxes the context.
//! Platform-independent — must not import runtime/platform/*.

const std = @import("std");
const testing = std.testing;

pub fn Callback(comptime Event: type) type {
    return struct {
        const Self = @This();
        ctx: ?*anyopaque,
        call: *const fn (ctx: ?*anyopaque, event: Event) void,

        pub fn invoke(self: Self, event: Event) void {
            self.call(self.ctx, event);
        }
    };
}

test "callback trampoline invokes with context" {
    const Event = struct { value: i32 };
    var seen: i32 = 0;
    const Trampoline = struct {
        fn call(ctx: ?*anyopaque, event: Event) void {
            const out: *i32 = @ptrCast(@alignCast(ctx.?));
            out.* = event.value;
        }
    };
    const cb = Callback(Event){ .ctx = &seen, .call = Trampoline.call };
    cb.invoke(.{ .value = 42 });
    try testing.expectEqual(@as(i32, 42), seen);
}
