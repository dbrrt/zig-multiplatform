//! The five-pane ledger screen as one pure function of State — the
//! declarative counterpart of linux-gtk/main.c's `activate()` + its six
//! hand-rolled refresh/handler functions. Same panes, same titles:
//! People / Add expense / Balances / Settlement / Activity.
//!
//! Keying discipline: within one parent, either every child is keyed or
//! none is (the differ asserts it). List rows key on stable domain ids
//! (person id, log seq); in form containers where any child needs a key,
//! every sibling gets one.

const std = @import("std");
const compoze = @import("compoze");
const app = @import("app.zig");

const Msg = app.Msg;
const State = app.State;

pub fn view(c: *compoze.Ctx(Msg), s: *const State) compoze.Node(Msg) {
    return c.row(.{ .spacing = 12 }, &.{
        // -- left column: people + expense form ---------------------------
        c.column(.{ .spacing = 12 }, &.{
            c.section(.{ .title = "People" }, &.{
                c.scroll(.{}, peopleRows(c, s)),
                c.row(.{}, &.{
                    c.field(.{
                        .key = "name",
                        .value = s.name_draft,
                        .placeholder = "Name",
                        .on_change = .name_changed,
                        .on_submit = .add_person,
                    }),
                    c.button(.{ .key = "add-person", .label = "Add person", .on_click = .add_person }),
                }),
            }),
            c.section(.{ .title = "Add expense" }, &.{
                c.text(.{ .key = "paid-by-label", .value = "Paid by:" }),
                c.select(.{
                    .key = "payer",
                    .selected_id = s.payer_id orelse "",
                    .on_select = .payer_selected,
                }, payerOptions(c, s)),
                c.text(.{ .key = "amount-label", .value = "Amount:" }),
                c.row(.{ .key = "amount-row" }, &.{
                    c.field(.{
                        .key = "amount",
                        .value = s.amount_draft,
                        .placeholder = "0.00",
                        .keyboard = .decimal,
                        .on_change = .amount_changed,
                    }),
                    c.select(.{
                        .key = "currency",
                        .selected_id = s.currency,
                        .on_select = .currency_selected,
                    }, &.{
                        c.option(.{ .key = "USD", .option_id = "USD", .label = "USD" }),
                        c.option(.{ .key = "EUR", .option_id = "EUR", .label = "EUR" }),
                        c.option(.{ .key = "CHF", .option_id = "CHF", .label = "CHF" }),
                    }),
                }),
                c.text(.{ .key = "split-label", .value = "Split among:" }),
                c.column(.{ .key = "split", .spacing = 3 }, splitToggles(c, s)),
                c.button(.{ .key = "add-expense", .label = "Add expense", .on_click = .add_expense }),
                c.text(.{ .key = "status", .value = s.status, .style = .err }),
            }),
        }),
        // -- right column: balances + settlement + activity log ------------
        c.column(.{ .spacing = 12 }, &.{
            c.section(.{ .title = "Balances" }, &.{
                c.scroll(.{}, balanceRows(c, s)),
            }),
            c.section(.{ .title = "Settlement" }, &.{
                c.button(.{
                    .key = "settle",
                    .label = "Settle",
                    .enabled = !s.settling,
                    .on_click = .settle,
                }),
                c.text(.{ .key = "receipt", .value = s.receipt }),
            }),
            c.section(.{ .title = "Activity (sync events)" }, &.{
                c.scroll(.{}, logRows(c, s)),
            }),
        }),
    });
}

fn peopleRows(c: *compoze.Ctx(Msg), s: *const State) []compoze.Node(Msg) {
    const rows = c.slots(s.people.items.len);
    for (s.people.items, 0..) |p, i| {
        rows[i] = c.text(.{ .key = p.id, .value = p.name });
    }
    return rows;
}

fn payerOptions(c: *compoze.Ctx(Msg), s: *const State) []compoze.Node(Msg) {
    const opts = c.slots(s.people.items.len);
    for (s.people.items, 0..) |p, i| {
        opts[i] = c.option(.{ .key = p.id, .option_id = p.id, .label = p.name });
    }
    return opts;
}

fn splitToggles(c: *compoze.Ctx(Msg), s: *const State) []compoze.Node(Msg) {
    const toggles = c.slots(s.people.items.len);
    for (s.people.items, 0..) |p, i| {
        toggles[i] = c.toggle(.{
            .key = p.id,
            .label = p.name,
            .checked = s.split.items[i],
            .on_toggle = .split_toggled,
        });
    }
    return toggles;
}

fn balanceRows(c: *compoze.Ctx(Msg), s: *const State) []compoze.Node(Msg) {
    // Parallel lists; min-length zip keeps a mid-update frame safe.
    const n = @min(s.people.items.len, s.balances.items.len);
    const rows = c.slots(n);
    for (rows, 0..) |*row, i| {
        row.* = c.text(.{
            .key = c.fmt("bal-{s}", .{s.people.items[i].id}),
            .value = s.balances.items[i],
        });
    }
    return rows;
}

fn logRows(c: *compoze.Ctx(Msg), s: *const State) []compoze.Node(Msg) {
    const rows = c.slots(s.log.items.len);
    for (s.log.items, 0..) |line, i| {
        rows[i] = c.text(.{
            .key = c.fmt("log-{d}", .{line.seq}),
            .value = line.text,
            .style = .mono,
        });
    }
    return rows;
}
