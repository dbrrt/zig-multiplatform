//! Ordinary Zig application logic — no FFI awareness at all, same
//! separation examples/ledger/core/ledger.zig demonstrates. This is the
//! "Counter" domain: deliberately smaller than the ledger example (no
//! async, no callbacks, no lists) so a fresh `zmp init` project has the
//! smallest possible surface to read before extending it.

const std = @import("std");
const zmp = @import("zmp");
const zstd = @import("zmp_std");
const api = @import("api.zig");

pub const Counter = struct {
    value: i64,

    pub fn init() Counter {
        return .{ .value = 0 };
    }

    pub fn increment(self: *Counter, by: i64) api.CounterError!void {
        if (self.value + by < 0) return error.WouldGoNegative;
        self.value += by;
    }

    pub fn reset(self: *Counter) void {
        self.value = 0;
    }

    /// Real persistence, not a placeholder: `zmp_std.store.Store` is the
    /// same key-value settings store §6 of the ZMP repo's design doc
    /// tables out, and this is the smallest realistic use of it — one
    /// key, one counter, a real file round-trip through
    /// `zmp.platform`'s file-I/O contract. `alloc` is a plain parameter
    /// here (not baked in), the same way a real project's own domain
    /// logic would take one — genabi already excludes
    /// `std.mem.Allocator` parameters from the generated manifest (see
    /// tools/genabi/main.zig in the ZMP repo), so this never leaks into
    /// a generated binding's method signature.
    pub fn saveTo(self: *const Counter, alloc: std.mem.Allocator, path: []const u8) api.CounterError!void {
        var store = zstd.store.Store.init(alloc);
        defer store.deinit();
        var buf: [32]u8 = undefined;
        const value_str = std.fmt.bufPrint(&buf, "{d}", .{self.value}) catch return error.PersistFailed;
        store.set("value", value_str) catch return error.PersistFailed;
        store.save(path) catch return error.PersistFailed;
    }

    /// Loads a previously-`saveTo`'d value into an already-constructed
    /// `Counter` — deliberately not a second `init`-like static
    /// constructor (genabi's manifest classification only recognizes one
    /// constructor per exported object, its actual `init`; see the ZMP
    /// repo's tools/genabi/main.zig), so this stays an ordinary method,
    /// the same shape every other method here already has. A path with
    /// nothing persisted yet (`zmp.store` treats `NotFound` as "nothing
    /// persisted", not an error — see zmp-std/store/store.zig in the ZMP
    /// repo) leaves `self.value` untouched rather than erroring.
    pub fn loadInto(self: *Counter, alloc: std.mem.Allocator, path: []const u8) api.CounterError!void {
        var store = zstd.store.Store.init(alloc);
        defer store.deinit();
        store.load(path) catch return error.PersistFailed;
        const value_str = store.get("value") orelse return; // nothing persisted yet
        self.value = std.fmt.parseInt(i64, value_str, 10) catch return error.PersistFailed;
    }
};

const testing = std.testing;

test "increment adds to the running value" {
    var c = Counter.init();
    try c.increment(5);
    try c.increment(3);
    try testing.expectEqual(@as(i64, 8), c.value);
}

test "increment rejects a delta that would go negative" {
    var c = Counter.init();
    try c.increment(2);
    try testing.expectError(error.WouldGoNegative, c.increment(-5));
    try testing.expectEqual(@as(i64, 2), c.value); // rejected: value unchanged
}

test "reset zeroes the value" {
    var c = Counter.init();
    try c.increment(10);
    c.reset();
    try testing.expectEqual(@as(i64, 0), c.value);
}

test "saveTo/loadInto round-trip a real value through a real file" {
    // Same real-file-or-skip standard the ZMP repo's own
    // runtime/platform/platform.zig tests use — a real save into one
    // Counter and a real load into a SEPARATE one, so this proves actual
    // file persistence, not just that one in-memory value survived.
    if (!zmp.platform.caps.has_file_io) return error.SkipZigTest;
    const path = "/tmp/zmp_counter_template_persist_test.bin";
    defer zmp.platform.deleteFile(path) catch {};

    var saved = Counter.init();
    try saved.increment(41);
    try saved.increment(1);
    try saved.saveTo(testing.allocator, path);

    var loaded = Counter.init();
    try testing.expectEqual(@as(i64, 0), loaded.value); // starts fresh, not already 42
    try loaded.loadInto(testing.allocator, path);
    try testing.expectEqual(@as(i64, 42), loaded.value);
}

test "loadInto leaves the value untouched when nothing was ever saved" {
    if (!zmp.platform.caps.has_file_io) return error.SkipZigTest;
    const path = "/tmp/zmp_counter_template_persist_test_missing.bin";
    // Deliberately not created — `zmp.store`'s own load() treats a
    // missing file as "nothing persisted yet", not an error (see
    // zmp-std/store/store.zig), so loadInto should leave the value alone
    // rather than erroring or resetting it.
    var c = Counter.init();
    try c.increment(7);
    try c.loadInto(testing.allocator, path);
    try testing.expectEqual(@as(i64, 7), c.value);
}
