//! A standalone wasm32-freestanding test module for zmp.crypto's
//! randomBytes host-import backend (runtime/platform/wasm.zig) — nothing
//! in examples/ledger currently calls it, so this proves
//! `zmp_host_random_bytes` works end to end, the same way
//! wasm_store_probe.zig / wasm_log_probe.zig prove their own host imports.
const zstd = @import("zmp_std");

var buf_a: [16]u8 = undefined;
var buf_b: [16]u8 = undefined;

/// Fills two buffers via the real host import and hands both back to JS
/// (as a pointer/length pair each) so the assertions — "not all zero",
/// "the two calls differ" — live in the test harness, not baked into the
/// probe itself.
export fn fillA() [*]u8 {
    zstd.crypto.randomBytes(&buf_a);
    return &buf_a;
}
export fn fillB() [*]u8 {
    zstd.crypto.randomBytes(&buf_b);
    return &buf_b;
}
export fn bufLen() usize {
    return buf_a.len;
}
