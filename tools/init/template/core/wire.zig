//! The C ABI's wire types, as Zig types — the ground truth `tools/genabi`
//! reflects on (via `@offsetOf`/`@sizeOf`) to compute real field layout
//! for any binding generator, and that `lib.zig` implements against.
//! See examples/ledger/core/wire.zig in the ZMP repo for why this file
//! exists separately from lib.zig at all.

pub const ZmpCounterError = enum(c_int) {
    ok = 0,
    would_go_negative = 1,
    persist_failed = 2,
};

/// A bare u64, not an extern struct — see the comment on `zmp_handle` in
/// counter_abi.h for why every ZMP object handle takes this shape.
pub const ZmpHandle = u64;
