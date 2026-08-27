//! The differ: a pure function of (old tree, new tree) → op sequence. Its
//! two side effects are confined to explicit parameters: it takes node ids
//! from the IdAllocator and stamps `id` into the new tree.
//!
//! Matching rules, per parent:
//!  - keyed children (all-or-nothing per parent, debug-asserted): a child
//!    matches on (key, kind); a reorder is handled as remove+insert (v0
//!    emits no move_child — moved subtrees lose host-side state like
//!    focus, and no pane in the target demos reorders);
//!  - unkeyed children: positional, kind must agree, else replace.
//!
//! Canonical op order the host relies on (MockTree enforces it by applying
//! literally): create_node + its set_props before the insert_child that
//! references it; insert_child indices are against the host's child list
//! AS OF THAT POINT in the stream; destroy_node immediately follows the
//! remove_child that detached it and is recursive; a surviving node's prop
//! updates precede its children's reconciliation.

const std = @import("std");
const node_mod = @import("node.zig");
const ops_mod = @import("ops.zig");
const ids_mod = @import("ids.zig");

const OpBuffer = ops_mod.OpBuffer;
const IdAllocator = ids_mod.IdAllocator;

pub const DiffError = error{OutOfMemory};

pub fn Differ(comptime Msg: type) type {
    const N = node_mod.Node(Msg);
    return struct {
        /// old == null is the mount: emits the whole tree plus set_root.
        /// Root replacement (kind/key change at the root) also re-roots.
        pub fn diff(old: ?*const N, new: *N, ids: *IdAllocator, out: *OpBuffer) DiffError!void {
            if (old) |o| {
                if (matches(o, new)) {
                    try patch(o, new, ids, out);
                } else {
                    // Re-root FIRST, then destroy: the old root is still
                    // "attached" (it is the root) until set_root replaces
                    // it, and destroying an attached node is a protocol
                    // violation the MockTree validator rejects. Found by
                    // the fuzz invariant on seed 0.
                    try createSubtree(new, ids, out);
                    try out.setRoot(new.id);
                    try destroySubtree(o, ids, out);
                }
            } else {
                try createSubtree(new, ids, out);
                try out.setRoot(new.id);
            }
        }

        fn matches(old: *const N, new: *const N) bool {
            if (old.kind() != new.kind()) return false;
            if (old.key) |ok| {
                const nk = new.key orelse return false;
                return std.mem.eql(u8, ok, nk);
            }
            return new.key == null;
        }

        fn patch(old: *const N, new: *N, ids: *IdAllocator, out: *OpBuffer) DiffError!void {
            new.id = old.id;
            try diffProps(old, new, out);
            try diffChildren(old, new, ids, out);
        }

        /// One inline for over the active variant's fields; handler and
        /// key fields never reach the wire (enforced by type in
        /// classifyField, so a mistake is a compile error).
        fn diffProps(old: *const N, new: *const N, out: *OpBuffer) DiffError!void {
            switch (new.props) {
                inline else => |np, tag| {
                    const op_props = @field(old.props, @tagName(tag));
                    const P = @TypeOf(np);
                    inline for (@typeInfo(P).@"struct".fields) |f| {
                        switch (comptime node_mod.classifyField(Msg, f.type, f.name)) {
                            .identity, .handler => {},
                            .str => |pk| {
                                if (!std.mem.eql(u8, @field(op_props, f.name), @field(np, f.name)))
                                    try out.setPropStr(new.id, @intFromEnum(pk), @field(np, f.name));
                            },
                            .int, .boolean => |pk| {
                                const want = node_mod.intValue(@field(np, f.name));
                                if (node_mod.intValue(@field(op_props, f.name)) != want) {
                                    if (f.type == bool) {
                                        try out.setPropBool(new.id, @intFromEnum(pk), want != 0);
                                    } else {
                                        try out.setPropInt(new.id, @intFromEnum(pk), want);
                                    }
                                }
                            },
                        }
                    }
                },
            }
        }

        /// Emits create + non-default props for the node, then recurses,
        /// inserting each child in ascending index order.
        fn createSubtree(new: *N, ids: *IdAllocator, out: *OpBuffer) DiffError!void {
            new.id = try ids.take();
            try out.createNode(new.id, @intFromEnum(new.kind()));
            switch (new.props) {
                inline else => |np| {
                    const P = @TypeOf(np);
                    const defaults: P = .{};
                    inline for (@typeInfo(P).@"struct".fields) |f| {
                        switch (comptime node_mod.classifyField(Msg, f.type, f.name)) {
                            .identity, .handler => {},
                            .str => |pk| {
                                if (@field(np, f.name).len != 0)
                                    try out.setPropStr(new.id, @intFromEnum(pk), @field(np, f.name));
                            },
                            .int, .boolean => |pk| {
                                const v = node_mod.intValue(@field(np, f.name));
                                if (v != node_mod.intValue(@field(defaults, f.name))) {
                                    if (f.type == bool) {
                                        try out.setPropBool(new.id, @intFromEnum(pk), v != 0);
                                    } else {
                                        try out.setPropInt(new.id, @intFromEnum(pk), v);
                                    }
                                }
                            },
                        }
                    }
                },
            }
            for (new.children, 0..) |*child, i| {
                try createSubtree(child, ids, out);
                try out.insertChild(new.id, child.id, @intCast(i));
            }
        }

        /// Emits ONE recursive destroy op but quarantines every id in the
        /// subtree — the host drops the whole subtree on its own.
        fn destroySubtree(old: *const N, ids: *IdAllocator, out: *OpBuffer) DiffError!void {
            try quarantineSubtree(old, ids);
            try out.destroyNode(old.id);
        }

        fn quarantineSubtree(old: *const N, ids: *IdAllocator) DiffError!void {
            try ids.retire(old.id);
            for (old.children) |*child| try quarantineSubtree(child, ids);
        }

        fn diffChildren(old: *const N, new: *N, ids: *IdAllocator, out: *OpBuffer) DiffError!void {
            const oc = old.children;
            const nc = new.children;

            if (std.debug.runtime_safety) assertHomogeneousKeys(oc, nc);

            const keyed = (nc.len > 0 and nc[0].key != null) or (oc.len > 0 and oc[0].key != null);
            if (keyed) {
                try diffKeyed(old.id, oc, nc, ids, out);
            } else {
                try diffPositional(old.id, oc, nc, ids, out);
            }
        }

        fn diffPositional(parent: u32, oc: []const N, nc: []N, ids: *IdAllocator, out: *OpBuffer) DiffError!void {
            const shared = @min(oc.len, nc.len);
            var host_index: u32 = 0;
            for (0..shared) |i| {
                if (oc[i].kind() == nc[i].kind()) {
                    try patch(&oc[i], &nc[i], ids, out);
                } else {
                    try out.removeChild(parent, oc[i].id);
                    try destroySubtree(&oc[i], ids, out);
                    try createSubtree(&nc[i], ids, out);
                    try out.insertChild(parent, nc[i].id, host_index);
                }
                host_index += 1;
            }
            // extra old children: removed from the tail, back to front so
            // indices in the host stay meaningless (remove is by id anyway)
            var i = oc.len;
            while (i > shared) : (i -= 1) {
                try out.removeChild(parent, oc[i - 1].id);
                try destroySubtree(&oc[i - 1], ids, out);
            }
            // extra new children: appended
            for (shared..nc.len) |j| {
                try createSubtree(&nc[j], ids, out);
                try out.insertChild(parent, nc[j].id, @intCast(j));
            }
        }

        fn diffKeyed(parent: u32, oc: []const N, nc: []N, ids: *IdAllocator, out: *OpBuffer) DiffError!void {
            var i: usize = 0; // old cursor
            var j: usize = 0; // new cursor
            var host_index: u32 = 0;
            while (i < oc.len or j < nc.len) {
                if (i < oc.len and j < nc.len and matches(&oc[i], &nc[j])) {
                    try patch(&oc[i], &nc[j], ids, out);
                    i += 1;
                    j += 1;
                    host_index += 1;
                } else if (i < oc.len and (j >= nc.len or !keyInRest(&oc[i], nc[j..]))) {
                    // old[i] no longer exists (or exists nowhere in what
                    // remains of new) — a deletion.
                    try out.removeChild(parent, oc[i].id);
                    try destroySubtree(&oc[i], ids, out);
                    i += 1;
                } else if (j < nc.len and (i >= oc.len or !keyInRest(&nc[j], oc[i..]))) {
                    // new[j] is a genuine insertion.
                    try createSubtree(&nc[j], ids, out);
                    try out.insertChild(parent, nc[j].id, host_index);
                    j += 1;
                    host_index += 1;
                } else {
                    // Both exist later: a reorder. v0 policy — treat old[i]
                    // as removed; when its key comes up again in new it is
                    // recreated fresh (documented state loss).
                    try out.removeChild(parent, oc[i].id);
                    try destroySubtree(&oc[i], ids, out);
                    i += 1;
                }
            }
        }

        fn keyInRest(needle: *const N, hay: []const N) bool {
            for (hay) |*h| {
                if (matches(needle, h) or matches(h, needle)) return true;
            }
            return false;
        }

        fn assertHomogeneousKeys(oc: []const N, nc: []const N) void {
            for ([_][]const N{ oc, nc }) |list| {
                if (list.len < 2) continue;
                const first_keyed = list[0].key != null;
                for (list[1..]) |*c| {
                    if ((c.key != null) != first_keyed)
                        @panic("compoze: within one parent, either every child has a key or none does");
                }
            }
        }
    };
}
