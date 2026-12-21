//! The service: network views (who may reach what), and the loop that answers their requests.
//! Part of the network service (`../net.zig`).

const std = @import("std");
const shared = @import("shared");
const usys = @import("../usys.zig");
const Nic = @import("../nic.zig").Nic;
const addr = @import("addr.zig");
const conf = @import("conf.zig");
const dhcp = @import("dhcp.zig");
const iface = @import("iface.zig");
const ndp = @import("ndp.zig");
const resolver = @import("resolver.zig");
const tcp = @import("tcp.zig");
const nic = @import("../nic.zig");
const udp = @import("udp.zig");
const util = @import("util.zig");
const hubclient = @import("../hubclient.zig");
const mosslib = @import("mosslib");

/// Views: the system's units that hold the network, and one for each
/// program of each session that does (a view per holder, see opDerive).
const max_views = 64;
pub const NetView = struct {
    used: bool = false,
    filtered: bool = false,
    /// The control view (badge control_badge): may configure interfaces.
    control: bool = false,
    allow: addr.Addr = @splat(0),
    allow_port: u16 = 0,
    buf: u64 = 0,
    /// Signaled when an interface changes (`iface_watch`).
    iface_bell: u64 = 0,
};
/// The last view slot is the control endpoint, minted at start and
/// handed to the supervisor with `ready`.
pub const control_badge: u64 = max_views - 1;

pub var views: [max_views]NetView = @splat(.{});
var serve_a: u64 = 0;

// ------------------------------------------------------------ machine notices
//
// Whether the machine is connected is this service's to know, so it is
// this service that says so on the machine's notice hub, through the
// end its unit file gives it (`hubpost`): "Connected" when some
// interface has its link and an address (for everyone, going by itself
// after two minutes) and "The network is lost" when none has any more
// (staying until it is back), one notice by its key, `net`, the second
// replacing the first and the first the second. A change is said once it
// has held two seconds (lib/hub.zig `Presence`). Never a passphrase or
// a key: the network's name, the interface and its address.

pub var hub_end: hubclient.End = .{ .pages = 1 };
var presence: mosslib.hub.Presence = .{};

fn connectedIface() ?*iface.Iface {
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (f.up and f.ip4 != 0 and f.nic.link()) return f;
    }
    return null;
}

fn tellPresence() void {
    if (hub_end.chan == 0) return;
    const f = connectedIface();
    const say = presence.update(f != null, usys.nowMs());
    if (say == .nothing) return;
    var body_b: [mosslib.notice.max_body]u8 = undefined;
    var nb: [8]u8 = undefined;
    var ab: [40]u8 = undefined;
    var fit: [mosslib.notice.max_body]u8 = undefined;
    const spec: mosslib.notice.Spec = switch (say) {
        .nothing => unreachable,
        .connected => blk: {
            const c = f.?;
            const ip = shared.formatAddr(&ab, conf.addrWords(addr.v4Addr(c.ip4)));
            const wireless = c.kind == .sdio and nic.wifi.sta.state == .joined;
            const body = if (wireless)
                std.fmt.bufPrint(&body_b, "Joined the wireless network {s}; {s} has the address {s}.", .{ nic.wifi.sta.ssid[0..nic.wifi.sta.ssid_len], c.name(&nb), ip }) catch ""
            else
                std.fmt.bufPrint(&body_b, "{s} has the address {s}.", .{ c.name(&nb), ip }) catch "";
            // A network's name is what its owner called it: anything.
            break :blk .{ .title = "Connected to the network", .body = mosslib.notice.fitText(&fit, body, mosslib.notice.max_body), .icon = "network", .key = "net", .expires_s = 120 };
        },
        .lost => .{ .title = "The network is lost", .body = "No interface has a link and an address. What needs the network waits until it is back.", .icon = "network", .key = "net" },
    };
    switch (hubclient.post(&hub_end, spec, .everyone)) {
        .seq => |q| util.logf("netsvc: told the notice hub the network is {s} (#{d})", .{ if (say == .connected) "connected" else "lost", q }),
        .refused => |why| util.warnf("netsvc: the notice hub refused the network's notice: {s}", .{why.text()}),
        .gone => {
            util.warnf("netsvc: the notice hub has gone; the network's changes are not posted until this service is started again", .{});
            hub_end.reset();
        },
    }
}

pub fn netsvc(_: u64, chan_h: u64, node: u64) noreturn {
    iface.cluster_node = node;
    serve_a = chan_h;
    resolver.resolverInit();
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(170);
    iface.irq_notif = n.data[0];
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        f.nic = Nic.open(f.kind, f.dev_h, iface.irq_notif, iface.nic_aux);
        f.mac = f.nic.mac();
        f.hw_mac = f.mac;
        const private = if (conf.confFor(f.hw_mac)) |c| c.private orelse conf.conf_private_default else conf.conf_private_default;
        if (private) {
            var nb: [8]u8 = undefined;
            if (f.nic.setMac(@import("../nic.zig").randomMac())) {
                f.mac = f.nic.mac();
                util.logf("netsvc: {s} private address {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2} on the wire, new each boot", .{ f.name(&nb), f.mac[0], f.mac[1], f.mac[2], f.mac[3], f.mac[4], f.mac[5] });
            } else util.warnf("netsvc: {s} a private address was asked for and this card cannot change its own; using the card's", .{f.name(&nb)});
        }
        conf.configureAtBoot(f);
    }
    util.logf("netsvc: {d} nic(s) up, resolving gateways", .{iface.n_ifaces});
    if (conf.conf_choice != .auto) conf.logChoice("from the settings");

    // The clock: retransmission must run even when nobody calls and no
    // frame arrives — a client sleeping on its doorbell after a lost SYN
    // waits for exactly that. Every tick (a tenth of a second), bit_tick
    // — the first cut asked for ten of them, believing a tick was 10 ms.
    // Armed before the wait below, whose DHCP retransmits need it.
    //
    // A card that raises no interrupt receives only when it is polled,
    // and the tick is what polls it: with one of those the clock runs
    // at the kernel's own tick (10 ms), the shortest there is. Every
    // scan a tick runs goes by the time, not by how many ticks it has
    // seen, so nothing else changes pace.
    var tick_ms: u64 = 100;
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (f.nic.polled()) tick_ms = usys.tick_ms;
    }
    if (tick_ms != 100) util.logf("netsvc: a card here is polled; the clock runs every {d} ms for it", .{tick_ms});
    if (usys.timerArm(iface.irq_notif, usys.msToTicks(tick_ms), iface.bit_tick) != .ok) usys.exit(180);
    if (usys.notifyBind(iface.irq_notif) != .ok) usys.exit(178);
    settle_until = usys.cycles() +% settle_seconds * usys.cycleHz();
    util.logf("netsvc: answering; a request that needs the network waits for a lease and the gateways, {d} s from the link coming up at most", .{settle_seconds});

    views[control_badge] = .{ .used = true, .control = true };
    views[0] = .{ .used = true }; // badge 0: unrestricted root view

    // A machine with nothing to wait for (every address static, no
    // gateway) is settled before anyone asks.
    settleCheck();
    const timed = usys.debugOn();
    while (true) {
        const r = usys.recvMsg(serve_a);
        const began = if (timed) usys.cycles() else 0;
        if (r.err == .interrupted) {
            const w = usys.notifyWait(iface.irq_notif);
            const irq = w.err == .ok and w.data[0] & iface.bit_irq != 0;
            if (irq) iface.irqDrain() else {
                iface.netTick();
                tellPresence();
            }
            settleCheck();
            if (timed) tallyAfter(began, if (irq) .irq else .tick);
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            unpark(r.badge);
            releaseView(r.badge);
            continue;
        }
        if (r.err != .ok) usys.exit(179);
        iface.netTick();
        settleCheck();
        const polled = if (timed) usys.cycles() else 0;
        answer(r);
        if (timed) {
            tally.req_poll +%= polled -% began;
            tallyAfter(began, .request);
        }
    }
}

// Where the service's time goes while frames are arriving, for whoever
// is working on its speed (`debug=net`): said every 8192 frames
// received. The service wakes for three things: the card's interrupt,
// a client's request and the clock's tick. Each time it takes what
// frames the card has, so a request's time is partly that
// (`req_poll`), and the rest is answering it.
const tally_frames = 8192;
var tally: struct {
    began: u64 = 0,
    rx0: u64 = 0,
    tx0: u64 = 0,
    irq: u64 = 0,
    irqs: u64 = 0,
    req: u64 = 0,
    reqs: u64 = 0,
    req_poll: u64 = 0,
    tick: u64 = 0,
    ticks: u64 = 0,
} = .{};

fn tallyMs(cycles: u64) u64 {
    return cycles * 1000 / @max(usys.cycleHz(), 1);
}

fn tallyAfter(began: u64, what: enum { irq, request, tick }) void {
    const now = usys.cycles();
    var rx: u64 = 0;
    var tx: u64 = 0;
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        const k = f.nic.counters();
        rx += k.rx_frames;
        tx += k.tx_frames;
    }
    if (tally.began == 0) tally = .{ .began = began, .rx0 = rx, .tx0 = tx };
    switch (what) {
        .irq => {
            tally.irq +%= now -% began;
            tally.irqs += 1;
        },
        .request => {
            tally.req +%= now -% began;
            tally.reqs += 1;
        },
        .tick => {
            tally.tick +%= now -% began;
            tally.ticks += 1;
        },
    }
    if (rx - tally.rx0 < tally_frames) return;
    const busy = tally.irq +% tally.req +% tally.tick;
    util.logf("netsvc: {d} frames in and {d} out over {d} ms, {d} ms of it here", .{ rx - tally.rx0, tx - tally.tx0, tallyMs(now -% tally.began), tallyMs(busy) });
    util.logf("netsvc:   {d} ms in {d} wakes for the card, {d} ms in {d} ticks", .{ tallyMs(tally.irq), tally.irqs, tallyMs(tally.tick), tally.ticks });
    util.logf("netsvc:   {d} ms in {d} requests: {d} taking frames first, {d} answering", .{ tallyMs(tally.req), tally.reqs, tallyMs(tally.req_poll), tallyMs(tally.req -% tally.req_poll) });
    tally = .{};
}

// Settling: from start until every DHCP interface the boot relies on
// is bound and every gateway and on-link resolver has answered for its
// address, or ten seconds, whichever is first. A NIC on a dead segment
// is given up on, not waited for forever.
//
// The service answers from its first moment all the same: a view to
// hand out, a buffer to attach, an interface's status or its bell need
// no lease, and the supervisor wiring the next unit asks only for
// those. What would put a packet on the wire, or open a socket that
// will, is held until settling ends and answered then, in the order it
// came — so a client's first packet is never the one that finds no
// address or asks for the gateway's, and nothing that does not use the
// network waits for it. (Once this was a loop before the first recv:
// on a board whose lease took ten seconds, every unit after this one
// started ten seconds late, the fan's among them.)
const settle_seconds = 10;
var settling = true;
var settle_until: u64 = 0;
/// The wait is counted again from the moment the cable's link comes up:
/// a lease cannot be asked for before that, and on the Pi 5's network
/// it came 7 s after the link and 11.9 s after the start, a second
/// past a wait counted from the start alone.
var link_seen = false;
var wifi_link_seen = false;
const Parked = struct { r: usys.IpcResult };
/// A channel holds eight callers unanswered; six may be held here, so
/// the supervisor and one more are always let through.
var parked: [6]Parked = undefined;
var n_parked: usize = 0;
/// The caller being answered.
var reply_token: u64 = 0;

fn settlePending() bool {
    // A machine whose cable is out and whose wireless card has its
    // lease is on the network: the first interface is not waited for.
    const wifi_serves = if (iface.wireless()) |w| w.up and w.ip4 != 0 and w.nic.link() else false;
    for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (f.mode == .dhcp and f.dhcp.state != .bound and f.index == 0 and !(wifi_serves and !f.nic.link())) return true;
        if (!f.up or f.bcast_delivery) continue;
        if (f.gw4 != 0 and iface.nextHopMac(f, addr.v4Addr(f.gw4)) == null) return true;
        if (f.hasGw6() and iface.nextHopMac(f, f.gw6) == null) return true;
        // The resolvers on this link too: the first query would
        // otherwise be dropped while their MAC is asked for.
        for (f.resolvers[0..f.n_resolvers]) |r| {
            if (dhcp.onLink(f, r) and !resolver.isLoopback(r) and iface.nextHopMac(f, r) == null) return true;
        }
    }
    return false;
}

fn settleCheck() void {
    if (!settling) return;
    if (!link_seen) for (iface.ifaces[0..iface.n_ifaces]) |*f| {
        if (f.mode != .dhcp or f.index != 0 or !f.nic.link()) continue;
        link_seen = true;
        settle_until = usys.cycles() +% settle_seconds * usys.cycleHz();
    };
    // And once from the wireless card's: it joins some seconds after
    // the start, and its lease is asked for only then. With the cable
    // out, the wait counted from the start ended before it had one
    // (Pi 5, 2026-12-06).
    if (!wifi_link_seen) if (iface.wireless()) |f| {
        if (f.mode == .dhcp and f.nic.link()) {
            wifi_link_seen = true;
            if (!link_seen) settle_until = usys.cycles() +% settle_seconds * usys.cycleHz();
        }
    };
    const late = @as(i64, @bitCast(settle_until -% usys.cycles())) <= 0;
    if (settlePending() and !late) return;
    settling = false;
    if (late) util.warnf("netsvc: a lease or a gateway did not come; serving anyway", .{});
    util.logf("netsvc: up, serving", .{});
    // The held requests, as they came. Each is answered to its own
    // caller; one whose caller died in the meantime answers nobody.
    const n = n_parked;
    n_parked = 0;
    for (parked[0..n]) |p| answer(p.r);
}

/// Forget what a view that is gone was waiting for.
fn unpark(badge: u64) void {
    var kept: usize = 0;
    for (parked[0..n_parked]) |p| {
        if (p.r.badge == badge) continue;
        parked[kept] = p;
        kept += 1;
    }
    n_parked = kept;
}

/// Whether a request would send, or open what will.
fn needsNetwork(req: shared.NetReq) bool {
    return switch (req) {
        .tcp_listen, .tcp_connect, .udp_bind, .udp_send, .resolve, .ping => true,
        else => false,
    };
}

fn answer(r: usys.IpcResult) void {
    // To this caller and no other: with a request held, "whoever was
    // received first" is not the one just received.
    reply_token = r.token;
    {
        const req = shared.decodeMsg(shared.NetReq, r.data) orelse {
            nreply(nerr(.bad));
            return;
        };
        const v = if (r.badge < max_views and views[r.badge].used) &views[r.badge] else {
            nreply(nerr(.bad));
            return;
        };
        // No room to hold it: answered now, as it would have been had
        // it arrived a moment after settling.
        if (settling and needsNetwork(req) and n_parked < parked.len) {
            parked[n_parked] = .{ .r = r };
            n_parked += 1;
            return;
        }
        switch (req) {
            .attach_buf => {
                if (r.cap != 0) {
                    const m = usys.shmMap(r.cap);
                    if (m.err == .ok) {
                        if (v.buf != 0) _ = usys.shmUnmap(v.buf);
                        v.buf = m.data[0];
                    }
                    _ = usys.capDrop(r.cap); // the mapping keeps its own ref
                }
                nreply(.ok);
            },
            .tcp_listen => |q| nreply(opListen(v, r.badge, q.port)),
            .tcp_connect => |q| nreply(opConnect(v, r.badge, q.ip_hi, q.ip_lo, q.port)),
            .tcp_status => |q| nreply(opStatus(r.badge, q.sock)),
            .tcp_accept => |q| nreply(opAccept(r.badge, q.sock)),
            .tcp_poll => |q| nreply(opPoll(r.badge, q.sock)),
            .tcp_send => |q| nreply(opSend(v, r.badge, q.sock, q.len)),
            .tcp_recv => |q| nreply(opRecv(v, r.badge, q.sock, q.len)),
            .tcp_close => |q| nreply(if (udp.udpOf(r.badge, q.sock)) |u| udp.opUdpClose(u) else opClose(r.badge, q.sock)),
            .udp_bind => |q| nreply(udp.opUdpBind(v, r.badge, q.port)),
            .udp_send => |q| nreply(udp.opUdpSend(v, r.badge, q.sock, q.port, q.len)),
            .udp_recv => |q| nreply(udp.opUdpRecv(v, r.badge, q.sock, q.len)),
            .resolve => |q| nreply(resolver.opResolve(v, r.badge, q.len)),
            .resolve_check => |q| nreply(resolver.opResolveCheck(v, r.badge, q.lookup)),
            .ping => |q| nreply(opPing(v, q.ip_hi, q.ip_lo)),
            .ping_check => nreply(.{ .num = .{ .n = ndp.ping_replies } }),
            .derive => |q| opDerive(v, q.ip_hi, q.ip_lo, q.port),
            .handoff => |q| opHandoff(r.badge, q.sock),
            .watch => |q| nreply(opWatch(r.badge, q.sock, r.cap)),
            .iface_count => nreply(.{ .num = .{ .n = iface.n_ifaces } }),
            .iface_status => |q| nreply(conf.opIfaceStatus(v, q.iface)),
            .iface_configure => |q| nreply(conf.opIfaceConfigure(v, q.iface)),
            .iface_watch => nreply(conf.opIfaceWatch(v, r.cap)),
            .wifi_status => nreply(opWifiStatus(v)),
            .wifi_networks => nreply(opWifiNetworks(v)),
            .wifi_scan => nreply(opWifiScan(v)),
            .wifi_join => |q| nreply(opWifiJoin(v, q.ssid_len, q.key_len)),
            .wifi_leave => nreply(opWifiLeave(v)),
            .wifi_reload => nreply(opWifiReload(v)),
            .wifi_tally => nreply(opWifiTally(v)),
            .resolver_status => nreply(conf.opResolverStatus(v)),
            .resolver_set => nreply(conf.opResolverSet(v)),
        }
    }
}

// Wi-Fi: the one wireless card's station (nic/bcmwifi.zig). Reading
// is any view's; changing what the machine is joined to is the
// control view's.

const wifista = @import("mosslib").wifista;
const wpa = @import("mosslib").wpa;

fn wifiUp() ?*iface.Iface {
    const f = iface.wireless() orelse return null;
    return if (f.nic.wifi.up) f else null;
}

fn opWifiStatus(v: *NetView) shared.NetResp {
    const f = iface.wireless() orelse return nerr(.bad);
    if (v.buf == 0) return nerr(.bad);
    var st: shared.WifiStatus = .{ .iface = f.index, .present = f.nic.wifi.up, .mac = f.hw_mac };
    if (st.present) {
        const sta = &nic.wifi.sta;
        st.state = @intFromEnum(sta.state);
        st.why = @intFromEnum(sta.why);
        st.secured = sta.pmk != null;
        st.channel = sta.channel;
        st.ssid_len = sta.ssid_len;
        st.ssid = sta.ssid;
        st.bssid = sta.bssid;
        if (sta.state == .joined) {
            st.width_mhz = @import("mosslib").bcm43.widthMhz(sta.chanspec);
            st.standard = @intFromEnum(sta.standard);
            st.rate_half_mbps = @intCast(@min(sta.rate(), 0xffff));
        }
    }
    st.encode(@ptrFromInt(v.buf));
    return .ok;
}

fn opWifiNetworks(v: *NetView) shared.NetResp {
    _ = wifiUp() orelse return nerr(.bad);
    if (v.buf == 0) return nerr(.bad);
    const sta = &nic.wifi.sta;
    for (sta.nets[0..sta.n_nets], 0..) |*n, i| {
        const rec: shared.WifiNet = .{ .bssid = n.bssid, .ssid_len = n.ssid_len, .security = @intFromEnum(n.security), .channel = n.channel, .rssi = n.rssi, .ssid = n.ssid };
        rec.encode(@ptrFromInt(v.buf + i * shared.WifiNet.size));
    }
    return .{ .num = .{ .n = sta.n_nets | (@as(u64, @intFromBool(sta.scanning)) << 16) } };
}

fn opWifiScan(v: *NetView) shared.NetResp {
    if (!v.control) return nerr(.denied);
    _ = wifiUp() orelse return nerr(.bad);
    nic.wifi.sta.scan(usys.nowMs()) catch return nerr(.refused);
    return .ok;
}

fn opWifiJoin(v: *NetView, ssid_len: u64, key_len: u64) shared.NetResp {
    if (!v.control) return nerr(.denied);
    _ = wifiUp() orelse return nerr(.bad);
    if (v.buf == 0 or ssid_len == 0 or ssid_len > 32 or (key_len != 0 and key_len != wpa.pmk_len)) return nerr(.bad);
    const buf: [*]u8 = @ptrFromInt(v.buf);
    // The key is here only until the station has it.
    defer std.crypto.secureZero(u8, buf[64..128]);
    var pmk: ?[wpa.pmk_len]u8 = if (key_len != 0) buf[64..][0..wpa.pmk_len].* else null;
    nic.wifi.byHand();
    nic.wifi.sta.join(buf[0..ssid_len], pmk, usys.nowMs());
    if (pmk) |*k| std.crypto.secureZero(u8, k);
    return .ok;
}

fn opWifiLeave(v: *NetView) shared.NetResp {
    if (!v.control) return nerr(.denied);
    _ = wifiUp() orelse return nerr(.bad);
    // Left by someone who meant it: nothing is joined behind them.
    nic.wifi.held = true;
    nic.wifi.sta.leave();
    return .ok;
}

fn opWifiTally(v: *NetView) shared.NetResp {
    const f = iface.wireless() orelse return nerr(.bad);
    if (v.buf == 0) return nerr(.bad);
    const out: [*]u8 = @ptrFromInt(v.buf);
    return .{ .num = .{ .n = f.nic.wifi.tallyText(out[0..2048]).len } };
}

fn opWifiReload(v: *NetView) shared.NetResp {
    if (!v.control) return nerr(.denied);
    _ = iface.wireless() orelse return nerr(.bad);
    const n = @import("conf.zig").readWifi() orelse return nerr(.bad);
    return .{ .num = .{ .n = n } };
}

fn nreplyCap(resp: shared.NetResp, cap: u64) void {
    _ = usys.replyTypedTo(shared.NetResp, serve_a, resp, cap, reply_token);
}

fn nreply(resp: shared.NetResp) void {
    nreplyCap(resp, 0);
}

pub fn nerr(code: shared.NetErr) shared.NetResp {
    return .{ .net_err = .{ .code = @intFromEnum(code) } };
}

/// A socket refused (`no_space`), said in the log once a run of them:
/// which bound it met.
var refusals_said: u64 = 0;
fn noSocket(badge: u64) shared.NetResp {
    refusals_said +%= 1;
    if (refusals_said & (refusals_said - 1) == 0) util.warnf("netsvc: a socket refused (the {d}th): {s} ({d} of {d} open, client {x})", .{ refusals_said, switch (tcp.last_refusal) {
        .client => "the client holds its share",
        .table => "every socket is open",
        .budget => "no memory for its buffers",
        .none => "?",
    }, tcp.openCount(), tcp.max_socks, badge });
    return nerr(.no_space);
}

fn sockOf(badge: u64, idx: u64) ?*tcp.Sock {
    if (idx >= tcp.max_socks) return null;
    const s = &tcp.socks[idx];
    if (!s.used or s.lingering or s.badge != badge) return null;
    return s;
}

fn opListen(v: *NetView, badge: u64, port: u64) shared.NetResp {
    if (v.filtered) return nerr(.denied);
    if (port == 0 or port > 65535) return nerr(.bad);
    const i = tcp.sockAlloc(badge) orelse return noSocket(badge);
    tcp.socks[i].state = .listen;
    tcp.socks[i].lport = @intCast(port);
    return .{ .num = .{ .n = i } };
}

fn opConnect(v: *NetView, badge: u64, hi: u64, lo: u64, port: u64) shared.NetResp {
    if (port == 0 or port > 65535) return nerr(.bad);
    const dst = addr.fromWords(hi, lo);
    if (v.filtered) {
        if (!addr.eq(dst, v.allow) or port != v.allow_port) return nerr(.denied);
    }
    // No interface can reach it: refused now rather than a SYN to nowhere.
    const laddr: addr.Addr = if (dhcp.isLocalAddr(dst)) dst else blk: {
        const r = dhcp.route(dst) orelse return nerr(.refused);
        break :blk if (addr.isV4Mapped(dst)) addr.v4Addr(r.f.ip4) else r.f.ip6;
    };
    const i = tcp.sockAlloc(badge) orelse return noSocket(badge);
    const s = &tcp.socks[i];
    s.state = .syn_sent;
    s.lport = tcp.next_eph;
    tcp.next_eph +%= 1;
    if (tcp.next_eph < 40000) tcp.next_eph = 40000;
    s.laddr = laddr;
    s.raddr = dst;
    s.rport = @intCast(port);
    s.snd_nxt = @truncate(usys.cycles());
    tcp.sendSyn(s, tcp.F_SYN);
    return .{ .num = .{ .n = i } };
}

fn opStatus(badge: u64, idx: u64) shared.NetResp {
    const s = sockOf(badge, idx) orelse return nerr(.bad);
    return .{ .num = .{ .n = @intFromEnum(s.state) } };
}

fn opAccept(badge: u64, idx: u64) shared.NetResp {
    const l = sockOf(badge, idx) orelse return nerr(.bad);
    if (l.state != .listen) return nerr(.bad);
    // Heads that never completed (SYN|ACK retransmits exhausted) are
    // discarded so they cannot block the queue behind them.
    while (l.backlog_n > 0 and tcp.socks[l.backlog[0]].state == .closed) {
        tcp.socks[l.backlog[0]] = .{};
        backlogPop(l);
    }
    if (l.backlog_n == 0) return nerr(.would_block);
    const ci: u64 = l.backlog[0];
    // A head that the peer already closed (close_wait) is still a
    // connection with data to read; only an unfinished handshake waits.
    if (tcp.socks[ci].state != .established and tcp.socks[ci].state != .close_wait) return nerr(.would_block);
    backlogPop(l);
    return .{ .num = .{ .n = ci } };
}

/// Readiness as recv/accept would see it, without taking anything:
/// the answer a client holding several sockets on one bell uses to
/// find the one that rang.
fn opPoll(badge: u64, idx: u64) shared.NetResp {
    const s = sockOf(badge, idx) orelse return nerr(.bad);
    var flags: u64 = 0;
    if (s.state == .listen) {
        while (s.backlog_n > 0 and tcp.socks[s.backlog[0]].state == .closed) {
            tcp.socks[s.backlog[0]] = .{};
            backlogPop(s);
        }
        if (s.backlog_n > 0) {
            const head = tcp.socks[s.backlog[0]].state;
            if (head == .established or head == .close_wait) flags |= shared.poll_acceptable;
        }
        return .{ .num = .{ .n = flags } };
    }
    if (s.rx_len > 0) flags |= shared.poll_readable;
    if (s.rx_len == 0 and (s.peer_closed or s.state == .closed)) flags |= shared.poll_closed;
    return .{ .num = .{ .n = flags } };
}

fn backlogPop(l: *tcp.Sock) void {
    for (1..l.backlog_n) |i| l.backlog[i - 1] = l.backlog[i];
    l.backlog_n -= 1;
}

/// Queue the payload whole (or would_block: a partial send would leave
/// a client that assumes all-or-nothing with a torn message) and send
/// what the window allows.
fn opSend(v: *NetView, badge: u64, idx: u64, len: u64) shared.NetResp {
    const s = sockOf(badge, idx) orelse return nerr(.bad);
    if (s.state != .established and s.state != .close_wait) return nerr(.closed);
    if (v.buf == 0 or len == 0 or len > shared.net_max_send) return nerr(.bad);
    if (s.fin_sent) return nerr(.closed);
    const free = tcp.snd_cap - s.queued();
    if (len > free) return nerr(.would_block);
    const src = @as([*]const u8, @ptrFromInt(v.buf))[0..len];
    const tail = (s.snd_head + s.queued()) % tcp.snd_cap;
    for (src, 0..) |c, i| tcp.sndBuf(s)[(tail + i) % tcp.snd_cap] = c;
    s.snd_end +%= @intCast(len);
    tcp.output(s);
    return .{ .num = .{ .n = len } };
}

/// Keep an out-of-order segment at `off64` from the buffer's first byte.
/// Overlapping or adjacent ranges merge; the data is copied into place.
pub fn oooStore(s: *tcp.Sock, off64: u64, payload: []const u8) bool {
    if (off64 + payload.len > tcp.rx_cap) return false;
    const off: u32 = @intCast(off64);
    const end: u32 = off + @as(u32, @intCast(payload.len));
    tcp.rxPut(s, off, payload);
    // Merge into a touching range, else take a free one.
    var i: usize = 0;
    while (i < s.n_ooo) : (i += 1) {
        const r = &s.ooo[i];
        if (off <= r.off + r.len and end >= r.off) {
            const lo = @min(r.off, off);
            const hi = @max(r.off + r.len, end);
            r.* = .{ .off = lo, .len = hi - lo };
            std.mem.swap(tcp.OooRange, r, &s.ooo[0]);
            return true;
        }
    }
    if (s.n_ooo == tcp.max_ooo) return false;
    s.ooo[s.n_ooo] = .{ .off = off, .len = end - off };
    std.mem.swap(tcp.OooRange, &s.ooo[s.n_ooo], &s.ooo[0]);
    s.n_ooo += 1;
    return true;
}
/// In-order bytes arrived: any kept range that now touches the end of
/// the in-order run joins it (repeat: ranges may chain).
pub fn oooAbsorb(s: *tcp.Sock) void {
    var merged = true;
    while (merged) {
        merged = false;
        var i: usize = 0;
        while (i < s.n_ooo) : (i += 1) {
            const r = s.ooo[i];
            if (r.off <= s.rx_len and r.off + r.len > s.rx_len) {
                const gain = r.off + r.len - @as(u32, @intCast(s.rx_len));
                s.rx_len += gain;
                s.rcv_nxt +%= gain;
                s.st_bytes += gain;
                s.ooo[i] = s.ooo[s.n_ooo - 1];
                s.n_ooo -= 1;
                merged = true;
                break;
            } else if (r.off + r.len <= s.rx_len) {
                // Entirely behind the run already (a retransmission filled it).
                s.ooo[i] = s.ooo[s.n_ooo - 1];
                s.n_ooo -= 1;
                merged = true;
                break;
            }
        }
    }
}

fn opRecv(v: *NetView, badge: u64, idx: u64, len: u64) shared.NetResp {
    const s = sockOf(badge, idx) orelse return nerr(.bad);
    if (v.buf == 0 or len == 0 or len > shared.net_max_recv) return nerr(.bad);
    if (s.rx_len == 0) {
        if (s.peer_closed or s.state == .closed) return nerr(.closed);
        return nerr(.would_block);
    }
    const n = @min(len, s.rx_len);
    const dst = @as([*]u8, @ptrFromInt(v.buf))[0..n];
    tcp.rxTake(s, dst);
    // Every kept range is that much nearer the front: the buffer is
    // the window's bytes from rcv_nxt - rx_len on.
    for (s.ooo[0..s.n_ooo]) |*r| r.off -= @intCast(n);
    const was_free = tcp.rx_cap - s.rx_len;
    s.rx_len -= n;
    // A window update: the peer last saw a window under one segment
    // (a page reads slower than a site sends), and a sender in that
    // state waits for us to say the room is back — or for its persist
    // timer, five seconds later (Wikipedia's body, 2026-09-18).
    if (was_free < s.mss and tcp.rx_cap - s.rx_len >= s.mss and s.state == .established) {
        s.st_wupd += 1;
        tcp.ackEmit(s);
    }
    return .{ .num = .{ .n = n } };
}

fn opWatch(badge: u64, idx: u64, bell: u64) shared.NetResp {
    if (resolver.lookupOf(badge, idx)) |l| {
        if (bell == 0) return nerr(.bad);
        if (l.bell != 0) _ = usys.capDrop(l.bell);
        l.bell = bell;
        if (l.done) resolver.lookupRing(l);
        return .ok;
    }
    if (udp.udpOf(badge, idx)) |u| {
        if (bell == 0) return nerr(.bad);
        if (u.bell != 0) _ = usys.capDrop(u.bell);
        u.bell = bell;
        if (u.q_n > 0) udp.udpRing(u);
        return .ok;
    }
    const s = sockOf(badge, idx) orelse return nerr(.bad);
    if (bell == 0) return nerr(.bad);
    if (s.bell != 0) _ = usys.capDrop(s.bell);
    s.bell = bell;
    // Anything already waiting is news the client has not heard yet.
    if (s.rx_len > 0 or s.backlog_n > 0 or s.peer_closed) tcp.ring(s);
    return .ok;
}

/// The client is done with the socket. A connection sends its FIN and
/// lingers in the stack, unaddressable, until the FIN is acknowledged
/// (queued data goes first, the FIN after it) or retransmission gives
/// up; anything else is freed on the spot.
fn opClose(badge: u64, idx: u64) shared.NetResp {
    const s = sockOf(badge, idx) orelse return nerr(.bad);
    if (s.bell != 0) _ = usys.capDrop(s.bell);
    s.bell = 0;
    // For whoever is debugging the stack (`debug=net` at boot):
    // The connection's story when it was not a clean one: what came in,
    // what was dropped and why, what had to be sent twice, and whether
    // the NIC's ring ran full under it. (acid3's 180 KB body took 4.7 s
    // for one dropped segment before out-of-order bytes were kept.)
    if (usys.debugOn() and (s.st_noroom > 0 or s.st_ooo > 0 or s.st_rexmit > 0 or s.st_waits > 0 or s.st_held > 0)) {
        var ring_full: u64 = 0;
        var no_buffer: u64 = 0;
        var card: nic.Counters = .{};
        for (iface.ifaces[0..iface.n_ifaces]) |*f| {
            f.nic.tally();
            const k = f.nic.counters();
            ring_full += k.rx_ring_full;
            no_buffer += k.rx_no_buffer;
            card.rx_frames += k.rx_frames;
            card.rx_skipped += k.rx_skipped;
            card.mac_good += k.mac_good;
            card.mac_damaged += k.mac_damaged;
            card.mac_no_room += k.mac_no_room;
        }
        util.logf("netsvc: sock {d} closed: {d} KB in {d} segments, dropped {d} no-room {d} out-of-order, {d} retransmits", .{ tcp.sockIdx(s), s.st_bytes / 1024, s.st_in, s.st_noroom, s.st_ooo, s.st_rexmit });
        util.logf("netsvc:   ring full {d}x, the card out of buffers {d}x, {d} segments kept past a hole, {d} window updates", .{ ring_full, no_buffer, s.st_held, s.st_wupd });
        if (card.mac_good > 0) util.logf("netsvc:   since boot the card took {d} frames whole, {d} damaged, {d} it had no room for", .{ card.mac_good, card.mac_damaged, card.mac_no_room });
        if (card.mac_good > 0) util.logf("netsvc:   and the driver took {d} from it, passing over {d}", .{ card.rx_frames, card.rx_skipped });
        if (s.st_waits > 0) util.logf("netsvc:   waited 50 ms or more for the next byte {d}x, {d} ms in all; the longest {d} ms", .{ s.st_waits, s.st_wait_ms, s.st_worst_ms });
        if (s.st_waits > 0) util.logf("netsvc:   during it {d} ranges held past a hole, the peer last told of {d} KB of room", .{ s.st_worst_held, s.st_worst_free / 1024 });
    }
    if (s.state == .established or s.state == .close_wait) {
        s.lingering = true;
        s.badge = 0;
        s.rx_len = 0;
        s.n_ooo = 0;
        s.closed_at = usys.cycles();
        tcp.sendFin(s);
        return .ok;
    }
    s.* = .{};
    return .ok;
}

fn opPing(v: *NetView, hi: u64, lo: u64) shared.NetResp {
    if (v.filtered) return nerr(.denied);
    const dst = addr.fromWords(hi, lo);
    if (addr.isV4Mapped(dst)) ndp.ping4(addr.v4Of(dst)) else ndp.ping6(dst);
    return .ok;
}

/// A client identity died: its sockets close as if it had asked (a FIN
/// where a connection stands), its buffer is unmapped, its slot freed.
fn releaseView(badge: u64) void {
    if (badge == 0 or badge >= max_views or !views[badge].used) return;
    for (&tcp.socks, 0..) |*s, i| {
        if (s.used and !s.lingering and s.badge == badge) _ = opClose(badge, i);
    }
    for (&udp.udps) |*u| {
        if (u.used and u.badge == badge) _ = udp.opUdpClose(u);
    }
    for (&resolver.lookups) |*l| {
        if (l.used and l.badge == badge) {
            if (l.bell != 0) _ = usys.capDrop(l.bell);
            l.* = .{};
        }
    }
    if (views[badge].buf != 0) _ = usys.shmUnmap(views[badge].buf);
    if (views[badge].iface_bell != 0) _ = usys.capDrop(views[badge].iface_bell);
    views[badge] = .{};
}

/// A view of a view: derive(::, 0) is a copy of the deriver's own reach
/// (unrestricted from an unrestricted view, the same allowlist from a
/// filtered one, the control view's power from the control view);
/// anything else is an allowlist, which only an unrestricted view may
/// draw (and which never configures interfaces). A view has one buffer and one set of
/// sockets, so every program that holds the network holds a view of its
/// own: init and the user service derive one per unit and per session
/// (DESIGN, "One view, one holder").
fn opDerive(v: *NetView, hi: u64, lo: u64, port: u64) void {
    const copy = hi == 0 and lo == 0 and port == 0;
    if (v.filtered and !copy) {
        nreply(nerr(.denied));
        return;
    }
    var slot: usize = 0;
    while (slot < max_views and views[slot].used) slot += 1;
    if (slot == max_views) {
        nreply(nerr(.no_space));
        return;
    }
    views[slot] = if (copy) .{
        .used = true,
        .filtered = v.filtered,
        .control = v.control,
        .allow = v.allow,
        .allow_port = v.allow_port,
    } else .{
        .used = true,
        .filtered = true,
        .allow = addr.fromWords(hi, lo),
        .allow_port = @intCast(port),
    };
    const minted = usys.chanMint(serve_a, slot);
    if (minted.err != .ok) {
        views[slot].used = false;
        nreply(nerr(.no_space));
        return;
    }
    nreplyCap(.ok, minted.data[1]);
    _ = usys.capDrop(minted.data[1]);
}

/// Hand socket `idx` (owned by `badge`) to a fresh net view: reassign it
/// to a new badge and reply with a channel cap to that view. The socket
/// keeps its number and its connection; only its owner changes. The new
/// owner re-`watch`es it (its bell is cleared here).
fn opHandoff(badge: u64, idx: u64) void {
    const s = sockOf(badge, idx) orelse {
        nreply(nerr(.bad));
        return;
    };
    var slot: usize = 0;
    while (slot < max_views and views[slot].used) slot += 1;
    if (slot == max_views) {
        nreply(nerr(.no_space));
        return;
    }
    views[slot] = .{ .used = true, .filtered = true };
    s.badge = slot;
    s.bell = 0;
    const minted = usys.chanMint(serve_a, slot);
    if (minted.err != .ok) {
        views[slot].used = false;
        s.badge = badge;
        nreply(nerr(.no_space));
        return;
    }
    nreplyCap(.ok, minted.data[1]);
    _ = usys.capDrop(minted.data[1]);
}
