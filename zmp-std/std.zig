//! zmp-std v0 (§6): all eight §6 modules now, picked because they
//! exercise different parts of the framework (platform-backed clocks,
//! comptime struct reflection, plain in-memory state, leveled output,
//! cooperative-cancellation scheduling, pure-computation
//! hashing/key-derivation, plain-text network I/O, and — the newest —
//! embedded SQL). `db` is the one that finally needed a real external
//! library: it links the vendored SQLite amalgamation (vendor/sqlite/),
//! the first external C source and the first libc dependency anywhere
//! in zmp-std, gated behind `caps.has_db` (see db/db.zig's module doc).
//! `crypto` and `http` turned out NOT to need one, each for its own
//! reason — see their own module doc comments for why.
//!
//! Layout convention: one directory per module (`time/`, `serde/`,
//! `store/`, `log/`, `task/`, `crypto/`, `http/`, `db/`), so a module that grows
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
pub const db = @import("db/db.zig");

test {
    _ = time;
    _ = serde_json;
    _ = store;
    _ = log;
    _ = task;
    _ = crypto;
    _ = http;
    _ = db;
}
