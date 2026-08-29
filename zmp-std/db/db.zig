//! zmp.db (§6): embedded SQL over the vendored SQLite amalgamation
//! (vendor/sqlite/, version + provenance in its README) — the module the
//! design doc always scoped as "needs a real external library", now
//! linking one for the first time anywhere in this codebase.
//!
//! Availability is a platform capability, not a target switch (the
//! zmp-std house rule): `zmp.platform.caps.has_db` is true exactly where
//! build.zig's `attachSqlite` links sqlite3.c (linux/android/apple), and
//! every public function here opens with a COMPTIME gate on it. Comptime
//! rather than runtime on purpose: the gate is what keeps the hand-
//! declared `sqlite3_*` externs below unreferenced on non-db targets —
//! a runtime `if` would still emit the extern references, and a static
//! matrix row for wasm or windows would carry undefined symbols its
//! archiver never checks.
//!
//! The externs are hand-declared (~15 of the C API's hundreds), not
//! @cImport-ed: the repo compiles no C headers anywhere (compoze_abi.h,
//! the JNI glue — all hand-declared surfaces), and fifteen prototypes
//! against SQLite's famously stable ABI are cheaper to audit than a
//! header translation is to trust. vendor/sqlite/sqlite3.h is committed
//! for reference; nothing compiles against it.
//!
//! v0 scope, deliberately small: open/exec/prepare/step with int64 and
//! text columns — enough for the honest claim "a real SQL database opens,
//! persists, and round-trips through this API", verified by the tests at
//! the bottom against the real library (the first test literally checks
//! `sqlite3_libversion()`). Blob columns, f64, and a typed row-mapping
//! layer are stated residuals, not hidden ones.

const std = @import("std");
const zmp = @import("zmp");

pub const Error = error{
    /// The database file could not be opened/created.
    CantOpen,
    /// SQLITE_BUSY / SQLITE_LOCKED — another connection holds the lock.
    Busy,
    /// SQLITE_READONLY.
    ReadOnly,
    /// SQLITE_CORRUPT / SQLITE_NOTADB.
    Corrupt,
    /// SQLITE_FULL.
    Full,
    /// SQLITE_MISUSE — an API-contract violation (e.g. step after done).
    Misuse,
    /// SQLITE_CONSTRAINT — UNIQUE/NOT NULL/CHECK/FK violation.
    ConstraintViolation,
    /// SQLITE_ERROR and anything else prepare/exec-shaped (bad SQL, no
    /// such table…) — read `Db.lastErrorMessage` for the human text.
    SqlError,
    NotImplementedOnThisPlatform,
    OutOfMemory,
};

/// One open database connection. `:memory:` or a filesystem path.
pub const Db = struct {
    handle: *anyopaque, // sqlite3*

    pub fn open(path: [:0]const u8) Error!Db {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        var raw: ?*anyopaque = null;
        // CREATE|READWRITE — the store-like default; a read-only mode is
        // part of the stated v0 residual, not silently absent.
        const rc = sqlite3_open_v2(path.ptr, &raw, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, null);
        if (rc != SQLITE_OK) {
            // Per the C docs a handle is usually returned even on error
            // and must still be closed.
            if (raw) |h| _ = sqlite3_close_v2(h);
            return mapRc(rc);
        }
        return .{ .handle = raw.? };
    }

    pub fn close(self: Db) void {
        if (comptime !zmp.platform.caps.has_db) return;
        _ = sqlite3_close_v2(self.handle);
    }

    /// One-shot SQL with no result rows (DDL, INSERT, …). Open-coded via
    /// prepare/step rather than sqlite3_exec, which would drag a C
    /// callback into an API that doesn't need one.
    pub fn exec(self: Db, sql: [:0]const u8) Error!void {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        const stmt = try self.prepare(sql);
        defer stmt.finalize();
        while (try stmt.step()) {}
    }

    pub fn prepare(self: Db, sql: [:0]const u8) Error!Statement {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        var raw: ?*anyopaque = null;
        const rc = sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len + 1), &raw, null);
        if (rc != SQLITE_OK) return mapRc(rc);
        return .{ .handle = raw.? };
    }

    /// Human text for the last failed call on this connection — borrowed,
    /// valid until the next sqlite call (sqlite's own contract).
    pub fn lastErrorMessage(self: Db) []const u8 {
        if (comptime !zmp.platform.caps.has_db) return "";
        return std.mem.span(sqlite3_errmsg(self.handle));
    }
};

/// One prepared statement. Bind indexes are 1-BASED and column indexes
/// 0-BASED — sqlite's own conventions, kept rather than papered over so
/// its documentation stays directly usable.
pub const Statement = struct {
    handle: *anyopaque, // sqlite3_stmt*

    pub fn bindInt64(self: Statement, index: u31, value: i64) Error!void {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        const rc = sqlite3_bind_int64(self.handle, index, value);
        if (rc != SQLITE_OK) return mapRc(rc);
    }

    /// Copies (SQLITE_TRANSIENT): the slice only needs to live for this
    /// call — the same borrow discipline as every other zmp boundary.
    pub fn bindText(self: Statement, index: u31, value: []const u8) Error!void {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        const rc = sqlite3_bind_text(self.handle, index, value.ptr, @intCast(value.len), SQLITE_TRANSIENT);
        if (rc != SQLITE_OK) return mapRc(rc);
    }

    pub fn bindNull(self: Statement, index: u31) Error!void {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        const rc = sqlite3_bind_null(self.handle, index);
        if (rc != SQLITE_OK) return mapRc(rc);
    }

    /// true = a row is available (read its columns), false = done.
    pub fn step(self: Statement) Error!bool {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        const rc = sqlite3_step(self.handle);
        return switch (rc) {
            SQLITE_ROW => true,
            SQLITE_DONE => false,
            else => mapRc(rc),
        };
    }

    pub fn columnInt64(self: Statement, col: u31) i64 {
        if (comptime !zmp.platform.caps.has_db) return 0;
        return sqlite3_column_int64(self.handle, col);
    }

    /// Borrowed — valid until the next step/reset/finalize (sqlite's own
    /// contract); copy what you keep. NULL columns read as "".
    pub fn columnText(self: Statement, col: u31) []const u8 {
        if (comptime !zmp.platform.caps.has_db) return "";
        const ptr = sqlite3_column_text(self.handle, col) orelse return "";
        const len: usize = @intCast(sqlite3_column_bytes(self.handle, col));
        return ptr[0..len];
    }

    /// Re-run the statement (bindings are retained until overwritten).
    pub fn reset(self: Statement) Error!void {
        if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
        const rc = sqlite3_reset(self.handle);
        if (rc != SQLITE_OK) return mapRc(rc);
    }

    pub fn finalize(self: Statement) void {
        if (comptime !zmp.platform.caps.has_db) return;
        _ = sqlite3_finalize(self.handle);
    }
};

/// The linked library's own version string ("3.50.4") — exists so a test
/// can prove the REAL amalgamation is linked, not a stub.
pub fn libVersion() Error![]const u8 {
    if (comptime !zmp.platform.caps.has_db) return error.NotImplementedOnThisPlatform;
    return std.mem.span(sqlite3_libversion());
}

// ---- result-code mapping ----------------------------------------------------

const SQLITE_OK = 0;
const SQLITE_ERROR = 1;
const SQLITE_BUSY = 5;
const SQLITE_LOCKED = 6;
const SQLITE_NOMEM = 7;
const SQLITE_READONLY = 8;
const SQLITE_CORRUPT = 11;
const SQLITE_FULL = 13;
const SQLITE_CANTOPEN = 14;
const SQLITE_CONSTRAINT = 19;
const SQLITE_MISUSE = 21;
const SQLITE_NOTADB = 26;
const SQLITE_ROW = 100;
const SQLITE_DONE = 101;

/// Extended result codes carry the primary code in the low 8 bits.
fn mapRc(rc: c_int) Error {
    return switch (rc & 0xff) {
        SQLITE_NOMEM => error.OutOfMemory,
        SQLITE_CANTOPEN => error.CantOpen,
        SQLITE_BUSY, SQLITE_LOCKED => error.Busy,
        SQLITE_READONLY => error.ReadOnly,
        SQLITE_CORRUPT, SQLITE_NOTADB => error.Corrupt,
        SQLITE_FULL => error.Full,
        SQLITE_MISUSE => error.Misuse,
        SQLITE_CONSTRAINT => error.ConstraintViolation,
        else => error.SqlError,
    };
}

// ---- the hand-declared extern surface ---------------------------------------
// Prototypes transcribed from vendor/sqlite/sqlite3.h (which nothing
// compiles against — see the module doc for why hand-declared beats
// @cImport here). sqlite3 / sqlite3_stmt are opaque; the destructor
// argument of bind_text is the SQLITE_TRANSIENT sentinel below.

const SQLITE_OPEN_READWRITE: c_int = 0x02;
const SQLITE_OPEN_CREATE: c_int = 0x04;

/// The "copy this buffer" destructor sentinel: ((void(*)(void*))-1).
const SQLITE_TRANSIENT: ?*const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(std.math.maxInt(usize));

extern fn sqlite3_open_v2(filename: [*:0]const u8, out_db: *?*anyopaque, flags: c_int, vfs: ?[*:0]const u8) c_int;
extern fn sqlite3_close_v2(db: *anyopaque) c_int;
extern fn sqlite3_prepare_v2(db: *anyopaque, sql: [*]const u8, n_bytes: c_int, out_stmt: *?*anyopaque, tail: ?*[*]const u8) c_int;
extern fn sqlite3_step(stmt: *anyopaque) c_int;
extern fn sqlite3_reset(stmt: *anyopaque) c_int;
extern fn sqlite3_finalize(stmt: *anyopaque) c_int;
extern fn sqlite3_bind_int64(stmt: *anyopaque, index: c_int, value: i64) c_int;
extern fn sqlite3_bind_text(stmt: *anyopaque, index: c_int, value: [*]const u8, n_bytes: c_int, destructor: ?*const fn (?*anyopaque) callconv(.c) void) c_int;
extern fn sqlite3_bind_null(stmt: *anyopaque, index: c_int) c_int;
extern fn sqlite3_column_int64(stmt: *anyopaque, col: c_int) i64;
extern fn sqlite3_column_text(stmt: *anyopaque, col: c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(stmt: *anyopaque, col: c_int) c_int;
extern fn sqlite3_errmsg(db: *anyopaque) [*:0]const u8;
extern fn sqlite3_libversion() [*:0]const u8;

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

test "the REAL amalgamation is linked, not a stub" {
    if (comptime !zmp.platform.caps.has_db) return error.SkipZigTest;
    const v = try libVersion();
    try testing.expect(std.mem.startsWith(u8, v, "3."));
}

test ":memory: round-trip: create, bound insert, typed query-back" {
    if (comptime !zmp.platform.caps.has_db) return error.SkipZigTest;
    const db = try Db.open(":memory:");
    defer db.close();

    try db.exec("CREATE TABLE people (id TEXT NOT NULL UNIQUE, cents INTEGER NOT NULL)");

    const insert = try db.prepare("INSERT INTO people (id, cents) VALUES (?1, ?2)");
    defer insert.finalize();
    try insert.bindText(1, "alice");
    try insert.bindInt64(2, 12345);
    try testing.expect(!try insert.step()); // INSERT yields no rows

    const query = try db.prepare("SELECT id, cents FROM people WHERE id = ?1");
    defer query.finalize();
    try query.bindText(1, "alice");
    try testing.expect(try query.step());
    try testing.expectEqualStrings("alice", query.columnText(0));
    try testing.expectEqual(@as(i64, 12345), query.columnInt64(1));
    try testing.expect(!try query.step()); // exactly one row
}

test "file-backed persistence across two separate Db instances" {
    if (comptime !zmp.platform.caps.has_db) return error.SkipZigTest;
    const path = "/tmp/zmp_db_test_roundtrip.sqlite";
    defer zmp.platform.deleteFile(path) catch {};

    {
        const db = try Db.open(path);
        defer db.close();
        try db.exec("CREATE TABLE kv (k TEXT, v INTEGER)");
        try db.exec("INSERT INTO kv VALUES ('answer', 42)");
    }
    // A genuinely separate connection — this proves durable persistence,
    // not that one connection's page cache survived (the store.zig
    // two-instance discipline).
    {
        const db = try Db.open(path);
        defer db.close();
        const q = try db.prepare("SELECT v FROM kv WHERE k = 'answer'");
        defer q.finalize();
        try testing.expect(try q.step());
        try testing.expectEqual(@as(i64, 42), q.columnInt64(0));
    }
}

test "bad SQL maps to SqlError and lastErrorMessage carries the human text" {
    if (comptime !zmp.platform.caps.has_db) return error.SkipZigTest;
    const db = try Db.open(":memory:");
    defer db.close();
    try testing.expectError(error.SqlError, db.exec("NOT ACTUALLY SQL"));
    try testing.expect(db.lastErrorMessage().len > 0);
}

test "a UNIQUE violation maps to ConstraintViolation" {
    if (comptime !zmp.platform.caps.has_db) return error.SkipZigTest;
    const db = try Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE u (id TEXT UNIQUE)");
    try db.exec("INSERT INTO u VALUES ('x')");
    try testing.expectError(error.ConstraintViolation, db.exec("INSERT INTO u VALUES ('x')"));
}

test "an unopenable path maps to CantOpen" {
    if (comptime !zmp.platform.caps.has_db) return error.SkipZigTest;
    try testing.expectError(error.CantOpen, Db.open("/definitely/not/a/writable/dir/x.sqlite"));
}

test "reset re-runs a statement with retained-then-overwritten bindings" {
    if (comptime !zmp.platform.caps.has_db) return error.SkipZigTest;
    const db = try Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE n (v INTEGER)");
    const insert = try db.prepare("INSERT INTO n VALUES (?1)");
    defer insert.finalize();
    var i: i64 = 1;
    while (i <= 3) : (i += 1) {
        try insert.bindInt64(1, i);
        _ = try insert.step();
        try insert.reset();
    }
    const q = try db.prepare("SELECT COUNT(*), SUM(v) FROM n");
    defer q.finalize();
    try testing.expect(try q.step());
    try testing.expectEqual(@as(i64, 3), q.columnInt64(0));
    try testing.expectEqual(@as(i64, 6), q.columnInt64(1));
}
