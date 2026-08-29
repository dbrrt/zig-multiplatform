//! Parameter-name extraction for genabi. Zig's `@typeInfo` carries NO
//! parameter names — that is why the manifest historically said `arg1`,
//! `arg2` — so the names come from a lightweight scan of the api module's
//! SOURCE, which build.zig hands genabi as an `@embedFile`-able anonymous
//! import (`target_api_source`, wired right next to `target_api` so the
//! two paths cannot silently diverge). `@embedFile` needs no I/O, so the
//! wasm32-wasi genabi build works identically.
//!
//! Design rules that keep this safe:
//!  - `paramName` indexes by the RAW `@typeInfo` parameter index (the
//!    same `i` main.zig already loops with), so genabi's skip rules
//!    (receiver, Allocator, *EventLoop, ?Guard, Callback) are never
//!    re-implemented here — the scan returns the FULL source parameter
//!    list and main.zig picks from it.
//!  - Every miss returns null and main.zig falls back to the historical
//!    `arg{d}` spelling: a scanner limitation can degrade a name, never
//!    break manifest generation.
//!  - Returned slices point INTO the embedded source (static lifetime) —
//!    no allocation.
//!
//! The scanner is a character-level pass, not a parser: it skips line
//! comments (Zig has no block comments), string/char literals, and
//! multiline-string lines, tracks brace depth, finds the named container
//! (`pub const <Name> = ... { ... }` — the first `{` after the `=` opens
//! the container, which also matches `zmp.exported(struct {`), and within
//! it matches `pub fn <name>(` at container depth 1 only (methods are
//! direct children; a nested type's same-named fn is deeper and ignored).
//! Parameters split at top-level commas by paren/bracket/brace counting,
//! which is what survives types like `*zmp.Future(LedgerError!Receipt)`.

const std = @import("std");

/// The name of `fn_name`'s parameter at RAW source position `raw_index`,
/// inside container `container` — or null on any miss (container or fn
/// not found, index out of range, unparseable segment).
pub fn paramName(source: []const u8, container: []const u8, fn_name: []const u8, raw_index: usize) ?[]const u8 {
    const body = containerBody(source, container) orelse return null;
    const params = fnParams(body, fn_name) orelse return null;
    var it = ParamIter{ .src = params };
    var idx: usize = 0;
    while (it.next()) |segment| : (idx += 1) {
        if (idx == raw_index) return nameOfSegment(segment);
    }
    return null;
}

// ---- noise skipping ---------------------------------------------------

/// If `i` starts a comment/string/char/multiline-string, returns the index
/// just past it; otherwise returns `i` unchanged. Callers loop it before
/// looking at a character, so no match logic ever sees literal contents.
fn skipNoise(src: []const u8, start: usize) usize {
    var i = start;
    while (i < src.len) {
        const c = src[i];
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            while (i < src.len and src[i] != '\n') i += 1;
        } else if (c == '\\' and i + 1 < src.len and src[i + 1] == '\\') {
            // multiline string literal line
            while (i < src.len and src[i] != '\n') i += 1;
        } else if (c == '"' or c == '\'') {
            const quote = c;
            i += 1;
            while (i < src.len) {
                if (src[i] == '\\') {
                    i += 2;
                } else if (src[i] == quote) {
                    i += 1;
                    break;
                } else {
                    i += 1;
                }
            }
        } else {
            return i;
        }
    }
    return i;
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

/// True when `src[i..]` starts with `word` on identifier boundaries.
fn wordAt(src: []const u8, i: usize, word: []const u8) bool {
    if (i + word.len > src.len) return false;
    if (!std.mem.eql(u8, src[i..][0..word.len], word)) return false;
    if (i > 0 and isIdentChar(src[i - 1])) return false;
    if (i + word.len < src.len and isIdentChar(src[i + word.len])) return false;
    return true;
}

// ---- container / fn location -------------------------------------------

/// The body slice (between the outer braces) of `pub const <container> =
/// ... { ... }`. The first `{` after the `=` is taken as the opener — it
/// is the struct's own brace both for `= struct {` and for wrapped forms
/// like `= zmp.exported(struct {`. A `;` before any `{` means the decl
/// has no body (e.g. `pub const version = "1";`) — miss.
fn containerBody(source: []const u8, container: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < source.len) {
        i = skipNoise(source, i);
        if (i >= source.len) break;
        if (wordAt(source, i, "pub")) {
            var j = skipNoise(source, i + 3);
            j = skipSpaces(source, j);
            if (wordAt(source, j, "const")) {
                var k = skipSpaces(source, skipNoise(source, j + 5));
                if (wordAt(source, k, container)) {
                    k += container.len;
                    // find the opening brace (or bail on `;`)
                    while (k < source.len) {
                        k = skipNoise(source, k);
                        if (k >= source.len) return null;
                        if (source[k] == '{') return braceBody(source, k);
                        if (source[k] == ';') break;
                        k += 1;
                    }
                }
            }
        }
        i += 1;
    }
    return null;
}

fn skipSpaces(src: []const u8, start: usize) usize {
    var i = start;
    while (i < src.len and (src[i] == ' ' or src[i] == '\t' or src[i] == '\n' or src[i] == '\r')) i += 1;
    return i;
}

/// The slice between `src[open]=='{'` and its matching close brace.
fn braceBody(src: []const u8, open: usize) ?[]const u8 {
    var depth: usize = 0;
    var i = open;
    while (i < src.len) {
        i = skipNoise(src, i);
        if (i >= src.len) break;
        switch (src[i]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return src[open + 1 .. i];
            },
            else => {},
        }
        i += 1;
    }
    return null;
}

/// The parameter-list slice (between the parens) of `pub fn <fn_name>(`
/// at depth 0 of `body` — i.e. a direct child of the container.
fn fnParams(body: []const u8, fn_name: []const u8) ?[]const u8 {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) {
        i = skipNoise(body, i);
        if (i >= body.len) break;
        switch (body[i]) {
            '{' => depth += 1,
            '}' => depth -|= 1,
            else => {
                if (depth == 0 and wordAt(body, i, "fn")) {
                    var j = skipSpaces(body, i + 2);
                    if (wordAt(body, j, fn_name)) {
                        j = skipSpaces(body, j + fn_name.len);
                        if (j < body.len and body[j] == '(') return parenBody(body, j);
                    }
                }
            },
        }
        i += 1;
    }
    return null;
}

/// The slice between `src[open]=='('` and its matching close paren.
fn parenBody(src: []const u8, open: usize) ?[]const u8 {
    var depth: usize = 0;
    var i = open;
    while (i < src.len) {
        i = skipNoise(src, i);
        if (i >= src.len) break;
        switch (src[i]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return src[open + 1 .. i];
            },
            else => {},
        }
        i += 1;
    }
    return null;
}

// ---- parameter splitting -------------------------------------------------

/// Yields one parameter segment per top-level comma. Nesting of any
/// bracket kind shields inner commas (tuple types, generic calls, anon
/// struct defaults).
const ParamIter = struct {
    src: []const u8,
    i: usize = 0,

    fn next(self: *ParamIter) ?[]const u8 {
        if (self.i >= self.src.len) return null;
        const start = self.i;
        var depth: usize = 0;
        while (self.i < self.src.len) {
            self.i = skipNoise(self.src, self.i);
            if (self.i >= self.src.len) break;
            switch (self.src[self.i]) {
                '(', '[', '{' => depth += 1,
                ')', ']', '}' => depth -|= 1,
                ',' => if (depth == 0) {
                    const seg = self.src[start..self.i];
                    self.i += 1;
                    return seg;
                },
                else => {},
            }
            self.i += 1;
        }
        const seg = std.mem.trim(u8, self.src[start..], " \t\r\n");
        return if (seg.len == 0) null else self.src[start..];
    }
};

/// `<name>: <type>` → `name`; drops `comptime`/`noalias` prefixes,
/// unquotes `@"..."` (the slice inside the quotes — no allocation).
/// Anything that doesn't look like an identifier is a miss.
fn nameOfSegment(segment: []const u8) ?[]const u8 {
    var s = std.mem.trim(u8, segment, " \t\r\n");
    if (std.mem.startsWith(u8, s, "comptime ")) s = std.mem.trimStart(u8, s["comptime ".len..], " \t\r\n");
    if (std.mem.startsWith(u8, s, "noalias ")) s = std.mem.trimStart(u8, s["noalias ".len..], " \t\r\n");
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return null;
    var name = std.mem.trim(u8, s[0..colon], " \t\r\n");
    if (std.mem.startsWith(u8, name, "@\"") and std.mem.endsWith(u8, name, "\"") and name.len > 3) {
        name = name[2 .. name.len - 1];
        if (name.len == 0) return null;
        return name;
    }
    if (name.len == 0) return null;
    if (name[0] >= '0' and name[0] <= '9') return null;
    for (name) |c| {
        if (!isIdentChar(c)) return null;
    }
    return name;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const sample =
    \\const std = @import("std");
    \\// pub fn decoy(fake: u8) — a comment red herring
    \\pub const version = "pub fn stringDecoy(s: u8) {";
    \\pub const Ledger = zmp.exported(struct {
    \\    const Self = @This();
    \\    pub fn init(alloc: std.mem.Allocator, group_name: []const u8) !Self {
    \\        _ = alloc;
    \\    }
    \\    pub fn addExpense(self: *Self, paid_by: Person, amount: Money, split_among: []const Person) LedgerError!void {}
    \\    pub fn settle(self: *Self, loop: *zmp.EventLoop, guard: ?zmp.Guard) *zmp.Future(LedgerError!Receipt) {}
    \\    pub fn weird(self: *Self, comptime @"fn": u8, noalias buf: []u8) void {}
    \\    pub const Nested = struct {
    \\        pub fn addExpense(shadow: u8) void {} // deeper: must not shadow
    \\    };
    \\});
    \\pub const Other = struct {
    \\    pub fn init(alloc: std.mem.Allocator, other_thing: u32) !@This() {}
    \\};
;

test "happy path: full raw-index list including skipped params" {
    try testing.expectEqualStrings("alloc", paramName(sample, "Ledger", "init", 0).?);
    try testing.expectEqualStrings("group_name", paramName(sample, "Ledger", "init", 1).?);
    try testing.expectEqualStrings("self", paramName(sample, "Ledger", "addExpense", 0).?);
    try testing.expectEqualStrings("paid_by", paramName(sample, "Ledger", "addExpense", 1).?);
    try testing.expectEqualStrings("amount", paramName(sample, "Ledger", "addExpense", 2).?);
    try testing.expectEqualStrings("split_among", paramName(sample, "Ledger", "addExpense", 3).?);
}

test "nested generic types don't break the comma split" {
    try testing.expectEqualStrings("loop", paramName(sample, "Ledger", "settle", 1).?);
    try testing.expectEqualStrings("guard", paramName(sample, "Ledger", "settle", 2).?);
}

test "comptime/noalias prefixes and @-quoted names" {
    try testing.expectEqualStrings("fn", paramName(sample, "Ledger", "weird", 1).?);
    try testing.expectEqualStrings("buf", paramName(sample, "Ledger", "weird", 2).?);
}

test "comment and string red herrings are skipped" {
    try testing.expect(paramName(sample, "Ledger", "decoy", 0) == null);
    try testing.expect(paramName(sample, "Ledger", "stringDecoy", 0) == null);
}

test "misses return null: unknown fn, unknown container, index out of range" {
    try testing.expect(paramName(sample, "Ledger", "nope", 0) == null);
    try testing.expect(paramName(sample, "Ghost", "init", 0) == null);
    try testing.expect(paramName(sample, "Ledger", "init", 9) == null);
}

test "containers don't cross-wire and nested fns don't shadow" {
    try testing.expectEqualStrings("other_thing", paramName(sample, "Other", "init", 1).?);
    // Ledger.addExpense at depth 1 wins; Nested's same-named fn is deeper
    try testing.expectEqualStrings("paid_by", paramName(sample, "Ledger", "addExpense", 1).?);
}

test "the real api.zig scans clean" {
    // Pin the scan against the actual source the build embeds, so a
    // formatting change in api.zig that breaks the scanner fails HERE,
    // not as a silent arg{d} regression in the manifest.
    const real = @embedFile("real_api_source");
    try testing.expectEqualStrings("group_name", paramName(real, "Ledger", "init", 1).?);
    try testing.expectEqualStrings("paid_by", paramName(real, "Ledger", "addExpense", 1).?);
    try testing.expectEqualStrings("split_among", paramName(real, "Ledger", "addExpense", 3).?);
    try testing.expectEqualStrings("person", paramName(real, "Ledger", "balanceOf", 1).?);
}
