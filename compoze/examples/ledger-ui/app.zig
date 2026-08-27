//! The ledger demo as a compoze app: the SAME five-pane screen the
//! hand-written GTK4 shell (examples/ledger/platforms/linux-gtk/main.c)
//! builds widget by widget, expressed as one `view` function over one
//! `State` — People / Add expense / Balances / Settlement / Activity.
//!
//! The domain core is called directly, Zig-to-Zig (examples/ledger/core/
//! api.zig) — no C ABI in the middle. The one discipline this file keeps
//! anyway is the framework's callback contract: the `onSync` listener
//! PUBLISHES ONLY (append a log line, set a dirty flag) and never calls
//! back into the ledger or into compoze. Direct Zig usage has no lock to
//! deadlock on, but lib.zig's exported surface fires listeners while
//! holding the object's non-recursive lock — following the publish-only
//! rule here keeps this file correct verbatim if it ever moves behind
//! the C ABI.

const std = @import("std");
const compoze = @import("compoze");
const zmp = @import("zmp");
const api = @import("api");
const fmt = @import("fmt.zig");

pub const view = @import("view.zig").view;

pub const Msg = enum {
    name_changed,
    add_person,
    payer_selected,
    amount_changed,
    currency_selected,
    split_toggled,
    add_expense,
    settle,
};

pub const Person = struct {
    id: []const u8, // owned
    name: []const u8, // owned
};

pub const LogLine = struct {
    seq: u32,
    text: []const u8, // owned
};

const SettleFuture = zmp.Future(api.LedgerError!api.Receipt);

pub const State = struct {
    alloc: std.mem.Allocator,
    ledger: api.Ledger,
    loop: *zmp.EventLoop, // heap: the settle task holds it across ticks
    people: std.ArrayListUnmanaged(Person) = .empty,
    name_draft: []const u8 = "", // owned (empty literal frees as a no-op)
    amount_draft: []const u8 = "", // owned
    payer_id: ?[]const u8 = null, // owned
    currency: []const u8 = "USD", // always one of the static codes below
    split: std.ArrayListUnmanaged(bool) = .empty, // parallel to people
    status: []const u8 = "", // static strings only, never freed
    balances: std.ArrayListUnmanaged([]const u8) = .empty, // owned rows
    log: std.ArrayListUnmanaged(LogLine) = .empty, // owned lines
    log_seq: u32 = 0,
    receipt: []const u8 = "", // owned
    settling: bool = false,
    balances_dirty: bool = false,
    listener_armed: bool = false,
    pending_settle: ?*SettleFuture = null,
};

const currency_codes = [_][]const u8{ "USD", "EUR", "CHF" };

pub fn init(alloc: std.mem.Allocator) !State {
    const loop = try alloc.create(zmp.EventLoop);
    errdefer alloc.destroy(loop);
    loop.* = zmp.EventLoop.init(alloc);
    return .{
        .alloc = alloc,
        .ledger = try api.Ledger.init(alloc, "compoze-demo"),
        .loop = loop,
    };
    // NOTE: the onSync listener is NOT registered here. Its context must
    // be a *State with a stable address, and `init` returns State by
    // value — the address it has here is not the address it lives at.
    // `armListener` registers it lazily from update/tickHook, which
    // receive the final, stable pointer; no event can fire before the
    // first update, so nothing is missed.
}

pub fn deinit(state: *State) void {
    // Drain the loop first: a still-queued settle task holds pointers
    // into this State and must run (and resolve its future) before we
    // tear anything down.
    state.loop.run();
    reapSettle(state);

    const a = state.alloc;
    for (state.people.items) |p| {
        a.free(p.id);
        a.free(p.name);
    }
    state.people.deinit(a);
    state.split.deinit(a);
    a.free(state.name_draft);
    a.free(state.amount_draft);
    if (state.payer_id) |id| a.free(id);
    for (state.balances.items) |row| a.free(row);
    state.balances.deinit(a);
    for (state.log.items) |line| a.free(line.text);
    state.log.deinit(a);
    a.free(state.receipt);
    state.ledger.deinit();
    state.loop.deinit();
    a.destroy(state.loop);
}

pub fn update(state: *State, msg: Msg, ev: compoze.Event) void {
    armListener(state);
    doUpdate(state, msg, ev);
    syncDerived(state);
}

/// The host's periodic pump: drains settle completions posted to the
/// event loop, reaps the finished future, and refreshes derived rows.
pub fn tickHook(state: *State) void {
    armListener(state);
    state.loop.run();
    reapSettle(state);
    syncDerived(state);
}

fn doUpdate(state: *State, msg: Msg, ev: compoze.Event) void {
    switch (msg) {
        .name_changed => setOwned(state, &state.name_draft, ev.text),

        .add_person => {
            const name = std.mem.trim(u8, state.name_draft, " \t\r\n");
            if (name.len == 0) {
                state.status = "enter a name first";
                return;
            }
            const a = state.alloc;
            const id = a.dupe(u8, name) catch @panic("OOM");
            for (id, 0..) |ch, i| id[i] = std.ascii.toLower(ch);
            const owned_name = a.dupe(u8, name) catch @panic("OOM");
            state.ledger.addPerson(.{ .id = id, .display_name = owned_name }) catch |e| {
                a.free(id);
                a.free(owned_name);
                state.status = errorMessage(e);
                return;
            };
            state.people.append(a, .{ .id = id, .name = owned_name }) catch @panic("OOM");
            state.split.append(a, true) catch @panic("OOM");
            if (state.payer_id == null)
                state.payer_id = a.dupe(u8, id) catch @panic("OOM");
            setOwned(state, &state.name_draft, "");
            state.status = "";
            state.balances_dirty = true;
        },

        .payer_selected => {
            const copy = state.alloc.dupe(u8, ev.text) catch @panic("OOM");
            if (state.payer_id) |old| state.alloc.free(old);
            state.payer_id = copy;
        },

        .amount_changed => setOwned(state, &state.amount_draft, ev.text),

        .currency_selected => {
            // Store the matching STATIC code so `currency` is never owned.
            for (currency_codes) |code| {
                if (std.mem.eql(u8, code, ev.text)) {
                    state.currency = code;
                    return;
                }
            }
        },

        .split_toggled => {
            const key = ev.node_key orelse return;
            for (state.people.items, 0..) |p, i| {
                if (std.mem.eql(u8, p.id, key)) {
                    state.split.items[i] = !state.split.items[i];
                    return;
                }
            }
        },

        .add_expense => {
            const cents = fmt.parseCents(state.amount_draft) orelse {
                state.status = "Amount must be a positive number";
                return;
            };
            if (cents <= 0) {
                state.status = "Amount must be a positive number";
                return;
            }
            const payer = findPerson(state, state.payer_id orelse "") orelse {
                state.status = "add a person first";
                return;
            };
            const a = state.alloc;
            const buf = a.alloc(api.Person, state.people.items.len) catch @panic("OOM");
            defer a.free(buf);
            var n: usize = 0;
            for (state.people.items, state.split.items) |p, flagged| {
                if (flagged) {
                    buf[n] = .{ .id = p.id, .display_name = p.name };
                    n += 1;
                }
            }
            if (n == 0) {
                state.status = "Pick at least one person";
                return;
            }
            state.ledger.addExpense(
                .{ .id = payer.id, .display_name = payer.name },
                .{ .cents = cents, .currency = apiCurrency(state.currency) },
                buf[0..n],
            ) catch |e| {
                state.status = errorMessage(e);
                return;
            };
            // The onSync listener already appended the log line and set
            // balances_dirty, synchronously, before addExpense returned.
            state.status = "";
        },

        .settle => {
            if (state.settling) return;
            state.settling = true;
            setOwned(state, &state.receipt, "Settling…");
            const fut = state.ledger.settle(state.loop, null);
            state.pending_settle = fut;
            // Fires later, from inside loop.run() in tickHook. It only
            // writes State — it must not touch the future (resolve is
            // still iterating its waiter list), so the future is reaped
            // separately in reapSettle once `result` is set.
            fut.onComplete(state, onSettleDone) catch @panic("OOM");
        },
    }
}

// --- listener (publish-only: see the module doc comment) ------------------

fn armListener(state: *State) void {
    if (state.listener_armed) return;
    state.listener_armed = true;
    state.ledger.onSync(.{ .ctx = state, .call = onSyncEvent });
}

/// Publish-only by contract: append a formatted log line and set the
/// dirty flag. NO call back into `state.ledger` (behind the C ABI the
/// exported call that fired this still holds the object's non-recursive
/// lock) and no compoze call (compoze never calls out, and the frame is
/// mid-update).
fn onSyncEvent(ctx: ?*anyopaque, event: api.SyncEvent) void {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    const a = state.alloc;
    const line = switch (event) {
        .expense_added => |e| blk: {
            const money = fmt.formatMoney(a, e.amount.cents, currencyCode(e.amount.currency)) catch @panic("OOM");
            defer a.free(money);
            break :blk std.fmt.allocPrint(a, "expense_added: {s} paid {s}", .{ e.by.display_name, money }) catch @panic("OOM");
        },
        .settled => |r| blk: {
            const net = fmt.formatMoney(a, r.net.cents, currencyCode(r.net.currency)) catch @panic("OOM");
            defer a.free(net);
            break :blk std.fmt.allocPrint(a, "settled: {s} (net {s})", .{ r.settlement_id, net }) catch @panic("OOM");
        },
    };
    state.log.append(a, .{ .seq = state.log_seq, .text = line }) catch @panic("OOM");
    state.log_seq += 1;
    state.balances_dirty = true;
}

/// Settle completion: fires from inside `loop.run()` (tickHook). Writes
/// State only; the future itself is freed by reapSettle afterwards.
fn onSettleDone(ctx: ?*anyopaque, value: api.LedgerError!api.Receipt) void {
    const state: *State = @ptrCast(@alignCast(ctx.?));
    const a = state.alloc;
    state.settling = false;
    const text = if (value) |receipt| blk: {
        const net = fmt.formatMoney(a, receipt.net.cents, currencyCode(receipt.net.currency)) catch @panic("OOM");
        defer a.free(net);
        break :blk std.fmt.allocPrint(a, "receipt {s} — settled at {d}, net {s}", .{
            receipt.settlement_id,
            receipt.settled_at_unix_ms,
            net,
        }) catch @panic("OOM");
    } else |err| std.fmt.allocPrint(a, "settle failed: {s}", .{errorMessage(err)}) catch @panic("OOM");
    a.free(state.receipt);
    state.receipt = text;
}

// --- derived state ---------------------------------------------------------

/// Runs after EVERY update and tick: rebuilds the formatted balances rows
/// whenever the listener (or add_person) marked them dirty.
fn syncDerived(state: *State) void {
    if (!state.balances_dirty) return;
    state.balances_dirty = false;
    const a = state.alloc;
    for (state.balances.items) |row| a.free(row);
    state.balances.clearRetainingCapacity();
    for (state.people.items) |p| {
        const money = state.ledger.balanceOf(.{ .id = p.id, .display_name = p.name }) catch continue;
        const money_str = fmt.formatMoney(a, money.cents, currencyCode(money.currency)) catch @panic("OOM");
        defer a.free(money_str);
        const row = std.fmt.allocPrint(a, "{s}: {s}", .{ p.name, money_str }) catch @panic("OOM");
        state.balances.append(a, row) catch @panic("OOM");
    }
}

/// Frees a resolved settle future. The future's memory comes from the
/// ledger's allocator (== state.alloc); ownership crossed to us when
/// `settle` returned it.
fn reapSettle(state: *State) void {
    const fut = state.pending_settle orelse return;
    if (fut.result == null) return;
    fut.deinit();
    state.alloc.destroy(fut);
    state.pending_settle = null;
}

// --- small helpers -----------------------------------------------------------

fn setOwned(state: *State, slot: *[]const u8, value: []const u8) void {
    const copy = state.alloc.dupe(u8, value) catch @panic("OOM");
    state.alloc.free(slot.*); // no-op for the "" literals (len 0)
    slot.* = copy;
}

fn findPerson(state: *State, id: []const u8) ?Person {
    for (state.people.items) |p| {
        if (std.mem.eql(u8, p.id, id)) return p;
    }
    return null;
}

fn errorMessage(e: api.LedgerError) []const u8 {
    return switch (e) {
        error.UnknownPerson => "unknown person",
        error.CurrencyMismatch => "currency mismatch",
        error.InsufficientFunds => "insufficient funds",
        error.AlreadySettled => "already settled",
    };
}

fn currencyCode(c: api.Currency) []const u8 {
    return switch (c) {
        .usd => "USD",
        .eur => "EUR",
        .chf => "CHF",
    };
}

fn apiCurrency(code: []const u8) api.Currency {
    if (std.mem.eql(u8, code, "EUR")) return .eur;
    if (std.mem.eql(u8, code, "CHF")) return .chf;
    return .usd;
}
