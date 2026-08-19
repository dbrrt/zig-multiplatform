//! The C ABI surface for the ledger core — what `zmp_abi.h` declares,
//! implemented for real against the runtime's `HandleTable`/`Future`/
//! `EventLoop`. Compiles for both the native static library (iOS/Android/
//! desktop) and the wasm32-freestanding web target from the same source
//! (build.zig wires both).
//!
//! This file is currently hand-written — it is the Phase-0-style "walking
//! skeleton" glue the roadmap calls for, kept deliberately explicit so its
//! shape can be checked against `zmp.abi.json` (see tools/genabi) before a
//! generator is trusted to produce it automatically. That generator is
//! the natural next increment; nothing here is architecturally hidden
//! from it — every function below is a direct, mechanical translation of
//! one `pub fn` on `api.Ledger`.

const std = @import("std");
const zmp = @import("zmp");
const api = @import("api");

// wasm32-freestanding has no OS to back page_allocator, so it gets std's
// bump/free-list allocator for that target instead; leak checking during
// development lives in the dedicated `zig build test` targets, not here.
const builtin = @import("builtin");
const use_wasm_allocator = builtin.target.cpu.arch == .wasm32 and builtin.target.os.tag == .freestanding;
const alloc: std.mem.Allocator = if (use_wasm_allocator) std.heap.wasm_allocator else std.heap.page_allocator;

var ledgers: zmp.HandleTable(api.Ledger) = zmp.HandleTable(api.Ledger).init(alloc);
var event_loop: zmp.EventLoop = zmp.EventLoop.init(alloc);

// ---- wire types: mirror zmp_abi.h exactly, field for field -------------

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

fn toWireError(err: api.LedgerError) ZmpLedgerError {
    return switch (err) {
        error.UnknownPerson => .unknown_person,
        error.CurrencyMismatch => .currency_mismatch,
        error.InsufficientFunds => .insufficient_funds,
        error.AlreadySettled => .already_settled,
    };
}

fn toWireCurrency(c: api.Currency) ZmpCurrency {
    return switch (c) {
        .usd => .usd,
        .eur => .eur,
        .chf => .chf,
    };
}

fn fromWireCurrency(c: ZmpCurrency) api.Currency {
    return switch (c) {
        .usd => .usd,
        .eur => .eur,
        .chf => .chf,
    };
}

fn fromWirePerson(p: ZmpPerson) api.Person {
    return .{
        .id = p.id_ptr[0..p.id_len],
        .display_name = p.display_name_ptr[0..p.display_name_len],
    };
}

fn toWireMoney(m: api.Money) ZmpMoney {
    return .{ .cents = m.cents, .currency = toWireCurrency(m.currency) };
}

// A plain u64, not an extern struct — see the comment on `zmp_handle` in
// zmp_abi.h for why. Index in the low 32 bits, generation in the high 32.
pub const ZmpHandle = u64;

fn toWireHandle(h: zmp.Handle) ZmpHandle {
    return (@as(u64, h.generation) << 32) | @as(u64, h.index);
}
fn fromWireHandle(h: ZmpHandle) zmp.Handle {
    return .{ .index = @truncate(h), .generation = @truncate(h >> 32) };
}

// ---- exported functions: one per pub fn on api.Ledger -------------------

export fn zmp_ledger_init(group_name_ptr: [*]const u8, group_name_len: usize, out_handle: *ZmpHandle) ZmpLedgerError {
    const instance = api.Ledger.init(alloc, group_name_ptr[0..group_name_len]) catch return .insufficient_funds;
    const h = ledgers.create(instance) catch return .insufficient_funds;
    out_handle.* = toWireHandle(h);
    return .ok;
}

export fn zmp_ledger_retain(h: ZmpHandle) void {
    ledgers.retain(fromWireHandle(h));
}

export fn zmp_ledger_release(h: ZmpHandle) void {
    ledgers.release(fromWireHandle(h));
}

export fn zmp_ledger_add_person(h: ZmpHandle, person: *const ZmpPerson) ZmpLedgerError {
    const obj = ledgers.get(fromWireHandle(h)) orelse return .unknown_person;
    obj.addPerson(fromWirePerson(person.*)) catch return .insufficient_funds;
    return .ok;
}

export fn zmp_ledger_add_expense(
    h: ZmpHandle,
    paid_by: *const ZmpPerson,
    amount: *const ZmpMoney,
    split_among_ptr: [*]const ZmpPerson,
    split_among_len: usize,
) ZmpLedgerError {
    const obj = ledgers.get(fromWireHandle(h)) orelse return .unknown_person;
    var buf: [64]api.Person = undefined;
    const n = @min(split_among_len, buf.len);
    for (0..n) |i| buf[i] = fromWirePerson(split_among_ptr[i]);
    obj.addExpense(
        fromWirePerson(paid_by.*),
        .{ .cents = amount.cents, .currency = fromWireCurrency(amount.currency) },
        buf[0..n],
    ) catch |err| return toWireError(err);
    return .ok;
}

export fn zmp_ledger_balance_of(h: ZmpHandle, person: *const ZmpPerson, out_money: *ZmpMoney) ZmpLedgerError {
    const obj = ledgers.get(fromWireHandle(h)) orelse return .unknown_person;
    const money = obj.balanceOf(fromWirePerson(person.*)) catch |err| return toWireError(err);
    out_money.* = toWireMoney(money);
    return .ok;
}

pub const ZmpSettleCompletionFn = *const fn (err: ZmpLedgerError, receipt: *const ZmpReceipt, ctx: ?*anyopaque) callconv(.c) void;

const SettleWait = struct {
    handle: zmp.Handle,
    on_done: ZmpSettleCompletionFn,
    ctx: ?*anyopaque,

    fn fire(ctx: ?*anyopaque, value: api.LedgerError!api.Receipt) void {
        const self: *SettleWait = @ptrCast(@alignCast(ctx.?));
        defer alloc.destroy(self);
        if (value) |receipt| {
            const wire = ZmpReceipt{
                .settlement_id_ptr = receipt.settlement_id.ptr,
                .settlement_id_len = receipt.settlement_id.len,
                .settled_at_unix_ms = receipt.settled_at_unix_ms,
                .net = toWireMoney(receipt.net),
            };
            self.on_done(.ok, &wire, self.ctx);
        } else |err| {
            const empty = ZmpReceipt{ .settlement_id_ptr = "", .settlement_id_len = 0, .settled_at_unix_ms = 0, .net = .{ .cents = 0, .currency = .usd } };
            self.on_done(toWireError(err), &empty, self.ctx);
        }
    }
};

/// Fire-and-callback async (§7): returns immediately, `on_done` runs when
/// the caller later drains the event loop (`zmp_run_event_loop`).
export fn zmp_ledger_settle(h: ZmpHandle, on_done: ZmpSettleCompletionFn, ctx: ?*anyopaque) void {
    const obj = ledgers.get(fromWireHandle(h)) orelse return;
    const fut = obj.settle(&event_loop);
    const wait = alloc.create(SettleWait) catch return;
    wait.* = .{ .handle = fromWireHandle(h), .on_done = on_done, .ctx = ctx };
    fut.onComplete(wait, SettleWait.fire) catch {};
}

pub const ZmpSyncListenerFn = *const fn (event: *const ZmpSyncEvent, ctx: ?*anyopaque) callconv(.c) void;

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

const ListenerBridge = struct {
    listener: ZmpSyncListenerFn,
    ctx: ?*anyopaque,

    fn call(ctx: ?*anyopaque, event: api.SyncEvent) void {
        const self: *ListenerBridge = @ptrCast(@alignCast(ctx.?));
        var wire: ZmpSyncEvent = undefined;
        switch (event) {
            .expense_added => |e| {
                wire = .{
                    .tag = .expense_added,
                    .by = .{ .id_ptr = e.by.id.ptr, .id_len = e.by.id.len, .display_name_ptr = e.by.display_name.ptr, .display_name_len = e.by.display_name.len },
                    .amount = toWireMoney(e.amount),
                    .receipt = undefined,
                };
            },
            .settled => |r| {
                wire = .{
                    .tag = .settled,
                    .by = undefined,
                    .amount = undefined,
                    .receipt = .{ .settlement_id_ptr = r.settlement_id.ptr, .settlement_id_len = r.settlement_id.len, .settled_at_unix_ms = r.settled_at_unix_ms, .net = toWireMoney(r.net) },
                };
            },
        }
        self.listener(&wire, self.ctx);
    }
};

export fn zmp_ledger_set_listener(h: ZmpHandle, listener: ZmpSyncListenerFn, ctx: ?*anyopaque) void {
    const obj = ledgers.get(fromWireHandle(h)) orelse return;
    const bridge = alloc.create(ListenerBridge) catch return;
    bridge.* = .{ .listener = listener, .ctx = ctx };
    obj.onSync(.{ .ctx = bridge, .call = ListenerBridge.call });
}

/// Raw allocate/free pair exported so a host with no native heap of its
/// own — the browser, most concretely — can stage bytes (a person's id,
/// a group name) into this module's linear memory before calling in,
/// rather than the generator having to reimplement Zig's allocator
/// protocol on the JS side.
export fn zmp_alloc(len: usize) ?[*]u8 {
    const buf = alloc.alloc(u8, len) catch return null;
    return buf.ptr;
}

export fn zmp_free(ptr: [*]u8, len: usize) void {
    alloc.free(ptr[0..len]);
}

/// Drains pending async work (settle callbacks, etc). A real native build
/// drives this from a platform-appropriate scheduler; the wasm/web build
/// calls it explicitly after every host-side await, since the browser
/// event loop is what the host runs, not this one (§5.3, §7).
export fn zmp_run_event_loop() void {
    event_loop.run();
}
