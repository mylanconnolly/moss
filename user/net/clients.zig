//! The network drill's other roles: the echo server, the echo client and the boxed client.
//! Part of the network service (`../net.zig`).

const std = @import("std");
const shared = @import("shared");
const usys = @import("../usys.zig");

fn nattach(chan: u64) u64 {
    const s = usys.shmCreate(1);
    if (s.err != .ok) usys.exit(220);
    const m = usys.shmMap(s.data[0]);
    if (m.err != .ok) usys.exit(221);
    switch (usys.callTyped(shared.NetReq, shared.NetResp, chan, .attach_buf, s.data[0])) {
        .ok => {},
        .err => usys.exit(222),
    }
    return m.data[0];
}

fn ncall(chan: u64, req: shared.NetReq) shared.NetResp {
    switch (usys.callTyped(shared.NetReq, shared.NetResp, chan, req, 0)) {
        .ok => |rep| return rep,
        .err => |e| {
            var l: [64]u8 = undefined;
            _ = usys.warn(client_log, std.fmt.bufPrint(&l, "net client: call failed: {t}", .{e}) catch "net client: call failed");
            usys.exit(223);
        },
    }
}
var client_log: u64 = 0;

fn nnum(resp: shared.NetResp) ?u64 {
    return switch (resp) {
        .num => |x| x.n,
        else => null,
    };
}

fn ncode(resp: shared.NetResp) ?shared.NetErr {
    return switch (resp) {
        .net_err => |e| @enumFromInt(e.code),
        else => null,
    };
}

fn connectTo(chan: u64, words: [2]u64, port: u64) ?u64 {
    return nnum(ncall(chan, .{ .tcp_connect = .{
        .ip_hi = words[0],
        .ip_lo = words[1],
        .port = port,
    } }));
}

fn waitEstablished(chan: u64, sock: u64) bool {
    for (0..100) |_| {
        const st = nnum(ncall(chan, .{ .tcp_status = .{ .sock = sock } })) orelse return false;
        if (st == @intFromEnum(shared.TcpState.established)) return true;
        if (st == @intFromEnum(shared.TcpState.closed)) return false;
        usys.sleepMs(100);
    }
    return false;
}

fn echoRoundTrip(chan: u64, buf: [*]u8, sock: u64, msg: []const u8) bool {
    @memcpy(buf[0..msg.len], msg);
    if (nnum(ncall(chan, .{ .tcp_send = .{ .sock = sock, .len = msg.len } })) == null) usys.exit(150);
    var got: usize = 0;
    var keep: [512]u8 = undefined;
    for (0..200) |_| {
        const resp = ncall(chan, .{ .tcp_recv = .{ .sock = sock, .len = 512 } });
        if (nnum(resp)) |n| {
            @memcpy(keep[got .. got + n], buf[0..n]);
            got += n;
            if (got >= msg.len) break;
            continue;
        }
        if (ncode(resp)) |c| {
            if (c != .would_block) usys.exit(151);
        }
        usys.sleepMs(100);
    }
    if (got != msg.len) usys.exit(152);
    for (msg, 0..) |c, i| {
        if (keep[i] != c) usys.exit(153);
    }
    return true;
}

pub fn echosrv(log_h: u64, chan_h: u64) noreturn {
    client_log = log_h;
    // The buffer is attached for the view; echoing reuses it server-side
    // (recv lands data exactly where send reads it), so no local access.
    _ = nattach(chan_h);
    const lsock = nnum(ncall(chan_h, .{ .tcp_listen = .{ .port = 7777 } })) orelse usys.exit(230);
    _ = usys.log(log_h, "echosrv: listening on :7777 (any family)");

    for (0..2) |_| { // one v4-mapped guest, one v6 guest
        var child: u64 = 0;
        while (true) {
            const resp = ncall(chan_h, .{ .tcp_accept = .{ .sock = lsock } });
            if (nnum(resp)) |c| {
                child = c;
                break;
            }
            usys.sleepMs(100);
        }
        while (true) {
            const resp = ncall(chan_h, .{ .tcp_recv = .{ .sock = child, .len = 512 } });
            if (nnum(resp)) |n| {
                _ = ncall(chan_h, .{ .tcp_send = .{ .sock = child, .len = n } });
                continue;
            }
            if (ncode(resp)) |c| {
                if (c == .closed) break;
                if (c != .would_block) usys.exit(231);
            }
            usys.sleepMs(100);
        }
        _ = ncall(chan_h, .{ .tcp_close = .{ .sock = child } });
    }
    _ = ncall(chan_h, .{ .tcp_close = .{ .sock = lsock } });
    _ = usys.log(log_h, "echosrv: served both families; done");
    usys.exit(0);
}

pub fn echocli(log_h: u64, chan_h: u64) noreturn {
    client_log = log_h;
    const buf: [*]u8 = @ptrFromInt(nattach(chan_h));

    // Leg 1: loopback TCP over v4-mapped addressing.
    const s1 = connectTo(chan_h, shared.v4Words(shared.net_own_ip4), 7777) orelse usys.exit(240);
    if (!waitEstablished(chan_h, s1)) usys.exit(241);
    if (!echoRoundTrip(chan_h, buf, s1, "moss loopback tcp/v4")) usys.exit(242);
    _ = ncall(chan_h, .{ .tcp_close = .{ .sock = s1 } });
    _ = usys.log(log_h, "echocli: loopback echo over v4-mapped verified");

    // Leg 2: loopback TCP over IPv6.
    const s2 = connectTo(chan_h, shared.net_own_ip6, 7777) orelse usys.exit(243);
    if (!waitEstablished(chan_h, s2)) usys.exit(244);
    if (!echoRoundTrip(chan_h, buf, s2, "moss loopback tcp/v6")) usys.exit(245);
    _ = ncall(chan_h, .{ .tcp_close = .{ .sock = s2 } });
    _ = usys.log(log_h, "echocli: loopback echo over IPv6 verified");

    // Leg 3: the v4 wire — virtio-net + slirp to guestfwd cat.
    const s3 = connectTo(chan_h, shared.v4Words(shared.net_echo_ip4), shared.net_echo_port) orelse usys.exit(246);
    if (!waitEstablished(chan_h, s3)) usys.exit(247);
    if (!echoRoundTrip(chan_h, buf, s3, "moss wire tcp")) usys.exit(248);
    _ = ncall(chan_h, .{ .tcp_close = .{ .sock = s3 } });
    _ = usys.log(log_h, "echocli: wire echo via 10.0.2.100:9000 verified");

    // Leg 4: the v6 wire — ICMPv6 echo to the slirp v6 gateway (NDP
    // already proved neighbor discovery; this proves a full round trip).
    const before = nnum(ncall(chan_h, .ping_check)) orelse usys.exit(249);
    _ = ncall(chan_h, .{ .ping = .{ .ip_hi = shared.net_gw_ip6[0], .ip_lo = shared.net_gw_ip6[1] } });
    var ok = false;
    for (0..100) |_| {
        const now = nnum(ncall(chan_h, .ping_check)) orelse usys.exit(249);
        if (now > before) {
            ok = true;
            break;
        }
        usys.sleepMs(100);
    }
    if (!ok) usys.exit(251);
    _ = usys.log(log_h, "echocli: IPv6 wire round trip (ping fec0::2) verified");

    // Leg 5: hand a connected socket to a fresh net view (a cap) and
    // serve it there — a socket crossing to another owner.
    const s5 = connectTo(chan_h, shared.v4Words(shared.net_echo_ip4), shared.net_echo_port) orelse usys.exit(252);
    if (!waitEstablished(chan_h, s5)) usys.exit(253);
    const hv = handoffTo(chan_h, s5) orelse usys.exit(254);
    // The old view no longer owns it: a status op is refused.
    if (nnum(ncall(chan_h, .{ .tcp_status = .{ .sock = s5 } })) != null) usys.exit(255);
    // On the new view, the socket still echoes, then closes.
    const hbuf: [*]u8 = @ptrFromInt(nattach(hv));
    if (!echoRoundTrip(hv, hbuf, s5, "moss handed-off socket")) usys.exit(256);
    _ = ncall(hv, .{ .tcp_close = .{ .sock = s5 } });
    _ = usys.capDrop(hv);
    _ = usys.log(log_h, "echocli: handed-off socket echoed on a new view");
    usys.exit(0);
}

/// Hand `sock` to a fresh net view and return the channel cap to it.
fn handoffTo(chan: u64, sock: u64) ?u64 {
    switch (usys.callTypedCap(shared.NetReq, shared.NetResp, chan, .{ .handoff = .{ .sock = sock } }, 0)) {
        .ok => |ok| return if (ok.rep == .ok and ok.cap != 0) ok.cap else null,
        .err => return null,
    }
}

pub fn boxed(log_h: u64, chan_h: u64) noreturn {
    client_log = log_h;
    const buf: [*]u8 = @ptrFromInt(nattach(chan_h));

    const s = connectTo(chan_h, shared.v4Words(shared.net_echo_ip4), shared.net_echo_port) orelse usys.exit(260);
    if (!waitEstablished(chan_h, s)) usys.exit(261);
    if (!echoRoundTrip(chan_h, buf, s, "boxed but allowed")) usys.exit(262);
    _ = ncall(chan_h, .{ .tcp_close = .{ .sock = s } });

    // Everything else is refused, in both families.
    if (ncode(ncall(chan_h, .{ .tcp_connect = .{
        .ip_hi = shared.v4Words(shared.net_gw_ip4)[0],
        .ip_lo = shared.v4Words(shared.net_gw_ip4)[1],
        .port = 9,
    } })) != .denied) usys.exit(263);
    if (ncode(ncall(chan_h, .{ .tcp_connect = .{
        .ip_hi = shared.net_gw_ip6[0],
        .ip_lo = shared.net_gw_ip6[1],
        .port = 9,
    } })) != .denied) usys.exit(264);
    if (ncode(ncall(chan_h, .{ .tcp_connect = .{
        .ip_hi = shared.net_own_ip6[0],
        .ip_lo = shared.net_own_ip6[1],
        .port = 7777,
    } })) != .denied) usys.exit(265);
    if (ncode(ncall(chan_h, .{ .tcp_listen = .{ .port = 8888 } })) != .denied) usys.exit(266);
    if (ncode(ncall(chan_h, .{ .ping = .{ .ip_hi = 0, .ip_lo = 1 } })) != .denied) usys.exit(267);
    // A view may hand on a copy of itself (how every holder gets a view
    // of its own) but nothing wider: an allowlist of its choosing is
    // refused, and the copy is boxed exactly as it is.
    const gw = shared.v4Words(shared.net_gw_ip4);
    if (ncode(ncall(chan_h, .{ .derive = .{ .ip_hi = gw[0], .ip_lo = gw[1], .port = 9 } })) != .denied) usys.exit(268);
    const copy = switch (usys.callTypedCap(shared.NetReq, shared.NetResp, chan_h, .{ .derive = .{ .ip_hi = 0, .ip_lo = 0, .port = 0 } }, 0)) {
        .ok => |ok| if (ok.rep == .ok and ok.cap != 0) ok.cap else usys.exit(269),
        .err => usys.exit(269),
    };
    if (ncode(ncall(copy, .{ .tcp_connect = .{ .ip_hi = gw[0], .ip_lo = gw[1], .port = 9 } })) != .denied) usys.exit(270);
    if (ncode(ncall(copy, .{ .tcp_listen = .{ .port = 8888 } })) != .denied) usys.exit(271);
    // Its own buffer and its own sockets: the parent's socket is not
    // the copy's, and an echo on the copy carries the copy's bytes while
    // the parent's buffer holds something else.
    @memset(buf[0..64], 'P');
    const cbuf: [*]u8 = @ptrFromInt(nattach(copy));
    const cs = connectTo(copy, shared.v4Words(shared.net_echo_ip4), shared.net_echo_port) orelse usys.exit(272);
    if (!waitEstablished(copy, cs)) usys.exit(273);
    if (!echoRoundTrip(copy, cbuf, cs, "a view of its own")) usys.exit(274);
    for (buf[0..64]) |b| if (b != 'P') usys.exit(275);
    if (nnum(ncall(chan_h, .{ .tcp_status = .{ .sock = cs } })) != null) usys.exit(276);
    _ = ncall(copy, .{ .tcp_close = .{ .sock = cs } });
    _ = usys.capDrop(copy);
    _ = usys.log(log_h, "boxed: allowlisted echo worked; v4+v6 gateways, loopback, listen, ping, a wider derive all refused; a copy is as boxed, with its own buffer");
    usys.exit(0);
}
