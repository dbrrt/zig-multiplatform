//! `zmp.serde` (§6) — the kotlinx.serialization analogue. Where KMP needs
//! a compiler plugin to derive (de)serializers from `@Serializable`
//! classes, this derives them from ordinary struct field reflection at
//! comptime: `toJson`/`fromJson` work on *any* plain struct with no
//! annotation, macro, or registration step.

const std = @import("std");
const testing = std.testing;

pub fn toJson(alloc: std.mem.Allocator, value: anytype) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try writeValue(alloc, &buf, value);
    return buf.toOwnedSlice(alloc);
}

fn writeValue(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), value: anytype) !void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            try buf.appendSlice(alloc, "{");
            inline for (s.fields, 0..) |f, i| {
                if (i > 0) try buf.appendSlice(alloc, ",");
                try buf.appendSlice(alloc, "\"");
                try buf.appendSlice(alloc, f.name);
                try buf.appendSlice(alloc, "\":");
                try writeValue(alloc, buf, @field(value, f.name));
            }
            try buf.appendSlice(alloc, "}");
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                try buf.appendSlice(alloc, "\"");
                for (value) |c| {
                    if (c == '"' or c == '\\') try buf.append(alloc, '\\');
                    try buf.append(alloc, c);
                }
                try buf.appendSlice(alloc, "\"");
            } else if (p.size == .slice) {
                try buf.appendSlice(alloc, "[");
                for (value, 0..) |item, i| {
                    if (i > 0) try buf.appendSlice(alloc, ",");
                    try writeValue(alloc, buf, item);
                }
                try buf.appendSlice(alloc, "]");
            } else unreachable;
        },
        .@"enum" => {
            try buf.appendSlice(alloc, "\"");
            try buf.appendSlice(alloc, @tagName(value));
            try buf.appendSlice(alloc, "\"");
        },
        .int, .comptime_int => try buf.print(alloc, "{d}", .{value}),
        .float, .comptime_float => try buf.print(alloc, "{d}", .{value}),
        .bool => try buf.appendSlice(alloc, if (value) "true" else "false"),
        else => @compileError("zmp.serde.toJson: unsupported type " ++ @typeName(T)),
    }
}

/// Derives a decoder for `T` the same reflective way — every field name
/// in the JSON object must be present as a struct field (extra JSON keys
/// are ignored, matching kotlinx.serialization's default leniency).
pub fn fromJson(comptime T: type, alloc: std.mem.Allocator, json_text: []const u8) !T {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
    defer parsed.deinit();
    return fromValue(T, alloc, parsed.value);
}

fn fromValue(comptime T: type, alloc: std.mem.Allocator, value: std.json.Value) !T {
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            var result: T = undefined;
            const obj = value.object;
            inline for (s.fields) |f| {
                const field_value = obj.get(f.name) orelse return error.MissingField;
                @field(result, f.name) = try fromValue(f.type, alloc, field_value);
            }
            return result;
        },
        .pointer => |p| {
            if (p.size == .slice and p.child == u8) {
                return try alloc.dupe(u8, value.string);
            }
            @compileError("zmp.serde.fromJson: unsupported slice type " ++ @typeName(T));
        },
        .@"enum" => |e| {
            inline for (e.fields) |f| {
                if (std.mem.eql(u8, f.name, value.string)) return @field(T, f.name);
            }
            return error.UnknownEnumCase;
        },
        .int => return @intCast(value.integer),
        .float => return @floatCast(value.float),
        .bool => return value.bool,
        else => @compileError("zmp.serde.fromJson: unsupported type " ++ @typeName(T)),
    }
}

const Money = struct { cents: i64, currency: Currency };
const Currency = enum { usd, eur };

test "toJson derives field-by-field output with no annotation" {
    const m = Money{ .cents = 4200, .currency = .usd };
    const json = try toJson(testing.allocator, m);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"cents\":4200,\"currency\":\"usd\"}", json);
}

test "fromJson round-trips a toJson output" {
    const original = Money{ .cents = 999, .currency = .eur };
    const json = try toJson(testing.allocator, original);
    defer testing.allocator.free(json);
    const decoded = try fromJson(Money, testing.allocator, json);
    try testing.expectEqual(original.cents, decoded.cents);
    try testing.expectEqual(original.currency, decoded.currency);
}

test "toJson escapes quotes and backslashes in strings" {
    const S = struct { name: []const u8 };
    const s = S{ .name = "a\"b\\c" };
    const json = try toJson(testing.allocator, s);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"name\":\"a\\\"b\\\\c\"}", json);
}
