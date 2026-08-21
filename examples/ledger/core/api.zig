//! The public surface of the "ledger" example core.
//!
//! This file *is* the interface definition — there is no separate .idl/
//! .udl. `tools/genabi` walks it via comptime reflection and emits
//! `zmp.abi.json`; the Swift/Kotlin/TypeScript generators under
//! ../../tools turn that manifest into the files under ../ios, ../android,
//! and ../web.
//!
//! Classification is structural, not annotation-driven: a pub struct with
//! any pub fn is an *object* (has identity, lives behind a Handle,
//! refcounted); a pub struct with only fields is a *record* (copied by
//! value across the boundary). `zmp.exported` is a readability marker —
//! see its doc comment in runtime/zmp.zig.

const std = @import("std");
const zmp = @import("zmp");
const ledger = @import("ledger.zig");

pub const Currency = enum {
    usd,
    eur,
    chf,
};

/// Plain data — crosses the FFI boundary by value (§4.1: "records copy").
pub const Money = struct {
    cents: i64,
    currency: Currency,
};

pub const Person = struct {
    id: []const u8,
    display_name: []const u8,
};

pub const Receipt = struct {
    settlement_id: []const u8,
    settled_at_unix_ms: i64,
    net: Money,
};

/// Closed error set → exhaustive Swift Error enum / Kotlin sealed class /
/// TS discriminated union. No case can be added silently on one platform
/// and forgotten on another.
pub const LedgerError = error{
    UnknownPerson,
    CurrencyMismatch,
    InsufficientFunds,
    AlreadySettled,
};

/// Event delivered to the host-registered listener (§4.1: callbacks).
pub const SyncEvent = union(enum) {
    expense_added: struct { by: Person, amount: Money },
    settled: Receipt,
};

/// `zmp.exported` marks a type with identity: instances live behind an
/// opaque, generation-counted handle (§4.1) and are refcounted by the
/// host's own GC hooks (Swift `deinit`, Kotlin `Cleaner`, JS
/// `FinalizationRegistry`).
pub const Ledger = zmp.exported(struct {
    const Self = @This();
    inner: ledger.Ledger,

    pub fn init(alloc: std.mem.Allocator, group_name: []const u8) !Self {
        return .{ .inner = try ledger.Ledger.init(alloc, group_name) };
    }

    pub fn deinit(self: *Self) void {
        self.inner.deinit();
    }

    pub fn addPerson(self: *Self, person: Person) LedgerError!void {
        // `LedgerError!void`, not `!void`: an inferred error set gets a
        // compiler-generated anonymous name in the manifest (genabi
        // resolves it correctly, but no generator could give it a clean
        // Swift/Kotlin/TS case name). Every exported method returns a
        // *named* error set for exactly this reason — see tools/genabi.
        // The only failure mode here is allocation, which a v0 host
        // binding surfaces as an ordinary domain error rather than a
        // separate OOM case; a hardened build would add one.
        self.inner.addPerson(person) catch return error.InsufficientFunds;
    }

    pub fn addExpense(self: *Self, paid_by: Person, amount: Money, split_among: []const Person) LedgerError!void {
        return self.inner.addExpense(paid_by, amount, split_among);
    }

    /// Records-in, records-out: point-in-time balance, no allocation retained.
    pub fn balanceOf(self: *Self, person: Person) LedgerError!Money {
        return self.inner.balanceOf(person);
    }

    /// Async boundary (§7): generated as `async throws` in Swift, `suspend
    /// fun` in Kotlin, a `Promise` in TS — all from one `zmp.Future(T)`.
    /// `guard` is the §4.3 locking hook lib.zig supplies so the posted
    /// completion task locks this object while it runs — see the doc
    /// comment on `ledger.Ledger.settleAsync` for why domain logic itself
    /// stays oblivious to what's actually being locked.
    pub fn settle(self: *Self, loop: *zmp.EventLoop, guard: ?zmp.Guard) *zmp.Future(LedgerError!Receipt) {
        return self.inner.settleAsync(loop, guard);
    }

    /// Callback registration (§4.1). The generated wrapper turns this into
    /// a native closure/listener parameter and owns the trampoline.
    pub fn onSync(self: *Self, listener: zmp.Callback(SyncEvent)) void {
        self.inner.setListener(listener);
    }
});
