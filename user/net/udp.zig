//! UDP sockets.
//! Part of the network service (`../net.zig`).

const shared = @import("shared");
const usys = @import("../usys.zig");
const addr = @import("addr.zig");
const dhcp = @import("dhcp.zig");
const ip = @import("ip.zig");
const resolver = @import("resolver.zig");
const serve = @import("serve.zig");
const util = @import("util.zig");

// Datagrams: a socket is a bound port and a queue of what arrived, each
// datagram kept with its source. Sending builds the UDP header and the
// IP header for the destination's family (loopback goes straight back
// in), the checksum over the pseudo-header as TCP's.

const max_udp = 8;
const udp_q_len = 8;
const udp_dgram_cap = shared.udp_max;

const Dgram = struct { src: addr.Addr = @splat(0), port: u16 = 0, len: u16 = 0 };

const Udp = struct {
    used: bool = false,
    badge: u64 = 0,
    lport: u16 = 0,
    bell: u64 = 0,
    /// Arrived, not yet taken: a FIFO of heads; the bytes live beside.
    q: [udp_q_len]Dgram = @splat(.{}),
    q_head: u8 = 0,
    q_n: u8 = 0,
};

pub var udps: [max_udp]Udp = @splat(.{});
var udp_bufs: [max_udp][udp_q_len][udp_dgram_cap]u8 = undefined;
var next_udp_eph: u16 = 50000;

pub fn udpOf(badge: u64, idx: u64) ?*Udp {
    if (idx < shared.udp_sock_base or idx - shared.udp_sock_base >= max_udp) return null;
    const u = &udps[idx - shared.udp_sock_base];
    if (!u.used or u.badge != badge) return null;
    return u;
}

pub fn udpRing(u: *Udp) void {
    if (u.bell != 0) _ = usys.notifySignal(u.bell, 1);
}

pub fn checksum(src: addr.Addr, dst: addr.Addr, seg: []const u8) u16 {
    var sum: u32 = 0;
    if (addr.isV4Mapped(dst)) {
        var ph: [12]u8 = undefined;
        util.pbe32(ph[0..4], addr.v4Of(src));
        util.pbe32(ph[4..8], addr.v4Of(dst));
        ph[8] = 0;
        ph[9] = 17;
        util.pbe16(ph[10..12], @intCast(seg.len));
        sum = util.partial(&ph, 0);
    } else {
        sum = util.partial(&src, 0);
        sum = util.partial(&dst, sum);
        var lenw: [4]u8 = undefined;
        util.pbe32(&lenw, @intCast(seg.len));
        sum = util.partial(&lenw, sum);
        sum += 17;
    }
    const f = util.fold(util.partial(seg, sum));
    return if (f == 0) 0xffff else f; // a zero checksum means "none" on v4
}

pub fn udpInput(src: addr.Addr, dst: addr.Addr, seg: []const u8) void {
    if (seg.len < 8) return;
    const len = util.be16(seg[4..6]);
    if (len < 8 or len > seg.len) return;
    const dport = util.be16(seg[2..4]);
    // Verify the checksum unless a v4 sender left it out.
    if (!(addr.isV4Mapped(dst) and util.be16(seg[6..8]) == 0)) {
        var copy: [8 + udp_dgram_cap]u8 = undefined;
        if (len > copy.len) return;
        @memcpy(copy[0..len], seg[0..len]);
        copy[6] = 0;
        copy[7] = 0;
        if (checksum(src, dst, copy[0..len]) != util.be16(seg[6..8])) return;
    }
    const payload = seg[8..len];
    if (payload.len > udp_dgram_cap) return;
    if (dport == resolver.resolver_port and resolver.resolver_port != 0) return resolver.dnsInput(src, util.be16(seg[0..2]), payload);
    for (&udps, 0..) |*u, i| {
        if (!u.used or u.lport != dport) continue;
        // A filtered view hears only from its one destination.
        const v = &serve.views[u.badge];
        if (v.filtered and (!addr.eq(src, v.allow) or util.be16(seg[0..2]) != v.allow_port)) return;
        if (u.q_n == udp_q_len) return; // full: dropped, as datagrams are
        const slot = (u.q_head + u.q_n) % udp_q_len;
        u.q[slot] = .{ .src = src, .port = util.be16(seg[0..2]), .len = @intCast(payload.len) };
        @memcpy(udp_bufs[i][slot][0..payload.len], payload);
        u.q_n += 1;
        udpRing(u);
        return;
    }
}

pub fn emit(sport: u16, dst: addr.Addr, dport: u16, payload: []const u8) void {
    var t: [8 + udp_dgram_cap]u8 = undefined;
    const len = 8 + payload.len;
    util.pbe16(t[0..2], sport);
    util.pbe16(t[2..4], dport);
    util.pbe16(t[4..6], @intCast(len));
    t[6] = 0;
    t[7] = 0;
    @memcpy(t[8..len], payload);
    const v4 = addr.isV4Mapped(dst);
    const local = dhcp.isLocalAddr(dst);
    // The source is the outgoing interface's address (a datagram socket
    // has none of its own); no route, nothing sent.
    const src_addr: addr.Addr = if (local) dst else blk: {
        const r = dhcp.route(dst) orelse return;
        break :blk if (v4) addr.v4Addr(r.f.ip4) else r.f.ip6;
    };
    const sum = checksum(src_addr, dst, t[0..len]);
    t[6] = @truncate(sum >> 8);
    t[7] = @truncate(sum);
    if (local) {
        udpInput(src_addr, dst, t[0..len]);
        return;
    }
    if (v4) ip.send4(addr.v4Of(src_addr), addr.v4Of(dst), 17, t[0..len]) else ip.send6(src_addr, dst, 17, 64, t[0..len], false);
}

pub fn opUdpBind(v: *serve.NetView, badge: u64, port: u64) shared.NetResp {
    if (port > 65535) return serve.nerr(.bad);
    if (v.filtered and port != 0) return serve.nerr(.denied);
    for (&udps) |*u| if (u.used and u.lport == port and port != 0) return serve.nerr(.bad);
    for (&udps, 0..) |*u, i| {
        if (u.used) continue;
        var lport: u16 = @intCast(port);
        if (lport == 0) {
            lport = next_udp_eph;
            next_udp_eph +%= 1;
            if (next_udp_eph < 50000) next_udp_eph = 50000;
        }
        u.* = .{ .used = true, .badge = badge, .lport = lport };
        return .{ .num = .{ .n = shared.udp_sock_base + i } };
    }
    return serve.nerr(.no_space);
}

pub fn opUdpSend(v: *serve.NetView, badge: u64, idx: u64, port: u64, len: u64) shared.NetResp {
    const u = udpOf(badge, idx) orelse return serve.nerr(.bad);
    if (v.buf == 0 or port == 0 or port > 65535 or len > shared.udp_max) return serve.nerr(.bad);
    const b = @as([*]const u8, @ptrFromInt(v.buf));
    var dst: addr.Addr = undefined;
    @memcpy(&dst, b[0..16]);
    if (v.filtered and (!addr.eq(dst, v.allow) or port != v.allow_port)) return serve.nerr(.denied);
    emit(u.lport, dst, @intCast(port), b[shared.udp_hdr .. shared.udp_hdr + len]);
    return .{ .num = .{ .n = len } };
}

pub fn opUdpRecv(v: *serve.NetView, badge: u64, idx: u64, len: u64) shared.NetResp {
    const u = udpOf(badge, idx) orelse return serve.nerr(.bad);
    if (v.buf == 0 or len == 0 or shared.udp_hdr + len > shared.net_max_recv) return serve.nerr(.bad);
    if (u.q_n == 0) return serve.nerr(.would_block);
    const slot = u.q_head;
    const d = u.q[slot];
    const n = @min(len, d.len); // a datagram longer than asked is cut, as datagrams are
    const b = @as([*]u8, @ptrFromInt(v.buf));
    @memcpy(b[0..16], &d.src);
    util.pbe16(b[16..18], d.port);
    @memcpy(b[shared.udp_hdr .. shared.udp_hdr + n], udp_bufs[idx - shared.udp_sock_base][slot][0..n]);
    u.q_head = (u.q_head + 1) % udp_q_len;
    u.q_n -= 1;
    return .{ .num = .{ .n = n } };
}

pub fn opUdpClose(u: *Udp) shared.NetResp {
    if (u.bell != 0) _ = usys.capDrop(u.bell);
    u.* = .{};
    return .ok;
}
