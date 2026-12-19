//! The page host's request queue, as a policy: which of the requests its
//! pages started goes to the network next, under which bounds. The host
//! (`user/webfetch.zig`) keeps the table and its workers ask `pick`; the
//! decisions are here so the order is host-tested, as `eventloop` is for
//! the page's turn.
//!
//! The bounds, and why (DESIGN.md "Requests that do not block the page"):
//!
//! - The host's HTTP client speaks HTTP/1.1, one request per connection at
//!   a time: no pipelining (a slow answer holds up the ones behind it, and
//!   a server may not take them), no HTTP/2. So concurrency is
//!   connections, and a connection is a worker's for as long as it reads.
//!   `workers` is how many requests the host has on the wire at once.
//! - The network service has sixteen sockets for the whole system
//!   (`user/net/tcp.zig`'s `max_socks`, a megabyte of receive buffer
//!   each), shared with every listener and every other program's
//!   connections, and a socket lingers up to two seconds after it is
//!   closed. That, not the servers, is the bound here: browsers allow six
//!   connections to an origin over HTTP/1.1 (RFC 9112 §9.4 leaves the
//!   number to the client); this host allows four, and four in all.
//! - `per_origin`: four to one scheme+host+port; a fifth waits.
//! - `max_conns`: the connections the host holds at once, reading or
//!   paused with a full buffer (back-pressure below): each is a socket in
//!   the network service and, for https, a TLS session in the host.
//! - `per_page_conns`: one page holds at most this many of them, so a page
//!   that starts many and reads none cannot take the host's every
//!   connection from the others.
//! - `per_page_slots`: a page's requests at the host, queued or open; past
//!   it the host says `busy` and the page keeps the rest in its own queue,
//!   in its own priority order.
//! - `ring`: the bytes the host holds for one request the page has not
//!   taken: the socket is not read past them (the request is `paused` and
//!   its worker goes to another). A page that never reads costs the host
//!   `per_page_slots × ring` at most.
//!
//! Fairness: a worker takes the next page round the table that has work
//! it may start (round robin), and that page's best request: its priority
//! (Fetch's "priority" and HTML's render-blocking: the document, then
//! sheets and scripts that block, then a script's own requests, then
//! pictures by their distance from the view), then a body that was paused
//! (its connection is already open), then the oldest.
const std = @import("std");

/// What a request is for, most urgent first.
pub const Priority = enum(u3) {
    document = 0,
    /// Render- or parser-blocking: a sheet, a classic script that blocks,
    /// a module the document waits on, a web font.
    blocking = 1,
    /// A script's own `fetch` or XMLHttpRequest, an inserted script.
    fetch = 2,
    /// A picture in the viewport.
    picture_view = 3,
    /// A picture within a few viewports of it.
    picture_near = 4,
    /// Anything else: a beacon, a picture far away, a speculative start.
    rest = 5,
};

pub const workers = 4;
pub const per_origin = 4;
pub const max_conns = 6;
pub const per_page_conns = 4;
pub const max_slots = 24;
pub const per_page_slots = 12;
pub const ring = 64 << 10;

pub const State = enum(u8) {
    free,
    /// Started by the page, not yet on the wire.
    queued,
    /// A worker has it: connecting, or reading into its buffer.
    running,
    /// Its buffer is full and its connection open: the page has not
    /// taken the bytes yet.
    paused,
    /// Paused, and the page has taken enough to read on.
    resumable,
    /// The answer is all in (or failed); the page has not taken it all.
    done,
};

pub const Entry = struct {
    state: State = .free,
    page: u8 = 0,
    prio: Priority = .rest,
    /// Order of arrival (ties go to the oldest).
    seq: u32 = 0,
    /// The scheme+host+port's hash: `per_origin` counts by it.
    origin: u32 = 0,
    /// The page waits on this one now (a parked take): it may start past
    /// the connection bounds. Else a page waiting on a request queued
    /// behind its own paused ones — paused because the page, waiting,
    /// reads none of them — waits for ever.
    urgent: bool = false,

    /// Holds a connection: on the wire, or paused on one.
    pub fn holdsConn(e: Entry) bool {
        return e.state == .running or e.state == .paused or e.state == .resumable;
    }
};

pub fn originHash(url: []const u8) u32 {
    // scheme://host:port, up to the path.
    const start = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const end = if (std.mem.indexOfAnyPos(u8, url, start, "/?#")) |e| e else url.len;
    return @truncate(std.hash.Wyhash.hash(0, url[0..end]));
}

/// The request a free worker takes next, or null when none may start.
/// `last_page` is the page the last pick went to (round robin); it is
/// advanced to the page of the request picked.
pub fn pick(entries: []const Entry, last_page: *u8, n_pages: u8) ?usize {
    var conns: usize = 0;
    for (entries) |e| {
        if (e.holdsConn()) conns += 1;
    }
    var k: u8 = 1;
    while (k <= n_pages) : (k += 1) {
        const pg: u8 = @intCast((@as(u16, last_page.*) + k) % n_pages);
        if (bestOf(entries, pg, conns)) |i| {
            last_page.* = pg;
            return i;
        }
    }
    return null;
}

fn bestOf(entries: []const Entry, pg: u8, conns: usize) ?usize {
    var page_conns: usize = 0;
    for (entries) |e| {
        if (e.page == pg and e.holdsConn()) page_conns += 1;
    }
    var best: ?usize = null;
    for (entries, 0..) |e, i| {
        if (e.page != pg) continue;
        switch (e.state) {
            // A paused body that may read on holds its connection already.
            .resumable => {},
            .queued => if (!e.urgent) {
                if (conns >= max_conns or page_conns >= per_page_conns) continue;
                var same: usize = 0;
                for (entries) |o| {
                    if (o.holdsConn() and o.origin == e.origin) same += 1;
                }
                if (same >= per_origin) continue;
            },
            else => continue,
        }
        if (best == null or better(e, entries[best.?])) best = i;
    }
    return best;
}

fn better(a: Entry, b: Entry) bool {
    if (a.urgent != b.urgent) return a.urgent;
    if (a.prio != b.prio) return @intFromEnum(a.prio) < @intFromEnum(b.prio);
    if ((a.state == .resumable) != (b.state == .resumable)) return a.state == .resumable;
    return a.seq < b.seq;
}

/// How many of `pg`'s requests the host holds (any state but free).
pub fn pageSlots(entries: []const Entry, pg: u8) usize {
    var n: usize = 0;
    for (entries) |e| {
        if (e.state != .free and e.page == pg) n += 1;
    }
    return n;
}

/// A request's buffer at the host: what the worker read and the page has
/// not taken, oldest first. The socket is not read while it is full.
pub const Ring = struct {
    buf: []u8,
    head: usize = 0,
    len: usize = 0,

    pub fn room(r: *const Ring) usize {
        return r.buf.len - r.len;
    }

    /// Append what fits of `bytes`; how much did.
    pub fn put(r: *Ring, bytes: []const u8) usize {
        const n = @min(bytes.len, r.room());
        var i: usize = 0;
        while (i < n) {
            const at = (r.head + r.len) % r.buf.len;
            const run = @min(n - i, r.buf.len - at);
            @memcpy(r.buf[at .. at + run], bytes[i .. i + run]);
            r.len += run;
            i += run;
        }
        return n;
    }

    /// The contiguous free run where the next bytes go (for a decoder that
    /// writes in place), and `wrote` to commit them.
    pub fn freeRun(r: *const Ring) []u8 {
        if (r.len == r.buf.len) return r.buf[0..0];
        const at = (r.head + r.len) % r.buf.len;
        const end = if (at >= r.head) r.buf.len else r.head;
        return r.buf[at..end];
    }

    pub fn wrote(r: *Ring, n: usize) void {
        r.len += n;
    }

    /// Move up to `out.len` bytes out; how many.
    pub fn take(r: *Ring, out: []u8) usize {
        const n = @min(out.len, r.len);
        var i: usize = 0;
        while (i < n) {
            const run = @min(n - i, r.buf.len - r.head);
            @memcpy(out[i .. i + run], r.buf[r.head .. r.head + run]);
            r.head = (r.head + run) % r.buf.len;
            r.len -= run;
            i += run;
        }
        // The head is never reset when it empties: a free run handed out
        // before a take stays where `wrote` will commit it.
        return n;
    }
};

test "a worker goes round the pages, and takes a page's most urgent first" {
    var t: [8]Entry = @splat(.{});
    t[0] = .{ .state = .queued, .page = 0, .prio = .picture_near, .seq = 1, .origin = 1 };
    t[1] = .{ .state = .queued, .page = 0, .prio = .blocking, .seq = 2, .origin = 1 };
    t[2] = .{ .state = .queued, .page = 1, .prio = .rest, .seq = 3, .origin = 2 };
    t[3] = .{ .state = .queued, .page = 0, .prio = .blocking, .seq = 4, .origin = 1 };
    var last: u8 = 1;
    // Page 0 after page 1; its blocking sheet before the picture, the
    // older of two blocking first.
    try std.testing.expectEqual(@as(?usize, 1), pick(&t, &last, 2));
    t[1].state = .running;
    // Then page 1, though page 0 has more urgent work: pages take turns.
    try std.testing.expectEqual(@as(?usize, 2), pick(&t, &last, 2));
    t[2].state = .running;
    try std.testing.expectEqual(@as(?usize, 3), pick(&t, &last, 2));
}

test "the bounds: per origin, per page, for the host" {
    var t: [max_slots]Entry = @splat(.{});
    for (0..per_origin) |i| t[i] = .{ .state = .running, .page = 0, .origin = 7, .seq = @intCast(i) };
    t[per_origin] = .{ .state = .queued, .page = 1, .origin = 7, .seq = 50 };
    var last: u8 = 0;
    // One past the bound to one origin waits, whichever page asks.
    try std.testing.expectEqual(@as(?usize, null), pick(&t, &last, 2));
    t[per_origin].origin = 8;
    try std.testing.expectEqual(@as(?usize, per_origin), pick(&t, &last, 2));
    // Page 0 holds its bound: one more, to another origin, waits.
    t[per_origin] = .{ .state = .queued, .page = 0, .origin = 9, .seq = 51 };
    try std.testing.expectEqual(@as(?usize, null), pick(&t, &last, 2));
    // One the page waits on goes past its bounds: those it holds are
    // paused because the waiting page reads none of them.
    t[per_origin].urgent = true;
    try std.testing.expectEqual(@as(?usize, per_origin), pick(&t, &last, 2));
    t[per_origin].urgent = false;
    // A paused body of a page at its bound may still read on.
    t[0].state = .resumable;
    try std.testing.expectEqual(@as(?usize, 0), pick(&t, &last, 2));
    // The host's bound: its connections held, nothing new starts.
    var u: [max_slots]Entry = @splat(.{});
    for (0..max_conns) |i| u[i] = .{ .state = .paused, .page = @intCast(i % 4), .origin = @intCast(i), .seq = @intCast(i) };
    u[max_conns] = .{ .state = .queued, .page = 3, .origin = 99, .seq = 99 };
    try std.testing.expectEqual(@as(?usize, null), pick(&u, &last, 4));
}

test "a request's ring holds what the page has not taken, in order" {
    var mem: [8]u8 = undefined;
    var r: Ring = .{ .buf = &mem };
    try std.testing.expectEqual(@as(usize, 5), r.put("hello"));
    var out: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), r.take(&out));
    try std.testing.expectEqualStrings("hel", &out);
    // Wraps: 2 left + 6 = full.
    try std.testing.expectEqual(@as(usize, 6), r.put("world!!!"));
    try std.testing.expectEqual(@as(usize, 0), r.room());
    var all: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), r.take(&all));
    try std.testing.expectEqualStrings("loworld!", &all);
    // The free run for an in-place decoder.
    const run = r.freeRun();
    @memcpy(run[0..2], "ab");
    r.wrote(2);
    try std.testing.expectEqual(@as(usize, 2), r.take(&out));
    try std.testing.expectEqualStrings("ab", out[0..2]);
    try std.testing.expectEqual(originHash("http://a:8080/x?y"), originHash("http://a:8080/z"));
    try std.testing.expect(originHash("http://a:8080/x") != originHash("http://a:8081/x"));
}

/// A request header a page asked for (`fetch`'s `headers`, an
/// XMLHttpRequest's `setRequestHeader`).
pub const Header = struct { name: []const u8, value: []const u8 };

/// The headers a page may set on its request, from its "name: value"
/// lines (CRLF between): what Fetch §2.2.2 forbids a script to set
/// (`Host`, `Cookie`, `Origin`, `Content-Length`, the connection's own,
/// `Proxy-` and `Sec-` names) is left out, and so is anything that is not
/// a token name and a value without a line break (a header cannot be
/// smuggled into the head). A cross-origin request keeps only the
/// CORS-safelisted ones (Fetch §2.2.2 "CORS-safelisted request-header"):
/// a request with any other is one Fetch preflights, which this host
/// does not. Into `out`; how many.
pub fn pageHeaders(raw: []const u8, cross_origin: bool, out: []Header) usize {
    const forbidden = [_][]const u8{ "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method", "connection", "content-length", "cookie", "cookie2", "date", "dnt", "expect", "host", "keep-alive", "origin", "referer", "set-cookie", "te", "trailer", "transfer-encoding", "upgrade", "via", "user-agent" };
    const safelisted = [_][]const u8{ "accept", "accept-language", "content-language", "content-type" };
    var n: usize = 0;
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    lines: while (it.next()) |line| {
        if (n == out.len) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (name.len == 0 or name.len > 64 or value.len > 1024) continue;
        for (name) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null)) continue :lines;
        for (value) |c| if (c == '\r' or c == '\n' or c == 0) continue :lines;
        for (forbidden) |f| if (std.ascii.eqlIgnoreCase(name, f)) continue :lines;
        if (std.ascii.startsWithIgnoreCase(name, "proxy-") or std.ascii.startsWithIgnoreCase(name, "sec-")) continue;
        if (cross_origin) {
            var ok = false;
            for (safelisted) |s| ok = ok or std.ascii.eqlIgnoreCase(name, s);
            if (!ok) continue;
        }
        out[n] = .{ .name = name, .value = value };
        n += 1;
    }
    return n;
}

/// The room a response's headers have on their way to the page.
pub const exposed_max = 4096;

/// The response headers a script's request may read (`Response.headers`,
/// XMLHttpRequest's `getResponseHeader`), decided by the host, which
/// alone sees the head and knows whether the request was cross-origin:
/// never `Set-Cookie` or `Set-Cookie2` (Fetch §2.2.6 "forbidden response-
/// header name"); for a cross-origin answer only the CORS-safelisted
/// names (Fetch §2.2.6: `Cache-Control`, `Content-Language`,
/// `Content-Length`, `Content-Type`, `Expires`, `Last-Modified`,
/// `Pragma`) and those its `Access-Control-Expose-Headers` lists — `*`
/// meaning all of them unless the request carried credentials (Fetch
/// §3.2.3; §4.1 main fetch step 14's "CORS filtered response"). As
/// "name: value" lines, CRLF after each, names lowercased, into `out`;
/// a line that does not fit is left out. The length written.
pub fn exposedHeaders(headers: []const Header, cross_origin: bool, with_creds: bool, out: []u8) usize {
    const safelisted = [_][]const u8{ "cache-control", "content-language", "content-length", "content-type", "expires", "last-modified", "pragma" };
    var expose: []const u8 = "";
    if (cross_origin) for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "access-control-expose-headers")) {
        expose = h.value;
    };
    var at: usize = 0;
    each: for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "set-cookie") or std.ascii.eqlIgnoreCase(h.name, "set-cookie2")) continue;
        if (h.name.len == 0 or h.name.len > 128) continue;
        for (h.value) |c| if (c == '\r' or c == '\n' or c == 0) continue :each;
        if (cross_origin) {
            var ok = false;
            for (safelisted) |s| ok = ok or std.ascii.eqlIgnoreCase(h.name, s);
            var it = std.mem.tokenizeAny(u8, expose, ", \t");
            while (!ok) {
                const tok = it.next() orelse break;
                ok = std.ascii.eqlIgnoreCase(tok, h.name) or (std.mem.eql(u8, tok, "*") and !with_creds);
            }
            if (!ok) continue;
        }
        const need = h.name.len + 2 + h.value.len + 2;
        if (at + need > out.len) continue;
        for (h.name, out[at .. at + h.name.len]) |c, *o| o.* = std.ascii.toLower(c);
        at += h.name.len;
        @memcpy(out[at .. at + 2], ": ");
        at += 2;
        @memcpy(out[at .. at + h.value.len], h.value);
        at += h.value.len;
        @memcpy(out[at .. at + 2], "\r\n");
        at += 2;
    }
    return at;
}

test "a response's headers: what a script may read, the host deciding" {
    const hs = [_]Header{
        .{ .name = "Content-Type", .value = "text/vnd.x.partial+html" },
        .{ .name = "Set-Cookie", .value = "a=b" },
        .{ .name = "X-Verified-Res", .value = "1" },
        .{ .name = "X-Other", .value = "2" },
        .{ .name = "Access-Control-Expose-Headers", .value = "x-other" },
    };
    var buf: [512]u8 = undefined;
    // Same-origin: all of them but the cookies.
    try std.testing.expectEqualStrings("content-type: text/vnd.x.partial+html\r\nx-verified-res: 1\r\nx-other: 2\r\naccess-control-expose-headers: x-other\r\n", buf[0..exposedHeaders(&hs, false, false, &buf)]);
    // Cross-origin: the safelisted, and what the answer exposes.
    try std.testing.expectEqualStrings("content-type: text/vnd.x.partial+html\r\nx-other: 2\r\n", buf[0..exposedHeaders(&hs, true, false, &buf)]);
    const star = [_]Header{ .{ .name = "X-A", .value = "1" }, .{ .name = "Access-Control-Expose-Headers", .value = "*" } };
    try std.testing.expectEqualStrings("x-a: 1\r\naccess-control-expose-headers: *\r\n", buf[0..exposedHeaders(&star, true, false, &buf)]);
    // `*` is a name, not a wildcard, for a request with credentials.
    try std.testing.expectEqualStrings("", buf[0..exposedHeaders(&star, true, true, &buf)]);
    // What does not fit is left out.
    try std.testing.expectEqualStrings("x-a: 1\r\n", buf[0..exposedHeaders(&star, false, false, buf[0..12])]);
}

test "a page's request headers: what it may set, and nothing smuggled" {
    var out: [8]Header = undefined;
    const raw = "accept: text/vnd.example.partial+html, text/html;q=0.9\r\nx-retry: attempt=0, max=3\r\nhost: elsewhere\r\ncookie: a=b\r\nsec-fetch-mode: cors\r\nbad name: x\r\ncontent-type: application/json";
    const n = pageHeaders(raw, false, &out);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("accept", out[0].name);
    try std.testing.expectEqualStrings("text/vnd.example.partial+html, text/html;q=0.9", out[0].value);
    try std.testing.expectEqualStrings("x-retry", out[1].name);
    try std.testing.expectEqualStrings("content-type", out[2].name);
    // Cross-origin: only the safelisted ones (no preflight here).
    try std.testing.expectEqual(@as(usize, 2), pageHeaders(raw, true, &out));
    try std.testing.expectEqualStrings("accept", out[0].name);
    try std.testing.expectEqualStrings("content-type", out[1].name);
}

/// Whether request header `h` is CORS-safelisted (Fetch §2.2.2
/// "CORS-safelisted request-header"): its name one of four, its value
/// within 128 bytes and free of the unsafe bytes, and a `Content-Type`
/// one of the three a form can send.
pub fn safelistedRequestHeader(h: Header) bool {
    if (h.value.len > 128) return false;
    if (std.ascii.eqlIgnoreCase(h.name, "accept")) {
        for (h.value) |c| if (corsUnsafeByte(c)) return false;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(h.name, "accept-language") or std.ascii.eqlIgnoreCase(h.name, "content-language")) {
        for (h.value) |c| if (!(std.ascii.isAlphanumeric(c) or c == ' ' or c == '*' or c == ',' or c == '-' or c == '.' or c == ';' or c == '=')) return false;
        return true;
    }
    if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
        for (h.value) |c| if (corsUnsafeByte(c)) return false;
        const essence = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, h.value, ';')) |i| h.value[0..i] else h.value, " \t");
        return std.ascii.eqlIgnoreCase(essence, "application/x-www-form-urlencoded") or std.ascii.eqlIgnoreCase(essence, "multipart/form-data") or std.ascii.eqlIgnoreCase(essence, "text/plain");
    }
    return false;
}

/// Fetch §2.2.2 "CORS-unsafe request-header byte".
fn corsUnsafeByte(c: u8) bool {
    return (c < 0x20 and c != '\t') or c == '"' or c == '(' or c == ')' or c == ':' or c == '<' or c == '>' or c == '?' or c == '@' or c == '[' or c == '\\' or c == ']' or c == '{' or c == '}' or c == 0x7f;
}

/// The names a cross-origin request must ask the server about first
/// (Fetch §4.1 main fetch step 12's "CORS-preflight flag"; §4.8): those
/// of its headers that are not safelisted, lowercased, sorted, joined by
/// ","; empty when the request needs no preflight (its method, GET or
/// POST, is always a CORS-safelisted one here). Into `out`.
pub fn preflightNames(hs: []const Header, out: []u8) []const u8 {
    var names: [16][]const u8 = undefined;
    var n: usize = 0;
    for (hs) |h| {
        if (safelistedRequestHeader(h) or n == names.len) continue;
        names[n] = h.name;
        n += 1;
    }
    std.mem.sort([]const u8, names[0..n], {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            var i: usize = 0;
            while (i < a.len and i < b.len) : (i += 1) {
                const x = std.ascii.toLower(a[i]);
                const y = std.ascii.toLower(b[i]);
                if (x != y) return x < y;
            }
            return a.len < b.len;
        }
    }.lt);
    var at: usize = 0;
    for (names[0..n], 0..) |nm, k| {
        const need = nm.len + @intFromBool(k > 0);
        if (at + need > out.len) break;
        if (k > 0) {
            out[at] = ',';
            at += 1;
        }
        for (nm, out[at .. at + nm.len]) |c, *o| o.* = std.ascii.toLower(c);
        at += nm.len;
    }
    return out[0..at];
}

/// What a preflight's answer allows (Fetch §4.8 "CORS-preflight fetch"
/// steps 7: an ok status, the CORS check, then the methods and headers
/// lists): whether the request may go, and how long the answer may be
/// kept (`Access-Control-Max-Age`, 5 s when absent, 2 hours at most).
pub const PreflightVerdict = struct { ok: bool, max_age_s: u32 = 5, why: []const u8 = "" };

pub fn preflightAllows(status: u16, hs: []const Header, origin: []const u8, with_creds: bool, post: bool, names: []const u8) PreflightVerdict {
    if (status < 200 or status > 299) return .{ .ok = false, .why = "the preflight's status is not ok" };
    var acao: []const u8 = "";
    var acac: []const u8 = "";
    var acah: []const u8 = "";
    var max_age: u32 = 5;
    for (hs) |h| {
        const v = std.mem.trim(u8, h.value, " \t");
        if (std.ascii.eqlIgnoreCase(h.name, "access-control-allow-origin")) acao = v;
        if (std.ascii.eqlIgnoreCase(h.name, "access-control-allow-credentials")) acac = v;
        if (std.ascii.eqlIgnoreCase(h.name, "access-control-allow-headers")) acah = v;
        if (std.ascii.eqlIgnoreCase(h.name, "access-control-max-age")) max_age = @min(std.fmt.parseInt(u32, v, 10) catch 5, 7200);
    }
    // The CORS check (Fetch §4.9).
    if (!(std.mem.eql(u8, acao, origin) or (std.mem.eql(u8, acao, "*") and !with_creds))) return .{ .ok = false, .why = "Access-Control-Allow-Origin does not name the page's origin" };
    if (with_creds and !std.mem.eql(u8, acac, "true")) return .{ .ok = false, .why = "credentials asked and not allowed" };
    // GET and POST are CORS-safelisted methods: always allowed; a
    // method list asks nothing more of them.
    _ = post;
    var it = std.mem.tokenizeScalar(u8, names, ',');
    each: while (it.next()) |want| {
        var al = std.mem.tokenizeAny(u8, acah, ", \t");
        while (al.next()) |have| {
            if (std.ascii.eqlIgnoreCase(have, want) or (std.mem.eql(u8, have, "*") and !with_creds)) continue :each;
        }
        return .{ .ok = false, .why = "Access-Control-Allow-Headers does not list a header the request has" };
    }
    return .{ .ok = true, .max_age_s = max_age };
}

test "a cross-origin request's preflight: what needs one, and what its answer allows" {
    var buf: [256]u8 = undefined;
    const simple = [_]Header{ .{ .name = "accept", .value = "text/html" }, .{ .name = "content-type", .value = "text/plain;charset=UTF-8" } };
    try std.testing.expectEqualStrings("", preflightNames(&simple, &buf));
    const json = [_]Header{ .{ .name = "X-Retry", .value = "1" }, .{ .name = "content-type", .value = "application/json" }, .{ .name = "accept", .value = "*/*" } };
    try std.testing.expectEqualStrings("content-type,x-retry", preflightNames(&json, &buf));
    // An unsafe byte in a safelisted header's value makes it unsafe.
    const odd = [_]Header{.{ .name = "accept", .value = "a(b)" }};
    try std.testing.expectEqualStrings("accept", preflightNames(&odd, &buf));
    const ans = [_]Header{ .{ .name = "Access-Control-Allow-Origin", .value = "http://a.test" }, .{ .name = "Access-Control-Allow-Headers", .value = "Content-Type, X-Retry" }, .{ .name = "Access-Control-Max-Age", .value = "600" } };
    const v = preflightAllows(204, &ans, "http://a.test", false, true, "content-type,x-retry");
    try std.testing.expect(v.ok);
    try std.testing.expectEqual(@as(u32, 600), v.max_age_s);
    try std.testing.expect(!preflightAllows(204, &ans, "http://a.test", false, true, "content-type,x-other").ok);
    try std.testing.expect(!preflightAllows(204, &ans, "http://b.test", false, true, "content-type").ok);
    try std.testing.expect(!preflightAllows(500, &ans, "http://a.test", false, true, "content-type").ok);
    // Credentials: the origin named exactly, and allowed; no wildcard.
    const star = [_]Header{ .{ .name = "Access-Control-Allow-Origin", .value = "*" }, .{ .name = "Access-Control-Allow-Headers", .value = "*" } };
    try std.testing.expect(preflightAllows(200, &star, "http://a.test", false, false, "x-retry").ok);
    try std.testing.expect(!preflightAllows(200, &star, "http://a.test", true, false, "x-retry").ok);
    const creds = [_]Header{ .{ .name = "Access-Control-Allow-Origin", .value = "http://a.test" }, .{ .name = "Access-Control-Allow-Credentials", .value = "true" }, .{ .name = "Access-Control-Allow-Headers", .value = "x-retry" } };
    try std.testing.expect(preflightAllows(200, &creds, "http://a.test", true, false, "x-retry").ok);
    // The cache bound.
    const long = [_]Header{ .{ .name = "Access-Control-Allow-Origin", .value = "*" }, .{ .name = "Access-Control-Max-Age", .value = "86400" } };
    try std.testing.expectEqual(@as(u32, 7200), preflightAllows(200, &long, "http://a.test", false, false, "").max_age_s);
}
