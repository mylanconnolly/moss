//! noticehub — the machine's notice hub: one per machine, a system
//! unit. System services post the facts they own (a network joined or
//! lost, a unit that failed, the processor's heat) as machine notices;
//! each graphical session's notice service subscribes and pulls them
//! into the user's list. lib/hub.zig is the set and its limits.
//!
//! Who posted is never the poster's word. The unit file says `named:
//! true`, so init holds this channel alone and introduces each unit a
//! unit file gives `{ tag: hubpost, unit: noticehub }` to by the unit's
//! name (`IntroReq.introduce`); this hub mints an end for that name and
//! stamps it on every notice that comes on it. Init posts as `init`,
//! introducing itself the same way. Badge 0 is init's channel.
//!
//! Subscribe, not push: this hub holds no capability into any session.
//! The issuer end (`{ tag: hubwatch, unit: noticehub, control: true }`,
//! the session manager's) mints read-only subscriptions, each for one
//! audience; the manager hands each session the one its user's record
//! says (an administrator's sees the notices for administrators too),
//! and the session's notice service asks `changes` and `rows` with its
//! cursor on its own tick. The audience is the badge's, which nothing a
//! session says can change.
//!
//! A cursor belongs to one start of this hub: each start draws a new
//! nonce, and a subscriber that sees another drops its machine notices
//! and reads afresh (lib/hub.zig `Feed`). If this hub is started again,
//! every end of the old one is dead: a session's service asks the
//! manager for a new subscription, and the manager asks init for its
//! issuer end again (`InitRequest.reintroduce`).
//!
//! What it logs: sequence numbers, who posted, the audience, sizes.
//! Never a title or a body.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const mosslib = @import("mosslib");
const notice = mosslib.notice;
const hub = mosslib.hub;
const mshl = mosslib.mshl;

comptime {
    asm (usys.imageHeader("noticehub"));
}

pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var log_h: u64 = 0;
var chan: u64 = 0;

fn logf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&b, fmt, args) catch "noticehub: (line too long)");
}

fn warnf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&b, fmt, args) catch "noticehub: (line too long)");
}

// ------------------------------------------------------------ the ends

const Conn = struct {
    used: bool = false,
    badge: u64 = 0,
    /// The unit init introduced it as (a poster's or the issuer's); for
    /// a subscription, the issuer's name, for the log.
    name: notice.Str(notice.max_name) = .{},
    kind: hub.EndKind = .poster,
    buf_va: u64 = 0,
    buf_len: usize = 0,
};
var conns: [hub.max_ends]Conn = @splat(.{});
var next_badge: u64 = 1;
/// The rows at their largest (64 of them, each with a 400-byte body)
/// fit in 16 pages with room to spare.
const max_buf_pages = 16;

fn connOf(badge: u64) ?*Conn {
    if (badge == 0) return null;
    for (&conns) |*c| if (c.used and c.badge == badge) return c;
    return null;
}

fn freeSlot() ?*Conn {
    for (&conns) |*c| if (!c.used) return c;
    return null;
}

/// Mint an end of this channel for `name`, of `kind`. Our copy of the
/// cap is the caller's to hand over and drop.
fn mint(name: []const u8, kind: hub.EndKind) ?u64 {
    const slot = freeSlot() orelse {
        warnf("noticehub: no room for another end; {s}'s is refused", .{name});
        return null;
    };
    next_badge += 1;
    const minted = usys.chanMint(chan, next_badge);
    if (minted.err != .ok) return null;
    slot.* = .{ .used = true, .badge = next_badge, .kind = kind };
    slot.name.set(name);
    return minted.data[1];
}

fn introduce(name: []const u8, kind: hub.EndKind) void {
    if (name.len == 0) return introReply(.refused, 0);
    const cap = mint(name, kind) orelse return introReply(.refused, 0);
    introReply(.introduced, cap);
    _ = usys.capDrop(cap);
    logf("noticehub: {s} introduced ({s})", .{ name, @tagName(kind) });
}

fn connGone(badge: u64) void {
    const c = connOf(badge) orelse return;
    if (c.buf_va != 0) _ = usys.shmUnmap(c.buf_va);
    c.* = .{};
}

// ------------------------------------------------------------ requests

var state: hub.Hub = .{};
var cur_token: u64 = 0;
var arena_mem: [256 << 10]u8 = undefined;
var arena: std.heap.FixedBufferAllocator = undefined;

fn wallMs() u64 {
    return usys.wallMs() orelse usys.nowMs();
}

fn reply(rep: shared.HubResp) void {
    _ = usys.replyTypedTo(shared.HubResp, chan, rep, 0, cur_token);
}

fn introReply(rep: shared.IntroResp, cap: u64) void {
    _ = usys.replyTypedTo(shared.IntroResp, chan, rep, cap, cur_token);
}

fn refuse(r: notice.Refusal) void {
    reply(.{ .refused = .{ .why = @intFromEnum(r) } });
}

fn bufOf(c: *const Conn) ?[]u8 {
    if (c.buf_va == 0) return null;
    return @as([*]u8, @ptrFromInt(c.buf_va))[0..c.buf_len];
}

fn serve(r: usys.IpcResult) void {
    cur_token = r.token;
    if (r.badge == 0) {
        // Init's channel: an introduction, or nothing.
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        const req = shared.decodeMsg(shared.IntroReq, r.data) orelse return introReply(.refused, 0);
        var nb: [24]u8 = undefined;
        switch (req) {
            .introduce => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), .poster),
            .introduce_control => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), .issuer),
            // There is no preferences end here.
            .introduce_prefs => introReply(.refused, 0),
        }
        return;
    }
    const c = connOf(r.badge) orelse {
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        return refuse(.not_named);
    };
    const req = shared.decodeMsg(shared.HubReq, r.data) orelse {
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        return refuse(.malformed);
    };
    if (req != .attach_buf and r.cap != 0) _ = usys.capDrop(r.cap);
    const op = std.meta.stringToEnum(hub.Op, @tagName(req)) orelse return refuse(.malformed);
    if (!hub.endMay(c.kind, op)) {
        logf("noticehub: {s}'s {s} end asked for {s}: refused", .{ c.name.get(), @tagName(c.kind), @tagName(req) });
        return refuse(.not_yours);
    }
    arena.reset();
    switch (req) {
        .attach_buf => {
            if (r.cap == 0) return refuse(.no_buffer);
            const m = usys.shmMap(r.cap);
            _ = usys.capDrop(r.cap);
            if (m.err != .ok) return refuse(.no_buffer);
            if (m.data[1] > max_buf_pages) {
                _ = usys.shmUnmap(m.data[0]);
                return refuse(.too_big);
            }
            if (c.buf_va != 0) _ = usys.shmUnmap(c.buf_va);
            c.buf_va = m.data[0];
            c.buf_len = m.data[1] * 4096;
            reply(.{ .done = .{ .n = 0 } });
        },
        .send => |q| {
            const buf = bufOf(c) orelse return refuse(.no_buffer);
            if (q.len > buf.len) return refuse(.malformed);
            if (q.audience > 1) return refuse(.malformed);
            const audience: hub.Audience = @enumFromInt(@as(u8, @intCast(q.audience)));
            const spec = notice.decode(buf[0..q.len]) catch |e| return refuse(notice.refusalOf(e));
            const p = state.post(c.name.get(), spec, audience, usys.nowMs(), wallMs()) catch |e| {
                const why = notice.refusalOf(e);
                logf("noticehub: refused a notice from {s}: {s}", .{ c.name.get(), @tagName(why) });
                return refuse(why);
            };
            reply(.{ .posted = .{ .seq = p.seq, .replaced = @intFromBool(p.replaced) } });
            logf("noticehub: #{d} from {s} ({s}, {s}{s}; title {d} bytes, body {d})", .{ p.seq, c.name.get(), @tagName(audience), @tagName(spec.urgency), if (p.replaced) ", replacing" else "", spec.title.len, spec.body.len });
        },
        .withdraw => |q| {
            const buf = bufOf(c) orelse return refuse(.no_buffer);
            if (q.key_len == 0 or q.key_len > @min(buf.len, notice.max_key)) return refuse(.key_long);
            var kb: [notice.max_key]u8 = undefined;
            @memcpy(kb[0..q.key_len], buf[0..q.key_len]);
            const n = state.withdraw(c.name.get(), kb[0..q.key_len]);
            reply(.{ .done = .{ .n = n } });
            if (n > 0) logf("noticehub: {s} withdrew its {s} notice", .{ c.name.get(), kb[0..q.key_len] });
        },
        .changes => reply(.{ .state = .{ .nonce = state.nonce, .serial = state.serial, .live = state.visible(c.kind, c.name.get()) } }),
        .rows => |q| {
            const buf = bufOf(c) orelse return refuse(.no_buffer);
            const v = state.rowsValue(arena.allocator(), c.kind, c.name.get(), q.since) catch return refuse(.too_big);
            var out: std.ArrayList(u8) = .empty;
            mshl.writeData(v, arena.allocator(), &out) catch return refuse(.too_big);
            if (out.items.len > buf.len) return refuse(.too_big);
            @memcpy(buf[0..out.items.len], out.items);
            reply(.{ .data = .{ .len = out.items.len } });
        },
        .issue => |q| {
            const kind: hub.EndKind = if (q.admins != 0) .watch_admins else .watch_everyone;
            const cap = mint(c.name.get(), kind) orelse return refuse(.busy);
            _ = usys.replyTypedTo(shared.HubResp, chan, .issued, cap, cur_token);
            _ = usys.capDrop(cap);
            logf("noticehub: a subscription for {s} issued (by {s})", .{ if (q.admins != 0) "administrators" else "everyone", c.name.get() });
        },
    }
}

// ------------------------------------------------------------ main

const bit_tick: u64 = 1;
/// The tick: rows whose time has come go.
const tick_ms = 1000;

/// This start's nonce: random bytes when the pool is seeded, else the
/// clocks (the cycle counter at this moment differs from any other
/// start's). It needs to be different, not secret.
fn drawNonce() u64 {
    var b: [8]u8 = undefined;
    var seed: u64 = usys.cycles() ^ (wallMs() << 20);
    if (usys.getrandom(&b) == .ok) seed ^= std.mem.readInt(u64, &b, .little);
    return hub.nonceOf(seed);
}

export fn umain(lh: u64, chan_h: u64, _: u64, _: u64, _: u64) callconv(.c) noreturn {
    log_h = lh;
    chan = chan_h;
    arena = std.heap.FixedBufferAllocator.init(&arena_mem);
    _ = boot.take(chan_h);
    state.nonce = drawNonce();
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(190);
    const notif = n.data[0];
    if (usys.notifyBind(notif) != .ok) usys.exit(191);
    if (usys.timerArm(notif, usys.msToTicks(tick_ms), bit_tick) != .ok) usys.exit(192);
    logf("noticehub: up", .{});
    while (true) {
        const r = usys.recvMsg(chan_h);
        switch (r.err) {
            .interrupted => {
                _ = usys.notifyWait(notif);
                const gone = state.expire(wallMs());
                if (gone > 0) logf("noticehub: {d} went by their time", .{gone});
            },
            .peer_dead => usys.exit(0),
            .client_dead => connGone(r.badge),
            .busy => usys.sleepMs(10),
            .ok => serve(r),
            else => {},
        }
    }
}
