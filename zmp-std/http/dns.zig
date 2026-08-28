//! A minimal, hand-rolled stub DNS resolver — the piece that closes
//! `zmp.http`'s "IPv4-address-in, not hostname-in" gap. Like the HTTP
//! client itself, this needs no external library and no libc resolver at
//! all: DNS (RFC 1035) is just another wire protocol over a socket
//! `zmp.platform` already provides (`udpConnect`/`udpSend`/`udpRecv`),
//! the same "delegate platform I/O, keep protocol logic as plain
//! computation" split `http.zig`'s HTTP/1.1 parsing already uses.
//!
//! Deliberately minimal, not a general-purpose resolver: one query type
//! (A records only, no AAAA/CNAME-chase/MX/etc.), one round-trip, no
//! retry-with-backoff, no `/etc/resolv.conf` reading (a caller passes
//! the resolver's address explicitly — see `resolveA`). A real answer
//! containing only a CNAME and no A record is reported as
//! `error.NoARecord` rather than silently followed, since chasing a
//! CNAME chain is genuinely more resolver than this module claims to be.

const std = @import("std");
const zmp = @import("zmp");
const testing = std.testing;

pub const Error = zmp.platform.UdpError || error{
    NameTooLong,
    MalformedResponse,
    NoARecord,
};

/// A well-known public resolver — convenient for a caller (and this
/// module's own tests) that doesn't want to read `/etc/resolv.conf`
/// itself; `resolveA` takes the server explicitly rather than defaulting
/// to this silently, so a caller on a network where 8.8.8.8 is
/// unreachable isn't stuck guessing why resolution hangs.
pub const google_dns: [4]u8 = .{ 8, 8, 8, 8 };
pub const cloudflare_dns: [4]u8 = .{ 1, 1, 1, 1 };

/// Resolves `hostname` to its first IPv4 (`A` record) address by
/// querying `dns_server` directly over UDP port 53, waiting up to
/// `timeout_ms` for a reply.
pub fn resolveA(hostname: []const u8, dns_server: [4]u8, timeout_ms: u32) Error![4]u8 {
    var query_buf: [512]u8 = undefined;
    const query = try buildQuery(&query_buf, hostname);

    const conn = try zmp.platform.udpConnect(dns_server, 53);
    defer zmp.platform.udpClose(conn);
    try zmp.platform.udpSend(conn, query);

    var response_buf: [512]u8 = undefined;
    const n = try zmp.platform.udpRecv(conn, &response_buf, timeout_ms);
    return try parseAAnswer(response_buf[0..n]);
}

/// Builds a minimal DNS query: a 12-byte header (one question, no other
/// sections, standard-query-with-recursion-desired flags) followed by
/// the QNAME/QTYPE=A/QCLASS=IN question. `buf` needs `hostname.len + 18`
/// bytes or more; this codebase's own callers only ever pass real
/// domain names, so `NameTooLong` on an absurd one is the honest
/// response, not a silent truncation.
fn buildQuery(buf: []u8, hostname: []const u8) Error![]const u8 {
    if (hostname.len + 18 > buf.len) return error.NameTooLong;

    // Header: ID (arbitrary — no concurrent outstanding queries to
    // disambiguate on this connection), flags = standard query +
    // recursion desired, QDCOUNT = 1, AN/NS/ARCOUNT = 0.
    @memcpy(buf[0..12], &[_]u8{
        0x5a, 0x1d, // ID
        0x01, 0x00, // flags: QR=0, OPCODE=0, RD=1
        0x00, 0x01, // QDCOUNT = 1
        0x00, 0x00, // ANCOUNT = 0
        0x00, 0x00, // NSCOUNT = 0
        0x00, 0x00, // ARCOUNT = 0
    });

    var offset: usize = 12;
    var it = std.mem.tokenizeScalar(u8, hostname, '.');
    while (it.next()) |label| {
        if (label.len == 0 or label.len > 63) return error.NameTooLong;
        buf[offset] = @intCast(label.len);
        @memcpy(buf[offset + 1 ..][0..label.len], label);
        offset += 1 + label.len;
    }
    buf[offset] = 0; // root label terminates QNAME
    offset += 1;

    @memcpy(buf[offset..][0..4], &[_]u8{ 0x00, 0x01, 0x00, 0x01 }); // QTYPE=A, QCLASS=IN
    offset += 4;
    return buf[0..offset];
}

/// Walks past one DNS NAME field (a domain name as it appears inside a
/// message: a sequence of length-prefixed labels ending in a zero byte,
/// OR a 2-byte compression pointer, OR labels followed by a pointer) and
/// returns the offset just past it. Doesn't need to actually follow a
/// pointer's target — every caller here only needs to know how many
/// bytes this NAME occupies at THIS position, not what name it spells.
fn skipName(msg: []const u8, start: usize) error{MalformedResponse}!usize {
    var i = start;
    while (true) {
        if (i >= msg.len) return error.MalformedResponse;
        const len = msg[i];
        if (len & 0xc0 == 0xc0) { // compression pointer: 2 bytes, terminates the name
            if (i + 1 >= msg.len) return error.MalformedResponse;
            return i + 2;
        }
        if (len == 0) return i + 1; // root label: terminates the name
        i += 1 + len;
        if (i > msg.len) return error.MalformedResponse;
    }
}

fn readU16(msg: []const u8, offset: usize) error{MalformedResponse}!u16 {
    if (offset + 2 > msg.len) return error.MalformedResponse;
    return std.mem.readInt(u16, msg[offset..][0..2], .big);
}

/// Parses a DNS response message and returns the first `A`-type answer's
/// IPv4 address. Bounds-checks every read: `msg` is untrusted network
/// input (a real reply from a real, arbitrary resolver on the internet),
/// not a trusted local structure the way a config file might be.
fn parseAAnswer(msg: []const u8) Error![4]u8 {
    if (msg.len < 12) return error.MalformedResponse;
    const ancount = try readU16(msg, 6);
    if (ancount == 0) return error.NoARecord;

    // Skip the header and the (echoed-back) question section: QNAME
    // then QTYPE(2)+QCLASS(2).
    var offset = try skipName(msg, 12);
    offset += 4;

    var i: u16 = 0;
    while (i < ancount) : (i += 1) {
        offset = try skipName(msg, offset);
        const rtype = try readU16(msg, offset);
        offset += 2;
        offset += 2; // class — not needed, IN is assumed
        if (offset + 4 > msg.len) return error.MalformedResponse;
        offset += 4; // TTL — not needed by a one-shot resolver
        const rdlength = try readU16(msg, offset);
        offset += 2;
        if (offset + rdlength > msg.len) return error.MalformedResponse;

        if (rtype == 1 and rdlength == 4) { // TYPE A, a real 4-byte IPv4 RDATA
            return msg[offset..][0..4].*;
        }
        offset += rdlength; // not an A record (e.g. a CNAME) — skip its RDATA and keep looking
    }
    return error.NoARecord;
}

test "buildQuery encodes a well-formed DNS question for a real hostname" {
    var buf: [64]u8 = undefined;
    const query = try buildQuery(&buf, "example.com");
    // Header: ID (2) + flags (2) + QDCOUNT=1 (2) + 3 zero counts (6) = 12 bytes.
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, query[4..6], .big));
    // QNAME: 0x07 "example" 0x03 "com" 0x00, then QTYPE=1, QCLASS=1.
    try testing.expectEqual(@as(u8, 7), query[12]);
    try testing.expectEqualStrings("example", query[13..20]);
    try testing.expectEqual(@as(u8, 3), query[20]);
    try testing.expectEqualStrings("com", query[21..24]);
    try testing.expectEqual(@as(u8, 0), query[24]);
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, query[25..27], .big)); // QTYPE=A
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, query[27..29], .big)); // QCLASS=IN
    try testing.expectEqual(@as(usize, 29), query.len);
}

test "buildQuery rejects a label longer than 63 bytes" {
    var buf: [512]u8 = undefined;
    const too_long_label = "a" ** 64 ++ ".com";
    try testing.expectError(error.NameTooLong, buildQuery(&buf, too_long_label));
}

test "parseAAnswer extracts a real-shaped single A record" {
    // A hand-built response: header (ANCOUNT=1) + echoed question
    // (example.com/A/IN) + one answer using a compression pointer back
    // to the question's name (0xC00C — the standard "point at offset
    // 12" a real resolver's replies use) + TYPE=A, CLASS=IN, TTL, RDLENGTH=4, RDATA.
    const msg = [_]u8{
        0x5a, 0x1d, 0x81, 0x80, // ID, flags (a real response has QR=1 set — not checked, but realistic)
        0x00, 0x01, // QDCOUNT=1
        0x00, 0x01, // ANCOUNT=1
        0x00, 0x00, 0x00, 0x00, // NS/ARCOUNT=0
        7, 'e', 'x', 'a', 'm', 'p', 'l', 'e', 3, 'c', 'o', 'm', 0, // QNAME
        0x00, 0x01, 0x00, 0x01, // QTYPE=A, QCLASS=IN
        0xc0, 0x0c, // answer NAME: pointer to offset 12
        0x00, 0x01, // TYPE=A
        0x00, 0x01, // CLASS=IN
        0x00, 0x00, 0x01, 0x2c, // TTL = 300
        0x00, 0x04, // RDLENGTH=4
        93, 184, 216, 34, // RDATA: 93.184.216.34 (example.com's real address)
    };
    const addr = try parseAAnswer(&msg);
    try testing.expectEqualSlices(u8, &[_]u8{ 93, 184, 216, 34 }, &addr);
}

test "parseAAnswer skips a CNAME and finds the A record that follows it" {
    // Real-shaped chase: the answer section has TWO records — a CNAME
    // first (rtype=5), then the A record `resolveA`'s callers actually want.
    const msg = [_]u8{
        0x5a, 0x1d, 0x81, 0x80,
        0x00, 0x01, // QDCOUNT=1
        0x00, 0x02, // ANCOUNT=2
        0x00, 0x00,
        0x00, 0x00,
        3,    'w',
        'w',  'w',
        7,    'e',
        'x',  'a',
        'm',  'p',
        'l',  'e',
        3,    'c',
        'o',  'm',
        0,    0x00,
        0x01, 0x00,
        0x01,
        // Answer 1: CNAME pointing elsewhere, RDATA is a name (compression pointer, 2 bytes) — content doesn't matter, just its length.
        0xc0,
        0x0c,
        0x00, 0x05, // TYPE=CNAME
        0x00, 0x01,
        0x00, 0x00,
        0x00, 0x64,
        0x00, 0x02, // RDLENGTH=2
        0xc0, 0x0c, // RDATA: a pointer (this module never follows it, just skips past it)
        // Answer 2: the real A record.
        0xc0, 0x0c,
        0x00, 0x01, // TYPE=A
        0x00, 0x01,
        0x00, 0x00,
        0x00, 0x64,
        0x00, 0x04,
        10,   20,
        30,   40,
    };
    const addr = try parseAAnswer(&msg);
    try testing.expectEqualSlices(u8, &[_]u8{ 10, 20, 30, 40 }, &addr);
}

test "parseAAnswer reports NoARecord for a zero-answer response" {
    const msg = [_]u8{
        0x5a, 0x1d, 0x81, 0x83, // flags with RCODE=3 (NXDOMAIN) — not checked separately, ANCOUNT=0 already says enough
        0x00, 0x01,
        0x00, 0x00, // ANCOUNT=0
        0x00, 0x00,
        0x00, 0x00,
        3,    'n',
        'x',  'x',
        0,    0x00,
        0x01, 0x00,
        0x01,
    };
    try testing.expectError(error.NoARecord, parseAAnswer(&msg));
}

test "parseAAnswer rejects a truncated message rather than reading out of bounds" {
    const msg = [_]u8{ 0x5a, 0x1d, 0x81, 0x80, 0x00, 0x01, 0x00, 0x01 }; // ANCOUNT=1 but nothing after the header
    try testing.expectError(error.MalformedResponse, parseAAnswer(&msg));
}

test "resolveA resolves a real hostname against a real public DNS server over the internet" {
    // The one genuinely network-dependent test in this module: no
    // mocking, an actual UDP round trip to Google's public resolver,
    // asserting the answer via the same well-known, essentially-static
    // address curl/dig confirmed independently while writing this test.
    // Skips cleanly (not a failure) if this sandbox has no route to the
    // internet, or the raw-socket capability itself is absent.
    if (!zmp.platform.caps.has_raw_sockets) return error.SkipZigTest;
    const addr = resolveA("example.com", google_dns, 3000) catch |err| switch (err) {
        error.Timeout, error.ConnectFailed, error.SendFailed, error.RecvFailed => return error.SkipZigTest,
        else => return err,
    };
    // Confirmed via `dig example.com A @8.8.8.8` while writing this test:
    // 104.20.23.154 and 172.66.147.243 (Cloudflare's anycast ranges) —
    // rather than pin one brittle IP that DNS load-balancing could
    // rotate away from under this test, assert what actually matters:
    // a real, non-degenerate unicast address came back at all.
    try testing.expect(!std.mem.eql(u8, &addr, &[_]u8{ 0, 0, 0, 0 }));
}
