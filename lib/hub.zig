//! hub — the machine notice hub's own logic, kept here so the host can
//! test it: the bounded set of machine notices, who may see which, the
//! limits a source is held to, the text a subscriber reads, the cursor a
//! subscriber keeps, and the small state machines with which the system's
//! sources decide when a fact is worth a notice (a network joined or
//! lost, a home filling, the processor's heat).
//!
//! user/noticehub.zig is the service around it. A machine notice is a
//! notice (lib/notice.zig's `Spec`, the same limits and the same wire)
//! with an audience and a sequence number; who posted it is the hub's
//! stamp, from the end init introduced by the unit's name.
//!
//! Subscribe, not push: the hub holds no capability into any session. A
//! subscriber asks `changes` with the change count it last saw and reads
//! `rows` above its cursor when it moved. A cursor belongs to one start
//! of the hub, named by its nonce: a subscriber that sees another nonce
//! drops what it had and reads afresh, so a number reused by a later
//! start is never mistaken for one already seen (`Feed`).

const std = @import("std");
const mshl = @import("mshl.zig");
const notice = @import("notice.zig");

const Str = notice.Str;
pub const Spec = notice.Spec;
pub const Err = notice.Err;

/// Every machine notice the hub holds at once, from every source.
pub const max_rows = 64;
/// Live notices of one source (the same as a program's in a session).
pub const max_live_per_source = notice.max_live_per_sender;
pub const max_sources = 32;
/// Every end at once: posters, the issuer, a subscription per session.
pub const max_ends = 64;

/// Who a machine notice is for. A subscription is minted for one: an
/// administrator's sees both.
pub const Audience = enum(u8) { everyone = 0, admins = 1 };

/// The kinds of end: a source's (`hubpost`), the issuer (`hubwatch`,
/// `control: true`: the session manager's) and the subscriptions it
/// mints, by audience.
pub const EndKind = enum { poster, issuer, watch_everyone, watch_admins };

/// What an end may ask (shared.HubReq, by the same names).
pub const Op = enum { attach_buf, send, withdraw, changes, rows, issue };

/// Whether an end of this kind may ask this: the hub's one rule of who
/// may do what. A source posts, withdraws and sees its own; the issuer
/// mints subscriptions and reads everything; a subscription only reads,
/// what its audience may see.
pub fn endMay(kind: EndKind, op: Op) bool {
    return switch (op) {
        .attach_buf, .changes, .rows => true,
        .send, .withdraw => kind == .poster,
        .issue => kind == .issuer,
    };
}

/// Whether an end of `kind` (a poster's named `me`) sees a row.
pub fn sees(kind: EndKind, me: []const u8, r: *const Row) bool {
    return switch (kind) {
        .poster => r.source.eql(me),
        .issuer, .watch_admins => true,
        .watch_everyone => r.audience == .everyone,
    };
}

pub const Row = struct {
    /// The hub's change count when it was posted (or last replaced).
    seq: u64 = 0,
    source: Str(notice.max_name) = .{},
    audience: Audience = .everyone,
    title: Str(notice.max_title) = .{},
    body: Str(notice.max_body) = .{},
    icon: Str(notice.max_icon) = .{},
    key: Str(notice.max_key) = .{},
    urgency: notice.Urgency = .normal,
    /// Wall-clock milliseconds (the hub's clock): posted, and when it
    /// goes by itself (0: it stays until withdrawn).
    at: u64 = 0,
    expires: u64 = 0,
};

pub const Posted = struct { seq: u64, replaced: bool };

const Source = struct {
    name: Str(notice.max_name) = .{},
    used: bool = false,
    milli: u32 = notice.burst * 1000,
    at_ms: u64 = 0,
};

pub const Hub = struct {
    rows: [max_rows]Row = undefined,
    n: usize = 0,
    /// Bumped by every change a subscriber would see; a row's sequence
    /// number is the count it made.
    serial: u64 = 0,
    /// This start's: a subscriber's cursor is a (nonce, serial) pair.
    nonce: u64 = 1,
    sources: [max_sources]Source = @splat(.{}),

    pub fn liveOf(h: *const Hub, source: []const u8) usize {
        var k: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (r.source.eql(source)) k += 1;
        }
        return k;
    }

    /// The live rows an end of `kind` sees.
    pub fn visible(h: *const Hub, kind: EndKind, me: []const u8) usize {
        var k: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (sees(kind, me, r)) k += 1;
        }
        return k;
    }

    fn sourceFor(h: *Hub, name: []const u8, now_ms: u64) *Source {
        for (&h.sources) |*x| if (x.used and x.name.eql(name)) return x;
        var pick: *Source = &h.sources[0];
        for (&h.sources) |*x| {
            if (!x.used) {
                pick = x;
                break;
            }
            if (x.at_ms < pick.at_ms) pick = x;
        }
        pick.* = .{ .used = true, .at_ms = now_ms };
        pick.name.set(name);
        return pick;
    }

    /// One post of `name`'s: a burst of ten, then two a second, as in a
    /// session (lib/notice.zig `burst`, `per_second`).
    fn spend(h: *Hub, name: []const u8, now_ms: u64) bool {
        const x = h.sourceFor(name, now_ms);
        const gained = (now_ms -| x.at_ms) * notice.per_second;
        x.milli = @intCast(@min(@as(u64, x.milli) + gained, notice.burst * 1000));
        x.at_ms = now_ms;
        if (x.milli < 1000) return false;
        x.milli -= 1000;
        return true;
    }

    /// Post `spec` from `source` for `audience`. A key the source has a
    /// live row under replaces that row: its text, its audience, and a
    /// new sequence number, so a subscriber reads it again as a new
    /// fact. A machine notice has no buttons (nobody would hear the
    /// answer: the hub holds no session) and no progress.
    pub fn post(h: *Hub, source: []const u8, spec: Spec, audience: Audience, mono_ms: u64, wall_ms: u64) Err!Posted {
        if (notice.validate(spec, .system)) |r| return notice.errOf(r);
        if (spec.nbuttons != 0) return error.buttons_many;
        if (spec.progress != null) return error.progress_range;
        if (!h.spend(source, mono_ms)) return error.too_fast;
        var row: *Row = undefined;
        var replaced = false;
        found: {
            if (spec.key.len > 0) for (h.rows[0..h.n]) |*r| {
                if (r.source.eql(source) and r.key.eql(spec.key)) {
                    row = r;
                    replaced = true;
                    break :found;
                }
            };
            if (h.liveOf(source) >= max_live_per_source) return error.too_many;
            if (h.n == max_rows) return error.full;
            row = &h.rows[h.n];
            row.* = .{};
            row.source.set(source);
            h.n += 1;
        }
        h.serial += 1;
        row.seq = h.serial;
        row.audience = audience;
        row.title.set(spec.title);
        row.body.set(spec.body);
        row.icon.set(spec.icon);
        row.key.set(spec.key);
        row.urgency = spec.urgency;
        row.at = wall_ms;
        row.expires = if (spec.expires_s == 0) 0 else wall_ms + @as(u64, spec.expires_s) * 1000;
        return .{ .seq = row.seq, .replaced = replaced };
    }

    fn remove(h: *Hub, i: usize) void {
        std.mem.copyForwards(Row, h.rows[i .. h.n - 1], h.rows[i + 1 .. h.n]);
        h.n -= 1;
    }

    /// `source`'s row with `key` is withdrawn: the condition ended. How
    /// many (0 or 1).
    pub fn withdraw(h: *Hub, source: []const u8, key: []const u8) usize {
        if (key.len == 0) return 0;
        for (h.rows[0..h.n], 0..) |*r, i| {
            if (!r.source.eql(source) or !r.key.eql(key)) continue;
            h.remove(i);
            h.serial += 1;
            return 1;
        }
        return 0;
    }

    /// Rows whose time has come go. How many.
    pub fn expire(h: *Hub, wall_ms: u64) usize {
        var k: usize = 0;
        var i: usize = 0;
        while (i < h.n) {
            const r = &h.rows[i];
            if (r.expires != 0 and r.expires <= wall_ms) {
                h.remove(i);
                k += 1;
            } else i += 1;
        }
        if (k > 0) h.serial += 1;
        return k;
    }

    /// What a reader of `kind` reads: `{ nonce, serial, rows, live }` —
    /// the rows it sees above `since`, oldest first, and the sequence
    /// numbers of every live one it sees (so a reader learns what was
    /// withdrawn or expired).
    pub fn rowsValue(h: *const Hub, a: std.mem.Allocator, kind: EndKind, me: []const u8, since: u64) mshl.Error!mshl.Value {
        var nrows: usize = 0;
        var nlive: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (!sees(kind, me, r)) continue;
            nlive += 1;
            if (r.seq > since) nrows += 1;
        }
        const rows = try a.alloc(mshl.Value, nrows);
        const live = try a.alloc(mshl.Value, nlive);
        // Oldest first by sequence number: the order they happened in.
        var order: [max_rows]usize = undefined;
        for (0..h.n) |i| order[i] = i;
        std.mem.sort(usize, order[0..h.n], h, struct {
            fn lt(hh: *const Hub, x: usize, y: usize) bool {
                return hh.rows[x].seq < hh.rows[y].seq;
            }
        }.lt);
        var ri: usize = 0;
        var li: usize = 0;
        for (order[0..h.n]) |i| {
            const r = &h.rows[i];
            if (!sees(kind, me, r)) continue;
            live[li] = .{ .int = @intCast(r.seq) };
            li += 1;
            if (r.seq <= since) continue;
            rows[ri] = try rowValue(a, r);
            ri += 1;
        }
        return rec(a, &.{ "nonce", "serial", "rows", "live" }, &.{ .{ .int = @intCast(h.nonce) }, .{ .int = @intCast(h.serial) }, .{ .list = rows }, .{ .list = live } });
    }
};

fn rec(a: std.mem.Allocator, keys: []const []const u8, vals: []const mshl.Value) mshl.Error!mshl.Value {
    return .{ .record = .{ .keys = try a.dupe([]const u8, keys), .vals = try a.dupe(mshl.Value, vals) } };
}

fn str(a: std.mem.Allocator, t: []const u8) mshl.Error!mshl.Value {
    return .{ .str = try a.dupe(u8, t) };
}

fn rowValue(a: std.mem.Allocator, r: *const Row) mshl.Error!mshl.Value {
    return rec(a, &.{ "seq", "source", "audience", "title", "body", "icon", "key", "urgency", "at", "expires" }, &.{
        .{ .int = @intCast(r.seq) },
        try str(a, r.source.get()),
        try str(a, @tagName(r.audience)),
        try str(a, r.title.get()),
        try str(a, r.body.get()),
        try str(a, r.icon.get()),
        try str(a, r.key.get()),
        try str(a, @tagName(r.urgency)),
        .{ .int = @intCast(r.at) },
        .{ .int = @intCast(r.expires) },
    });
}

/// A nonce for one start of the hub: never 0, below 2^62 (it travels as
/// an mshl integer), and different from the last start's. `seed` is
/// whatever the hub could gather (random bytes, the clocks).
pub fn nonceOf(seed: u64) u64 {
    var x = seed ^ 0x9e37_79b9_7f4a_7c15;
    x = (x ^ (x >> 30)) *% 0xbf58_476d_1ce4_e5b9;
    x = (x ^ (x >> 27)) *% 0x94d0_49bb_1331_11eb;
    x ^= x >> 31;
    x &= (1 << 62) - 1;
    return if (x == 0) 1 else x;
}

// ------------------------------------------------------------ a subscriber

/// A subscriber's cursor: which start of the hub it read (`nonce`) and
/// the change count it read up to (`serial`). Kept by the session's
/// notice service, in its history, so a later session of the same user
/// on the same start of the hub goes on from where the last left off.
pub const Feed = struct {
    nonce: u64 = 0,
    serial: u64 = 0,

    pub const Step = enum {
        /// Nothing new.
        none,
        /// Read the rows above the cursor.
        read,
        /// Another start of the hub: drop every machine notice held,
        /// and read every row afresh (the cursor is 0).
        reset,
    };

    /// What to do about the hub's answer to `changes`.
    pub fn observe(f: *Feed, nonce: u64, serial: u64) Step {
        if (nonce != f.nonce) {
            f.nonce = nonce;
            f.serial = 0;
            return .reset;
        }
        return if (serial != f.serial) .read else .none;
    }
};

/// One row as a subscriber read it: slices into the parsed value.
pub const Incoming = struct {
    seq: u64,
    source: []const u8,
    spec: Spec,
    at: u64,
    expires: u64,
};

/// The rows of a `rows` answer, checked: a row that is not as the hub
/// writes them is left out (the subscriber trusts the hub's shape no
/// further than its own limits). `out` and `live_out` are filled; the
/// answer's nonce and serial are returned, or null when it is not one.
pub fn readRows(v: mshl.Value, out: []Incoming, live_out: []u64) ?struct { nonce: u64, serial: u64, nrows: usize, nlive: usize } {
    if (v != .record) return null;
    const nonce = intOf(v.record.get("nonce")) orelse return null;
    const serial = intOf(v.record.get("serial")) orelse return null;
    const rows = v.record.get("rows") orelse return null;
    const live = v.record.get("live") orelse return null;
    if (rows != .list or live != .list or nonce < 1 or serial < 0) return null;
    var nl: usize = 0;
    for (live.list) |s| {
        const q = if (s == .int and s.int > 0) s.int else continue;
        if (nl == live_out.len) break;
        live_out[nl] = @intCast(q);
        nl += 1;
    }
    var nr: usize = 0;
    for (rows.list) |item| {
        if (nr == out.len) break;
        if (item != .record) continue;
        const r = item.record;
        const seq = intOf(r.get("seq")) orelse continue;
        const at = intOf(r.get("at")) orelse continue;
        const expires = intOf(r.get("expires")) orelse continue;
        const source = strOf(r.get("source")) orelse continue;
        const urgency = std.meta.stringToEnum(notice.Urgency, strOf(r.get("urgency")) orelse continue) orelse continue;
        if (seq < 1 or at < 0 or expires < 0 or !notice.nameOk(source)) continue;
        const spec: Spec = .{
            .title = strOf(r.get("title")) orelse continue,
            .body = strOf(r.get("body")) orelse continue,
            .icon = strOf(r.get("icon")) orelse continue,
            .key = strOf(r.get("key")) orelse continue,
            .urgency = urgency,
        };
        if (notice.validate(spec, .system) != null) continue;
        out[nr] = .{ .seq = @intCast(seq), .source = source, .spec = spec, .at = @intCast(at), .expires = @intCast(expires) };
        nr += 1;
    }
    return .{ .nonce = @intCast(nonce), .serial = @intCast(serial), .nrows = nr, .nlive = nl };
}

fn intOf(v: ?mshl.Value) ?i64 {
    const x = v orelse return null;
    return if (x == .int) x.int else null;
}

fn strOf(v: ?mshl.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .str) x.str else null;
}

// ------------------------------------------------------------ the sources

/// A network service's view of whether the machine is connected: some
/// interface has its link and an address. A change is said only once it
/// has held for `settle_ms` (a link that flaps is not a story), and the
/// first state is said only if it is connected (a machine that never had
/// a network is not told it lost one).
pub const Presence = struct {
    pub const settle_ms: u64 = 2000;
    /// What was last said: null before anything.
    said: ?bool = null,
    /// What is seen now, and since when.
    seen: bool = false,
    since_ms: u64 = 0,
    started: bool = false,

    pub const Say = enum { nothing, connected, lost };

    pub fn update(p: *Presence, connected: bool, now_ms: u64) Say {
        if (!p.started or connected != p.seen) {
            p.started = true;
            p.seen = connected;
            p.since_ms = now_ms;
        }
        if (now_ms -| p.since_ms < settle_ms) return .nothing;
        if (p.said) |s| if (s == p.seen) return .nothing;
        if (p.said == null and !p.seen) {
            p.said = false;
            return .nothing;
        }
        p.said = p.seen;
        return if (p.seen) .connected else .lost;
    }
};

/// A reading against two thresholds, each re-armed with hysteresis: the
/// level rises at `warn` and `crit`, and falls only once the reading is
/// below `warn_clear` or `crit_clear`. The home's fullness (percent) and
/// the processor's heat (thousandths of a degree) are read so.
pub const Gauge = struct {
    warn: i64,
    crit: i64,
    warn_clear: i64,
    crit_clear: i64,
    level: Level = .none,

    pub const Level = enum(u8) { none = 0, warn = 1, crit = 2 };

    /// The new level when it changed, else null.
    pub fn update(g: *Gauge, v: i64) ?Level {
        const was = g.level;
        var now = was;
        switch (was) {
            .none => {
                if (v >= g.crit) now = .crit else if (v >= g.warn) now = .warn;
            },
            .warn => {
                if (v >= g.crit) now = .crit else if (v < g.warn_clear) now = .none;
            },
            .crit => {
                if (v < g.warn_clear) now = .none else if (v < g.crit_clear) now = .warn;
            },
        }
        g.level = now;
        return if (now != was) now else null;
    }
};

/// The home's fullness: 90% (normal) and 97% (critical), re-armed two
/// points under each.
pub fn homeGauge() Gauge {
    return .{ .warn = 90, .crit = 97, .warn_clear = 88, .crit_clear = 95 };
}

/// The processor's heat, in thousandths of a degree, at the thermal
/// service's own thresholds: warm at its fan's last step (75 C), and
/// critical where it holds the processor at its least clock (85 C,
/// until 80), the warning re-armed under 70.
pub fn heatGauge() Gauge {
    return .{ .warn = 75_000, .crit = 85_000, .warn_clear = 70_000, .crit_clear = 80_000 };
}

/// The percent of a volume in use, from its free and total blocks;
/// null for a volume that says it has none.
pub fn percentUsed(free_blocks: u64, total_blocks: u64) ?i64 {
    if (total_blocks == 0) return null;
    const used = total_blocks -| @min(free_blocks, total_blocks);
    return @intCast(used * 100 / total_blocks);
}

// ------------------------------------------------------------ tests

const testing = std.testing;

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

test "a source posts, replaces by key, withdraws; the set is bounded" {
    var h: Hub = .{};
    const a = try h.post("net", .{ .title = "Network lost", .key = "net" }, .everyone, 0, 1000);
    try testing.expectEqual(@as(u64, 1), a.seq);
    try testing.expect(!a.replaced);
    // The same key replaces, with a new number: a new fact.
    const b = try h.post("net", .{ .title = "Connected", .key = "net", .expires_s = 120 }, .everyone, 10_000, 2000);
    try testing.expect(b.replaced);
    try testing.expectEqual(@as(u64, 2), b.seq);
    try testing.expectEqual(@as(usize, 1), h.n);
    try testing.expectEqualStrings("Connected", h.rows[0].title.get());
    try testing.expectEqual(@as(u64, 2000 + 120_000), h.rows[0].expires);
    // Another source's same key is its own.
    _ = try h.post("init", .{ .title = "x", .key = "net" }, .admins, 10_000, 2000);
    try testing.expectEqual(@as(usize, 2), h.n);
    // Withdraw: only the source's own, by key.
    try testing.expectEqual(@as(usize, 0), h.withdraw("init", "nope"));
    try testing.expectEqual(@as(usize, 0), h.withdraw("thermal", "net"));
    const before = h.serial;
    try testing.expectEqual(@as(usize, 1), h.withdraw("net", "net"));
    try testing.expectEqual(before + 1, h.serial);
    try testing.expectEqual(@as(usize, 1), h.n);
    // Expiry takes a row whose time has come.
    _ = try h.post("net", .{ .title = "soon", .expires_s = 1 }, .everyone, 20_000, 5000);
    try testing.expectEqual(@as(usize, 0), h.expire(5999));
    try testing.expectEqual(@as(usize, 1), h.expire(6000));
    try testing.expectEqual(@as(usize, 1), h.n);
    // A source's live rows are capped; the whole set is too.
    var t: u64 = 100_000;
    var k: usize = 0;
    var name: [8]u8 = undefined;
    while (h.liveOf("busy") < max_live_per_source) : (t += 10_000) _ = try h.post("busy", .{ .title = "x" }, .everyone, t, 0);
    try testing.expectError(error.too_many, h.post("busy", .{ .title = "x" }, .everyone, t, 0));
    while (h.n < max_rows) : (k += 1) {
        const nm = std.fmt.bufPrint(&name, "s{d}", .{k / 10}) catch unreachable;
        _ = try h.post(nm, .{ .title = "x" }, .everyone, t + k * 1000, 0);
    }
    try testing.expectError(error.full, h.post("late", .{ .title = "x" }, .everyone, t + 1_000_000, 0));
}

test "the limits are a session's, and the system's critical passes" {
    var h: Hub = .{};
    // A critical machine notice is the system's own: it passes here,
    // where an application's is refused in a session (lib/notice.zig).
    _ = try h.post("thermal", .{ .title = "Hot", .urgency = .critical }, .everyone, 0, 0);
    try testing.expectEqual(@as(?notice.Refusal, .critical), notice.validate(.{ .title = "Hot", .urgency = .critical }, .app));
    try testing.expectError(error.title_long, h.post("x", .{ .title = "t" ** 81 }, .everyone, 0, 0));
    try testing.expectError(error.control_char, h.post("x", .{ .title = "a\nb" }, .everyone, 0, 0));
    var with_button: Spec = .{ .title = "q", .nbuttons = 1 };
    with_button.buttons[0] = .{ .id = "ok", .label = "OK" };
    try testing.expectError(error.buttons_many, h.post("x", with_button, .everyone, 0, 0));
    try testing.expectError(error.progress_range, h.post("x", .{ .title = "p", .progress = 10 }, .everyone, 0, 0));
    // The rate: ten at once, then two a second, a source; another source
    // is not held back by the first's.
    var g: Hub = .{};
    for (0..10) |i| _ = try g.post("init", .{ .title = "f", .key = if (i % 2 == 0) "a" else "b" }, .admins, 0, 0);
    try testing.expectError(error.too_fast, g.post("init", .{ .title = "f", .key = "a" }, .admins, 0, 0));
    _ = try g.post("net", .{ .title = "n" }, .everyone, 0, 0);
    _ = try g.post("init", .{ .title = "f", .key = "a" }, .admins, 500, 0);
}

test "the audience: a subscription for everyone never sees an administrators' row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h: Hub = .{ .nonce = 77 };
    _ = try h.post("net", .{ .title = "Connected", .key = "net" }, .everyone, 0, 1);
    _ = try h.post("init", .{ .title = "clock stopped unexpectedly", .key = "fail-clock" }, .admins, 0, 2);
    _ = try h.post("thermal", .{ .title = "Hot", .urgency = .critical }, .everyone, 0, 3);
    try testing.expectEqual(@as(usize, 2), h.visible(.watch_everyone, ""));
    try testing.expectEqual(@as(usize, 3), h.visible(.watch_admins, ""));
    try testing.expectEqual(@as(usize, 3), h.visible(.issuer, ""));
    try testing.expectEqual(@as(usize, 1), h.visible(.poster, "init"));
    const everyone = try h.rowsValue(a, .watch_everyone, "", 0);
    try testing.expectEqual(@as(i64, 77), everyone.record.get("nonce").?.int);
    for (everyone.record.get("rows").?.list) |r| try testing.expectEqualStrings("everyone", r.record.get("audience").?.str);
    try testing.expectEqual(@as(usize, 2), everyone.record.get("live").?.list.len);
    const admins = try h.rowsValue(a, .watch_admins, "", 0);
    try testing.expectEqual(@as(usize, 3), admins.record.get("rows").?.list.len);
    // Above a cursor: only the newer, but every live number.
    const later = try h.rowsValue(a, .watch_admins, "", 2);
    try testing.expectEqual(@as(usize, 1), later.record.get("rows").?.list.len);
    try testing.expectEqual(@as(usize, 3), later.record.get("live").?.list.len);
    // Which end may ask what.
    try testing.expect(!endMay(.watch_admins, .send) and !endMay(.watch_everyone, .issue));
    try testing.expect(!endMay(.poster, .issue) and !endMay(.issuer, .send));
    try testing.expect(endMay(.poster, .withdraw) and endMay(.issuer, .issue));
}

test "a subscriber's cursor: rows round-trip, and a new nonce means read afresh" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h: Hub = .{ .nonce = nonceOf(1) };
    _ = try h.post("net", .{ .title = "Connected", .body = "eth0 10.0.2.15", .icon = "network", .key = "net", .expires_s = 120 }, .everyone, 0, 1000);
    var f: Feed = .{};
    try testing.expectEqual(Feed.Step.reset, f.observe(h.nonce, h.serial));
    // Written as text and read back, as the session's service does.
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try h.rowsValue(a, .watch_everyone, "", f.serial), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    var got: [max_rows]Incoming = undefined;
    var live: [max_rows]u64 = undefined;
    const r = readRows(try it.parseData(out.items), &got, &live).?;
    try testing.expectEqual(h.nonce, r.nonce);
    try testing.expectEqual(@as(usize, 1), r.nrows);
    try testing.expectEqualStrings("net", got[0].source);
    try testing.expectEqualStrings("eth0 10.0.2.15", got[0].spec.body);
    try testing.expectEqual(@as(u64, 121_000), got[0].expires);
    f.serial = r.serial;
    try testing.expectEqual(Feed.Step.none, f.observe(h.nonce, h.serial));
    _ = h.withdraw("net", "net");
    try testing.expectEqual(Feed.Step.read, f.observe(h.nonce, h.serial));
    // The hub started again: a new nonce, its numbers from 1 again.
    const again = nonceOf(2);
    try testing.expect(again != h.nonce and again != 0 and again < (1 << 62));
    try testing.expectEqual(Feed.Step.reset, f.observe(again, 1));
    try testing.expectEqual(@as(u64, 0), f.serial);
    // A row that is not as the hub writes them is left out.
    const bad = try it.parseData("{ nonce: 5, serial: 9, rows: [{ seq: 3, source: \"a\\nb\", title: x, body: \"\", icon: \"\", key: \"\", urgency: normal, at: 1, expires: 0 }, { seq: 4, source: net, title: \"\", body: \"\", icon: \"\", key: \"\", urgency: normal, at: 1, expires: 0 }], live: [3, 4, -1] }");
    const rb = readRows(bad, &got, &live).?;
    try testing.expectEqual(@as(usize, 0), rb.nrows);
    try testing.expectEqual(@as(usize, 2), rb.nlive);
    try testing.expect(readRows(try it.parseData("[1]"), &got, &live) == null);
}

test "the network's presence: settled changes only, and no loss before a first connection" {
    var p: Presence = .{};
    try testing.expectEqual(Presence.Say.nothing, p.update(false, 0));
    try testing.expectEqual(Presence.Say.nothing, p.update(false, 5000));
    // Connected, held for the settling time: said once.
    try testing.expectEqual(Presence.Say.nothing, p.update(true, 6000));
    try testing.expectEqual(Presence.Say.nothing, p.update(true, 7999));
    try testing.expectEqual(Presence.Say.connected, p.update(true, 8000));
    try testing.expectEqual(Presence.Say.nothing, p.update(true, 20_000));
    // A flap shorter than the settling time is not a story.
    try testing.expectEqual(Presence.Say.nothing, p.update(false, 21_000));
    try testing.expectEqual(Presence.Say.nothing, p.update(true, 21_500));
    try testing.expectEqual(Presence.Say.nothing, p.update(true, 30_000));
    // A real loss, and the return.
    try testing.expectEqual(Presence.Say.nothing, p.update(false, 31_000));
    try testing.expectEqual(Presence.Say.lost, p.update(false, 33_000));
    try testing.expectEqual(Presence.Say.nothing, p.update(false, 40_000));
    try testing.expectEqual(Presence.Say.nothing, p.update(true, 50_000));
    try testing.expectEqual(Presence.Say.connected, p.update(true, 52_000));
}

test "a gauge rises at its thresholds and falls only past its hysteresis" {
    var g = homeGauge();
    try testing.expectEqual(@as(?Gauge.Level, null), g.update(50));
    try testing.expectEqual(@as(?Gauge.Level, .warn), g.update(90));
    try testing.expectEqual(@as(?Gauge.Level, null), g.update(89));
    try testing.expectEqual(@as(?Gauge.Level, null), g.update(88));
    try testing.expectEqual(@as(?Gauge.Level, .crit), g.update(97));
    try testing.expectEqual(@as(?Gauge.Level, null), g.update(96));
    try testing.expectEqual(@as(?Gauge.Level, .warn), g.update(94));
    try testing.expectEqual(@as(?Gauge.Level, .none), g.update(87));
    // Straight from nothing to critical, and from critical to nothing.
    try testing.expectEqual(@as(?Gauge.Level, .crit), g.update(99));
    try testing.expectEqual(@as(?Gauge.Level, .none), g.update(10));
    try testing.expectEqual(@as(?i64, 93), percentUsed(70, 1000));
    try testing.expectEqual(@as(?i64, 0), percentUsed(2000, 1000));
    try testing.expectEqual(@as(?i64, null), percentUsed(0, 0));
}
