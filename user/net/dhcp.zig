//! DHCP (v4): the client that gets an interface its lease and keeps it.
//! Part of the network service (`../net.zig`).

const std = @import("std");
const shared = @import("shared");
const usys = @import("../usys.zig");
const addr = @import("addr.zig");
const conf = @import("conf.zig");
const iface = @import("iface.zig");
const resolver = @import("resolver.zig");
const udp = @import("udp.zig");
const util = @import("util.zig");

// A DHCPv4 client per interface (RFC 2131, the client's half): DISCOVER
// broadcast from 0.0.0.0, the OFFER's address REQUESTed, the ACK's
// address, mask, router, resolvers and lease applied; at T1 (half the
// lease) a unicast REQUEST to the server renews, at T2 (seven eighths)
// a broadcast one rebinds, and a lease that expires takes the address
// with it and starts over. Backoff doubles from a second to sixteen.
// The state machine runs on the service's tick; replies arrive as UDP
// to port 68 (broadcast, or to the address being offered) and are
// handed here before the socket layer.

/// Questions asked a second apart after the link comes up, before the
/// interval starts doubling.
const quick_tries = 8;

const DhcpState = enum(u8) { off = 0, discover = 1, request = 2, bound = 3, renew = 4, rebind = 5 };

pub const Dhcp = struct {
    state: DhcpState = .off,
    xid: u32 = 0,
    server: u32 = 0,
    offered: u32 = 0,
    lease_s: u32 = 0,
    bound_ms: i64 = 0,
    t1_ms: i64 = 0,
    t2_ms: i64 = 0,
    expiry_ms: i64 = 0,
    next_ms: i64 = 0,
    backoff_ms: i64 = 1000,
    /// Questions asked since the link came up with no lease yet.
    asked: u32 = 0,
    /// The link came back with a lease held: the lease is being asked
    /// about, and is given up if nobody has confirmed it by then. 0:
    /// no such question is out.
    confirm_by_ms: i64 = 0,
};

pub const dhcp_client_port: u16 = 68;
const dhcp_server_port: u16 = 67;

pub fn start(f: *iface.Iface) void {
    f.dhcp = .{ .state = .discover, .xid = @truncate(usys.cycles() ^ (@as(u64, f.mac[5]) << 24)), .next_ms = resolver.nowMs() };
}

/// One DHCP message: `kind` 1 DISCOVER, 3 REQUEST. Broadcast from
/// 0.0.0.0 unless the lease is being renewed (then unicast, from our
/// address, to the server). The BROADCAST flag asks the server to answer
/// to ff:ff:ff:ff:ff:ff, which an interface with no address can hear.
fn dhcpSend(f: *iface.Iface, kind: u8, unicast: bool) void {
    var m: [300]u8 = @splat(0);
    m[0] = 1; // BOOTREQUEST
    m[1] = 1; // ethernet
    m[2] = 6;
    util.pbe32(m[4..8], f.dhcp.xid);
    if (!unicast) m[10] = 0x80; // BROADCAST
    if (unicast) util.pbe32(m[12..16], f.ip4); // ciaddr
    @memcpy(m[28..34], &f.mac);
    @memcpy(m[236..240], &[_]u8{ 0x63, 0x82, 0x53, 0x63 });
    var o: usize = 240;
    m[o] = 53;
    m[o + 1] = 1;
    m[o + 2] = kind;
    o += 3;
    m[o] = 61; // client identifier: hardware type + MAC
    m[o + 1] = 7;
    m[o + 2] = 1;
    @memcpy(m[o + 3 .. o + 9], &f.mac);
    o += 9;
    m[o] = 55; // parameter request: mask, router, dns, time servers, lease, server id
    m[o + 1] = 6;
    @memcpy(m[o + 2 .. o + 8], &[_]u8{ 1, 3, 6, 42, 51, 54 });
    o += 8;
    if (kind == 3 and !unicast) {
        m[o] = 50; // requested address
        m[o + 1] = 4;
        util.pbe32(m[o + 2 .. o + 6], f.dhcp.offered);
        o += 6;
        if (f.dhcp.state == .request) {
            m[o] = 54; // the server whose offer this is
            m[o + 1] = 4;
            util.pbe32(m[o + 2 .. o + 6], f.dhcp.server);
            o += 6;
        }
    }
    m[o] = 255;
    o += 1;
    const len = @max(o, 300);
    // UDP 68 -> 67 over IPv4, built here: the socket layer has no
    // interface to speak for, and no address to speak from.
    var u: [8 + 300]u8 = undefined;
    util.pbe16(u[0..2], dhcp_client_port);
    util.pbe16(u[2..4], dhcp_server_port);
    util.pbe16(u[4..6], @intCast(8 + len));
    u[6] = 0;
    u[7] = 0;
    @memcpy(u[8 .. 8 + len], m[0..len]);
    const src_ip: u32 = if (unicast) f.ip4 else 0;
    const dst_ip: u32 = if (unicast) f.dhcp.server else 0xffff_ffff;
    const sum = udp.checksum(addr.v4Addr(src_ip), addr.v4Addr(dst_ip), u[0 .. 8 + len]);
    u[6] = @truncate(sum >> 8);
    u[7] = @truncate(sum);
    var pkt: [20 + 8 + 300]u8 = undefined;
    const total = 20 + 8 + len;
    pkt[0] = 0x45;
    pkt[1] = 0;
    util.pbe16(pkt[2..4], @intCast(total));
    pkt[4] = 0;
    pkt[5] = 0;
    pkt[6] = 0;
    pkt[7] = 0;
    pkt[8] = 64;
    pkt[9] = 17;
    pkt[10] = 0;
    pkt[11] = 0;
    util.pbe32(pkt[12..16], src_ip);
    util.pbe32(pkt[16..20], dst_ip);
    const ipsum = util.csum(pkt[0..20], 0);
    pkt[10] = @truncate(ipsum >> 8);
    pkt[11] = @truncate(ipsum);
    @memcpy(pkt[20..total], u[0 .. 8 + len]);
    const dmac: [6]u8 = if (unicast) (iface.nextHopMac(f, addr.v4Addr(f.dhcp.server)) orelse @splat(0xff)) else @splat(0xff);
    iface.ethSend(f, &dmac, 0x0800, pkt[0..total]);
}

/// A server's reply (the UDP payload), for this interface's transaction.
pub fn input(f: *iface.Iface, m: []const u8) void {
    if (f.dhcp.state == .off or f.dhcp.state == .bound) return;
    if (m.len < 240 or m[0] != 2 or util.be32(m[4..8]) != f.dhcp.xid) return;
    if (!std.mem.eql(u8, m[28..34], &f.mac)) return;
    if (!std.mem.eql(u8, m[236..240], &[_]u8{ 0x63, 0x82, 0x53, 0x63 })) return;
    const yiaddr = util.be32(m[16..20]);
    var kind: u8 = 0;
    var mask: u32 = 0;
    var router: u32 = 0;
    var server: u32 = 0;
    var lease: u32 = 0;
    var servers: [resolver.max_resolvers]u32 = @splat(0);
    var ndns: usize = 0;
    var times: [2]u32 = @splat(0);
    var ntimes: u8 = 0;
    var o: usize = 240;
    while (o + 2 <= m.len and m[o] != 255) {
        if (m[o] == 0) {
            o += 1;
            continue;
        }
        const len: usize = m[o + 1];
        if (o + 2 + len > m.len) break;
        const v = m[o + 2 .. o + 2 + len];
        switch (m[o]) {
            53 => if (len >= 1) {
                kind = v[0];
            },
            1 => if (len >= 4) {
                mask = util.be32(v[0..4]);
            },
            3 => if (len >= 4) {
                router = util.be32(v[0..4]);
            },
            54 => if (len >= 4) {
                server = util.be32(v[0..4]);
            },
            51 => if (len >= 4) {
                lease = util.be32(v[0..4]);
            },
            6 => {
                var i: usize = 0;
                while (i + 4 <= len and ndns < resolver.max_resolvers) : (i += 4) {
                    servers[ndns] = util.be32(v[i..][0..4]);
                    ndns += 1;
                }
            },
            42 => {
                var i: usize = 0;
                while (i + 4 <= len and ntimes < times.len) : (i += 4) {
                    times[ntimes] = util.be32(v[i..][0..4]);
                    ntimes += 1;
                }
            },
            else => {},
        }
        o += 2 + len;
    }
    const now = resolver.nowMs();
    switch (kind) {
        2 => if (f.dhcp.state == .discover) { // OFFER: take the first
            f.dhcp.offered = yiaddr;
            f.dhcp.server = server;
            f.dhcp.state = .request;
            f.dhcp.backoff_ms = 1000;
            f.dhcp.asked = 0;
            f.dhcp.next_ms = now;
            dhcpSend(f, 3, false);
            f.dhcp.asked = 1;
            f.dhcp.next_ms = now + f.dhcp.backoff_ms;
        },
        5 => { // ACK: the lease
            if (lease == 0) lease = 3600;
            f.ip4 = yiaddr;
            f.prefix4 = prefixOfMask(mask);
            f.gw4 = router;
            f.n_resolvers = 0;
            for (servers[0..ndns]) |d| {
                f.resolvers[f.n_resolvers] = addr.v4Addr(d);
                f.n_resolvers += 1;
            }
            f.time_servers = times;
            f.n_time_servers = ntimes;
            f.up = true;
            f.dhcp.lease_s = lease;
            f.dhcp.bound_ms = now;
            f.dhcp.t1_ms = now + @as(i64, lease) * 500;
            f.dhcp.t2_ms = now + @as(i64, lease) * 875;
            f.dhcp.expiry_ms = now + @as(i64, lease) * 1000;
            f.dhcp.state = .bound;
            f.dhcp.confirm_by_ms = 0;
            f.dhcp.backoff_ms = 1000;
            if (server != 0) f.dhcp.server = server;
            conf.rebuildResolvers();
            var nb: [8]u8 = undefined;
            var ab: [48]u8 = undefined;
            var gb: [48]u8 = undefined;
            util.logf("netsvc: {s} dhcp bound {s}/{d} via {s} lease {d}s", .{ f.name(&nb), shared.formatAddr(&ab, conf.addrWords(addr.v4Addr(f.ip4))), f.prefix4, if (f.gw4 != 0) shared.formatAddr(&gb, conf.addrWords(addr.v4Addr(f.gw4))) else "-", lease });
            // The gateway's and the resolvers' MACs asked for now, not by
            // the first packet that needs them: the desktop's first connect
            // after boot waited out a retransmission while ARP ran, the
            // lease having bound after the boot-time warm-up (2026-09-18).
            if (f.gw4 != 0) _ = iface.nextHopMac(f, addr.v4Addr(f.gw4));
            for (f.resolvers[0..f.n_resolvers]) |r| if (onLink(f, r) and !resolver.isLoopback(r)) {
                _ = iface.nextHopMac(f, r);
            };
        },
        6 => { // NAK: start over
            lost(f);
            start(f);
        },
        else => {},
    }
}

fn prefixOfMask(mask: u32) u8 {
    var n: u8 = 0;
    var m = mask;
    while (m & 0x8000_0000 != 0) : (m <<= 1) n += 1;
    return if (n == 0) 24 else n;
}

/// The lease is gone: so is the address it carried.
fn lost(f: *iface.Iface) void {
    if (f.up) {
        var nb: [8]u8 = undefined;
        util.warnf("netsvc: {s} dhcp lease lost", .{f.name(&nb)});
    }
    f.up = false;
    f.ip4 = 0;
    f.prefix4 = 0;
    f.gw4 = 0;
    f.n_resolvers = 0;
    f.n_time_servers = 0;
    f.neigh = @splat(.{});
    conf.rebuildResolvers();
}

/// The link went, on a card whose next link may be to another
/// network: the lease is dropped and asked for afresh.
pub fn linkGone(f: *iface.Iface) void {
    if (f.mode != .dhcp or f.dhcp.state == .off) return;
    lost(f);
    start(f);
}

/// How long a lease held across a link's absence may go unconfirmed
/// once the link is back. A switch holds a port back for some seconds
/// after its link comes up (seven, on the Pi's), and the questions go
/// at 0, 1, 3, 7 and 15 s.
const confirm_ms = 20_000;

/// The link came back, on a card with a cable: the network at the other
/// end is most likely the one the lease is from, so the address is
/// kept and in use, and the server is asked now whether it still
/// stands. No answer in `confirm_ms`, or a refusal, and it is another
/// network: the lease is dropped and asked for afresh.
pub fn linkBack(f: *iface.Iface) void {
    if (f.mode != .dhcp) return;
    switch (f.dhcp.state) {
        .bound, .renew, .rebind => {
            const now = resolver.nowMs();
            f.dhcp.state = .renew;
            f.dhcp.backoff_ms = 1000;
            f.dhcp.next_ms = now;
            f.dhcp.confirm_by_ms = now + confirm_ms;
            var nb: [8]u8 = undefined;
            util.logf("netsvc: {s} link is back; asking whether its lease still stands", .{f.name(&nb)});
        },
        else => {},
    }
}

/// The clock's part: (re)transmissions with backoff, renewal, rebinding,
/// expiry. Called every tick.
pub fn dhcpScan() void {
    const now = resolver.nowMs();
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (f.mode != .dhcp) continue;
        switch (f.dhcp.state) {
            .off => {},
            .discover, .request => if (!f.nic.link()) {
                // Nothing to ask while the cable is out, and no waiting
                // out a backoff once it is in: the first question goes
                // the tick the link comes up.
                f.dhcp.backoff_ms = 1000;
                f.dhcp.next_ms = now;
                f.dhcp.asked = 0;
            } else if (now >= f.dhcp.next_ms) {
                if (f.dhcp.state == .request and f.dhcp.backoff_ms >= 8000) {
                    // The offer went unacknowledged: discover again.
                    f.dhcp.state = .discover;
                    f.dhcp.backoff_ms = 1000;
                }
                dhcpSend(f, if (f.dhcp.state == .discover) 1 else 3, false);
                // Said from the second try on: a first question that is
                // answered needs no line, one that is not is worth one.
                // Asking again is how a lease is got (the Pi's link
                // takes five or so), so it is no warning; ten
                // questions unanswered is, once.
                if (f.dhcp.asked > 0) {
                    var nb: [8]u8 = undefined;
                    util.logf("netsvc: {s} dhcp: no answer to {d} question(s); asked again ({s})", .{ f.name(&nb), f.dhcp.asked, if (f.dhcp.state == .discover) "discover" else "request" });
                    if (f.dhcp.asked == 10) util.warnf("netsvc: {s} dhcp: ten questions and no answer; still asking", .{f.name(&nb)});
                }
                f.dhcp.asked += 1;
                // Once a second for the first `quick_tries`, then
                // doubling to 16 s. A switch commonly holds a port
                // back for some seconds after its link comes up and
                // drops what arrives meanwhile: on the Pi (2026-12-03)
                // the questions at 0, 1 and 3 s left the controller
                // and went unanswered, the one at 7 s was answered in
                // 0.2 s, and nothing was received damaged. Doubling
                // from the start leaves its longest gap just where the
                // port opens.
                f.dhcp.next_ms = now + f.dhcp.backoff_ms;
                if (f.dhcp.asked >= quick_tries) f.dhcp.backoff_ms = @min(f.dhcp.backoff_ms * 2, 16000);
            },
            .bound => if (now >= f.dhcp.t1_ms) {
                f.dhcp.state = .renew;
                f.dhcp.backoff_ms = 1000;
                f.dhcp.next_ms = now;
            },
            .renew, .rebind => {
                if (now >= f.dhcp.expiry_ms or (f.dhcp.confirm_by_ms != 0 and now >= f.dhcp.confirm_by_ms and f.nic.link())) {
                    lost(f);
                    start(f);
                    continue;
                }
                // Nothing to ask while the cable is out.
                if (!f.nic.link()) continue;
                if (f.dhcp.state == .renew and now >= f.dhcp.t2_ms) f.dhcp.state = .rebind;
                if (now >= f.dhcp.next_ms) {
                    dhcpSend(f, 3, f.dhcp.state == .renew);
                    f.dhcp.next_ms = now + f.dhcp.backoff_ms;
                    f.dhcp.backoff_ms = @min(f.dhcp.backoff_ms * 2, 16000);
                }
            },
        }
    }
}

/// Seconds left on the lease, for the status record.
pub fn leaseLeft(f: *const iface.Iface) u32 {
    if (f.mode != .dhcp or !f.up) return 0;
    const left = f.dhcp.expiry_ms - resolver.nowMs();
    return if (left <= 0) 0 else @intCast(@divTrunc(left, 1000));
}

pub fn ifaceAt(i: u64) ?*iface.Iface {
    if (i >= iface.n_ifaces) return null;
    return &iface.ifaces[i];
}

/// The interface that owns this unicast address, if any.
fn ifaceByAddr(a: addr.Addr) ?*iface.Iface {
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (!f.up) continue;
        if (addr.isV4Mapped(a)) {
            if (f.ip4 != 0 and addr.v4Of(a) == f.ip4) return f;
        } else if (f.hasIp6() and addr.eq(a, f.ip6)) return f;
    }
    return null;
}

/// Ours, or loopback: delivered straight back into the stack.
pub fn isLocalAddr(a: addr.Addr) bool {
    if (addr.isV4Mapped(a)) {
        if ((addr.v4Of(a) >> 24) == 127) return true;
    } else if (addr.eq(a, iface.loop6)) return true;
    return ifaceByAddr(a) != null;
}

/// The address the stack speaks with when a socket has none of its own
/// yet (a datagram to nowhere in particular): the fastest interface up.
fn defaultSrc(v4: bool) ?addr.Addr {
    var best: ?*const iface.Iface = null;
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (!f.up or !f.nic.link()) continue;
        if (if (v4) f.ip4 == 0 else !f.hasIp6()) continue;
        if (best == null or f.nic.mbps() > best.?.nic.mbps()) best = f;
    }
    const f = best orelse return null;
    return if (v4) addr.v4Addr(f.ip4) else f.ip6;
}

pub fn onLink(f: *const iface.Iface, dst: addr.Addr) bool {
    // A broadcast-delivery segment (the cluster hub) reaches its
    // neighbours without ARP, but it is on-link only for its own
    // prefixes like any other: claiming every destination sent the
    // desktop's DNS queries and web connects out the hub as broadcasts
    // instead of through the leased NIC beside it (2026-09-18).
    if (addr.isV4Mapped(dst)) {
        if (f.ip4 == 0) return false;
        const m = addr.prefixMask4(f.prefix4);
        return (addr.v4Of(dst) & m) == (f.ip4 & m);
    }
    if (!f.hasIp6()) return false;
    if (dst[0] == 0xff or (dst[0] == 0xfe and (dst[1] & 0xc0) == 0x80)) return true; // multicast, link-local
    return addr.samePrefix6(dst, f.ip6, f.prefix6);
}

const Route = struct { f: *iface.Iface, hop: addr.Addr };

/// Where a packet with this source address goes. A source that is one
/// interface's own address leaves by that interface or not at all: sent
/// by another, the answer would go to the first, and with its link down
/// nowhere. So a connection made over the cable does not carry on
/// half-alive over the radio when the cable is pulled; it waits, goes on
/// if the cable comes back, and gives up as any connection does whose
/// far end went quiet. Any other source (none yet, as DHCP's) is routed
/// by the destination alone.
pub fn routeFrom(src: ?addr.Addr, dst: addr.Addr) ?Route {
    const from = src orelse return route(dst);
    const f = ifaceByAddr(from) orelse return route(dst);
    if (!f.nic.link()) return null;
    if (onLink(f, dst)) return .{ .f = f, .hop = dst };
    if (addr.isV4Mapped(dst)) {
        if (f.gw4 != 0) return .{ .f = f, .hop = addr.v4Addr(f.gw4) };
    } else if (f.hasGw6()) return .{ .f = f, .hop = f.gw6 };
    return null;
}

/// Where a destination goes: an interface it is on-link for (the hop is
/// the destination itself), else the first interface with a gateway of
/// the right family (the hop is the gateway). Null: no way out.
///
/// Where more than one interface would do, the one expected to be
/// fastest is taken (asked for by the user, 2026-12-06): a cable
/// before a radio. When its link goes, the next takes over for
/// everything new; when it comes back, it is first again. (Sharing
/// the load among several is not done.)
///
/// An interface whose link is down carries nothing, whatever address it
/// still holds: a machine with its cable pulled and a wireless network
/// joined kept sending by the cable, and every connection timed out
/// (Pi 5, 2026-12-06). Its lease stays, for when the cable is back.
pub fn route(dst: addr.Addr) ?Route {
    const v4 = addr.isV4Mapped(dst);
    var best: ?Route = null;
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (!f.up or !f.nic.link()) continue;
        if (onLink(f, dst) and faster(f, best)) best = .{ .f = f, .hop = dst };
    }
    if (best != null) return best;
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (!f.up or !f.nic.link()) continue;
        const reaches = if (v4) f.ip4 != 0 and f.gw4 != 0 else f.hasIp6() and f.hasGw6();
        if (reaches and faster(f, best)) best = .{ .f = f, .hop = if (v4) addr.v4Addr(f.gw4) else f.gw6 };
    }
    return best;
}

/// Whether `f` is the better of two interfaces that both reach a
/// destination: the one whose card moves more (`Nic.mbps`), and of two
/// alike the first.
fn faster(f: *const iface.Iface, than: ?Route) bool {
    const t = than orelse return true;
    return f.nic.mbps() > t.f.nic.mbps();
}
