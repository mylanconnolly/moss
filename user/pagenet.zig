//! The page's side of requests that do not block it (DESIGN.md
//! "Requests that do not block the page"; the host's side is
//! `webfetch.zig`). A request is started (`start`: `fetch_start` on the
//! one channel) and the page goes on; the host says which of its
//! requests have news in answer to the page's `poll` or `next`, and the
//! loop takes them (`pump`). Three kinds:
//!
//! - `whole`: a subresource the page will want whole (a script, a sheet,
//!   a font, a picture), started early — when the parser's document is in
//!   (`webpage.preload`), when a script inserts an element — and found by
//!   its URL when the page asks for it (`findWhole`, `waitWhole`): its
//!   bytes gather in the document heap as they come.
//! - `stream`: a script's own request (`fetch`, XMLHttpRequest): each
//!   arrival goes to the script layer as a task (`deliver`), the head
//!   first — `fetch` resolves then, as Fetch §5.6 says — then the body's
//!   chunks, then the end.
//! - `detached`: nobody takes the answer (`navigator.sendBeacon`).
//!
//! Past the host's bound for a page (`busy`), a request waits here, in
//! priority order, and is started as the host's end. A host that serves
//! none of this (`none`: a relay's page, an exit's client) turns it off
//! for the page's life: every request then opens and reads as before.
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const usys = @import("usys.zig");
const wire = shared.web;
const nq = mosslib.web.netqueue;

pub const Kind = enum(u8) { whole, stream, detached };

pub const max_reqs = 128;
/// The most bytes subresources started early may hold in the document
/// heap before the page asks for them.
pub const held_max = 16 << 20;

/// What the script layer hears of a `stream` request.
pub const Delivery = union(enum) {
    /// `headers`: what of the answer's head the host lets the script
    /// read ("name: value" lines, CRLF after each).
    /// `opaque`: a cross-origin answer to a no-cors request (the host
    /// sends nothing of it: `wire.taken_opaque`).
    head: struct { status: u16, url: []const u8, ct: []const u8, redirected: bool, headers: []const u8 = "", @"opaque": bool = false },
    chunk: []const u8,
    /// The end: null when the body is all in, else why it failed.
    end: ?[]const u8,
};

pub const Callbacks = struct {
    call: *const fn (req: wire.PageReq) wire.HostResp,
    data: *const fn () []u8,
    alloc: *const fn () std.mem.Allocator,
    deliver: *const fn (js: u32, d: Delivery) void,
    log: *const fn (text: []const u8) void,
};

pub const Req = struct {
    used: bool = false,
    gen: u16 = 0,
    /// The host's id once it has the request; null while it waits here.
    host_id: ?u64 = null,
    kind: Kind = .whole,
    prio: nq.Priority = .rest,
    image: bool = false,
    /// A script's request's credentials mode (`wire.creds_*`).
    creds: u2 = 0,
    post: bool = false,
    url: []u8 = &.{},
    body: []u8 = &.{},
    origin: []u8 = &.{},
    /// A script's own request headers, "name: value" lines.
    headers: []u8 = &.{},
    /// A `whole` request's cap: past it the request is dropped.
    max: usize = 0,
    /// The script layer's request, for a `stream`.
    js: u32 = 0,
    /// A script's `keepalive` request: it outlives the document.
    keepalive: bool = false,
    /// A script's `mode: "no-cors"` request.
    no_cors: bool = false,
    /// Its answer came opaque.
    @"opaque": bool = false,
    /// Let go by the page while the host had it (`keep`): what comes is
    /// thrown away here.
    head: bool = false,
    status: u16 = 0,
    final_url: []u8 = &.{},
    ct: []u8 = &.{},
    hdrs: []u8 = &.{},
    redirected: bool = false,
    acc: std.ArrayList(u8) = .empty,
    end: wire.Taken.End = .more,
    code: u8 = 0,
    /// Taken by the page that started it (`waitWhole`'s caller).
    taken: bool = false,
    t_start: u64 = 0,
    /// Which of the page's documents it is for, and what for
    /// (`wire.Req`: the `off` word's high half).
    req: wire.Req = .{},
    /// When the host took it (it waited here before, past the bound).
    t_hosted: u64 = 0,
    t_end: u64 = 0,
    queued_ms: u64 = 0,
    /// How long its end had been in at the host when the page took it:
    /// a busy page, not a slow network.
    held_ms: u64 = 0,
    bytes: u64 = 0,
    /// How a script read the body (`note`), for its line.
    read_how: ?[]const u8 = null,
    how_buf: [32]u8 = undefined,
    said: bool = false,
};

pub const Net = struct {
    cb: Callbacks,
    /// The table, the caller's (`init`): a static of the page's own, out of
    /// the image (its 128 records are 30 KB that need no bytes in it).
    reqs: *[max_reqs]Req = undefined,
    /// The host serves none of this: every request opens and reads.
    off: bool = false,
    /// What the next `start` is for (the page sets it from the engine:
    /// the document a script runs in, a subresource's kind).
    next_req: wire.Req = .{},
    /// The next `start` is a script's no-cors request.
    next_no_cors: bool = false,
    /// Requests that ended: a count the loop compares (`ended_seen`).
    completions: u64 = 0,
    /// A local end (refused at start) waits to be delivered.
    local_news: bool = false,
    /// The fetch log's budget: lines said in the current ten seconds,
    /// when those began, and how many were left out.
    said_n: u32 = 0,
    said_since: u64 = 0,
    said_cut: u32 = 0,
    /// Taking bodies from the host (the takes that did not wait, and the
    /// copies), in microseconds: the page's account of its commands.
    take_us: u64 = 0,
    /// The deliveries inside the take at hand (the scripts' time, not
    /// the take's).
    deliver_us: u64 = 0,

    pub fn init(n: *Net, reqs: *[max_reqs]Req) void {
        n.reqs = reqs;
        for (reqs) |*r| r.* = .{};
    }

    pub fn handle(n: *const Net, i: usize) u32 {
        return @as(u32, @intCast(i)) | (@as(u32, n.reqs[i].gen) << 8);
    }

    pub fn get(n: *Net, h: u32) ?*Req {
        const i = h & 0xff;
        if (i >= max_reqs) return null;
        const r = &n.reqs[i];
        if (!r.used or r.gen != @as(u16, @truncate(h >> 8))) return null;
        return r;
    }

    /// Start a request; its handle, or null when it must be made the old
    /// way (no async here, the table full).
    pub fn start(n: *Net, url: []const u8, post: bool, body: []const u8, origin: []const u8, headers: []const u8, kind: Kind, prio: nq.Priority, max: usize, image: bool, creds: u2) ?u32 {
        if (n.off) return null;
        if (url.len == 0 or url.len > 8 << 10 or body.len > 8192 or origin.len > 512) return null;
        // Headers past the wire's room for them go: the request does not.
        const hdrs = if (headers.len > 4095) headers[0..0] else headers;
        // What early starts may hold in the document heap before anyone
        // asks for them: past it, a subresource waits to be asked for.
        if (kind == .whole and n.heldWhole() > held_max) return null;
        var i: usize = 0;
        while (i < max_reqs and n.reqs[i].used) i += 1;
        if (i == max_reqs) i = n.oldestSaid() orelse return null;
        const a = n.cb.alloc();
        const r = &n.reqs[i];
        const gen = r.gen +% 1;
        r.* = .{ .used = true, .gen = gen, .kind = kind, .prio = prio, .image = image, .creds = creds, .post = post, .max = max, .t_start = usys.nowMs(), .req = n.next_req, .no_cors = n.next_no_cors };
        n.next_no_cors = false;
        r.url = a.dupe(u8, url) catch return n.freeing(i);
        r.body = a.dupe(u8, body) catch return n.freeing(i);
        r.origin = a.dupe(u8, origin) catch return n.freeing(i);
        r.headers = a.dupe(u8, hdrs) catch return n.freeing(i);
        r.js = n.handle(i);
        n.hostStart(i);
        if (n.off) {
            n.free(i);
            return null;
        }
        return n.handle(i);
    }

    /// A script's request whose line is said, the longest over: its record
    /// makes room for a new one.
    fn oldestSaid(n: *Net) ?usize {
        var best: ?usize = null;
        for (n.reqs, 0..) |*r, i| {
            if (!r.used or r.kind != .stream or !r.said or r.end == .more) continue;
            if (best == null or r.t_end < n.reqs[best.?].t_end) best = i;
        }
        if (best) |i| n.free(i);
        return best;
    }

    /// Bytes of early starts gathered and not asked for yet.
    fn heldWhole(n: *const Net) usize {
        var sum: usize = 0;
        for (n.reqs) |*r| if (r.used and r.kind == .whole and !r.taken) {
            sum += r.acc.items.len;
        };
        return sum;
    }

    fn freeing(n: *Net, i: usize) ?u32 {
        n.free(i);
        return null;
    }

    /// Ask the host to take request `i`; it may say busy (it waits here),
    /// none (the page goes the old way from now on), or refuse it (its end
    /// is a failure, delivered from the loop).
    fn hostStart(n: *Net, i: usize) void {
        const r = &n.reqs[i];
        const d = n.cb.data();
        if (r.url.len + r.body.len + r.origin.len + r.headers.len > d.len) {
            n.endLocal(r, .bad_url);
            return;
        }
        var at: usize = 0;
        for ([_][]const u8{ r.url, r.body, r.origin, r.headers }) |part| {
            @memcpy(d[at .. at + part.len], part);
            at += part.len;
        }
        // A script's request (not a subresource started early): the host
        // decides its same-origin or CORS, and its cookies by `creds`.
        const script_req: u64 = if (r.kind == .whole) 0 else wire.open_cors | (@as(u64, r.creds) << wire.open_creds_shift);
        const flags: u64 = (if (r.post) @as(u64, 1) else 0) | script_req | (if (r.no_cors and r.kind != .whole) wire.open_no_cors else 0) | (if (r.image) wire.open_image else 0) | (if (r.kind == .detached) wire.fetch_detached else 0) |
            (@as(u64, r.body.len) << 8) | (@as(u64, r.origin.len) << 32) | (@as(u64, @intFromEnum(r.prio)) << 48) | (@as(u64, r.headers.len) << 52);
        switch (n.cb.call(.{ .fetch_start = .{ .off = r.req.put(0), .len = r.url.len, .flags = flags } })) {
            .started => |s| {
                r.host_id = s.id;
                r.t_hosted = usys.nowMs();
            },
            .refused => |f| {
                const code = std.enums.fromInt(wire.RefuseCode, f.code) orelse .protocol;
                if (code != .busy) n.endLocal(r, code);
            },
            .none => n.off = true,
            else => n.endLocal(r, .protocol),
        }
    }

    fn endLocal(n: *Net, r: *Req, code: wire.RefuseCode) void {
        r.end = .failed;
        r.code = @intCast(@intFromEnum(code));
        r.t_end = usys.nowMs();
        n.completions += 1;
        if (r.kind == .stream) n.local_news = true;
    }

    /// Start what waits here, most urgent first, while the host takes.
    pub fn kick(n: *Net) void {
        while (!n.off) {
            var best: ?usize = null;
            for (n.reqs, 0..) |*r, i| {
                if (!r.used or r.host_id != null or r.end != .more) continue;
                if (best == null or @intFromEnum(r.prio) < @intFromEnum(n.reqs[best.?].prio)) best = i;
            }
            const i = best orelse return;
            n.hostStart(i);
            if (n.reqs[i].host_id == null and n.reqs[i].end == .more) return; // busy still
        }
    }

    /// Requests waiting here for room at the host.
    pub fn waitingHere(n: *const Net) bool {
        for (n.reqs) |*r| if (r.used and r.host_id == null and r.end == .more) return true;
        return false;
    }

    /// The host's news (`fetches`): what it holds of each request it
    /// names. From the loop, between tasks. A subresource's bytes are
    /// taken all (they are copied, nothing runs); a script's request's
    /// arrivals are delivered — each a task of the script's — for
    /// `budget_ms`, and what is left waits for the loop's next turn (the
    /// host says so again). The host reads at the wire's speed whatever
    /// the page does (DESIGN.md "Bodies at the wire's speed"), so after a
    /// long task this is one pass, not a take a turn of 64 KB.
    pub fn pump(n: *Net, mask: u64, budget_ms: u64) void {
        const t0 = usys.nowMs();
        for (n.reqs) |*r| {
            const hid = r.host_id orelse continue;
            if (mask & (@as(u64, 1) << @intCast(hid & 0x3f)) == 0) continue;
            while (n.takeOnce(r, false)) {
                if (r.kind == .stream and usys.nowMs() -| t0 >= budget_ms) break;
            }
        }
        n.pumpLocal();
        n.kick();
    }

    /// Ends decided here (a request the host refused at once).
    pub fn pumpLocal(n: *Net) void {
        if (!n.local_news) return;
        n.local_news = false;
        for (n.reqs) |*r| if (r.used and r.kind == .stream and r.host_id == null and r.end != .more) n.deliverEnd(r);
    }

    /// One take of request `r`: whether the host may hold more of it now
    /// (the take filled the page's buffer, and it has not ended).
    fn takeOnce(n: *Net, r: *Req, wait: bool) bool {
        const hid = r.host_id orelse return false;
        const d = n.cb.data();
        const c0 = usys.cycles();
        n.deliver_us = 0;
        defer if (!wait) {
            n.take_us += (usys.cycles() -| c0) / @max(usys.cycleHz() / 1_000_000, 1) -| n.deliver_us;
            n.deliver_us = 0;
        };
        const t = switch (n.cb.call(.{ .fetch_take = .{ .id = hid, .max = d.len, .wait = @intFromBool(wait) } })) {
            .taken => |t| t,
            else => {
                r.host_id = null;
                n.endLocal(r, .protocol);
                if (r.kind == .stream) n.deliverEnd(r);
                return false;
            },
        };
        const info = wire.Taken.unpack(t.info);
        var at: usize = 0;
        const a = n.cb.alloc();
        if (info.head) {
            r.head = true;
            r.status = @intCast(@min(wire.takenStatus(t.status), 999));
            r.@"opaque" = t.status & wire.taken_opaque != 0;
            r.redirected = info.redirected;
            // In the page's queue, then in the host's.
            r.queued_ms = (r.t_hosted -| r.t_start) + info.queued_ms;
            const ul = @min(@as(usize, info.url_len), d.len);
            const cl = @min(@as(usize, info.type_len), d.len - ul);
            r.final_url = a.dupe(u8, d[0..ul]) catch &.{};
            r.ct = a.dupe(u8, d[ul .. ul + cl]) catch &.{};
            const hl = @min(wire.takenHeadersLen(t.status), d.len - ul - cl);
            r.hdrs = a.dupe(u8, d[ul + cl .. ul + cl + hl]) catch &.{};
            at = ul + cl + hl;
        }
        const len: usize = @intCast(@min(t.len, d.len - at));
        const bytes = d[at .. at + len];
        r.bytes += len;
        if (r.kind == .stream) {
            // A script runs at each delivery and may start a request (the
            // data buffer then carries its URL) or let this one go: the
            // bytes are copied out first, and the record looked at again.
            const gen = r.gen;
            const copy: ?[]u8 = if (len > 0) (a.dupe(u8, bytes) catch null) else null;
            defer if (copy) |c| a.free(c);
            if (info.head) n.give(r.js, .{ .head = .{ .status = r.status, .url = r.final_url, .ct = r.ct, .redirected = r.redirected, .headers = r.hdrs, .@"opaque" = r.@"opaque" } });
            if (!r.used or r.gen != gen) return false;
            if (copy) |c| n.give(r.js, .{ .chunk = c });
            if (!r.used or r.gen != gen) return false;
        }
        switch (r.kind) {
            .whole => if (len > 0) {
                if (r.acc.items.len + len > r.max) {
                    _ = n.cb.call(.{ .fetch_drop = .{ .id = hid, .keep = 0 } });
                    r.host_id = null;
                    n.endLocal(r, .too_large);
                    return false;
                }
                r.acc.appendSlice(a, bytes) catch {
                    _ = n.cb.call(.{ .fetch_drop = .{ .id = hid, .keep = 0 } });
                    r.host_id = null;
                    n.endLocal(r, .memory);
                    return false;
                };
            },
            .stream, .detached => {},
        }
        if (info.end != .more) {
            // The host has let it go.
            r.host_id = null;
            r.end = info.end;
            r.code = info.code;
            r.t_end = usys.nowMs();
            r.held_ms = wire.takenHeldMs(t.status);
            n.completions += 1;
            if (r.kind == .stream) n.deliverEnd(r);
            if (r.kind == .detached) n.free(n.indexOf(r));
            return false;
        }
        return at + len >= d.len;
    }

    /// A delivery to the script layer, timed apart from the take.
    fn give(n: *Net, js: u32, d: Delivery) void {
        const c0 = usys.cycles();
        n.cb.deliver(js, d);
        n.deliver_us += (usys.cycles() -| c0) / @max(usys.cycleHz() / 1_000_000, 1);
    }

    fn deliverEnd(n: *Net, r: *Req) void {
        const why: ?[]const u8 = if (r.end == .done) null else @tagName(std.enums.fromInt(wire.RefuseCode, r.code) orelse .protocol);
        n.give(r.js, .{ .end = why });
        n.sayIfRead(r);
    }

    fn indexOf(n: *const Net, r: *const Req) usize {
        return (@intFromPtr(r) - @intFromPtr(&n.reqs[0])) / @sizeOf(Req);
    }

    /// The `whole` request for `url` started early for document `doc`
    /// (`wire.Req.doc`) and not taken yet. Never another document's: a
    /// frame's request was made as the frame (its cookies, its referrer,
    /// its CORS by the host's record of it), and its answer is not the
    /// page's to take, nor the page's a frame's.
    pub fn findWhole(n: *Net, url: []const u8, doc: u4) ?u32 {
        for (n.reqs, 0..) |*r, i| {
            if (r.used and r.kind == .whole and !r.taken and r.req.doc == doc and std.mem.eql(u8, r.url, url)) return n.handle(i);
        }
        return null;
    }

    /// Whether request `h` has ended (its bytes all here, or failed): a
    /// wait for it now would not wait on the network.
    pub fn ended(n: *Net, h: u32) bool {
        const r = n.get(h) orelse return true;
        return r.end != .more;
    }

    pub const Whole = struct { status: u16, url: []const u8, ct: []const u8, body: []u8 };
    pub const WaitOut = union(enum) { got: Whole, failed, not_started };

    /// Request `h` to its end, the page waiting on it alone (the host
    /// parks the take until there is something): its answer, the body in
    /// the document heap and the caller's from now on (the record goes
    /// with `done`); `failed`; or `not_started`: it waits here behind the
    /// host's bound for the page, and the caller opens it the old way.
    pub fn waitWhole(n: *Net, h: u32) WaitOut {
        const r = n.get(h) orelse return .not_started;
        r.taken = true;
        if (r.host_id == null and r.end == .more) {
            n.kick();
            if (r.host_id == null and r.end == .more) {
                n.free(n.indexOf(r));
                return .not_started;
            }
        }
        while (r.end == .more and r.host_id != null) _ = n.takeOnce(r, true);
        if (r.end != .done) {
            // Not reached (the network service out of sockets, a
            // connection refused): the page's own open tries it once,
            // as it would have.
            const again = r.code == @intFromEnum(wire.RefuseCode.connect);
            n.free(n.indexOf(r));
            return if (again) .not_started else .failed;
        }
        const body = r.acc.toOwnedSlice(n.cb.alloc()) catch {
            n.free(n.indexOf(r));
            return .failed;
        };
        return .{ .got = .{ .status = r.status, .url = r.final_url, .ct = r.ct, .body = body } };
    }

    /// The caller of `waitWhole` has what it wanted of the answer's URL
    /// and type: the request's record goes (the body is the caller's).
    pub fn done(n: *Net, h: u32) void {
        const r = n.get(h) orelse return;
        n.free(n.indexOf(r));
    }

    /// A `stream` request to its end now (a synchronous
    /// XMLHttpRequest): its arrivals delivered as they come.
    pub fn waitStream(n: *Net, h: u32) void {
        const r = n.get(h) orelse return;
        if (r.host_id == null and r.end == .more) n.kick();
        if (r.host_id == null and r.end == .more) {
            n.endLocal(r, .busy);
            n.deliverEnd(r);
            return;
        }
        while (r.end == .more and r.host_id != null) _ = n.takeOnce(r, true);
        if (r.end != .more and n.local_news) n.pumpLocal();
    }

    /// The page lets request `h` go: an abort, a response it dropped. A
    /// `keep` one goes on at the host to its end, thrown away there.
    pub fn drop(n: *Net, h: u32, keep: bool) void {
        const r = n.get(h) orelse return;
        if (r.host_id) |hid| _ = n.cb.call(.{ .fetch_drop = .{ .id = hid, .keep = @intFromBool(keep) } });
        r.host_id = null;
        n.free(n.indexOf(r));
    }

    /// The document goes (a navigation): every request with it, but a
    /// script's `keepalive` ones (`keep`), which the host carries on.
    pub fn dropAll(n: *Net) void {
        for (n.reqs) |*r| {
            if (!r.used) continue;
            const hid = r.host_id;
            const k = r.kind == .detached or (r.kind == .stream and r.keepalive);
            if (r.kind == .stream and !r.said and r.end != .more) n.say(r, "not read before the page went");
            if (hid) |x| _ = n.cb.call(.{ .fetch_drop = .{ .id = x, .keep = @intFromBool(k) } });
            // Its memory is the document heap's, which goes with it.
            r.* = .{ .gen = r.gen };
        }
    }

    fn free(n: *Net, i: usize) void {
        const r = &n.reqs[i];
        if (!r.used) return;
        const a = n.cb.alloc();
        a.free(r.url);
        a.free(r.body);
        a.free(r.origin);
        a.free(r.headers);
        if (r.final_url.len > 0) a.free(r.final_url);
        if (r.ct.len > 0) a.free(r.ct);
        if (r.hdrs.len > 0) a.free(r.hdrs);
        r.acc.deinit(a);
        r.* = .{ .gen = r.gen };
    }

    /// The script layer is done with a `stream` request's record (its
    /// end delivered and its line said, or let go).
    pub fn release(n: *Net, h: u32) void {
        const r = n.get(h) orelse return;
        if (r.host_id != null) return;
        n.free(n.indexOf(r));
    }

    // ------------------------------------------------------- the log line

    /// How a script read request `h`'s body ("text", "json", a stream):
    /// its line says so (when its body is in already, now).
    pub fn note(n: *Net, h: u32, how: []const u8) void {
        const r = n.get(h) orelse return;
        if (r.read_how == null) {
            const k = @min(how.len, r.how_buf.len);
            @memcpy(r.how_buf[0..k], how[0..k]);
            r.read_how = r.how_buf[0..k];
        }
        if (r.end != .more) n.sayIfRead(r);
    }

    fn sayIfRead(n: *Net, r: *Req) void {
        if (r.said) return;
        if (r.read_how) |how| {
            var buf: [48]u8 = undefined;
            n.say(r, std.fmt.bufPrint(&buf, "read as {s}", .{how}) catch "read");
        } else if (r.end == .failed) n.say(r, "nothing to read");
    }

    /// Lines for bodies in and never read: said when the page goes, or
    /// ten seconds after they came (`sweep`).
    pub fn sweep(n: *Net) void {
        const now = usys.nowMs();
        for (n.reqs, 0..) |*r, i| {
            if (!r.used or r.kind != .stream or r.end == .more or now -| r.t_end < 10_000) continue;
            if (!r.said) n.say(r, "not read in 10 s") else n.free(i);
        }
    }

    /// `webpage: fetch GET <origin+path> → 200 text/html 14 KB in 312 ms
    /// (waited 4 ms in queue); read as text` — the query left out on
    /// purpose (a URL carries tokens). At most 60 lines in ten seconds;
    /// the next after a cut says how many were left out.
    pub fn say(n: *Net, r: *Req, how: []const u8) void {
        r.said = true;
        const now = usys.nowMs();
        if (n.said_since == 0) n.said_since = now;
        if (now -| n.said_since >= 10_000) {
            n.said_since = now;
            n.said_n = 0;
        }
        if (n.said_n >= 60) {
            n.said_cut += 1;
            return;
        }
        n.said_n += 1;
        var line: [400]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        w.print("webpage: fetch {s} {s}", .{ if (r.post) "POST" else "GET", urlNoQuery(if (r.final_url.len > 0) r.final_url else r.url) }) catch {};
        if (r.@"opaque") {
            w.print(" \u{2192} opaque (no-cors: the host kept its answer from the page)", .{}) catch {};
        } else if (r.end == .failed and !r.head) {
            w.print(" failed: {s}", .{@tagName(std.enums.fromInt(wire.RefuseCode, r.code) orelse .protocol)}) catch {};
        } else {
            const mime = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, r.ct, ';')) |i| r.ct[0..i] else r.ct, " ");
            w.print(" \u{2192} {d} {s} {d} KB", .{ r.status, if (mime.len > 0) mime else "(no type)", (r.bytes + 1023) / 1024 }) catch {};
            if (r.redirected) w.print(" (redirected)", .{}) catch {};
            if (r.end == .failed) w.print(", cut short: {s}", .{@tagName(std.enums.fromInt(wire.RefuseCode, r.code) orelse .protocol)}) catch {};
        }
        w.print(" in {d} ms (waited {d} ms in queue", .{ (if (r.t_end > 0) r.t_end else now) -| r.t_start, r.queued_ms }) catch {};
        // Its end was in at the host this long before the page took it.
        if (r.held_ms >= 100) w.print("; at the host {d} ms before the page took its end", .{r.held_ms}) catch {};
        w.print("); {s}", .{how}) catch {};
        if (n.said_cut > 0) {
            w.print(" [{d} lines left out]", .{n.said_cut}) catch {};
            n.said_cut = 0;
        }
        n.cb.log(w.buffered());
    }

    /// A line about request `h` of the script's own: its consumer threw,
    /// its body would not parse.
    pub fn sayAbout(n: *Net, h: u32, what: []const u8) void {
        const r = n.get(h) orelse return;
        var line: [400]u8 = undefined;
        const text = std.fmt.bufPrint(&line, "webpage: fetch {s} {s} \u{2192} {d}: {s}", .{ if (r.post) "POST" else "GET", urlNoQuery(if (r.final_url.len > 0) r.final_url else r.url), r.status, what[0..@min(what.len, 200)] }) catch "webpage: fetch: a consumer threw";
        n.cb.log(text);
    }
};

/// The URL as far as its path: no query, no fragment.
pub fn urlNoQuery(url: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    return url[0..@min(end, 160)];
}

test "a URL is logged without its query" {
    try std.testing.expectEqualStrings("https://a.test/svc/feed", urlNoQuery("https://a.test/svc/feed?after=tok#x"));
}
