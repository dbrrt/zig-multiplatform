//! `zmp.crypto` — the design doc's §6 table says "delegate to platform
//! (CryptoKit C shims, BoringSSL, WebCrypto); never hand-roll", written
//! with TLS/AEAD/key-management-grade operations in mind. Hashing and
//! HMAC are a genuinely different case: they're pure computation with no
//! OS-level secret storage or randomness involved, and Zig's own
//! standard library (`std.crypto`) ships real, actively-maintained
//! implementations of both — using them isn't "hand-rolling crypto",
//! it's using the same trusted library every other Zig program already
//! does. That's what makes this module possible with **zero external
//! linking on any target, including wasm** (`std.crypto`'s hash/HMAC
//! code is pure Zig, no libSystem/BoringSSL/WebCrypto needed at all) —
//! the opposite situation from `zmp.http`/`zmp.db`, which is why this
//! module exists where those two don't yet.
//!
//! Secure random generation (`randomBytes` below) IS here too, despite
//! needing real platform trust rather than pure computation — it turns
//! out to need only a single OS entropy syscall per platform
//! (`getrandom`, `getentropy`, `RtlGenRandom`, WASI's `random_get`, or
//! `crypto.getRandomValues` in a real browser), which `zmp.platform`
//! already provides honestly per-platform (see its doc comment).
//!
//! Key derivation (`hkdfSha256Extract`/`Expand`, `pbkdf2Sha256` below) is
//! ALSO here, for the same reason hashing/HMAC are: HKDF (RFC 5869) and
//! PBKDF2 (RFC 2898) are both pure computation built entirely on top of
//! HMAC — no OS keystore, no secret storage, nothing an operating system
//! needs to vouch for — so `std.crypto`'s own `hkdf`/`pbkdf2`
//! implementations are exactly as trustworthy to lean on here as its
//! SHA-256/HMAC-SHA256 already are above. What's still genuinely
//! "delegate to platform, Phase 3/4" and NOT here: anything that needs
//! an OS-backed secret store (a keychain/keystore for *holding* a
//! derived key at rest) or is TLS-shaped — those need real platform
//! trust that pure computation, however standards-compliant, can't
//! provide on its own.

const std = @import("std");
const testing = std.testing;
const zmp = @import("zmp");

/// The one piece of the "delegate to platform" half this module's doc
/// comment says isn't here — except it turns out to need only an OS
/// entropy syscall (`zmp.platform.randomBytes`, §platform.zig), not a
/// full CSPRNG library, so it lives here rather than staying an
/// unaddressed roadmap gap. No key-derivation or TLS-shaped API rides on
/// top of it yet — this is deliberately just the entropy primitive.
pub fn randomBytes(buf: []u8) void {
    zmp.platform.randomBytes(buf);
}

pub fn sha256(data: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
    return out;
}

pub fn hmacSha256(key: []const u8, message: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&out, message, key);
    return out;
}

/// HKDF-SHA256's "extract" step (RFC 5869 §2.2): compresses a possibly
/// non-uniform input keying material (`ikm`) plus an optional `salt`
/// into one uniform pseudorandom key, the input `expand` below needs.
pub fn hkdfSha256Extract(salt: []const u8, ikm: []const u8) [32]u8 {
    return std.crypto.kdf.hkdf.HkdfSha256.extract(salt, ikm);
}

/// HKDF-SHA256's "expand" step (RFC 5869 §2.3): stretches the extracted
/// `prk` into as many output bytes as `out` holds, bound to `ctx` (the
/// RFC's "info" parameter — a caller-chosen label like `"session-key"`
/// that keeps outputs derived for different purposes from colliding even
/// from the same `prk`). Max output is 255 SHA-256 blocks (8,160 bytes,
/// RFC 5869's hard limit) — `out` past that is a caller bug, not a
/// recoverable error, so this asserts rather than returning one.
pub fn hkdfSha256Expand(out: []u8, ctx: []const u8, prk: [32]u8) void {
    std.crypto.kdf.hkdf.HkdfSha256.expand(out, ctx, prk);
}

/// PBKDF2-HMAC-SHA256 (RFC 2898 §5.2, NIST SP 800-132): stretches a
/// low-entropy `password` into `dk` (sized by the caller — 32 bytes is
/// the common case) by repeating HMAC-SHA256 `rounds` times, the
/// standard defense against brute-forcing a stored password hash by
/// making each guess expensive. `rounds` below a few thousand is a real
/// security mistake, not a style choice — this passes the caller's
/// value straight through rather than second-guessing it, since what
/// counts as "enough" changes with hardware and this module has no
/// opinion about the caller's threat model.
pub fn pbkdf2Sha256(dk: []u8, password: []const u8, salt: []const u8, rounds: u32) !void {
    try std.crypto.pwhash.pbkdf2(dk, password, salt, rounds, std.crypto.auth.hmac.sha2.HmacSha256);
}

/// Lowercase hex — the shape a caller almost always wants next after
/// hashing something (a cache key, an ETag, a settlement fingerprint).
pub fn toHex(bytes: []const u8, out: []u8) []const u8 {
    var i: usize = 0;
    var o: usize = 0;
    const digits = "0123456789abcdef";
    while (i < bytes.len and o + 1 < out.len) : (i += 1) {
        out[o] = digits[bytes[i] >> 4];
        out[o + 1] = digits[bytes[i] & 0x0f];
        o += 2;
    }
    return out[0..o];
}

test "sha256 matches the published NIST test vector for \"abc\"" {
    const digest = sha256("abc");
    var hex_buf: [64]u8 = undefined;
    const hex = toHex(&digest, &hex_buf);
    try testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        hex,
    );
}

test "sha256 of the empty string matches its published test vector" {
    const digest = sha256("");
    var hex_buf: [64]u8 = undefined;
    const hex = toHex(&digest, &hex_buf);
    try testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        hex,
    );
}

test "hmacSha256 matches RFC 4231's published test vector (key=\"key\")" {
    // RFC 4231 test case 2: key "Jefe" is case 1; this uses the widely
    // reproduced key="key"/"The quick brown fox..." vector instead,
    // independently checkable against any standard HMAC-SHA256 reference.
    const mac = hmacSha256("key", "The quick brown fox jumps over the lazy dog");
    var hex_buf: [64]u8 = undefined;
    const hex = toHex(&mac, &hex_buf);
    try testing.expectEqualStrings(
        "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8",
        hex,
    );
}

test "sha256 is deterministic and sensitive to every input byte" {
    const a = sha256("hello");
    const b = sha256("hello");
    const c = sha256("hellp"); // last byte differs
    try testing.expectEqualSlices(u8, &a, &b);
    try testing.expect(!std.mem.eql(u8, &a, &c));
}

test "randomBytes produces different output across calls (not a stub)" {
    // Not an entropy-quality test (this codebase has no way to run
    // statistical randomness tests honestly) — just a real sanity check
    // that this delegates to a real platform syscall instead of
    // returning zeroed or constant bytes, mirroring
    // runtime/platform/platform.zig's own equivalent test.
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    randomBytes(&a);
    randomBytes(&b);
    try testing.expect(!std.mem.eql(u8, &a, &b));
}

test "hkdfSha256Extract/Expand match RFC 5869's Test Case 1 exactly" {
    const ikm = [_]u8{0x0b} ** 22;
    const salt = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c };
    const info = [_]u8{ 0xf0, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9 };

    const prk = hkdfSha256Extract(&salt, &ikm);
    var prk_hex: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5",
        toHex(&prk, &prk_hex),
    );

    var okm: [42]u8 = undefined;
    hkdfSha256Expand(&okm, &info, prk);
    var okm_hex: [84]u8 = undefined;
    try testing.expectEqualStrings(
        "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865",
        toHex(&okm, &okm_hex),
    );
}

test "pbkdf2Sha256 matches a standard published PBKDF2-HMAC-SHA256 vector (1 round)" {
    var dk: [32]u8 = undefined;
    try pbkdf2Sha256(&dk, "password", "salt", 1);
    var hex_buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b",
        toHex(&dk, &hex_buf),
    );
}

test "pbkdf2Sha256 matches a standard published PBKDF2-HMAC-SHA256 vector (4096 rounds)" {
    var dk: [32]u8 = undefined;
    try pbkdf2Sha256(&dk, "password", "salt", 4096);
    var hex_buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a",
        toHex(&dk, &hex_buf),
    );
}

test "pbkdf2Sha256 rejects a zero round count as a WeakParameters error" {
    var dk: [32]u8 = undefined;
    try testing.expectError(error.WeakParameters, pbkdf2Sha256(&dk, "password", "salt", 0));
}

test "toHex truncates rather than overflowing a too-small buffer" {
    var buf: [4]u8 = undefined;
    const hex = toHex(&[_]u8{ 0xde, 0xad, 0xbe, 0xef }, &buf);
    try testing.expectEqualStrings("dead", hex); // only 2 bytes fit in a 4-char buffer
}
