//! Ordinary Zig application logic — no FFI awareness at all, same
//! separation examples/ledger/core/ledger.zig demonstrates. This is the
//! "Counter" domain: deliberately smaller than the ledger example (no
//! async, no callbacks, no lists) so a fresh `zmp init` project has the
//! smallest possible surface to read before extending it.

const std = @import("std");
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
