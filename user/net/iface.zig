//! Interfaces: the cards this service drives, each one's addresses and neighbour cache, and frames to and from the card.
//! Part of the network service (`../net.zig`).

const std = @import("std");
const shared = @import("shared");
const usys = @import("../usys.zig");
const Nic = @import("../nic.zig").Nic;
const boot = @import("../boot.zig");
const addr = @import("addr.zig");
const arp = @import("arp.zig");
const dhcp = @import("dhcp.zig");
const ip = @import("ip.zig");
const ndp = @import("ndp.zig");
const resolver = @import("resolver.zig");
const serve = @import("serve.zig");
const tcp = @import("tcp.zig");
const util = @import("util.zig");

// One NIC each: its virtio queues, its MAC, its addresses and gateways,
// a neighbour cache, and counters. Slirp mode (node 0) addresses the
// first NIC 10.0.2.15/24 via 10.0.2.2 and fec0::15/64 via fec0::2 unless
// the settings say otherwise; cluster mode (node N) is 10.77.0.N / fdcc::N
// with every peer on-link, delivered to the broadcast MAC (no neighbour
// discovery on that private segment). Further NICs are off until
// configured (DHCP, next).

pub const max_ifaces = 4;
const max_neigh = 8;
pub const loop6: addr.Addr = blk: {
    var a: addr.Addr = @splat(0);
    a[15] = 1;
    break :blk a;
};

/// `asked_ms` -1: never asked — the clock is small at boot, so "zero
/// milliseconds ago" must not read as "just asked".
const Neigh = struct { used: bool = false, ip: addr.Addr = @splat(0), mac: [6]u8 = @splat(0), asked_ms: i64 = -1, valid: bool = false };

pub const Iface = struct {
    used: bool = false,
    index: u8 = 0,
    // The device.
    dev_h: u64 = 0,
    kind: shared.DeviceKind = .net,
    nic: Nic = undefined,
    /// The address on the wire.
    mac: [6]u8 = @splat(0),
    /// The card's own: what settings are keyed by and status reports.
    /// The same as `mac` unless a private address was asked for.
    hw_mac: [6]u8 = @splat(0),
    /// What the views watching the interfaces were last told of.
    told: u64 = 0,
    // Addressing.
    mode: shared.IfaceMode = .off,
    up: bool = false,
    ip4: u32 = 0,
    prefix4: u8 = 0,
    gw4: u32 = 0,
    ip6: addr.Addr = @splat(0),
    prefix6: u8 = 0,
    gw6: addr.Addr = @splat(0),
    bcast_delivery: bool = false,
    resolvers: [resolver.max_resolvers]addr.Addr = undefined,
    n_resolvers: usize = 0,
    /// The time servers the lease names (DHCP option 42).
    time_servers: [2]u32 = @splat(0),
    n_time_servers: u8 = 0,
    neigh: [max_neigh]Neigh = @splat(.{}),
    next_neigh: usize = 0,
    dhcp: dhcp.Dhcp = .{},

    pub fn hasIp6(f: *const Iface) bool {
        return !addr.isZero(f.ip6);
    }
    pub fn hasGw6(f: *const Iface) bool {
        return !addr.isZero(f.gw6);
    }
    pub fn name(f: *const Iface, out: *[8]u8) []const u8 {
        return std.fmt.bufPrint(out, "net{d}", .{f.index}) catch "net?";
    }
};

pub var ifaces: [max_ifaces]Iface = @splat(.{});
pub var n_ifaces: usize = 0;
pub var cluster_node: u64 = 0;

fn neighFind(f: *Iface, who: addr.Addr) ?*Neigh {
    for (&f.neigh) |*n| if (n.used and addr.eq(n.ip, who)) return n;
    return null;
}

pub fn neighPut(f: *Iface, who: addr.Addr, mac: [6]u8) void {
    const n = neighFind(f, who) orelse blk: {
        const slot = &f.neigh[f.next_neigh];
        f.next_neigh = (f.next_neigh + 1) % max_neigh;
        slot.* = .{ .used = true, .ip = who };
        break :blk slot;
    };
    n.mac = mac;
    n.valid = true;
}

/// The MAC a next hop is reached at: the broadcast address on a
/// broadcast-delivery segment, a cached neighbour, or — asked for now
/// (ARP or neighbour solicitation, at most twice a second) — nothing
/// yet: the frame is dropped and the protocol above retries.
pub fn nextHopMac(f: *Iface, hop: addr.Addr) ?[6]u8 {
    if (f.bcast_delivery) return @splat(0xff);
    if (!addr.isV4Mapped(hop) and hop[0] == 0xff) return .{ 0x33, 0x33, hop[12], hop[13], hop[14], hop[15] };
    if (addr.isV4Mapped(hop) and addr.v4Of(hop) == 0xffff_ffff) return @splat(0xff);
    const n = neighFind(f, hop) orelse blk: {
        const slot = &f.neigh[f.next_neigh];
        f.next_neigh = (f.next_neigh + 1) % max_neigh;
        slot.* = .{ .used = true, .ip = hop };
        break :blk slot;
    };
    if (n.valid) return n.mac;
    const now = resolver.nowMs();
    if (n.asked_ms < 0 or now - n.asked_ms >= 500) {
        n.asked_ms = now;
        if (addr.isV4Mapped(hop)) arp.request(f, addr.v4Of(hop)) else ndp.solicit(f, hop);
    }
    return null;
}

// Everything about the device is in `nic.zig`; from here down the
// service names no hardware.

pub var irq_notif: u64 = 0;

pub const bit_irq: u64 = 1;
pub const bit_tick: u64 = 2;

fn wireTx(f: *Iface, frame: []const u8) bool {
    return f.nic.send(frame);
}

pub fn netTick() void {
    for (ifaces[0..n_ifaces]) |*f| {
        f.nic.poll(f, etherInput);
    }
    // A full TX ring leaves TCP data queued, rather than in flight. Retry
    // after completions even when no ACK arrives to kick tcpOutput.
    for (&tcp.socks) |*s| {
        if (s.used) tcp.output(s);
    }
    tcp.retransmitScan();
    resolver.lookupScan();
    dhcp.dhcpScan();
    scan();
}

/// Tell the views watching the interfaces when one has changed: its
/// address, whether it has one, its link.
fn scan() void {
    var changed = false;
    for (ifaces[0..n_ifaces]) |*f| {
        const now: u64 = (@as(u64, f.ip4) << 8) | (@as(u64, @intFromBool(f.up)) << 1) | @intFromBool(f.nic.link());
        if (now != f.told) changed = true;
        // A wireless link that went may come back as another network:
        // the lease was the old one's.
        if (f.kind == .sdio and f.told & 1 != 0 and now & 1 == 0) dhcp.linkGone(f);
        // A cable that is back is most likely back in the same
        // network: the lease is kept and asked about.
        if (f.kind != .sdio and f.told & 1 == 0 and now & 1 != 0 and f.up) dhcp.linkBack(f);
        f.told = now;
    }
    if (!changed) return;
    for (&serve.views) |*v| {
        if (v.used and v.iface_bell != 0) _ = usys.notifySignal(v.iface_bell, 1);
    }
}

/// One doorbell for every NIC: whichever raised it, all are drained.
///
/// A card whose next interrupt waits to be let through (the Pi's, a
/// call to RP1's driver and a system call each time) is not let
/// through at once. While frames keep coming they are taken straight
/// from its ring: an interrupt for each cost more than the frame did
/// (5 900 wakes for 8 192 frames, 15 microseconds a wake and most of
/// the service's time; Pi 5, 2026-12-04). The card is let through
/// again when nothing has come for `linger_gap_us`, or after
/// `linger_max_us` so that clients and the clock are not kept waiting.
/// The card is quieted before each look at its ring, so a frame that
/// comes after the last look still has its interrupt raised when the
/// card is let through.
const linger_gap_us = 30;
const linger_max_us = 500;

pub fn irqDrain() void {
    for (ifaces[0..n_ifaces]) |*f| {
        f.nic.ack();
    }
    netTick();
    var lingers = false;
    for (ifaces[0..n_ifaces]) |*f| {
        if (f.nic.rearms()) lingers = true;
    }
    if (!lingers) return;
    const per_us = @max(usys.cycleHz() / 1_000_000, 1);
    const began = usys.cycles();
    var last = began;
    while (true) {
        var any = false;
        for (ifaces[0..n_ifaces]) |*f| {
            if (!f.nic.waiting()) continue;
            any = true;
            f.nic.quietAgain();
            f.nic.poll(f, etherInput);
        }
        const now = usys.cycles();
        if (any) last = now;
        if (now -% last > linger_gap_us * per_us or now -% began > linger_max_us * per_us) break;
    }
    for (ifaces[0..n_ifaces]) |*f| {
        f.nic.rearm();
    }
}

fn etherInput(f: *Iface, frame: []const u8) void {
    if (frame.len < 14) return;
    const ethertype = (@as(u16, frame[12]) << 8) | frame[13];
    switch (ethertype) {
        0x0806 => arp.arpInput(f, frame[14..]),
        0x0800 => ip.ip4Input(f, frame[14..]),
        0x86dd => ip.ip6Input(f, frame[14..]),
        else => {},
    }
}

pub fn ethSend(f: *Iface, dst_mac: []const u8, ethertype: u16, payload: []const u8) void {
    _ = tryEthSend(f, dst_mac, ethertype, payload);
}

pub fn tryEthSend(f: *Iface, dst_mac: []const u8, ethertype: u16, payload: []const u8) bool {
    var frame: [14 + 40 + tcp.seg_max + 4]u8 = undefined;
    @memcpy(frame[0..6], dst_mac);
    @memcpy(frame[6..12], &f.mac);
    frame[12] = @truncate(ethertype >> 8);
    frame[13] = @truncate(ethertype);
    @memcpy(frame[14 .. 14 + payload.len], payload);
    return wireTx(f, frame[0 .. 14 + payload.len]);
}

/// The boot handshake: whoever spawned us hands over the devices — one
/// per NIC, `device: net` with an index; a machine with one NIC has one.
pub fn takeDevices(setup: *const boot.Setup) void {
    for (0..max_ifaces) |i| {
        const h = setup.deviceAt(.net, i);
        if (h == 0) continue;
        ifaces[n_ifaces] = .{ .used = true, .index = @intCast(n_ifaces), .dev_h = h };
        n_ifaces += 1;
    }
    // A board's own Ethernet (the Raspberry Pi 5's), with what its
    // driver needs beside the device.
    const gem = setup.device(.gem);
    if (gem != 0 and n_ifaces < max_ifaces) {
        ifaces[n_ifaces] = .{ .used = true, .index = @intCast(n_ifaces), .dev_h = gem, .kind = .gem };
        n_ifaces += 1;
    }
    nic_aux = .{ .log = util.glog, .bus = setup.cap(.bus), .pin = setup.cap(.pin) };
    // A board's Wi-Fi (the Raspberry Pi 5's): the SD controller its
    // chip is on, with the chip's pins after the Ethernet's one.
    const sdio = setup.device(.sdio);
    if (sdio != 0 and n_ifaces < max_ifaces) {
        ifaces[n_ifaces] = .{ .used = true, .index = @intCast(n_ifaces), .dev_h = sdio, .kind = .sdio };
        n_ifaces += 1;
        for (&nic_aux.wifi_pins, 1..) |*p, i| p.* = setup.capAt(.pin, i);
    }
    if (n_ifaces == 0) usys.exit(169);
}

pub var nic_aux: @import("../nic.zig").Aux = .{};

/// The wireless interface, when the service drives one.
pub fn wireless() ?*Iface {
    for (ifaces[0..n_ifaces]) |*f| if (f.kind == .sdio) return f;
    return null;
}
