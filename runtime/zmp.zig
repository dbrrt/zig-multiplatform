//! The ZMP runtime — root module. Everything the generated bindings call
//! into on the native side, split by concern:
//!
//!   core/       platform-INDEPENDENT machinery: the handle table behind
//!               exported objects (§4.1, with per-object locking for
//!               §4.3's threading contract), the callback/future
//!               primitives of the async boundary (§7), the (thread-safe)
//!               event-loop work queue, and `Guard` — the mechanism that
//!               lets a task posted to the event loop take an object's
//!               lock when it finally runs, without domain logic
//!               (examples/ledger/core/ledger.zig) needing to know what
//!               a `Handle` or a `HandleTable` even is. These files
//!               compile identically for every target in the build
//!               matrix and must never import platform/*.
//!   platform/   one file per platform family (apple, android, linux,
//!               windows, wasm) behind a comptime dispatcher — ZMP's
//!               expect/actual (§3.2). Per-platform reactors, clocks,
//!               file I/O, logging, and capability flags live there and
//!               nowhere else.
//!
//! This is v0: real, tested, and load-bearing for examples/, but scoped
//! down from the full design doc — the event loop is a synchronous
//! queue (per-platform reactors are Phase 2/3).

const handle = @import("core/handle.zig");
const callback = @import("core/callback.zig");
const future = @import("core/future.zig");
const event_loop = @import("core/event_loop.zig");
const guard = @import("core/guard.zig");
const reactor_pump = @import("reactor_pump.zig");

pub const Handle = handle.Handle;
pub const HandleError = handle.HandleError;
pub const HandleTable = handle.HandleTable;
pub const Callback = callback.Callback;
pub const Future = future.Future;
pub const EventLoop = event_loop.EventLoop;
pub const Guard = guard.Guard;
/// Bridges `platform.Reactor` into `EventLoop` — see reactor_pump.zig's
/// own doc comment for why this lives at this level (real cross-platform
/// glue, not platform-independent `core/` and not one OS's own file).
pub const ReactorPump = reactor_pump.ReactorPump;

/// The platform layer: `zmp.platform.current`, `zmp.platform.caps`,
/// `zmp.platform.nowMs()` — see runtime/platform/platform.zig.
pub const platform = @import("platform/platform.zig");

/// `zmp.exported(T)` is an identity function at comptime — it exists so
/// api.zig reads the way the design doc shows it, and as the one place a
/// future version could attach compile-time validation (e.g. rejecting an
/// exported type with no `init`). The actual object/record classification
/// genabi performs is structural, not driven by this wrapper: a pub struct
/// with any pub fn decl is an object (has identity, lives behind a
/// Handle); a pub struct with only fields is a record (copied by value).
/// See tools/genabi/main.zig `classify`.
pub fn exported(comptime T: type) type {
    return T;
}

test {
    _ = handle;
    _ = callback;
    _ = future;
    _ = event_loop;
    _ = guard;
    _ = reactor_pump;
    _ = platform;
}
