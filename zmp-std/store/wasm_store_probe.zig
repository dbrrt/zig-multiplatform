//! A standalone wasm32-freestanding test module for zmp.store's
//! host-import backend (runtime/platform/wasm.zig) — nothing in
//! examples/ledger currently calls Store, so this is what actually
//! proves `zmp_host_store_get`/`_set`/`_delete` work end to end, the
//! same way examples/ledger/platforms/web/test/run.mjs proves
//! `zmp_host_now_ms` works: compile for the real target, run under a
//! real host-import shim, assert on the result.
const store_mod = @import("store.zig");

var gpa = std.heap.wasm_allocator;
const std = @import("std");

/// Runs a save/load round-trip through the real host-import path and
/// returns 1 on success, 0 on any failure — checked from JS via
/// `instance.exports.run() === 1`.
export fn run() i32 {
    var store = store_mod.Store.init(gpa);
    defer store.deinit();

    store.set("theme", "dark") catch return 0;
    store.save("settings") catch return 0;

    var loaded = store_mod.Store.init(gpa);
    defer loaded.deinit();
    loaded.load("settings") catch return 0;

    const value = loaded.get("theme") orelse return 0;
    if (!std.mem.eql(u8, value, "dark")) return 0;
    if (loaded.count() != 1) return 0;

    // Also prove delete propagates through the real host import.
    const del_path = "to-delete";
    var d = store_mod.Store.init(gpa);
    defer d.deinit();
    d.set("x", "y") catch return 0;
    d.save(del_path) catch return 0;
    const zmp = @import("zmp");
    zmp.platform.deleteFile(del_path) catch return 0;
    var after_delete = store_mod.Store.init(gpa);
    defer after_delete.deinit();
    after_delete.load(del_path) catch return 0;
    if (after_delete.count() != 0) return 0; // deleted key: load finds nothing

    return 1;
}
