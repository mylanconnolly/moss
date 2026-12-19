//! The browser's cookie jar, the pure parts: `Set-Cookie` parsed, the
//! store's rules, the `Cookie` header made, the file it persists as.
//! Written from RFC 6265bis (draft-ietf-httpbis-rfc6265bis-15, the
//! "Cookies: HTTP State Management Mechanism" revision browsers ship);
//! the sections are cited where their steps are taken.
//!
//! Who owns it: the page host (user/webhost.zig + user/webstore.zig),
//! never a page. A page's requests go out through the host, which adds
//! the `Cookie` header from here and gives every `Set-Cookie` it sees
//! to `store`; a page's `document.cookie` is an operation over its one
//! channel, answered for the document the host itself served it. What
//! this file is told about a request — its URL, whether it is
//! same-site, a top-level navigation, from HTTP or from script — is the
//! host's to work out from its own records (`Context`).
//!
//! Bounds: a cookie's name and value at most 4,096 bytes together, an
//! attribute's value at most 1,024 (§5.6); at most `per_site` cookies
//! for a registrable domain (180, Chrome's number), `max_cookies` in all
//! (3,000) and `max_bytes` of names, values, domains and paths (2 MiB);
//! past a bound the expired go first, then the least recently used —
//! of that site for a site's bound, of the whole jar for the jar's.
//! Expiry is capped at 400 days from when it was set (§5.6.1, §5.6.2).
//!
//! The registrable domain is `urlbar.registrable`, over the partial
//! public suffix table there (moss does not carry the Public Suffix
//! List: a domain under a suffix it does not list is taken as a site of
//! its own one label shorter — too short, never too long). A `Domain`
//! attribute naming a public suffix the table knows (or any single
//! label) is refused, as §5.7 step 9 says.
const std = @import("std");
const urlbar = @import("../urlbar.zig");

pub const max_pair = 4096;
pub const max_attr = 1024;
pub const per_site = 180;
pub const max_cookies = 3000;
pub const max_bytes: usize = 2 << 20;
/// §5.6.1: a cookie lives at most 400 days.
pub const max_age_s: i64 = 400 * 24 * 3600;
/// A session cookie's expiry: never, while the browser runs.
pub const session_expiry: i64 = std.math.maxInt(i64);

pub const SameSite = enum(u8) {
    /// No attribute, or one this jar does not know ("Default"): treated
    /// as Lax for sending (§5.8.3's "Lax-allowing-unsafe" aside), as
    /// browsers do since 2020.
    unset = 0,
    none = 1,
    lax = 2,
    strict = 3,
};

pub const Cookie = struct {
    name: []u8,
    value: []u8,
    /// Lowercase, no leading dot.
    domain: []u8,
    path: []u8,
    /// Unix seconds; `session_expiry` for a session cookie.
    expiry: i64,
    /// Unix milliseconds, and a sequence for ties.
    creation: i64,
    seq: u64,
    last_access: i64,
    persistent: bool,
    host_only: bool,
    secure: bool,
    http_only: bool,
    same_site: SameSite,

    fn bytes(c: *const Cookie) usize {
        return c.name.len + c.value.len + c.domain.len + c.path.len;
    }
};

/// What the host knows of a request, or of a document asking through
/// `document.cookie`.
pub const Context = struct {
    /// The request's URL (each redirect hop its own).
    url: []const u8,
    /// Through HTTP (a request) rather than a script's `document.cookie`.
    http: bool = true,
    /// Same-site per §5.2: the request's site and the site for cookies
    /// (the top-level document's, or the initiator's for a navigation)
    /// agree, the whole redirect chain so far included.
    same_site: bool = true,
    /// A top-level navigation (the document the window shows).
    top_level: bool = false,
    /// Its method is safe (GET, HEAD): Lax cookies go cross-site on a
    /// top-level navigation only then.
    safe_method: bool = true,
};

/// A request URL's parts the jar needs.
pub const Target = struct {
    scheme: []const u8,
    host: []const u8,
    path: []const u8,

    /// `https`, or `http` to a loopback host (a "potentially
    /// trustworthy origin": browsers treat `localhost` as secure).
    pub fn secure(t: Target) bool {
        if (std.ascii.eqlIgnoreCase(t.scheme, "https") or std.ascii.eqlIgnoreCase(t.scheme, "wss")) return true;
        return isLoopback(t.host);
    }
};

pub fn isLoopback(host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return true;
    if (host.len > 10 and std.ascii.endsWithIgnoreCase(host, ".localhost")) return true;
    if (std.mem.startsWith(u8, host, "127.")) return true;
    return std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1");
}

/// The scheme, host (lowercase into `host_buf`) and path of an absolute
/// http(s) URL, or null.
pub fn target(url: []const u8, host_buf: []u8) ?Target {
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const scheme = url[0..sep];
    var rest = url[sep + 3 ..];
    const end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var auth = rest[0..end];
    if (std.mem.lastIndexOfScalar(u8, auth, '@')) |at| auth = auth[at + 1 ..];
    var host = auth;
    if (host.len > 0 and host[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return null;
        host = host[0 .. close + 1];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |c| host = host[0..c];
    if (host.len == 0 or host.len > host_buf.len) return null;
    for (host, host_buf[0..host.len]) |ch, *o| o.* = std.ascii.toLower(ch);
    rest = rest[end..];
    var path = rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len];
    if (path.len == 0) path = "/";
    return .{ .scheme = scheme, .host = host_buf[0..host.len], .path = path };
}

/// The site (registrable domain, schemeful: §5.2's "same-site" compares
/// schemes too) of a host.
pub fn site(host: []const u8) []const u8 {
    return urlbar.registrable(host);
}

/// Schemeful same-site (§5.2 and HTML's "same site"): the registrable
/// domains agree and so do the schemes' secureness.
pub fn sameSite(a_url: []const u8, b_url: []const u8) bool {
    var ha: [256]u8 = undefined;
    var hb: [256]u8 = undefined;
    const ta = target(a_url, &ha) orelse return false;
    const tb = target(b_url, &hb) orelse return false;
    if (ta.secure() != tb.secure() and !(isLoopback(ta.host) and isLoopback(tb.host))) return false;
    return std.ascii.eqlIgnoreCase(site(ta.host), site(tb.host));
}

/// `scheme://authority` of a URL (its origin's text, as written).
pub fn originText(url: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return url;
    const rest = url[sep + 3 ..];
    return url[0 .. sep + 3 + (std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len)];
}

pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(originText(a), originText(b));
}

/// The URL a page's storage and cookies answer for: the document the
/// host served it (`served`, from the navigation the host opened), or
/// the page's own report of its URL (`pushState`, a fragment) when that
/// is of the same origin. A report naming another origin — which only a
/// compromised page sends — is ignored: the page's word never picks the
/// origin. An empty `served` (an error page, no document) has none.
pub fn documentUrl(served: []const u8, reported: []const u8) []const u8 {
    if (served.len == 0) return served;
    return if (reported.len > 0 and sameOrigin(served, reported)) reported else served;
}

fn isIp(host: []const u8) bool {
    if (host.len > 0 and host[0] == '[') return true;
    for (host) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return false;
    return true;
}

/// §5.1.3: `s` domain-matches `d`.
pub fn domainMatch(s: []const u8, d: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(s, d)) return true;
    if (isIp(s)) return false;
    return d.len < s.len and std.ascii.endsWithIgnoreCase(s, d) and s[s.len - d.len - 1] == '.';
}

/// §5.1.4: the default path of a request path.
pub fn defaultPath(path: []const u8) []const u8 {
    if (path.len == 0 or path[0] != '/') return "/";
    const last = std.mem.lastIndexOfScalar(u8, path, '/').?;
    if (last == 0) return "/";
    return path[0..last];
}

/// §5.1.4: request path `r` path-matches cookie path `c`.
pub fn pathMatch(r: []const u8, c: []const u8) bool {
    if (std.mem.eql(u8, r, c)) return true;
    if (!std.mem.startsWith(u8, r, c)) return false;
    return c[c.len - 1] == '/' or r[c.len] == '/';
}

// ------------------------------------------------------- cookie-date

fn isDelim(ch: u8) bool {
    return ch == 0x09 or (ch >= 0x20 and ch <= 0x2f) or (ch >= 0x3b and ch <= 0x40) or (ch >= 0x5b and ch <= 0x60) or (ch >= 0x7b and ch <= 0x7e);
}

/// Leading digits (`min`..`max` of them) of a token, then anything
/// that is not a digit.
fn digits(tok: []const u8, min: usize, max: usize) ?struct { v: u32, n: usize } {
    var n: usize = 0;
    var v: u32 = 0;
    while (n < tok.len and std.ascii.isDigit(tok[n])) : (n += 1) {
        if (n == max) return null;
        v = v * 10 + (tok[n] - '0');
    }
    if (n < min) return null;
    return .{ .v = v, .n = n };
}

const months = [_][]const u8{ "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" };

/// §5.1.1, the cookie-date algorithm: Unix seconds, or null.
pub fn parseDate(text: []const u8) ?i64 {
    var hour: ?u32 = null;
    var minute: u32 = 0;
    var second: u32 = 0;
    var day: ?u32 = null;
    var month: ?u32 = null;
    var year: ?u32 = null;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and isDelim(text[i])) i += 1;
        const s = i;
        while (i < text.len and !isDelim(text[i])) i += 1;
        const tok = text[s..i];
        if (tok.len == 0) continue;
        if (hour == null) time: {
            const h = digits(tok, 1, 2) orelse break :time;
            if (h.n >= tok.len or tok[h.n] != ':') break :time;
            const m = digits(tok[h.n + 1 ..], 1, 2) orelse break :time;
            const at = h.n + 1 + m.n;
            if (at >= tok.len or tok[at] != ':') break :time;
            const sec = digits(tok[at + 1 ..], 1, 2) orelse break :time;
            hour = h.v;
            minute = m.v;
            second = sec.v;
            continue;
        }
        if (day == null) if (digits(tok, 1, 2)) |d| {
            day = d.v;
            continue;
        };
        if (month == null and tok.len >= 3) {
            for (months, 1..) |m, n| if (std.ascii.eqlIgnoreCase(tok[0..3], m)) {
                month = @intCast(n);
                break;
            };
            if (month != null) continue;
        }
        if (year == null) if (digits(tok, 2, 4)) |y| {
            year = y.v;
            continue;
        };
    }
    var y = year orelse return null;
    if (y >= 70 and y <= 99) y += 1900;
    if (y <= 69) y += 2000;
    const d = day orelse return null;
    const mo = month orelse return null;
    const h = hour orelse return null;
    if (d < 1 or d > 31 or y < 1601 or h > 23 or minute > 59 or second > 59) return null;
    // A day the month does not have is no date (§5.1.1 step 6).
    const leap = (y % 4 == 0 and y % 100 != 0) or y % 400 == 0;
    const mdays = [_]u32{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (d > mdays[mo - 1]) return null;
    return @as(i64, daysFromCivil(@intCast(y), mo, d)) * 86400 + @as(i64, h) * 3600 + minute * 60 + second;
}

/// Days since 1970-01-01 of a proleptic Gregorian date (the well-known
/// era arithmetic).
fn daysFromCivil(y_in: i64, m: u32, d: u32) i64 {
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

// ------------------------------------------------------ Set-Cookie

pub const Parsed = struct {
    name: []const u8,
    value: []const u8,
    expires: ?i64 = null,
    /// Max-Age in seconds (≤ 0: expired now).
    max_age: ?i64 = null,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: SameSite = .unset,
};

fn trimWs(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t");
}

fn hasCtl(s: []const u8) bool {
    for (s) |ch| if ((ch < 0x20 and ch != 0x09) or ch == 0x7f) return true;
    return false;
}

/// §5.6: a `Set-Cookie` value (or a `document.cookie` assignment), or
/// null when it is to be ignored.
pub fn parse(line: []const u8) ?Parsed {
    const semi = std.mem.indexOfScalar(u8, line, ';') orelse line.len;
    const pair = line[0..semi];
    var out: Parsed = undefined;
    if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
        out = .{ .name = trimWs(pair[0..eq]), .value = trimWs(pair[eq + 1 ..]) };
    } else out = .{ .name = "", .value = trimWs(pair) };
    if (hasCtl(out.name) or hasCtl(out.value)) return null;
    if (out.name.len == 0 and out.value.len == 0) return null;
    if (out.name.len + out.value.len > max_pair) return null;
    var rest = if (semi < line.len) line[semi + 1 ..] else "";
    while (rest.len > 0) {
        const s = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
        const av = rest[0..s];
        rest = if (s < rest.len) rest[s + 1 ..] else "";
        var an = av;
        var val: []const u8 = "";
        if (std.mem.indexOfScalar(u8, av, '=')) |eq| {
            an = av[0..eq];
            val = av[eq + 1 ..];
        }
        an = trimWs(an);
        val = trimWs(val);
        if (val.len > max_attr) continue;
        if (std.ascii.eqlIgnoreCase(an, "expires")) {
            if (parseDate(val)) |t| out.expires = t;
        } else if (std.ascii.eqlIgnoreCase(an, "max-age")) {
            if (val.len == 0) continue;
            if (!(std.ascii.isDigit(val[0]) or val[0] == '-')) continue;
            var all = true;
            for (val[1..]) |ch| {
                if (!std.ascii.isDigit(ch)) all = false;
            }
            if (!all or (val[0] == '-' and val.len == 1)) continue;
            out.max_age = std.fmt.parseInt(i64, val, 10) catch (if (val[0] == '-') std.math.minInt(i64) else std.math.maxInt(i64));
        } else if (std.ascii.eqlIgnoreCase(an, "domain")) {
            if (val.len == 0) continue;
            out.domain = if (val[0] == '.') val[1..] else val;
        } else if (std.ascii.eqlIgnoreCase(an, "path")) {
            out.path = if (val.len == 0 or val[0] != '/') null else val;
        } else if (std.ascii.eqlIgnoreCase(an, "secure")) {
            out.secure = true;
        } else if (std.ascii.eqlIgnoreCase(an, "httponly")) {
            out.http_only = true;
        } else if (std.ascii.eqlIgnoreCase(an, "samesite")) {
            out.same_site = if (std.ascii.eqlIgnoreCase(val, "none")) .none else if (std.ascii.eqlIgnoreCase(val, "strict")) .strict else if (std.ascii.eqlIgnoreCase(val, "lax")) .lax else .unset;
        }
        // Anything else (Partitioned, Priority, an unknown name) is ignored.
    }
    return out;
}

// ------------------------------------------------------------ the jar

pub const Refusal = enum {
    unparsed,
    http_only_from_script,
    secure_from_insecure,
    public_suffix,
    domain_mismatch,
    same_site_none_insecure,
    cross_site,
    prefix,
    overwrites_secure,
    overwrites_http_only,
    too_long,
    memory,
};

pub const Stored = union(enum) { stored, deleted, refused: Refusal };

pub const Jar = struct {
    a: std.mem.Allocator,
    list: std.ArrayListUnmanaged(Cookie) = .empty,
    bytes: usize = 0,
    seq: u64 = 0,
    /// Persistent cookies changed since the file was last written.
    dirty: bool = false,

    pub fn deinit(j: *Jar) void {
        for (j.list.items) |*c| j.freeCookie(c);
        j.list.deinit(j.a);
        j.bytes = 0;
    }

    fn freeCookie(j: *Jar, c: *Cookie) void {
        j.a.free(c.name);
        j.a.free(c.value);
        j.a.free(c.domain);
        j.a.free(c.path);
    }

    fn drop(j: *Jar, i: usize) void {
        var c = j.list.swapRemove(i);
        j.bytes -= c.bytes();
        if (c.persistent) j.dirty = true;
        j.freeCookie(&c);
    }

    /// Every cookie past its expiry goes.
    pub fn sweep(j: *Jar, now_s: i64) void {
        var i: usize = 0;
        while (i < j.list.items.len) {
            if (j.list.items[i].expiry <= now_s) j.drop(i) else i += 1;
        }
    }

    /// §5.7: a `Set-Cookie` line (or a script's assignment) received
    /// for `ctx`. Times: `now_ms` wall-clock milliseconds.
    pub fn store(j: *Jar, line: []const u8, ctx: Context, now_ms: i64) Stored {
        const p = parse(line) orelse return .{ .refused = .unparsed };
        var hb: [256]u8 = undefined;
        const t = target(ctx.url, &hb) orelse return .{ .refused = .unparsed };
        const now_s = @divFloor(now_ms, 1000);
        // Expiry: Max-Age wins over Expires; capped at 400 days (§5.6.1-2).
        var persistent = true;
        var expiry: i64 = undefined;
        if (p.max_age) |ma| {
            expiry = if (ma <= 0) std.math.minInt(i64) else now_s +| @min(ma, max_age_s);
        } else if (p.expires) |e| {
            expiry = @min(e, now_s + max_age_s);
        } else {
            persistent = false;
            expiry = session_expiry;
        }
        // Domain (§5.7 steps 8-10).
        var host_only = true;
        var domain_buf: [256]u8 = undefined;
        var domain: []const u8 = t.host;
        if (p.domain) |d_raw| {
            if (d_raw.len > domain_buf.len) return .{ .refused = .domain_mismatch };
            for (d_raw, domain_buf[0..d_raw.len]) |ch, *o| o.* = std.ascii.toLower(ch);
            const d = domain_buf[0..d_raw.len];
            if (isPublicSuffix(d)) {
                if (!std.mem.eql(u8, d, t.host)) return .{ .refused = .public_suffix };
                // A suffix naming the host itself: a host-only cookie.
            } else {
                if (!domainMatch(t.host, d)) return .{ .refused = .domain_mismatch };
                host_only = false;
                domain = d;
            }
        }
        const path: []const u8 = p.path orelse defaultPath(t.path);
        if (p.http_only and !ctx.http) return .{ .refused = .http_only_from_script };
        // §5.7 step 14 (secure-only flag): not from an insecure origin.
        const secure_req = t.secure();
        if (p.secure and !secure_req) return .{ .refused = .secure_from_insecure };
        // SameSite (§5.7 steps 15-17).
        if (p.same_site == .none and !p.secure) return .{ .refused = .same_site_none_insecure };
        if (p.same_site != .none and !ctx.same_site and !(ctx.http and ctx.top_level)) return .{ .refused = .cross_site };
        // Prefixes (§4.1.3), compared ignoring case (§5.7 step 19-20).
        if (std.ascii.startsWithIgnoreCase(p.name, "__Secure-") and !(p.secure and secure_req)) return .{ .refused = .prefix };
        if (std.ascii.startsWithIgnoreCase(p.name, "__Host-") and !(p.secure and secure_req and host_only and std.mem.eql(u8, path, "/"))) return .{ .refused = .prefix };
        // A nameless cookie whose value looks like one of the prefixes
        // would be sent as one (§5.7 step 21).
        if (p.name.len == 0 and (std.ascii.startsWithIgnoreCase(p.value, "__Secure-") or std.ascii.startsWithIgnoreCase(p.value, "__Host-"))) return .{ .refused = .prefix };
        // "Leave secure cookies alone" (§5.7 step 18): an insecure
        // request cannot overwrite or shadow a secure cookie.
        if (!secure_req) for (j.list.items) |c| {
            if (c.secure and std.mem.eql(u8, c.name, p.name) and (domainMatch(domain, c.domain) or domainMatch(c.domain, domain)) and pathMatch(path, c.path)) return .{ .refused = .overwrites_secure };
        };
        var creation = now_ms;
        var seq = j.seq + 1;
        // The same cookie (name, domain, host-only, path) is replaced, its
        // creation time kept (§5.7 step 23).
        for (j.list.items, 0..) |c, i| {
            if (!(std.mem.eql(u8, c.name, p.name) and std.mem.eql(u8, c.domain, domain) and c.host_only == host_only and std.mem.eql(u8, c.path, path))) continue;
            if (c.http_only and !ctx.http) return .{ .refused = .overwrites_http_only };
            creation = c.creation;
            seq = c.seq;
            j.drop(i);
            break;
        }
        if (expiry <= now_s) return .deleted;
        if (path.len > max_attr) return .{ .refused = .too_long };
        const c: Cookie = .{
            .name = j.a.dupe(u8, p.name) catch return .{ .refused = .memory },
            .value = j.a.dupe(u8, p.value) catch return .{ .refused = .memory },
            .domain = j.a.dupe(u8, domain) catch return .{ .refused = .memory },
            .path = j.a.dupe(u8, path) catch return .{ .refused = .memory },
            .expiry = expiry,
            .creation = creation,
            .seq = seq,
            .last_access = now_ms,
            .persistent = persistent,
            .host_only = host_only,
            .secure = p.secure,
            .http_only = p.http_only,
            .same_site = p.same_site,
        };
        j.seq = @max(j.seq, seq);
        j.list.append(j.a, c) catch {
            var cc = c;
            j.freeCookie(&cc);
            return .{ .refused = .memory };
        };
        j.bytes += c.bytes();
        if (persistent) j.dirty = true;
        j.bound(c.domain, now_s);
        return .stored;
    }

    /// The bounds (§5.7's "excess cookies"): a site's count, then the
    /// jar's count and bytes — the expired first, then the least
    /// recently used.
    fn bound(j: *Jar, domain: []const u8, now_s: i64) void {
        const s = site(domain);
        var n: usize = 0;
        for (j.list.items) |c| if (std.ascii.eqlIgnoreCase(site(c.domain), s)) {
            n += 1;
        };
        if (n > per_site or j.list.items.len > max_cookies or j.bytes > max_bytes) j.sweep(now_s);
        while (true) {
            n = 0;
            for (j.list.items) |c| if (std.ascii.eqlIgnoreCase(site(c.domain), s)) {
                n += 1;
            };
            const site_over = n > per_site;
            if (!site_over and j.list.items.len <= max_cookies and j.bytes <= max_bytes) return;
            var worst: ?usize = null;
            for (j.list.items, 0..) |c, i| {
                if (site_over and !std.ascii.eqlIgnoreCase(site(c.domain), s)) continue;
                if (worst == null or c.last_access < j.list.items[worst.?].last_access) worst = i;
            }
            j.drop(worst orelse return);
        }
    }

    /// §5.8.3: the cookies for `ctx`, in the order they are sent
    /// (longer paths first, then earlier created), written as a
    /// `Cookie` header's value into `out`; their last access is now.
    /// Null when none apply (or they do not fit `out`, which is said by
    /// `cut`).
    pub fn header(j: *Jar, ctx: Context, now_ms: i64, out: []u8) []const u8 {
        var hb: [256]u8 = undefined;
        const t = target(ctx.url, &hb) orelse return out[0..0];
        const now_s = @divFloor(now_ms, 1000);
        var pick: [max_cookies]u16 = undefined;
        var n: usize = 0;
        for (j.list.items, 0..) |c, i| {
            if (c.expiry <= now_s) continue;
            if (c.host_only) {
                if (!std.mem.eql(u8, t.host, c.domain)) continue;
            } else if (!domainMatch(t.host, c.domain)) continue;
            if (!pathMatch(t.path, c.path)) continue;
            if (c.secure and !t.secure()) continue;
            if (c.http_only and !ctx.http) continue;
            if (!ctx.same_site) switch (c.same_site) {
                .none => {},
                .strict => continue,
                .lax, .unset => if (!(ctx.top_level and ctx.safe_method and ctx.http)) continue,
            };
            pick[n] = @intCast(i);
            n += 1;
        }
        const items = j.list.items;
        std.mem.sort(u16, pick[0..n], items, struct {
            fn lt(xs: []Cookie, x: u16, y: u16) bool {
                if (xs[x].path.len != xs[y].path.len) return xs[x].path.len > xs[y].path.len;
                if (xs[x].creation != xs[y].creation) return xs[x].creation < xs[y].creation;
                return xs[x].seq < xs[y].seq;
            }
        }.lt);
        var at: usize = 0;
        for (pick[0..n]) |i| {
            const c = &j.list.items[i];
            const need = (if (at > 0) @as(usize, 2) else 0) + c.name.len + @intFromBool(c.name.len > 0) + c.value.len;
            if (at + need > out.len) break;
            if (at > 0) {
                @memcpy(out[at .. at + 2], "; ");
                at += 2;
            }
            if (c.name.len > 0) {
                @memcpy(out[at .. at + c.name.len], c.name);
                at += c.name.len;
                out[at] = '=';
                at += 1;
            }
            @memcpy(out[at .. at + c.value.len], c.value);
            at += c.value.len;
            c.last_access = now_ms;
        }
        return out[0..at];
    }

    /// How many cookies a site (registrable domain of `host`) has.
    pub fn countFor(j: *const Jar, host: []const u8) usize {
        const s = site(host);
        var n: usize = 0;
        for (j.list.items) |c| if (std.ascii.eqlIgnoreCase(site(c.domain), s)) {
            n += 1;
        };
        return n;
    }

    /// Every cookie of a site (or all, for an empty `host`) goes; how many.
    pub fn clearSite(j: *Jar, host: []const u8) usize {
        const s = site(host);
        var n: usize = 0;
        var i: usize = 0;
        while (i < j.list.items.len) {
            if (host.len == 0 or std.ascii.eqlIgnoreCase(site(j.list.items[i].domain), s)) {
                j.drop(i);
                n += 1;
            } else i += 1;
        }
        return n;
    }

    /// The browser closes: session cookies go (they are never written).
    pub fn endSession(j: *Jar) void {
        var i: usize = 0;
        while (i < j.list.items.len) {
            if (!j.list.items[i].persistent) j.drop(i) else i += 1;
        }
    }

    // -------------------------------------------------- the file
    //
    // "MOSSCJ1\n", then a record per persistent cookie: u32 length of
    // the rest, u32 CRC-32 of the rest, then expiry i64, creation i64,
    // last access i64, flags u8 (host-only 1, secure 2, http-only 4),
    // SameSite u8, then four u16-length strings: name, value, domain,
    // path. Written whole to a new file and renamed over the old: a
    // crash leaves the old file or the new, never half of one; a torn
    // record ends the read.

    pub const file_magic = "MOSSCJ1\n";

    fn recLen(c: *const Cookie) usize {
        return 8 + 8 * 3 + 2 + 8 + c.bytes();
    }

    pub fn fileLen(j: *const Jar) usize {
        var n: usize = file_magic.len;
        for (j.list.items) |*c| if (c.persistent) {
            n += recLen(c);
        };
        return n;
    }

    /// The persistent cookies into `out` (`fileLen` bytes).
    pub fn write(j: *const Jar, out: []u8) usize {
        @memcpy(out[0..file_magic.len], file_magic);
        var at: usize = file_magic.len;
        for (j.list.items) |*c| {
            if (!c.persistent) continue;
            const l = recLen(c);
            const r = out[at .. at + l];
            std.mem.writeInt(u32, r[0..4], @intCast(l - 8), .little);
            var w: usize = 8;
            for ([_]i64{ c.expiry, c.creation, c.last_access }) |v| {
                std.mem.writeInt(i64, r[w..][0..8], v, .little);
                w += 8;
            }
            r[w] = @as(u8, @intFromBool(c.host_only)) | (@as(u8, @intFromBool(c.secure)) << 1) | (@as(u8, @intFromBool(c.http_only)) << 2);
            r[w + 1] = @intFromEnum(c.same_site);
            w += 2;
            for ([_][]const u8{ c.name, c.value, c.domain, c.path }) |s| {
                std.mem.writeInt(u16, r[w..][0..2], @intCast(s.len), .little);
                @memcpy(r[w + 2 .. w + 2 + s.len], s);
                w += 2 + s.len;
            }
            std.mem.writeInt(u32, r[4..8], std.hash.Crc32.hash(r[8..l]), .little);
            at += l;
        }
        return at;
    }

    /// Read a file `write` made: the cookies not expired by `now_ms`;
    /// how many were read.
    pub fn read(j: *Jar, bytes: []const u8, now_ms: i64) usize {
        if (bytes.len < file_magic.len or !std.mem.eql(u8, bytes[0..file_magic.len], file_magic)) return 0;
        const now_s = @divFloor(now_ms, 1000);
        var at: usize = file_magic.len;
        var n: usize = 0;
        while (at + 8 <= bytes.len) {
            const l = std.mem.readInt(u32, bytes[at..][0..4], .little);
            if (l < 26 + 8 or l > bytes.len - at - 8) break;
            const r = bytes[at + 8 .. at + 8 + l];
            if (std.hash.Crc32.hash(r) != std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little)) break;
            at += 8 + l;
            const expiry = std.mem.readInt(i64, r[0..8], .little);
            const creation = std.mem.readInt(i64, r[8..16], .little);
            const last = std.mem.readInt(i64, r[16..24], .little);
            const flags = r[24];
            const ss = std.enums.fromInt(SameSite, r[25]) orelse .unset;
            var strs: [4][]const u8 = undefined;
            var w: usize = 26;
            var ok = true;
            for (&strs) |*s| {
                if (w + 2 > r.len) {
                    ok = false;
                    break;
                }
                const sl = std.mem.readInt(u16, r[w..][0..2], .little);
                if (w + 2 + sl > r.len) {
                    ok = false;
                    break;
                }
                s.* = r[w + 2 .. w + 2 + sl];
                w += 2 + sl;
            }
            if (!ok or expiry <= now_s) continue;
            const c: Cookie = .{
                .name = j.a.dupe(u8, strs[0]) catch break,
                .value = j.a.dupe(u8, strs[1]) catch break,
                .domain = j.a.dupe(u8, strs[2]) catch break,
                .path = j.a.dupe(u8, strs[3]) catch break,
                .expiry = expiry,
                .creation = creation,
                .seq = j.seq + 1,
                .last_access = last,
                .persistent = true,
                .host_only = flags & 1 != 0,
                .secure = flags & 2 != 0,
                .http_only = flags & 4 != 0,
                .same_site = ss,
            };
            j.seq += 1;
            j.list.append(j.a, c) catch break;
            j.bytes += c.bytes();
            n += 1;
        }
        return n;
    }
};

/// A domain the `Domain` attribute may not name: a public suffix the
/// partial table knows, or a single label (`com`, `localhost` excepted
/// only when it is the request's own host, which §5.7 step 9 allows).
pub fn isPublicSuffix(d: []const u8) bool {
    if (std.mem.indexOfScalar(u8, d, '.') == null) return true;
    return urlbar.isSuffix(d);
}

// -------------------------------------------------------------- tests

const tst = std.testing;
/// 2026-12-18 12:00:00 UTC, in ms.
const now: i64 = 1797595200 * 1000;

fn jar() Jar {
    return .{ .a = tst.allocator };
}

fn hdr(j: *Jar, ctx: Context) []const u8 {
    const S = struct {
        var buf: [4096]u8 = undefined;
    };
    return j.header(ctx, now, &S.buf);
}

test "cookies: the cookie-date algorithm (RFC 6265bis §5.1.1)" {
    try tst.expectEqual(@as(?i64, 784111777), parseDate("Sun, 06 Nov 1994 08:49:37 GMT"));
    try tst.expectEqual(@as(?i64, 784111777), parseDate("Sunday, 06-Nov-94 08:49:37 GMT"));
    try tst.expectEqual(@as(?i64, 784111777), parseDate("Sun Nov  6 08:49:37 1994"));
    try tst.expectEqual(@as(?i64, 1797595200), parseDate("Fri, 18 Dec 2026 12:00:00 GMT"));
    // Two-digit years: 70-99 are 19xx, 00-69 20xx.
    try tst.expectEqual(parseDate("Wed, 09 Jun 2021 10:18:14 GMT"), parseDate("Wed, 09 Jun 21 10:18:14 GMT"));
    // Order does not matter, nor case, nor delimiters.
    try tst.expectEqual(@as(?i64, 784111777), parseDate("1994 nov 6 08:49:37"));
    try tst.expect(parseDate("Sun, 31 Feb 2026 08:49:37 GMT") == null);
    try tst.expect(parseDate("Sun, 06 Nov 1994") == null);
    try tst.expect(parseDate("06 Nov 1994 25:00:00") == null);
    try tst.expect(parseDate("06 Nov 1600 01:00:00") == null);
    try tst.expect(parseDate("") == null);
}

test "cookies: parsing Set-Cookie (§5.6)" {
    const p = parse("SID=31d4d96e407aad42; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=60; Domain=.Example.com").?;
    try tst.expectEqualStrings("SID", p.name);
    try tst.expectEqualStrings("31d4d96e407aad42", p.value);
    try tst.expectEqualStrings("/", p.path.?);
    try tst.expect(p.secure and p.http_only);
    try tst.expectEqual(SameSite.strict, p.same_site);
    try tst.expectEqual(@as(?i64, 60), p.max_age);
    try tst.expectEqualStrings("Example.com", p.domain.?);
    // A pair with no '=': the name is empty, the value the whole.
    const q = parse("justvalue").?;
    try tst.expectEqualStrings("", q.name);
    try tst.expectEqualStrings("justvalue", q.value);
    try tst.expect(parse("=") == null);
    try tst.expect(parse("a=b\x01c") == null);
    // A relative Path is the default path; a bad Max-Age is ignored.
    const r = parse("a=b; Path=rel; Max-Age=1x; samesite=bogus").?;
    try tst.expect(r.path == null and r.max_age == null);
    try tst.expectEqual(SameSite.unset, r.same_site);
    // A pair past 4096 bytes is ignored whole.
    var big: [max_pair + 3]u8 = @splat('v');
    big[0] = 'k';
    big[1] = '=';
    try tst.expect(parse(&big) == null);
}

test "cookies: RFC 6265bis §3.1's examples, sent and replaced" {
    var j = jar();
    defer j.deinit();
    const c: Context = .{ .url = "https://www.example.com/" };
    _ = j.store("SID=31d4d96e407aad42", c, now);
    try tst.expectEqualStrings("SID=31d4d96e407aad42", hdr(&j, c));
    _ = j.store("SID=31d4d96e407aad42; Path=/; Secure; HttpOnly", c, now);
    _ = j.store("lang=en-US; Path=/; Domain=example.com", c, now);
    try tst.expectEqualStrings("SID=31d4d96e407aad42; lang=en-US", hdr(&j, c));
    // The domain cookie reaches a sibling host; the host-only one does not.
    try tst.expectEqualStrings("lang=en-US", hdr(&j, .{ .url = "https://docs.example.com/x" }));
    // Secure is not sent over http (an insecure host, not loopback).
    try tst.expectEqualStrings("lang=en-US", hdr(&j, .{ .url = "http://www.example.com/" }));
    // Expires in the past removes it.
    try tst.expectEqual(Stored.deleted, j.store("lang=; Expires=Sun, 06 Nov 1994 08:49:37 GMT; Domain=example.com", c, now));
    try tst.expectEqualStrings("SID=31d4d96e407aad42", hdr(&j, c));
    // HttpOnly is not for script.
    try tst.expectEqualStrings("", hdr(&j, .{ .url = "https://www.example.com/", .http = false }));
}

test "cookies: paths, order and the default path" {
    var j = jar();
    defer j.deinit();
    const c: Context = .{ .url = "https://example.com/docs/guide/page.html" };
    _ = j.store("a=1", c, now); // default path /docs/guide
    _ = j.store("b=2; Path=/", c, now + 1);
    _ = j.store("c=3; Path=/docs", c, now + 2);
    try tst.expectEqualStrings("a=1; c=3; b=2", hdr(&j, c));
    try tst.expectEqualStrings("c=3; b=2", hdr(&j, .{ .url = "https://example.com/docs/" }));
    try tst.expectEqualStrings("b=2", hdr(&j, .{ .url = "https://example.com/docsx" }));
    try tst.expectEqualStrings("/docs/guide", defaultPath("/docs/guide/page.html"));
    try tst.expectEqualStrings("/", defaultPath("/page"));
    try tst.expectEqualStrings("/", defaultPath(""));
}

test "cookies: domains, public suffixes and host-only" {
    var j = jar();
    defer j.deinit();
    const c: Context = .{ .url = "https://shop.example.co.uk/" };
    try tst.expectEqual(Stored{ .refused = .public_suffix }, j.store("a=1; Domain=co.uk", c, now));
    try tst.expectEqual(Stored{ .refused = .public_suffix }, j.store("a=1; Domain=uk", c, now));
    try tst.expectEqual(Stored{ .refused = .domain_mismatch }, j.store("a=1; Domain=other.co.uk", c, now));
    try tst.expectEqual(Stored.stored, j.store("a=1; Domain=example.co.uk", c, now));
    try tst.expectEqualStrings("a=1", hdr(&j, .{ .url = "https://www.example.co.uk/" }));
    // A single-label host may name itself: a host-only cookie.
    try tst.expectEqual(Stored.stored, j.store("b=2; Domain=localhost", .{ .url = "http://localhost:8080/" }, now));
    try tst.expectEqualStrings("b=2", hdr(&j, .{ .url = "http://localhost/" }));
    // IP addresses do not domain-match their suffixes.
    try tst.expect(!domainMatch("1.2.3.4", "2.3.4"));
    try tst.expect(domainMatch("a.b.example.com", "example.com"));
    try tst.expect(!domainMatch("badexample.com", "example.com"));
}

test "cookies: Secure, prefixes and leaving secure cookies alone" {
    var j = jar();
    defer j.deinit();
    const s: Context = .{ .url = "https://example.com/" };
    const p: Context = .{ .url = "http://example.com/" };
    try tst.expectEqual(Stored{ .refused = .secure_from_insecure }, j.store("a=1; Secure", p, now));
    try tst.expectEqual(Stored.stored, j.store("a=1; Secure", s, now));
    try tst.expectEqual(Stored{ .refused = .overwrites_secure }, j.store("a=2", p, now));
    try tst.expectEqual(Stored{ .refused = .prefix }, j.store("__Secure-x=1", s, now));
    try tst.expectEqual(Stored.stored, j.store("__Secure-x=1; Secure", s, now));
    try tst.expectEqual(Stored{ .refused = .prefix }, j.store("__Host-x=1; Secure; Path=/; Domain=example.com", s, now));
    try tst.expectEqual(Stored{ .refused = .prefix }, j.store("__Host-x=1; Secure; Path=/a", s, now));
    try tst.expectEqual(Stored.stored, j.store("__Host-x=1; Secure; Path=/", s, now));
    try tst.expectEqual(Stored{ .refused = .prefix }, j.store("__host-y=1", s, now));
    // localhost is a secure context over http.
    try tst.expectEqual(Stored.stored, j.store("l=1; Secure", .{ .url = "http://localhost:3000/" }, now));
}

test "cookies: SameSite on cross-site requests" {
    var j = jar();
    defer j.deinit();
    const c: Context = .{ .url = "https://example.com/" };
    _ = j.store("s=1; SameSite=Strict", c, now);
    _ = j.store("l=1; SameSite=Lax", c, now + 1);
    _ = j.store("d=1", c, now + 2);
    _ = j.store("n=1; SameSite=None; Secure", c, now + 3);
    try tst.expectEqual(Stored{ .refused = .same_site_none_insecure }, j.store("x=1; SameSite=None", c, now));
    try tst.expectEqualStrings("s=1; l=1; d=1; n=1", hdr(&j, c));
    // A cross-site subresource: only None.
    try tst.expectEqualStrings("n=1", hdr(&j, .{ .url = "https://example.com/", .same_site = false }));
    // A cross-site top-level GET: Lax and the default too, never Strict.
    try tst.expectEqualStrings("l=1; d=1; n=1", hdr(&j, .{ .url = "https://example.com/", .same_site = false, .top_level = true }));
    // ... but not for a POST.
    try tst.expectEqualStrings("n=1", hdr(&j, .{ .url = "https://example.com/", .same_site = false, .top_level = true, .safe_method = false }));
    // Set from a cross-site subresource: only None is kept.
    try tst.expectEqual(Stored{ .refused = .cross_site }, j.store("z=1", .{ .url = "https://example.com/", .same_site = false }, now));
    try tst.expectEqual(Stored.stored, j.store("z=1; SameSite=None; Secure", .{ .url = "https://example.com/", .same_site = false }, now));
    // A cross-site top-level navigation may set Lax ones.
    try tst.expectEqual(Stored.stored, j.store("y=1", .{ .url = "https://example.com/", .same_site = false, .top_level = true }, now));
    try tst.expect(sameSite("https://a.example.com/x", "https://b.example.com/y"));
    try tst.expect(!sameSite("https://example.com/", "http://example.com/"));
    try tst.expect(!sameSite("https://example.com/", "https://example.org/"));
}

test "cookies: script may not set or overwrite HttpOnly" {
    var j = jar();
    defer j.deinit();
    const c: Context = .{ .url = "https://example.com/" };
    const js: Context = .{ .url = "https://example.com/", .http = false };
    try tst.expectEqual(Stored{ .refused = .http_only_from_script }, j.store("a=1; HttpOnly", js, now));
    _ = j.store("a=1; HttpOnly", c, now);
    try tst.expectEqual(Stored{ .refused = .overwrites_http_only }, j.store("a=2", js, now));
    try tst.expectEqual(Stored.stored, j.store("b=2", js, now));
    try tst.expectEqualStrings("b=2", hdr(&j, js));
    try tst.expectEqualStrings("a=1; b=2", hdr(&j, c));
}

test "cookies: Max-Age wins, the 400-day cap, a replaced cookie keeps its creation" {
    var j = jar();
    defer j.deinit();
    const c: Context = .{ .url = "https://example.com/" };
    _ = j.store("a=1; Max-Age=100000000; Expires=Sun, 06 Nov 1994 08:49:37 GMT", c, now);
    try tst.expectEqual(@divFloor(now, 1000) + max_age_s, j.list.items[0].expiry);
    _ = j.store("b=1", c, now + 5);
    _ = j.store("a=2", c, now + 10);
    // a kept its creation, so it still goes first.
    try tst.expectEqualStrings("a=2; b=1", hdr(&j, c));
    try tst.expectEqual(Stored.deleted, j.store("a=; Max-Age=0", c, now));
    try tst.expectEqualStrings("b=1", hdr(&j, c));
}

test "cookies: the bound per site evicts the least recently used" {
    var j = jar();
    defer j.deinit();
    var lb: [32]u8 = undefined;
    for (0..per_site + 5) |i| {
        _ = j.store(try std.fmt.bufPrint(&lb, "c{d}=v", .{i}), .{ .url = "https://example.com/" }, now + @as(i64, @intCast(i)));
    }
    try tst.expectEqual(@as(usize, per_site), j.countFor("www.example.com"));
    _ = j.store("other=1", .{ .url = "https://example.org/" }, now);
    try tst.expectEqual(@as(usize, 1), j.countFor("example.org"));
    try tst.expectEqual(@as(usize, per_site), j.clearSite("example.com"));
    try tst.expectEqual(@as(usize, 1), j.list.items.len);
}

test "cookies: the file keeps persistent cookies, drops session ones, stops at a torn record" {
    var j = jar();
    defer j.deinit();
    const c: Context = .{ .url = "https://example.com/" };
    _ = j.store("keep=1; Max-Age=3600; HttpOnly; SameSite=Lax", c, now);
    _ = j.store("sess=1", c, now);
    _ = j.store("keep2=2; Max-Age=3600; Domain=example.com; Secure", c, now);
    const buf = try tst.allocator.alloc(u8, j.fileLen());
    defer tst.allocator.free(buf);
    try tst.expectEqual(buf.len, j.write(buf));
    var k = jar();
    defer k.deinit();
    try tst.expectEqual(@as(usize, 2), k.read(buf, now));
    try tst.expectEqualStrings("keep=1; keep2=2", hdr(&k, c));
    try tst.expect(k.list.items[0].http_only and k.list.items[0].same_site == .lax);
    // Expired by the time it is read: gone.
    var e = jar();
    defer e.deinit();
    try tst.expectEqual(@as(usize, 0), e.read(buf, now + 7200 * 1000));
    // Torn anywhere: the whole records before the cut, never a crash.
    for (0..buf.len) |cut| {
        var t = jar();
        defer t.deinit();
        const n = t.read(buf[0..cut], now);
        try tst.expect(n <= 2);
        if (cut == buf.len - 1) try tst.expectEqual(@as(usize, 1), n);
    }
    j.endSession();
    try tst.expectEqual(@as(usize, 2), j.list.items.len);
}

test "cookies: a compromised page that names another origin gets nothing of it" {
    var j = jar();
    defer j.deinit();
    _ = j.store("bank=secret; Max-Age=3600", .{ .url = "https://bank.example/" }, now);
    _ = j.store("evil=1", .{ .url = "https://evil.example/" }, now);
    // The host served the page evil.example's document; the page then
    // reports (a `url` event, as pushState would) bank.example's URL.
    const served = "https://evil.example/landing";
    for ([_][]const u8{ "https://bank.example/account", "https://BANK.example/", "https://evil.example.bank.example/", "http://evil.example/", "" }) |claimed| {
        const u = documentUrl(served, claimed);
        try tst.expectEqualStrings(served, u);
        try tst.expectEqualStrings("evil=1", hdr(&j, .{ .url = u, .http = false }));
        // Nor can it set one for the bank through document.cookie.
        try tst.expectEqual(Stored{ .refused = .domain_mismatch }, j.store("bank=stolen; Domain=bank.example", .{ .url = u, .http = false }, now));
    }
    // A same-origin report (pushState) is the document's path.
    try tst.expectEqualStrings("https://evil.example/other?x", documentUrl(served, "https://evil.example/other?x"));
    // An error page (nothing served) has no origin at all.
    try tst.expectEqualStrings("", documentUrl("", "https://bank.example/"));
    try tst.expectEqualStrings("secret", j.list.items[0].value);
}

test "cookies: a request URL's parts" {
    var hb: [256]u8 = undefined;
    const t = target("https://User@WWW.Example.com:8443/a/b?q#f", &hb).?;
    try tst.expectEqualStrings("www.example.com", t.host);
    try tst.expectEqualStrings("/a/b", t.path);
    try tst.expect(t.secure());
    const u = target("http://[::1]:80", &hb).?;
    try tst.expectEqualStrings("[::1]", u.host);
    try tst.expectEqualStrings("/", u.path);
    try tst.expect(u.secure());
}
