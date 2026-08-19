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
};

/// Host-provided wall clock for the browser build. The JS glue must
/// register this under `env.zmp_host_now_ms` at instantiation; a module
/// that reaches a clockless code path without it fails at instantiation
/// (a loud, immediate error) rather than reading a wrong time.
extern "env" fn zmp_host_now_ms() f64;

pub fn nowMs() i64 {
    if (is_wasi) return std.time.milliTimestamp();
    return @intFromFloat(zmp_host_now_ms());
}

pub fn sharedLibFileName(comptime base: []const u8) []const u8 {
    return base ++ ".wasm";
}
