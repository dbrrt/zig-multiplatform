//! The C ABI surface for the counter project — what `counter_abi.h`
//! declares, implemented against the runtime's `HandleTable`. This file
//! is hand-written (the Phase-0-style "walking skeleton" glue), kept
//! explicit so its shape can be checked against `zmp.abi.json` before a
//! generator produces it automatically — see the ZMP repo's
//! tools/gen-ts/gen-swift/gen-kotlin for what that generator looks like
//! once your api.zig is stable enough to point one at.

const std = @import("std");
const zmp = @import("zmp");
const api = @import("api");
const wire = @import("wire.zig");

const alloc = std.heap.page_allocator;

var counters: zmp.HandleTable(api.Counter) = zmp.HandleTable(api.Counter).init(alloc);

const ZmpCounterError = wire.ZmpCounterError;
const ZmpHandle = wire.ZmpHandle;

fn toWireError(err: api.CounterError) ZmpCounterError {
    return switch (err) {
        error.WouldGoNegative => .would_go_negative,
    };
}

fn toWireHandle(h: zmp.Handle) ZmpHandle {
    return (@as(u64, h.generation) << 32) | @as(u64, h.index);
}
fn fromWireHandle(h: ZmpHandle) zmp.Handle {
    return .{ .index = @truncate(h), .generation = @truncate(h >> 32) };
}

export fn zmp_counter_init(out_handle: *ZmpHandle) ZmpCounterError {
    const instance = api.Counter.init() catch unreachable; // this counter's init cannot fail
    // Allocation failure has no CounterError case of its own in this
    // template (there's nothing domain-shaped to say about it) — a real
    // project's api.zig would add one the same way examples/ledger's
    // `LedgerInitError` does, once init can fail for a reason users
    // should see.
    const h = counters.create(instance) catch @panic("out of memory creating a Counter");
    out_handle.* = toWireHandle(h);
    return .ok;
}

export fn zmp_counter_retain(h: ZmpHandle) void {
    counters.retain(fromWireHandle(h));
}

export fn zmp_counter_release(h: ZmpHandle) void {
    counters.release(fromWireHandle(h));
}

export fn zmp_counter_increment(h: ZmpHandle, by: i64) ZmpCounterError {
    const obj = counters.get(fromWireHandle(h)) orelse return .would_go_negative;
    obj.increment(by) catch |err| return toWireError(err);
    return .ok;
}

export fn zmp_counter_reset(h: ZmpHandle) void {
    const obj = counters.get(fromWireHandle(h)) orelse return;
    obj.reset();
}

export fn zmp_counter_value(h: ZmpHandle) i64 {
    const obj = counters.get(fromWireHandle(h)) orelse return 0;
    return obj.value();
}
