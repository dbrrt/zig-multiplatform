//! The component explorer — a Storybook-lite for the compoze kit, and
//! itself a compoze app: the same view function renders the catalog in a
//! native GTK4 window and in a browser (where it is also the mobile
//! story, via the page's responsive stylesheet).
//!
//! Left: one nav button per catalog entry (keyed by component name —
//! Event.node_key is the selection mechanism, no per-component Msg).
//! Right: every story of the selected component, stacked, followed by the
//! Actions pane: every event an interactive story fires is appended as
//! "<node key>: <detail>", Storybook's actions log.

const std = @import("std");
const compoze = @import("compoze");

pub const Msg = enum {
    select_component,
    story_action,
    story_text,
    story_toggle,
    story_select,
    story_rotate,
    clear_log,
};

const S = compoze.Stories(Msg);
const C = compoze.Ctx(Msg);
const N = compoze.Node(Msg);

const LogLine = struct { seq: u32, text: []u8 };

pub const State = struct {
    alloc: std.mem.Allocator,
    selected: []const u8, // catalog entry name; static strings from the catalog
    // the shared interactive story state (stories_mod.Env)
    text: std.ArrayListUnmanaged(u8) = .empty,
    flag_a: bool = true,
    flag_b: bool = false,
    selection: []const u8 = "usd", // option ids are static catalog strings
    rotation: u32 = 0, // the keyed-reorder story's rotation count
    log: std.ArrayListUnmanaged(LogLine) = .empty,
    seq: u32 = 0,
};

pub fn init(alloc: std.mem.Allocator) !State {
    return .{ .alloc = alloc, .selected = S.catalog[0].name };
}

pub fn deinit(state: *State) void {
    state.text.deinit(state.alloc);
    for (state.log.items) |line| state.alloc.free(line.text);
    state.log.deinit(state.alloc);
}

fn logLine(state: *State, comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(state.alloc, fmt, args) catch @panic("OOM");
    state.log.append(state.alloc, .{ .seq = state.seq, .text = text }) catch @panic("OOM");
    state.seq += 1;
}

pub fn update(state: *State, msg: Msg, ev: compoze.Event) void {
    const key = ev.node_key orelse "";
    switch (msg) {
        .select_component => {
            // node_key is the catalog entry's own (static) name.
            for (&S.catalog) |*entry| {
                if (std.mem.eql(u8, entry.name, key)) state.selected = entry.name;
            }
        },
        .story_action => logLine(state, "{s}: activated", .{key}),
        .story_text => {
            state.text.clearRetainingCapacity();
            state.text.appendSlice(state.alloc, ev.text) catch @panic("OOM");
            logLine(state, "{s}: text \"{s}\"", .{ key, ev.text });
        },
        .story_toggle => {
            if (std.mem.eql(u8, key, "flag-a")) state.flag_a = ev.boolean();
            if (std.mem.eql(u8, key, "flag-b")) state.flag_b = ev.boolean();
            logLine(state, "{s}: toggled {s}", .{ key, if (ev.boolean()) "on" else "off" });
        },
        .story_select => {
            // option ids in the catalog are static strings; find the one
            // that matches so `selection` never borrows event memory.
            inline for (.{ "usd", "eur", "chf" }) |id| {
                if (std.mem.eql(u8, ev.text, id)) state.selection = id;
            }
            logLine(state, "{s}: selected \"{s}\"", .{ key, ev.text });
        },
        .story_rotate => {
            state.rotation +%= 1;
            logLine(state, "{s}: rotated (x{d})", .{ key, state.rotation });
        },
        .clear_log => {
            for (state.log.items) |line| state.alloc.free(line.text);
            state.log.clearRetainingCapacity();
        },
    }
}

pub fn view(c: *C, state: *const State) N {
    const env = S.Env{
        .text = state.text.items,
        .flag_a = state.flag_a,
        .flag_b = state.flag_b,
        .selection = state.selection,
        .rotation = state.rotation,
        .on_action = .story_action,
        .on_text = .story_text,
        .on_toggle = .story_toggle,
        .on_select = .story_select,
        .on_rotate = .story_rotate,
    };

    // nav: one keyed button per component
    const nav = c.slots(S.catalog.len);
    inline for (&S.catalog, 0..) |*entry, i| {
        nav[i] = c.button(.{
            .key = entry.name,
            .label = entry.name,
            .on_click = .select_component,
            // the selected entry's button is disabled: it doubles as the
            // "you are here" marker with zero styling vocabulary spent
            .enabled = !std.mem.eql(u8, entry.name, state.selected),
        });
    }

    // stories of the selected component, stacked
    var story_nodes: []N = &.{};
    inline for (&S.catalog) |*entry| {
        if (std.mem.eql(u8, entry.name, state.selected)) {
            story_nodes = c.slots(entry.stories.len);
            for (entry.stories, 0..) |story, i| {
                story_nodes[i] = c.section(
                    .{ .key = story.name, .title = story.name },
                    &.{story.build(c, env)},
                );
            }
        }
    }

    // actions log
    const log_rows = c.slots(state.log.items.len);
    for (state.log.items, 0..) |line, i|
        log_rows[i] = c.text(.{ .key = c.fmt("{d}", .{line.seq}), .value = line.text, .style = .mono });

    // Everything in this column carries a key, because the story sections
    // do: within one parent, siblings are all-keyed or all-unkeyed (the
    // framework debug-asserts it — and did, on this very column).
    const main_children = c.slots(story_nodes.len + 2);
    main_children[0] = c.text(.{ .key = "!heading", .value = state.selected, .style = .heading });
    for (story_nodes, 0..) |n, i| main_children[i + 1] = n;
    main_children[story_nodes.len + 1] = c.section(.{ .key = "!actions", .title = "Actions" }, &.{
        c.button(.{ .key = "clear", .label = "Clear", .on_click = .clear_log }),
        c.scroll(.{ .key = "!log" }, log_rows),
    });

    return c.row(.{ .spacing = 12 }, &.{
        c.section(.{ .title = "Components" }, &.{c.scroll(.{}, nav)}),
        c.column(.{ .spacing = 12 }, main_children),
    });
}
