//! TCP: connections, the send window and retransmission, listeners.
//! Part of the network service (`../net.zig`).

const shared = @import("shared");
const usys = @import("../usys.zig");
const addr = @import("addr.zig");
const dhcp = @import("dhcp.zig");
const ip = @import("ip.zig");
const serve = @import("serve.zig");
const util = @import("util.zig");

const F_FIN: u8 = 1;
pub const F_SYN: u8 = 2;
const F_RST: u8 = 4;
const F_PSH: u8 = 8;
pub const F_ACK: u8 = 16;

/// 16 sockets of 96 KB: a fabric node holds a handful of links and a
/// few sessions; a script, a few sockets.
pub const max_socks = 16;
const backlog_len = 8;
/// Receive buffer: also the window we advertise (free space in it) —
/// two full exchanges of the fabric's bulk transport.
pub const rx_cap = 65536;
/// Out-of-order ranges a socket keeps (a burst past one hole is one
/// range; more holes than this and the rest is dropped as before).
pub const max_ooo = 8;
const OooRange = struct { off: u32 = 0, len: u32 = 0 };
/// Send buffer: unacknowledged and not-yet-sent bytes, in order; one
/// whole tcp_send (net_max_send) fits when it is empty.
pub const snd_cap = 32768;
/// The largest segment we send or accept (1500 MTU minus v6 + TCP
/// headers, and what we announce in the SYN's MSS option).
const mss_max = 1440;
const mss_default = 536;
pub const seg_max = 20 + mss_max;
const max_rexmits = 8;
/// How long a closed connection waits for the peer's FIN (so it is
/// acknowledged, not retransmitted at us forever): two seconds.
fn lingerMax() u64 {
    return usys.cycleHz() * 2;
}

pub const Sock = struct {
    used: bool = false,
    /// The stack keeps a socket after its client closed it (FIN sent)
    /// until the FIN is acknowledged or retransmission gives up; the
    /// client's number is gone the moment it closed.
    lingering: bool = false,
    badge: u64 = 0,
    state: shared.TcpState = .closed,
    lport: u16 = 0,
    /// Our address for this connection (the interface's, or the one the
    /// peer reached); zero until known.
    laddr: addr.Addr = @splat(0),
    raddr: addr.Addr = @splat(0),
    rport: u16 = 0,
    /// Send side. Bytes [snd_una, snd_end) live in snd_buf (a ring at
    /// snd_head); [snd_una, snd_nxt) are in flight, [snd_nxt, snd_end)
    /// wait for the window.
    snd_head: usize = 0,
    snd_una: u32 = 0,
    snd_nxt: u32 = 0,
    snd_end: u32 = 0,
    /// The peer's advertised window (no scaling), and its MSS. Zero
    /// defaults keep the table in .bss (sockAlloc sets them).
    snd_wnd: u32 = 0,
    mss: u32 = 0,
    /// Control segments in flight: the SYN (syn_sent, syn_rcvd) and the
    /// FIN, which take one sequence number each.
    fin_sent: bool = false,
    fin_seq: u32 = 0,
    /// The oldest unacknowledged thing was (re)sent at `sent_at`;
    /// `rexmits` retries so far, `rto` the current timeout.
    sent_at: u64 = 0,
    rexmits: u32 = 0,
    rto: u64 = 0,
    in_output: bool = false,
    /// Where a slow connection's time went, summed for the close line:
    /// segments taken in order, dropped for lack of room, dropped as
    /// out of order (this stack buffers none), retransmissions sent.
    st_in: u32 = 0,
    st_noroom: u32 = 0,
    st_ooo: u32 = 0,
    st_rexmit: u32 = 0,
    st_bytes: u64 = 0,
    /// When the client closed: a lingering socket is kept until its FIN
    /// is acknowledged and the peer has closed too, or this long.
    closed_at: u64 = 0,
    /// Receive side: in-order bytes the client has not taken yet, and
    /// segments that arrived past a hole, kept at their place in the
    /// window (`ooo`: offset from the first byte in the buffer, length)
    /// so one lost segment costs one retransmission, not the burst.
    rcv_nxt: u32 = 0,
    rx_len: usize = 0,
    ooo: [max_ooo]OooRange = @splat(.{}),
    n_ooo: u8 = 0,
    /// Listener backlog: accepted-but-not-yet-taken connections, FIFO.
    /// One slot was a bug: a second SYN overwrote the first, orphaning an
    /// established socket whose data nobody would ever read.
    backlog: [backlog_len]u8 = @splat(0),
    backlog_n: u8 = 0,
    peer_closed: bool = false,
    /// Doorbell: a client's notification, rung on every change.
    bell: u64 = 0,

    fn inFlight(s: *const Sock) u32 {
        return s.snd_nxt -% s.snd_una;
    }

    pub fn queued(s: *const Sock) u32 {
        return s.snd_end -% s.snd_una;
    }

    fn unsent(s: *const Sock) u32 {
        return s.snd_end -% s.snd_nxt;
    }

    /// Anything the peer has yet to acknowledge, control included.
    fn unacked(s: *const Sock) bool {
        return s.state == .syn_sent or s.state == .syn_rcvd or s.inFlight() != 0 or (s.fin_sent and s.snd_una != s.fin_seq +% 1);
    }
};

pub fn ring(s: *Sock) void {
    if (s.bell != 0) _ = usys.notifySignal(s.bell, 1);
}

pub var socks: [max_socks]Sock = @splat(.{});
/// The buffers live beside the table, not in it: a Sock stays a few
/// hundred bytes, so resetting one is not a 96 KB copy through the
/// stack (which is exactly what a struct literal of a big record is).
var snd_bufs: [max_socks][snd_cap]u8 = undefined;
var rx_bufs: [max_socks][rx_cap]u8 = undefined;

pub fn sockIdx(s: *const Sock) usize {
    return (@intFromPtr(s) - @intFromPtr(&socks[0])) / @sizeOf(Sock);
}

pub fn sndBuf(s: *const Sock) *[snd_cap]u8 {
    return &snd_bufs[sockIdx(s)];
}

pub fn rxBuf(s: *const Sock) *[rx_cap]u8 {
    return &rx_bufs[sockIdx(s)];
}
pub var next_eph: u16 = 40000;

pub fn sockAlloc() ?usize {
    for (&socks, 0..) |*s, i| {
        if (!s.used) {
            s.* = .{ .used = true, .snd_wnd = mss_default, .mss = mss_default };
            return i;
        }
    }
    return null;
}

/// Sequence-number order, modulo 2^32.
fn seqLt(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}

fn seqLe(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) <= 0;
}

fn rtoInitial() u64 {
    return usys.cycleHz() / 5; // 200 ms
}

fn armTimer(s: *Sock) void {
    s.sent_at = usys.cycles();
    if (s.rto == 0) s.rto = rtoInitial();
}

/// Build one TCP segment for either family; loopback feeds the stack.
/// `opts` are TCP options (the SYN's MSS), already padded to 4 bytes.
pub fn tcpEmit(s: *Sock, seq: u32, flags: u8, opts: []const u8, payload: []const u8) void {
    _ = tryTcpEmit(s, seq, flags, opts, payload);
}

fn tryTcpEmit(s: *Sock, seq: u32, flags: u8, opts: []const u8, payload: []const u8) bool {
    var t: [seg_max + 4]u8 = undefined;
    const doff = 20 + opts.len;
    const tcp_len = doff + payload.len;
    util.pbe16(t[0..2], s.lport);
    util.pbe16(t[2..4], s.rport);
    util.pbe32(t[4..8], seq);
    util.pbe32(t[8..12], if (flags & F_ACK != 0) s.rcv_nxt else 0);
    t[12] = @intCast((doff / 4) << 4);
    t[13] = flags;
    // The window field is 16 bits (no scaling): a 64 KB buffer advertises
    // at most 65535 — the checked cast that first caught this panicked the
    // whole service, silently.
    util.pbe16(t[14..16], @intCast(@min(rx_cap - s.rx_len, 65535)));
    t[16] = 0;
    t[17] = 0;
    util.pbe16(t[18..20], 0);
    @memcpy(t[20..doff], opts);
    @memcpy(t[doff .. doff + payload.len], payload);

    const v4 = addr.isV4Mapped(s.raddr);
    const local = dhcp.isLocalAddr(s.raddr);
    // A connection keeps the address it was made with (its interface's,
    // or the one the peer reached); loopback speaks as the peer.
    const src_addr: addr.Addr = if (local) s.raddr else if (!addr.isZero(s.laddr)) s.laddr else blk: {
        const r = dhcp.route(s.raddr) orelse return false;
        break :blk if (v4) addr.v4Addr(r.f.ip4) else r.f.ip6;
    };

    // Checksum: v4 and v6 pseudo-headers differ only in shape.
    var sum: u32 = 0;
    if (v4) {
        var ph: [12]u8 = undefined;
        util.pbe32(ph[0..4], addr.v4Of(src_addr));
        util.pbe32(ph[4..8], addr.v4Of(s.raddr));
        ph[8] = 0;
        ph[9] = 6;
        util.pbe16(ph[10..12], @intCast(tcp_len));
        sum = util.partial(&ph, 0);
    } else {
        sum = util.partial(&src_addr, 0);
        sum = util.partial(&s.raddr, sum);
        var lenw: [4]u8 = undefined;
        util.pbe32(&lenw, @intCast(tcp_len));
        sum = util.partial(&lenw, sum);
        sum += 6;
    }
    const tsum = util.fold(util.partial(t[0..tcp_len], sum));
    t[16] = @truncate(tsum >> 8);
    t[17] = @truncate(tsum);

    if (local) {
        tcpInput(src_addr, s.raddr, t[0..tcp_len]);
        return true;
    }
    return if (v4) ip.tryIpSend4(addr.v4Of(src_addr), addr.v4Of(s.raddr), 6, t[0..tcp_len]) else ip.tryIpSend6(src_addr, s.raddr, 6, 64, t[0..tcp_len], false);
}

/// The MSS option we announce.
fn mssOption() [4]u8 {
    return .{ 2, 4, mss_max >> 8, mss_max & 0xff };
}

/// Send the SYN (or SYN+ACK): tracked by state, retransmitted by the
/// scan. ALL bookkeeping before emitting: on loopback, tcpEmit
/// synchronously runs the peer's processing — including the reply
/// that moves this socket along — so anything written after emit would
/// clobber a completed exchange.
pub fn sendSyn(s: *Sock, flags: u8) void {
    const seq = s.snd_nxt;
    s.snd_una = seq;
    s.snd_nxt = seq +% 1;
    s.snd_end = s.snd_nxt;
    s.rexmits = 0;
    s.rto = 0;
    armTimer(s);
    tcpEmit(s, seq, flags, &mssOption(), "");
}

/// Send the FIN once everything queued has gone out.
pub fn sendFin(s: *Sock) void {
    if (s.fin_sent or s.unsent() != 0) return;
    s.fin_sent = true;
    s.fin_seq = s.snd_nxt;
    s.snd_nxt +%= 1;
    s.snd_end = s.snd_nxt;
    if (s.inFlight() == 1) {
        s.rexmits = 0;
        s.rto = 0;
        armTimer(s);
    }
    tcpEmit(s, s.fin_seq, F_FIN | F_ACK, "", "");
}

/// A slice of the send ring starting at sequence `seq`, at most `len`
/// bytes, copied out (the ring may wrap).
fn sndSlice(s: *Sock, seq: u32, len: usize, out: []u8) []const u8 {
    const off: usize = @intCast(seq -% s.snd_una);
    const n = @min(len, out.len);
    for (0..n) |i| out[i] = sndBuf(s)[(s.snd_head + off + i) % snd_cap];
    return out[0..n];
}

/// Send what the window allows: segments of at most `mss` while the
/// peer's window has room. Reentrant-safe: on loopback an emit runs
/// the peer, whose ACK can call back in here; the inner call returns
/// and the outer loop re-reads the state it changed.
pub fn output(s: *Sock) void {
    if (s.in_output) return;
    if (s.state != .established and s.state != .close_wait) return;
    s.in_output = true;
    defer s.in_output = false;
    var scratch: [mss_max]u8 = undefined;
    while (true) {
        const pending = s.unsent();
        if (pending == 0) break;
        if (s.fin_sent and s.snd_nxt == s.fin_seq) break; // only the FIN is left
        const window = @max(s.snd_wnd, 1);
        const flight = s.inFlight();
        if (flight >= window) break;
        var len: u32 = @min(pending, window - flight);
        len = @min(len, s.mss);
        if (s.fin_sent) len = @min(len, s.fin_seq -% s.snd_nxt);
        if (len == 0) break;
        const seq = s.snd_nxt;
        const data = sndSlice(s, seq, len, &scratch);
        s.snd_nxt +%= len;
        if (flight == 0) {
            s.rexmits = 0;
            s.rto = 0;
            armTimer(s);
        }
        if (!tryTcpEmit(s, seq, F_PSH | F_ACK, "", data)) {
            // Advance before emit for synchronous loopback ACKs, but a
            // packet refused by the NIC/route has never been in flight.
            s.snd_nxt = seq;
            break;
        }
    }
    // close() can arrive while descriptors or the peer's window are full.
    // Keep the queued tail ahead of FIN, including on later tick retries.
    if (s.lingering and s.unsent() == 0) sendFin(s);
}

/// Retransmit the oldest unacknowledged thing on every socket whose
/// timer expired, doubling the timeout each time; give up after
/// max_rexmits and close (the doorbell rings).
pub fn retransmitScan() void {
    const now = usys.cycles();
    for (&socks) |*s| {
        if (!s.used) continue;
        if (s.lingering and now - s.closed_at > lingerMax()) {
            s.* = .{};
            continue;
        }
        if (!s.unacked()) continue;
        if (now - s.sent_at < s.rto) continue;
        if (s.rexmits >= max_rexmits) {
            sockDead(s);
            continue;
        }
        s.rexmits += 1;
        s.st_rexmit += 1;
        if (s.st_rexmit <= 2) util.logf("netsvc: sock {d} retransmit {d} in {s} after {d} ms", .{ sockIdx(s), s.st_rexmit, @tagName(s.state), s.rto * 1000 / usys.cycleHz() });
        s.rto = @min(s.rto * 2, rtoInitial() * 16);
        s.sent_at = now;
        switch (s.state) {
            .syn_sent => tcpEmit(s, s.snd_una, F_SYN, &mssOption(), ""),
            .syn_rcvd => tcpEmit(s, s.snd_una, F_SYN | F_ACK, &mssOption(), ""),
            else => {
                if (s.inFlight() != 0 and !(s.fin_sent and s.snd_una == s.fin_seq)) {
                    var scratch: [mss_max]u8 = undefined;
                    const len: u32 = @min(@min(s.inFlight(), s.mss), if (s.fin_sent) s.fin_seq -% s.snd_una else s.mss);
                    const data = sndSlice(s, s.snd_una, len, &scratch);
                    tcpEmit(s, s.snd_una, F_PSH | F_ACK, "", data);
                } else if (s.fin_sent) {
                    tcpEmit(s, s.fin_seq, F_FIN | F_ACK, "", "");
                }
            },
        }
    }
}

/// The connection is gone (RST, or retransmission gave up): the client
/// learns `closed`; a lingering socket is simply freed.
fn sockDead(s: *Sock) void {
    if (s.lingering) {
        s.* = .{};
        return;
    }
    s.state = .closed;
    s.snd_nxt = s.snd_una;
    s.snd_end = s.snd_una;
    s.fin_sent = false;
    ring(s);
}

pub fn tcpInput(src: addr.Addr, dst: addr.Addr, seg: []const u8) void {
    if (seg.len < 20) return;
    const sport = util.be16(seg[0..2]);
    const dport = util.be16(seg[2..4]);
    const seq = util.be32(seg[4..8]);
    const ack = util.be32(seg[8..12]);
    const doff: usize = @as(usize, seg[12] >> 4) * 4;
    const flags = seg[13];
    const wnd = util.be16(seg[14..16]);
    if (doff < 20 or doff > seg.len) return;
    const payload = seg[doff..];

    for (&socks) |*s| {
        if (!s.used or s.state == .listen or s.state == .closed) continue;
        if (s.lport != dport or s.rport != sport or !addr.eq(s.raddr, src)) continue;
        sockInput(s, seq, ack, flags, wnd, seg[20..doff], payload);
        return;
    }
    if (flags & F_SYN != 0 and flags & F_ACK == 0) {
        var listening = false;
        for (&socks) |*l| if (l.used and l.state == .listen and l.lport == dport) {
            listening = true;
        };
        if (!listening) return reset(src, dst, sport, dport, seq, ack, flags, payload.len);
        for (&socks) |*l| {
            if (!l.used or l.state != .listen or l.lport != dport) continue;
            // Backlog full: drop the SYN; the client's SYN retransmit retries.
            if (l.backlog_n == backlog_len) return;
            const ci = sockAlloc() orelse return;
            const c = &socks[ci];
            c.badge = l.badge;
            c.state = .syn_rcvd;
            c.lport = dport;
            c.laddr = dst;
            c.raddr = src;
            c.rport = sport;
            c.rcv_nxt = seq +% 1;
            c.snd_wnd = wnd;
            c.mss = peerMss(seg[20..doff]);
            c.snd_nxt = @truncate(usys.cycles());
            l.backlog[l.backlog_n] = @intCast(ci);
            l.backlog_n += 1;
            sendSyn(c, F_SYN | F_ACK);
            ring(l);
            return;
        }
        return;
    }
    reset(src, dst, sport, dport, seq, ack, flags, payload.len);
}

/// A segment for a connection this stack does not have — a peer still
/// sending to a socket that closed and finished lingering, typically —
/// is answered with a reset (RFC 793 §3.4), so the sender's next send
/// fails instead of retransmitting into silence for the rest of the
/// boot: a single-threaded server sending 3 MB to a client that had
/// refused it and gone stalled every request after it. A reset is
/// never answered with a reset.
fn reset(src: addr.Addr, dst: addr.Addr, sport: u16, dport: u16, seq: u32, ack: u32, flags: u8, payload_len: usize) void {
    if (flags & F_RST != 0) return;
    var tmp: Sock = .{ .used = true, .state = .closed, .lport = dport, .rport = sport, .laddr = dst, .raddr = src };
    if (flags & F_ACK != 0) {
        tcpEmit(&tmp, ack, F_RST, "", "");
    } else {
        var next: u32 = seq +% @as(u32, @intCast(payload_len));
        if (flags & F_SYN != 0) next +%= 1;
        if (flags & F_FIN != 0) next +%= 1;
        tmp.rcv_nxt = next;
        tcpEmit(&tmp, 0, F_RST | F_ACK, "", "");
    }
}

/// The peer's MSS option, if it sent one; capped at what we send.
fn peerMss(opts: []const u8) u32 {
    var i: usize = 0;
    while (i < opts.len) {
        const kind = opts[i];
        if (kind == 0) break;
        if (kind == 1) {
            i += 1;
            continue;
        }
        if (i + 1 >= opts.len) break;
        const len = opts[i + 1];
        if (len < 2 or i + len > opts.len) break;
        if (kind == 2 and len == 4) {
            const m = util.be16(opts[i + 2 .. i + 4]);
            return @min(@max(m, 64), mss_max);
        }
        i += len;
    }
    return mss_default;
}

fn sockInput(s: *Sock, seq: u32, ack: u32, flags: u8, wnd: u16, opts: []const u8, payload: []const u8) void {
    defer if (!s.lingering) ring(s);
    if (flags & F_RST != 0) {
        sockDead(s);
        return;
    }
    if (flags & F_ACK != 0) {
        // A cumulative ACK: drop what it covers from the send ring.
        if (seqLt(s.snd_una, ack) and seqLe(ack, s.snd_nxt)) {
            var covered: u32 = ack -% s.snd_una;
            if (s.state == .syn_sent or s.state == .syn_rcvd) covered -= 1; // the SYN
            if (s.fin_sent and ack == s.fin_seq +% 1) covered -= 1; // the FIN
            s.snd_head = (s.snd_head + covered) % snd_cap;
            s.snd_una = ack;
            s.rexmits = 0;
            s.rto = 0;
            if (s.unacked()) armTimer(s);
            if (s.state == .syn_rcvd) {
                s.state = .established;
                // The listener's client waits on accept; the newly
                // established socket is what it will take.
                for (&socks) |*l| {
                    if (l.used and l.state == .listen and l.lport == s.lport) ring(l);
                }
            }
        }
        s.snd_wnd = wnd;
    }
    switch (s.state) {
        .syn_sent => {
            if (flags & F_SYN != 0 and flags & F_ACK != 0 and ack == s.snd_nxt) {
                s.rcv_nxt = seq +% 1;
                s.mss = peerMss(opts);
                s.state = .established;
                tcpEmit(s, s.snd_nxt, F_ACK, "", "");
            }
            return;
        },
        .established, .close_wait => {},
        else => return,
    }
    var advance = false;
    if (payload.len > 0 and seq == s.rcv_nxt) {
        const room = rx_cap - s.rx_len;
        if (s.lingering) {
            // Nobody will read it; acknowledge and drop.
            s.rcv_nxt +%= @intCast(payload.len);
            advance = true;
        } else if (payload.len <= room) {
            @memcpy(rxBuf(s)[s.rx_len .. s.rx_len + payload.len], payload);
            s.rx_len += payload.len;
            s.rcv_nxt +%= @intCast(payload.len);
            s.st_in += 1;
            s.st_bytes += payload.len;
            advance = true;
            serve.oooAbsorb(s);
        } else s.st_noroom += 1;
    } else if (payload.len > 0 and !s.lingering and seqLe(s.rcv_nxt, seq)) {
        // Past a hole: kept at its place in the window if it fits and a
        // range is free; the cumulative ACK below (a duplicate) tells
        // the sender where the hole is. The buffer's front holds the
        // in-order run the reader has not taken yet, so the place is
        // the hole's distance past that run — not past the buffer's
        // first byte (which overwrote unread bytes under a slow reader
        // and corrupted the fabric's stream in the webfab drill).
        const past_run: u64 = @as(u64, s.rx_len) + @as(u64, seq -% s.rcv_nxt);
        if (!serve.oooStore(s, past_run, payload)) s.st_ooo += 1;
    } else if (payload.len > 0) s.st_ooo += 1;
    if (flags & F_FIN != 0 and seq +% @as(u32, @intCast(payload.len)) == s.rcv_nxt) {
        s.rcv_nxt +%= 1;
        s.peer_closed = true;
        s.state = .close_wait;
        advance = true;
    }
    if (advance or payload.len > 0) {
        tcpEmit(s, s.snd_nxt, F_ACK, "", "");
    }
    // A lingering socket is done once its FIN is acknowledged and the
    // peer has closed too; a peer that never closes is given up on by
    // the scan (lingerMax).
    if (s.lingering and s.fin_sent and s.snd_una == s.fin_seq +% 1 and s.peer_closed) {
        s.* = .{};
        return;
    }
    // The ACK may have opened the window.
    output(s);
}
