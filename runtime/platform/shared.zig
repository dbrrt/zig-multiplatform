//! Helpers shared by more than one platform file, so posix-family
//! platforms don't copy-paste each other. Only platform/*.zig may import
//! this — it is not part of the dispatcher's public surface.

const std = @import("std");

pub fn posixSoName(comptime base: []const u8) []const u8 {
    return "lib" ++ base ++ ".so";
}

const LogLevel = @import("platform.zig").LogLevel;

fn levelLabel(level: LogLevel) []const u8 {
    return switch (level) {
        .debug => "DEBUG",
        .info => "INFO",
        .warn => "WARN",
        .err => "ERROR",
    };
}

/// The pure, testable half of `logLine`: formats one line into `buf`,
/// truncating the message rather than failing if it doesn't fit — a
/// logging call should never be able to crash its caller over a long
/// message. Shared by every native backend's `logLine` (they differ
/// only in how the formatted bytes actually get written out).
pub fn formatLogLine(buf: []u8, level: LogLevel, tag: []const u8, message: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "[{s}] {s}: {s}\n", .{ levelLabel(level), tag, message }) catch buf;
}

const testing = std.testing;

test "formatLogLine formats level, tag, and message on one line" {
    var buf: [128]u8 = undefined;
    const line = formatLogLine(&buf, .warn, "auth", "token expired");
    try testing.expectEqualStrings("[WARN] auth: token expired\n", line);
}

test "formatLogLine truncates rather than failing on an oversized message" {
    var buf: [16]u8 = undefined;
    const line = formatLogLine(&buf, .err, "x", "this message is far too long to fit in the buffer");
    try testing.expect(line.len <= buf.len);
}

/// Whole-file read/write/delete via raw Linux syscalls — no libc
/// dependency, so a static lib built from this links into anything.
/// Shared by linux.zig and android.zig: same kernel, same syscalls, even
/// though the two are deliberately not the same platform file otherwise
/// (see linux.zig's doc comment on why Android gets its own file at all).
pub const linux_syscall_fs = struct {
    fn pathZ(buf: *[std.fs.max_path_bytes:0]u8, path: []const u8) ![*:0]const u8 {
        if (path.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return buf[0..path.len :0];
    }

    pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) !([]u8) {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd_raw = std.os.linux.open(path_z, @bitCast(std.os.linux.O{ .ACCMODE = .RDONLY }), 0);
        const signed_fd: isize = @bitCast(fd_raw);
        if (signed_fd < 0) return error.NotFound;
        const fd: i32 = @intCast(fd_raw);
        defer _ = std.os.linux.close(fd);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(alloc);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = std.os.linux.read(fd, &chunk, chunk.len);
            const signed_n: isize = @bitCast(n);
            if (signed_n < 0) return error.Failed;
            if (signed_n == 0) break;
            try buf.appendSlice(alloc, chunk[0..@intCast(signed_n)]);
        }
        return buf.toOwnedSlice(alloc);
    }

    pub fn writeFileAll(path: []const u8, data: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd_raw = std.os.linux.open(path_z, @bitCast(std.os.linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }), 0o644);
        const signed_fd: isize = @bitCast(fd_raw);
        if (signed_fd < 0) return error.Failed;
        const fd: i32 = @intCast(fd_raw);
        defer _ = std.os.linux.close(fd);

        var written: usize = 0;
        while (written < data.len) {
            const n = std.os.linux.write(fd, data[written..].ptr, data.len - written);
            const signed_n: isize = @bitCast(n);
            if (signed_n <= 0) return error.Failed;
            written += @intCast(signed_n);
        }
    }

    pub fn deleteFile(path: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const rc: isize = @bitCast(std.os.linux.unlink(path_z));
        if (rc < 0) return error.NotFound;
    }

    pub fn logLine(level: LogLevel, tag: []const u8, message: []const u8) void {
        var buf: [1024]u8 = undefined;
        const line = formatLogLine(&buf, level, tag, message);
        var written: usize = 0;
        while (written < line.len) {
            const n = std.os.linux.write(2, line[written..].ptr, line.len - written);
            const signed_n: isize = @bitCast(n);
            if (signed_n <= 0) return; // best-effort: a broken stderr fd shouldn't propagate as an error
            written += @intCast(signed_n);
        }
    }
};

/// Same contract, implemented against plain libc (`std.c`) — for
/// targets where libc/libSystem is always linked anyway (Apple) or
/// where a raw-syscall implementation has no obvious single target
/// (`other.zig`'s fallback).
pub const libc_fs = struct {
    extern "c" fn close(fd: c_int) c_int;

    fn pathZ(buf: *[std.fs.max_path_bytes:0]u8, path: []const u8) ![*:0]const u8 {
        if (path.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        return buf[0..path.len :0];
    }

    pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (fd < 0) return error.NotFound;
        defer _ = close(fd);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(alloc);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = std.c.read(fd, &chunk, chunk.len);
            if (n < 0) return error.Failed;
            if (n == 0) break;
            try buf.appendSlice(alloc, chunk[0..@intCast(n)]);
        }
        return buf.toOwnedSlice(alloc);
    }

    pub fn writeFileAll(path: []const u8, data: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        const fd = std.c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o644));
        if (fd < 0) return error.Failed;
        defer _ = close(fd);

        var written: usize = 0;
        while (written < data.len) {
            const n = std.c.write(fd, data[written..].ptr, data.len - written);
            if (n <= 0) return error.Failed;
            written += @intCast(n);
        }
    }

    pub fn deleteFile(path: []const u8) !void {
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const path_z = try pathZ(&path_buf, path);
        if (std.c.unlink(path_z) != 0) return error.NotFound;
    }

    pub fn logLine(level: LogLevel, tag: []const u8, message: []const u8) void {
        var buf: [1024]u8 = undefined;
        const line = formatLogLine(&buf, level, tag, message);
        var written: usize = 0;
        while (written < line.len) {
            const n = std.c.write(2, line[written..].ptr, line.len - written);
            if (n <= 0) return;
            written += @intCast(n);
        }
    }
};
