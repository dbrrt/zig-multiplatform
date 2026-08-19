//! `zmp bindings`'s core: comptime-reflects a target api module (built by
//! build.zig as the `target_api` import, pointed at examples/core/api.zig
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
};

const TypeDesc = struct {
    name: []const u8,
    kind: TypeKind,
    fields: []FieldDesc = &.{},
    cases: []EnumCase = &.{},
    variants: []UnionVariant = &.{},
    methods: []MethodDesc = &.{},
};

const Manifest = struct {
    version: []const u8 = "0",
    source: []const u8 = "examples/core/api.zig",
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
        inline for (info.decls) |d| {
            const DT = @TypeOf(@field(T, d.name));
            if (@typeInfo(DT) != .@"fn") continue;
            if (comptime (std.mem.eql(u8, d.name, "init") or std.mem.eql(u8, d.name, "deinit"))) continue;
            methods.append(arena, describeMethod(d.name, @field(T, d.name))) catch unreachable;
        }
        type_descs.append(arena, .{ .name = name, .kind = .object, .methods = methods.items }) catch unreachable;
    } else {
        var fields: std.ArrayListUnmanaged(FieldDesc) = .empty;
        inline for (info.fields) |f| {
            fields.append(arena, .{ .name = f.name, .type_ref = typeRef(f.type), .is_list = isList(f.type) }) catch unreachable;
        }
        type_descs.append(arena, .{ .name = name, .kind = .record, .fields = fields.items }) catch unreachable;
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
    type_descs.append(arena, .{ .name = name, .kind = .@"enum", .cases = cases.items }) catch unreachable;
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
    type_descs.append(arena, .{ .name = name, .kind = .tagged_union, .variants = variants.items }) catch unreachable;
    return name;
}

fn isFutureType(comptime T: type) bool {
    // zmp.Future(X) instantiations are named "zmp.Future(X)" by Zig's
    // generic-instantiation naming; matching on that prefix is how the
    // generator tells "this method is async" apart from "returns a plain
    // struct that happens to have a `result` field".
    return std.mem.indexOf(u8, @typeName(T), "Future(") != null;
}

fn describeMethod(name: []const u8, comptime func: anytype) MethodDesc {
    const info = @typeInfo(@TypeOf(func)).@"fn";
    var params: std.ArrayListUnmanaged(Param) = .empty;
    inline for (info.params, 0..) |p, i| {
        const PT = p.type.?;
        // Skip the receiver (*Self) and any runtime plumbing params
        // (Allocator, *EventLoop) — these are supplied by the runtime on
        // every platform, never by the app developer calling the binding.
        if (comptime i == 0) continue;
        if (comptime PT == std.mem.Allocator) continue;
        const pinfo = @typeInfo(PT);
        if (comptime (pinfo == .pointer and pinfo.pointer.size == .one and std.mem.indexOf(u8, @typeName(pinfo.pointer.child), "EventLoop") != null)) continue;
        if (comptime (pinfo == .@"struct" and std.mem.indexOf(u8, @typeName(PT), "Callback(") != null)) {
            // Callback registration: no manifest param, method is flagged instead.
            continue;
        }
        params.append(arena, .{
            .name = std.fmt.allocPrint(arena, "arg{d}", .{i}) catch unreachable,
            .type_ref = typeRef(PT),
            .is_list = isList(PT),
        }) catch unreachable;
    }

    var is_callback_reg = false;
    inline for (info.params) |p| {
        const pinfo = @typeInfo(p.type.?);
        if (pinfo == .@"struct" and std.mem.indexOf(u8, @typeName(p.type.?), "Callback(") != null) is_callback_reg = true;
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
        };
    }
    return .{
        .name = name,
        .params = params.items,
        .return_type = if (comptime RT == void) "void" else typeRef(RT),
        .is_callback_registration = is_callback_reg,
    };
}

fn applyAliases() void {
    for (type_descs.items) |*t| {
        if (aliases.get(t.name)) |friendly| t.name = friendly;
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
            },
            .@"union" => _ = registerUnion(T),
            else => {},
        }
    }

    applyAliases();
    const manifest = Manifest{ .types = type_descs.items };
    const json = try std.json.Stringify.valueAlloc(arena, manifest, .{ .whitespace = .indent_2 });
    // A raw write(2) to fd 1: genabi is a build-time CLI tool, and this
    // avoids chasing std's in-flux buffered-writer API across versions —
    // `zmp bindings > zmp.abi.json` just needs bytes on stdout.
    var written: usize = 0;
    while (written < json.len) {
        written += std.os.linux.write(1, json[written..].ptr, json.len - written);
    }
    _ = std.os.linux.write(1, "\n".ptr, 1);
}
