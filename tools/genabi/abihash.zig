//! A structural fingerprint of an API surface, computed entirely at
//! comptime (no allocator, no runtime I/O) so the exact same function
//! can be called from two very different places and always agree:
//! genabi (a host tool — `Api` is still a comptime-known type there)
//! when it writes `zmp.abi.json`'s new `abi_hash` field, and the
//! compiled library itself (`examples/ledger/core/lib.zig`), which
//! embeds the result as a real exported constant, `zmp_abi_hash()`. A
//! generated binding compares its own baked-in hash (from the manifest
//! it was generated against) to the actual library's exported hash at
//! load time — a stale binding, or a rebuilt library nobody
//! regenerated bindings for, is a loud, immediate, named error instead
//! of a silently wrong field offset three calls later.
//!
//! Deliberately NOT a rehash of genabi's own reflection/classification
//! logic in full (wire offsets, alias resolution, etc. all stay
//! genabi-only — that needs a runtime allocator a compiled library's
//! comptime context doesn't have) — but it DOES reuse genabi's central
//! classification rule, because skipping it produces a fingerprint that
//! doesn't actually work: **a pub struct with any pub fn decl is an
//! object, walked by its callable surface; a pub struct with only
//! fields is a record, walked by its fields** (main.zig's own doc
//! comment states this rule first).
//!
//! Two real bugs were caught and fixed while building this, both by the
//! same method: build the real library, call the real exported
//! `zmp_abi_hash()`, and compare against genabi's real manifest — not by
//! trusting the unit tests alone (see the note further down on why the
//! unit tests in this file couldn't catch either one on their own).
//!
//! Bug 1: an earlier version hashed only each top-level declaration's
//! OWN `@typeName` without recursing into it — since every top-level
//! declaration on an API module is itself a *type* (`Money`, `Ledger`,
//! ...), `@typeName` of `@TypeOf(a_type_value)` is always just the
//! literal string `"type"`, so that version was blind to every real
//! change anywhere inside any of them.
//!
//! Bug 2, found immediately after fixing bug 1 by re-running the exact
//! same real-library check: genabi's computed hash and the compiled
//! library's still didn't match, for a REAL, unmodified `api.zig`.
//! Traced decl-by-decl to `SyncEvent`, a `union(enum)` with one variant
//! typed as an inline anonymous struct (`expense_added: struct { by:
//! Person, amount: Money }`). Confirmed directly with a standalone
//! two-module probe outside this codebase: `@typeName` of an anonymous
//! struct type embeds a compiler-internal disambiguating counter
//! (`Wrapper__struct_32767` vs. `Wrapper__struct_32769` for the
//! textually-identical type, compiled twice as two separate `zig
//! build-exe` invocations) — stable within one compilation, but NOT
//! across the two independent ones genabi and `lib.zig` each are. Every
//! NAMED type (anything declared as `pub const X = struct {...}`) is
//! unaffected — only genuinely anonymous, inline type expressions get
//! the counter. Fixed by never calling `@typeName` on a composite type
//! (struct/enum/union/error_set/function) at all: every one of those is
//! instead walked structurally (field/decl/tag names, recursively
//! hashed field/param/return types) using only source-stable strings.
//! `@typeName` is used only for the handful of genuinely primitive leaf
//! kinds (the `else` branch below) where Zig's printed form is always
//! stable.

const std = @import("std");

fn fnv1a(h: u64, bytes: []const u8) u64 {
    var hash = h;
    for (bytes) |b| {
        hash ^= b;
        hash *%= 0x100000001b3;
    }
    return hash;
}

/// Belt-and-braces backstop alongside the cycle-breaking `visiting` list
/// below — the API surface here is small and shallow by construction,
/// so a depth this generous is never expected to bind in practice.
const max_depth = 64;

/// genabi's own classification rule (main.zig's doc comment): "a pub
/// struct with any pub fn decl is an object... a pub struct with only
/// fields is a record." Extracted as its own pure, directly-testable
/// function — see this file's tests for why that separation matters.
fn isObject(comptime s: std.builtin.Type.Struct) bool {
    return s.decls.len > 0;
}

/// Mirrors genabi's own `isCallbackType`/param-skip checks in main.zig
/// (`Future(`, `Callback(`, `EventLoop`, `Allocator`, `.Guard`) — the
/// exact same "these are runtime plumbing supplied by the framework, not
/// part of the wire ABI a binding marshals" reasoning applies here, for
/// a second, more urgent reason beyond staying consistent with genabi's
/// own manifest: recursing INTO these types' own implementations (an
/// `EventLoop` reaching into `std.Thread.Mutex`, atomics, allocators...)
/// is enormous in practice — an early version of this file, after
/// gaining pointer-child recursion, took over a minute and still hadn't
/// finished hashing the real `api.zig` before this exclusion was added.
/// All of these are NAMED types (never the anonymous-literal kind bug 2
/// describes), so folding in their own bare `@typeName` as a leaf marker
/// is safe and — for the generic `Future(T)`/`Callback(T)` wrappers
/// specifically — already captures what actually matters: `@typeName`
/// of a generic instantiation spells out its type argument by name
/// (`Future(api.LedgerError!api.Receipt)`), so a real change to the
/// async result/event type still changes this string even without
/// walking into `Future`'s own internals.
fn isFrameworkInfrastructure(comptime T: type) bool {
    if (T == std.mem.Allocator) return true;
    const name = @typeName(T);
    inline for (.{ "EventLoop", ".Guard", "Callback(", "Future(", "Thread.Mutex", "ArrayListUnmanaged", "HashMapUnmanaged" }) |marker| {
        if (std.mem.indexOf(u8, name, marker) != null) return true;
    }
    return false;
}

/// A function's own parameter and return types, recursively — never its
/// `@typeName` (an inferred error-union return type can itself embed an
/// anonymous payload type, the same instability class as bug 2 in the
/// module doc comment).
fn hashFn(comptime Fn: type, h: u64, comptime depth: u32, comptime enclosing_object: ?type) u64 {
    const info = @typeInfo(Fn).@"fn";
    var hash = fnv1a(h, "fn");
    inline for (info.params) |p| {
        if (p.type) |pt| hash = hashType(pt, hash, depth + 1, enclosing_object);
    }
    if (info.return_type) |rt| hash = hashType(rt, hash, depth + 1, enclosing_object);
    return hash;
}

/// `enclosing_object` is what makes this safe on a REAL object graph, not
/// just a depth cap: an object's own method almost always takes
/// `self: *Self` as its first parameter, which — without this — sends
/// `hashType` straight back into the very object whose decls it's
/// already in the middle of walking, re-expanding every one of its
/// methods again, which re-expands `*Self` again... an exponential
/// blowup (bounded only by `max_depth`, but astronomically before it
/// gets there), not a true infinite loop but just as fatal in practice.
///
/// Caught for real, twice: first as an outright hang on the actual
/// `examples/ledger/core/api.zig` the moment `pointer`/`optional` gained
/// child-type recursion (needed to fix `[]const Person`-style list
/// params being invisible to the hash) — `Ledger.settle`'s own
/// `self: *Self` was the trigger. Fixed *once* already with a growing
/// `visiting: []const type` list threaded through every call — which
/// then caused a SECOND, different hang: `comptime` parameters
/// monomorphize per distinct VALUE in Zig, not just per shape, so a
/// slice whose exact contents differ across nearly every recursion path
/// forces a fresh, separately-analyzed function instantiation for
/// nearly every path — confirmed directly with a minimal two-method
/// repro (`init` alone: fast; `deinit` alone: fast; both together on the
/// same object: hangs), isolating the cause to the growing-slice
/// parameter itself, not the object graph's shape. Fixed for real by
/// tracking only the SINGLE innermost enclosing object type (reassigned
/// only when a new object's own decls start being walked, not appended
/// on every nested call) — bounded to as many distinct values as there
/// are actual object types in the API (one, for this domain), not one
/// per path, so monomorphization stays cheap. This only breaks direct
/// self-reference (an object reachable again from inside its own
/// method), not an A-references-B-references-A cycle across two
/// DIFFERENT objects — not a real concern for this single-object
/// domain, and `max_depth` remains as a backstop for anything else.
fn hashType(comptime T: type, h: u64, comptime depth: u32, comptime enclosing_object: ?type) u64 {
    if (depth >= max_depth) return fnv1a(h, "max_depth_reached");
    if (isFrameworkInfrastructure(T)) return fnv1a(h, @typeName(T));
    if (enclosing_object) |E| {
        if (E == T) return fnv1a(h, "cycle");
    }

    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (isObject(s)) {
                // An OBJECT (genabi's rule): its fields are private
                // implementation (e.g. `Ledger`'s own internal
                // `inner: ledger.Ledger`) — a binding never touches
                // them directly, only the callable surface below, so
                // only that surface is part of this fingerprint.
                var hash = fnv1a(h, "object");
                inline for (s.decls) |d| {
                    hash = fnv1a(hash, d.name);
                    const DT = @TypeOf(@field(T, d.name));
                    if (@typeInfo(DT) == .type) {
                        hash = hashType(@field(T, d.name), hash, depth + 1, T);
                    } else if (@typeInfo(DT) == .@"fn") {
                        hash = hashFn(DT, hash, depth + 1, T);
                    } else {
                        // A non-function, non-type value decl (an
                        // ordinary `pub const`): its VALUE isn't part of
                        // the wire ABI, only that it exists and what
                        // kind of thing it is.
                        hash = fnv1a(hash, @tagName(@typeInfo(DT)));
                    }
                }
                return hash;
            } else {
                // A RECORD (genabi's rule): no methods, so its fields
                // ARE the wire shape a binding depends on.
                var hash = fnv1a(h, "record");
                inline for (s.fields) |f| {
                    hash = fnv1a(hash, f.name);
                    hash = hashType(f.type, hash, depth + 1, enclosing_object);
                }
                return hash;
            }
        },
        .@"enum" => |e| {
            var hash = fnv1a(h, "enum");
            inline for (e.fields) |f| hash = fnv1a(hash, f.name);
            return hash;
        },
        .error_set => |maybe_errors| {
            var hash = fnv1a(h, "error_set");
            if (maybe_errors) |errors| {
                inline for (errors) |e| hash = fnv1a(hash, e.name);
            }
            return hash;
        },
        .@"union" => |u| {
            var hash = fnv1a(h, "union");
            inline for (u.fields) |f| {
                hash = fnv1a(hash, f.name);
                hash = hashType(f.type, hash, depth + 1, enclosing_object);
            }
            return hash;
        },
        .error_union => |eu| {
            var hash = fnv1a(h, "error_union");
            hash = hashType(eu.error_set, hash, depth + 1, enclosing_object);
            return hashType(eu.payload, hash, depth + 1, enclosing_object);
        },
        .pointer => |p| {
            var hash = fnv1a(h, "pointer");
            hash = fnv1a(hash, @tagName(p.size));
            hash = fnv1a(hash, if (p.is_const) "const" else "mut");
            return hashType(p.child, hash, depth + 1, enclosing_object);
        },
        .optional => |o| {
            const hash = fnv1a(h, "optional");
            return hashType(o.child, hash, depth + 1, enclosing_object);
        },
        .array => |a| {
            var hash = fnv1a(h, "array");
            hash = fnv1a(hash, std.fmt.comptimePrint("{d}", .{a.len}));
            return hashType(a.child, hash, depth + 1, enclosing_object);
        },
        // Genuine primitive/builtin leaf kinds: Zig's `@typeName` for
        // these (`i64`, `bool`, `void`, `f64`, ...) is always the same
        // fixed, stable spelling — none of these can be the anonymous,
        // per-compilation-counter-suffixed kind bug 2 (module doc
        // comment) describes, since only struct/enum/union declarations
        // get that treatment.
        else => return fnv1a(h, @typeName(T)),
    }
}

/// `Api` itself is a module (an `@import`ed file) — structurally just
/// another struct type as far as `@typeInfo` is concerned, so the same
/// object/record walk above applies to it directly: it "has decls"
/// (every top-level `pub const`), so its own top-level members are
/// walked as an object's callable/type surface, recursing into each.
pub fn computeAbiHash(comptime Api: type) u64 {
    return hashType(Api, 0xcbf29ce484222325, 0, null); // FNV-1a 64-bit offset basis
}

test "computeAbiHash is deterministic for the same type" {
    const T = struct {
        pub const x: i32 = 1;
        pub fn foo(a: i32) i32 {
            return a;
        }
    };
    try std.testing.expectEqual(computeAbiHash(T), computeAbiHash(T));
}

// A note on what the tests below can and can't isolate: every `Before`/
// `After` pair here is two SEPARATELY DECLARED anonymous struct literals
// — and in Zig, two distinct struct literals are always distinct
// nominal types even when their bodies end up textually identical.
// Since bug 2 above proved `@typeName` on such literals is exactly the
// thing NOT to trust, this file's hash deliberately never calls it on
// composite types — which means these tests genuinely DO isolate
// content differences (an earlier version of this file, before that
// fix, would have made every inequality below trivially true regardless
// of whether the recursion worked, since the top-level `@typeName(T)`
// call alone would already differ). The one thing these tests still
// can't reproduce: bug 2 itself only appears across two truly separate
// `zig build-*` invocations, not within one test binary — that
// reconfirmation is the real-library check described in the module doc
// comment above.

test "computeAbiHash changes when a method's parameter type changes" {
    const Before = struct {
        pub fn foo(a: i32) i32 {
            return a;
        }
    };
    const After = struct {
        pub fn foo(a: i64) i32 {
            return @intCast(a);
        }
    };
    try std.testing.expect(computeAbiHash(Before) != computeAbiHash(After));
}

test "computeAbiHash changes when a method is added" {
    const Before = struct {
        pub fn foo(a: i32) i32 {
            return a;
        }
    };
    const After = struct {
        pub fn foo(a: i32) i32 {
            return a;
        }
        pub fn bar() void {}
    };
    try std.testing.expect(computeAbiHash(Before) != computeAbiHash(After));
}

test "computeAbiHash changes when a method is renamed" {
    const Before = struct {
        pub fn foo(a: i32) i32 {
            return a;
        }
    };
    const After = struct {
        pub fn baz(a: i32) i32 {
            return a;
        }
    };
    try std.testing.expect(computeAbiHash(Before) != computeAbiHash(After));
}

test "computeAbiHash detects a change nested inside a type-valued declaration (a record's field)" {
    // The regression test for bug 1: a top-level decl that IS a type
    // (not a function) has to be recursed INTO, not just named.
    const Before = struct {
        pub const Money = struct { cents: i64 };
    };
    const After = struct {
        pub const Money = struct { cents: i64, currency: u8 };
    };
    try std.testing.expect(computeAbiHash(Before) != computeAbiHash(After));
}

test "computeAbiHash detects a change inside an anonymous inline struct payload (regression test for bug 2)" {
    // Mirrors the real `SyncEvent`'s `expense_added: struct { by:
    // Person, amount: Money }` shape exactly — an inline, unnamed
    // struct type as a union variant's payload.
    const Before = struct {
        pub const Event = union(enum) {
            added: struct { x: i32 },
        };
    };
    const After = struct {
        pub const Event = union(enum) {
            added: struct { x: i32, y: i32 },
        };
    };
    try std.testing.expect(computeAbiHash(Before) != computeAbiHash(After));
}

test "computeAbiHash agrees for two independently-declared but structurally-identical types" {
    // Doesn't reproduce bug 2 exactly (that needs two truly separate
    // `zig build-*` invocations — see the module doc comment), but
    // checks the property that made bug 2 possible in the abstract: two
    // structurally-identical types, each with an anonymous-struct-payload
    // union variant, must hash equal to each other — not just to
    // themselves — even though they're two distinct Zig nominal types.
    const A = struct {
        pub const Event = union(enum) {
            added: struct { by: []const u8, amount: i64 },
        };
    };
    const B = struct {
        pub const Event = union(enum) {
            added: struct { by: []const u8, amount: i64 },
        };
    };
    try std.testing.expectEqual(computeAbiHash(A.Event), computeAbiHash(B.Event));
}

test "isObject classifies a struct with any pub decl as an object, one with only fields as a record" {
    // Tests genabi's own object/record rule directly against
    // `std.builtin.Type.Struct` info — a plain boolean comparison, not a
    // hash comparison, so it isn't affected by the anonymous-type-naming
    // caveat discussed above at all.
    const ObjectLike = struct {
        hidden: i32 = 0,
        pub fn foo(self: @This()) void {
            _ = self;
        }
    };
    const RecordLike = struct {
        cents: i64,
        currency: u8,
    };
    try std.testing.expect(isObject(@typeInfo(ObjectLike).@"struct"));
    try std.testing.expect(!isObject(@typeInfo(RecordLike).@"struct"));
}
