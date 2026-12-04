//! clock — the time service. The kernel learned the time of boot from
//! the machine's real-time clock, if it has one; this service refines
//! it over the network (SNTP, RFC 4330) and, holding the `clock`
//! grant, sets it (clock_set); and it serves SNTP itself on UDP 123, so
//! a node with no clock and no way out learns the time from a peer —
//! the fabric's time comes from the fabric. Settings (`conf/clock.msh`,
//! given as a file): the servers to ask, in order, whether to serve,
//! and how often to ask again. One loop over two datagram sockets on
//! one doorbell: while a question of ours is out, peers' questions are
//! still answered (in the drill the server is this very process, over
//! loopback).

const std = @import("std");
const shared = @import("shared");
const build_info = @import("build_info");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const netcmds = @import("netcmds.zig");
const syscmds = @import("syscmds.zig");
const mosslib = @import("mosslib");
const sntp = mosslib.sntp;
const civil = shared.civil;
const mshl = mosslib.mshl;

comptime {
    asm (usys.imageHeader("clock"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(msg: []const u8, _: ?usize) noreturn {
    var buf: [200]u8 = undefined;
    const pre = "clock: panic: ";
    @memcpy(buf[0..pre.len], pre);
    const n = @min(msg.len, buf.len - pre.len);
    @memcpy(buf[pre.len .. pre.len + n], msg[0..n]);
    _ = usys.warn(glog, buf[0 .. pre.len + n]);
    usys.exit(255);
}

var glog: u64 = 0;
/// Grants land in slot order: log (0), the boot channel (1), clock (2).
const clock_h: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });

const max_servers = 4;
var servers: [max_servers][]const u8 = undefined;
var n_servers: usize = 0;
var serve = true;
/// Ask the time servers the network's DHCP lease names before the ones
/// in the settings (`lease_servers: false` turns it off).
var lease_servers = true;
var interval_s: u64 = 3600;
var settings_mem: [4 << 10]u8 = undefined;

const samples_per_server = 4;
const reply_wait_ms: u64 = 1000;
/// A server whose clock is this far from ours is still believed; the
/// RTC is trusted to the hour, so an offset beyond a day is a lie.
const max_offset_ms: i64 = 86_400_000;

var net: netcmds.Net = undefined;
var server_sock: ?u64 = null;

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

fn readSettings(text: []const u8) void {
    if (text.len == 0) return;
    var fba = std.heap.FixedBufferAllocator.init(&settings_mem);
    const a = fba.allocator();
    var ctx: u8 = 0;
    var it = mshl.Interp.init(a, a, .{ .ctx = @ptrCast(&ctx), .call = noHost });
    const v = it.parseData(text) catch return;
    if (v != .record) return;
    if (v.record.get("servers")) |list| {
        if (list == .list) for (list.list) |item| {
            if (item == .str and n_servers < max_servers) {
                servers[n_servers] = item.str;
                n_servers += 1;
            }
        };
    }
    if (v.record.get("serve")) |s| serve = s.asBool();
    if (v.record.get("lease_servers")) |s| lease_servers = s.asBool();
    if (v.record.get("interval")) |i| {
        if (i == .int and i.int >= 10) interval_s = @intCast(i.int);
    }
}

fn logLine(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var buf: [200]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&buf, fmt, args) catch "clock: (a line too long to log)");
}

/// The same line, said whatever the level: something failed or was refused.
fn warnLine(comptime fmt: []const u8, args: anytype) void {
    var buf: [200]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&buf, fmt, args) catch "clock: (a line too long to log)");
}

fn isoNow(buf: []u8) []const u8 {
    const ms = usys.wallMs() orelse return "unknown";
    return civil.isoText(buf, @intCast(ms / 1000));
}

/// Answer one SNTP question with our clock; nothing when we have none.
fn answer(d: netcmds.Net.Dgram) void {
    const s = server_sock orelse return;
    if (d.data.len < sntp.packet_len or (d.data[0] & 7) != 3) return; // a client's question only
    const now = usys.wallMs() orelse return;
    var req: [sntp.packet_len]u8 = undefined;
    @memcpy(&req, d.data[0..sntp.packet_len]);
    var rep: [sntp.packet_len]u8 = undefined;
    const stratum: u8 = if (usys.clockGet().source == .set) 3 else 2;
    sntp.buildReply(&rep, &req, stratum, now, usys.wallMs() orelse now);
    _ = net.udpSendRaw(s, d.from, d.port, &rep);
}

/// Drain the server socket: every waiting question answered.
fn serveWaiting() void {
    const s = server_sock orelse return;
    while (net.udpTryRecvRaw(s)) |d| answer(d);
}

/// The time this machine believes: the wall clock, or on a machine that
/// has none yet (no RTC, nothing learned) the time since boot, as if
/// boot had been the epoch — a server's offset from that is the date.
fn believed() u64 {
    if (usys.wallMs()) |ms| return ms;
    const hz = usys.cycleHz();
    return if (hz < 1000) 0 else usys.cycles() / (hz / 1000);
}

/// The time servers the leases name, in interface order.
fn leaseServers(out: *[8]u32) usize {
    var n: usize = 0;
    for (0..net.ifaceCount() orelse 0) |i| {
        const st = net.ifaceStatus(i) orelse continue;
        for (st.time_servers[0..st.n_time_servers]) |ip| {
            if (n == out.len) return n;
            out[n] = ip;
            n += 1;
        }
    }
    return n;
}

/// One exchange with a server: the sample it yields, or null.
fn ask(client: u64, to: [2]u64) ?sntp.Sample {
    const sent = believed();
    var req: [sntp.packet_len]u8 = undefined;
    sntp.buildRequest(&req, sent);
    if (net.udpSendRaw(client, to, 123, &req) != null) return null;
    const start = syscmds.nowMs();
    while (syscmds.nowMs() - start < @as(i64, @intCast(reply_wait_ms))) {
        // Our own questions may be to ourselves: keep serving meanwhile.
        serveWaiting();
        if (net.udpTryRecvRaw(client)) |d| {
            if (d.port != 123 or d.from[0] != to[0] or d.from[1] != to[1]) continue;
            const got = believed();
            const r = sntp.parseReply(d.data) catch continue;
            if (r.originate_ms != sent) continue; // not an answer to this question
            return sntp.sample(r, sent, got);
        }
        _ = net.waitFor(reply_wait_ms);
    }
    return null;
}

/// Ask one address; set the clock by the median of its best samples.
/// True when the clock was set.
fn syncFrom(client: u64, to: [2]u64, name: []const u8) bool {
    var samples: [samples_per_server]sntp.Sample = undefined;
    var n: usize = 0;
    // An address that never answers the first question is left
    // after that one (an IPv6 address behind a gateway that
    // cannot route it); the rest of the questions go to one that does.
    for (0..samples_per_server) |_| {
        if (ask(client, to)) |s| {
            samples[n] = s;
            n += 1;
        } else if (n == 0) break;
    }
    const best = sntp.choose(samples[0..n]) orelse return false;
    const c = usys.clockGet();
    // A machine with no clock has nothing to hold the answer against.
    if (c.source != .none and (best.offset_ms > max_offset_ms or best.offset_ms < -max_offset_ms)) {
        warnLine("clock: {s} is {d} ms away; not believed", .{ name, best.offset_ms });
        return false;
    }
    const base: i64 = if (c.source == .none) 0 else @intCast(c.boot_epoch_ms);
    // Nobody's clock reads earlier than this system's source was
    // written. SNTP is not authenticated: this stops whoever answers
    // from turning the date back past that, to a time when a
    // certificate since expired or revoked was still good.
    const said_ms: i64 = @as(i64, @intCast(believed())) + best.offset_ms;
    if (said_ms < @as(i64, @intCast(build_info.source_epoch_s)) * 1000) {
        warnLine("clock: {s} says a date before this system was built; not believed", .{name});
        return false;
    }
    if (usys.clockSet(clock_h, @intCast(@max(base + best.offset_ms, 0))) != .ok) {
        warnLine("clock: the kernel refused clock_set (no grant?)", .{});
        return false;
    }
    var when: [24]u8 = undefined;
    logLine("clock: synced from {s}: offset {d} ms, delay {d} ms, {d} samples; now {s}", .{ name, best.offset_ms, best.delay_ms, n, isoNow(&when) });
    return true;
}

/// Ask the lease's time servers, then each configured one in turn,
/// until one answers well. True when one did.
fn sync(client: u64) bool {
    if (lease_servers) {
        var ips: [8]u32 = undefined;
        for (ips[0..leaseServers(&ips)]) |ip| {
            var nb: [40]u8 = undefined;
            const name = std.fmt.bufPrint(&nb, "the lease's {d}.{d}.{d}.{d}", .{ ip >> 24, (ip >> 16) & 0xff, (ip >> 8) & 0xff, ip & 0xff }) catch "the lease's server";
            if (syncFrom(client, shared.v4Words(ip), name)) return true;
        }
    }
    for (servers[0..n_servers]) |name| {
        const addrs = switch (net.addressesOf(name)) {
            .addresses => |r| r,
            .failed => |m| {
                warnLine("clock: {s}: {s}", .{ name, m });
                continue;
            },
        };
        for (addrs.words[0..addrs.n]) |to| if (syncFrom(client, to, name)) return true;
    }
    warnLine("clock: no server answered", .{});
    return false;
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    readSettings(setup.data());
    {
        var when: [24]u8 = undefined;
        const c = usys.clockGet();
        logLine("clock: at boot the kernel says {s} ({s})", .{ isoNow(&when), @tagName(c.source) });
    }
    if (!setup.has(.net)) {
        logLine("clock: no network view; the RTC's time stands", .{});
        while (true) usys.sleepMs(60_000);
    }
    net = netcmds.Net.init(setup.cap(.net));
    if (serve) {
        server_sock = switch (net.udpBindRaw(123)) {
            .sock => |s| s,
            .failed => |m| blk: {
                warnLine("clock: cannot serve sntp: {s}", .{m});
                break :blk null;
            },
        };
    }
    const client = switch (net.udpBindRaw(0)) {
        .sock => |s| s,
        .failed => |m| {
            warnLine("clock: no client socket: {s}", .{m});
            usys.exit(1);
        },
    };
    if (usys.wallMs() == null) logLine("clock: no RTC; asking the network", .{});
    // Serving whoever asks, asking again every interval; until the
    // first answer (a peer that is still booting, a machine with no
    // RTC) asking again every ten seconds.
    // Nobody is asked before an interface has an address: the network
    // service rings this view's bell when one changes, so the first
    // question goes when the lease arrives and not ten seconds of
    // unanswerable lookups later.
    net.watchIfaces();
    var last_try: ?i64 = null;
    var synced = false;
    while (true) {
        const now = syscmds.nowMs();
        const due: i64 = if (!synced) 10_000 else @intCast(interval_s * 1000);
        if ((n_servers > 0 or lease_servers) and (synced or net.anyIfaceUp()) and (last_try == null or now - last_try.? >= due)) {
            synced = sync(client) or synced;
            last_try = syscmds.nowMs();
        }
        serveWaiting();
        // Sleep until a datagram or a tenth of the interval, whichever
        // first — or, with no answer yet, until the next try is due
        // (this slept the tenth regardless, so a machine that asked
        // before its network was up asked again six minutes later).
        _ = net.waitFor(if (synced) @max(interval_s * 100, 1000) else 10_000);
    }
}
