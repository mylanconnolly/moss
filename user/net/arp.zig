//! ARP: who has this v4 address on the link.
//! Part of the network service (`../net.zig`).

const addr = @import("addr.zig");
const iface = @import("iface.zig");
const util = @import("util.zig");

pub fn arpInput(f: *iface.Iface, p: []const u8) void {
    if (p.len < 28) return;
    const op = (@as(u16, p[6]) << 8) | p[7];
    const spa = util.be32(p[14..18]);
    // Whoever speaks is learned (a reply to us, a request from a peer).
    if (spa != 0) iface.neighPut(f, addr.v4Addr(spa), p[8..14].*);
    if (op == 1 and f.ip4 != 0 and util.be32(p[24..28]) == f.ip4) {
        var reply: [28]u8 = undefined;
        fill(f, &reply, 2, p[8..14], spa);
        iface.ethSend(f, p[8..14], 0x0806, &reply);
    }
}

fn fill(f: *iface.Iface, p: *[28]u8, op: u16, target_mac: []const u8, target_ip: u32) void {
    p[0] = 0;
    p[1] = 1;
    p[2] = 0x08;
    p[3] = 0;
    p[4] = 6;
    p[5] = 4;
    p[6] = @truncate(op >> 8);
    p[7] = @truncate(op);
    @memcpy(p[8..14], &f.mac);
    util.pbe32(p[14..18], f.ip4);
    @memcpy(p[18..24], target_mac);
    util.pbe32(p[24..28], target_ip);
}

pub fn request(f: *iface.Iface, who: u32) void {
    var req: [28]u8 = undefined;
    const zero_mac = [_]u8{0} ** 6;
    fill(f, &req, 1, &zero_mac, who);
    const bcast = [_]u8{0xff} ** 6;
    iface.ethSend(f, &bcast, 0x0806, &req);
}
