//! NDP and ICMPv6: neighbours, routers and echo on the v6 side.
//! Part of the network service (`../net.zig`).

const addr = @import("addr.zig");
const dhcp = @import("dhcp.zig");
const iface = @import("iface.zig");
const ip = @import("ip.zig");
const util = @import("util.zig");

/// Emit an ICMPv6 packet (checksummed here) from the interface's address.
fn icmp6Send(f: *iface.Iface, dst: addr.Addr, dst_mac: []const u8, body: []const u8) void {
    var pkt: [40 + 64]u8 = undefined;
    pkt[0] = 0x60;
    pkt[1] = 0;
    pkt[2] = 0;
    pkt[3] = 0;
    util.pbe16(pkt[4..6], @intCast(body.len));
    pkt[6] = 58; // ICMPv6
    pkt[7] = 255; // hop limit (NDP requires 255)
    @memcpy(pkt[8..24], &f.ip6);
    @memcpy(pkt[24..40], &dst);
    @memcpy(pkt[40 .. 40 + body.len], body);
    // Checksum over pseudo-header + body.
    var sum: u32 = util.partial(pkt[8..40], 0); // src+dst
    var lenw: [4]u8 = undefined;
    util.pbe32(&lenw, @intCast(body.len));
    sum = util.partial(&lenw, sum);
    sum += 58;
    sum = util.partial(pkt[40 .. 40 + body.len], sum);
    const c = util.fold(sum);
    pkt[42] = @truncate(c >> 8);
    pkt[43] = @truncate(c);
    iface.ethSend(f, dst_mac, 0x86dd, pkt[0 .. 40 + body.len]);
}

pub fn solicit(f: *iface.Iface, target: addr.Addr) void {
    // NS to the target's solicited-node multicast.
    var body: [32]u8 = @splat(0);
    body[0] = 135; // neighbor solicitation
    @memcpy(body[8..24], &target);
    body[24] = 1; // option: source link-layer address
    body[25] = 1;
    @memcpy(body[26..32], &f.mac);
    var dst: addr.Addr = @splat(0);
    dst[0] = 0xff;
    dst[1] = 0x02;
    dst[11] = 0x01;
    dst[12] = 0xff;
    @memcpy(dst[13..16], target[13..16]);
    const dmac: [6]u8 = .{ 0x33, 0x33, 0xff, target[13], target[14], target[15] };
    icmp6Send(f, dst, &dmac, &body);
}

pub var ping_replies: u64 = 0;
var ping_seq: u16 = 0;

pub fn icmp6Input(f: *iface.Iface, src: addr.Addr, src_mac: [6]u8, body: []const u8) void {
    if (body.len < 8) return;
    switch (body[0]) {
        136 => { // neighbor advertisement: learn the target's link address
            if (body.len < 24) return;
            var target: addr.Addr = undefined;
            @memcpy(&target, body[8..24]);
            var off: usize = 24;
            while (off + 8 <= body.len) {
                if (body[off] == 2 and body[off + 1] == 1) {
                    iface.neighPut(f, target, body[off + 2 ..][0..6].*);
                    return;
                }
                if (body[off + 1] == 0) return;
                off += @as(usize, body[off + 1]) * 8;
            }
        },
        135 => { // neighbor solicitation for us -> advertise to the asker
            if (body.len < 24 or !f.hasIp6()) return;
            var target: addr.Addr = undefined;
            @memcpy(&target, body[8..24]);
            if (!addr.eq(target, f.ip6)) return;
            iface.neighPut(f, src, src_mac);
            var na: [32]u8 = @splat(0);
            na[0] = 136;
            na[4] = 0x60; // solicited + override
            @memcpy(na[8..24], &f.ip6);
            na[24] = 2; // option: target link-layer address
            na[25] = 1;
            @memcpy(na[26..32], &f.mac);
            icmp6Send(f, src, &src_mac, &na);
        },
        129 => ping_replies += 1, // echo reply
        128 => { // echo request -> reply
            var rep: [64]u8 = undefined;
            const n = @min(body.len, 64);
            @memcpy(rep[0..n], body[0..n]);
            rep[0] = 129;
            rep[2] = 0;
            rep[3] = 0;
            ip.send6(null, src, 58, 64, rep[0..n], true);
        },
        else => {},
    }
}

pub fn ping6(dst: addr.Addr) void {
    var body: [16]u8 = @splat(0);
    body[0] = 128;
    util.pbe16(body[4..6], 0x6d73); // id "ms"
    ping_seq +%= 1;
    util.pbe16(body[6..8], ping_seq);
    @memcpy(body[8..16], "mossping");
    if (dhcp.isLocalAddr(dst)) {
        ping_replies += 1; // pinging yourself always works
        return;
    }
    ip.send6(null, dst, 58, 64, &body, true);
}

pub fn ping4(to: u32) void {
    var b: [16]u8 = undefined;
    b[0] = 8;
    b[1] = 0;
    b[2] = 0;
    b[3] = 0;
    util.pbe16(b[4..6], 0x6d73);
    ping_seq +%= 1;
    util.pbe16(b[6..8], ping_seq);
    @memcpy(b[8..16], "mossping");
    const ic = util.csum(b[0..16], 0);
    b[2] = @truncate(ic >> 8);
    b[3] = @truncate(ic);
    if (dhcp.isLocalAddr(addr.v4Addr(to))) {
        ping_replies += 1;
        return;
    }
    ip.send4(null, to, 1, &b);
}
