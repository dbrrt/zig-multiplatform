//! The C ABI surface for the ledger core — what `zmp_abi.h` declares,
//! implemented for real against the runtime's `HandleTable`/`Future`/
//! `EventLoop`. Compiles for both the native static library (iOS/Android/
//! desktop) and the wasm32-freestanding web target from the same source
//! (build.zig wires both).
//!
//! This file is currently hand-written — it is the Phase-0-style "walking
//! skeleton" glue the roadmap calls for, kept deliberately explicit so its
//! shape can be checked against `zmp.abi.json` (see tools/genabi) before a
//! generator is trusted to produce it automatically. Every function below
//! is a direct, mechanical translation of one `pub fn` on `api.Ledger`;
//! the wire types it marshals to/from live in wire.zig, which
//! tools/genabi also reflects on to compute real field layout for the
//! Swift/Kotlin/TS generators (tools/gen-*).

const std = @import("std");
const zmp = @import("zmp");
const api = @import("api");
const wire = @import("wire.zig");
const abihash = @import("abihash");

// wasm32-freestanding has no OS to back page_allocator, so it gets std's
// bump/free-list allocator for that target instead; leak checking during
// development lives in the dedicated `zig build test` targets, not here.
const builtin = @import("builtin");
const use_wasm_allocator = builtin.target.cpu.arch == .wasm32 and builtin.target.os.tag == .freestanding;
const alloc: std.mem.Allocator = if (use_wasm_allocator) std.heap.wasm_allocator else std.heap.page_allocator;

var ledgers: zmp.HandleTable(api.Ledger) = zmp.HandleTable(api.Ledger).init(alloc);
var event_loop: zmp.EventLoop = zmp.EventLoop.init(alloc);

// ---- wire types: defined in wire.zig, the layout genabi reflects on ----

const ZmpCurrency = wire.ZmpCurrency;
const ZmpMoney = wire.ZmpMoney;
const ZmpPerson = wire.ZmpPerson;
const ZmpReceipt = wire.ZmpReceipt;
const ZmpLedgerError = wire.ZmpLedgerError;
const ZmpSyncEventTag = wire.ZmpSyncEventTag;
const ZmpSyncEvent = wire.ZmpSyncEvent;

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

const ZmpHandle = wire.ZmpHandle;

fn toWireHandle(h: zmp.Handle) ZmpHandle {
    return (@as(u64, h.generation) << 32) | @as(u64, h.index);
}
fn fromWireHandle(h: ZmpHandle) zmp.Handle {
    return .{ .index = @truncate(h), .generation = @truncate(h >> 32) };
}

// ---- exported functions: one per pub fn on api.Ledger -------------------

/// A structural fingerprint of `api.zig`'s surface (§ABI versioning) —
/// NOT one of the `zmp_ledger_*` calls above, so it isn't itself part of
/// what changes the hash. A caller (typically a generated binding, right
/// after loading the library) compares this against the `abi_hash` baked
/// into the manifest it was generated from; a mismatch means the binding
/// was generated from a different `api.zig` than this binary was built
/// from — a stale-binding bug caught immediately and by name, instead of
/// as a wrong field offset discovered three calls later.
export fn zmp_abi_hash() u64 {
    return abihash.computeAbiHash(api);
}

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
    const handle = fromWireHandle(h);
    const obj = ledgers.get(handle) orelse return .unknown_person;
    // §4.3: exported objects are externally synchronized by default —
    // lock/unlock bracket every call into `obj` at this one boundary
    // point, so every generated wrapper's calls get it automatically
    // rather than each needing to remember to.
    ledgers.lock(handle);
    defer ledgers.unlock(handle);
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
    const handle = fromWireHandle(h);
    const obj = ledgers.get(handle) orelse return .unknown_person;
    ledgers.lock(handle);
    defer ledgers.unlock(handle);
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
    const handle = fromWireHandle(h);
    const obj = ledgers.get(handle) orelse return .unknown_person;
    ledgers.lock(handle);
    defer ledgers.unlock(handle);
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
            const receipt_wire = ZmpReceipt{
                .settlement_id_ptr = receipt.settlement_id.ptr,
                .settlement_id_len = receipt.settlement_id.len,
                .settled_at_unix_ms = receipt.settled_at_unix_ms,
                .net = toWireMoney(receipt.net),
            };
            self.on_done(.ok, &receipt_wire, self.ctx);
        } else |err| {
            const empty = ZmpReceipt{ .settlement_id_ptr = "", .settlement_id_len = 0, .settled_at_unix_ms = 0, .net = .{ .cents = 0, .currency = .usd } };
            self.on_done(toWireError(err), &empty, self.ctx);
        }
    }
};

/// Fire-and-callback async (§7): returns immediately, `on_done` runs when
/// the caller later drains the event loop (`zmp_run_event_loop`). This is
/// the shape every native platform binding uses — Swift/Kotlin can hand
/// over a genuine C function pointer, so `on_done` firing from inside
/// `event_loop.run()` (called from whatever scheduler that platform's
/// runtime/platform/*.zig backend eventually drives it from) works
/// exactly as shown.
export fn zmp_ledger_settle(h: ZmpHandle, on_done: ZmpSettleCompletionFn, ctx: ?*anyopaque) void {
    const handle = fromWireHandle(h);
    const obj = ledgers.get(handle) orelse return;
    // Locks only the synchronous part of this call (posting the task).
    // The completion task runs later, from inside `zmp_run_event_loop`,
    // decoupled from THIS call entirely — so its guard's context can't
    // be a stack variable the way zmp_ledger_settle_sync's can be; it
    // needs to outlive this function, hence the heap box below, freed by
    // the guard's own unlock (see HandleGuardBox's doc comment).
    ledgers.lock(handle);
    const guard_box = HandleGuardBox.create(handle) catch {
        ledgers.unlock(handle);
        return;
    };
    const fut = obj.settle(&event_loop, guard_box.guard());
    ledgers.unlock(handle);
    const wait = alloc.create(SettleWait) catch return;
    wait.* = .{ .handle = handle, .on_done = on_done, .ctx = ctx };
    fut.onComplete(wait, SettleWait.fire) catch {};
}

/// Heap box for a `Guard`'s context, needed only where the guard must
/// outlive the call that creates it (the async `zmp_ledger_settle`
/// above) — `zmp_ledger_settle_sync` below runs its whole drain inside
/// one call, so a stack-local `zmp.Handle` is enough there and doesn't
/// need this. `unlock` frees the box itself after unlocking: nothing
/// else in this codebase owns it, and `settleAsync`'s posted task calls
/// lock exactly once and unlock exactly once (proven by
/// ledger.zig's own guard test), so freeing on unlock is safe — this
/// box is never touched again after that call.
const HandleGuardBox = struct {
    handle: zmp.Handle,

    fn create(handle: zmp.Handle) !*HandleGuardBox {
        const box = try alloc.create(HandleGuardBox);
        box.* = .{ .handle = handle };
        return box;
    }

    fn guard(self: *HandleGuardBox) zmp.Guard {
        return .{ .ctx = self, .lockFn = lockFn, .unlockFn = unlockAndFreeFn };
    }

    fn lockFn(ctx: ?*anyopaque) void {
        const self: *HandleGuardBox = @ptrCast(@alignCast(ctx.?));
        ledgers.lock(self.handle);
    }

    fn unlockAndFreeFn(ctx: ?*anyopaque) void {
        const self: *HandleGuardBox = @ptrCast(@alignCast(ctx.?));
        ledgers.unlock(self.handle);
        alloc.destroy(self);
    }
};

/// A second, wasm-specific entry point for the same operation — not a
/// second design, a second *presentation* of one honest fact: this v0
/// `EventLoop` (runtime/core/event_loop.zig) is a synchronous FIFO drain,
/// so by the time `event_loop.run()` returns, the task `settle()` just
/// posted has unconditionally already completed. `zmp_ledger_settle`
/// above still requires a genuine C function pointer for `on_done`,
/// which a JS host cannot supply without a wasm indirect-call-table
/// bridge (real work, Phase 2+ scope — see the design doc's §7 and the
/// note in examples/ledger/platforms/web/test/run.mjs). This export
/// sidesteps that specific problem by doing all three steps — start,
/// drain, read the now-guaranteed-resolved result — inside one call,
/// which is exactly what the synchronous event loop already makes true;
/// nothing here is emulated or faked to make it look done.
///
/// Once a real epoll/kqueue/JS-microtask-backed event loop lands (the
/// roadmap's Phase 2/3), completion can no longer be assumed synchronous
/// and this export must be removed — it would silently return whatever
/// was resolved from a PREVIOUS call, not this one.
export fn zmp_ledger_settle_sync(h: ZmpHandle, out_receipt: *ZmpReceipt) ZmpLedgerError {
    const handle = fromWireHandle(h);
    const obj = ledgers.get(handle) orelse return .unknown_person;
    // Held across the drain too, not just the initiating call — and
    // passes `null` for the guard rather than one that would lock this
    // same handle again: this outer lock already covers the task's
    // execution (which happens synchronously inside event_loop.run()
    // below, on this same thread), so a second guard-driven lock
    // attempt on the same non-reentrant mutex would deadlock, not
    // protect anything further. Draining another object's pending task
    // during this same call is still fine — that task's OWN guard (if
    // any) locks a DIFFERENT handle's mutex, not this one.
    ledgers.lock(handle);
    defer ledgers.unlock(handle);
    const fut = obj.settle(&event_loop, null);
    event_loop.run();
    defer {
        fut.deinit();
        alloc.destroy(fut);
    }
    const result = fut.result orelse unreachable; // event_loop.run() just drained the only task that could resolve this future
    if (result) |receipt| {
        out_receipt.* = .{
            .settlement_id_ptr = receipt.settlement_id.ptr,
            .settlement_id_len = receipt.settlement_id.len,
            .settled_at_unix_ms = receipt.settled_at_unix_ms,
            .net = toWireMoney(receipt.net),
        };
        return .ok;
    } else |err| {
        return toWireError(err);
    }
}

/// Per-handle queues backing `zmp_ledger_enable_event_queue` /
/// `zmp_ledger_drain_event` below — the same "synchronous drain makes a
/// polling export honest" reasoning as `zmp_ledger_settle_sync`, applied
/// to events instead of a single completion. `api.Ledger.onSync` takes
/// exactly one listener slot, so a handle using the queue can't also use
/// `zmp_ledger_set_listener`'s native-callback path — a real conflict a
/// production version would need to guard against explicitly; this v0
/// leaves that as the caller's responsibility, same as it leaves picking
/// `zmp_ledger_settle` vs `_settle_sync` to the caller.
var event_queues: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(wire.ZmpSyncEvent)) = .empty;

fn toWireSyncEvent(event: api.SyncEvent) ZmpSyncEvent {
    var event_wire: ZmpSyncEvent = undefined;
    switch (event) {
        .expense_added => |e| {
            event_wire = .{
                .tag = .expense_added,
                .by = .{ .id_ptr = e.by.id.ptr, .id_len = e.by.id.len, .display_name_ptr = e.by.display_name.ptr, .display_name_len = e.by.display_name.len },
                .amount = toWireMoney(e.amount),
                .receipt = undefined,
            };
        },
        .settled => |r| {
            event_wire = .{
                .tag = .settled,
                .by = undefined,
                .amount = undefined,
                .receipt = .{ .settlement_id_ptr = r.settlement_id.ptr, .settlement_id_len = r.settlement_id.len, .settled_at_unix_ms = r.settled_at_unix_ms, .net = toWireMoney(r.net) },
            };
        },
    }
    return event_wire;
}

const QueueBridge = struct {
    handle: u64,

    fn call(ctx: ?*anyopaque, event: api.SyncEvent) void {
        const self: *QueueBridge = @ptrCast(@alignCast(ctx.?));
        const wire_event = toWireSyncEvent(event);
        const entry = event_queues.getPtr(self.handle) orelse return;
        entry.append(alloc, wire_event) catch {};
    }
};

/// Registers the polling bridge in place of a native listener (see the
/// module doc above zmp_ledger_settle_sync for why wasm needs this
/// instead of `zmp_ledger_set_listener`'s function pointer).
export fn zmp_ledger_enable_event_queue(h: ZmpHandle) void {
    const obj = ledgers.get(fromWireHandle(h)) orelse return;
    event_queues.put(alloc, h, .empty) catch return;
    const bridge = alloc.create(QueueBridge) catch return;
    bridge.* = .{ .handle = h };
    obj.onSync(.{ .ctx = bridge, .call = QueueBridge.call });
}

/// Pops one queued event (oldest first) into `out_event`, returning
/// `true`, or returns `false` if the queue is empty. Every event that
/// fired synchronously during a prior `addExpense`/`settle` call is
/// already sitting in the queue by the time this is called — nothing
/// here waits or polls a real async source.
export fn zmp_ledger_drain_event(h: ZmpHandle, out_event: *ZmpSyncEvent) bool {
    const entry = event_queues.getPtr(h) orelse return false;
    if (entry.items.len == 0) return false;
    out_event.* = entry.orderedRemove(0);
    return true;
}

pub const ZmpSyncListenerFn = *const fn (event: *const ZmpSyncEvent, ctx: ?*anyopaque) callconv(.c) void;

const ListenerBridge = struct {
    listener: ZmpSyncListenerFn,
    ctx: ?*anyopaque,

    fn call(ctx: ?*anyopaque, event: api.SyncEvent) void {
        const self: *ListenerBridge = @ptrCast(@alignCast(ctx.?));
        var event_wire = toWireSyncEvent(event);
        self.listener(&event_wire, self.ctx);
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
