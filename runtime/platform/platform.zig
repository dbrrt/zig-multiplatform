//! The platform dispatch point (§3.2) — ZMP's replacement for KMP's
//! expect/actual, as files rather than a language feature. Exactly one of
//! the sibling files in this directory is compiled into any given build;
//! the switch below is resolved at comptime, so dead platforms are never
//! even analyzed for the current target.
//!
//! Every platform file must export the same surface (`name`, `caps`,
//! `nowMs`, `sharedLibFileName`) — the comptime block at the bottom is
//! the "expect" side of the contract: adding a platform file that misses
//! a declaration is a compile error on that platform, not a runtime
//! surprise. This is the file-per-platform convention the design doc
//! describes for library authors; runtime/core/* must never import
//! anything from this directory's siblings directly.

const builtin = @import("builtin");

/// Which platform family is this build for? Broad families, not triples:
/// code that needs the exact CPU or OS version reads `builtin.target`
/// directly; this enum exists for the coarse-grained switching app and
/// library code actually wants (§3.2).
pub const Platform = enum {
    apple, // macOS, iOS, tvOS, watchOS, visionOS — one Foundation-shaped world
    android,
    linux,
    windows,
    wasm, // browser (freestanding) and WASI both land here
    other,
};

pub const current: Platform = switch (builtin.target.os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos => .apple,
    .linux => if (builtin.target.abi.isAndroid()) .android else .linux,
    .freestanding, .wasi => if (builtin.target.cpu.arch.isWasm()) .wasm else .other,
    .windows => .windows,
    else => .other,
};

/// The one compiled-in platform implementation. Everything platform-shaped
/// in the runtime and zmp-std goes through this import.
pub const impl = switch (current) {
    .apple => @import("apple.zig"),
    .android => @import("android.zig"),
    .linux => @import("linux.zig"),
    .windows => @import("windows.zig"),
    .wasm => @import("wasm.zig"),
    .other => @import("other.zig"),
};

/// What a platform is capable of — the flags library authors gate features
/// on, the way KMP's intermediate source sets (nativeMain, appleMain) get
/// used in practice, but as ordinary comptime data with compile errors
/// instead of unresolved-reference surprises.
pub const Capabilities = struct {
    /// A JNIEnv exists in-process (Android, or JVM-server via the JNI shell).
    has_jni: bool,
    /// objc_msgSend and the Foundation C surface are linkable.
    has_objc_runtime: bool,
    /// OS threads exist and blocking a worker is acceptable.
    has_threads: bool,
    /// Blocking the calling thread is forbidden (browser main thread).
    blocking_forbidden: bool,
    /// std.time can read a wall clock without host support.
    has_native_wall_clock: bool,
};

pub const caps: Capabilities = impl.caps;

/// Milliseconds since the Unix epoch, from wherever this platform keeps
/// its wall clock. On wasm-freestanding this is a host import (the JS
/// glue provides Date.now) — the concrete case that forces this to be a
/// per-platform function at all.
pub const nowMs = impl.nowMs;

/// The file name a shared library gets on this platform ("libx.so",
/// "x.dll", "libx.dylib") — comptime string math, used by packaging.
pub const sharedLibFileName = impl.sharedLibFileName;

comptime {
    // The "expect" side of expect/actual: every platform file must honor
    // the full contract. A new platform file that forgets one of these
    // fails here, at the declaration site, for exactly the target it broke.
    if (!@hasDecl(impl, "name")) @compileError("platform impl missing `name`");
    if (!@hasDecl(impl, "caps")) @compileError("platform impl missing `caps`");
    if (!@hasDecl(impl, "nowMs")) @compileError("platform impl missing `nowMs`");
    if (!@hasDecl(impl, "sharedLibFileName")) @compileError("platform impl missing `sharedLibFileName`");
}

const std = @import("std");

test "current platform resolves and honors the contract" {
    // Whatever host runs the tests, the dispatcher must have picked a real
    // impl whose capability data is coherent.
    try std.testing.expect(current != .other or builtin.target.os.tag == .other);
    if (caps.blocking_forbidden) try std.testing.expect(!caps.has_threads);
    try std.testing.expect(impl.name.len > 0);
}

test "shared library naming follows the platform convention" {
    const name = sharedLibFileName("ledger_core");
    switch (current) {
        .windows => try std.testing.expectEqualStrings("ledger_core.dll", name),
        .apple => try std.testing.expectEqualStrings("libledger_core.dylib", name),
        .wasm => try std.testing.expectEqualStrings("ledger_core.wasm", name),
        else => try std.testing.expectEqualStrings("libledger_core.so", name),
    }
}
