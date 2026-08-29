//! `zmp bindings`'s core: comptime-reflects a target api module (built by
//! build.zig as the `target_api` import, pointed at examples/ledger/core/api.zig
//! by default) and emits `zmp.abi.json` — the manifest every language
//! generator in ../gen-swift, ../gen-kotlin, ../gen-ts consumes.
//!
//! This is the concrete proof of §3.1's claim: the interface definition
//! is ordinary Zig, not a parallel .idl file, because everything below
//! walks real `@typeInfo` on the module the app author actually wrote.
//!
//! Classification (§4.1): a pub struct with any pub fn decl is an
//! *object* — it has identity, so it gets a Handle and lifecycle
//! functions in the manifest. A pub struct with only fields is a
//! *record* — copied by value, no handle. Enums, error sets, and tagged
//! unions are recorded as their own kinds.

const std = @import("std");
const api = @import("target_api");
const wire_mod = @import("target_wire");
const abihash = @import("abihash.zig");
const paramnames = @import("paramnames.zig");

/// The api module's SOURCE, for parameter-name extraction: @typeInfo has
/// no parameter names, so they come from a scan of the same file
/// `target_api` compiles (build.zig wires both imports side by side so
/// the paths cannot silently diverge). @embedFile needs no I/O — the
/// wasm32-wasi genabi build works identically.
const api_source = @embedFile("target_api_source");

const TypeKind = enum { record, object, @"enum", error_set, tagged_union, primitive, string, list };

const FieldDesc = struct {
    name: []const u8,
    type_ref: []const u8, // name of another manifest type, or a primitive tag like "i64"/"string"
    is_list: bool = false,
};

const EnumCase = struct { name: []const u8 };

const UnionVariant = struct {
    name: []const u8,
    fields: []FieldDesc,
};

const Param = struct {
    name: []const u8,
    type_ref: []const u8,
    is_list: bool = false,
};

const MethodDesc = struct {
    name: []const u8,
    params: []Param,
    return_type: []const u8, // "void", a type_ref, or "void" for callback-registration methods
    throws: ?[]const u8 = null, // name of the error_set type_ref, if the return is an error union
    is_async: bool = false, // true if the return type is zmp.Future(...)
    is_callback_registration: bool = false,
    /// The event type a `zmp.Callback(EventT)` parameter carries — set
    /// only when `is_callback_registration` is true. Without this, a
    /// generator has no way to know what type `onSync`'s listener should
    /// actually receive; the manifest would describe the *shape* of a
    /// callback-registration method (name, no params, void return) but
    /// not what it's a callback *for*.
    callback_event_type: ?[]const u8 = null,
};

/// One field's real C ABI position, computed via `@offsetOf`/`@sizeOf` on
/// the matching `Zmp<Name>` extern struct in wire.zig — not hand-copied
/// into the generator, so the manifest can never drift from what
/// `zmp_abi.h` actually declares. See the module doc for why this exists.
const WireField = struct {
    name: []const u8,
    offset: u32,
    size: u32,
};

const WireEnumValue = struct {
    name: []const u8,
    value: i64,
};

const WireLayout = struct {
    kind: enum { record, int_enum },
    total_size: u32 = 0,
    alignment: u32 = 0,
    fields: []WireField = &.{}, // populated when kind == .record
    underlying_bits: u32 = 0, // populated when kind == .int_enum
    values: []WireEnumValue = &.{}, // populated when kind == .int_enum
};

const TypeDesc = struct {
    name: []const u8,
    kind: TypeKind,
    fields: []FieldDesc = &.{},
    cases: []EnumCase = &.{},
    variants: []UnionVariant = &.{},
    methods: []MethodDesc = &.{},
    /// Populated only for the object kind, from its `init` — a generator
    /// needs to know how to construct the type as much as how to call
    /// methods on it, and `init`/`deinit` are otherwise filtered out of
    /// `methods` as lifecycle plumbing the handle table already owns.
    constructor: ?MethodDesc = null,
    /// Null for the object type (handle-based, no wire struct of its own)
    /// and for any domain type with no matching `Zmp<Name>` in wire.zig.
    wire: ?WireLayout = null,
};

const Manifest = struct {
    /// Manifest *schema* version — bumped when the JSON shape genabi
    /// emits changes (a new field, a renamed one), so a generator built
    /// against an older schema fails clearly instead of silently
    /// ignoring a field it doesn't know about. Bumped to "1" when
    /// `abi_hash` was added.
    version: []const u8 = "1",
    source: []const u8 = "examples/ledger/core/api.zig",
    /// The handle's own wire representation — always a bare scalar (see
    /// the comment on `zmp_handle` in zmp_abi.h), so it needs no
    /// reflection of its own; stated here once for the generators.
    handle_repr: []const u8 = "u64",
    /// A structural fingerprint of `api.zig`'s *content* (as opposed to
    /// `version` above, which is the manifest *schema*'s own version) —
    /// see `abihash.zig`'s doc comment. The exact same value is computed
    /// independently inside the compiled library itself
    /// (`examples/ledger/core/lib.zig`'s `zmp_abi_hash` export); a
    /// generated binding bakes this manifest value in and compares it
    /// against the library's at load time, catching a stale binding or
    /// a rebuilt-but-not-regenerated library immediately.
    abi_hash: []const u8,
    types: []const TypeDesc,
};

var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
const arena = arena_state.allocator();
var type_descs: std.ArrayListUnmanaged(TypeDesc) = .empty;
var seen: std.StringHashMapUnmanaged(void) = .empty;

/// Zig error sets are structural, not nominal: `pub const LedgerError =
/// error{...}` and an inferred `!void` with the same members are the same
/// type, and `@typeName` on either spells out the full member list rather
/// than "LedgerError". That's *why* the manifest can safely dedupe them
/// into one entry (§4.2's exhaustiveness claim depends on that), but it
/// also means the entry's name is unusable as a generated Swift/Kotlin/TS
/// identifier as-is. `main` registers the structural name first, then
/// records the friendly `pub const` name here; `applyAliases` rewrites
/// every reference afterward.
var aliases: std.StringHashMapUnmanaged([]const u8) = .empty;

/// Error sets can't resolve their wire layout at registration time (they
/// don't know their own friendly name yet — see `aliases` above), so the
/// lookup happens in `main`'s top-level loop instead and is stashed here,
/// keyed by the *friendly* name, for `applyAliases` to attach afterward.
var pending_wire: std.StringHashMapUnmanaged(WireLayout) = .empty;

fn wireStructLayout(comptime T: type) WireLayout {
    const info = @typeInfo(T).@"struct";
    var fields: std.ArrayListUnmanaged(WireField) = .empty;
    inline for (info.fields) |f| {
        fields.append(arena, .{
            .name = f.name,
            .offset = @offsetOf(T, f.name),
            .size = @sizeOf(f.type),
        }) catch unreachable;
    }
    return .{ .kind = .record, .total_size = @sizeOf(T), .alignment = @alignOf(T), .fields = fields.items };
}

fn wireEnumLayout(comptime T: type) WireLayout {
    const info = @typeInfo(T).@"enum";
    var values: std.ArrayListUnmanaged(WireEnumValue) = .empty;
    inline for (info.fields) |f| {
        values.append(arena, .{ .name = f.name, .value = @intFromEnum(@field(T, f.name)) }) catch unreachable;
    }
    return .{ .kind = .int_enum, .underlying_bits = @typeInfo(info.tag_type).int.bits, .values = values.items };
}

/// The naming convention every wire type in wire.zig follows: `Money` (a
/// domain record) has a byte-for-byte counterpart named `ZmpMoney`.
/// Returns null when no such type exists (the object type `Ledger` has
/// none — it's handle-based, not a wire struct — and that's expected).
fn wireLayoutFor(comptime bare_name: []const u8) ?WireLayout {
    const wire_name = "Zmp" ++ bare_name;
    if (!@hasDecl(wire_mod, wire_name)) return null;
    const WireT = @field(wire_mod, wire_name);
    return switch (@typeInfo(WireT)) {
        .@"struct" => wireStructLayout(WireT),
        .@"enum" => wireEnumLayout(WireT),
        else => null,
    };
}

/// Strips a manifest name's module qualifier at comptime: "api.Money" ->
/// "Money". Every wire-type lookup needs the bare form since wire.zig's
/// names aren't module-qualified.
fn bareOf(comptime qualified: []const u8) []const u8 {
    comptime {
        if (std.mem.lastIndexOfScalar(u8, qualified, '.')) |i| return qualified[i + 1 ..];
        return qualified;
    }
}

/// bareOf for runtime slices (describeConstructor receives its object
/// name as a runtime value).
fn bareOfRuntime(qualified: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, qualified, '.')) |i| return qualified[i + 1 ..];
    return qualified;
}

fn primName(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .int => |i| std.fmt.allocPrint(arena, "{s}{d}", .{ if (i.signedness == .signed) "i" else "u", i.bits }) catch unreachable,
        .float => "f64",
        .bool => "bool",
        .void => "void",
        else => @typeName(T),
    };
}

/// Resolves a Zig type down to the string the manifest uses to refer to
/// it, registering struct/enum/union/error-set types into `type_descs` the
/// first time they're seen (so a type used by two methods is emitted once).
fn typeRef(comptime T: type) []const u8 {
    const info = @typeInfo(T);
    return switch (info) {
        .pointer => |p| blk: {
            if (p.size == .slice and p.child == u8) break :blk "string";
            if (p.size == .slice) break :blk typeRef(p.child); // caller marks is_list
            break :blk typeRef(p.child);
        },
        .@"struct" => registerStruct(T),
        .@"enum" => registerEnum(T),
        .@"union" => registerUnion(T),
        .error_set => registerErrorSet(T),
        .error_union => |eu| typeRef(eu.payload), // resolved separately via `throws`
        else => primName(T),
    };
}

fn isList(comptime T: type) bool {
    const info = @typeInfo(T);
    return info == .pointer and info.pointer.size == .slice and info.pointer.child != u8;
}

fn registerStruct(comptime T: type) []const u8 {
    return registerNamedStruct(T, @typeName(T));
}

/// `zmp.exported(struct { ... })` returns the anonymous struct type
/// itself — the wrapper is an identity function (see runtime/zmp.zig) —
/// so `@typeName` on it is a compiler-mangled name like
/// `api.Ledger__struct_1234`, not `api.Ledger`. The top-level walk in
/// `main` knows the real declaration name (`Ledger`) and passes it in
/// here explicitly; every other call site (fields, params, nested types)
/// only ever sees genuinely-named `pub const X = struct {...}` types, so
/// it falls back to `@typeName` above.
fn registerNamedStruct(comptime T: type, comptime override_name: []const u8) []const u8 {
    const name = override_name;
    if (seen.contains(name)) return name;
    seen.put(arena, name, {}) catch unreachable;

    const info = @typeInfo(T).@"struct";
    var has_methods = false;
    inline for (info.decls) |d| {
        if (@typeInfo(@TypeOf(@field(T, d.name))) == .@"fn") has_methods = true;
    }

    if (has_methods) {
        var methods: std.ArrayListUnmanaged(MethodDesc) = .empty;
        var constructor: ?MethodDesc = null;
        inline for (info.decls) |d| {
            const DT = @TypeOf(@field(T, d.name));
            if (@typeInfo(DT) != .@"fn") continue;
            if (comptime std.mem.eql(u8, d.name, "deinit")) continue;
            if (comptime std.mem.eql(u8, d.name, "init")) {
                constructor = describeConstructor(name, @field(T, d.name));
                continue;
            }
            methods.append(arena, describeMethod(name, d.name, @field(T, d.name))) catch unreachable;
        }
        // Objects are handle-based (§4.1) — there is no `ZmpLedger` wire
        // struct to reflect on, so `wireLayoutFor` correctly finds nothing.
        type_descs.append(arena, .{ .name = name, .kind = .object, .methods = methods.items, .constructor = constructor, .wire = wireLayoutFor(bareOf(name)) }) catch unreachable;
    } else {
        var fields: std.ArrayListUnmanaged(FieldDesc) = .empty;
        inline for (info.fields) |f| {
            fields.append(arena, .{ .name = f.name, .type_ref = typeRef(f.type), .is_list = isList(f.type) }) catch unreachable;
        }
        type_descs.append(arena, .{ .name = name, .kind = .record, .fields = fields.items, .wire = wireLayoutFor(bareOf(name)) }) catch unreachable;
    }
    return name;
}

fn registerEnum(comptime T: type) []const u8 {
    const name = @typeName(T);
    if (seen.contains(name)) return name;
    seen.put(arena, name, {}) catch unreachable;
    const info = @typeInfo(T).@"enum";
    var cases: std.ArrayListUnmanaged(EnumCase) = .empty;
    inline for (info.fields) |f| cases.append(arena, .{ .name = f.name }) catch unreachable;
    type_descs.append(arena, .{ .name = name, .kind = .@"enum", .cases = cases.items, .wire = wireLayoutFor(bareOf(name)) }) catch unreachable;
    return name;
}

fn registerErrorSet(comptime T: type) []const u8 {
    const name = @typeName(T);
    if (seen.contains(name)) return name;
    seen.put(arena, name, {}) catch unreachable;
    const info = @typeInfo(T).error_set orelse &.{};
    var cases: std.ArrayListUnmanaged(EnumCase) = .empty;
    inline for (info) |e| cases.append(arena, .{ .name = e.name }) catch unreachable;
    type_descs.append(arena, .{ .name = name, .kind = .error_set, .cases = cases.items }) catch unreachable;
    return name;
}

fn registerUnion(comptime T: type) []const u8 {
    const name = @typeName(T);
    if (seen.contains(name)) return name;
    seen.put(arena, name, {}) catch unreachable;
    const info = @typeInfo(T).@"union";
    var variants: std.ArrayListUnmanaged(UnionVariant) = .empty;
    inline for (info.fields) |f| {
        var vfields: std.ArrayListUnmanaged(FieldDesc) = .empty;
        const vinfo = @typeInfo(f.type);
        if (vinfo == .@"struct") {
            inline for (vinfo.@"struct".fields) |vf| {
                vfields.append(arena, .{ .name = vf.name, .type_ref = typeRef(vf.type), .is_list = isList(vf.type) }) catch unreachable;
            }
        } else {
            _ = typeRef(f.type);
            vfields.append(arena, .{ .name = "value", .type_ref = typeRef(f.type) }) catch unreachable;
        }
        variants.append(arena, .{ .name = f.name, .fields = vfields.items }) catch unreachable;
    }
    type_descs.append(arena, .{ .name = name, .kind = .tagged_union, .variants = variants.items, .wire = wireLayoutFor(bareOf(name)) }) catch unreachable;
    return name;
}

/// `init`'s return type is `!Self` — an error union around the *very
/// object type currently being registered*, under its unaliased
/// compiler-mangled name (see the comment on `registerNamedStruct`).
/// Running it through the normal `typeRef`/`registerStruct` path would
/// try to re-register that type a second time, under the wrong name.
/// The constructor's return type is always simply the object's own
/// (already-friendly) `object_name`, so this resolves everything else
/// about `init` the normal way and substitutes that in directly.
fn describeConstructor(object_name: []const u8, comptime func: anytype) MethodDesc {
    const info = @typeInfo(@TypeOf(func)).@"fn";
    var params: std.ArrayListUnmanaged(Param) = .empty;
    inline for (info.params, 0..) |p, i| {
        const PT = p.type.?;
        if (comptime PT == std.mem.Allocator) continue; // supplied by the runtime on every platform
        params.append(arena, .{
            // The source scan indexes by the same raw @typeInfo position
            // `i`, so the skip rules above are never re-implemented; a
            // scanner miss falls back to the historical arg{d} spelling —
            // a degraded name, never a broken manifest.
            .name = paramnames.paramName(api_source, bareOfRuntime(object_name), "init", i) orelse
                std.fmt.allocPrint(arena, "arg{d}", .{i}) catch unreachable,
            .type_ref = typeRef(PT),
            .is_list = isList(PT),
        }) catch unreachable;
    }
    const RT = info.return_type.?;
    const rinfo = @typeInfo(RT);
    var throws: ?[]const u8 = null;
    if (comptime rinfo == .error_union) {
        const structural = registerErrorSet(rinfo.error_union.error_set);
        // Unlike LedgerError, this error union is very likely *inferred*
        // (`!Self`, not `SomeError!Self`) — it has no `pub const` name in
        // api.zig for the top-level loop to alias, so it would otherwise
        // reach the generators as an unreadable structural spelling.
        // Synthesizing "<Object>InitError" only when nothing has claimed
        // that structural name yet keeps a genuinely-named constructor
        // error (if an author ever writes one) taking priority.
        if (!aliases.contains(structural)) {
            const synthetic = std.fmt.allocPrint(arena, "{s}InitError", .{object_name}) catch unreachable;
            aliases.put(arena, structural, synthetic) catch unreachable;
        }
        throws = structural;
    }
    return .{ .name = "init", .params = params.items, .return_type = object_name, .throws = throws };
}

fn isFutureType(comptime T: type) bool {
    // zmp.Future(X) instantiations are named "zmp.Future(X)" by Zig's
    // generic-instantiation naming; matching on that prefix is how the
    // generator tells "this method is async" apart from "returns a plain
    // struct that happens to have a `result` field".
    return std.mem.indexOf(u8, @typeName(T), "Future(") != null;
}

fn describeMethod(container: []const u8, name: []const u8, comptime func: anytype) MethodDesc {
    const info = @typeInfo(@TypeOf(func)).@"fn";
    var params: std.ArrayListUnmanaged(Param) = .empty;
    inline for (info.params, 0..) |p, i| {
        const PT = p.type.?;
        // Skip the receiver (*Self) and any runtime plumbing params
        // (Allocator, *EventLoop, ?Guard) — these are supplied by the
        // runtime/C-ABI layer on every platform, never by the app
        // developer calling the binding. `?Guard` specifically is the
        // §4.3 locking hook lib.zig threads through settle() — see
        // runtime/core/guard.zig; it has no wire representation at all.
        if (comptime i == 0) continue;
        if (comptime PT == std.mem.Allocator) continue;
        const pinfo = @typeInfo(PT);
        if (comptime (pinfo == .pointer and pinfo.pointer.size == .one and std.mem.indexOf(u8, @typeName(pinfo.pointer.child), "EventLoop") != null)) continue;
        if (comptime (pinfo == .optional and std.mem.indexOf(u8, @typeName(pinfo.optional.child), ".Guard") != null)) continue;
        if (comptime (pinfo == .@"struct" and std.mem.indexOf(u8, @typeName(PT), "Callback(") != null)) {
            // Callback registration: no manifest param, method is flagged instead.
            continue;
        }
        params.append(arena, .{
            // Same raw-index scan + arg{d} fallback as describeConstructor.
            .name = paramnames.paramName(api_source, bareOfRuntime(container), name, i) orelse
                std.fmt.allocPrint(arena, "arg{d}", .{i}) catch unreachable,
            .type_ref = typeRef(PT),
            .is_list = isList(PT),
        }) catch unreachable;
    }

    var is_callback_reg = false;
    var callback_event_type: ?[]const u8 = null;
    inline for (info.params) |p| {
        const pinfo = @typeInfo(p.type.?);
        if (pinfo == .@"struct" and comptime std.mem.indexOf(u8, @typeName(p.type.?), "Callback(") != null) {
            is_callback_reg = true;
            // Callback(Event) = struct { ctx: ?*anyopaque, call: *const fn(ctx, Event) void }
            // — the event type is the `call` field's second fn parameter.
            const call_fn_ptr_info = @typeInfo(pinfo.@"struct".fields[1].type);
            const call_fn_info = @typeInfo(call_fn_ptr_info.pointer.child).@"fn";
            const EventT = call_fn_info.params[1].type.?;
            callback_event_type = typeRef(EventT);
        }
    }

    const RT = info.return_type.?;
    // `settle()` returns `*zmp.Future(T)` — a pointer, since the runtime
    // hands ownership of a heap-allocated Future across the boundary — so
    // the future/pointer check derefs one level before inspecting.
    const RT_bare = comptime if (@typeInfo(RT) == .pointer) @typeInfo(RT).pointer.child else RT;
    if (comptime isFutureType(RT_bare)) {
        // zmp.Future(LedgerError!Receipt): unwrap to find the payload/error.
        const future_payload = @typeInfo(RT_bare).@"struct".fields[1].type; // `result: ?T`
        const opt_info = @typeInfo(future_payload).optional;
        const inner = opt_info.child;
        const inner_info = @typeInfo(inner);
        if (comptime (inner_info == .error_union)) {
            return .{ .name = name, .params = params.items, .return_type = typeRef(inner_info.error_union.payload), .throws = registerErrorSet(inner_info.error_union.error_set), .is_async = true };
        }
        return .{ .name = name, .params = params.items, .return_type = typeRef(inner), .is_async = true };
    }

    const rinfo = @typeInfo(RT);
    if (comptime (rinfo == .error_union)) {
        const payload = rinfo.error_union.payload;
        return .{
            .name = name,
            .params = params.items,
            .return_type = if (comptime payload == void) "void" else typeRef(payload),
            .throws = registerErrorSet(rinfo.error_union.error_set),
            .is_callback_registration = is_callback_reg,
            .callback_event_type = callback_event_type,
        };
    }
    return .{
        .name = name,
        .params = params.items,
        .return_type = if (comptime RT == void) "void" else typeRef(RT),
        .is_callback_registration = is_callback_reg,
        .callback_event_type = callback_event_type,
    };
}

fn applyAliases() void {
    for (type_descs.items) |*t| {
        if (aliases.get(t.name)) |friendly| t.name = friendly;
        // Error sets only learn their wire layout once they have their
        // friendly name (see `pending_wire`'s doc comment) — attach it now
        // that `t.name` has just been renamed to that friendly form.
        if (pending_wire.get(t.name)) |layout| t.wire = layout;
        for (t.fields) |*f| {
            if (aliases.get(f.type_ref)) |friendly| f.type_ref = friendly;
        }
        for (t.methods) |*m| {
            if (m.throws) |thrown| {
                if (aliases.get(thrown)) |friendly| m.throws = friendly;
            }
            if (aliases.get(m.return_type)) |friendly| m.return_type = friendly;
            for (m.params) |*p| {
                if (aliases.get(p.type_ref)) |friendly| p.type_ref = friendly;
            }
            if (m.callback_event_type) |evt| {
                if (aliases.get(evt)) |friendly| m.callback_event_type = friendly;
            }
        }
        if (t.constructor) |*c| {
            if (c.throws) |thrown| {
                if (aliases.get(thrown)) |friendly| c.throws = friendly;
            }
            for (c.params) |*p| {
                if (aliases.get(p.type_ref)) |friendly| p.type_ref = friendly;
            }
        }
        for (t.variants) |*v| {
            for (v.fields) |*f| {
                if (aliases.get(f.type_ref)) |friendly| f.type_ref = friendly;
            }
        }
    }
}

pub fn main() !void {
    const info = @typeInfo(api).@"struct";
    inline for (info.decls) |d| {
        const DT = @TypeOf(@field(api, d.name));
        if (@typeInfo(DT) != .type) continue; // only pub-const-type decls describe the API surface
        const T = @field(api, d.name);
        switch (@typeInfo(T)) {
            .@"struct" => _ = registerNamedStruct(T, "api." ++ d.name),
            .@"enum" => _ = registerEnum(T),
            .error_set => {
                const structural_name = registerErrorSet(T);
                aliases.put(arena, structural_name, "api." ++ d.name) catch unreachable;
                if (wireLayoutFor(d.name)) |layout| {
                    pending_wire.put(arena, "api." ++ d.name, layout) catch unreachable;
                }
            },
            .@"union" => _ = registerUnion(T),
            else => {},
        }
    }

    applyAliases();
    const hash_hex = try std.fmt.allocPrint(arena, "{x:0>16}", .{abihash.computeAbiHash(api)});
    const manifest = Manifest{ .abi_hash = hash_hex, .types = type_descs.items };
    const json = try std.json.Stringify.valueAlloc(arena, manifest, .{ .whitespace = .indent_2 });
    writeStdout(json);
    writeStdout("\n");
}

/// A raw write to fd 1: genabi is a build-time CLI tool, and this avoids
/// chasing std's in-flux buffered-writer API across versions —
/// `zmp bindings > zmp.abi.json` just needs bytes on stdout. Two branches
/// because genabi itself is compiled and RUN for more than one target:
/// natively for the manifest Swift/Kotlin consume (both 64-bit platforms,
/// matching the host), and as wasm32-wasi (run under Node's WASI
/// support, see tools/genabi/run-wasm32.mjs) so the wire layout it
/// reflects on actually has wasm32's 4-byte pointers — the real bug this
/// second target exists to fix: a manifest built by a native genabi
/// reports `Person` as 32 bytes (8-byte pointers), but the compiled
/// wasm32 binary lays it out as 16 bytes, silently corrupting every
/// generated web binding that trusted the wrong manifest.
fn writeStdout(bytes: []const u8) void {
    const builtin = @import("builtin");
    if (builtin.target.os.tag == .wasi) {
        const iov = [1]std.os.wasi.ciovec_t{.{ .base = bytes.ptr, .len = bytes.len }};
        var nwritten: usize = 0;
        _ = std.os.wasi.fd_write(1, &iov, 1, &nwritten);
    } else {
        var written: usize = 0;
        while (written < bytes.len) {
            written += std.os.linux.write(1, bytes[written..].ptr, bytes.len - written);
        }
    }
}
