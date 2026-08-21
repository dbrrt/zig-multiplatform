//! zmp-std v0 (§6): a deliberately small slice of the full portability
//! layer the design doc tables out — seven of the eight §6 modules now,
//! picked because they exercise different parts of the framework
//! (platform-backed clocks, comptime struct reflection, plain in-memory
//! state, leveled output, cooperative-cancellation scheduling,
//! pure-computation hashing/key-derivation, and now plain-text network
//! I/O) rather than for domain coverage. `db` is still Phase 3+
//! roadmap, not stubbed here — an empty placeholder would just be a
//! second thing to keep in sync with the design doc; it needs a real
//! external library (SQLite) this codebase doesn't yet link against on
//! any target. `crypto` and `http` turned out NOT to need one, each for
//! its own reason — see their own module doc comments for why.
//!
//! Layout convention: one directory per module (`time/`, `serde/`,
//! `store/`, `log/`, `task/`, `crypto/`, `http/`), so a module that grows
//! per-platform backends keeps them inside its own directory instead of
//! leaking platform switches into callers. The platform dispatch itself
//! always goes through `zmp.platform` — no file in zmp-std switches on
//! `builtin.target` directly.
pub const time = @import("time/time.zig");
pub const serde_json = @import("serde/json.zig");
pub const store = @import("store/store.zig");
pub const log = @import("log/log.zig");
pub const task = @import("task/task.zig");
pub const crypto = @import("crypto/crypto.zig");
pub const http = @import("http/http.zig");

test {
    _ = time;
    _ = serde_json;
    _ = store;
    _ = log;
    _ = task;
    _ = crypto;
    _ = http;
}
