//! IP: sending and receiving datagrams of both families, and routing between interfaces and loopback.
//! Part of the network service (`../net.zig`).

const addr = @import("addr.zig");
const dhcp = @import("dhcp.zig");
const iface = @import("iface.zig");
const ndp = @import("ndp.zig");
const tcp = @import("tcp.zig");
const udp = @import("udp.zig");
const util = @import("util.zig");

/// An IPv4 packet to `dst` by the route: the source is the socket's own
/// address when it has one, else the outgoing interface's. Dropped, and
/// the neighbour asked for, when the next hop's MAC is not known yet.
pub fn send4(src: ?u32, dst: u32, proto: u8, payload: []const u8) void {
    _ = tryIpSend4(src, dst, proto, payload);
}

pub fn tryIpSend4(src: ?u32, dst: u32, proto: u8, payload: []const u8) bool {
    const r = dhcp.routeFrom(if (src) |a| addr.v4Addr(a) else null, addr.v4Addr(dst)) orelse return false;
    const dmac = iface.nextHopMac(r.f, r.hop) orelse return false;
    var pkt: [20 + tcp.seg_max + 4]u8 = undefined;
    const total = 20 + payload.len;
    if (total > pkt.len) return false;
    pkt[0] = 0x45;
    pkt[1] = 0;
    util.pbe16(pkt[2..4], @intCast(total));
    pkt[4] = 0;
    pkt[5] = 0;
    pkt[6] = 0x40;
    pkt[7] = 0;
    pkt[8] = 64;
    pkt[9] = proto;
    pkt[10] = 0;
    pkt[11] = 0;
    util.pbe32(pkt[12..16], src orelse r.f.ip4);
    util.pbe32(pkt[16..20], dst);
    const ipsum = util.csum(pkt[0..20], 0);
    pkt[10] = @truncate(ipsum >> 8);
    pkt[11] = @truncate(ipsum);
    @memcpy(pkt[20..total], payload);
    return iface.tryEthSend(r.f, &dmac, 0x0800, pkt[0..total]);
}

/// An IPv6 packet to `dst` by the route. `checksum_icmp`: the payload is
/// ICMPv6 whose checksum (over the pseudo-header) is computed here once
/// the source is known.
pub fn send6(src: ?addr.Addr, dst: addr.Addr, proto: u8, hop_limit: u8, payload: []const u8, checksum_icmp: bool) void {
    _ = tryIpSend6(src, dst, proto, hop_limit, payload, checksum_icmp);
}

pub fn tryIpSend6(src: ?addr.Addr, dst: addr.Addr, proto: u8, hop_limit: u8, payload: []const u8, checksum_icmp: bool) bool {
    const r = dhcp.routeFrom(src, dst) orelse return false;
    const dmac = iface.nextHopMac(r.f, r.hop) orelse return false;
    var pkt: [40 + tcp.seg_max + 4]u8 = undefined;
    const total = 40 + payload.len;
    if (total > pkt.len) return false;
    pkt[0] = 0x60;
    pkt[1] = 0;
    pkt[2] = 0;
    pkt[3] = 0;
    util.pbe16(pkt[4..6], @intCast(payload.len));
    pkt[6] = proto;
    pkt[7] = hop_limit;
    const s = src orelse r.f.ip6;
    @memcpy(pkt[8..24], &s);
    @memcpy(pkt[24..40], &dst);
    @memcpy(pkt[40..total], payload);
    if (checksum_icmp) {
        pkt[42] = 0;
        pkt[43] = 0;
        var sum: u32 = util.partial(pkt[8..40], 0);
        var lenw: [4]u8 = undefined;
        util.pbe32(&lenw, @intCast(payload.len));
        sum = util.partial(&lenw, sum);
        sum += proto;
        sum = util.partial(pkt[40..total], sum);
        const c = util.fold(sum);
        pkt[42] = @truncate(c >> 8);
        pkt[43] = @truncate(c);
    }
    return iface.tryEthSend(r.f, &dmac, 0x86dd, pkt[0..total]);
}

pub fn ip4Input(f: *iface.Iface, p: []const u8) void {
    if (p.len < 20 or p[0] >> 4 != 4) return;
    const ihl: usize = @as(usize, p[0] & 0xf) * 4;
    const total = (@as(usize, p[2]) << 8) | p[3];
    if (total > p.len or ihl < 20) return;
    const dst_ip = util.be32(p[16..20]);
    // Ours on this interface, a broadcast, or the address a DHCP server
    // is offering us (some answer to it before we hold it).
    if (!(f.up and dst_ip == f.ip4) and dst_ip != 0xffff_ffff and !(f.dhcp.state == .request and dst_ip == f.dhcp.offered)) return;
    const src = addr.v4Addr(util.be32(p[12..16]));
    switch (p[9]) {
        6 => if (dst_ip != 0xffff_ffff) tcp.tcpInput(src, addr.v4Addr(dst_ip), p[ihl..total]),
        17 => {
            const seg = p[ihl..total];
            // A DHCP reply (to port 68) is the interface's, not a socket's.
            if (seg.len >= 8 and util.be16(seg[2..4]) == dhcp.dhcp_client_port) return dhcp.input(f, seg[8..@min(seg.len, util.be16(seg[4..6]))]);
            udp.udpInput(src, addr.v4Addr(dst_ip), seg);
        },
        1 => { // ICMP
            const b = p[ihl..total];
            if (b.len >= 8 and b[0] == 0) ndp.ping_replies += 1;
        },
        else => {},
    }
}

pub fn ip6Input(f: *iface.Iface, p: []const u8) void {
    if (p.len < 40 or p[0] >> 4 != 6) return;
    const plen = (@as(usize, p[4]) << 8) | p[5];
    if (40 + plen > p.len) return;
    var dst: addr.Addr = undefined;
    @memcpy(&dst, p[24..40]);
    // Accept our unicast plus solicited-node/all-nodes multicast.
    if (!(f.up and f.hasIp6() and addr.eq(dst, f.ip6)) and dst[0] != 0xff) return;
    var src: addr.Addr = undefined;
    @memcpy(&src, p[8..24]);
    // The frame's source MAC (14 bytes before the IP header).
    const frame_src: [*]const u8 = p.ptr - 8;
    switch (p[6]) {
        6 => if (dst[0] != 0xff) tcp.tcpInput(src, dst, p[40 .. 40 + plen]),
        17 => udp.udpInput(src, dst, p[40 .. 40 + plen]),
        58 => ndp.icmp6Input(f, src, frame_src[0..6].*, p[40 .. 40 + plen]),
        else => {},
    }
}
