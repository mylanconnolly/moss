//! hublink — the machine notice hub's link to other nodes: one per
//! machine, a system unit. It does two things, both chosen by this
//! machine's administrator and kept in its own folder
//! (`state/hublink/links.msh`, lib/hub.zig `LinkConf`), changed only by
//! asking it:
//!
//! - **Follow.** For each node followed (none by default) it holds a
//!   *relay*, an end of this machine's hub (user/noticehub.zig) minted
//!   by the issuer for that one node, and, through the fabric, an end of
//!   that node's hub, opened at the door its link service published. It
//!   pulls that end as a session pulls this hub (`changes`, `rows`, a
//!   `Feed`) and puts each row on the relay; the hub stamps the node on
//!   it. The node is the one this service looked up through the fabric,
//!   whose certificate the fabric checked: nothing the other side writes
//!   names it. A critical row is lowered to normal unless the follow says
//!   that node may be critical here (lib/hub.zig `relayUrgency`); a
//!   machine notice carries no buttons or progress, so nothing else is
//!   lost. The cursor is kept by the hub, beside the rows, so a dropped
//!   link or a start of this service goes on where it was; a new start
//!   of the other hub reads afresh (`relayBegin`, `relayRows`).
//!
//! - **Export.** It mints the hub's door and publishes it to the pool as
//!   `noticehub`, and tells the hub what the nodes that follow this one
//!   may read: the notices for everyone (the default), for administrators
//!   too, or nothing. The door hands each follower an end of its own, so
//!   two followers never share a buffer; the hub refuses them all while
//!   nothing is exported, at once, whatever they hold.
//!
//! Who may ask: whoever holds this unit's channel, which init hands out
//! by name to holders of the machine's init (`connect_named`): the serial
//! console, an administrator's session, a system unit given its init.
//! The commands are `hub-follow`, `hub-unfollow`, `hub-follows` and
//! `hub-export` (user/noticecmds.zig).
//!
//! What it logs: nodes, counts, cursors, states, never a notice's text.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");
const hubclient = @import("hubclient.zig");
const mosslib = @import("mosslib");
const notice = mosslib.notice;
const hub = mosslib.hub;
const mshl = mosslib.mshl;

comptime {
    asm (usys.imageHeader("hublink"));
}

pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var log_h: u64 = 0;
var chan: u64 = 0;
var self_node: u64 = 1;

fn logf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&b, fmt, args) catch "hublink: (line too long)");
}

fn warnf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&b, fmt, args) catch "hublink: (line too long)");
}

/// The name the door is published under in the pool.
const pool_name = "noticehub";

// ------------------------------------------------------------ settings

var conf: hub.LinkConf = .{};
var view: u64 = 0;
var vbuf: [*]u8 = undefined;
const links_name = "links.msh";
const links_tmp = "links.tmp";
const links_bad = "links.bad";
var conf_dirty = false;
var save_failed = false;

var arena_mem: [384 << 10]u8 = undefined;
var arena: std.heap.FixedBufferAllocator = undefined;

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

fn loadConf() void {
    if (fsc.fsStat(view, vbuf, links_tmp) != null) {
        if (fsc.fsStat(view, vbuf, links_name) == null) {
            _ = fsc.fsRename(view, vbuf, links_tmp, links_name);
        } else _ = fsc.fsDelete(view, vbuf, links_tmp);
    }
    var small: [8 << 10]u8 = undefined;
    const text = fsc.readWhole(view, vbuf, links_name, &small) orelse {
        if (fsc.fsStat(view, vbuf, links_name) != null) {
            warnf("hublink: the settings in state/hublink are too large to be this service's; the defaults hold (kept as {s})", .{links_bad});
            putAside();
        }
        return;
    };
    arena.reset();
    var it = mshl.Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = undefined, .call = noHost });
    const v = it.parseData(text) catch {
        warnf("hublink: the settings in state/hublink are not data this service wrote; the defaults hold (kept as {s})", .{links_bad});
        putAside();
        return;
    };
    conf.load(v) catch {
        warnf("hublink: the settings in state/hublink are not as this service keeps them; the defaults hold (kept as {s})", .{links_bad});
        putAside();
        return;
    };
}

fn putAside() void {
    _ = fsc.fsDelete(view, vbuf, links_bad);
    _ = fsc.fsRename(view, vbuf, links_name, links_bad);
}

/// Write the settings beside the old ones and put them in their place.
fn saveConf() void {
    conf_dirty = false;
    if (view == 0) return;
    arena.reset();
    const a = arena.allocator();
    const why: ?[]const u8 = blk: {
        const v = conf.fileValue(a) catch break :blk "out of memory";
        var out: std.ArrayList(u8) = .empty;
        mshl.writeData(v, a, &out) catch break :blk "out of memory";
        out.append(a, '\n') catch break :blk "out of memory";
        const fd = switch (fsc.fsOpen(view, vbuf, links_tmp, 1)) {
            .fd => |f| f,
            .err => |e| break :blk @tagName(e),
        };
        const ok = fsc.fsTruncate(view, fd, 0);
        var off: usize = 0;
        while (ok and off < out.items.len) {
            const n = @min(out.items.len - off, shared.fs_max_io);
            switch (fsc.fsWriteAtR(view, vbuf, fd, off, out.items[off .. off + n])) {
                .ok => off += n,
                .err => |e| {
                    fsc.fsClose(view, fd);
                    break :blk @tagName(e);
                },
            }
        }
        fsc.fsClose(view, fd);
        if (!ok) break :blk "truncate";
        _ = fsc.fsDelete(view, vbuf, links_name);
        if (!fsc.fsRename(view, vbuf, links_tmp, links_name)) break :blk "rename";
        break :blk null;
    };
    if (why) |w| {
        if (!save_failed) warnf("hublink: the settings could not be written ({s}); they hold until this service stops, and are tried again at the next change", .{w});
        save_failed = true;
        return;
    }
    if (save_failed) logf("hublink: the settings are written again", .{});
    save_failed = false;
    logf("hublink: settings written: exporting {s}, following {d}", .{ @tagName(conf.exported), conf.n });
}

// ------------------------------------------------------------ the hub

/// The hub's issuer end (`{ tag: hubwatch, unit: noticehub, control:
/// true }`), and this unit's init, which introduces this unit to the hub
/// again after the hub was started again.
var issuer: u64 = 0;
var init_chan: u64 = 0;
var fab: u64 = 0;
/// Whether the hub was told the export and the door published since the
/// issuer end was last had.
var exported_ok = false;

fn issuerGone() void {
    if (issuer != 0) _ = usys.capDrop(issuer);
    issuer = 0;
    exported_ok = false;
    // Every relay was an end of the hub that went: mint them again.
    for (&links) |*l| if (l.used) l.relay.reset();
}

/// The issuer end, asked for again of init when the hub was started
/// again. Init starts the hub if it is stopped.
fn issuerEnd() bool {
    if (issuer != 0) return true;
    if (init_chan == 0) return false;
    switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, init_chan, .{ .reintroduce = .{ .tag = @intFromEnum(shared.CapTag.hubwatch), .index = 0 } }, 0)) {
        .ok => |ok| {
            if (ok.rep != .connected or ok.cap == 0) {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                return false;
            }
            issuer = ok.cap;
            logf("hublink: the notice hub was started again; introduced to it again", .{});
            return true;
        },
        .err => return false,
    }
}

/// Tell the hub what is exported and publish its door: at the start,
/// after the hub was started again, and when the export changes.
fn exportNow() void {
    if (!issuerEnd()) return;
    switch (usys.callTyped(shared.HubReq, shared.HubResp, issuer, .{ .set_export = .{ .mode = @intFromEnum(conf.exported) } }, 0)) {
        .ok => |rep| if (rep != .done) return,
        .err => return issuerGone(),
    }
    if (exported_ok) return;
    if (fab == 0) {
        exported_ok = true;
        return;
    }
    const door = switch (usys.callTypedCap(shared.HubReq, shared.HubResp, issuer, .issue_door, 0)) {
        .ok => |ok| if (ok.rep == .issued and ok.cap != 0) ok.cap else return,
        .err => return issuerGone(),
    };
    const w = shared.strToWords(pool_name);
    const published = switch (usys.callTyped(shared.FabReq, shared.FabResp, fab, .{ .publish = .{ .a = w[0], .b = w[1] } }, door)) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
    _ = usys.capDrop(door);
    if (!published) {
        warnf("hublink: the fabric would not publish the hub's door; tried again in a while", .{});
        return;
    }
    exported_ok = true;
    logf("hublink: the hub's door published to the pool (exporting {s})", .{@tagName(conf.exported)});
}

// ------------------------------------------------------------ the links

const State = enum { connecting, connected, unreachable_, refused };

fn stateWord(s: State) []const u8 {
    return switch (s) {
        .connecting => "connecting",
        .connected => "connected",
        .unreachable_ => "unreachable",
        .refused => "refused",
    };
}

const Link = struct {
    used: bool = false,
    conf: hub.FollowConf = .{ .node = 0 },
    /// This hub's relay for the node, and the cursor it keeps for it.
    relay: hubclient.End = .{ .pages = 2 },
    cursor: hub.Follow = .{},
    /// The other node's hub, through the fabric: an end its door opened.
    remote: hubclient.End = .{ .pages = shared.fab_bulk_pages },
    state: State = .connecting,
    err: notice.Str(96) = .{},
    /// The live rows the other hub showed this one at the last look.
    live: u64 = 0,
    next_try_ms: u64 = 0,
};
var links: [hub.max_follows]Link = @splat(.{});

fn linkOf(node: u64) ?*Link {
    for (&links) |*l| if (l.used and l.conf.node == node) return l;
    return null;
}

/// Say what went wrong with a link, once for each new thing.
fn trouble(l: *Link, s: State, comptime fmt: []const u8, args: anytype) void {
    var b: [96]u8 = undefined;
    const text = std.fmt.bufPrint(&b, fmt, args) catch "(too long to say)";
    const same = l.state == s and l.err.eql(text);
    l.state = s;
    l.err.set(text);
    if (!same) logf("hublink: node {d}: {s}: {s}", .{ l.conf.node, stateWord(s), text });
}

fn dropRemote(l: *Link) void {
    l.remote.reset();
    l.remote.pages = shared.fab_bulk_pages;
}

/// The relay for `l`'s node: minted by the issuer, with the cursor the
/// hub kept for that node.
fn relayEnd(l: *Link) bool {
    if (l.relay.chan != 0) return true;
    if (!issuerEnd()) return false;
    switch (usys.callTypedCap(shared.HubReq, shared.HubResp, issuer, .{ .issue_relay = .{ .node = l.conf.node, .admins = @intFromBool(!l.conf.everyone) } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .relay => |c| {
                if (ok.cap == 0) return false;
                l.relay = .{ .chan = ok.cap, .pages = 2 };
                l.cursor = .{ .node = l.conf.node, .nonce = c.nonce, .serial = c.serial };
                return true;
            },
            else => {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                trouble(l, .connecting, "this machine's hub would not take another node's rows", .{});
                return false;
            },
        },
        .err => {
            issuerGone();
            return false;
        },
    }
}

/// An end of `l`'s node's hub: looked up in the pool through the fabric
/// (the fabric checked that node's certificate; the node is the one
/// asked for), and opened at its door.
fn remoteEnd(l: *Link, now: u64) bool {
    if (l.remote.chan != 0) return true;
    if (now < l.next_try_ms) return false;
    l.next_try_ms = now + retry_ms;
    if (fab == 0) {
        trouble(l, .unreachable_, "this machine has no fabric", .{});
        return false;
    }
    const w = shared.strToWords(pool_name);
    const door = switch (usys.callTypedCap(shared.FabReq, shared.FabResp, fab, .{ .lookup = .{ .node = l.conf.node, .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| switch (ok.rep) {
            .found => if (ok.cap != 0) ok.cap else {
                trouble(l, .unreachable_, "the fabric found no door", .{});
                return false;
            },
            .fab_err => |e| {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                const why = std.enums.fromInt(shared.FabErr, e.code) orelse .refused;
                trouble(l, .unreachable_, "the fabric could not reach its hub ({s})", .{@tagName(why)});
                return false;
            },
            else => {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                trouble(l, .unreachable_, "the fabric gave an answer this service does not know", .{});
                return false;
            },
        },
        .err => {
            trouble(l, .unreachable_, "the fabric did not answer", .{});
            return false;
        },
    };
    defer _ = usys.capDrop(door);
    switch (usys.callTypedCap(shared.HubReq, shared.HubResp, door, .open, 0)) {
        .ok => |ok| switch (ok.rep) {
            .issued => {
                if (ok.cap == 0) return false;
                l.remote = .{ .chan = ok.cap, .pages = shared.fab_bulk_pages };
                return true;
            },
            .refused => |r| {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                refused(l, r.why);
                return false;
            },
            else => {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                return false;
            },
        },
        .err => {
            trouble(l, .unreachable_, "its door did not answer (its hub may be starting again)", .{});
            return false;
        },
    }
}

/// The relay end, as lib/hub.zig's `relayBegin` and `relayRows` reach
/// this machine's hub.
const RelaySink = struct {
    e: *hubclient.End,

    pub fn put(s: RelaySink, nonce: u64, rseq: u64, source: []const u8, spec: hub.Spec) hub.PutOutcome {
        const buf = s.e.bufOf() orelse return .gone;
        const len = hub.encodePut(source, spec, buf) orelse return .{ .refused = .too_big };
        const rep = s.e.ask(.{ .relay_post = .{ .len = len, .rseq = rseq, .nonce = nonce } }) orelse return .gone;
        return switch (rep) {
            .posted => |p| .{ .put = p.replaced != 0 },
            .refused => |r| .{ .refused = std.enums.fromInt(notice.Refusal, r.why) orelse .malformed },
            else => .{ .refused = .malformed },
        };
    }

    pub fn sync(s: RelaySink, nonce: u64, serial: u64, live: []const u64) ?usize {
        const buf = s.e.bufOf() orelse return null;
        const n = @min(live.len, buf.len / 8);
        for (live[0..n], 0..) |q, i| std.mem.writeInt(u64, buf[i * 8 ..][0..8], q, .little);
        const rep = s.e.ask(.{ .relay_sync = .{ .nonce = nonce, .serial = serial, .n = n } }) orelse return null;
        return switch (rep) {
            .done => |d| d.n,
            else => 0,
        };
    }
};

/// The other node's hub refused: it shares nothing now (`not_exported`).
/// Its rows leave this hub, and the cursor starts again from 0, so what
/// it shares again is read whole. Its last word is not kept as if it
/// still stood.
fn refused(l: *Link, why_word: u64) void {
    const why: notice.Refusal = std.enums.fromInt(notice.Refusal, why_word) orelse .malformed;
    trouble(l, .refused, "{s}", .{why.text()});
    if (l.relay.chan == 0 or l.cursor.nonce == 0) return;
    const sink: RelaySink = .{ .e = &l.relay };
    const gone = sink.sync(l.cursor.nonce, 0, &.{}) orelse {
        l.relay.reset();
        return;
    };
    l.cursor.serial = 0;
    if (gone > 0) logf("hublink: node {d} shares nothing now; its {d} rows here went", .{ l.conf.node, gone });
}

var incoming: [hub.max_rows]hub.Incoming = undefined;
var live_seqs: [hub.max_rows]u64 = undefined;

/// One look at `l`'s node: what changed there since the cursor, and the
/// rows above it, put here.
fn pull(l: *Link, now: u64) void {
    if (!relayEnd(l)) return;
    if (!remoteEnd(l, now)) return;
    const st = l.remote.ask(.{ .changes = .{ .since = l.cursor.serial } }) orelse {
        dropRemote(l);
        l.next_try_ms = now + retry_ms;
        trouble(l, .unreachable_, "the link dropped; trying again", .{});
        return;
    };
    const s = switch (st) {
        .state => |x| x,
        .refused => |r| {
            refused(l, r.why);
            // Its export may open again: look again in a while.
            dropRemote(l);
            l.next_try_ms = now + retry_ms;
            return;
        },
        else => return,
    };
    if (l.state != .connected) {
        l.state = .connected;
        l.err = .{};
        logf("hublink: node {d}: connected (its hub {x}, cursor {d})", .{ l.conf.node, s.nonce, l.cursor.serial });
    }
    l.live = s.live;
    const sink: RelaySink = .{ .e = &l.relay };
    const was_nonce = l.cursor.nonce;
    const since = hub.relayBegin(sink, &l.cursor, s.nonce, s.serial) orelse {
        // Nothing moved, or this machine's hub went (the relay with it).
        if (l.cursor.nonce == was_nonce and s.nonce != was_nonce) l.relay.reset();
        return;
    };
    if (was_nonce != 0 and was_nonce != s.nonce) logf("hublink: node {d}: its hub started again; its rows here dropped, reading afresh", .{l.conf.node});
    if (l.remote.bufOf() == null) {
        dropRemote(l);
        l.next_try_ms = now + retry_ms;
        trouble(l, .unreachable_, "its hub would not take this service's buffer; trying again", .{});
        return;
    }
    const buf = l.remote.buf.?;
    const text = switch (l.remote.ask(.{ .rows = .{ .since = since } }) orelse {
        dropRemote(l);
        l.next_try_ms = now + retry_ms;
        trouble(l, .unreachable_, "the link dropped while reading; trying again", .{});
        return;
    }) {
        .data => |d| if (d.len <= buf.len) buf[0..d.len] else return,
        .refused => |r| {
            const why: notice.Refusal = std.enums.fromInt(notice.Refusal, r.why) orelse .malformed;
            if (why == .not_exported) return refused(l, r.why);
            // `too_big`: more than the fabric's buffer holds at once.
            trouble(l, .connected, "its hub's answer did not fit ({s})", .{why.text()});
            return;
        },
        else => return,
    };
    arena.reset();
    var it = mshl.Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = undefined, .call = noHost });
    const v = it.parseData(text) catch {
        trouble(l, .connected, "its hub's answer was not data", .{});
        return;
    };
    const got = hub.readRows(v, &incoming, &live_seqs) orelse {
        trouble(l, .connected, "its hub's answer was not rows", .{});
        return;
    };
    const done = hub.relayRows(sink, &l.cursor, got.nonce, got.serial, incoming[0..got.nrows], live_seqs[0..got.nlive], l.conf.critical);
    if (done.lost) {
        l.relay.reset();
        return;
    }
    if (done.refused > 0) logf("hublink: node {d}: this hub refused {d} of its rows ({s})", .{ l.conf.node, done.refused, refusalText(done.first_refusal) });
    if (done.put > 0 or done.gone > 0) logf("hublink: node {d}: {d} put, {d} went, cursor {d}", .{ l.conf.node, done.put, done.gone, l.cursor.serial });
}

fn refusalText(r: ?notice.Refusal) []const u8 {
    const x: notice.Refusal = r orelse .malformed;
    return x.text();
}

/// Follow `l`'s node no more: its rows leave this hub with its cursor.
fn forget(l: *Link) void {
    if (relayEnd(l)) _ = l.relay.ask(.relay_forget);
    l.relay.reset();
    dropRemote(l);
}

fn startLink(f: hub.FollowConf) ?*Link {
    for (&links) |*l| if (!l.used) {
        l.* = .{ .used = true, .conf = f };
        return l;
    };
    return null;
}

// ------------------------------------------------------------ requests

const retry_ms = 2000;
var cur_token: u64 = 0;

fn reply(rep: shared.HubLinkResp) void {
    _ = usys.replyTypedTo(shared.HubLinkResp, chan, rep, 0, cur_token);
}

fn refuse(r: hub.LinkRefusal) void {
    reply(.{ .refused = .{ .why = @intFromEnum(r) } });
}

fn listValue(a: std.mem.Allocator) mshl.Error!mshl.Value {
    const items = try a.alloc(mshl.Value, conf.n);
    for (conf.follows[0..conf.n], items) |f, *it| {
        const l = linkOf(f.node);
        const st: State = if (l) |x| x.state else .connecting;
        const keys = [_][]const u8{ "node", "audience", "critical", "state", "nonce", "serial", "live", "error" };
        const vals = [_]mshl.Value{
            .{ .int = @intCast(f.node) },
            .{ .str = try a.dupe(u8, if (f.everyone) "everyone" else "admins") },
            .{ .bool = f.critical },
            .{ .str = try a.dupe(u8, stateWord(st)) },
            .{ .int = @intCast(if (l) |x| x.cursor.nonce else 0) },
            .{ .int = @intCast(if (l) |x| x.cursor.serial else 0) },
            .{ .int = @intCast(if (l) |x| x.live else 0) },
            .{ .str = try a.dupe(u8, if (l) |x| x.err.get() else "") },
        };
        it.* = .{ .record = .{ .keys = try a.dupe([]const u8, &keys), .vals = try a.dupe(mshl.Value, &vals) } };
    }
    const keys = [_][]const u8{ "node", "export", "follows" };
    const vals = [_]mshl.Value{ .{ .int = @intCast(self_node) }, .{ .str = try a.dupe(u8, @tagName(conf.exported)) }, .{ .list = items } };
    return .{ .record = .{ .keys = try a.dupe([]const u8, &keys), .vals = try a.dupe(mshl.Value, &vals) } };
}

fn serve(r: usys.IpcResult) void {
    cur_token = r.token;
    const req = shared.decodeMsg(shared.HubLinkReq, r.data) orelse {
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        return refuse(.malformed);
    };
    if (req != .list and r.cap != 0) _ = usys.capDrop(r.cap);
    switch (req) {
        .follow => |q| {
            const f: hub.FollowConf = .{ .node = q.node, .everyone = q.flags & 1 != 0, .critical = q.flags & 2 != 0 };
            const before: ?hub.FollowConf = if (conf.find(q.node)) |x| x.* else null;
            const new = conf.follow(f, self_node) catch |e| return refuse(switch (e) {
                error.node_bad => .node_bad,
                error.self => .self,
                error.full => .full,
            });
            reply(.{ .done = .{ .n = @intFromBool(new) } });
            if (new) {
                _ = startLink(f);
            } else if (before) |b| {
                if (b.everyone != f.everyone or b.critical != f.critical) {
                    // Changed how: its rows here go and are read afresh,
                    // with the new audience and urgency.
                    if (linkOf(q.node)) |l| {
                        forget(l);
                        l.* = .{ .used = true, .conf = f };
                    }
                }
            }
            logf("hublink: following node {d} (rows for {s}, critical {s}){s}", .{ q.node, if (f.everyone) "everyone" else "administrators", if (f.critical) "kept" else "lowered to normal", if (new) "" else ", changed" });
            conf_dirty = true;
        },
        .unfollow => |q| {
            if (!conf.unfollow(q.node)) return refuse(.not_followed);
            if (linkOf(q.node)) |l| {
                forget(l);
                l.* = .{};
            }
            reply(.{ .done = .{ .n = 1 } });
            logf("hublink: following node {d} no more", .{q.node});
            conf_dirty = true;
        },
        .list => {
            if (r.cap == 0) return refuse(.no_buffer);
            const m = usys.shmMap(r.cap);
            _ = usys.capDrop(r.cap);
            if (m.err != .ok) return refuse(.no_buffer);
            defer _ = usys.shmUnmap(m.data[0]);
            const buf = @as([*]u8, @ptrFromInt(m.data[0]))[0 .. m.data[1] * 4096];
            arena.reset();
            const v = listValue(arena.allocator()) catch return refuse(.too_big);
            var out: std.ArrayList(u8) = .empty;
            mshl.writeData(v, arena.allocator(), &out) catch return refuse(.too_big);
            if (out.items.len > buf.len) return refuse(.too_big);
            @memcpy(buf[0..out.items.len], out.items);
            reply(.{ .data = .{ .len = out.items.len } });
        },
        .set_export => |q| {
            if (q.mode == 3) return reply(.{ .done = .{ .n = @intFromEnum(conf.exported) } });
            const mode = std.enums.fromInt(hub.Export, q.mode) orelse return refuse(.malformed);
            const changed = mode != conf.exported;
            conf.exported = mode;
            exportNow();
            reply(.{ .done = .{ .n = @intFromEnum(conf.exported) } });
            if (changed) {
                logf("hublink: exporting {s} (asked)", .{@tagName(mode)});
                conf_dirty = true;
            }
        },
    }
}

// ------------------------------------------------------------ main

const bit_tick: u64 = 1;
/// A look at every followed node, and at the hub's issuer end.
const tick_ms = 500;

export fn umain(lh: u64, chan_h: u64, arg: u64, _: u64, _: u64) callconv(.c) noreturn {
    log_h = lh;
    chan = chan_h;
    self_node = if (arg >> 8 != 0) arg >> 8 else 1;
    arena = std.heap.FixedBufferAllocator.init(&arena_mem);
    const setup = boot.take(chan_h);
    issuer = setup.cap(.hubwatch);
    init_chan = setup.cap(.init);
    fab = setup.cap(.fabric);
    if (issuer == 0) warnf("hublink: no end of the machine's notice hub; nothing to follow into or export", .{});
    if (fab == 0) warnf("hublink: no fabric; no node can be followed, and nothing is exported", .{});
    if (setup.has(.view)) {
        view = setup.cap(.view);
        vbuf = @ptrFromInt(fsc.attachBuf(view).va);
        loadConf();
    } else warnf("hublink: no folder for its settings; what is followed and exported lasts until this service stops", .{});
    for (conf.follows[0..conf.n]) |f| _ = startLink(f);
    exportNow();
    logf("hublink: up (node {d}; exporting {s}; following {d})", .{ self_node, @tagName(conf.exported), conf.n });
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(190);
    const notif = n.data[0];
    if (usys.notifyBind(notif) != .ok) usys.exit(191);
    if (usys.timerArm(notif, usys.msToTicks(tick_ms), bit_tick) != .ok) usys.exit(192);
    while (true) {
        const r = usys.recvMsg(chan_h);
        switch (r.err) {
            .interrupted => {
                _ = usys.notifyWait(notif);
                // The hub started again? Its issuer end answers or not.
                if (issuer != 0) switch (usys.callTyped(shared.HubReq, shared.HubResp, issuer, .{ .changes = .{ .since = 0 } }, 0)) {
                    .ok => {},
                    .err => issuerGone(),
                };
                if (!exported_ok) exportNow();
                const now = usys.nowMs();
                for (&links) |*l| if (l.used) pull(l, now);
                if (conf_dirty) saveConf();
            },
            .peer_dead => usys.exit(0),
            .busy => usys.sleepMs(10),
            .ok => serve(r),
            else => {},
        }
    }
}
