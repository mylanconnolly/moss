//! The browser's address bar, its pure parts, host-tested: how a URL is
//! shown (who you are talking to), whether what was typed is an address
//! or a search, a search engine's query URL, and the history the
//! suggestions come from. The window that uses them is
//! boot/scripts/browser.msh, through the `url-…` and `history-…`
//! commands (user/urlcmds.zig); nothing here touches a page, a file or
//! the network, and nothing a person types leaves the machine.
//!
//! **Shown.** A URL is shown with its scheme, its host and the rest,
//! and the *registrable domain* (the part of the host a registrar sold:
//! `example.co.uk` of `www.shop.example.co.uk`) marked to stand out.
//! The registrable domain needs the public suffix rules; moss does not
//! carry the Public Suffix List (a decision for the owner: ROADMAP), so
//! `suffixes` below is a partial table of the common multi-label
//! suffixes, written from the registries' published structure, and
//! every other host takes its last label as the suffix. A host whose
//! subdomains run long is shown with its leftmost labels elided (`…`),
//! never the registrable domain. A URL's user name and password
//! (`https://bank.example@evil.example/`) are never shown as if they
//! were the host: they are taken out and reported (`userinfo`), so the
//! window can say so.
//!
//! **IDN.** A host label in punycode (`xn--…`) is shown decoded only
//! when every label of the host is in one script and every such script
//! is one the caller says the reader's locale uses (Common and
//! Inherited characters, digits and hyphens, belong to every script).
//! Otherwise the whole host is shown in its ASCII form: a label mixing
//! Cyrillic and Latin (`аpple`) and a label all in a script the locale
//! does not use (`аррӏе` for a Latin reader) are both `xn--…`.
//!
//! **Typed.** The rule for "is this an address", in order: empty is
//! nothing; a leading `?` forces a search; text with a space in it is a
//! search; a known scheme (`http:`, `https:`, `file:`, `about:`,
//! `data:`) is an address; then the host is the text up to the first
//! `/`, `?` or `#`, less a port: `localhost` (or `*.localhost`), an IPv4
//! address or a bracketed IPv6 one is an address; a user name (`a@b`)
//! is a search (an address with a user name in it is not taken from
//! typing); a dotted host whose labels are well formed and whose last
//! label is letters (two or more, or punycode) is an address; a
//! dotless host followed by a path or a port is an address; a single
//! dotless word is *both*: searched first, with the intranet address
//! offered beside it, never guessed silently; anything else searches.
const std = @import("std");
const script = @import("script.zig");

pub const Script = script.Script;

// ------------------------------------------------------------ shown

/// What the scheme means, for the cue at the field's start.
pub const Cue = enum {
    /// https, its certificate verified against the trust roots.
    secure,
    /// http (or data:, blob: without a secure origin): nothing protects it.
    insecure,
    /// https whose certificate the user accepted by exception. moss has
    /// no such exception yet; the cue is here for when it does.
    exception,
    /// A file on this machine.
    file,
    /// A page of the browser's own (`about:`).
    internal,
    /// Nothing loaded.
    none,
};

pub const Idn = enum { none, unicode, ascii };

pub const Shown = struct {
    /// The URL as the field shows it at rest.
    text: []const u8,
    /// The registrable domain's bytes in `text` (equal: none).
    strong_from: usize,
    strong_to: usize,
    cue: Cue,
    /// The host as shown (decoded or ASCII), and its registrable domain.
    host: []const u8,
    site: []const u8,
    /// A user name (and password) the URL carried before its host,
    /// taken out of `text`; empty when there was none.
    userinfo: []const u8,
    /// Whether the host had punycode, and which form is shown.
    idn: Idn,
};

/// How many bytes of subdomain are shown before the leftmost labels give
/// way to an ellipsis.
pub const max_subdomain = 24;

/// The common multi-label public suffixes. Partial, by design: moss
/// does not carry the Public Suffix List (ROADMAP Open, "the full Public
/// Suffix List as an asset"); a host under a suffix not listed here
/// takes its last label as the suffix, which makes `a.example.co.zz`'s
/// registrable domain `co.zz` (too short a site, never a longer one).
/// The country registries' second levels and the hosting platforms
/// whose subdomains are different people's sites.
pub const suffixes = [_][]const u8{
    "co.uk",          "org.uk",          "ac.uk",         "gov.uk",          "me.uk",         "ltd.uk",
    "plc.uk",         "net.uk",          "sch.uk",        "nhs.uk",          "com.au",        "net.au",
    "org.au",         "edu.au",          "gov.au",        "asn.au",          "id.au",         "co.nz",
    "net.nz",         "org.nz",          "govt.nz",       "ac.nz",           "co.jp",         "ne.jp",
    "or.jp",          "ac.jp",           "go.jp",         "gr.jp",           "ad.jp",         "ed.jp",
    "lg.jp",          "com.br",          "net.br",        "org.br",          "gov.br",        "edu.br",
    "com.cn",         "net.cn",          "org.cn",        "gov.cn",          "edu.cn",        "co.in",
    "net.in",         "org.in",          "firm.in",       "gen.in",          "ind.in",        "ac.in",
    "edu.in",         "gov.in",          "co.za",         "org.za",          "gov.za",        "ac.za",
    "com.mx",         "org.mx",          "gob.mx",        "edu.mx",          "co.kr",         "or.kr",
    "ne.kr",          "go.kr",           "ac.kr",         "com.tw",          "org.tw",        "edu.tw",
    "gov.tw",         "com.hk",          "org.hk",        "edu.hk",          "gov.hk",        "com.sg",
    "org.sg",         "edu.sg",          "gov.sg",        "com.ar",          "com.tr",        "com.ua",
    "co.il",          "org.il",          "ac.il",         "com.my",          "com.ph",        "com.vn",
    "co.id",          "or.id",           "ac.id",         "com.pk",          "com.eg",        "com.sa",
    "co.th",          "in.th",           "ac.th",         "com.co",          "com.pe",        "com.ve",
    "github.io",      "gitlab.io",       "blogspot.com",  "appspot.com",     "herokuapp.com", "netlify.app",
    "vercel.app",     "pages.dev",       "workers.dev",   "web.app",         "firebaseapp.com", "azurewebsites.net",
    "cloudfront.net", "s3.amazonaws.com", "fly.dev",      "glitch.me",       "neocities.org", "wordpress.com",
};

pub fn isSuffix(s: []const u8) bool {
    for (suffixes) |x| if (std.ascii.eqlIgnoreCase(x, s)) return true;
    return false;
}

/// The registrable domain of an ASCII host: its public suffix (the
/// longest listed, else its last label) and the one label before it.
/// The whole host when it is an address, `localhost`, one label, or
/// itself a suffix.
pub fn registrable(host: []const u8) []const u8 {
    if (host.len == 0 or host[0] == '[' or isIpv4(host)) return host;
    const h = std.mem.trimEnd(u8, host, ".");
    // Label starts, right to left.
    var starts: [128]usize = undefined;
    var n: usize = 0;
    starts[0] = 0;
    n = 1;
    for (h, 0..) |c, i| if (c == '.' and n < starts.len) {
        starts[n] = i + 1;
        n += 1;
    };
    if (n < 2) return h;
    // The longest listed suffix (two or three labels), else the last label.
    var suffix_labels: usize = 1;
    var k: usize = @min(n - 1, 3);
    while (k >= 2) : (k -= 1) {
        if (isSuffix(h[starts[n - k]..])) {
            suffix_labels = k;
            break;
        }
    }
    if (suffix_labels >= n) return h;
    return h[starts[n - suffix_labels - 1]..];
}

fn isIpv4(h: []const u8) bool {
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, h, '.');
    while (it.next()) |p| {
        if (p.len == 0 or p.len > 3) return false;
        for (p) |c| if (!std.ascii.isDigit(c)) return false;
        const v = std.fmt.parseInt(u16, p, 10) catch return false;
        if (v > 255) return false;
        parts += 1;
    }
    return parts == 4;
}

const Parts = struct {
    scheme: []const u8,
    /// "//" present (a hierarchical URL).
    slashes: bool,
    userinfo: []const u8,
    host: []const u8,
    /// ":port" with its colon, or empty.
    port: []const u8,
    /// Everything after the authority.
    rest: []const u8,
};

fn split(url: []const u8) Parts {
    var p: Parts = .{ .scheme = "", .slashes = false, .userinfo = "", .host = "", .port = "", .rest = url };
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return p;
    for (url[0..colon], 0..) |c, i| {
        if (!(std.ascii.isAlphabetic(c) or (i > 0 and (std.ascii.isDigit(c) or c == '+' or c == '-' or c == '.')))) return p;
    }
    if (colon == 0) return p;
    p.scheme = url[0..colon];
    var r = url[colon + 1 ..];
    if (!std.mem.startsWith(u8, r, "//")) {
        p.rest = r;
        return p;
    }
    p.slashes = true;
    r = r[2..];
    const end = std.mem.indexOfAny(u8, r, "/?#") orelse r.len;
    var auth = r[0..end];
    p.rest = r[end..];
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| {
        p.userinfo = auth[0..at];
        auth = auth[at + 1 ..];
    }
    // A port: the last colon outside brackets.
    const close = std.mem.lastIndexOfScalar(u8, auth, ']') orelse 0;
    if (std.mem.lastIndexOfScalar(u8, auth, ':')) |c| if (c >= close and (auth[0] != '[' or c > close)) {
        p.port = auth[c..];
        auth = auth[0..c];
    };
    p.host = auth;
    return p;
}

fn cueOf(scheme: []const u8, has_url: bool) Cue {
    if (!has_url) return .none;
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) return .secure;
    if (std.ascii.eqlIgnoreCase(scheme, "file")) return .file;
    if (std.ascii.eqlIgnoreCase(scheme, "about")) return .internal;
    return .insecure;
}

/// How a URL is shown at rest. `scripts`: the scripts the reader's
/// locale writes in (the IDN rule above). Text is made in `a`.
pub fn show(a: std.mem.Allocator, url: []const u8, scripts: []const Script, exception: bool) !Shown {
    const p = split(url);
    var cue = cueOf(p.scheme, url.len > 0);
    if (exception and cue == .secure) cue = .exception;
    var out: std.ArrayList(u8) = .empty;
    if (!p.slashes) {
        try out.appendSlice(a, url);
        return .{ .text = out.items, .strong_from = 0, .strong_to = 0, .cue = cue, .host = "", .site = "", .userinfo = "", .idn = .none };
    }
    const lower = try std.ascii.allocLowerString(a, p.host);
    const site_ascii = registrable(lower);
    // The host as shown: decoded when the IDN rule allows it.
    var idn: Idn = .none;
    var host_shown: []const u8 = lower;
    var site_shown: []const u8 = site_ascii;
    if (hasPunycode(lower)) {
        idn = .ascii;
        if (try decodeHost(a, lower, scripts)) |u| {
            idn = .unicode;
            host_shown = u;
            const su = (try decodeHost(a, site_ascii, scripts)) orelse site_ascii;
            site_shown = su;
        }
    }
    // Subdomains that run long: the leftmost labels give way to "…".
    const sub = host_shown[0 .. host_shown.len - site_shown.len];
    var sub_shown = sub;
    var elided = false;
    if (sub.len > max_subdomain) {
        var cut = sub.len - max_subdomain;
        while (cut < sub.len and sub[cut - 1] != '.') cut += 1;
        sub_shown = sub[cut..];
        elided = true;
    }
    try out.appendSlice(a, try std.ascii.allocLowerString(a, p.scheme));
    try out.appendSlice(a, "://");
    if (elided) try out.appendSlice(a, "…");
    try out.appendSlice(a, sub_shown);
    const from = out.items.len;
    try out.appendSlice(a, site_shown);
    const to = out.items.len;
    try out.appendSlice(a, p.port);
    try out.appendSlice(a, p.rest);
    return .{
        .text = out.items,
        .strong_from = from,
        .strong_to = to,
        .cue = cue,
        .host = host_shown,
        .site = site_shown,
        .userinfo = p.userinfo,
        .idn = idn,
    };
}

fn hasPunycode(host: []const u8) bool {
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |l| if (l.len > 4 and std.ascii.eqlIgnoreCase(l[0..4], "xn--")) return true;
    return false;
}

/// A host's labels decoded from punycode, or null when the IDN rule
/// keeps it ASCII (a label that does not decode, a label in two
/// scripts, a script not in `scripts`).
pub fn decodeHost(a: std.mem.Allocator, host: []const u8, scripts: []const Script) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, host, '.');
    var first = true;
    while (it.next()) |label| {
        if (!first) try out.append(a, '.');
        first = false;
        var cps: [64]u21 = undefined;
        const decoded: []const u21 = if (label.len > 4 and std.ascii.eqlIgnoreCase(label[0..4], "xn--"))
            (punycodeDecode(label[4..], &cps) orelse return null)
        else blk: {
            if (label.len > cps.len) return null;
            for (label, 0..) |c, i| cps[i] = c;
            break :blk cps[0..label.len];
        };
        if (!oneAllowedScript(decoded, scripts)) return null;
        for (decoded) |cp| {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &b) catch return null;
            try out.appendSlice(a, b[0..n]);
        }
    }
    return out.items;
}

fn oneAllowedScript(label: []const u21, scripts: []const Script) bool {
    var seen: ?Script = null;
    for (label) |cp| {
        const s = script.of(cp);
        if (s == .common or s == .inherited) continue;
        if (s == .unknown) return false;
        if (seen) |x| {
            if (x != s) return false;
        } else seen = s;
    }
    const s = seen orelse return true;
    for (scripts) |allowed| if (allowed == s) return true;
    return false;
}

/// RFC 3492: one label's punycode (after `xn--`) into `out`; null when
/// it is malformed or too long.
pub fn punycodeDecode(input: []const u8, out: []u21) ?[]const u21 {
    const base = 36;
    const tmin = 1;
    const tmax = 26;
    var len: usize = 0;
    var in: usize = 0;
    if (std.mem.lastIndexOfScalar(u8, input, '-')) |b| {
        if (b > out.len) return null;
        for (input[0..b]) |c| {
            if (c >= 0x80) return null;
            out[len] = c;
            len += 1;
        }
        in = b + 1;
    }
    var n: u32 = 128;
    var i: u32 = 0;
    var bias: u32 = 72;
    while (in < input.len) {
        const oldi = i;
        var w: u32 = 1;
        var k: u32 = base;
        while (true) : (k += base) {
            if (in >= input.len) return null;
            const c = input[in];
            in += 1;
            const digit: u32 = switch (c) {
                'a'...'z' => c - 'a',
                'A'...'Z' => c - 'A',
                '0'...'9' => c - '0' + 26,
                else => return null,
            };
            i = std.math.add(u32, i, std.math.mul(u32, digit, w) catch return null) catch return null;
            const th: u32 = if (k <= bias) tmin else if (k >= bias + tmax) tmax else k - bias;
            if (digit < th) break;
            w = std.math.mul(u32, w, base - th) catch return null;
        }
        bias = adapt(i - oldi, @intCast(len + 1), oldi == 0);
        n = std.math.add(u32, n, i / @as(u32, @intCast(len + 1))) catch return null;
        i %= @as(u32, @intCast(len + 1));
        if (len == out.len or n > 0x10ffff or (n >= 0xd800 and n <= 0xdfff)) return null;
        std.mem.copyBackwards(u21, out[i + 1 .. len + 1], out[i..len]);
        out[i] = @intCast(n);
        len += 1;
        i += 1;
    }
    return out[0..len];
}

fn adapt(delta_in: u32, points: u32, first: bool) u32 {
    var delta = if (first) delta_in / 700 else delta_in / 2;
    delta += delta / points;
    var k: u32 = 0;
    while (delta > ((36 - 1) * 26) / 2) : (k += 36) delta /= 36 - 1;
    return k + (36 - 1 + 1) * delta / (delta + 38);
}

// ------------------------------------------------------------ typed

pub const Kind = enum { url, search, both, nothing };

pub const Guess = struct {
    kind: Kind,
    /// The address to load (for `url` and `both`), a scheme added when
    /// none was typed (`http://`: HTTPS first upgrades it).
    url: []const u8,
    /// The words to search for (for `search` and `both`).
    query: []const u8,
};

const known_schemes = [_][]const u8{ "http", "https", "file", "about", "data" };

/// Whether typed text is an address or a search (the rule above).
pub fn guess(a: std.mem.Allocator, typed: []const u8) !Guess {
    const tx = std.mem.trim(u8, typed, " \t\r\n");
    if (tx.len == 0) return .{ .kind = .nothing, .url = "", .query = "" };
    if (tx[0] == '?') return .{ .kind = .search, .url = "", .query = std.mem.trim(u8, tx[1..], " ") };
    if (std.mem.indexOfAny(u8, tx, " \t") != null) return .{ .kind = .search, .url = "", .query = tx };
    if (std.mem.indexOfScalar(u8, tx, ':')) |c| {
        for (known_schemes) |s| if (std.ascii.eqlIgnoreCase(tx[0..c], s)) {
            return .{ .kind = .url, .url = tx, .query = "" };
        };
    }
    const end = std.mem.indexOfAny(u8, tx, "/?#") orelse tx.len;
    const after = tx[end..];
    var host = tx[0..end];
    if (std.mem.indexOfScalar(u8, host, '@') != null) return .{ .kind = .search, .url = "", .query = tx };
    var port = false;
    if (host.len > 0 and host[0] == '[') {
        if (std.mem.indexOfScalar(u8, host, ']') != null) return .{ .kind = .url, .url = try withScheme(a, tx), .query = "" };
        return .{ .kind = .search, .url = "", .query = tx };
    }
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |c| {
        const digits = host[c + 1 ..];
        if (digits.len == 0) return .{ .kind = .search, .url = "", .query = tx };
        for (digits) |d| if (!std.ascii.isDigit(d)) return .{ .kind = .search, .url = "", .query = tx };
        host = host[0..c];
        port = true;
    }
    if (host.len == 0) return .{ .kind = .search, .url = "", .query = tx };
    const lower_host = try std.ascii.allocLowerString(a, host);
    if (std.mem.eql(u8, lower_host, "localhost") or std.mem.endsWith(u8, lower_host, ".localhost") or isIpv4(host))
        return .{ .kind = .url, .url = try withScheme(a, tx), .query = "" };
    if (std.mem.indexOfScalar(u8, host, '.') != null) {
        if (dottedShape(host)) return .{ .kind = .url, .url = try withScheme(a, tx), .query = "" };
        return .{ .kind = .search, .url = "", .query = tx };
    }
    if (!labelShape(host)) return .{ .kind = .search, .url = "", .query = tx };
    // One label: an intranet name when a path or a port says so, else
    // both, the search first.
    if (port or after.len > 0 and after[0] == '/' and after.len > 1) return .{ .kind = .url, .url = try withScheme(a, tx), .query = "" };
    return .{ .kind = .both, .url = try withScheme(a, tx), .query = tx };
}

fn withScheme(a: std.mem.Allocator, tx: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ "http://", tx });
}

fn labelShape(l: []const u8) bool {
    if (l.len == 0 or l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return false;
    for (l) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c >= 0x80)) return false;
    return true;
}

fn dottedShape(host: []const u8) bool {
    const h = std.mem.trimEnd(u8, host, ".");
    var it = std.mem.splitScalar(u8, h, '.');
    var last: []const u8 = "";
    while (it.next()) |l| {
        if (!labelShape(l)) return false;
        last = l;
    }
    if (last.len > 4 and std.ascii.eqlIgnoreCase(last[0..4], "xn--")) return true;
    if (last.len < 2) return false;
    for (last) |c| if (!(std.ascii.isAlphabetic(c) or c >= 0x80)) return false;
    return true;
}

// ------------------------------------------------------------ searching

/// A search engine's query URL: `template` with its `%s` replaced by
/// the query, percent-encoded as a form encodes it (a space is `+`).
pub fn searchUrl(a: std.mem.Allocator, template: []const u8, query: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, template, "%s") orelse return a.dupe(u8, template);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, template[0..at]);
    for (query) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(a, c);
        } else if (c == ' ') {
            try out.append(a, '+');
        } else {
            try out.print(a, "%{X:0>2}", .{c});
        }
    }
    try out.appendSlice(a, template[at + 2 ..]);
    return out.items;
}

pub const TemplateFault = enum { not_https, no_placeholder, more_than_one_placeholder, no_host, too_long };

/// Whether a custom engine's template may be kept: https, a host, and
/// exactly one `%s` (the query goes to that engine and nowhere else).
pub fn checkTemplate(tpl: []const u8) ?TemplateFault {
    if (tpl.len > 512) return .too_long;
    if (tpl.len < 8 or !std.ascii.eqlIgnoreCase(tpl[0..8], "https://")) return .not_https;
    const n = std.mem.count(u8, tpl, "%s");
    if (n == 0) return .no_placeholder;
    if (n > 1) return .more_than_one_placeholder;
    const p = split(tpl);
    if (p.host.len == 0 or std.mem.indexOf(u8, p.host, "%s") != null or std.mem.indexOfScalar(u8, p.host, '.') == null or p.userinfo.len > 0) return .no_host;
    return null;
}

// ------------------------------------------------------------ history

/// One page in the history, folded from every line that names it.
pub const Entry = struct {
    url: []const u8,
    title: []const u8,
    visits: u32,
    /// The visit's number (the history file's line count at its last
    /// visit): recency without a clock.
    last: u32,
};

/// The most pages the history keeps; the file is written down to this
/// many when it has grown to twice as many lines.
pub const max_entries = 1000;

pub const Read = struct { entries: []Entry, lines: u32 };

/// The history file, `state/browser/history.msh`: a line a visit, the
/// URL alone (the file before 2026-12-17 was only these), or `URL TAB
/// TITLE TAB N` (N visits folded in: a compacted file's lines, and a
/// title learned after the visit, with N = 0). Folded by URL, the most
/// frecent first, at most `max_entries`.
pub fn readHistory(a: std.mem.Allocator, text: []const u8) !Read {
    var map: std.StringHashMapUnmanaged(usize) = .empty;
    defer map.deinit(a);
    var list: std.ArrayList(Entry) = .empty;
    var lines: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        lines += 1;
        var f = std.mem.splitScalar(u8, line, '\t');
        const url = f.next().?;
        if (url.len == 0) continue;
        const title = f.next() orelse "";
        const visits: u32 = if (f.next()) |v| (std.fmt.parseInt(u32, v, 10) catch 1) else 1;
        const gop = try map.getOrPut(a, url);
        if (!gop.found_existing) {
            gop.value_ptr.* = list.items.len;
            try list.append(a, .{ .url = url, .title = title, .visits = visits, .last = if (visits > 0) lines else 0 });
        } else {
            const e = &list.items[gop.value_ptr.*];
            e.visits +|= visits;
            if (title.len > 0) e.title = title;
            if (visits > 0) e.last = lines;
        }
    }
    const now = lines;
    std.mem.sort(Entry, list.items, now, struct {
        fn lt(n: u32, x: Entry, y: Entry) bool {
            return frecency(x, n) > frecency(y, n);
        }
    }.lt);
    const keep = @min(list.items.len, max_entries);
    return .{ .entries = list.items[0..keep], .lines = lines };
}

/// The history written whole (compacted): a line a page, oldest first,
/// so their numbers keep the order of their last visits.
pub fn writeHistory(a: std.mem.Allocator, entries: []const Entry) ![]const u8 {
    const sorted = try a.dupe(Entry, entries);
    std.mem.sort(Entry, sorted, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return x.last < y.last;
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (sorted) |e| try writeLine(a, &out, e.url, e.title, e.visits);
    return out.items;
}

/// One line of the history file: the bare URL for one visit and no
/// title, else the three fields. A tab or a line end in a title (or a
/// URL) is a space: it cannot cut the line.
pub fn writeLine(a: std.mem.Allocator, out: *std.ArrayList(u8), url: []const u8, title: []const u8, visits: u32) !void {
    try clean(a, out, url[0..@min(url.len, 2048)]);
    if (visits != 1 or title.len > 0) {
        try out.append(a, '\t');
        try clean(a, out, title[0..@min(title.len, 200)]);
        try out.print(a, "\t{d}", .{visits});
    }
    try out.append(a, '\n');
}

fn clean(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| try out.append(a, if (c == '\t' or c == '\n' or c == '\r') ' ' else c);
}

/// How much a page is worth suggesting: its visits, weighted by how
/// long ago (in visits) the last one was.
pub fn frecency(e: Entry, now: u32) u64 {
    const age = now -| e.last;
    const weight: u64 = if (age < 20) 100 else if (age < 100) 70 else if (age < 400) 50 else if (age < 1000) 30 else 10;
    return weight * (@as(u64, @min(e.visits, 50)) + 1);
}

// ------------------------------------------------------------ suggesting

pub const Mark = struct { url: []const u8, title: []const u8 };

pub const From = enum { history, bookmark };

pub const Suggestion = struct {
    url: []const u8,
    title: []const u8,
    from: From,
    /// What the field may complete the typing to (the typed text, then
    /// the rest of the host and a `/`, or the rest of the URL), or
    /// empty; Enter on exactly this goes to `complete_url`.
    complete: []const u8,
    complete_url: []const u8,
};

/// The URL without its scheme and `//`.
fn bare(url: []const u8) []const u8 {
    const p = split(url);
    if (!p.slashes) return url;
    return url[p.scheme.len + 3 ..];
}

fn hostOf(url: []const u8) []const u8 {
    return split(url).host;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// Whether every word of the query starts a word of `hay` (letters and
/// digits make words; any other byte separates them).
fn wordStarts(hay: []const u8, words: []const []const u8) bool {
    for (words) |w| {
        var found = false;
        var i: usize = 0;
        while (i < hay.len) : (i += 1) {
            const at_start = i == 0 or !std.ascii.isAlphanumeric(hay[i - 1]);
            if (at_start and startsWithIgnoreCase(hay[i..], w)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return true;
}

const Scored = struct { s: Suggestion, tier: u8, score: u64 };

/// The pages to suggest for what has been typed: first those whose host
/// (less `www.`) or whose address after its scheme starts with it, then
/// those where every typed word starts a word of the URL or the title;
/// in each, bookmarks before history and then by frecency. At most
/// `limit`. The first, if its host starts with the typing, carries the
/// inline completion. A native pass over the history in memory (read
/// once, when the window opens): no file is read and nothing is sent.
pub fn suggest(a: std.mem.Allocator, typed: []const u8, entries: []const Entry, marks: []const Mark, now: u32, limit: usize) ![]Suggestion {
    const q = std.mem.trim(u8, typed, " ");
    if (q.len == 0) return &.{};
    var words: std.ArrayList([]const u8) = .empty;
    var wit = std.mem.tokenizeAny(u8, q, " ./:-_?&=#");
    while (wit.next()) |w| try words.append(a, w);
    const qbare = bare(q);
    var found: std.ArrayList(Scored) = .empty;
    const Cand = struct { url: []const u8, title: []const u8, from: From, score: u64 };
    var cands: std.ArrayList(Cand) = .empty;
    for (marks) |m| try cands.append(a, .{ .url = m.url, .title = m.title, .from = .bookmark, .score = 0 });
    for (entries) |e| {
        var dup = false;
        for (marks) |m| if (std.mem.eql(u8, m.url, e.url)) {
            dup = true;
        };
        if (!dup) try cands.append(a, .{ .url = e.url, .title = e.title, .from = .history, .score = frecency(e, now) });
    }
    // A bookmark's worth is its page's in the history, and a little more.
    for (cands.items) |*c| if (c.from == .bookmark) {
        for (entries) |e| if (std.mem.eql(u8, e.url, c.url)) {
            c.score = frecency(e, now);
        };
        c.score += 1000;
    };
    for (cands.items) |c| {
        const host = hostOf(c.url);
        const plain = if (startsWithIgnoreCase(host, "www.")) host[4..] else host;
        const b = bare(c.url);
        var tier: u8 = 0;
        var complete: []const u8 = "";
        var complete_url: []const u8 = "";
        const no_space = std.mem.indexOfScalar(u8, q, ' ') == null;
        if (no_space and (startsWithIgnoreCase(plain, qbare) or startsWithIgnoreCase(host, qbare))) {
            tier = 2;
            // Complete to the host and a slash: the typed text keeps its
            // own case, the rest is the host's.
            const h = if (startsWithIgnoreCase(plain, qbare)) plain else host;
            const p = split(c.url);
            const root = try std.mem.concat(a, u8, &.{ p.scheme, "://", p.host, p.port, "/" });
            complete = try std.mem.concat(a, u8, &.{ qbare, h[qbare.len..], p.port, "/" });
            complete_url = root;
        } else if (no_space and startsWithIgnoreCase(b, qbare) and qbare.len > host.len) {
            tier = 2;
            complete = try std.mem.concat(a, u8, &.{ qbare, b[qbare.len..] });
            complete_url = c.url;
        } else if (words.items.len > 0 and (wordStarts(c.url, words.items) or wordStarts(c.title, words.items))) {
            tier = 1;
        }
        if (tier == 0) continue;
        try found.append(a, .{ .s = .{ .url = c.url, .title = c.title, .from = c.from, .complete = complete, .complete_url = complete_url }, .tier = tier, .score = c.score });
    }
    std.mem.sort(Scored, found.items, {}, struct {
        fn lt(_: void, x: Scored, y: Scored) bool {
            if (x.tier != y.tier) return x.tier > y.tier;
            return x.score > y.score;
        }
    }.lt);
    const n = @min(found.items.len, limit);
    const out = try a.alloc(Suggestion, n);
    for (found.items[0..n], 0..) |f, i| {
        out[i] = f.s;
        // Only the first completes the typing.
        if (i > 0) {
            out[i].complete = "";
            out[i].complete_url = "";
        }
    }
    return out;
}

// ------------------------------------------------------------ tests

const tst = std.testing;

test "urlbar: the registrable domain, with the partial suffix table" {
    try tst.expectEqualStrings("example.com", registrable("www.shop.example.com"));
    try tst.expectEqualStrings("example.co.uk", registrable("www.shop.example.co.uk"));
    try tst.expectEqualStrings("example.co.uk", registrable("example.co.uk"));
    try tst.expectEqualStrings("co.uk", registrable("co.uk"));
    try tst.expectEqualStrings("alice.github.io", registrable("docs.alice.github.io"));
    try tst.expectEqualStrings("moss.test", registrable("www.moss.test"));
    try tst.expectEqualStrings("localhost", registrable("localhost"));
    try tst.expectEqualStrings("10.0.2.2", registrable("10.0.2.2"));
    try tst.expectEqualStrings("[::1]", registrable("[::1]"));
    // Not in the table: the last label is the suffix (partial, said so).
    try tst.expectEqualStrings("co.zz", registrable("a.example.co.zz"));
}

test "urlbar: shown from the scheme, the registrable domain marked" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const latin = [_]Script{.latin};
    const s = try show(a, "https://www.example.co.uk/a/b?c#d", &latin, false);
    try tst.expectEqualStrings("https://www.example.co.uk/a/b?c#d", s.text);
    try tst.expectEqualStrings("example.co.uk", s.text[s.strong_from..s.strong_to]);
    try tst.expectEqual(Cue.secure, s.cue);
    try tst.expectEqual(Cue.insecure, (try show(a, "http://plain.moss.test:8080/", &latin, false)).cue);
    try tst.expectEqual(Cue.file, (try show(a, "file:///home/notes.txt", &latin, false)).cue);
    try tst.expectEqual(Cue.internal, (try show(a, "about:blank", &latin, false)).cue);
    try tst.expectEqual(Cue.exception, (try show(a, "https://self.example/", &latin, true)).cue);
    try tst.expectEqual(Cue.none, (try show(a, "", &latin, false)).cue);
    // A port stays after the host, outside the mark.
    const p = try show(a, "http://www.moss.test:8080/x", &latin, false);
    try tst.expectEqualStrings("moss.test", p.text[p.strong_from..p.strong_to]);
    try tst.expectEqualStrings("http://www.moss.test:8080/x", p.text);
}

test "urlbar: a user name before the host is never shown as the host" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try show(a, "https://bank.example@evil.example/login", &.{.latin}, false);
    try tst.expectEqualStrings("https://evil.example/login", s.text);
    try tst.expectEqualStrings("evil.example", s.text[s.strong_from..s.strong_to]);
    try tst.expectEqualStrings("bank.example", s.userinfo);
    try tst.expect(std.mem.indexOf(u8, s.text, "bank") == null);
}

test "urlbar: a long chain of subdomains elides from the left, never the site" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try show(a, "https://login.secure.accounts.bank.example.com.verify.evil.example/x", &.{.latin}, false);
    try tst.expect(std.mem.startsWith(u8, s.text, "https://…"));
    try tst.expectEqualStrings("evil.example", s.text[s.strong_from..s.strong_to]);
    try tst.expect(std.mem.endsWith(u8, s.text, "verify.evil.example/x"));
    // Short chains are whole.
    const w = try show(a, "https://a.b.example.org/", &.{.latin}, false);
    try tst.expectEqualStrings("https://a.b.example.org/", w.text);
}

test "urlbar: punycode decodes (RFC 3492's own sample and a round trip)" {
    var buf: [64]u21 = undefined;
    const d = punycodeDecode("bcher-kva", &buf).?;
    try tst.expectEqualSlices(u21, &.{ 'b', 0xfc, 'c', 'h', 'e', 'r' }, d);
    try tst.expect(punycodeDecode("!!", &buf) == null);
    // The URL parser's encoder (lib/web/url.zig) and this decoder agree.
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = @import("web/url.zig");
    for ([_][]const u8{ "bücher", "яндекс", "аpple", "παράδειγμα", "例え" }) |word| {
        const u = try url.parse(a, try std.mem.concat(a, u8, &.{ "http://", word, ".example/" }), null);
        const host = u.host.?.domain;
        const label = host[0 .. std.mem.indexOfScalar(u8, host, '.').?];
        try tst.expect(std.mem.startsWith(u8, label, "xn--"));
        const back = punycodeDecode(label[4..], &buf).?;
        var enc: std.ArrayList(u8) = .empty;
        for (back) |cp| {
            var b: [4]u8 = undefined;
            try enc.appendSlice(a, b[0..try std.unicode.utf8Encode(cp, &b)]);
        }
        try tst.expectEqualStrings(word, enc.items);
    }
}

test "urlbar: IDN shown decoded only in one script the reader's locale uses" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = @import("web/url.zig");
    const latin = [_]Script{.latin};
    const both = [_]Script{ .latin, .cyrillic };
    const Case = struct { word: []const u8, scripts: []const Script, unicode: bool };
    const cases = [_]Case{
        // Latin with a diacritic, for a Latin reader: decoded.
        .{ .word = "bücher", .scripts = &latin, .unicode = true },
        // All Cyrillic look-alikes of "apple", for a Latin reader: ASCII.
        .{ .word = "аррӏе", .scripts = &latin, .unicode = false },
        // Cyrillic а with Latin "pple": two scripts in one label, ASCII
        // even for a reader whose locale uses both.
        .{ .word = "аpple", .scripts = &both, .unicode = false },
        // All Cyrillic, for a reader whose locale uses Cyrillic: decoded.
        .{ .word = "яндекс", .scripts = &both, .unicode = true },
        // Greek omicron in a Latin word: mixed, ASCII.
        .{ .word = "gοogle", .scripts = &latin, .unicode = false },
    };
    for (cases) |c| {
        const u = try url.parse(a, try std.mem.concat(a, u8, &.{ "https://", c.word, ".example/" }), null);
        const href = try u.href(a);
        const s = try show(a, href, c.scripts, false);
        if (c.unicode) {
            try tst.expectEqual(Idn.unicode, s.idn);
            try tst.expect(std.mem.indexOf(u8, s.text, c.word) != null);
        } else {
            try tst.expectEqual(Idn.ascii, s.idn);
            try tst.expect(std.mem.indexOf(u8, s.text, "xn--") != null);
        }
        try tst.expect(std.mem.endsWith(u8, s.text[s.strong_from..s.strong_to], ".example"));
    }
}

test "urlbar: what typed text is" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { in: []const u8, kind: Kind, url: []const u8 = "" };
    const cases = [_]Case{
        .{ .in = "", .kind = .nothing },
        .{ .in = "https://example.com/x", .kind = .url, .url = "https://example.com/x" },
        .{ .in = "HTTP://Example.com", .kind = .url, .url = "HTTP://Example.com" },
        .{ .in = "about:blank", .kind = .url, .url = "about:blank" },
        .{ .in = "example.com", .kind = .url, .url = "http://example.com" },
        .{ .in = "www.moss.test:8080/form.html", .kind = .url, .url = "http://www.moss.test:8080/form.html" },
        .{ .in = "localhost:8080", .kind = .url, .url = "http://localhost:8080" },
        .{ .in = "localhost", .kind = .url, .url = "http://localhost" },
        .{ .in = "app.localhost/x", .kind = .url, .url = "http://app.localhost/x" },
        .{ .in = "10.0.2.2", .kind = .url, .url = "http://10.0.2.2" },
        .{ .in = "[::1]:8080/", .kind = .url, .url = "http://[::1]:8080/" },
        .{ .in = "intranet/wiki", .kind = .url, .url = "http://intranet/wiki" },
        .{ .in = "intranet:8080", .kind = .url, .url = "http://intranet:8080" },
        .{ .in = "?example.com", .kind = .search },
        .{ .in = "how do I", .kind = .search },
        .{ .in = "example.com is it up", .kind = .search },
        .{ .in = "1.5", .kind = .search },
        .{ .in = "user@example.com", .kind = .search },
        .{ .in = "c++", .kind = .search },
        .{ .in = "moss", .kind = .both, .url = "http://moss" },
        .{ .in = "intranet/", .kind = .both, .url = "http://intranet/" },
        .{ .in = "bücher.example", .kind = .url, .url = "http://bücher.example" },
        .{ .in = "xn--bcher-kva.example", .kind = .url, .url = "http://xn--bcher-kva.example" },
    };
    for (cases) |c| {
        const g = try guess(a, c.in);
        tst.expectEqual(c.kind, g.kind) catch |e| {
            std.debug.print("typed {s}: {t}\n", .{ c.in, g.kind });
            return e;
        };
        if (c.url.len > 0) try tst.expectEqualStrings(c.url, g.url);
    }
    try tst.expectEqualStrings("example.com", (try guess(a, "?example.com")).query);
    try tst.expectEqualStrings("moss", (try guess(a, "moss")).query);
}

test "urlbar: a search engine's query, and a custom template checked" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tst.expectEqualStrings("https://duckduckgo.com/?q=moss+os%26more%3F", try searchUrl(a, "https://duckduckgo.com/?q=%s", "moss os&more?"));
    try tst.expectEqualStrings("https://en.wikipedia.org/wiki/Special:Search?search=b%C3%BCcher", try searchUrl(a, "https://en.wikipedia.org/wiki/Special:Search?search=%s", "bücher"));
    try tst.expect(checkTemplate("https://search.example/?q=%s") == null);
    try tst.expectEqual(TemplateFault.not_https, checkTemplate("http://search.example/?q=%s").?);
    try tst.expectEqual(TemplateFault.no_placeholder, checkTemplate("https://search.example/").?);
    try tst.expectEqual(TemplateFault.more_than_one_placeholder, checkTemplate("https://search.example/?q=%s&r=%s").?);
    try tst.expectEqual(TemplateFault.no_host, checkTemplate("https://%s.example/").?);
    try tst.expectEqual(TemplateFault.no_host, checkTemplate("https://me@search.example/?q=%s").?);
}

test "urlbar: the history file, folded and written back" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The old format (URLs alone) and the new lines, mixed.
    const text = "http://a.test/\nhttp://b.test/\nhttp://a.test/\thome of a\t0\nhttp://a.test/\nhttp://c.test/\tsee\t5\n";
    const r = try readHistory(a, text);
    try tst.expectEqual(@as(u32, 5), r.lines);
    try tst.expectEqual(@as(usize, 3), r.entries.len);
    // c: five visits, the latest; then a: two; then b.
    try tst.expectEqualStrings("http://c.test/", r.entries[0].url);
    try tst.expectEqualStrings("http://a.test/", r.entries[1].url);
    try tst.expectEqualStrings("home of a", r.entries[1].title);
    try tst.expectEqual(@as(u32, 2), r.entries[1].visits);
    try tst.expectEqual(@as(u32, 4), r.entries[1].last);
    const back = try writeHistory(a, r.entries);
    try tst.expectEqualStrings("http://b.test/\nhttp://a.test/\thome of a\t2\nhttp://c.test/\tsee\t5\n", back);
    const again = try readHistory(a, back);
    try tst.expectEqual(@as(u32, 2), again.entries[1].visits);
    // A title cannot cut its line.
    var line: std.ArrayList(u8) = .empty;
    try writeLine(a, &line, "http://x.test/", "a\tb\nc", 0);
    try tst.expectEqualStrings("http://x.test/\ta b c\t0\n", line.items);
}

test "urlbar: suggestions rank host starts, then word starts; one completes" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]Entry{
        .{ .url = "https://www.moss.test:8443/", .title = "moss fixture", .visits = 9, .last = 90 },
        .{ .url = "http://www.moss.test:8080/form.html", .title = "moss fixture: form", .visits = 2, .last = 95 },
        .{ .url = "https://news.example/mossy-rocks", .title = "Rocks", .visits = 30, .last = 99 },
        .{ .url = "https://other.example/", .title = "Gardens of moss", .visits = 1, .last = 10 },
    };
    const marks = [_]Mark{.{ .url = "https://docs.example/", .title = "Docs" }};
    const s = try suggest(a, "mo", &entries, &marks, 100, 8);
    try tst.expect(s.len >= 3);
    // The host starts first, the more frecent of them first.
    try tst.expectEqualStrings("https://www.moss.test:8443/", s[0].url);
    try tst.expectEqualStrings("moss.test:8443/", s[0].complete);
    try tst.expectEqualStrings("https://www.moss.test:8443/", s[0].complete_url);
    try tst.expectEqualStrings("", s[1].complete);
    // A word start in the URL and in the title counts; a word middle does not.
    var saw_title = false;
    for (s) |x| if (std.mem.eql(u8, x.url, "https://other.example/")) {
        saw_title = true;
    };
    try tst.expect(saw_title);
    try tst.expectEqual(@as(usize, 0), (try suggest(a, "oss", &entries, &marks, 100, 8)).len);
    // A bookmark matches by its title too.
    const d = try suggest(a, "docs", &entries, &marks, 100, 8);
    try tst.expectEqual(From.bookmark, d[0].from);
    // The typing keeps its case; the completion is the host's.
    const up = try suggest(a, "MO", &entries, &marks, 100, 8);
    try tst.expect(std.mem.startsWith(u8, up[0].complete, "MOss.test"));
    // Typed past the host: the rest of the URL.
    const f = try suggest(a, "www.moss.test:8080/fo", &entries, &marks, 100, 8);
    try tst.expectEqualStrings("www.moss.test:8080/form.html", f[0].complete);
    try tst.expectEqualStrings("http://www.moss.test:8080/form.html", f[0].complete_url);
}

test "urlbar: a thousand pages are suggested from in well under a keystroke" {
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: [max_entries]Entry = undefined;
    for (&entries, 0..) |*e, i| e.* = .{ .url = try std.fmt.allocPrint(a, "https://site{d}.example/page/{d}", .{ i, i * 7 }), .title = try std.fmt.allocPrint(a, "Page number {d} of the site", .{i}), .visits = @intCast(i % 13), .last = @intCast(i) };
    const t0 = std.Io.Timestamp.now(tst.io, .awake);
    var n: usize = 0;
    for (0..20) |_| n += (try suggest(a, "site9", &entries, &.{}, max_entries, 8)).len;
    const per: u64 = @intCast(@divTrunc(t0.durationTo(std.Io.Timestamp.now(tst.io, .awake)).nanoseconds, 20));
    try tst.expect(n > 0);
    // A debug build on the host: a keystroke's pass is a few ms at most.
    try tst.expect(per < 50 * std.time.ns_per_ms);
}
