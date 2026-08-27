//! Inbound events: the host reports what the user did, keyed by node id;
//! compoze turns that into the app's own Msg (the handler prop on the
//! node) plus this payload. The MESSAGE says which handler fired; the
//! PAYLOAD carries what the host observed ("alice", "12.50", true) — which
//! is why Msg can stay a plain enum with no per-variant data.

const std = @import("std");
const node_mod = @import("node.zig");

/// Wire-stable, append-only (a host passes these as plain u32s).
pub const EventKind = enum(u32) {
    click = 0, // button
    text_changed = 1, // text_field; text = the new value
    submit = 2, // text_field; Enter / GTK "activate"
    toggled = 3, // toggle; ival = 0|1
    selection_changed = 4, // select; text = the chosen option_id
};

pub const Event = struct {
    kind: EventKind,
    /// Borrowed from the host for the duration of `update` only — copy it
    /// if you keep it.
    text: []const u8 = "",
    ival: i64 = 0,
    /// The fired node's own key, so N sibling widgets can share one Msg
    /// (all split-toggles send .split_toggled; node_key says which person).
    /// Same lifetime rule as `text`.
    node_key: node_mod.Key = null,

    pub fn boolean(self: Event) bool {
        return self.ival != 0;
    }
};

/// The handler lookup: which Msg (if any) the node registered for `kind`.
pub fn handlerFor(comptime Msg: type, n: *const node_mod.Node(Msg), kind: EventKind) ?Msg {
    switch (n.props) {
        .button => |p| if (kind == .click) return p.on_click,
        .text_field => |p| switch (kind) {
            .text_changed => return p.on_change,
            .submit => return p.on_submit,
            else => {},
        },
        .toggle => |p| if (kind == .toggled) return p.on_toggle,
        .select => |p| if (kind == .selection_changed) return p.on_select,
        else => {},
    }
    return null;
}
