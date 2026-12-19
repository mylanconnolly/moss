//! What a document's place among frames decides, as pure functions the
//! page host and the engine share: the `Referer` a request carries and
//! `document.referrer` (Referrer Policy, W3C, §3 and §8.3 "determine
//! request's referrer"), the `Sec-Fetch-Site` relation (Fetch Metadata
//! Request Headers, W3C, §2), and whether a document may be shown in a
//! frame at all (`X-Frame-Options`, RFC 7034 and HTML §7.1.7 "the
//! X-Frame-Options header"; CSP Level 3 §6.4.2 `frame-ancestors`). The
//! host applies them to its own record of a page's documents; nothing
//! here trusts a page.
const std = @import("std");
const cookies = @import("cookies.zig");

/// Referrer Policy §3: the policies, by their wire number (`open`'s
/// bits 60..62). `default` is the spec's empty policy, which is
/// `strict-origin-when-cross-origin` (§3's default, as browsers ship).
pub const Policy = enum(u3) {
    default = 0,
    no_referrer = 1,
    origin = 2,
    same_origin = 3,
    strict_origin = 4,
    no_referrer_when_downgrade = 5,
    origin_when_cross_origin = 6,
    unsafe_url = 7,

    const names = [_]struct { []const u8, Policy }{
        .{ "no-referrer", .no_referrer },
        .{ "origin", .origin },
        .{ "same-origin", .same_origin },
        .{ "strict-origin", .strict_origin },
        .{ "no-referrer-when-downgrade", .no_referrer_when_downgrade },
        .{ "origin-when-cross-origin", .origin_when_cross_origin },
        .{ "strict-origin-when-cross-origin", .default },
        .{ "unsafe-url", .unsafe_url },
    };

    /// One token (an attribute's value), or null when it is not one.
    pub fn parseToken(t_in: []const u8) ?Policy {
        const t = std.mem.trim(u8, t_in, " \t\r\n");
        for (names) |n| if (std.ascii.eqlIgnoreCase(n[0], t)) return n[1];
        return null;
    }

    /// The `Referrer-Policy` header (§4.1): a comma list whose last
    /// token that is a policy wins; null when none is.
    pub fn parseHeader(v: []const u8) ?Policy {
        var out: ?Policy = null;
        var it = std.mem.splitScalar(u8, v, ',');
        while (it.next()) |t| if (parseToken(t)) |p| {
            out = p;
        };
        return out;
    }
};

/// `scheme://host[:port]` and whether it is potentially trustworthy.
fn originOf(url: []const u8) []const u8 {
    return cookies.originText(url);
}

fn trustworthy(url: []const u8) bool {
    var hb: [256]u8 = undefined;
    const t = cookies.target(url, &hb) orelse return false;
    return t.secure();
}

/// §8.3 steps: the referrer a request from a document at `from` to `to`
/// carries under `policy`, into `buf` (a URL stripped of its fragment
/// and credentials, or an origin with a "/"); null for none. Only
/// http(s) documents refer (§8.3 step 2: an opaque origin or a local
/// scheme sends nothing).
pub fn referrer(policy: Policy, from: []const u8, to: []const u8, buf: []u8) ?[]const u8 {
    if (!(std.ascii.startsWithIgnoreCase(from, "http://") or std.ascii.startsWithIgnoreCase(from, "https://"))) return null;
    // The full form: no fragment, no user info (§8.4 "strip url").
    const no_frag = from[0 .. std.mem.indexOfScalar(u8, from, '#') orelse from.len];
    const sep = std.mem.indexOf(u8, no_frag, "://").? + 3;
    const auth_end = sep + (std.mem.indexOfAny(u8, no_frag[sep..], "/?") orelse no_frag.len - sep);
    var full_start = sep;
    if (std.mem.lastIndexOfScalar(u8, no_frag[sep..auth_end], '@')) |at| full_start = sep + at + 1;
    var fb: [4096]u8 = undefined;
    const full = std.fmt.bufPrint(&fb, "{s}{s}", .{ no_frag[0..sep], no_frag[full_start..] }) catch return null;
    const o_text = originOf(full);
    const host_only = std.mem.eql(u8, o_text, full);
    var ob: [600]u8 = undefined;
    const origin_only = std.fmt.bufPrint(&ob, "{s}/", .{o_text}) catch return null;
    const same = cookies.sameOrigin(full, to);
    const downgrade = trustworthy(full) and !trustworthy(to);
    const use_origin = switch (policy) {
        .no_referrer => return null,
        .unsafe_url => false,
        .origin => true,
        .same_origin => if (same) false else return null,
        .strict_origin => if (downgrade) return null else true,
        .no_referrer_when_downgrade => if (downgrade) return null else false,
        .origin_when_cross_origin => !same,
        .default => if (same) false else if (downgrade) return null else true,
    };
    if (!use_origin) return if (host_only) (std.fmt.bufPrint(buf, "{s}/", .{full}) catch null) else (std.fmt.bufPrint(buf, "{s}", .{full}) catch null);
    if (origin_only.len > buf.len) return null;
    @memcpy(buf[0..origin_only.len], origin_only);
    return buf[0..origin_only.len];
}

/// Fetch Metadata §2.4 `Sec-Fetch-Site`: how the request's URL stands to
/// its initiator's origin (`initiator` a URL or origin; empty: the user
/// asked, "none").
pub const Site = enum {
    same_origin,
    same_site,
    cross_site,
    none,

    pub fn word(s: Site) []const u8 {
        return switch (s) {
            .same_origin => "same-origin",
            .same_site => "same-site",
            .cross_site => "cross-site",
            .none => "none",
        };
    }

    /// The worse of two (a redirect chain's §2.4 step 4: once cross-site,
    /// always).
    pub fn worst(a: Site, b: Site) Site {
        if (a == .none) return b;
        if (b == .none) return a;
        return @enumFromInt(@max(@intFromEnum(a), @intFromEnum(b)));
    }
};

pub fn site(initiator: []const u8, url: []const u8) Site {
    if (initiator.len == 0) return .none;
    if (cookies.sameOrigin(initiator, url)) return .same_origin;
    if (cookies.sameSite(initiator, url)) return .same_site;
    return .cross_site;
}

/// Why a document may not be framed.
pub const Verdict = enum {
    allowed,
    /// `X-Frame-Options: DENY`.
    xfo_deny,
    /// `X-Frame-Options: SAMEORIGIN`, and an ancestor of another origin.
    xfo_sameorigin,
    /// `Content-Security-Policy: frame-ancestors` names no ancestor's
    /// origin (or `'none'`).
    csp,

    pub fn word(v: Verdict) []const u8 {
        return switch (v) {
            .allowed => "allowed",
            .xfo_deny => "X-Frame-Options: DENY",
            .xfo_sameorigin => "X-Frame-Options: SAMEORIGIN, and an ancestor of another origin",
            .csp => "Content-Security-Policy frame-ancestors",
        };
    }
};

/// Whether a document from `url` may be shown in a frame whose
/// ancestors' URLs (parent first, the top-level document last) are
/// `ancestors`. `xfo` is the `X-Frame-Options` value (several headers
/// joined by commas), `csps` each `Content-Security-Policy` header's
/// value. A `frame-ancestors` directive in any enforced policy decides
/// and `X-Frame-Options` is then ignored (CSP3 §6.4.2, HTML §7.1.7 step
/// 2); an X-Frame-Options value that is not DENY or SAMEORIGIN (an
/// `ALLOW-FROM`, a typo) is ignored, as browsers do, and conflicting
/// values are a DENY (HTML §7.1.7 step 4).
pub fn framing(xfo: ?[]const u8, csps: []const []const u8, url: []const u8, ancestors: []const []const u8) Verdict {
    var had_csp = false;
    for (csps) |policy| {
        var dirs = std.mem.splitScalar(u8, policy, ';');
        while (dirs.next()) |d_raw| {
            const d = std.mem.trim(u8, d_raw, " \t");
            var toks = std.mem.tokenizeAny(u8, d, " \t");
            const name = toks.next() orelse continue;
            if (!std.ascii.eqlIgnoreCase(name, "frame-ancestors")) continue;
            had_csp = true;
            const list = toks.rest();
            for (ancestors) |a| if (!sourceListAllows(list, a, url)) return .csp;
            break; // the first frame-ancestors of a policy counts
        }
    }
    if (had_csp) return .allowed;
    const v = xfo orelse return .allowed;
    var deny = false;
    var same = false;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t");
        if (std.ascii.eqlIgnoreCase(t, "deny")) deny = true else if (std.ascii.eqlIgnoreCase(t, "sameorigin")) same = true else if (t.len > 0 and !std.ascii.startsWithIgnoreCase(t, "allow-from")) {
            // An invalid value: HTML §7.1.7 ignores the whole header.
            return .allowed;
        }
    }
    if (deny) return .xfo_deny;
    if (same) for (ancestors) |a| if (!cookies.sameOrigin(a, url)) return .xfo_sameorigin;
    return .allowed;
}

/// CSP3 §6.7.2.5 "does url match source list" for one ancestor's origin
/// (`a`), the protected document's own URL being `self`.
fn sourceListAllows(list: []const u8, a: []const u8, self: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t");
    while (it.next()) |src| {
        if (std.ascii.eqlIgnoreCase(src, "'none'")) return false;
        if (std.mem.eql(u8, src, "*")) {
            // `*` matches any http(s) URL (and the protected's scheme).
            if (std.ascii.startsWithIgnoreCase(a, "http:") or std.ascii.startsWithIgnoreCase(a, "https:")) return true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(src, "'self'")) {
            if (cookies.sameOrigin(a, self)) return true;
            // An https upgrade of self matches too (§6.7.2.8).
            if (std.ascii.startsWithIgnoreCase(self, "http://") and std.ascii.startsWithIgnoreCase(a, "https://") and
                std.ascii.eqlIgnoreCase(originOf(self)[7..], originOf(a)[8..])) return true;
            continue;
        }
        if (hostSourceMatches(src, a)) return true;
    }
    return false;
}

/// A scheme-source (`https:`) or host-source (`[scheme://]host[:port]`,
/// the host possibly `*.`-prefixed, the port possibly `*`) against an
/// origin's URL.
fn hostSourceMatches(src: []const u8, a: []const u8) bool {
    var hb: [256]u8 = undefined;
    const t = cookies.target(a, &hb) orelse return false;
    const a_port = portOf(a);
    // scheme-source
    if (src.len > 1 and src[src.len - 1] == ':' and std.mem.indexOf(u8, src, "/") == null) {
        const sch = src[0 .. src.len - 1];
        return std.ascii.eqlIgnoreCase(sch, t.scheme) or (std.ascii.eqlIgnoreCase(sch, "http") and std.ascii.eqlIgnoreCase(t.scheme, "https"));
    }
    var rest = src;
    var scheme: ?[]const u8 = null;
    if (std.mem.indexOf(u8, rest, "://")) |i| {
        scheme = rest[0..i];
        rest = rest[i + 3 ..];
    }
    if (std.mem.indexOfScalar(u8, rest, '/')) |i| rest = rest[0..i]; // a path is ignored for an origin
    var host = rest;
    var port: ?[]const u8 = null;
    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |i| {
        host = rest[0..i];
        port = rest[i + 1 ..];
    }
    if (scheme) |s| {
        if (!(std.ascii.eqlIgnoreCase(s, t.scheme) or (std.ascii.eqlIgnoreCase(s, "http") and std.ascii.eqlIgnoreCase(t.scheme, "https")))) return false;
    } else if (!(std.ascii.eqlIgnoreCase(t.scheme, "http") or std.ascii.eqlIgnoreCase(t.scheme, "https"))) return false;
    if (std.mem.startsWith(u8, host, "*.")) {
        const suffix = host[1..];
        if (!(t.host.len > suffix.len and std.ascii.endsWithIgnoreCase(t.host, suffix))) return false;
    } else if (!std.ascii.eqlIgnoreCase(host, t.host)) return false;
    if (port) |pt| {
        if (std.mem.eql(u8, pt, "*")) return true;
        const want = std.fmt.parseInt(u16, pt, 10) catch return false;
        return want == a_port;
    }
    // No port: the scheme's default (or an upgrade's 443).
    return a_port == defaultPort(t.scheme) or (scheme != null and std.ascii.eqlIgnoreCase(scheme.?, "http") and a_port == 443);
}

fn defaultPort(scheme: []const u8) u16 {
    return if (std.ascii.eqlIgnoreCase(scheme, "https")) 443 else 80;
}

fn portOf(url: []const u8) u16 {
    const o = originOf(url);
    const sep = std.mem.indexOf(u8, o, "://") orelse return 0;
    const auth = o[sep + 3 ..];
    if (auth.len > 0 and auth[auth.len - 1] == ']') return defaultPort(o[0..sep]);
    if (std.mem.lastIndexOfScalar(u8, auth, ':')) |i| return std.fmt.parseInt(u16, auth[i + 1 ..], 10) catch 0;
    return defaultPort(o[0..sep]);
}

test "framing: referrer policy, the default and the rest" {
    var b: [512]u8 = undefined;
    const t = std.testing;
    try t.expectEqualStrings("https://a.test/p?q=1", referrer(.default, "https://user:pw@a.test/p?q=1#f", "https://a.test/x", &b).?);
    try t.expectEqualStrings("https://a.test/", referrer(.default, "https://a.test/p?q=1", "https://b.test/x", &b).?);
    try t.expect(referrer(.default, "https://a.test/p", "http://b.test/x", &b) == null);
    try t.expect(referrer(.no_referrer, "https://a.test/p", "https://a.test/x", &b) == null);
    try t.expectEqualStrings("https://a.test/p", referrer(.unsafe_url, "https://a.test/p#x", "http://b.test/", &b).?);
    try t.expectEqualStrings("https://a.test/", referrer(.origin, "https://a.test/p", "https://a.test/", &b).?);
    try t.expect(referrer(.same_origin, "https://a.test/p", "https://b.test/", &b) == null);
    try t.expect(referrer(.default, "about:blank", "https://b.test/", &b) == null);
    try t.expectEqualStrings("http://a.test:8080/", referrer(.default, "http://a.test:8080", "http://a.test:8080/x", &b).?);
    try t.expectEqual(Policy.no_referrer, Policy.parseHeader("bogus, no-referrer").?);
    try t.expectEqual(Policy.default, Policy.parseToken(" Strict-Origin-When-Cross-Origin ").?);
}

test "framing: Sec-Fetch-Site" {
    try std.testing.expectEqual(Site.same_origin, site("https://a.test", "https://a.test/x"));
    try std.testing.expectEqual(Site.same_site, site("https://www.a.test", "https://cdn.a.test/x"));
    try std.testing.expectEqual(Site.cross_site, site("https://a.test", "https://b.test/x"));
    try std.testing.expectEqual(Site.cross_site, site("http://a.test", "https://a.test/x"));
    try std.testing.expectEqual(Site.none, site("", "https://b.test/x"));
    try std.testing.expectEqual(Site.cross_site, Site.worst(.same_origin, .cross_site));
}

test "framing: X-Frame-Options and frame-ancestors" {
    const t = std.testing;
    const top = [_][]const u8{"https://a.test/"};
    const same = [_][]const u8{"https://b.test/page"};
    const nested = [_][]const u8{ "https://b.test/p", "https://a.test/" };
    try t.expectEqual(Verdict.allowed, framing(null, &.{}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.xfo_deny, framing("DENY", &.{}, "https://b.test/f", &same));
    try t.expectEqual(Verdict.xfo_sameorigin, framing("sameorigin", &.{}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.allowed, framing("SAMEORIGIN", &.{}, "https://b.test/f", &same));
    try t.expectEqual(Verdict.xfo_sameorigin, framing("SAMEORIGIN", &.{}, "https://b.test/f", &nested));
    try t.expectEqual(Verdict.allowed, framing("ALLOW-FROM https://a.test", &.{}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.allowed, framing("nonsense", &.{}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.xfo_deny, framing("deny, sameorigin", &.{}, "https://b.test/f", &same));
    // frame-ancestors decides over X-Frame-Options.
    try t.expectEqual(Verdict.allowed, framing("DENY", &.{"default-src 'self'; frame-ancestors https://a.test"}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.csp, framing(null, &.{"frame-ancestors 'none'"}, "https://b.test/f", &same));
    try t.expectEqual(Verdict.csp, framing(null, &.{"frame-ancestors 'self'"}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.allowed, framing(null, &.{"frame-ancestors 'self'"}, "https://b.test/f", &same));
    try t.expectEqual(Verdict.allowed, framing(null, &.{"frame-ancestors *.a.test https://a.test"}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.csp, framing(null, &.{"frame-ancestors https://a.test"}, "https://b.test/f", &nested));
    try t.expectEqual(Verdict.allowed, framing(null, &.{"frame-ancestors https://a.test https://b.test"}, "https://b.test/f", &nested));
    try t.expectEqual(Verdict.allowed, framing(null, &.{"frame-ancestors https:"}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.csp, framing(null, &.{"frame-ancestors http://a.test:8443"}, "https://b.test/f", &top));
    try t.expectEqual(Verdict.allowed, framing(null, &.{"frame-ancestors a.test:*"}, "https://b.test/f", &top));
}
