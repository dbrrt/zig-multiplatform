//! The public surface of the "counter" project — the file `zmp bindings`
//! reflects on to produce zmp.abi.json. This is the smallest complete
//! example of every piece of the object model in one file: a plain
//! record, a closed error set, and an exported object with methods.
//! See examples/ledger/core/api.zig in the ZMP repo for a fuller example
//! covering async methods, callbacks, and lists.

const std = @import("std");
const zmp = @import("zmp");
const counter = @import("counter.zig");

/// Closed error set — exhaustive by construction on every generated
/// binding, since Zig error sets are structural: see the comment on
/// `zmp_handle` in zmp_abi.h and on `aliases` in tools/genabi/main.zig
/// for the two subtleties that follow from that.
pub const CounterError = error{
    WouldGoNegative,
    PersistFailed,
};

/// `zmp.exported` marks a type with identity: instances live behind an
/// opaque, generation-counted handle (see the ZMP repo's design doc §4.1)
/// and are refcounted by the host's own GC hooks (Swift `deinit`, Kotlin
/// `Cleaner`, JS `FinalizationRegistry`).
pub const Counter = zmp.exported(struct {
    const Self = @This();
    inner: counter.Counter,

    pub fn init() !Self {
        return .{ .inner = counter.Counter.init() };
    }

    pub fn increment(self: *Self, by: i64) CounterError!void {
        return self.inner.increment(by);
    }

    pub fn reset(self: *Self) void {
        self.inner.reset();
    }

    pub fn value(self: *Self) i64 {
        return self.inner.value;
    }

    /// `alloc`, not a hardcoded allocator: genabi excludes
    /// `std.mem.Allocator` parameters from the generated manifest (see
    /// tools/genabi/main.zig in the ZMP repo), the same way `?zmp.Guard`/
    /// `*zmp.EventLoop` are excluded — lib.zig supplies its own on every
    /// call, a generated binding never sees this parameter at all.
    pub fn saveTo(self: *Self, alloc: std.mem.Allocator, path: []const u8) CounterError!void {
        return self.inner.saveTo(alloc, path);
    }

    pub fn loadInto(self: *Self, alloc: std.mem.Allocator, path: []const u8) CounterError!void {
        return self.inner.loadInto(alloc, path);
    }
});
