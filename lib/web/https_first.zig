//! HTTPS first: which `http://` navigations a browser tries over
//! `https://` before loading them as they are, as Firefox's and
//! Chrome's HTTPS upgrades do. The decision is pure and lives here so
//! the tests can say exactly what is upgraded and what is exempt; the
//! browser owns the policy (its page leaf asks for it), and its broker
//! (`user/webhost.zig`) performs the try and the visible fallback.
//!
//! Upgraded: an `http://` URL whose host is a dotted name, on the
//! default port (none written, or `:80`). The https URL is the same URL
//! with the scheme `https` and the `:80` dropped (443 is https's
//! default). Exempt, as Chrome exempts them: IP literals (IPv4, IPv6,
//! and anything whose last label is a number, which the URL standard
//! reads as IPv4), `localhost` and any `*.localhost`, single-label names
//! (`intranet`, `printer`), and any explicit port other than 80 — a
//! site on a port of its own has no https twin to guess at. Anything
//! not `http://` is not this module's business.
const std = @import("std");

/// Why an `http://` URL is loaded as it is: the URL's own reasons,
/// then the mode's (`off`, or `explicit`: the user's own `http://`
/// under `upgrade`).
pub const Exempt = enum { not_http, malformed, ip_literal, localhost, single_label, port, off, explicit };

/// The browser's HTTPS mode, one value: `upgrade` (the default) tries
/// every navigation's http URL over https first except one the user
/// wrote out as `http://`; `strict` tries that one too; `off` tries
/// none. The URL's exemptions hold in both modes that try.
pub const Mode = enum {
    off,
    upgrade,
    strict,

    pub const default: Mode = .upgrade;

    /// A mode by name ("upgrade", "strict", "off"); anything else is
    /// the default.
    pub fn parse(name: []const u8) Mode {
        return std.meta.stringToEnum(Mode, name) orelse default;
    }
};

/// The verdict for a navigation hop under `mode`: `explicit` says the
/// URL is the user's own `http://` (a typed address, a bookmark — the
/// first hop of such a load; never a link or a redirect).
pub fn decideFor(mode: Mode, explicit: bool, url: []const u8, out: []u8) Verdict {
    switch (mode) {
        .off => return .{ .exempt = .off },
        .upgrade => if (explicit) return .{ .exempt = .explicit },
        .strict => {},
    }
    return decide(url, out);
}

pub const Verdict = union(enum) {
    /// Try this URL first (it is in the caller's `out`).
    upgrade: []const u8,
    exempt: Exempt,
};

/// The verdict for `url`, writing the https URL into `out`. A URL that
/// does not fit `out` is `malformed` (never cut).
pub fn decide(url: []const u8, out: []u8) Verdict {
    const scheme = "http://";
    if (url.len < scheme.len or !std.ascii.eqlIgnoreCase(url[0..scheme.len], scheme)) return .{ .exempt = .not_http };
    const rest = url[scheme.len..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..end];
    const tail = rest[end..];
    // userinfo@host:port
    const at = std.mem.lastIndexOfScalar(u8, authority, '@');
    const userinfo = if (at) |i| authority[0 .. i + 1] else "";
    const hostport = if (at) |i| authority[i + 1 ..] else authority;
    if (hostport.len == 0) return .{ .exempt = .malformed };
    if (hostport[0] == '[') return .{ .exempt = .ip_literal };
    var host = hostport;
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| {
        const port = hostport[c + 1 ..];
        host = hostport[0..c];
        if (port.len > 0) {
            const n = std.fmt.parseInt(u32, port, 10) catch return .{ .exempt = .malformed };
            if (n != 80) return .{ .exempt = .port };
        }
    }
    if (host.len == 0) return .{ .exempt = .malformed };
    if (exemptHost(host)) |why| return .{ .exempt = why };
    const https = "https://";
    const len = https.len + userinfo.len + host.len + tail.len;
    if (len > out.len) return .{ .exempt = .malformed };
    var w: usize = 0;
    for ([_][]const u8{ https, userinfo, host, tail }) |part| {
        @memcpy(out[w .. w + part.len], part);
        w += part.len;
    }
    return .{ .upgrade = out[0..w] };
}

/// Whether a host name (no port, no brackets) is exempt, and why.
pub fn exemptHost(host_in: []const u8) ?Exempt {
    // A fully qualified name's root dot says nothing about the name.
    const host = if (host_in.len > 1 and host_in[host_in.len - 1] == '.') host_in[0 .. host_in.len - 1] else host_in;
    if (host.len == 0) return .malformed;
    if (std.mem.indexOfScalar(u8, host, ':') != null) return .ip_literal;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .localhost;
    if (host.len > ".localhost".len and std.ascii.endsWithIgnoreCase(host, ".localhost")) return .localhost;
    const dot = std.mem.lastIndexOfScalar(u8, host, '.') orelse return .single_label;
    // The URL standard parses a host whose last label is a number
    // (decimal, or 0x hex) as an IPv4 address.
    const last = host[dot + 1 ..];
    if (last.len > 0 and isNumber(last)) return .ip_literal;
    return null;
}

fn isNumber(label: []const u8) bool {
    if (label.len >= 2 and label[0] == '0' and (label[1] == 'x' or label[1] == 'X')) {
        for (label[2..]) |ch| if (!std.ascii.isHex(ch)) return false;
        return true;
    }
    for (label) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// The host of an http(s) URL as it decides (lowercase is the caller's
/// business; serialized URLs are lowercase already): what a broker
/// remembers a fallback by.
pub fn hostOf(url: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return "";
    const rest = url[sep + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var hostport = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, hostport, '@')) |i| hostport = hostport[i + 1 ..];
    if (hostport.len > 0 and hostport[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return hostport;
        return hostport[0 .. close + 1];
    }
    if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| return hostport[0..c];
    return hostport;
}

/// The hosts that answered no working https this session, so the next
/// navigation to one goes straight to http without paying the try
/// again. Memory only, oldest forgotten first.
pub fn Remembered(comptime slots: usize, comptime host_max: usize) type {
    return struct {
        const Self = @This();
        names: [slots][host_max]u8 = undefined,
        lens: [slots]u8 = @splat(0),
        next: usize = 0,

        pub fn has(r: *const Self, host: []const u8) bool {
            for (r.lens, 0..) |l, i| if (l > 0 and std.ascii.eqlIgnoreCase(r.names[i][0..l], host)) return true;
            return false;
        }

        pub fn add(r: *Self, host: []const u8) void {
            if (host.len == 0 or host.len > host_max or r.has(host)) return;
            const i = r.next % slots;
            @memcpy(r.names[i][0..host.len], host);
            r.lens[i] = @intCast(host.len);
            r.next = (r.next + 1) % slots;
        }
    };
}

fn expectUpgrade(url: []const u8, want: []const u8) !void {
    var buf: [256]u8 = undefined;
    switch (decide(url, &buf)) {
        .upgrade => |u| try std.testing.expectEqualStrings(want, u),
        .exempt => |why| {
            std.debug.print("{s}: exempt ({s}), wanted {s}\n", .{ url, @tagName(why), want });
            return error.TestUnexpectedResult;
        },
    }
}

fn expectExempt(url: []const u8, want: Exempt) !void {
    var buf: [256]u8 = undefined;
    switch (decide(url, &buf)) {
        .upgrade => |u| {
            std.debug.print("{s}: upgraded to {s}, wanted exempt ({s})\n", .{ url, u, @tagName(want) });
            return error.TestUnexpectedResult;
        },
        .exempt => |why| try std.testing.expectEqual(want, why),
    }
}

test "https first: a dotted name on the default port is tried over https" {
    try expectUpgrade("http://example.com/", "https://example.com/");
    try expectUpgrade("http://example.com", "https://example.com");
    try expectUpgrade("http://www.moss.test/about.html?q=1#top", "https://www.moss.test/about.html?q=1#top");
    try expectUpgrade("http://example.com:80/x", "https://example.com/x");
    try expectUpgrade("http://example.com:/x", "https://example.com/x");
    try expectUpgrade("HTTP://Example.COM/", "https://Example.COM/");
    try expectUpgrade("http://user:pw@example.com/", "https://user:pw@example.com/");
    try expectUpgrade("http://example.com.?a", "https://example.com.?a");
    try expectUpgrade("http://a.b.c.example/p", "https://a.b.c.example/p");
    // A label that merely starts with digits is a name, not an address.
    try expectUpgrade("http://1password.com/", "https://1password.com/");
    try expectUpgrade("http://example.123abc/", "https://example.123abc/");
}

test "https first: addresses, localhost, single labels and other ports are exempt" {
    try expectExempt("http://127.0.0.1/", .ip_literal);
    try expectExempt("http://10.0.2.2:80/", .ip_literal);
    try expectExempt("http://[::1]/", .ip_literal);
    try expectExempt("http://[fdcc::1]:8080/", .ip_literal);
    try expectExempt("http://0x7f.1/", .ip_literal);
    try expectExempt("http://localhost/", .localhost);
    try expectExempt("http://LOCALHOST:80/", .localhost);
    try expectExempt("http://app.localhost/", .localhost);
    try expectExempt("http://intranet/", .single_label);
    try expectExempt("http://printer./", .single_label);
    try expectExempt("http://www.moss.test:8080/", .port);
    try expectExempt("http://example.com:443/", .port);
    try expectExempt("http://example.com:8443/x", .port);
    try expectExempt("http://example.com:x/", .malformed);
    try expectExempt("http:///x", .malformed);
    try expectExempt("https://example.com/", .not_http);
    try expectExempt("ftp://example.com/", .not_http);
    try expectExempt("example.com", .not_http);
}

test "https first: the mode decides before the URL does" {
    var buf: [256]u8 = undefined;
    const url = "http://example.com/";
    // upgrade: links and redirects (not explicit) are tried; the user's
    // own http:// is loaded as written.
    try std.testing.expectEqualStrings("https://example.com/", decideFor(.upgrade, false, url, &buf).upgrade);
    try std.testing.expectEqual(Verdict{ .exempt = .explicit }, decideFor(.upgrade, true, url, &buf));
    // strict: the user's own http:// is tried too.
    try std.testing.expectEqualStrings("https://example.com/", decideFor(.strict, true, url, &buf).upgrade);
    try std.testing.expectEqualStrings("https://example.com/", decideFor(.strict, false, url, &buf).upgrade);
    // off: nothing.
    try std.testing.expectEqual(Verdict{ .exempt = .off }, decideFor(.off, false, url, &buf));
    try std.testing.expectEqual(Verdict{ .exempt = .off }, decideFor(.off, true, url, &buf));
    // The URL's exemptions hold in every mode that tries.
    for ([_]Mode{ .upgrade, .strict }) |m| {
        try std.testing.expectEqual(Verdict{ .exempt = .ip_literal }, decideFor(m, false, "http://10.0.2.2/", &buf));
        try std.testing.expectEqual(Verdict{ .exempt = .localhost }, decideFor(m, false, "http://localhost/", &buf));
        try std.testing.expectEqual(Verdict{ .exempt = .single_label }, decideFor(m, false, "http://intranet/", &buf));
        try std.testing.expectEqual(Verdict{ .exempt = .port }, decideFor(m, false, "http://example.com:8080/", &buf));
    }
    try std.testing.expectEqual(Verdict{ .exempt = .port }, decideFor(.strict, true, "http://example.com:8080/", &buf));
    try std.testing.expectEqual(Mode.strict, Mode.parse("strict"));
    try std.testing.expectEqual(Mode.off, Mode.parse("off"));
    try std.testing.expectEqual(Mode.upgrade, Mode.parse("upgrade"));
    try std.testing.expectEqual(Mode.upgrade, Mode.parse("sometimes"));
}

test "https first: a URL too long for the buffer is not cut" {
    var small: [16]u8 = undefined;
    try std.testing.expectEqual(Verdict{ .exempt = .malformed }, decide("http://example.com/a-long-path", &small));
}

test "https first: the host a fallback is remembered by" {
    try std.testing.expectEqualStrings("example.com", hostOf("http://example.com/x"));
    try std.testing.expectEqualStrings("example.com", hostOf("https://u@example.com:443?q"));
    try std.testing.expectEqualStrings("[::1]", hostOf("http://[::1]:80/"));
    var r: Remembered(2, 32) = .{};
    try std.testing.expect(!r.has("a.test"));
    r.add("a.test");
    r.add("A.TEST");
    try std.testing.expect(r.has("a.test"));
    r.add("b.test");
    r.add("c.test"); // the oldest goes
    try std.testing.expect(!r.has("a.test"));
    try std.testing.expect(r.has("b.test") and r.has("c.test"));
    r.add("x" ** 40); // too long to keep: not kept, nothing else lost
    try std.testing.expect(r.has("b.test") and r.has("c.test"));
}
