//! Money parsing/formatting for the ledger-ui demo. Deliberately tiny:
//! integer cents from the start (the same "no float drift across the
//! boundary" rule the GTK shell follows), and one canonical rendering
//! ("-5.00 USD") shared by balances, log lines, and the receipt.

const std = @import("std");

/// Parses a user-typed decimal amount into cents. Accepts "10", "10.5",
/// "10.50", ".5"; rejects empty input, any non-digit (including a sign),
/// more than one '.', and more than 2 fraction digits. Null on anything
/// else — the caller turns null into a status message.
pub fn parseCents(input: []const u8) ?i64 {
    const s = std.mem.trim(u8, input, " \t\r\n");
    if (s.len == 0) return null;

    var it = std.mem.splitScalar(u8, s, '.');
    const int_part = it.next().?; // always present, possibly ""
    const frac_part = it.next() orelse "";
    if (it.next() != null) return null; // a second '.'
    if (int_part.len == 0 and frac_part.len == 0) return null; // "."
    if (frac_part.len > 2) return null;

    var whole: i64 = 0;
    for (int_part) |ch| {
        if (ch < '0' or ch > '9') return null;
        whole = std.math.mul(i64, whole, 10) catch return null;
        whole = std.math.add(i64, whole, ch - '0') catch return null;
    }
    var frac: i64 = 0;
    for (frac_part) |ch| {
        if (ch < '0' or ch > '9') return null;
        frac = frac * 10 + (ch - '0'); // at most 2 digits: cannot overflow
    }
    if (frac_part.len == 1) frac *= 10; // "10.5" -> 50 cents

    const scaled = std.math.mul(i64, whole, 100) catch return null;
    return std.math.add(i64, scaled, frac) catch return null;
}

/// "-5.00 USD" shape. Caller owns the returned slice.
pub fn formatMoney(alloc: std.mem.Allocator, cents: i64, currency: []const u8) ![]u8 {
    const mag: u64 = @abs(cents);
    return std.fmt.allocPrint(alloc, "{s}{d}.{d:0>2} {s}", .{
        if (cents < 0) "-" else "",
        mag / 100,
        mag % 100,
        currency,
    });
}

const testing = std.testing;

test "parseCents accepts the documented shapes" {
    try testing.expectEqual(@as(?i64, 1000), parseCents("10"));
    try testing.expectEqual(@as(?i64, 1050), parseCents("10.5"));
    try testing.expectEqual(@as(?i64, 1050), parseCents("10.50"));
    try testing.expectEqual(@as(?i64, 50), parseCents(".5"));
    try testing.expectEqual(@as(?i64, 5), parseCents("0.05"));
    try testing.expectEqual(@as(?i64, 1000), parseCents(" 10 ")); // trimmed
    try testing.expectEqual(@as(?i64, 1000), parseCents("10.")); // empty fraction = .00
    try testing.expectEqual(@as(?i64, 0), parseCents("0"));
}

test "parseCents rejects empty, junk, negatives, and >2 decimals" {
    try testing.expectEqual(@as(?i64, null), parseCents(""));
    try testing.expectEqual(@as(?i64, null), parseCents("   "));
    try testing.expectEqual(@as(?i64, null), parseCents("."));
    try testing.expectEqual(@as(?i64, null), parseCents("abc"));
    try testing.expectEqual(@as(?i64, null), parseCents("10x"));
    try testing.expectEqual(@as(?i64, null), parseCents("-5"));
    try testing.expectEqual(@as(?i64, null), parseCents("+5"));
    try testing.expectEqual(@as(?i64, null), parseCents("10.005"));
    try testing.expectEqual(@as(?i64, null), parseCents("1.2.3"));
    try testing.expectEqual(@as(?i64, null), parseCents("999999999999999999999"));
}

test "formatMoney renders the -5.00 USD shape" {
    const a = testing.allocator;
    {
        const s = try formatMoney(a, -500, "USD");
        defer a.free(s);
        try testing.expectEqualStrings("-5.00 USD", s);
    }
    {
        const s = try formatMoney(a, 5000, "USD");
        defer a.free(s);
        try testing.expectEqualStrings("50.00 USD", s);
    }
    {
        const s = try formatMoney(a, 5, "EUR");
        defer a.free(s);
        try testing.expectEqualStrings("0.05 EUR", s);
    }
    {
        const s = try formatMoney(a, 0, "CHF");
        defer a.free(s);
        try testing.expectEqualStrings("0.00 CHF", s);
    }
}
