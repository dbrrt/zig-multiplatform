//! The C ABI surface for a compoze app — the library root a host links.
//! The app is bound at COMPILE TIME: build.zig maps the module name
//! `compoze_app` to the app's app.zig, so there is no vtable and no
//! runtime registration, and `checkAppContract` turns a missing decl into
//! a named compile error. One binary = one app (multiple simultaneous
//! INSTANCES of that app are fine — that is what the handle is).
//!
//! Conventions copied from examples/ledger/core/lib.zig: bare u64
//! generation-counted handles from zmp.HandleTable, page_allocator (or
//! wasm_allocator on wasm32-freestanding), and lock/unlock bracketing
//! every exported call. Unlike lib.zig, nothing here ever invokes a host
//! callback, so nothing runs under the lock except app + compoze code.

const std = @import("std");
const builtin = @import("builtin");
const zmp = @import("zmp");
const compoze = @import("compoze");
const app = @import("compoze_app");

comptime {
    compoze.checkAppContract(app);
}

const use_wasm_allocator = builtin.target.cpu.arch == .wasm32 and builtin.target.os.tag == .freestanding;
const alloc: std.mem.Allocator = if (use_wasm_allocator) std.heap.wasm_allocator else std.heap.page_allocator;

const RT = compoze.Runtime(app);
var runtimes: zmp.HandleTable(RT) = zmp.HandleTable(RT).init(alloc);

const CompozeError = enum(u32) {
    ok = 0,
    out_of_memory = 1,
    stale_handle = 2,
};

fn toWireHandle(h: zmp.Handle) u64 {
    return (@as(u64, h.generation) << 32) | h.index;
}
fn fromWireHandle(h: u64) zmp.Handle {
    return .{ .index = @truncate(h), .generation = @truncate(h >> 32) };
}

// ---- protocol identity --------------------------------------------------

export fn compoze_abi_version() u32 {
    return compoze.abi_version;
}

/// A host asserts this returns 32 at startup — the cheap guard against a
/// header/decoder drifting from the encoder.
export fn compoze_op_record_size() u32 {
    return @sizeOf(compoze.Op);
}

// ---- lifetime -------------------------------------------------------------

export fn compoze_init(out_handle: *u64) CompozeError {
    const instance = RT.init(alloc) catch return .out_of_memory;
    const h = runtimes.create(instance) catch return .out_of_memory;
    out_handle.* = toWireHandle(h);
    return .ok;
}

export fn compoze_retain(h: u64) void {
    runtimes.retain(fromWireHandle(h));
}

export fn compoze_release(h: u64) void {
    runtimes.release(fromWireHandle(h));
}

// ---- the frame cycle ------------------------------------------------------

/// First frame, from empty. Returns true when ops are pending.
export fn compoze_mount(h: u64) bool {
    const handle = fromWireHandle(h);
    const rt = runtimes.get(handle) orelse return false;
    runtimes.lock(handle);
    defer runtimes.unlock(handle);
    return rt.mount() catch @panic("OOM");
}

/// The entire cycle, synchronously: update -> view -> diff. The host
/// applies the resulting ops AFTER this returns. `text` is borrowed for
/// the duration of the call.
export fn compoze_dispatch_event(h: u64, node: u32, kind: u32, text_ptr: [*]const u8, text_len: usize, ival: i64) bool {
    const handle = fromWireHandle(h);
    const rt = runtimes.get(handle) orelse return false;
    runtimes.lock(handle);
    defer runtimes.unlock(handle);
    // A host passing an unknown event-kind number is a no-op, not a fault.
    const ev_kind = std.enums.fromInt(compoze.EventKind, kind) orelse return false;
    return rt.dispatch(node, ev_kind, text_ptr[0..text_len], ival) catch @panic("OOM");
}

/// The host's periodic pump: runs the app's optional tickHook (async
/// completions land in app state there), rebuilds, diffs. An unchanged
/// frame provably emits zero ops, so an idle 50 ms pump is microseconds.
export fn compoze_tick(h: u64) bool {
    const handle = fromWireHandle(h);
    const rt = runtimes.get(handle) orelse return false;
    runtimes.lock(handle);
    defer runtimes.unlock(handle);
    return rt.tick() catch @panic("OOM");
}

// ---- the drain triplet ------------------------------------------------------

/// Bytes pending for this handle (0 = nothing). The buffer the pointer
/// below addresses is header + ops + string blob; see compoze_abi.h.
export fn compoze_ops_len(h: u64) u32 {
    const handle = fromWireHandle(h);
    const rt = runtimes.get(handle) orelse return 0;
    runtimes.lock(handle);
    defer runtimes.unlock(handle);
    // 0 when NOTHING is pending, per the header contract — an empty
    // finalized buffer is still 16 header bytes, and returning those
    // would spin every host's `while (ops_len > 0)` drain loop forever
    // (which is exactly how this bug was found, by the DOM adapter's
    // Node test hanging).
    if (rt.ops.count() == 0) return 0;
    const buf = rt.opsBytes() catch @panic("OOM");
    return @intCast(buf.len);
}

/// Valid until the NEXT compoze call on this handle (any call may
/// reallocate — and on wasm may grow memory, detaching a JS host's cached
/// views). Apply, then consume, before calling back in.
export fn compoze_ops_ptr(h: u64) [*]const u8 {
    const handle = fromWireHandle(h);
    const rt = runtimes.get(handle) orelse return @ptrFromInt(@alignOf(u8));
    runtimes.lock(handle);
    defer runtimes.unlock(handle);
    const buf = rt.opsBytes() catch @panic("OOM");
    return buf.ptr;
}

/// Clears the buffer and releases quarantined node ids for reuse — the
/// host's statement that every drained op has been applied.
export fn compoze_ops_consume(h: u64) void {
    const handle = fromWireHandle(h);
    const rt = runtimes.get(handle) orelse return;
    runtimes.lock(handle);
    defer runtimes.unlock(handle);
    rt.opsConsume() catch @panic("OOM");
}

// ---- host staging (same role as zmp_alloc/zmp_free) -----------------------

export fn compoze_alloc(len: usize) ?[*]u8 {
    const buf = alloc.alloc(u8, len) catch return null;
    return buf.ptr;
}

export fn compoze_free(ptr: [*]u8, len: usize) void {
    alloc.free(ptr[0..len]);
}
