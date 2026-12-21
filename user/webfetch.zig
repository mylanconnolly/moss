//! A page host's requests that do not block the page (DESIGN.md
//! "Requests that do not block the page"). The page still holds one
//! channel and only calls; the host still only serves. What changed is
//! that a page's request no longer has to be answered whole inside the
//! call that asked for it: `fetch_start` puts it in this table and
//! answers with an id at once, the host's fetch workers take it to the
//! network side by side with the page's other requests and the other
//! pages', and the page hears of what came — the head, bytes, the end —
//! in answer to its `poll` or `next` (`fetches`, a mask of ids), and
//! takes it with `fetch_take`.
//!
//! Who owns what. The table, the workers and their stacks are one block
//! of the host program's memory, mapped the first time a page starts a
//! request (`ensure`): nothing of it is a page's. A request's bytes wait
//! in a chain of 64 KB blocks (`netqueue.Chain`: its own, then extra ones
//! from a pool mapped a slab at a time) until the page takes them, read
//! at the wire's speed whatever the page is doing; at the page's bound
//! (`netqueue.per_page_extra`) the request pauses — its socket is not read
//! again until there is room — and its worker goes on to another request.
//! A page holds at most `netqueue.per_page_slots` requests here. The order
//! and the bounds are `netqueue`'s (host-tested).
//!
//! Threads and locks. The serving thread (`Host.step`) starts, takes and
//! drops requests holding the host's lock, then this table's (`lock`);
//! a worker holds neither while it waits on the network, and takes the
//! host's and then the table's to tell a page there is news. Every
//! worker has a `Net` of its own over the host's one network view: its
//! own bell, its own copy of what it receives, and the view's buffer
//! under one lock (`Net.buf_lock`) that the host's own `Net` takes too.
//! A connection that moves between workers (a paused body, a parked
//! connection reused) is bound to the bell of the worker that has it
//! now (`rebind`).
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const usys = @import("usys.zig");
const netcmds = @import("netcmds.zig");
const tlscmds = @import("tlscmds.zig");
const webhost = @import("webhost.zig");
const http = mosslib.http;
const nq = mosslib.web.netqueue;
const wire = shared.web;
const Host = webhost.Host;
const Net = netcmds.Net;

/// A worker's stack: a TLS handshake runs on it (over 120 KB deep).
const stack_bytes = 256 << 10;
/// Connections a request left open for the next one to the same place:
/// two, and none kept past `pool_idle_ms` unused — the network service's
/// sixteen sockets are the whole system's (`netqueue`).
const pool_len = 2;
/// How long a request waits for a socket the network service had none
/// of before it fails (`run`).
const no_socket_wait_ms: u64 = 30_000;
const pool_idle_ms: u64 = 3_000;
/// The timer bit on a worker's notification: look at the pool.
const pool_bit: u64 = 2;
const body_max = 8192;
const origin_max = 512;
const ct_max = 256;
/// The most a worker reads at once (one receive's worth, decoded).
const read_max = 32 << 10;
/// TLS sessions the program may hold: every connection the table may,
/// the pool, and the host's own (a page's navigation, its parked one).
const tls_sessions = 4 + nq.max_conns + pool_len + webhost.max_pages;

pub const Slot = struct {
    gen: u8 = 0,
    /// The URL asked for, then (with the head) the final one.
    url: [webhost.url_max]u8 = undefined,
    url_len: usize = 0,
    body: [body_max]u8 = undefined,
    body_len: usize = 0,
    origin: [origin_max]u8 = undefined,
    origin_len: usize = 0,
    /// A script's own headers ("name: value" lines), as the page sent them.
    headers: [4096]u8 = undefined,
    headers_len: usize = 0,
    post: bool = false,
    image: bool = false,
    /// Nobody will take the answer: read to its end, kept nowhere.
    detached: bool = false,
    client: webhost.Client = .{},
    status: u16 = 0,
    ct: [ct_max]u8 = undefined,
    ct_len: usize = 0,
    /// The answer's headers a script may read, as the host decided them
    /// (`netqueue.exposedHeaders`): "name: value" lines.
    hdrs: [nq.exposed_max]u8 = undefined,
    hdrs_len: usize = 0,
    /// A cross-origin answer to a no-cors request: the page hears only
    /// that it came (`wire.taken_opaque`).
    @"opaque": bool = false,
    redirected: bool = false,
    head: bool = false,
    head_sent: bool = false,
    end: wire.Taken.End = .more,
    code: wire.RefuseCode = .protocol,
    /// The bytes read and not taken yet (`netqueue.Chain`).
    chain: nq.Chain = .{},
    /// The page let it go while a worker had it: the worker frees it.
    cancelled: bool = false,
    t_start: u64 = 0,
    queued_ms: u64 = 0,
    /// When it last paused at the page's bound (0: reading), and the time
    /// it has spent paused in all; when its last byte was in.
    paused_at: u64 = 0,
    paused_ms: u64 = 0,
    t_done: u64 = 0,
};

const Kept = struct {
    conn: ?webhost.Conn = null,
    key: [webhost.conn_key_max]u8 = undefined,
    key_len: usize = 0,
    ms: u64 = 0,
};

const Parked = struct { token: u64, slot: u8 };

const Worker = struct {
    fx: *Fetches,
    idx: u8,
    net: Net,
    notif: u64,
    idle: bool,
    stash: [shared.net_max_recv]u8,
    url_buf: [webhost.url_max]u8,
    plain_buf: [webhost.url_max]u8,
    up_buf: [webhost.url_max]u8,
    scratch: [webhost.work_scratch]u8,
    stack: [stack_bytes]u8 align(16),
};

/// A preflight's answer kept (Fetch §4.8's CORS-preflight cache): by a
/// hash of the page's origin, the URL, the credentials mode, the method
/// and the header names, until `until` ms.
const PreflightKept = struct { key: u64 = 0, until: u64 = 0 };
const preflight_kept = 16;

fn preflightKey(origin: []const u8, url: []const u8, creds: u64, post: bool, names: []const u8) u64 {
    var hh = std.hash.Wyhash.init(0x5f);
    hh.update(origin);
    hh.update("\x00");
    hh.update(url);
    hh.update("\x00");
    hh.update(names);
    hh.update(&.{ @intCast(creds & 0xff), @intFromBool(post) });
    return hh.final();
}

/// Holding the table's lock.
fn preflightCached(fx: *Fetches, key: u64) bool {
    const now = usys.nowMs();
    for (&fx.preflights) |*e| if (e.key == key and e.until > now) return true;
    return false;
}

/// Holding the table's lock: the oldest entry makes room.
fn preflightKeep(fx: *Fetches, key: u64, max_age_s: u32) void {
    if (max_age_s == 0) return;
    var at: usize = 0;
    for (fx.preflights, 0..) |e, k| {
        if (e.key == key) {
            at = k;
            break;
        }
        if (e.until < fx.preflights[at].until) at = k;
    }
    fx.preflights[at] = .{ .key = key, .until = usys.nowMs() + @as(u64, max_age_s) * 1000 };
}

pub const Fetches = struct {
    host: *Host,
    preflights: [preflight_kept]PreflightKept,
    lock: webhost.Lock,
    entries: [nq.max_slots]nq.Entry,
    slots: [nq.max_slots]Slot,
    /// Each slot's own block, and the extra blocks' slabs.
    rings: [nq.max_slots][nq.ring]u8,
    blocks: nq.Pool,
    /// A slab could not be mapped: the pool is what it is.
    blocks_capped: bool,
    workers: [nq.workers]Worker,
    last_page: u8,
    seq: u32,
    pool: [pool_len]Kept,
    /// A page parked in `fetch_take` with `wait`, on that request.
    parked: [webhost.max_pages]?Parked,
    /// The host's one network view's buffer lock, and the copy the
    /// host's own `Net` receives into (`Net.stash`).
    net_lock: std.atomic.Value(bool),
    main_stash: [shared.net_max_recv]u8,
    stop: bool,
    alive: std.atomic.Value(u32),
    started: u64,
};

/// A table whose host went (`stop`) and whose workers have all ended:
/// the next host takes it, rather than map another.
var spare: ?*Fetches = null;
var said_none = false;

/// The table, made the first time a page starts a request; null (said
/// once) when memory or a thread refused — the page then opens and
/// reads as before, which it is told (`none`). Holding the host's lock.
pub fn ensure(h: *Host) ?*Fetches {
    if (h.fx) |fx| return fx;
    const fresh = spare == null;
    const fx: *Fetches = spare orelse blk: {
        const block = usys.lifeBlock(@sizeOf(Fetches)) orelse {
            if (!said_none) webhost.warnf(h.log, "webhost: no memory for {d} KB of request table; pages wait for their requests", .{@sizeOf(Fetches) / 1024});
            said_none = true;
            return null;
        };
        break :blk @ptrCast(@alignCast(block.ptr));
    };
    spare = null;
    if (!tlscmds.reserve(tls_sessions)) webhost.warnf(h.log, "webhost: room for {d} TLS sessions was refused; https requests beyond four wait", .{tls_sessions});
    fx.host = h;
    fx.lock = .{};
    fx.entries = @splat(.{});
    fx.preflights = @splat(.{});
    if (fresh) {
        fx.blocks = .{ .own = &fx.rings };
        fx.blocks_capped = false;
    } else fx.blocks.used = .initEmpty();
    for (&fx.slots) |*s| {
        s.gen = 0;
        s.chain = .{};
        s.client = .{};
    }
    fx.last_page = 0;
    fx.seq = 0;
    fx.pool = @splat(.{});
    fx.parked = @splat(null);
    fx.net_lock = .init(false);
    fx.stop = false;
    fx.alive = .init(0);
    fx.started = usys.nowMs();
    // The host's own view is shared from now on: its buffer under the
    // lock, its receives copied out. Under the broker's lock, so no open
    // or read of the host's is half way through one.
    h.broker_lock.acquire();
    _ = h.net.attach();
    h.net.buf_lock = &fx.net_lock;
    h.net.stash = &fx.main_stash;
    h.broker_lock.release();
    var up: usize = 0;
    for (&fx.workers, 0..) |*w, i| {
        const b = usys.notifyCreate();
        if (b.err != .ok) break;
        w.fx = fx;
        w.idx = @intCast(i);
        w.idle = true;
        w.notif = b.data[0];
        // Bells for its sockets of its own; the view's buffer shared.
        const nb = usys.notifyCreate();
        if (nb.err != .ok) break;
        w.net = .{ .chan = h.net.chan, .buf = h.net.buf, .attached = true, .bell = nb.data[0], .buf_lock = &fx.net_lock, .stash = &w.stash };
        if (usys.threadCreate(workerMain, @intFromPtr(w), &w.stack) != .ok) break;
        up += 1;
    }
    if (up < fx.workers.len) {
        webhost.warnf(h.log, "webhost: {d} of {d} fetch workers started", .{ up, fx.workers.len });
        if (up == 0) {
            spare = fx;
            return null;
        }
    }
    h.fx = fx;
    webhost.logf(h.log, "webhost: requests that do not wait: {d} workers, {d} requests of {d} KB each, {d} KB in all", .{ up, nq.max_slots, nq.ring / 1024, @sizeOf(Fetches) / 1024 });
    return fx;
}

/// The host is going: the workers end (each at its next look at the
/// table, a request on the wire first finishing its wait), and the table
/// is kept for the next host once they have.
pub fn stop(h: *Host) void {
    const fx = h.fx orelse return;
    fx.lock.acquire();
    fx.stop = true;
    fx.lock.release();
    for (&fx.workers) |*w| _ = usys.notifySignal(w.notif, 1);
    var waited: usize = 0;
    while (fx.alive.load(.acquire) > 0 and waited < 300) : (waited += 1) usys.sleepMs(10);
    h.fx = null;
    if (fx.alive.load(.acquire) == 0) {
        // What the requests and the pool held open, closed here.
        for (&fx.entries, 0..) |*e, i| {
            if (e.state != .free) closeHere(h, &fx.slots[i]);
            e.* = .{};
        }
        h.broker_lock.acquire();
        for (&fx.pool) |*k| if (k.conn) |c| {
            closeOn(c, h.net);
            k.conn = null;
        };
        h.broker_lock.release();
        for (&fx.workers) |*w| {
            _ = usys.capDrop(w.notif);
            _ = usys.capDrop(w.net.bell);
        }
        spare = fx;
    } else webhost.warnf(h.log, "webhost: {d} fetch workers still on the network as the host went", .{fx.alive.load(.acquire)});
}

fn workerMain(arg: u64) callconv(.c) void {
    const w: *Worker = @ptrFromInt(arg);
    const fx = w.fx;
    _ = fx.alive.fetchAdd(1, .acq_rel);
    defer _ = fx.alive.fetchSub(1, .acq_rel);
    while (true) {
        fx.lock.acquire();
        if (fx.stop) {
            fx.lock.release();
            return;
        }
        const pick = nq.pick(&fx.entries, &fx.last_page, webhost.max_pages);
        var pooled = false;
        if (pick) |i| {
            const e = &fx.entries[i];
            if (e.state == .queued) fx.slots[i].queued_ms = usys.nowMs() -| fx.slots[i].t_start;
            e.state = .running;
            w.idle = false;
        } else {
            w.idle = true;
            // The first worker keeps the pool short-lived while all are idle.
            if (w.idx == 0) pooled = sweepPool(fx, &w.net) > 0;
        }
        fx.lock.release();
        if (pick) |i| run(w, i) else {
            if (w.idx == 0) _ = usys.timerArm(w.notif, if (pooled) usys.msToTicks(pool_idle_ms) else 0, pool_bit);
            _ = usys.notifyWait(w.notif);
        }
    }
}

/// Wake an idle worker: a request may start, or read on. Holding the
/// table's lock.
fn wakeOne(fx: *Fetches) void {
    for (&fx.workers) |*w| if (w.idle) {
        w.idle = false;
        _ = usys.notifySignal(w.notif, 1);
        return;
    };
}

/// A connection this worker carries on: its socket rings this worker's
/// bell (`Net.watch`), a TLS session sends and receives through its `Net`.
fn bind(conn: webhost.Conn, net: *Net) void {
    switch (conn) {
        .plain => |s| net.watch(s),
        .tls => |t| tlscmds.rebind(t, net),
    }
}

fn closeOn(conn: webhost.Conn, net: *Net) void {
    bind(conn, net);
    conn.close(net);
}

fn run(w: *Worker, i: usize) void {
    const fx = w.fx;
    const h = fx.host;
    const s = &fx.slots[i];
    const pg = fx.entries[i].page;
    var tag_buf: [32]u8 = undefined;
    const tag = std.fmt.bufPrint(&tag_buf, "page {d} request {d}", .{ pg, i }) catch "a request";
    if (s.client.open == null and !s.head and s.end == .more) {
        takeKept(w, s);
        s.client.image = s.image;
        var work: webhost.Work = .{ .net = &w.net, .url_buf = &w.url_buf, .scratch = &w.scratch, .plain_buf = &w.plain_buf, .up_buf = &w.up_buf };
        // What of the script's headers a page may set (Fetch §2.2.2's
        // forbidden names go whatever the origin).
        var page_hdrs: [16]nq.Header = undefined;
        var extra: [16]http.Header = undefined;
        // Cross-origin by the host's record of the page, not the page's.
        var ob: [1024]u8 = undefined;
        const jar = s.client.jar;
        const cross = if (jar) |*j| j.cors and !std.mem.eql(u8, Host.originOf(s.url[0..s.url_len], &ob) orelse "null", if (j.origin_len == 0) "null" else j.originText()) else s.origin_len > 0;
        const no_cors = if (jar) |*j| j.no_cors else false;
        var nh = nq.pageHeaders(s.headers[0..s.headers_len], false, &page_hdrs);
        var out: Host.OpenOut = .{ .refused = .protocol };
        var refused_early = false;
        if (cross and no_cors) {
            // No CORS, so no headers but the safelisted (Fetch §5.4's
            // Request constructor: "no-cors" keeps only those).
            nh = nq.pageHeaders(s.headers[0..s.headers_len], true, &page_hdrs);
        } else if (cross and jar != null) {
            // A cross-origin request with a header that is not
            // safelisted asks the server first (Fetch §4.8): an OPTIONS
            // with no cookies, its answer kept `Access-Control-Max-Age`
            // seconds for the same page origin, URL, credentials and
            // header names.
            var nb: [512]u8 = undefined;
            const names = nq.preflightNames(page_hdrs[0..nh], &nb);
            if (names.len > 0) {
                const j = &jar.?;
                const key = preflightKey(j.originText(), s.url[0..s.url_len], j.creds, s.post, names);
                fx.lock.acquire();
                const cached = preflightCached(fx, key);
                fx.lock.release();
                if (!cached) {
                    s.client.preflight = names;
                    const pre = h.openWith(&work, &s.client, s.url[0..s.url_len], s.post, "", s.origin[0..s.origin_len], &.{}, tag);
                    s.client.jar = jar;
                    switch (pre) {
                        .refused => |code| {
                            out = .{ .refused = code };
                            refused_early = true;
                        },
                        .opened => {
                            fx.lock.acquire();
                            preflightKeep(fx, key, s.client.preflight_max_age);
                            fx.lock.release();
                        },
                    }
                }
            }
        }
        for (page_hdrs[0..nh], extra[0..nh]) |ph, *x| x.* = .{ .name = ph.name, .value = ph.value };
        if (!refused_early) out = h.openWith(&work, &s.client, s.url[0..s.url_len], s.post, s.body[0..s.body_len], s.origin[0..s.origin_len], extra[0..nh], tag);
        // The network service out of sockets (they are the system's):
        // the pool's idle ones go, and the open is tried once more.
        if (!refused_early and out == .refused and out.refused == .connect) {
            fx.lock.acquire();
            const freed = drainPool(fx, &w.net);
            fx.lock.release();
            s.client.jar = jar;
            if (freed > 0) out = h.openWith(&work, &s.client, s.url[0..s.url_len], s.post, s.body[0..s.body_len], s.origin[0..s.origin_len], extra[0..nh], tag);
        }
        // Still no socket (every one open, or this program's share): the
        // request waits its turn, trying again as sockets close, rather
        // than failing the page's fetch (five tabs fetching at once on
        // the drill's machine left some blank, 2026-12-20). Bounded: a
        // machine that never frees one fails the request after it.
        var waited: u64 = 0;
        var step: u64 = 50;
        while (!refused_early and out == .refused and out.refused == .connect and s.client.no_socket and waited < no_socket_wait_ms) {
            if (waited == 0) webhost.logf(h.log, "webfetch: {s}: no socket free; it waits for one", .{tag});
            usys.sleepMs(step);
            waited += step;
            step = @min(step * 2, 1000);
            fx.lock.acquire();
            const gone = s.cancelled or fx.stop;
            if (!gone) _ = drainPool(fx, &w.net);
            fx.lock.release();
            if (gone) break;
            s.client.jar = jar;
            s.client.image = s.image;
            out = h.openWith(&work, &s.client, s.url[0..s.url_len], s.post, s.body[0..s.body_len], s.origin[0..s.origin_len], extra[0..nh], tag);
        }
        if (waited > 0) webhost.logf(h.log, "webfetch: {s}: waited {d} ms for a socket: {s}", .{ tag, waited, if (out == .opened) "opened" else "still refused" });
        fx.lock.acquire();
        if (s.cancelled or fx.stop) {
            dropConnsOn(s, &w.net);
            freeLocked(fx, i);
            fx.lock.release();
            return;
        }
        switch (out) {
            .refused => |code| {
                s.end = .failed;
                s.code = code;
                fx.entries[i].state = .done;
                // A pooled connection the open never came to use.
                dropConnsOn(s, &w.net);
            },
            .opened => |op| {
                s.redirected = !std.mem.eql(u8, op.url, s.url[0..s.url_len]);
                s.url_len = @min(op.url.len, s.url.len);
                @memcpy(s.url[0..s.url_len], op.url[0..s.url_len]);
                s.ct_len = @min(op.ct.len, s.ct.len);
                @memcpy(s.ct[0..s.ct_len], op.ct[0..s.ct_len]);
                s.status = @intCast(@min(op.status, 999));
                s.@"opaque" = op.@"opaque";
                // What of the head the page's script may read: the host's
                // decision, by its own record of the document's origin.
                var hs: [64]nq.Header = undefined;
                const nh2 = @min(op.headers.len, hs.len);
                for (op.headers[0..nh2], hs[0..nh2]) |x, *y| y.* = .{ .name = x.name, .value = x.value };
                s.hdrs_len = nq.exposedHeaders(hs[0..nh2], op.cross, op.creds, &s.hdrs);
                s.head = true;
                if (op.@"opaque") {
                    // Opaque to the page: nothing of the answer is kept or
                    // read past its head (the request has been made).
                    s.hdrs_len = 0;
                    s.ct_len = 0;
                    dropConnsOn(s, &w.net);
                    s.end = .done;
                    fx.entries[i].state = .done;
                }
            },
        }
        if (s.detached and s.end != .more) freeLocked(fx, i);
        fx.lock.release();
        notifyPage(fx, pg);
        if (s.end != .more) return;
    } else if (s.client.open) |res| bind(res.conn, &w.net);
    while (true) {
        fx.lock.acquire();
        if (s.cancelled or fx.stop) {
            dropConnsOn(s, &w.net);
            freeLocked(fx, i);
            fx.lock.release();
            return;
        }
        // Its bytes go nowhere now: the blocks it held go back.
        if (s.detached and s.chain.n > 0) s.chain.release(&fx.blocks);
        if (s.paused_at != 0) {
            s.paused_ms += usys.nowMs() -| s.paused_at;
            s.paused_at = 0;
        }
        var into: []u8 = if (s.detached) w.scratch[0..read_max] else roomFor(fx, i);
        if (into.len > read_max) into = into[0..read_max];
        if (into.len == 0) {
            fx.entries[i].state = .paused;
            s.paused_at = usys.nowMs();
            fx.lock.release();
            return;
        }
        fx.lock.release();
        const r = h.readBody(&w.net, &s.client, into, tag, .some);
        fx.lock.acquire();
        if (!s.detached) s.chain.wrote(r.len);
        switch (r.end) {
            .more => {},
            .done => s.end = .done,
            .failed => {
                s.end = .failed;
                s.code = if (s.client.over) .too_large else .protocol;
            },
        }
        const over = s.end != .more;
        if (over) {
            fx.entries[i].state = .done;
            s.t_done = usys.nowMs();
            // A body that waited on the page's bound says so: the line
            // that tells a busy page from a slow network.
            if (s.paused_ms >= 1000) webhost.logf(h.log, "webhost: {s}: paused {d} ms in all at the page's bound ({d} KB it had not taken)", .{ tag, s.paused_ms, pageHeld(fx, pg) / 1024 });
            putKept(w, s);
            if (s.detached or s.cancelled or fx.stop) {
                dropConnsOn(s, &w.net);
                freeLocked(fx, i);
            }
        }
        fx.lock.release();
        if (r.len > 0 or over) notifyPage(fx, pg);
        if (over) return;
    }
}

/// A connection the pool kept to where this request goes, for its open
/// (`openWith` tries `client.kept` first and falls back to a fresh one).
fn takeKept(w: *Worker, s: *Slot) void {
    const target = http.parseUrl(s.url[0..s.url_len]) orelse return;
    var key_buf: [webhost.conn_key_max]u8 = undefined;
    const key = Host.connKey(&key_buf, target);
    const fx = w.fx;
    fx.lock.acquire();
    defer fx.lock.release();
    const now = usys.nowMs();
    for (&fx.pool) |*k| {
        const conn = k.conn orelse continue;
        if (now -| k.ms >= pool_idle_ms or !std.mem.eql(u8, k.key[0..k.key_len], key)) continue;
        k.conn = null;
        bind(conn, &w.net);
        s.client.kept = conn;
        @memcpy(s.client.kept_key[0..key.len], key);
        s.client.kept_key_len = key.len;
        s.client.kept_ms = k.ms;
        return;
    }
}

/// The connection a finished request left open goes to the pool, the
/// oldest there closed to make room. Holding the table's lock.
fn putKept(w: *Worker, s: *Slot) void {
    const conn = s.client.kept orelse return;
    s.client.kept = null;
    const fx = w.fx;
    var at: usize = 0;
    for (&fx.pool, 0..) |*k, j| {
        if (k.conn == null) {
            at = j;
            break;
        }
        if (k.ms < fx.pool[at].ms) at = j;
    }
    const k = &fx.pool[at];
    if (k.conn) |old| closeOn(old, &w.net);
    k.conn = conn;
    k.key_len = s.client.kept_key_len;
    @memcpy(k.key[0..k.key_len], s.client.kept_key[0..k.key_len]);
    k.ms = usys.nowMs();
    s.client.kept_key_len = 0;
}

/// The pool's connections unused past `pool_idle_ms` closed; how many
/// remain. Holding the table's lock.
fn sweepPool(fx: *Fetches, net: *Net) usize {
    const now = usys.nowMs();
    var left: usize = 0;
    for (&fx.pool) |*k| {
        const c = k.conn orelse continue;
        if (now -| k.ms >= pool_idle_ms) {
            closeOn(c, net);
            k.conn = null;
        } else left += 1;
    }
    return left;
}

/// Every pooled connection closed; how many there were. Holding the
/// table's lock.
fn drainPool(fx: *Fetches, net: *Net) usize {
    var n: usize = 0;
    for (&fx.pool) |*k| if (k.conn) |c| {
        closeOn(c, net);
        k.conn = null;
        n += 1;
    };
    return n;
}

fn dropConnsOn(s: *Slot, net: *Net) void {
    if (s.client.open) |res| closeOn(res.conn, net);
    s.client.open = null;
    if (s.client.kept) |k| closeOn(k, net);
    s.client.kept = null;
}

/// A slot back to the table. Holding the table's lock; its connections
/// are closed already.
fn freeLocked(fx: *Fetches, i: usize) void {
    const s = &fx.slots[i];
    const pg = fx.entries[i].page;
    fx.entries[i] = .{};
    s.cancelled = false;
    s.detached = false;
    s.chain.release(&fx.blocks);
    s.paused_at = 0;
    s.paused_ms = 0;
    resumeRoom(fx, pg);
    for (&fx.parked) |*pk| if (pk.*) |x| {
        if (x.slot == i) pk.* = null;
    };
}

/// The extra blocks page `pg`'s requests hold. Holding the table's lock.
fn pageExtras(fx: *const Fetches, pg: u8) usize {
    var n: usize = 0;
    for (fx.entries, 0..) |e, i| {
        if (e.state != .free and e.page == pg) n += fx.slots[i].chain.extras;
    }
    return n;
}

/// The bytes page `pg`'s requests hold that it has not taken.
fn pageHeld(fx: *const Fetches, pg: u8) usize {
    var n: usize = 0;
    for (fx.entries, 0..) |e, i| {
        if (e.state != .free and e.page == pg) n += fx.slots[i].chain.len;
    }
    return n;
}

/// Where request `i`'s next bytes go: its chain's room, or a block more
/// within the page's bound — a slab of the pool mapped when those mapped
/// are all held — or nothing (it pauses). Holding the table's lock, from
/// the worker that has the request.
fn roomFor(fx: *Fetches, i: usize) []u8 {
    const s = &fx.slots[i];
    const extra_ok = pageExtras(fx, fx.entries[i].page) < nq.per_page_extra;
    const room = s.chain.freeRun(&fx.blocks, @intCast(i), extra_ok);
    if (room.len > 0 or !extra_ok or !fx.blocks.full() or !fx.blocks.mayMap() or fx.blocks_capped) return room;
    // A slab more: a megabyte of the host's, kept for its life (and the
    // next host's: `spare`).
    const block = usys.lifeBlock(nq.slab_blocks * nq.block_len) orelse {
        fx.blocks_capped = true;
        webhost.warnf(fx.host.log, "webhost: no memory for another {d} KB of request blocks; bodies wait at {d} KB", .{ nq.slab_blocks * nq.block_len / 1024, fx.blocks.n_slabs * nq.slab_blocks * nq.block_len / 1024 });
        return room;
    };
    fx.blocks.addSlab(@ptrCast(@alignCast(block.ptr)));
    return s.chain.freeRun(&fx.blocks, @intCast(i), extra_ok);
}

/// Page `pg`'s paused requests that could read on now (it took some, or
/// another of its requests gave blocks back) are woken. Holding the
/// table's lock.
fn resumeRoom(fx: *Fetches, pg: u8) void {
    const extra_ok = pageExtras(fx, pg) < nq.per_page_extra;
    for (&fx.entries, 0..) |*e, i| {
        if (e.state != .paused or e.page != pg) continue;
        if (!fx.slots[i].chain.mayGrow(&fx.blocks, @intCast(i), extra_ok)) continue;
        e.state = .resumable;
        wakeOne(fx);
    }
}

fn hasNews(fx: *const Fetches, i: usize) bool {
    const s = &fx.slots[i];
    if (fx.entries[i].state == .free or s.detached or s.cancelled) return false;
    return (s.head and !s.head_sent) or s.chain.len > 0 or s.end != .more;
}

/// The page's requests with news, by slot. Holding the table's lock.
fn maskOf(fx: *const Fetches, pg: u8) u64 {
    var m: u64 = 0;
    for (fx.entries, 0..) |e, i| {
        if (e.page == pg and hasNews(fx, i)) m |= @as(u64, 1) << @intCast(i);
    }
    return m;
}

/// The news for page `pg` in answer to its `poll` or `next`, when no
/// command waits; null when it has none. Holding the host's lock.
pub fn news(h: *Host, pg: u8) ?u64 {
    const fx = h.fx orelse return null;
    fx.lock.acquire();
    defer fx.lock.release();
    const m = maskOf(fx, pg);
    return if (m == 0) null else m;
}

/// A worker has news for page `pg`: a page parked on that request's
/// take is answered, or one parked on `next` with nothing queued hears
/// of it.
fn notifyPage(fx: *Fetches, pg: u8) void {
    const h = fx.host;
    h.lock.acquire();
    defer h.lock.release();
    fx.lock.acquire();
    defer fx.lock.release();
    if (fx.stop) return;
    const p = &h.pages[pg];
    if (!p.used or p.dead) return;
    if (fx.parked[pg]) |pk| {
        if (hasNews(fx, pk.slot)) {
            fx.parked[pg] = null;
            replyTake(fx, h, pg, pk.slot, p.data().len, pk.token);
        }
        return;
    }
    if (p.qlen > 0) return;
    const token = p.parked orelse return;
    const m = maskOf(fx, pg);
    if (m == 0) return;
    p.parked = null;
    _ = usys.replyTypedTo(wire.HostResp, h.chan, .{ .fetches = .{ .mask = m } }, 0, token);
}

/// `fetch_start`: holding the host's lock; answers the page's call.
pub fn start(h: *Host, pg: u8, off_word: u64, len: u64, flags: u64) void {
    const p = &h.pages[pg];
    const req = wire.Req.of(off_word);
    const off = off_word & 0xffff_ffff;
    // A relay's page is fetched for by its window's broker; an exit's
    // client fetches through a peer; a host that serves its own
    // addresses answers from memory. Each opens and reads as before.
    if (h.relay or p.client.exit != null or webhost.local != null) return h.reply(.none, 0);
    const fx = ensure(h) orelse return h.reply(.none, 0);
    const d = p.data();
    if (off > d.len or len > d.len - off or len == 0 or len > webhost.url_max) return h.reply(.{ .refused = .{ .code = @intFromEnum(wire.RefuseCode.bad_url) } }, 0);
    const body_len: usize = @intCast((flags >> 8) & 0xffffff);
    const origin_len: usize = @intCast((flags >> 32) & 0xffff);
    const headers_len: usize = @intCast(wire.fetchHeadersLen(flags));
    if (body_len > body_max or origin_len > origin_max or off + len + body_len + origin_len + headers_len > d.len) return h.reply(.{ .refused = .{ .code = @intFromEnum(wire.RefuseCode.too_large) } }, 0);
    fx.lock.acquire();
    defer fx.lock.release();
    if (nq.pageSlots(&fx.entries, pg) >= nq.per_page_slots) return h.reply(.{ .refused = .{ .code = @intFromEnum(wire.RefuseCode.busy) } }, 0);
    var i: usize = 0;
    while (i < nq.max_slots and fx.entries[i].state != .free) i += 1;
    if (i == nq.max_slots) return h.reply(.{ .refused = .{ .code = @intFromEnum(wire.RefuseCode.busy) } }, 0);
    const s = &fx.slots[i];
    s.gen +%= 1;
    const url = d[off .. off + len];
    @memcpy(s.url[0..len], url);
    s.url_len = len;
    @memcpy(s.body[0..body_len], d[off + len .. off + len + body_len]);
    s.body_len = body_len;
    @memcpy(s.origin[0..origin_len], d[off + len + body_len .. off + len + body_len + origin_len]);
    s.origin_len = origin_len;
    const hat = off + len + body_len + origin_len;
    @memcpy(s.headers[0..headers_len], d[hat .. hat + headers_len]);
    s.headers_len = headers_len;
    s.post = flags & 1 != 0;
    s.image = flags & wire.open_image != 0;
    s.detached = flags & wire.fetch_detached != 0;
    s.client = .{};
    // Its cookies and CORS by the host's record of the page, now.
    s.client.jar = Host.jarReqFor(p, flags & ~wire.open_look, origin_len > 0, .{ .doc = req.doc, .policy = req.policy, .dest = req.dest });
    s.status = 0;
    s.ct_len = 0;
    s.hdrs_len = 0;
    s.@"opaque" = false;
    s.redirected = false;
    s.head = false;
    s.head_sent = false;
    s.end = .more;
    s.code = .protocol;
    s.chain = .{};
    s.cancelled = false;
    s.t_start = usys.nowMs();
    s.queued_ms = 0;
    s.paused_at = 0;
    s.paused_ms = 0;
    s.t_done = 0;
    fx.seq +%= 1;
    const prio = std.enums.fromInt(nq.Priority, wire.fetchPriority(flags)) orelse .rest;
    fx.entries[i] = .{ .state = .queued, .page = pg, .prio = prio, .seq = fx.seq, .origin = nq.originHash(url) };
    wakeOne(fx);
    h.reply(.{ .started = .{ .id = i | (@as(u64, s.gen) << 8) } }, 0);
}

/// The slot an id names, when it is the page's; null when it is gone.
fn slotOf(fx: *const Fetches, pg: u8, id: u64) ?usize {
    const i: usize = @intCast(id & 0xff);
    if (i >= nq.max_slots) return null;
    if (fx.entries[i].state == .free or fx.entries[i].page != pg or fx.slots[i].gen != @as(u8, @truncate(id >> 8))) return null;
    return i;
}

/// `fetch_take`: holding the host's lock.
pub fn take(h: *Host, pg: u8, id: u64, max: u64, wait: u64) void {
    const fx = h.fx orelse return takeGone(h);
    fx.lock.acquire();
    defer fx.lock.release();
    const i = slotOf(fx, pg, id) orelse return takeGone(h);
    if (!hasNews(fx, i)) {
        if (wait != 0) {
            fx.parked[pg] = .{ .token = h.cur_token, .slot = @intCast(i) };
            // The page waits on it: past the bounds, if it has not begun.
            if (fx.entries[i].state == .queued and !fx.entries[i].urgent) {
                fx.entries[i].urgent = true;
                wakeOne(fx);
            }
            return;
        }
        return h.reply(.{ .taken = .{ .len = 0, .info = (wire.Taken{}).pack(), .status = fx.slots[i].status } }, 0);
    }
    const p = &h.pages[pg];
    replyTake(fx, h, pg, i, @min(max, p.data().len), h.cur_token);
}

fn takeGone(h: *Host) void {
    h.reply(.{ .taken = .{ .len = 0, .info = (wire.Taken{ .end = .failed, .code = @intFromEnum(wire.RefuseCode.protocol) }).pack(), .status = 0 } }, 0);
}

/// What request `i` has for the page, into its data buffer, as the
/// answer to `token`. Holding the host's lock and the table's.
fn replyTake(fx: *Fetches, h: *Host, pg: u8, i: usize, max: u64, token: u64) void {
    const s = &fx.slots[i];
    const d = h.pages[pg].data();
    const limit: usize = @intCast(@min(max, d.len));
    var t: wire.Taken = .{ .queued_ms = @intCast(@min(s.queued_ms, 0xffff)) };
    var at: usize = 0;
    var hdr_len: usize = 0;
    if (s.head and !s.head_sent) {
        const ul = if (s.@"opaque") 0 else @min(s.url_len, @min(limit, 0xffff));
        @memcpy(d[0..ul], s.url[0..ul]);
        const cl = @min(s.ct_len, limit - ul);
        @memcpy(d[ul .. ul + cl], s.ct[0..cl]);
        at = ul + cl;
        // The headers after the type, their length in the status word's
        // high bits (`wire.takenHeadersLen`).
        const hl = @min(s.hdrs_len, limit - at);
        @memcpy(d[at .. at + hl], s.hdrs[0..hl]);
        at += hl;
        hdr_len = hl;
        t.head = true;
        t.url_len = @intCast(ul);
        t.type_len = @intCast(cl);
        t.redirected = s.redirected;
        s.head_sent = true;
    }
    const n = s.chain.take(&fx.blocks, d[at..limit]);
    // How long its end had been in when the page took it (the page's
    // line says so: a busy page, not a slow network).
    var held: u64 = 0;
    if (s.chain.len == 0 and s.end != .more) {
        t.end = s.end;
        t.code = @intCast(@intFromEnum(s.code));
        if (s.t_done != 0) held = @min(usys.nowMs() -| s.t_done, 0xffff);
        freeLocked(fx, i);
    } else resumeRoom(fx, pg);
    const status: u64 = if (s.@"opaque") wire.taken_opaque else @as(u64, s.status) | (@as(u64, hdr_len) << 16);
    _ = usys.replyTypedTo(wire.HostResp, h.chan, .{ .taken = .{ .len = n, .info = t.pack(), .status = status | (held << 48) } }, 0, token);
}

/// `fetch_drop`: holding the host's lock.
pub fn drop(h: *Host, pg: u8, id: u64, keep: u64) void {
    defer h.reply(.ok, 0);
    const fx = h.fx orelse return;
    fx.lock.acquire();
    defer fx.lock.release();
    const i = slotOf(fx, pg, id) orelse return;
    dropLocked(h, fx, i, keep != 0);
}

fn dropLocked(h: *Host, fx: *Fetches, i: usize, keep: bool) void {
    const s = &fx.slots[i];
    switch (fx.entries[i].state) {
        .running => {
            // The worker that has it lets it go (or, kept, carries it
            // on with nowhere for its bytes).
            // It gives the blocks back, not this thread: it may be
            // writing into the last.
            if (keep) s.detached = true else s.cancelled = true;
        },
        .queued, .paused, .resumable => if (keep) {
            s.detached = true;
            s.chain.release(&fx.blocks);
            resumeRoom(fx, fx.entries[i].page);
            if (fx.entries[i].state == .paused) {
                fx.entries[i].state = .resumable;
                wakeOne(fx);
            }
        } else {
            closeHere(h, s);
            freeLocked(fx, i);
        },
        .done => {
            closeHere(h, s);
            freeLocked(fx, i);
        },
        .free => {},
    }
}

/// A request's connections closed by the serving thread, over the host's
/// own view (the broker's lock: no open or read of the host's is using
/// that view's bell meanwhile).
fn closeHere(h: *Host, s: *Slot) void {
    if (s.client.open == null and s.client.kept == null) return;
    h.broker_lock.acquire();
    defer h.broker_lock.release();
    dropConnsOn(s, h.net);
}

/// Page `pg` is gone (dead, destroyed): its requests go with it.
/// Holding the host's lock.
pub fn dropPage(h: *Host, pg: u8) void {
    const fx = h.fx orelse return;
    fx.lock.acquire();
    defer fx.lock.release();
    fx.parked[pg] = null;
    for (fx.entries, 0..) |e, i| {
        if (e.state != .free and e.page == pg) dropLocked(h, fx, i, false);
    }
}

/// Whether page `pg` waits in a take (its silence is the network's, not
/// a hung script's: the watchdog leaves it).
pub fn waiting(h: *Host, pg: u8) bool {
    const fx = h.fx orelse return false;
    return fx.parked[pg] != null;
}
