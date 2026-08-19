//! `zmp.store` — the multiplatform-settings/DataStore analogue from §6's
//! table. The in-memory map is the whole API surface for day-to-day
//! use (get/set/delete); `save`/`load` add real persistence through
//! `zmp.platform`'s file I/O — native targets get a real file, wasm gets
//! the host-import-backed store in `runtime/platform/wasm.zig`, and
//! Windows/WASI report `error.NotImplementedOnThisPlatform` honestly
//! rather than guessing at an unverifiable implementation (see the
//! comments on those platform files).
//!
//! Wire format (deliberately not zmp.serde: a dynamic string->string map
//! isn't a comptime-known struct type, so the comptime-reflection
//! approach that makes serde_json work doesn't apply here): a u32 entry
//! count, then per entry a u32 key length + key bytes + u32 value
//! length + value bytes, all little-endian.

const std = @import("std");
const zmp = @import("zmp");
const testing = std.testing;

pub const Store = struct {
    alloc: std.mem.Allocator,
    entries: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn init(alloc: std.mem.Allocator) Store {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Store) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.entries.deinit(self.alloc);
    }

    pub fn get(self: *const Store, key: []const u8) ?[]const u8 {
        return self.entries.get(key);
    }

    pub fn has(self: *const Store, key: []const u8) bool {
        return self.entries.contains(key);
    }

    /// Copies both `key` and `value` — the store owns its own storage,
    /// so a caller's buffer can be reused or freed right after this call.
    /// Overwriting an existing key frees the old value (and the old key,
    /// replaced by a fresh copy) rather than leaking it.
    pub fn set(self: *Store, key: []const u8, value: []const u8) !void {
        const value_copy = try self.alloc.dupe(u8, value);
        errdefer self.alloc.free(value_copy);

        if (self.entries.getEntry(key)) |entry| {
            self.alloc.free(entry.value_ptr.*);
            entry.value_ptr.* = value_copy;
            return;
        }

        const key_copy = try self.alloc.dupe(u8, key);
        errdefer self.alloc.free(key_copy);
        try self.entries.put(self.alloc, key_copy, value_copy);
    }

    /// Returns whether a key was actually present to remove.
    pub fn delete(self: *Store, key: []const u8) bool {
        const entry = self.entries.fetchRemove(key) orelse return false;
        self.alloc.free(entry.key);
        self.alloc.free(entry.value);
        return true;
    }

    pub fn count(self: *const Store) usize {
        return self.entries.count();
    }

    /// Persists every entry to `path` via `zmp.platform.writeFileAll`.
    /// Returns `error.NotImplementedOnThisPlatform` where the platform
    /// doesn't have a real file-I/O backend yet — check
    /// `zmp.platform.caps.has_file_io` first if that should be handled
    /// some other way than propagating the error.
    pub fn save(self: *const Store, path: []const u8) !void {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.alloc);

        var count_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_bytes, @intCast(self.entries.count()), .little);
        try buf.appendSlice(self.alloc, &count_bytes);

        var it = self.entries.iterator();
        while (it.next()) |entry| {
            try appendLengthPrefixed(self.alloc, &buf, entry.key_ptr.*);
            try appendLengthPrefixed(self.alloc, &buf, entry.value_ptr.*);
        }
        try zmp.platform.writeFileAll(path, buf.items);
    }

    /// Loads entries from `path` into `self`, REPLACING whatever was
    /// there before (matching `writeFileAll`'s truncate-on-write on the
    /// other side). A missing file is not an error — it means nothing
    /// has been saved yet, and `self` ends up empty, not failed.
    pub fn load(self: *Store, path: []const u8) !void {
        const bytes = zmp.platform.readFileAlloc(self.alloc, path) catch |err| switch (err) {
            error.NotFound => return,
            else => return err,
        };
        defer self.alloc.free(bytes);

        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.entries.clearRetainingCapacity();

        if (bytes.len < 4) return error.Corrupt;
        const entry_count = std.mem.readInt(u32, bytes[0..4], .little);
        var offset: usize = 4;
        var i: u32 = 0;
        while (i < entry_count) : (i += 1) {
            const key = try readLengthPrefixed(bytes, &offset);
            const value = try readLengthPrefixed(bytes, &offset);
            try self.set(key, value); // set() copies, so slices into `bytes` are fine to free after
        }
    }
};

fn appendLengthPrefixed(alloc: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), data: []const u8) !void {
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, @intCast(data.len), .little);
    try buf.appendSlice(alloc, &len_bytes);
    try buf.appendSlice(alloc, data);
}

fn readLengthPrefixed(bytes: []const u8, offset: *usize) ![]const u8 {
    if (offset.* + 4 > bytes.len) return error.Corrupt;
    const len = std.mem.readInt(u32, bytes[offset.*..][0..4], .little);
    offset.* += 4;
    if (offset.* + len > bytes.len) return error.Corrupt;
    const data = bytes[offset.* .. offset.* + len];
    offset.* += len;
    return data;
}

test "set then get round-trips a value" {
    var store = Store.init(testing.allocator);
    defer store.deinit();
    try store.set("theme", "dark");
    try testing.expectEqualStrings("dark", store.get("theme").?);
}

test "missing key returns null" {
    var store = Store.init(testing.allocator);
    defer store.deinit();
    try testing.expect(store.get("nope") == null);
}

test "overwriting a key frees the old value, not just replaces the pointer" {
    var store = Store.init(testing.allocator);
    defer store.deinit();
    try store.set("k", "first");
    try store.set("k", "second-longer-value");
    try testing.expectEqualStrings("second-longer-value", store.get("k").?);
    try testing.expectEqual(@as(usize, 1), store.count()); // one key, not two
}

test "set copies its arguments: caller's buffer can be reused after the call" {
    var store = Store.init(testing.allocator);
    defer store.deinit();
    var buf: [8]u8 = "original".*;
    try store.set("k", &buf);
    @memset(&buf, 'X'); // mutate the caller's buffer after set() returns
    try testing.expectEqualStrings("original", store.get("k").?);
}

test "delete removes a key and reports whether it was present" {
    var store = Store.init(testing.allocator);
    defer store.deinit();
    try store.set("k", "v");
    try testing.expect(store.delete("k"));
    try testing.expect(store.get("k") == null);
    try testing.expect(!store.delete("k")); // already gone
}

test "deinit frees every remaining entry (no leak under testing.allocator)" {
    var store = Store.init(testing.allocator);
    try store.set("a", "1");
    try store.set("b", "2");
    try store.set("c", "3");
    store.deinit(); // testing.allocator panics on a leak if this misses one
}

test "save then load round-trips through a REAL file, in a separate Store instance" {
    if (!zmp.platform.caps.has_file_io) return error.SkipZigTest;
    const path = "/tmp/zmp_store_test_roundtrip.bin";
    defer zmp.platform.deleteFile(path) catch {};

    {
        var store = Store.init(testing.allocator);
        defer store.deinit();
        try store.set("theme", "dark");
        try store.set("locale", "en-US");
        try store.save(path);
    }
    // A genuinely separate instance — this proves file persistence, not
    // just that the same in-memory map survived within one Store's life.
    {
        var store = Store.init(testing.allocator);
        defer store.deinit();
        try store.load(path);
        try testing.expectEqual(@as(usize, 2), store.count());
        try testing.expectEqualStrings("dark", store.get("theme").?);
        try testing.expectEqualStrings("en-US", store.get("locale").?);
    }
}

test "load on a path that was never saved leaves the store empty, not errored" {
    if (!zmp.platform.caps.has_file_io) return error.SkipZigTest;
    var store = Store.init(testing.allocator);
    defer store.deinit();
    try store.load("/tmp/zmp_store_test_never_written.bin");
    try testing.expectEqual(@as(usize, 0), store.count());
}

test "load replaces prior in-memory entries rather than merging" {
    if (!zmp.platform.caps.has_file_io) return error.SkipZigTest;
    const path = "/tmp/zmp_store_test_replace.bin";
    defer zmp.platform.deleteFile(path) catch {};

    var saved = Store.init(testing.allocator);
    defer saved.deinit();
    try saved.set("only-in-file", "1");
    try saved.save(path);

    var store = Store.init(testing.allocator);
    defer store.deinit();
    try store.set("only-in-memory", "should be gone after load");
    try store.load(path);
    try testing.expect(store.get("only-in-memory") == null);
    try testing.expectEqualStrings("1", store.get("only-in-file").?);
}
