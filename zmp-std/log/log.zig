//! `zmp.log` — the Kermit/Napier analogue from §6's table: structured,
//! leveled logging with a tag, real on every platform (stderr natively,
//! a `console.log`/`warn`/`error` host import on the browser — see
//! `runtime/platform/wasm.zig` — and a WASI `fd_write`, all through
//! `zmp.platform.logLine`). Formatting is comptime `fmt`/runtime `args`,
//! the same shape as `std.log`, so it reads familiar to anyone who's
//! used Zig's own logger.

const builtin = @import("builtin");
const std = @import("std");
const zmp = @import("zmp");
const testing = std.testing;

pub const Level = zmp.platform.LogLevel;

/// Formats `fmt`/`args` and forwards one line to `zmp.platform.logLine`.
/// Silently truncates rather than failing on an oversized message — see
/// the doc comment on `zmp.platform.logLine` for why a logging call has
/// no error channel at all.
pub fn log(comptime level: Level, tag: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [960]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    zmp.platform.logLine(level, tag, message);
}

pub fn debug(tag: []const u8, comptime fmt: []const u8, args: anytype) void {
    log(.debug, tag, fmt, args);
}
pub fn info(tag: []const u8, comptime fmt: []const u8, args: anytype) void {
    log(.info, tag, fmt, args);
}
pub fn warn(tag: []const u8, comptime fmt: []const u8, args: anytype) void {
    log(.warn, tag, fmt, args);
}
pub fn err(tag: []const u8, comptime fmt: []const u8, args: anytype) void {
    log(.err, tag, fmt, args);
}

test "log formats arguments the same way std.fmt does, callable at every level" {
    // No return value to assert on (see zmp.platform.logLine's doc
    // comment) — this proves formatting-with-args doesn't crash across
    // the whole API surface, the same "callable, real backend" smoke
    // test runtime/platform/platform.zig's own logLine test performs.
    //
    // Silenced the same way and for the same reason as that test: the
    // real write(2) still happens, just pointed at /dev/null instead of
    // the terminal, so this passing test doesn't trip zig 0.16's build
    // runner into printing a misleading "failed command:" line for a
    // step whose captured stderr merely happens to be non-empty.
    silenceRealStderr(struct {
        fn run() void {
            debug("test", "count = {d}", .{42});
            info("test", "user {s} signed in", .{"alice"});
            warn("test", "retry {d}/{d}", .{ 2, 3 });
            err("test", "failed: {s}", .{"timeout"});
        }
    }.run);
}

/// See `runtime/platform/platform.zig`'s copy of this same helper for
/// the full rationale — duplicated rather than shared across a module
/// boundary for a two-call-site, test-only helper.
fn silenceRealStderr(run: fn () void) void {
    if (builtin.os.tag != .linux) {
        run();
        return;
    }
    const linux = std.os.linux;
    const devnull_raw = linux.open("/dev/null", linux.O{ .ACCMODE = .WRONLY }, 0);
    const devnull_fd: isize = @bitCast(devnull_raw);
    if (devnull_fd < 0) {
        run();
        return;
    }
    const saved_raw = linux.dup(2);
    const saved_fd: isize = @bitCast(saved_raw);
    if (saved_fd < 0) {
        _ = linux.close(@intCast(devnull_fd));
        run();
        return;
    }
    _ = linux.dup2(@intCast(devnull_fd), 2);
    run();
    _ = linux.dup2(@intCast(saved_fd), 2);
    _ = linux.close(@intCast(saved_fd));
    _ = linux.close(@intCast(devnull_fd));
}
