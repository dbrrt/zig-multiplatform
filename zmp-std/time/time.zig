//! `zmp.time` — the kotlinx-datetime analogue from §6's table. v0 covers
//! Instant/Duration arithmetic; a tz-database-backed zoned time is future
//! scope, noted rather than faked.
//!
//! `Instant.now()` reads the clock through `zmp.platform.nowMs()` — the
//! per-platform files in runtime/platform/ own where the time actually
//! comes from (std.time natively; a `Date.now` host import on
//! wasm-freestanding, which has no clock of its own). This module never
//! switches on the target itself: that is the layering rule the whole
//! platform directory exists to enforce.

const std = @import("std");
const zmp = @import("zmp");
const testing = std.testing;

pub const Instant = struct {
    unix_ms: i64,

    pub fn now() Instant {
        return .{ .unix_ms = zmp.platform.nowMs() };
    }

    pub fn fromUnixMs(ms: i64) Instant {
        return .{ .unix_ms = ms };
    }

    pub fn plus(self: Instant, d: Duration) Instant {
        return .{ .unix_ms = self.unix_ms + d.ms };
    }

    pub fn since(self: Instant, earlier: Instant) Duration {
        return .{ .ms = self.unix_ms - earlier.unix_ms };
    }

    pub fn isBefore(self: Instant, other: Instant) bool {
        return self.unix_ms < other.unix_ms;
    }
};

pub const Duration = struct {
    ms: i64,

    pub fn milliseconds(n: i64) Duration {
        return .{ .ms = n };
    }
    pub fn seconds(n: i64) Duration {
        return .{ .ms = n * 1000 };
    }
    pub fn minutes(n: i64) Duration {
        return seconds(n * 60);
    }
    pub fn hours(n: i64) Duration {
        return minutes(n * 60);
    }
};

test "Instant.now reads a real clock through the platform layer" {
    // Runs on whatever native platform executes the tests; the wasm
    // build's host-import path is exercised by the web harness instead
    // (examples/ledger/platforms/web/test/run.mjs).
    const t = Instant.now();
    try testing.expect(t.unix_ms > 1_500_000_000_000); // after 2017: a real wall clock, not a zero
}

test "instant arithmetic round-trips through Duration" {
    const t0 = Instant.fromUnixMs(1_000);
    const t1 = t0.plus(Duration.seconds(5));
    try testing.expectEqual(@as(i64, 6_000), t1.unix_ms);
    try testing.expectEqual(@as(i64, 5_000), t1.since(t0).ms);
    try testing.expect(t0.isBefore(t1));
}

test "duration unit conversions compose" {
    try testing.expectEqual(@as(i64, 3_600_000), Duration.hours(1).ms);
    try testing.expectEqual(@as(i64, 90_000), Duration.minutes(1).ms + Duration.seconds(30).ms);
}
