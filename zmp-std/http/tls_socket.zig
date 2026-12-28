//! The one piece `zmp.https` needs that `zmp.platform` doesn't already
//! provide: `std.crypto.tls.Client` speaks in terms of `std.Io.Reader`/
//! `std.Io.Writer` (the new buffered-I/O interfaces, vtable-based), not
//! raw fds. `TcpReader`/`TcpWriter` below are the minimal adapter —
//! `stream`/`drain` are the only vtable functions either interface
//! actually requires; everything else (`discard`, `readVec`, `flush`,
//! `sendFile`) has a working default implemented in terms of those two.
//!
//! Deliberately NOT going through `std.Io.File`/`Io.net.Stream` (what
//! `std.http.Client` itself uses for exactly this): those require
//! adopting the new `std.Io` async runtime instance everywhere a socket
//! is touched — a real, larger migration this codebase has stayed off
//! of on purpose (see `HandleTable.Slot.mutex`'s and `zmp_std.store`'s
//! own doc comments for the same "not yet, and here's why" reasoning
//! about that exact migration).
//!
//! `TcpWriter`'s buffer is `&.{}` — unbuffered by design, since `drain`
//! always sends straight to the socket. `TcpReader`'s buffer is NOT
//! empty: `Client.init` asserts `input.buffer.len >= min_buffer_len`
//! (a real constraint on capacity, checked at the call site below) even
//! though this `stream` implementation never actually stores anything
//! in it — it always drains straight into the caller's `Writer`
//! instead, exactly like `TcpWriter`'s `drain` does on the way out.

const std = @import("std");
const zmp = @import("zmp");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const TcpReader = struct {
    conn: zmp.platform.TcpConnection,
    interface: Reader,

    /// `buffer` must be at least `std.crypto.tls.Client.min_buffer_len`
    /// — `Client.init` asserts on `input.buffer.len` directly, even
    /// though this implementation's `stream` never actually stores
    /// anything in it (see the type's own doc comment for why: it
    /// always drains straight into the caller's `Writer` instead).
    /// Capacity is all `Client.init` is asserting; usage is this type's
    /// own choice.
    pub fn init(conn: zmp.platform.TcpConnection, buffer: []u8) TcpReader {
        return .{
            .conn = conn,
            .interface = .{
                .vtable = &.{ .stream = stream, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    /// `fill`/`peek` — what `Client.init`'s own record-boundary parsing
    /// actually calls under the hood — go through `readVec`, not
    /// `stream`, whenever the caller-provided scratch slice is empty
    /// (`Reader.fillUnbuffered`'s own shape). Providing this directly,
    /// matching `Reader.defaultReadVec`'s exact two-branch contract but
    /// doing the real `tcpRecv` ourselves instead of routing through an
    /// intermediate `Writer`, is what actually closes a real bug found
    /// running this against a real server: the default-`readVec`-via-
    /// `stream` path left `Reader.end` several bytes short of what was
    /// genuinely received, so the parser kept believing legitimate,
    /// already-arrived handshake bytes hadn't shown up yet — and
    /// blocked forever waiting for more that were never coming, since
    /// the server was, correctly, waiting for OUR next flight first.
    /// `n == 0` really is EOF: every caller of this file uses a
    /// blocking connection, so `tcpRecv` returning `0` can only mean
    /// the peer closed its end.
    fn readVec(r: *Reader, data: [][]u8) Reader.Error!usize {
        const self: *TcpReader = @alignCast(@fieldParentPtr("interface", r));
        const first = data[0];
        std.debug.print("[readVec] first.len={d} r.end={d} r.buffer.len={d}\n", .{first.len, r.end, r.buffer.len});
        if (first.len >= r.buffer.len - r.end) {
            const n = zmp.platform.tcpRecv(self.conn, first) catch return error.ReadFailed;
            std.debug.print("[readVec] branch A got {d}\n", .{n});
            if (n == 0) return error.EndOfStream;
            return n;
        }
        const dest = r.buffer[r.end..];
        const n = zmp.platform.tcpRecv(self.conn, dest) catch return error.ReadFailed;
        std.debug.print("[readVec] branch B got {d}, new r.end will be {d}\n", .{n, r.end + n});
        if (n == 0) return error.EndOfStream;
        r.end += n;
        return 0;
    }

    /// The mandatory `Reader.VTable` function — kept for any caller
    /// that bypasses `readVec` and streams straight through (`stream`
    /// is required; `readVec` above is what `Client.init` actually
    /// exercises in practice). Same shape as `readVec`'s first branch,
    /// just routed through the caller-supplied `Writer` instead of a
    /// raw destination slice.
    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *TcpReader = @alignCast(@fieldParentPtr("interface", r));
        var buf: [4096]u8 = undefined;
        const want = limit.minInt(buf.len);
        const n = zmp.platform.tcpRecv(self.conn, buf[0..want]) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        w.writeAll(buf[0..n]) catch return error.WriteFailed;
        return n;
    }
};

pub const TcpWriter = struct {
    conn: zmp.platform.TcpConnection,
    interface: Writer,

    /// `buffer` must be at least `std.crypto.tls.Client.min_buffer_len`
    /// too — not asserted inside `Client.init` the way the reader's is,
    /// but `Client`'s own `flush()` calls `output.writableSliceGreedy`
    /// to stage ciphertext directly into `Writer.buffer` before ever
    /// calling `drain`, and that path asserts real capacity. Found for
    /// real, not by inspection: an earlier version passed `&.{}` here
    /// (reasoning "drain always sends straight to the socket, so there's
    /// nothing to buffer") and hit exactly that assert the first time a
    /// real handshake reached its own `flush()` call.
    pub fn init(conn: zmp.platform.TcpConnection, buffer: []u8) TcpWriter {
        return .{
            .conn = conn,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    /// The only required `Writer.VTable` function. Per the VTable's own
    /// contract: `w.buffer[0..w.end]` — whatever `Client` staged
    /// directly into the buffer via `writableSliceGreedy` rather than
    /// going through `drain` — is sent FIRST, before any slice of
    /// `data`; the last element of `data` is then sent `splat` times.
    /// `tcpSend` on a still-blocking connection (every caller here)
    /// always sends the full slice per its own doc comment, so one call
    /// per slice/buffer-flush suffices — no partial-write loop needed
    /// at this layer. The return value excludes the buffered bytes, per
    /// the same contract (mirrors `std.Io.Writer.Discarding.drain`'s
    /// own `d.count += w.end + written; w.end = 0; return written;`
    /// shape, just sending for real instead of discarding).
    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *TcpWriter = @alignCast(@fieldParentPtr("interface", w));
        if (w.end > 0) {
            _ = zmp.platform.tcpSend(self.conn, w.buffer[0..w.end]) catch return error.WriteFailed;
            w.end = 0;
        }
        var sent: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            _ = zmp.platform.tcpSend(self.conn, slice) catch return error.WriteFailed;
            sent += slice.len;
        }
        const last = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) {
            _ = zmp.platform.tcpSend(self.conn, last) catch return error.WriteFailed;
            sent += last.len;
        }
        return sent;
    }
};
