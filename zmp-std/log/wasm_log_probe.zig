//! A standalone wasm32-freestanding test module for zmp.log's
//! host-import backend (runtime/platform/wasm.zig) — nothing in
//! examples/ledger currently calls zmp.log, so this is what actually
//! proves `zmp_host_log` works end to end, the same way
//! wasm_store_probe.zig proves the store's host import works.
const zstd = @import("zmp_std");

/// Logs one line at each level. JS asserts on what it captured via the
/// host-import shim — this module has no return value of its own to
/// check, since zmp.log (like real loggers) has no success/failure signal.
export fn run() void {
    zstd.log.debug("probe", "debug line", .{});
    zstd.log.info("probe", "info line, n={d}", .{7});
    zstd.log.warn("probe", "warn line", .{});
    zstd.log.err("probe", "error line: {s}", .{"boom"});
}
