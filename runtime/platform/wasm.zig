//! WebAssembly platform implementation (§5.3) — the platform file that
//! justifies the whole directory existing, because wasm is where the
//! defaults genuinely break:
//!
//! * freestanding (browser) has NO wall clock — the host must inject one.
//!   `zmp_host_now_ms` below is a wasm import the JS glue satisfies with
//!   `Date.now` (see examples/ledger/platforms/web/test/run.mjs). WASI
//!   builds have a real clock through std, so the divergence is handled
//!   here, inside the wasm family, not smeared across the codebase.
//! * blocking is forbidden on the browser main thread, so the
//!   capabilities force async — a zmp-std module that would block reads
//!   `caps.blocking_forbidden` and refuses to compile a sync path.

const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared.zig");

pub const name = "wasm";

const is_wasi = builtin.target.os.tag == .wasi;

pub const caps = @import("platform.zig").Capabilities{
    .has_jni = false,
    .has_objc_runtime = false,
    // Threads exist on wasm only behind SharedArrayBuffer + COOP/COEP
    // headers (§5.3); v0 declares them absent rather than conditionally
    // present, so nothing silently assumes a worker pool.
    .has_threads = false,
    .blocking_forbidden = !is_wasi,
    .has_native_wall_clock = is_wasi,
    // True only for freestanding (the host-import backend below); WASI's
    // real answer needs `path_open`'s rights/fd-table dance, not yet done.
    .has_file_io = !is_wasi,
};

/// Host-provided wall clock for the browser build. The JS glue must
/// register this under `env.zmp_host_now_ms` at instantiation; a module
/// that reaches a clockless code path without it fails at instantiation
/// (a loud, immediate error) rather than reading a wrong time.
extern "env" fn zmp_host_now_ms() f64;

pub fn nowMs() i64 {
    if (is_wasi) {
        // Direct WASI syscall — this is the `readFileAlloc` file below's
        // clock counterpart: found while wiring `has_file_io` through
        // this file, because tools/genabi's wasm32-wasi build compiles
        // this whole file (api.zig imports zmp, which imports platform)
        // even though genabi never calls `Instant.now()` — so a
        // previous version of this line (`std.time.milliTimestamp()`,
        // an API this Zig release removed) compiled cleanly as dead
        // code and would only have failed the moment something called
        // it under wasm32-wasi.
        var ns: std.os.wasi.timestamp_t = undefined;
        _ = std.os.wasi.clock_time_get(.REALTIME, 1, &ns);
        return @intCast(ns / 1_000_000);
    }
    return @intFromFloat(zmp_host_now_ms());
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return base ++ ".wasm";
}

/// Host-provided key-value store for the browser build (freestanding
/// has no filesystem at all — the browser's real equivalent is
/// localStorage/IndexedDB, which is exactly why this is a host import
/// rather than a syscall, same reasoning as `zmp_host_now_ms` above).
/// `path` doubles as the storage key.
///
/// Two-call protocol for `get`, since the value's length isn't known
/// ahead of a call: passing `out_cap = 0` returns the value's real
/// length (or -1 if the key is missing) without writing anything; the
/// caller then allocates that many bytes and calls again to fill them.
extern "env" fn zmp_host_store_get(key_ptr: [*]const u8, key_len: usize, out_ptr: [*]u8, out_cap: usize) i32;
extern "env" fn zmp_host_store_set(key_ptr: [*]const u8, key_len: usize, val_ptr: [*]const u8, val_len: usize) void;
extern "env" fn zmp_host_store_delete(key_ptr: [*]const u8, key_len: usize) void;

pub fn readFileAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (is_wasi) return error.NotImplementedOnThisPlatform;
    var probe: [1]u8 = undefined;
    const needed = zmp_host_store_get(path.ptr, path.len, &probe, 0);
    if (needed < 0) return error.NotFound;
    const len: usize = @intCast(needed);
    const buf = try alloc.alloc(u8, len);
    errdefer alloc.free(buf);
    if (len > 0) _ = zmp_host_store_get(path.ptr, path.len, buf.ptr, buf.len);
    return buf;
}

pub fn writeFileAll(path: []const u8, data: []const u8) !void {
    if (is_wasi) return error.NotImplementedOnThisPlatform;
    zmp_host_store_set(path.ptr, path.len, data.ptr, data.len);
}

pub fn deleteFile(path: []const u8) !void {
    if (is_wasi) return error.NotImplementedOnThisPlatform;
    zmp_host_store_delete(path.ptr, path.len);
}

/// Host-provided logging for the browser build — `console.log`/`warn`/
/// `error`, chosen by `level`, is the real destination; there is no
/// stderr in a browser tab at all. WASI, unlike the store above, has a
/// straightforward `fd_write`-to-stderr path already proven in
/// tools/genabi/main.zig's `writeStdout`, so it gets a real
/// implementation here rather than another `NotImplementedOnThisPlatform`.
extern "env" fn zmp_host_log(level: i32, tag_ptr: [*]const u8, tag_len: usize, msg_ptr: [*]const u8, msg_len: usize) void;

pub fn logLine(level: @import("platform.zig").LogLevel, tag: []const u8, message: []const u8) void {
    if (is_wasi) {
        var buf: [1024]u8 = undefined;
        const line = shared.formatLogLine(&buf, level, tag, message);
        const iov = [1]std.os.wasi.ciovec_t{.{ .base = line.ptr, .len = line.len }};
        var nwritten: usize = 0;
        _ = std.os.wasi.fd_write(2, &iov, 1, &nwritten);
        return;
    }
    zmp_host_log(@intFromEnum(level), tag.ptr, tag.len, message.ptr, message.len);
}
