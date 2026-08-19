//! zmp-std v0 (§6): a deliberately small slice of the full portability
//! layer the design doc tables out — three modules, picked because they
//! exercise different parts of the framework (platform-backed clocks,
//! comptime struct reflection, plain in-memory state) rather than for
//! domain coverage. The remaining five modules in §6 (http, db, log,
//! crypto, task) are Phase 3+ roadmap, not stubbed here — an empty
//! placeholder would just be a second thing to keep in sync with the
//! design doc.
//!
//! Layout convention: one directory per module (`time/`, `serde/`,
//! `store/`), so a module that grows per-platform backends keeps them
//! inside its own directory instead of leaking platform switches into
//! callers. The platform dispatch itself always goes through
//! `zmp.platform` — no file in zmp-std switches on `builtin.target`
//! directly.
pub const time = @import("time/time.zig");
pub const serde_json = @import("serde/json.zig");
pub const store = @import("store/store.zig");

test {
    _ = time;
    _ = serde_json;
    _ = store;
}
