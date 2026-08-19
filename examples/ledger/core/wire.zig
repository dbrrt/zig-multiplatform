//! The C ABI's wire types, as Zig `extern struct`s — the byte-for-byte
//! ground truth for `zmp_abi.h`. Split out of `lib.zig` for one reason:
//! `tools/genabi` imports this file directly to compute *real* field
//! offsets and sizes via `@offsetOf`/`@sizeOf` and attach them to
//! `zmp.abi.json`, so the marshaling code in every generator (gen-swift,
//! gen-kotlin, gen-ts) is derived from Zig's own compiler rather than
//! hand-copied from this file into three languages independently — the
//! same "comptime reflection replaces IDL" bet the whole framework makes,
//! applied to layout instead of just names and signatures. `lib.zig`
//! imports these types too, so the implementation and the layout the
//! generators see can never drift apart.

pub const ZmpCurrency = enum(c_int) { usd = 0, eur = 1, chf = 2 };

pub const ZmpMoney = extern struct {
    cents: i64,
    currency: ZmpCurrency,
};

pub const ZmpPerson = extern struct {
    id_ptr: [*]const u8,
    id_len: usize,
    display_name_ptr: [*]const u8,
    display_name_len: usize,
};

pub const ZmpReceipt = extern struct {
    settlement_id_ptr: [*]const u8,
    settlement_id_len: usize,
    settled_at_unix_ms: i64,
    net: ZmpMoney,
};

pub const ZmpLedgerError = enum(c_int) {
    ok = 0,
    unknown_person = 1,
    currency_mismatch = 2,
    insufficient_funds = 3,
    already_settled = 4,
};

/// A plain u64, not an extern struct — see the comment on `zmp_handle` in
/// zmp_abi.h for why. Index in the low 32 bits, generation in the high 32.
pub const ZmpHandle = u64;

pub const ZmpSyncEventTag = enum(c_int) { expense_added = 0, settled = 1 };
pub const ZmpSyncEvent = extern struct {
    tag: ZmpSyncEventTag,
    // v0: a tagged union kept simple for the C ABI by carrying both
    // payload shapes inline rather than as a real C union — avoids
    // alignment foot-guns across three FFI targets for a first cut.
    by: ZmpPerson,
    amount: ZmpMoney,
    receipt: ZmpReceipt,
};
