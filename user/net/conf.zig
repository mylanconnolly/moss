//! Settings: what the settings file and the persisted file say, and putting a configuration into effect on an interface.
//! Part of the network service (`../net.zig`).

const std = @import("std");
const shared = @import("shared");
const usys = @import("../usys.zig");
const fsc = @import("../fsclient.zig");
const boot = @import("../boot.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const addr = @import("addr.zig");
const dhcp = @import("dhcp.zig");
const iface = @import("iface.zig");
const resolver = @import("resolver.zig");
const serve = @import("serve.zig");
const util = @import("util.zig");

// The unit's settings file, given as bytes from the archive, and the
// persisted one (`conf/app/net.msh`, what Settings writes) read over the
// `conf` view when there is one — the persisted file's entries win:
//
//   { resolvers: [addr, …]
//     private_address: true
//     interfaces: [ { mac: "52:54:00:12:34:56", mode: dhcp,
//                     private_address: true }
//                   { mac: "…", mode: static, address: "10.0.3.15/24",
//                     gateway: "10.0.3.2", address6: "fdcc::5/64",
//                     gateway6: "fdcc::1", resolvers: [addr, …] } ] }
//
// Interfaces are keyed by MAC, the one identity a NIC keeps across
// boots and slot order. One not listed gets the mode's default.
//
// `resolver: quad9` (or `cloudflare-malware`, `dhcp`, `custom`) chooses
// whose resolvers name resolution asks: a filtering preset's, the
// leases', or the `resolvers` list alone. No `resolver` key is the old
// way, `auto`: the list first, then the leases'. Any explicit choice is
// asked alone — a filtering resolver that does not answer is not stood
// in for by the network's (that would quietly drop the protection);
// names fail, and the log and `net-resolver` say which resolvers were
// asked. Settings writes it; `resolver_set` changes it live.
//
// `private_address: true` — on one interface, or at the top for every
// interface that does not say — puts a made-up address on the wire, a
// new one each boot, so the network cannot recognise the machine by
// its card. The card's own address stays what settings are keyed by
// and what status reports; it is never sent. Off unless asked for: a
// stable address is what a lease reservation or a server wants.

pub var conf_private_default = false;

const IfaceConf = struct {
    used: bool = false,
    private: ?bool = null,
    mac: [6]u8 = @splat(0),
    cfg: shared.IfaceConfig = .{},
};
var conf_ifaces: [iface.max_ifaces]IfaceConf = @splat(.{});
var conf_resolvers: [resolver.max_resolvers]addr.Addr = undefined;
var conf_n_resolvers: usize = 0;
pub var conf_choice: shared.ResolverChoice = .auto;

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

fn parseMac(text: []const u8, out: *[6]u8) bool {
    if (text.len != 17) return false;
    for (0..6) |i| {
        if (i > 0 and text[i * 3 - 1] != ':') return false;
        out[i] = std.fmt.parseInt(u8, text[i * 3 .. i * 3 + 2], 16) catch return false;
    }
    return true;
}

/// "a.b.c.d/nn" or "x::y/nn" (a missing prefix means /24 or /64).
fn parsePrefixed(text: []const u8, out: *addr.Addr, prefix: *u8) bool {
    const slash = std.mem.indexOfScalar(u8, text, '/');
    const words = shared.parseAddr(if (slash) |i| text[0..i] else text) orelse return false;
    out.* = addr.fromWords(words[0], words[1]);
    const v4 = addr.isV4Mapped(out.*);
    prefix.* = if (slash) |i| (std.fmt.parseInt(u8, text[i + 1 ..], 10) catch return false) else (if (v4) 24 else 64);
    if (prefix.* > (if (v4) @as(u8, 32) else 128)) return false;
    return true;
}

pub fn readSettings(text: []const u8) void {
    if (text.len == 0) return;
    var scratch: [24 << 10]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    var ctx: u8 = 0;
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&ctx), .call = noHost });
    const v = it.parseData(text) catch return;
    if (v != .record) return;
    if (v.record.get("resolvers")) |list| if (list == .list) {
        conf_n_resolvers = 0;
        for (list.list) |item| {
            if (item != .str or conf_n_resolvers == resolver.max_resolvers) continue;
            const words = shared.parseAddr(item.str) orelse continue;
            conf_resolvers[conf_n_resolvers] = addr.fromWords(words[0], words[1]);
            conf_n_resolvers += 1;
        }
    };
    if (v.record.get("resolver")) |rv| if (rv == .str) {
        if (shared.ResolverChoice.fromWord(rv.str)) |c| {
            conf_choice = c;
        } else util.warnf("netsvc: resolver: \"{s}\" is not a choice (dhcp, custom, quad9, cloudflare-malware); the choice before it stands", .{rv.str});
    };
    if (v.record.get("private_address")) |pv| if (pv == .bool) {
        conf_private_default = pv.bool;
    };
    const ifs = v.record.get("interfaces") orelse return;
    if (ifs != .list) return;
    for (ifs.list) |item| {
        if (item != .record) continue;
        const r = item.record;
        var entry: IfaceConf = .{ .used = true };
        const macv = r.get("mac") orelse continue;
        if (macv != .str or !parseMac(macv.str, &entry.mac)) continue;
        const modev = r.get("mode") orelse continue;
        if (modev != .str) continue;
        entry.cfg.mode = std.meta.stringToEnum(shared.IfaceMode, modev.str) orelse continue;
        if (r.get("private_address")) |pv| if (pv == .bool) {
            entry.private = pv.bool;
        };
        var a: addr.Addr = undefined;
        var p: u8 = 0;
        if (r.get("address")) |av| if (av == .str and parsePrefixed(av.str, &a, &p) and addr.isV4Mapped(a)) {
            entry.cfg.ip4 = addr.v4Of(a);
            entry.cfg.prefix4 = p;
        };
        if (r.get("gateway")) |gv| if (gv == .str) if (shared.parseAddr(gv.str)) |w| {
            const g = addr.fromWords(w[0], w[1]);
            if (addr.isV4Mapped(g)) entry.cfg.gw4 = addr.v4Of(g);
        };
        if (r.get("address6")) |av| if (av == .str and parsePrefixed(av.str, &a, &p) and !addr.isV4Mapped(a)) {
            entry.cfg.ip6 = a;
            entry.cfg.prefix6 = p;
        };
        if (r.get("gateway6")) |gv| if (gv == .str) if (shared.parseAddr(gv.str)) |w| {
            const g = addr.fromWords(w[0], w[1]);
            if (!addr.isV4Mapped(g)) entry.cfg.gw6 = g;
        };
        if (r.get("resolvers")) |list| if (list == .list) {
            for (list.list) |rv| {
                if (rv != .str or entry.cfg.n_resolvers == 4) continue;
                const w = shared.parseAddr(rv.str) orelse continue;
                entry.cfg.resolvers[entry.cfg.n_resolvers] = addr.fromWords(w[0], w[1]);
                entry.cfg.n_resolvers += 1;
            }
        };
        // The persisted file's entry for a MAC replaces the archive's.
        var slot: usize = iface.max_ifaces;
        for (conf_ifaces, 0..) |c, i| if (c.used and std.mem.eql(u8, &c.mac, &entry.mac)) {
            slot = i;
        };
        if (slot == iface.max_ifaces) for (conf_ifaces, 0..) |c, i| if (!c.used) {
            slot = i;
            break;
        };
        if (slot < iface.max_ifaces) conf_ifaces[slot] = entry;
    }
}

/// The view of the system settings (`conf/app`), when the unit has one.
var conf_view: u64 = 0;
var conf_buf: [*]u8 = undefined;

/// `conf/app/net.msh` through the `conf` view, when the unit has one,
/// and the saved wireless networks beside it.
pub fn readPersisted(setup: *const boot.Setup) void {
    const view = setup.cap(.conf);
    if (view == 0) return;
    const ab = fsc.attachBuf(view);
    if (ab.va == 0) return;
    conf_view = view;
    conf_buf = @ptrFromInt(ab.va);
    var text: [4096]u8 = undefined;
    if (fsc.readWhole(view, conf_buf, "net.msh", &text)) |t| {
        readSettings(t);
        util.logf("netsvc: settings read from conf/app/net.msh", .{});
    }
    if (iface.wireless() != null) _ = readWifi();
}

/// The saved wireless networks (`conf/app/wifi.msh`), into the card's
/// list: how many, or null when this service has no view of them. No
/// file is no networks.
pub fn readWifi() ?usize {
    const wifi = @import("../nic.zig").wifi;
    if (conf_view == 0) return null;
    var text: [mosslib.wifinets.max_text]u8 = undefined;
    defer std.crypto.secureZero(u8, &text);
    defer std.crypto.secureZero(u8, conf_buf[0..4096]);
    const t = fsc.readWhole(conf_view, conf_buf, "wifi.msh", &text) orelse "";
    if (mosslib.wifinets.parse(t, &wifi.saved) == null) {
        util.logf("netsvc: conf/app/wifi.msh is not a list of networks; none is joined from it", .{});
        return 0;
    }
    wifi.look_at_ms = 0;
    if (wifi.saved.n != 0) util.logf("netsvc: {d} saved wireless network(s) read from conf/app/wifi.msh", .{wifi.saved.n});
    return wifi.saved.n;
}

pub fn confFor(mac: [6]u8) ?*const IfaceConf {
    for (&conf_ifaces) |*c| if (c.used and std.mem.eql(u8, &c.mac, &mac)) return c;
    return null;
}

/// Apply the boot settings (or the mode's defaults) to a NIC once its
/// MAC is known.
pub fn configureAtBoot(f: *iface.Iface) void {
    if (confFor(f.hw_mac)) |c| {
        applyConfig(f, c.cfg);
        return;
    }
    var cfg: shared.IfaceConfig = .{};
    if (f.index == 0 and iface.cluster_node != 0) {
        // The cluster segment: the node's fixed address, for the fabric.
        cfg = .{ .mode = .static, .ip4 = shared.nodeIp4(iface.cluster_node), .prefix4 = 24, .ip6 = addr.fromWords(0xfdcc_0000_0000_0000, iface.cluster_node), .prefix6 = 64 };
        f.bcast_delivery = true;
    } else if (f.kind != .net) {
        // A real card on a real network: a lease, and nothing assumed.
        cfg = .{ .mode = .dhcp };
    } else if (f.index == 0) {
        // Slirp serves DHCP (and hands out 10.0.2.15 first); the v6 side
        // stays static — no router advertisements are read yet.
        cfg = .{ .mode = .dhcp, .ip6 = addr.fromWords(shared.net_own_ip6[0], shared.net_own_ip6[1]), .prefix6 = 64, .gw6 = addr.fromWords(shared.net_gw_ip6[0], shared.net_gw_ip6[1]) };
    } else {
        // Any further NIC, in either mode, asks for a lease: a cluster
        // node's second NIC on a user network is how the desktop reaches
        // out (it came up `off` before 2026-09-17, and Settings showed it).
        cfg = .{ .mode = .dhcp };
    }
    applyConfig(f, cfg);
}

/// Put a configuration into effect: addresses, gateways, resolvers; the
/// neighbour cache starts over (the segment may be a different one).
fn applyConfig(f: *iface.Iface, cfg: shared.IfaceConfig) void {
    f.mode = cfg.mode;
    f.neigh = @splat(.{});
    f.n_resolvers = 0;
    f.n_time_servers = 0;
    f.dhcp = .{};
    switch (cfg.mode) {
        .off, .dhcp => {
            f.up = false;
            f.ip4 = 0;
            f.prefix4 = 0;
            f.gw4 = 0;
            // A static v6 address may ride beside a DHCP v4 one.
            f.ip6 = if (cfg.mode == .dhcp) cfg.ip6 else @splat(0);
            f.prefix6 = cfg.prefix6;
            f.gw6 = if (cfg.mode == .dhcp) cfg.gw6 else @splat(0);
            if (cfg.mode == .dhcp) {
                f.up = f.hasIp6();
                dhcp.start(f);
            }
        },
        .static => {
            f.ip4 = cfg.ip4;
            f.prefix4 = cfg.prefix4;
            f.gw4 = cfg.gw4;
            f.ip6 = cfg.ip6;
            f.prefix6 = cfg.prefix6;
            f.gw6 = cfg.gw6;
            for (0..cfg.n_resolvers) |i| {
                f.resolvers[f.n_resolvers] = cfg.resolvers[i];
                f.n_resolvers += 1;
            }
            f.up = f.ip4 != 0 or f.hasIp6();
        },
    }
    rebuildResolvers();
    var nb: [8]u8 = undefined;
    var ab: [48]u8 = undefined;
    var gb: [48]u8 = undefined;
    if (f.mode == .dhcp and f.ip4 == 0) {
        util.logf("netsvc: {s} dhcp, asking for a lease", .{f.name(&nb)});
    } else {
        util.logf("netsvc: {s} {s} {s}/{d} via {s}", .{ f.name(&nb), @tagName(f.mode), if (f.up) shared.formatAddr(&ab, addrWords(addr.v4Addr(f.ip4))) else "down", f.prefix4, if (f.gw4 != 0) shared.formatAddr(&gb, addrWords(addr.v4Addr(f.gw4))) else "-" });
    }
}

pub fn addrWords(a: addr.Addr) [2]u64 {
    return .{ std.mem.readInt(u64, a[0..8], .big), std.mem.readInt(u64, a[8..16], .big) };
}

/// The resolvers the stack asks, in order, by the choice: a preset's
/// alone; the settings' list alone (`custom`); the interfaces' alone (a
/// lease's, a static entry's: `dhcp`); or, with no choice made
/// (`auto`), the settings' list then the interfaces' — deduplicated, at
/// most four.
pub fn rebuildResolvers() void {
    resolver.n_resolvers = 0;
    resolver.resolver_silent_until = @splat(0);
    if (shared.resolverPreset(conf_choice)) |p| {
        for (p.addrs) |text| if (shared.parseAddr(text)) |w| addResolver(addr.fromWords(w[0], w[1]));
        return;
    }
    if (conf_choice == .auto or conf_choice == .custom) for (conf_resolvers[0..conf_n_resolvers]) |r| addResolver(r);
    if (conf_choice == .custom) return;
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (!f.up) continue;
        for (f.resolvers[0..f.n_resolvers]) |r| addResolver(r);
    }
}

/// One line: what is chosen and who is asked.
pub fn logChoice(why: []const u8) void {
    var line: [200]u8 = undefined;
    var pos: usize = 0;
    for (resolver.resolvers[0..resolver.n_resolvers]) |r| {
        var ab: [48]u8 = undefined;
        const t = shared.formatAddr(&ab, addrWords(r));
        if (pos + t.len + 1 > line.len) break;
        line[pos] = ' ';
        @memcpy(line[pos + 1 .. pos + 1 + t.len], t);
        pos += 1 + t.len;
    }
    const alone = conf_choice != .auto;
    util.logf("netsvc: resolver choice {s} ({s}):{s}{s}", .{ conf_choice.word(), why, if (pos == 0) " none yet" else line[0..pos], if (alone) "; asked alone, no other stands in" else "" });
}

pub fn opResolverStatus(v: *serve.NetView) shared.NetResp {
    if (v.buf == 0) return serve.nerr(.bad);
    var st: shared.ResolverStatus = .{ .choice = conf_choice, .n_custom = @intCast(conf_n_resolvers), .n_active = @intCast(resolver.n_resolvers) };
    for (conf_resolvers[0..conf_n_resolvers], 0..) |r, i| st.custom[i] = r;
    for (resolver.resolvers[0..resolver.n_resolvers], 0..) |r, i| st.active[i] = r;
    st.encode(@ptrFromInt(v.buf));
    return .ok;
}

/// The administrator's choice, live: the lookups in flight finish on
/// the resolvers they began with; the cache is emptied, so no answer
/// from the resolver before outlives the change.
pub fn opResolverSet(v: *serve.NetView) shared.NetResp {
    if (!v.control) return serve.nerr(.denied);
    if (v.buf == 0) return serve.nerr(.bad);
    const st = shared.ResolverStatus.decode(@ptrFromInt(v.buf)) orelse return serve.nerr(.bad);
    if (st.choice == .custom and st.n_custom == 0) return serve.nerr(.bad);
    conf_choice = st.choice;
    if (st.choice == .custom or st.choice == .auto) {
        conf_n_resolvers = 0;
        for (st.custom[0..st.n_custom]) |r| {
            if (addr.isZero(r)) continue;
            conf_resolvers[conf_n_resolvers] = r;
            conf_n_resolvers += 1;
        }
    }
    rebuildResolvers();
    resolver.cacheClear();
    logChoice("set by an administrator");
    return .ok;
}

fn addResolver(r: addr.Addr) void {
    if (resolver.n_resolvers == resolver.max_resolvers) return;
    for (resolver.resolvers[0..resolver.n_resolvers]) |have| if (addr.eq(have, r)) return;
    resolver.resolvers[resolver.n_resolvers] = r;
    resolver.n_resolvers += 1;
}

/// What an interface looks like to a status reader.
fn statusOf(f: *iface.Iface) shared.IfaceStatus {
    var st: shared.IfaceStatus = .{ .mac = f.hw_mac, .mode = f.mode, .prefix4 = f.prefix4, .prefix6 = f.prefix6, .ip4 = f.ip4, .gw4 = f.gw4, .ip6 = f.ip6, .gw6 = f.gw6, .rx_frames = f.nic.counters().rx_frames, .tx_frames = f.nic.counters().tx_frames };
    var nb: [8]u8 = undefined;
    const name = f.name(&nb);
    @memcpy(st.name[0..name.len], name);
    if (f.nic.link()) st.flags = shared.IfaceStatus.flag_link; // virtio-net has no link state; it is up when driven
    if (f.up) st.flags |= shared.IfaceStatus.flag_up;
    if (f.gw4 != 0) st.flags |= shared.IfaceStatus.flag_gw4;
    if (f.hasIp6()) st.flags |= shared.IfaceStatus.flag_ip6;
    if (f.hasGw6()) st.flags |= shared.IfaceStatus.flag_gw6;
    st.n_resolvers = @intCast(f.n_resolvers);
    for (0..f.n_resolvers) |i| st.resolvers[i] = f.resolvers[i];
    st.dhcp_state = @intFromEnum(f.dhcp.state);
    st.lease_s = dhcp.leaseLeft(f);
    if (f.mode == .dhcp and f.up) {
        st.n_time_servers = f.n_time_servers;
        st.time_servers = f.time_servers;
    }
    if (f.mode == .dhcp and f.up and f.ip4 != 0) st.flags |= shared.IfaceStatus.flag_leased;
    return st;
}

pub fn opIfaceStatus(v: *serve.NetView, index: u64) shared.NetResp {
    const f = dhcp.ifaceAt(index) orelse return serve.nerr(.bad);
    if (v.buf == 0) return serve.nerr(.bad);
    const out: *[shared.IfaceStatus.size]u8 = @ptrFromInt(v.buf);
    statusOf(f).encode(out);
    return .ok;
}

pub fn opIfaceWatch(v: *serve.NetView, bell: u64) shared.NetResp {
    if (bell == 0) return serve.nerr(.bad);
    if (v.iface_bell != 0) _ = usys.capDrop(v.iface_bell);
    v.iface_bell = bell;
    return .ok;
}

pub fn opIfaceConfigure(v: *serve.NetView, index: u64) shared.NetResp {
    if (!v.control) return serve.nerr(.denied);
    const f = dhcp.ifaceAt(index) orelse return serve.nerr(.bad);
    if (v.buf == 0) return serve.nerr(.bad);
    const in: *const [shared.IfaceConfig.size]u8 = @ptrFromInt(v.buf);
    const cfg = shared.IfaceConfig.decode(in) orelse return serve.nerr(.bad);
    if (cfg.mode == .static and cfg.ip4 == 0 and addr.isZero(cfg.ip6)) return serve.nerr(.bad);
    applyConfig(f, cfg);
    // Ask for the gateways now, so the first packet finds them known.
    if (f.up and !f.bcast_delivery) {
        if (f.gw4 != 0) _ = iface.nextHopMac(f, addr.v4Addr(f.gw4));
        if (f.hasGw6()) _ = iface.nextHopMac(f, f.gw6);
    }
    return .ok;
}
