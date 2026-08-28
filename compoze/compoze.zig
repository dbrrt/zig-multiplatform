//! compoze — a dead-simple multiplatform UI library for ZMP.
//!
//! Write one `view(state) -> tree` function in Zig; compoze rebuilds it
//! per frame, diffs it against the retained tree, and hands the host a
//! flat buffer of mutation ops to apply to REAL native widgets (GTK4,
//! the DOM, ...). Three architectural choices, each the simple one:
//!
//!  - **Runtime tree + thin native adapters** (the React Native shape),
//!    not codegen and not a pixel renderer: an adapter is a few hundred
//!    lines that map 10 node kinds onto native widgets.
//!  - **Rebuild + diff** (the Elm shape): no compiler plugin, no
//!    fine-grained subscriptions; an unchanged frame emits zero ops.
//!  - **Pull-only protocol**: the host calls in and reads a byte buffer
//!    out. Compoze never invokes a host callback, so the class of
//!    fires-under-a-lock deadlocks the ledger's callback ABI has
//!    (lib.zig locks the handle across every exported call and fires
//!    listeners inside it) cannot exist here — and a wasm host, which
//!    cannot supply C function pointers at all, needs nothing special.
//!
//! See compoze/README.md for the vocabulary, the wire protocol, and the
//! blunt list of what v0 does not do.

const node = @import("core/node.zig");
const ctx = @import("core/ctx.zig");
const ops = @import("core/ops.zig");
const ids = @import("core/ids.zig");
const diff = @import("core/diff.zig");
const event = @import("core/event.zig");
const runtime = @import("core/runtime.zig");
const model = @import("core/model.zig");

pub const NodeKind = node.NodeKind;
pub const PropKey = node.PropKey;
pub const TextStyle = node.TextStyle;
pub const Keyboard = node.Keyboard;
pub const Tone = node.Tone;
pub const Key = node.Key;
pub const Props = node.Props;
pub const Node = node.Node;

pub const Ctx = ctx.Ctx;
pub const Event = event.Event;
pub const EventKind = event.EventKind;
pub const Runtime = runtime.Runtime;
pub const checkAppContract = runtime.checkAppContract;

pub const Opcode = ops.Opcode;
pub const Op = ops.Op;
pub const OpBuffer = ops.OpBuffer;
pub const opAt = ops.opAt;
pub const opString = ops.opString;
pub const wire_magic = ops.magic;

/// The Zig-side test oracle, exported for app test suites: apply real op
/// buffers to an in-memory tree and assert structure with no GUI.
pub const MockTree = model.MockTree;

/// The component kit: reusable composites over the primitive vocabulary
/// (compoze/components/kit.zig), consistent across adapters by
/// construction. Browse them with the explorer (compoze/explorer).
pub const Kit = @import("components/kit.zig").Kit;

/// The kit's story catalog (compoze/components/stories.zig) — what the
/// explorer renders. Exported here so apps outside the module can reach
/// it without relative-path imports.
pub const Stories = @import("components/stories.zig").Stories;

/// Bump when the wire protocol (op record layout, opcode/kind/prop-key
/// values, event kinds) changes incompatibly. Hosts assert on it.
///
/// v2: keyed reorders now emit move_child (opcode 11). Emitting a NEW
/// opcode is incompatible even though the tables are append-only: the
/// Swift and Java decoders silently skip unknown opcodes, so a v1 host
/// fed a move would silently corrupt child order — exactly the failure
/// this number exists to turn into a loud startup error.
pub const abi_version: u32 = 2;

test {
    _ = node;
    _ = ctx;
    _ = ops;
    _ = ids;
    _ = diff;
    _ = event;
    _ = runtime;
    _ = model;
    _ = @import("core/diff_fuzz.zig");
    _ = @import("components/kit.zig");
    _ = @import("components/stories.zig");
}
