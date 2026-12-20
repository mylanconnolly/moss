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
//! - The bytes the host holds that the page has not taken (`Chain`): each
//!   request its own 64 KB block, and past it extra blocks from the
//!   host's pool (`Pool`, 8 MB in 1 MB slabs mapped as needed), at most
//!   `per_page_extra` (4 MB) for one page's requests together. So a body
//!   is read at the wire's speed whatever the page is doing — a long
//!   script, a stream of input — up to the page's bound; there the
//!   request is `paused` (its worker goes to another), the network
//!   service's socket buffer fills, and then TCP's window holds the
//!   server. A page that never reads costs the host
//!   `per_page_slots × ring + per_page_extra × block_len` at most.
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
/// A request's own block: what it may always hold that the page has not
/// taken (the whole of what it could hold before 2026-12-20).
pub const ring = 64 << 10;
pub const block_len = ring;
/// Blocks past their own that one page's requests may hold together:
/// 4 MB the page has not taken. Past it they pause, and the network
/// service's socket buffer (a megabyte a connection) and then TCP's
/// window hold the rest at the server.
pub const per_page_extra = 64;
/// The host's extra blocks for all its pages, mapped a slab (1 MB) at a
/// time as bodies need them and kept for the host's life: 8 MB.
pub const slab_blocks = 16;
pub const pool_slabs = 8;
pub const pool_extra = slab_blocks * pool_slabs;
/// The most blocks one request's chain holds: its own and the page's
/// extra ones.
pub const chain_max = 1 + per_page_extra;

pub const State = enum(u8) {
    free,
    /// Started by the page, not yet on the wire.
    queued,
    /// A worker has it: connecting, or reading into its buffer.
    running,
    /// Its buffer is full and its connection open: the page has not
    /// taken the bytes yet.
    paused,
    /// Paused, and there is room again (the page took some, or another
    /// of its requests gave blocks back): it reads on.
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

/// The blocks requests' bytes wait in at the host. Block `i` below
/// `own.len` is request slot `i`'s own; the rest are extra, in slabs the
/// host maps when a body first needs one (`addSlab`) and keeps.
pub const Pool = struct {
    own: [][block_len]u8,
    slabs: [pool_slabs]?*[slab_blocks][block_len]u8 = @splat(null),
    n_slabs: usize = 0,
    used: std.StaticBitSet(pool_extra) = .initEmpty(),

    pub fn mem(p: *const Pool, id: u16) *[block_len]u8 {
        if (id < p.own.len) return &p.own[id];
        const k = id - p.own.len;
        return &p.slabs[k / slab_blocks].?[k % slab_blocks];
    }

    /// An extra block from the slabs mapped, or null (none free: the host
    /// may map another while it has fewer than `pool_slabs`).
    pub fn takeExtra(p: *Pool) ?u16 {
        var k: usize = 0;
        while (k < p.n_slabs * slab_blocks) : (k += 1) {
            if (!p.used.isSet(k)) {
                p.used.set(k);
                return @intCast(p.own.len + k);
            }
        }
        return null;
    }

    pub fn give(p: *Pool, id: u16) void {
        if (id < p.own.len) return;
        p.used.unset(id - p.own.len);
    }

    /// Whether every extra block mapped is held.
    pub fn full(p: *const Pool) bool {
        return p.used.count() >= p.n_slabs * slab_blocks;
    }

    pub fn mayMap(p: *const Pool) bool {
        return p.n_slabs < pool_slabs;
    }

    pub fn addSlab(p: *Pool, slab: *[slab_blocks][block_len]u8) void {
        p.slabs[p.n_slabs] = slab;
        p.n_slabs += 1;
    }

    pub fn extrasUsed(p: *const Pool) usize {
        return p.used.count();
    }
};

/// A request's bytes at the host that the page has not taken, oldest
/// first: its own block, then extra ones as the page's budget allows. The
/// worker writes into the last block only (`freeRun`, then `wrote`), the
/// table's lock let go meanwhile; a take never gives back the last block,
/// so the run handed out stays the writer's.
pub const Chain = struct {
    ids: [chain_max]u16 = undefined,
    n: usize = 0,
    /// Where the first block's untaken bytes begin.
    head: usize = 0,
    /// The bytes written into the last block.
    tail: usize = 0,
    len: usize = 0,
    /// Extra blocks held (the page's budget counts them).
    extras: usize = 0,

    /// Where the next bytes go: the last block's free run, or a new block
    /// — the slot's own when the chain has not got it, else an extra one
    /// when `extra_ok` (the page's budget) and the pool has one mapped.
    /// Empty when none may be had: the request pauses. Holding the
    /// table's lock, and never while a run handed out is being written.
    pub fn freeRun(c: *Chain, pool: *Pool, slot: u16, extra_ok: bool) []u8 {
        if (c.len == 0 and c.n > 0) c.release(pool);
        if (c.n > 0 and c.tail < block_len) return pool.mem(c.ids[c.n - 1])[c.tail..];
        if (c.n == chain_max) return &.{};
        const id: u16 = if (!c.holds(slot)) slot else if (extra_ok) (pool.takeExtra() orelse return &.{}) else return &.{};
        if (id != slot) c.extras += 1;
        c.ids[c.n] = id;
        c.n += 1;
        c.tail = 0;
        return pool.mem(id)[0..];
    }

    /// Whether `freeRun` would hand out room now.
    pub fn mayGrow(c: *const Chain, pool: *const Pool, slot: u16, extra_ok: bool) bool {
        if (c.len == 0) return true;
        if (c.n > 0 and c.tail < block_len) return true;
        if (c.n == chain_max) return false;
        return !c.holds(slot) or (extra_ok and (!pool.full() or pool.mayMap()));
    }

    fn holds(c: *const Chain, id: u16) bool {
        for (c.ids[0..c.n]) |x| if (x == id) return true;
        return false;
    }

    pub fn wrote(c: *Chain, n: usize) void {
        c.tail += n;
        c.len += n;
    }

    /// Move up to `out.len` bytes out; how many. A block emptied before
    /// the last goes back to the pool.
    pub fn take(c: *Chain, pool: *Pool, out: []u8) usize {
        var got: usize = 0;
        while (got < out.len and c.len > 0) {
            const end = if (c.n == 1) c.tail else block_len;
            const run = @min(out.len - got, end - c.head);
            @memcpy(out[got .. got + run], pool.mem(c.ids[0])[c.head .. c.head + run]);
            c.head += run;
            c.len -= run;
            got += run;
            if (c.head == block_len and c.n > 1) c.popFirst(pool);
        }
        return got;
    }

    fn popFirst(c: *Chain, pool: *Pool) void {
        const id = c.ids[0];
        if (id >= pool.own.len) c.extras -= 1;
        pool.give(id);
        std.mem.copyForwards(u16, c.ids[0 .. c.n - 1], c.ids[1..c.n]);
        c.n -= 1;
        c.head = 0;
    }

    /// Every block back (the request is free, or its bytes go nowhere).
    /// Never while a worker writes into it.
    pub fn release(c: *Chain, pool: *Pool) void {
        for (c.ids[0..c.n]) |id| pool.give(id);
        c.* = .{};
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

test "a request's chain: its own block, then extras within the page's budget, in order" {
    const own = try std.testing.allocator.alloc([block_len]u8, 2);
    defer std.testing.allocator.free(own);
    const slab = try std.testing.allocator.create([slab_blocks][block_len]u8);
    defer std.testing.allocator.destroy(slab);
    var pool: Pool = .{ .own = own };
    var c: Chain = .{};
    // Its own block first, with no extra allowed.
    var run = c.freeRun(&pool, 1, false);
    try std.testing.expectEqual(@as(usize, block_len), run.len);
    try std.testing.expect(run.ptr == &own[1]);
    @memset(run, 'a');
    c.wrote(run.len);
    // Full, and no extra allowed: it pauses.
    try std.testing.expectEqual(@as(usize, 0), c.freeRun(&pool, 1, false).len);
    try std.testing.expect(!c.mayGrow(&pool, 1, false));
    // Allowed, but no slab mapped: it pauses too, and the host may map.
    try std.testing.expectEqual(@as(usize, 0), c.freeRun(&pool, 1, true).len);
    try std.testing.expect(pool.mayMap());
    try std.testing.expect(c.mayGrow(&pool, 1, true));
    pool.addSlab(slab);
    run = c.freeRun(&pool, 1, true);
    try std.testing.expectEqual(@as(usize, block_len), run.len);
    @memset(run[0..100], 'b');
    c.wrote(100);
    try std.testing.expectEqual(@as(usize, 1), c.extras);
    try std.testing.expectEqual(@as(usize, 1), pool.extrasUsed());
    // A second request of another slot takes its own, then an extra.
    var d: Chain = .{};
    _ = d.freeRun(&pool, 0, true);
    d.wrote(block_len);
    _ = d.freeRun(&pool, 0, true);
    d.wrote(10);
    try std.testing.expectEqual(@as(usize, 2), pool.extrasUsed());
    // A take across the blocks gives the first back (the slot's own:
    // nothing to the pool) and keeps the last.
    const out = try std.testing.allocator.alloc(u8, block_len + 50);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqual(out.len, c.take(&pool, out));
    try std.testing.expectEqual(@as(u8, 'a'), out[block_len - 1]);
    try std.testing.expectEqual(@as(u8, 'b'), out[block_len]);
    try std.testing.expectEqual(@as(usize, 1), c.n);
    try std.testing.expectEqual(@as(usize, 50), c.len);
    // The rest; the chain empty, its last block kept until the writer's
    // next run, which starts afresh in the slot's own block.
    try std.testing.expectEqual(@as(usize, 50), c.take(&pool, out));
    try std.testing.expectEqual(@as(usize, 2), pool.extrasUsed());
    run = c.freeRun(&pool, 1, false);
    try std.testing.expect(run.ptr == &own[1]);
    try std.testing.expectEqual(@as(usize, 1), pool.extrasUsed());
    try std.testing.expectEqual(@as(usize, 0), c.extras);
    // The other's first block, its own, taken: its extra stays its last.
    try std.testing.expectEqual(@as(usize, block_len), d.take(&pool, out[0..block_len]));
    try std.testing.expectEqual(@as(usize, 1), d.n);
    try std.testing.expectEqual(@as(usize, 1), d.extras);
    d.release(&pool);
    c.release(&pool);
    try std.testing.expectEqual(@as(usize, 0), pool.extrasUsed());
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
