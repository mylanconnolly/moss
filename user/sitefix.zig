//! sitefix — the list service's drill fixture: an https server on
//! loopback (port 8444, the web fixture's certificate for
//! www.moss.test) serving synthetic lists of known-bad sites, every
//! name under `example` or `test`. Nothing here is a real list.
//!
//!   /phish.txt   a domain list whose answers walk a script, one request
//!                after another, so the drill sees each case once:
//!                generation 1 (ETag "g1"); 304 to a request carrying
//!                "g1"; generation 2 ("g2"); a body cut short (the
//!                update fails, generation 2 answers on); then 304 to
//!                "g2" or generation 2.
//!   /hosts.txt   a hosts file (exact names).
//!   /urls.txt    URLs, sent chunked (host and path).
//!   /adblock.txt adblock rules: two `||host^`, the rest to skip.
//!   /big.txt     two million names, `s0000000.test` to `s1999999.test`,
//!                made as they are sent (28 MB; never stored anywhere).
//!
//! One connection at a time, closed after its answer.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const netcmds = @import("netcmds.zig");
const tlscmds = @import("tlscmds.zig");
const mosslib = @import("mosslib");
const http = mosslib.http;

comptime {
    asm (usys.imageHeader("sitefix"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(msg: []const u8, _: ?usize) noreturn {
    _ = usys.warn(glog, "sitefix: panic");
    _ = usys.warn(glog, msg);
    usys.exit(255);
}

var glog: u64 = 0;

fn logf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&b, fmt, args) catch "sitefix: (line too long)");
}

pub const port = 8444;
pub const big_entries = 2_000_000;
const big_line = 14; // "s0000000.test\n"

const phish_g1 = "# a synthetic phishing list, generation 1\nphish-one.example\nlogin-verify.test\n";
const phish_g2 = "# generation 2\nphish-two.example\nlogin-verify.test\nnot a name!\n";
const hosts =
    \\# a synthetic hosts file
    \\127.0.0.1 localhost
    \\0.0.0.0 dropper.example
    \\0.0.0.0 c2.evil.test  # an inline note
    \\::1 ip6-localhost
    \\
;
const urls = "# synthetic URLs\nhttp://files.example/bins/payload.exe\nhttps://login.example.test/account/verify?id=7\n";
const adblock = "[Adblock Plus 2.0]\n! synthetic\n||tracker.test^\n||ads.example^\n||opts.example^$third-party\n@@||allowed.example^\nexample.com##.banner\n";

var phish_asks: u32 = 0;
var net: netcmds.Net = undefined;
var req_buf: [8192]u8 = undefined;
var req_mem: [16 << 10]u8 = undefined;
var out_mem: [8 << 10]u8 = undefined;
var chunk: [16 << 10]u8 = undefined;

fn send(c: tlscmds.Conn, data: []const u8) bool {
    return tlscmds.sendAll(c, data) == null;
}

fn head(c: tlscmds.Conn, status: u16, len: usize, etag: ?[]const u8, chunked: bool) bool {
    var fba = std.heap.FixedBufferAllocator.init(&out_mem);
    const a = fba.allocator();
    var out: std.ArrayList(u8) = .empty;
    var hs: [3]http.Header = undefined;
    var n: usize = 0;
    hs[n] = .{ .name = "Content-Type", .value = "text/plain" };
    n += 1;
    if (etag) |e| {
        hs[n] = .{ .name = "ETag", .value = e };
        n += 1;
    }
    if (chunked) {
        out.appendSlice(a, "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n") catch return false;
    } else {
        http.formatHead(a, &out, status, hs[0..n], len, false, null) catch return false;
    }
    return send(c, out.items);
}

fn whole(c: tlscmds.Conn, body: []const u8, etag: ?[]const u8) void {
    if (head(c, 200, body.len, etag, false)) _ = send(c, body);
}

fn big(c: tlscmds.Conn) void {
    if (!head(c, 200, big_entries * big_line, null, false)) return;
    const per = chunk.len / big_line;
    var i: usize = 0;
    const t0 = usys.nowMs();
    while (i < big_entries) {
        const k: usize = @min(per, big_entries - i);
        for (0..k) |j| _ = std.fmt.bufPrint(chunk[j * big_line ..][0..big_line], "s{d:0>7}.test\n", .{i + j}) catch unreachable;
        if (!send(c, chunk[0 .. k * big_line])) {
            logf("sitefix: /big.txt: the reader went away after {d} names", .{i});
            return;
        }
        i += k;
    }
    logf("sitefix: /big.txt: {d} names ({d} bytes) sent in {d} ms", .{ big_entries, big_entries * big_line, usys.nowMs() - t0 });
}

fn phish(c: tlscmds.Conn, inm: ?[]const u8) void {
    phish_asks += 1;
    const ask = phish_asks;
    const has = struct {
        fn f(v: ?[]const u8, want: []const u8) bool {
            return if (v) |x| std.mem.eql(u8, x, want) else false;
        }
    }.f;
    const what: []const u8 = switch (ask) {
        1 => "generation 1",
        2 => if (has(inm, "\"g1\"")) "not modified" else "generation 1",
        3 => "generation 2",
        4 => "cut short",
        else => if (has(inm, "\"g2\"")) "not modified" else "generation 2",
    };
    logf("sitefix: /phish.txt ask {d} (If-None-Match {s}): {s}", .{ ask, inm orelse "-", what });
    if (std.mem.eql(u8, what, "generation 1")) return whole(c, phish_g1, "\"g1\"");
    if (std.mem.eql(u8, what, "generation 2")) return whole(c, phish_g2, "\"g2\"");
    if (std.mem.eql(u8, what, "not modified")) {
        _ = head(c, 304, 0, if (ask == 2) "\"g1\"" else "\"g2\"", false);
        return;
    }
    // Five thousand bytes promised, forty sent, and the connection closed.
    if (head(c, 200, 5000, "\"g3\"", false)) _ = send(c, "phish-three.example\nphish-four.example\n\n");
}

fn chunkedUrls(c: tlscmds.Conn) void {
    if (!head(c, 200, 0, null, true)) return;
    // In three chunks, one split mid-line.
    const cut = 20;
    var b: [256]u8 = undefined;
    const parts = [_][]const u8{ urls[0..cut], urls[cut..], "" };
    for (parts) |p| {
        const s = std.fmt.bufPrint(&b, "{x}\r\n{s}\r\n", .{ p.len, p }) catch return;
        if (!send(c, s)) return;
    }
}

fn serveOne(c: tlscmds.Conn) void {
    var have: usize = 0;
    var fba = std.heap.FixedBufferAllocator.init(&req_mem);
    const req = while (true) {
        fba.reset();
        switch (http.parseRequest(fba.allocator(), req_buf[0..have]) catch return) {
            .done => |r| break r,
            .incomplete => {},
        }
        if (have == req_buf.len) return;
        switch (tlscmds.recvSomeFor(c, 10_000)) {
            .data => |d| {
                const n = @min(d.len, req_buf.len - have);
                @memcpy(req_buf[have .. have + n], d[0..n]);
                have += n;
            },
            else => return,
        }
    };
    const inm = http.headerValue(req.headers, "if-none-match");
    const p = req.path;
    if (std.mem.eql(u8, p, "/phish.txt")) return phish(c, inm);
    if (std.mem.eql(u8, p, "/hosts.txt")) return whole(c, hosts, null);
    if (std.mem.eql(u8, p, "/urls.txt")) return chunkedUrls(c);
    if (std.mem.eql(u8, p, "/adblock.txt")) return whole(c, adblock, null);
    if (std.mem.eql(u8, p, "/big.txt")) return big(c);
    whole(c, "not here\n", null);
}

export fn umain(log_h: u64, chan_h: u64, _: u64, _: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    if (!setup.has(.net)) {
        _ = usys.warn(glog, "sitefix: no network view");
        usys.exit(1);
    }
    tlscmds.setIdentity(setup.file(.cert) orelse "", setup.secret());
    net = netcmds.Net.init(setup.cap(.net));
    if (!net.attach()) usys.exit(2);
    const rep = netcmds.ncallPub(&net, .{ .tcp_listen = .{ .port = port } }) orelse usys.exit(3);
    const listener = switch (rep) {
        .num => |x| x.n,
        else => {
            _ = usys.warn(glog, "sitefix: cannot listen");
            usys.exit(4);
        },
    };
    net.watch(listener);
    logf("sitefix: serving synthetic lists on :{d}", .{port});
    while (true) {
        const c = switch (tlscmds.accept(&net, listener)) {
            .conn => |x| x,
            .failed => |m| {
                logf("sitefix: accept: {s}", .{m});
                continue;
            },
        };
        serveOne(c);
        tlscmds.close(c);
    }
}
