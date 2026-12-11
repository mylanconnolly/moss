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
//!
//! Across the fabric (round 5) the same pull crosses between machines.
//! A hub offers other nodes a *door* (an end its link service publishes
//! to the pool): a node that follows this one opens it and is handed an
//! end of its own, a `remote` subscription that sees what this machine's
//! export says (`Export`: nothing, the notices for everyone, or for
//! administrators too) and never a row this hub itself took from
//! another node. The follower's link service pulls that end with a
//! `Feed` and puts each row into its own hub on a *relay* end, minted by
//! the issuer for one node: the hub stamps that node on every row that
//! comes on it, so the node a notice names is the one the follower
//! looked up through the fabric, never what the other side says. The
//! follower's hub keeps the cursor beside the rows (`Follow`), so a
//! link that drops, or a link service started again, goes on from where
//! it was, and a new start of the other hub (a new nonce) drops that
//! node's rows and reads afresh (`relayStep`).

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
/// Every end at once: posters, the issuer, a subscription per session,
/// a relay per followed node, a door and one end per node following.
pub const max_ends = 64;
/// The nodes a hub takes rows from at once, and the live rows it keeps
/// of each: another machine's notices may not crowd this one's out.
pub const max_follows = 8;
pub const max_rows_per_node = 16;

/// Who a machine notice is for. A subscription is minted for one: an
/// administrator's sees both.
pub const Audience = enum(u8) { everyone = 0, admins = 1 };

/// The kinds of end: a source's (`hubpost`), the issuer (`hubwatch`,
/// `control: true`: the session manager's, and the link service's) and
/// the subscriptions it mints, by audience; a relay, minted by the
/// issuer for one followed node; the door other nodes reach through the
/// fabric, and the `remote` end each of them is handed there.
pub const EndKind = enum { poster, issuer, watch_everyone, watch_admins, relay, door, remote };

/// What an end may ask (shared.HubReq, by the same names).
pub const Op = enum { attach_buf, send, withdraw, changes, rows, issue, issue_relay, relay_post, relay_sync, relay_forget, issue_door, open, set_export };

/// Whether an end of this kind may ask this: the hub's one rule of who
/// may do what. A source posts, withdraws and sees its own; the issuer
/// mints subscriptions, relays and the door, sets what is exported, and
/// reads everything; a subscription only reads, what its audience may
/// see; a relay puts one node's rows; the door only opens; a remote end
/// only reads, what the export says.
pub fn endMay(kind: EndKind, op: Op) bool {
    return switch (op) {
        .attach_buf => true,
        .changes, .rows => kind != .door,
        .send, .withdraw => kind == .poster,
        .issue, .issue_relay, .issue_door, .set_export => kind == .issuer,
        .relay_post, .relay_sync, .relay_forget => kind == .relay,
        .open => kind == .door,
    };
}

/// What this machine shares with the nodes that follow it: nothing, its
/// notices for everyone, or those for administrators too. Never a row
/// it took from another node: the node a notice names is stamped by the
/// node that reads it, from the fabric, and a third node could not be.
pub const Export = enum(u8) { off = 0, everyone = 1, admins = 2 };

/// Who is reading: the end's kind, a poster's name (it sees its own),
/// a relay's node (it sees that node's).
pub const Viewer = struct {
    kind: EndKind,
    name: []const u8 = "",
    node: u64 = 0,
};

/// A followed node's cursor, kept beside its rows: the start of its hub
/// they are from (`nonce`) and the change count read up to.
pub const Follow = struct {
    node: u64 = 0,
    nonce: u64 = 0,
    serial: u64 = 0,
};

pub const Row = struct {
    /// The hub's change count when it was posted (or last replaced).
    seq: u64 = 0,
    source: Str(notice.max_name) = .{},
    /// The node it came from (0: this machine), stamped from the relay
    /// end it came on; and its number at that node's hub.
    node: u64 = 0,
    rseq: u64 = 0,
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
    /// What the nodes that follow this one may read.
    exported: Export = .off,
    follows: [max_follows]Follow = @splat(.{}),

    /// Whether `v` sees a row.
    pub fn sees(h: *const Hub, v: Viewer, r: *const Row) bool {
        return switch (v.kind) {
            .poster => r.node == 0 and r.source.eql(v.name),
            .issuer, .watch_admins => true,
            .watch_everyone => r.audience == .everyone,
            .relay => r.node == v.node,
            .door => false,
            .remote => r.node == 0 and switch (h.exported) {
                .off => false,
                .everyone => r.audience == .everyone,
                .admins => true,
            },
        };
    }

    /// This machine's live rows of `source` (another node's are its own).
    pub fn liveOf(h: *const Hub, source: []const u8) usize {
        var k: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (r.node == 0 and r.source.eql(source)) k += 1;
        }
        return k;
    }

    /// The live rows `v` sees.
    pub fn visible(h: *const Hub, v: Viewer) usize {
        var k: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (h.sees(v, r)) k += 1;
        }
        return k;
    }

    fn rowsOfNode(h: *const Hub, node: u64) usize {
        var k: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (r.node == node) k += 1;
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
                if (r.node == 0 and r.source.eql(source) and r.key.eql(spec.key)) {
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
            if (r.node != 0 or !r.source.eql(source) or !r.key.eql(key)) continue;
            h.remove(i);
            h.serial += 1;
            return 1;
        }
        return 0;
    }

    /// The time became known: rows stamped by uptime before it was
    /// (`notice.stampNow`) converted to wall time. How many. Readers
    /// hold copies and settle their own the same way, on the same
    /// machine's clock, so nothing is announced.
    pub fn settle(h: *Hub, boot_epoch_ms: u64) usize {
        var k: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (!notice.isUptime(r.at) and !notice.isUptime(r.expires)) continue;
            r.at = notice.settled(r.at, boot_epoch_ms);
            r.expires = notice.settled(r.expires, boot_epoch_ms);
            k += 1;
        }
        return k;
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
    pub fn rowsValue(h: *const Hub, a: std.mem.Allocator, v: Viewer, since: u64) mshl.Error!mshl.Value {
        var nrows: usize = 0;
        var nlive: usize = 0;
        for (h.rows[0..h.n]) |*r| {
            if (!h.sees(v, r)) continue;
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
            if (!h.sees(v, r)) continue;
            live[li] = .{ .int = @intCast(r.seq) };
            li += 1;
            if (r.seq <= since) continue;
            rows[ri] = try rowValue(a, r);
            ri += 1;
        }
        return rec(a, &.{ "nonce", "serial", "rows", "live" }, &.{ .{ .int = @intCast(h.nonce) }, .{ .int = @intCast(h.serial) }, .{ .list = rows }, .{ .list = live } });
    }

    // ---------------------------------------------------- another node's

    fn followOf(h: *Hub, node: u64) ?*Follow {
        for (&h.follows) |*f| if (f.node == node and node != 0) return f;
        return null;
    }

    /// A relay for `node` is minted: its cursor, kept here since the last
    /// relay for it (0, 0 for a node never followed, or forgotten).
    /// Null when this hub follows as many nodes as it may.
    pub fn follow(h: *Hub, node: u64) ?Follow {
        if (node == 0) return null;
        if (h.followOf(node)) |f| return f.*;
        for (&h.follows) |*f| if (f.node == 0) {
            f.* = .{ .node = node };
            return f.*;
        };
        return null;
    }

    /// Put a row of `node`'s hub, its number there `rseq` in the start
    /// `nonce` names, from its system unit `source`: stamped with the
    /// node (the relay end's, never the row's word), for `audience` here.
    /// A number already held is the same fact and changes nothing (a
    /// relay that asks twice, after a link dropped mid-way, makes no
    /// duplicate); a key the same source of that node has a live row
    /// under is replaced, with a new number here. Not held to a rate:
    /// the other hub held its sources to one; held to a node's share of
    /// the set. Whether anything changed.
    pub fn relayPost(h: *Hub, node: u64, nonce: u64, rseq: u64, source: []const u8, spec: Spec, audience: Audience, wall_ms: u64) Err!bool {
        const f = h.followOf(node) orelse return error.not_named;
        if (nonce != f.nonce or nonce == 0) return error.stale;
        if (rseq == 0 or !notice.nameOk(source)) return error.malformed;
        if (notice.validate(spec, .system)) |r| return notice.errOf(r);
        if (spec.nbuttons != 0) return error.buttons_many;
        if (spec.progress != null) return error.progress_range;
        for (h.rows[0..h.n]) |*r| if (r.node == node and r.rseq == rseq) return false;
        var row: *Row = undefined;
        found: {
            if (spec.key.len > 0) for (h.rows[0..h.n]) |*r| {
                if (r.node == node and r.source.eql(source) and r.key.eql(spec.key)) {
                    row = r;
                    break :found;
                }
            };
            if (h.rowsOfNode(node) >= max_rows_per_node) return error.too_many;
            if (h.n == max_rows) return error.full;
            row = &h.rows[h.n];
            row.* = .{};
            row.source.set(source);
            row.node = node;
            h.n += 1;
        }
        h.serial += 1;
        row.seq = h.serial;
        row.rseq = rseq;
        row.audience = audience;
        row.title.set(spec.title);
        row.body.set(spec.body);
        row.icon.set(spec.icon);
        row.key.set(spec.key);
        row.urgency = spec.urgency;
        row.at = wall_ms;
        // The other hub's clock is not this one's: a row goes when that
        // hub says it went (it is no longer among the live), never by a
        // time this hub would compute.
        row.expires = 0;
        return true;
    }

    /// What `node`'s hub holds now, in the start `nonce` names: the
    /// numbers of its live rows, and the change count read up to. Another
    /// nonce than the one kept drops every row of the node first (that
    /// hub started again: its numbers mean nothing here). A row of the
    /// node not among the live was withdrawn there, or went by its time,
    /// and goes. The cursor is kept. How many rows went.
    pub fn relaySync(h: *Hub, node: u64, nonce: u64, serial: u64, live: []const u64) usize {
        const f = h.followOf(node) orelse return 0;
        var k: usize = 0;
        if (nonce != f.nonce) {
            k += h.dropNode(node);
            f.nonce = nonce;
        }
        var i: usize = 0;
        while (i < h.n) {
            const r = &h.rows[i];
            if (r.node == node and std.mem.indexOfScalar(u64, live, r.rseq) == null) {
                h.remove(i);
                k += 1;
            } else i += 1;
        }
        f.serial = serial;
        if (k > 0) h.serial += 1;
        return k;
    }

    fn dropNode(h: *Hub, node: u64) usize {
        var k: usize = 0;
        var i: usize = 0;
        while (i < h.n) {
            if (h.rows[i].node == node) {
                h.remove(i);
                k += 1;
            } else i += 1;
        }
        return k;
    }

    /// `node` is followed no more: its rows go, and its cursor. How many
    /// rows.
    pub fn relayForget(h: *Hub, node: u64) usize {
        const f = h.followOf(node) orelse return 0;
        f.* = .{};
        const k = h.dropNode(node);
        if (k > 0) h.serial += 1;
        return k;
    }

    /// What is shared with the nodes that follow this one changed: a
    /// change their next `changes` sees (what they may read is new).
    pub fn setExport(h: *Hub, e: Export) void {
        if (h.exported == e) return;
        h.exported = e;
        h.serial += 1;
    }
};

fn rec(a: std.mem.Allocator, keys: []const []const u8, vals: []const mshl.Value) mshl.Error!mshl.Value {
    return .{ .record = .{ .keys = try a.dupe([]const u8, keys), .vals = try a.dupe(mshl.Value, vals) } };
}

fn str(a: std.mem.Allocator, t: []const u8) mshl.Error!mshl.Value {
    return .{ .str = try a.dupe(u8, t) };
}

fn rowValue(a: std.mem.Allocator, r: *const Row) mshl.Error!mshl.Value {
    return rec(a, &.{ "seq", "source", "node", "audience", "title", "body", "icon", "key", "urgency", "at", "expires" }, &.{
        .{ .int = @intCast(r.seq) },
        try str(a, r.source.get()),
        .{ .int = @intCast(r.node) },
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
    /// The node the reader's hub stamped (0: its own machine). A row
    /// read from another node's hub through its door is always 0 there:
    /// the door never hands out a row that hub took from a third node.
    node: u64 = 0,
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
        // Since round 5; a hub before it wrote none (its own machine's).
        const node = if (r.get("node")) |nv| (intOf(nv) orelse continue) else 0;
        if (seq < 1 or at < 0 or expires < 0 or node < 0 or !notice.nameOk(source)) continue;
        const spec: Spec = .{
            .title = strOf(r.get("title")) orelse continue,
            .body = strOf(r.get("body")) orelse continue,
            .icon = strOf(r.get("icon")) orelse continue,
            .key = strOf(r.get("key")) orelse continue,
            .urgency = urgency,
        };
        if (notice.validate(spec, .system) != null) continue;
        out[nr] = .{ .seq = @intCast(seq), .source = source, .node = @intCast(node), .spec = spec, .at = @intCast(at), .expires = @intCast(expires) };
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

// ------------------------------------------------------------ a follower

/// A notice another node calls critical is not critical here unless
/// this node's administrator said that node may be (`critical: true` in
/// its follow): a critical notice stays on the screen and pierces do
/// not disturb, and another machine's word is not enough for that.
pub fn relayUrgency(u: notice.Urgency, trusted_critical: bool) notice.Urgency {
    return if (u == .critical and !trusted_critical) .normal else u;
}

/// What a relay end answers a put with.
pub const PutOutcome = union(enum) {
    /// Taken (true), or a number already held (false).
    put: bool,
    refused: notice.Refusal,
    /// The hub has gone: the relay must be minted again.
    gone,
};

/// What a follower did with one read.
pub const Relayed = struct {
    put: usize = 0,
    refused: usize = 0,
    first_refusal: ?notice.Refusal = null,
    gone: usize = 0,
    /// The hub went away mid-way: nothing more was put.
    lost: bool = false,
};

/// The follower's first question answered (the other hub's `changes`:
/// its nonce and change count): the number to read above, or null when
/// nothing moved. A new start of the other hub (another nonce) is told
/// to this hub at once (`sync` with nothing live), so no row of the old
/// start outlives it, and the cursor starts again from 0. `sink` is the
/// relay end: `sync(nonce, serial, live) ?usize` (null: the hub has
/// gone) and `put(nonce, rseq, source, spec) PutOutcome`. Null too
/// when the hub has gone (`cursor.nonce` is then left as it was, and
/// the next look starts over).
pub fn relayBegin(sink: anytype, cursor: *Follow, nonce: u64, serial: u64) ?u64 {
    var feed: Feed = .{ .nonce = cursor.nonce, .serial = cursor.serial };
    switch (feed.observe(nonce, serial)) {
        .none => return null,
        .read => return cursor.serial,
        .reset => {
            _ = sink.sync(nonce, 0, &.{}) orelse return null;
            cursor.nonce = nonce;
            cursor.serial = 0;
            return 0;
        },
    }
}

/// The rows the other hub answered (`readRows`), put into this hub on
/// the relay end: each as the other hub wrote it but for its urgency
/// (`relayUrgency`), then the live numbers and the change count, so
/// what was withdrawn there goes here and the cursor moves. A read from
/// another start than the cursor's is left for the next look (it
/// started again between the two questions). A row this hub refuses is
/// counted and left out; the cursor still moves past it (a refusal
/// would be the same next time: a node with sixteen live rows here, a
/// set that is full).
pub fn relayRows(sink: anytype, cursor: *Follow, nonce: u64, serial: u64, rows: []const Incoming, live: []const u64, trusted_critical: bool) Relayed {
    var out: Relayed = .{};
    if (nonce != cursor.nonce) return out;
    for (rows) |*m| {
        var spec = m.spec;
        spec.urgency = relayUrgency(spec.urgency, trusted_critical);
        spec.nbuttons = 0;
        spec.progress = null;
        spec.expires_s = 0;
        switch (sink.put(nonce, m.seq, m.source, spec)) {
            .put => |took| {
                if (took) out.put += 1;
            },
            .refused => |r| {
                out.refused += 1;
                if (out.first_refusal == null) out.first_refusal = r;
            },
            .gone => {
                out.lost = true;
                return out;
            },
        }
    }
    out.gone = sink.sync(nonce, serial, live) orelse {
        out.lost = true;
        return out;
    };
    cursor.serial = serial;
    return out;
}

/// The relay's wire form of a put, in its buffer: the source's length
/// and the source, then the notice (lib/notice.zig `encode`). Null when
/// `out` is too small.
pub fn encodePut(source: []const u8, spec: Spec, out: []u8) ?usize {
    if (source.len == 0 or source.len > notice.max_name or out.len < 1 + source.len) return null;
    out[0] = @intCast(source.len);
    @memcpy(out[1 .. 1 + source.len], source);
    const n = notice.encode(spec, out[1 + source.len ..]) orelse return null;
    return 1 + source.len + n;
}

/// The relay's put read back: the source and the notice, slices into
/// `in`.
pub fn decodePut(in: []const u8) Err!struct { source: []const u8, spec: Spec } {
    if (in.len < 1 or in[0] == 0 or in[0] > notice.max_name or in.len < 1 + @as(usize, in[0])) return error.malformed;
    const source = in[1 .. 1 + @as(usize, in[0])];
    if (!notice.nameOk(source)) return error.name_bad;
    return .{ .source = source, .spec = try notice.decode(in[1 + source.len ..]) };
}

// ------------------------------------------------------------ the link's settings

/// One node this machine follows, as its administrator said: whose rows
/// here (the notices for everyone, or administrators only, which is the
/// default) and whether its critical notices stay critical (no, unless
/// said).
pub const FollowConf = struct {
    node: u64,
    everyone: bool = false,
    critical: bool = false,
};

/// Why the link service did not do what it was asked.
pub const LinkRefusal = enum(u64) {
    malformed = 1,
    node_bad,
    self,
    full,
    not_followed,
    no_buffer,
    too_big,

    pub fn text(r: LinkRefusal) []const u8 {
        return switch (r) {
            .malformed => "the request was not one the link service could read",
            .node_bad => "a node is a number from 1 to 65535",
            .self => "this node is the one asking: it has its own notices already",
            .full => "8 nodes are followed already: unfollow one first",
            .not_followed => "that node is not followed",
            .no_buffer => "the link service has no buffer from this program",
            .too_big => "the answer is larger than the program's buffer",
        };
    }
};

/// The link service's settings, owned by it and kept in its own folder
/// (`state/hublink/links.msh`), changed only by asking it: what this
/// machine exports to the nodes that follow it (its notices for
/// everyone, by default), and the nodes it follows (none, by default).
pub const LinkConf = struct {
    exported: Export = .everyone,
    follows: [max_follows]FollowConf = undefined,
    n: usize = 0,

    pub const version = 1;

    pub fn find(c: *LinkConf, node: u64) ?*FollowConf {
        for (c.follows[0..c.n]) |*f| if (f.node == node) return f;
        return null;
    }

    /// Follow `f.node`, or change how: whether it was new. `self` is this
    /// node's own number.
    pub fn follow(c: *LinkConf, f: FollowConf, self: u64) error{ node_bad, self, full }!bool {
        if (f.node == 0 or f.node > 0xffff) return error.node_bad;
        if (f.node == self) return error.self;
        if (c.find(f.node)) |have| {
            have.* = f;
            return false;
        }
        if (c.n == max_follows) return error.full;
        c.follows[c.n] = f;
        c.n += 1;
        return true;
    }

    /// Follow `node` no more: whether it was followed.
    pub fn unfollow(c: *LinkConf, node: u64) bool {
        for (c.follows[0..c.n], 0..) |*f, i| {
            if (f.node != node) continue;
            std.mem.copyForwards(FollowConf, c.follows[i .. c.n - 1], c.follows[i + 1 .. c.n]);
            c.n -= 1;
            return true;
        }
        return false;
    }

    /// The file: `{ version, export, follows: [{ node, audience, critical }] }`.
    pub fn fileValue(c: *const LinkConf, a: std.mem.Allocator) mshl.Error!mshl.Value {
        const items = try a.alloc(mshl.Value, c.n);
        for (c.follows[0..c.n], items) |f, *it| it.* = try followValue(a, f);
        return rec(a, &.{ "version", "export", "follows" }, &.{ .{ .int = version }, try str(a, @tagName(c.exported)), .{ .list = items } });
    }

    /// Read the file back, strictly: anything not as the service wrote
    /// it is refused whole, and the settings are the defaults.
    pub fn load(c: *LinkConf, v: mshl.Value) error{Invalid}!void {
        c.* = .{};
        errdefer c.* = .{};
        if (v != .record or v.record.keys.len != 3) return error.Invalid;
        if (intOf(v.record.get("version")) != version) return error.Invalid;
        c.exported = std.meta.stringToEnum(Export, strOf(v.record.get("export")) orelse return error.Invalid) orelse return error.Invalid;
        const l = v.record.get("follows") orelse return error.Invalid;
        if (l != .list or l.list.len > max_follows) return error.Invalid;
        for (l.list) |item| {
            if (item != .record or item.record.keys.len != 3) return error.Invalid;
            const node = intOf(item.record.get("node")) orelse return error.Invalid;
            const aud = std.meta.stringToEnum(Audience, strOf(item.record.get("audience")) orelse return error.Invalid) orelse return error.Invalid;
            const crit = item.record.get("critical") orelse return error.Invalid;
            if (crit != .bool or node < 1 or node > 0xffff) return error.Invalid;
            if (c.find(@intCast(node)) != null) return error.Invalid;
            c.follows[c.n] = .{ .node = @intCast(node), .everyone = aud == .everyone, .critical = crit.bool };
            c.n += 1;
        }
    }
};

/// One follow as the file and the list write it.
pub fn followValue(a: std.mem.Allocator, f: FollowConf) mshl.Error!mshl.Value {
    return rec(a, &.{ "node", "audience", "critical" }, &.{ .{ .int = @intCast(f.node) }, try str(a, if (f.everyone) "everyone" else "admins"), .{ .bool = f.critical } });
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
    try testing.expectEqual(@as(usize, 2), h.visible(.{ .kind = .watch_everyone }));
    try testing.expectEqual(@as(usize, 3), h.visible(.{ .kind = .watch_admins }));
    try testing.expectEqual(@as(usize, 3), h.visible(.{ .kind = .issuer }));
    try testing.expectEqual(@as(usize, 1), h.visible(.{ .kind = .poster, .name = "init" }));
    const everyone = try h.rowsValue(a, .{ .kind = .watch_everyone }, 0);
    try testing.expectEqual(@as(i64, 77), everyone.record.get("nonce").?.int);
    for (everyone.record.get("rows").?.list) |r| try testing.expectEqualStrings("everyone", r.record.get("audience").?.str);
    try testing.expectEqual(@as(usize, 2), everyone.record.get("live").?.list.len);
    const admins = try h.rowsValue(a, .{ .kind = .watch_admins }, 0);
    try testing.expectEqual(@as(usize, 3), admins.record.get("rows").?.list.len);
    // Above a cursor: only the newer, but every live number.
    const later = try h.rowsValue(a, .{ .kind = .watch_admins }, 2);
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
    try mshl.writeData(try h.rowsValue(a, .{ .kind = .watch_everyone }, f.serial), a, &out);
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

test "a remote end sees what this machine exports, and never a row it took from another node" {
    var h: Hub = .{ .nonce = 5 };
    _ = try h.post("net", .{ .title = "Connected", .key = "net" }, .everyone, 0, 1);
    _ = try h.post("init", .{ .title = "x stopped", .key = "fail-x" }, .admins, 0, 2);
    const remote: Viewer = .{ .kind = .remote };
    // Nothing is exported until the link service says so.
    try testing.expectEqual(@as(usize, 0), h.visible(remote));
    const before = h.serial;
    h.setExport(.everyone);
    try testing.expect(h.serial > before);
    try testing.expectEqual(@as(usize, 1), h.visible(remote));
    h.setExport(.admins);
    try testing.expectEqual(@as(usize, 2), h.visible(remote));
    // A row from node 3, relayed here: this machine's sessions see it,
    // no node that follows this one does.
    _ = h.follow(3).?;
    _ = h.relaySync(3, 41, 0, &.{});
    try testing.expect(try h.relayPost(3, 41, 1, "net", .{ .title = "Connected" }, .everyone, 9));
    try testing.expectEqual(@as(usize, 2), h.visible(remote));
    try testing.expectEqual(@as(usize, 2), h.visible(.{ .kind = .watch_everyone }));
    try testing.expectEqual(@as(usize, 1), h.visible(.{ .kind = .relay, .node = 3 }));
    // A local source's key and count are its own: node 3's `net` is not it.
    try testing.expectEqual(@as(usize, 1), h.liveOf("net"));
    try testing.expectEqual(@as(usize, 1), h.withdraw("net", "net"));
    try testing.expectEqual(@as(usize, 1), h.visible(.{ .kind = .relay, .node = 3 }));
    // Who may ask what.
    try testing.expect(endMay(.issuer, .issue_relay) and endMay(.issuer, .issue_door) and endMay(.issuer, .set_export));
    try testing.expect(!endMay(.watch_admins, .issue_relay) and !endMay(.poster, .set_export) and !endMay(.remote, .open));
    try testing.expect(endMay(.door, .open) and !endMay(.door, .rows) and !endMay(.door, .changes));
    try testing.expect(endMay(.relay, .relay_post) and !endMay(.relay, .send) and !endMay(.issuer, .relay_post));
    try testing.expect(endMay(.remote, .rows) and !endMay(.remote, .send) and !endMay(.remote, .issue));
}

/// The follower's hub as the link service reaches it, without the IPC.
const TestSink = struct {
    h: *Hub,
    node: u64,
    audience: Audience = .admins,
    /// A link that drops before the sync: every sync fails.
    drop_sync: bool = false,

    pub fn sync(s: *TestSink, nonce: u64, serial: u64, live: []const u64) ?usize {
        if (s.drop_sync) return null;
        return s.h.relaySync(s.node, nonce, serial, live);
    }
    pub fn put(s: *TestSink, nonce: u64, rseq: u64, source: []const u8, spec: Spec) PutOutcome {
        const took = s.h.relayPost(s.node, nonce, rseq, source, spec, s.audience, 0) catch |e| return .{ .refused = notice.refusalOf(e) };
        return .{ .put = took };
    }
};

/// One look by the follower at `from` (another node's hub), through its
/// remote end, written as text and read back as across the fabric.
fn pullOnce(a: std.mem.Allocator, from: *const Hub, sink: *TestSink, cursor: *Follow, trusted: bool) !Relayed {
    const since = relayBegin(sink, cursor, from.nonce, from.serial) orelse return .{};
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try from.rowsValue(a, .{ .kind = .remote }, since), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    var got: [max_rows]Incoming = undefined;
    var live: [max_rows]u64 = undefined;
    const r = readRows(try it.parseData(out.items), &got, &live) orelse return error.NotRows;
    return relayRows(sink, cursor, r.nonce, r.serial, got[0..r.nrows], live[0..r.nlive], trusted);
}

fn titled(h: *const Hub, title: []const u8) ?*const Row {
    for (h.rows[0..h.n]) |*r| if (r.title.eql(title)) return r;
    return null;
}

test "a follower: the node stamped here, critical lowered, withdraws followed, no duplicate after a drop, afresh after a restart" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Node 2 exports its notices for everyone.
    var b: Hub = .{ .nonce = nonceOf(20) };
    b.setExport(.everyone);
    _ = try b.post("battery", .{ .title = "Battery low", .body = "12% left", .icon = "battery", .key = "battery" }, .everyone, 0, 1);
    _ = try b.post("noticefab-svc", .{ .title = "Admins only", .key = "adm" }, .admins, 0, 2);
    _ = try b.post("thermal", .{ .title = "Overheating", .key = "hot", .urgency = .critical }, .everyone, 0, 3);
    // Node 1 follows it: a relay for node 2, the cursor the hub kept.
    var h: Hub = .{ .nonce = nonceOf(10) };
    var cursor = h.follow(2).?;
    try testing.expectEqual(@as(u64, 0), cursor.nonce);
    var sink: TestSink = .{ .h = &h, .node = 2 };
    const first = try pullOnce(a, &b, &sink, &cursor, false);
    try testing.expectEqual(@as(usize, 2), first.put);
    try testing.expectEqual(@as(usize, 2), h.n);
    const bat = titled(&h, "Battery low").?;
    try testing.expectEqual(@as(u64, 2), bat.node);
    try testing.expectEqualStrings("battery", bat.source.get());
    try testing.expectEqual(Audience.admins, bat.audience);
    try testing.expectEqual(@as(u64, 0), bat.expires);
    // Critical from another node is normal here, unless trusted.
    try testing.expectEqual(notice.Urgency.normal, titled(&h, "Overheating").?.urgency);
    try testing.expect(titled(&h, "Admins only") == null);
    // A session here reads them with their node.
    const rows = try h.rowsValue(a, .{ .kind = .watch_admins }, 0);
    for (rows.record.get("rows").?.list) |r| try testing.expectEqual(@as(i64, 2), r.record.get("node").?.int);
    // Nothing moved: nothing changes here.
    const serial_here = h.serial;
    _ = try pullOnce(a, &b, &sink, &cursor, false);
    try testing.expectEqual(serial_here, h.serial);
    // Withdrawn there: gone here.
    _ = b.withdraw("battery", "battery");
    const w = try pullOnce(a, &b, &sink, &cursor, false);
    try testing.expectEqual(@as(usize, 1), w.gone);
    try testing.expect(titled(&h, "Battery low") == null);
    // A link that drops after the rows were put and before the sync: the
    // cursor does not move, and the next look puts nothing twice.
    _ = try b.post("battery", .{ .title = "Battery low", .body = "9% left", .key = "battery" }, .everyone, 10_000, 4);
    _ = try b.post("jobs", .{ .title = "Backup finished" }, .everyone, 10_000, 4);
    sink.drop_sync = true;
    const dropped = try pullOnce(a, &b, &sink, &cursor, false);
    try testing.expect(dropped.lost);
    try testing.expectEqual(@as(usize, 3), h.n);
    sink.drop_sync = false;
    const again = try pullOnce(a, &b, &sink, &cursor, false);
    try testing.expectEqual(@as(usize, 0), again.put);
    try testing.expectEqual(@as(usize, 3), h.n);
    try testing.expectEqual(b.serial, cursor.serial);
    // The link service started again: the hub kept the cursor and the
    // rows, so its first look puts nothing and nothing is renumbered.
    const seq_before = titled(&h, "Backup finished").?.seq;
    var cursor2 = h.follow(2).?;
    try testing.expectEqual(cursor.nonce, cursor2.nonce);
    try testing.expectEqual(cursor.serial, cursor2.serial);
    const resumed = try pullOnce(a, &b, &sink, &cursor2, false);
    try testing.expectEqual(@as(usize, 0), resumed.put + resumed.gone);
    try testing.expectEqual(seq_before, titled(&h, "Backup finished").?.seq);
    // Trusted for critical: the administrator changed the follow, which
    // forgets and reads afresh.
    _ = h.relayForget(2);
    try testing.expectEqual(@as(usize, 0), h.n);
    var cursor3 = h.follow(2).?;
    _ = try pullOnce(a, &b, &sink, &cursor3, true);
    try testing.expectEqual(notice.Urgency.critical, titled(&h, "Overheating").?.urgency);
    // Node 2's hub started again: a new nonce, its numbers from 1 again.
    var b2: Hub = .{ .nonce = nonceOf(21) };
    b2.setExport(.everyone);
    _ = try b2.post("noticefab-svc", .{ .title = "After restart", .key = "again" }, .everyone, 0, 5);
    const fresh = try pullOnce(a, &b2, &sink, &cursor3, false);
    try testing.expectEqual(@as(usize, 1), fresh.put);
    try testing.expectEqual(@as(usize, 1), h.n);
    try testing.expect(titled(&h, "After restart") != null);
    try testing.expectEqual(b2.nonce, cursor3.nonce);
    // A put under the old start is refused, and one for a node not
    // followed has no relay to come on.
    try testing.expectError(error.stale, h.relayPost(2, b.nonce, 99, "x", .{ .title = "old" }, .everyone, 0));
    try testing.expectError(error.not_named, h.relayPost(3, 1, 1, "x", .{ .title = "never followed" }, .everyone, 0));
    // A node's share of the set.
    for (0..max_rows_per_node + 1) |i| _ = try b2.post("many", .{ .title = "n" }, .everyone, 1_000_000 * (i + 1), 0);
    const crowd = try pullOnce(a, &b2, &sink, &cursor3, false);
    try testing.expect(crowd.refused >= 2);
    try testing.expectEqual(@as(?notice.Refusal, .too_many), crowd.first_refusal);
    try testing.expectEqual(@as(usize, max_rows_per_node), h.visible(.{ .kind = .relay, .node = 2 }));
    // Unfollowed: every row of the node goes.
    try testing.expectEqual(@as(usize, max_rows_per_node), h.relayForget(2));
    try testing.expectEqual(@as(usize, 0), h.n);
    // At most eight nodes followed.
    for (2..2 + max_follows) |n| _ = h.follow(n).?;
    try testing.expectEqual(@as(?Follow, null), h.follow(99));
}

test "a relay's put round-trips; the link's settings are strict" {
    var buf: [1024]u8 = undefined;
    const n = encodePut("battery", .{ .title = "Battery low", .body = "12%", .key = "battery" }, &buf).?;
    const back = try decodePut(buf[0..n]);
    try testing.expectEqualStrings("battery", back.source);
    try testing.expectEqualStrings("Battery low", back.spec.title);
    try testing.expectError(error.malformed, decodePut(&.{}));
    try testing.expectError(error.malformed, decodePut(&.{ 30, 'a' }));
    try testing.expect(encodePut("", .{ .title = "x" }, &buf) == null);
    var c: LinkConf = .{};
    try testing.expectEqual(Export.everyone, c.exported);
    try testing.expect(try c.follow(.{ .node = 2 }, 1));
    try testing.expect(!try c.follow(.{ .node = 2, .critical = true }, 1));
    try testing.expect(c.find(2).?.critical);
    try testing.expectError(error.self, c.follow(.{ .node = 1 }, 1));
    try testing.expectError(error.node_bad, c.follow(.{ .node = 0 }, 1));
    try testing.expectError(error.node_bad, c.follow(.{ .node = 70000 }, 1));
    for (3..3 + max_follows - 1) |k| _ = try c.follow(.{ .node = k, .everyone = true }, 1);
    try testing.expectError(error.full, c.follow(.{ .node = 100 }, 1));
    try testing.expect(c.unfollow(3));
    try testing.expect(!c.unfollow(3));
    c.exported = .admins;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try c.fileValue(a), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    var r: LinkConf = .{};
    try r.load(try it.parseData(out.items));
    try testing.expectEqual(Export.admins, r.exported);
    try testing.expectEqual(c.n, r.n);
    try testing.expect(r.find(2).?.critical and !r.find(2).?.everyone);
    try testing.expect(r.find(4).?.everyone);
    try testing.expectError(error.Invalid, r.load(try it.parseData("{ version: 1, export: everyone, follows: [{ node: 2, audience: admins, critical: false }, { node: 2, audience: admins, critical: false }] }")));
    try testing.expectEqual(@as(usize, 0), r.n);
    try testing.expectError(error.Invalid, r.load(try it.parseData("{ version: 1, export: sometimes, follows: [] }")));
    try testing.expectError(error.Invalid, r.load(try it.parseData("{ version: 1, export: off, follows: [{ node: 0, audience: admins, critical: false }] }")));
}
