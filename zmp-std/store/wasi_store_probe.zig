//! A standalone wasm32-wasi test module for zmp.store's WASI file-I/O
//! backend (runtime/platform/wasm.zig's `wasi_fs`) — proves the real
//! `path_open`/`fd_read`/`fd_write`/`path_unlink_file` plumbing works
//! against an actual preopened directory, the same way
//! wasm_store_probe.zig proves the freestanding host-import backend
//! works. Run under Node's WASI implementation with a real `--preopens`
//! mapping (see test/wasi_store_probe.test.mjs), not simulated.
const store_mod = @import("store.zig");
const std = @import("std");

var gpa = std.heap.wasm_allocator;

/// A no-op command entry point purely so Zig emits `_start` — Node's
/// WASI implementation refuses to let ANY wasi import run
/// (`ERR_WASI_NOT_STARTED`) until `wasi.start()` is called, even for a
/// module that never calls `_start` itself for real work; the harness
/// calls `wasi.start(instance)` once (running this no-op), then calls
/// `run` directly as an ordinary export.
pub fn main() void {}

/// `dir_path` is the preopened directory's virtual path as WASI sees it
/// (e.g. "/data", mapped by the host to a real host directory) — the
/// probe writes its test file at `dir_path ++ "/settings"`. Returns 1 on
/// success, 0 on any failure.
export fn run(dir_path_ptr: [*]const u8, dir_path_len: usize) i32 {
    const dir_path = dir_path_ptr[0..dir_path_len];
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/settings", .{dir_path}) catch return 0;

    {
        var store = store_mod.Store.init(gpa);
        defer store.deinit();
        store.set("theme", "dark") catch return 0;
        store.save(path) catch return 0;
    }

    var loaded = store_mod.Store.init(gpa);
    defer loaded.deinit();
    loaded.load(path) catch return 0;
    const value = loaded.get("theme") orelse return 0;
    if (!std.mem.eql(u8, value, "dark")) return 0;
    if (loaded.count() != 1) return 0;

    const zmp = @import("zmp");
    zmp.platform.deleteFile(path) catch return 0;

    var after_delete = store_mod.Store.init(gpa);
    defer after_delete.deinit();
    after_delete.load(path) catch return 0;
    if (after_delete.count() != 0) return 0;

    return 1;
}
