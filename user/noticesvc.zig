//! noticesvc — the session's notice service: one per signed-in
//! graphical session, started by the session's init the first time a
//! unit file gives it, and gone with the session.
//!
//! It owns the user's list of notices (lib/notice.zig is the list and
//! its limits), says which program posted each, holds a poster's wait
//! for an answer until the user gives one, and keeps the list in the
//! user's home (`state/notices/history.msh`, the one folder it is
//! given) so it is there at the next sign-in.
//!
//! Who posted a notice is never the poster's word. The unit file says
//! `named: true`, so the session's init holds this service's channel
//! alone and, when a unit file gives the service to unit X, asks it on
//! that channel (`IntroReq.introduce`) to mint an end for X. Badge 0 is
//! that channel: init's, and nobody else's. Every other request comes on
//! a minted badge, filed under the name init said. A program that was
//! not given `notices` has no end at all, and asking init for the
//! channel by name (`dial`, `launch`) is refused there.
//!
//! The control end (`noticectl`) is introduced the same way, as
//! control: every notice, read, dismissed, pressed, and the change
//! count a reader (the top bar) watches.
//!
//! What it logs: ids, who posted, sizes. Never a title or a body: a
//! notice may hold private text.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");
const mosslib = @import("mosslib");
const notice = mosslib.notice;
const mshl = mosslib.mshl;

comptime {
    asm (usys.imageHeader("noticesvc"));
}

pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var log_h: u64 = 0;
var chan: u64 = 0;

fn logf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&b, fmt, args) catch "noticesvc: (line too long)");
}

fn warnf(comptime fmt: []const u8, args: anytype) void {
    var b: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&b, fmt, args) catch "noticesvc: (line too long)");
}

fn debugf(comptime fmt: []const u8, args: anytype) void {
    if (!usys.debugOn()) return;
    var b: [200]u8 = undefined;
    _ = usys.debug(log_h, std.fmt.bufPrint(&b, fmt, args) catch "noticesvc: (line too long)");
}

// ------------------------------------------------------------ the ends

/// One end init introduced: a poster's (a unit's) or a control end.
const Conn = struct {
    used: bool = false,
    badge: u64 = 0,
    name: notice.Str(notice.max_name) = .{},
    control: bool = false,
    buf_va: u64 = 0,
    buf_len: usize = 0,
};
const max_conns = 48;
var conns: [max_conns]Conn = @splat(.{});
var next_badge: u64 = 1;
/// A buffer bigger than this is not mapped: the control end's rows
/// at their largest fit in a quarter of it.
const max_buf_pages = 64;

fn connOf(badge: u64) ?*Conn {
    if (badge == 0) return null;
    for (&conns) |*c| if (c.used and c.badge == badge) return c;
    return null;
}

/// Init asks for an end for unit `name`: mint a badge of this channel,
/// file it under the name, and hand init the end. Our copy is dropped
/// at once: the client's is then the only one, and its death is the
/// badge's (`client_dead`).
fn introduce(name: []const u8, control: bool) void {
    const slot = for (&conns) |*c| {
        if (!c.used) break c;
    } else {
        warnf("noticesvc: no room for another client; {s} is refused", .{name});
        introReply(.refused, 0);
        return;
    };
    if (name.len == 0) {
        introReply(.refused, 0);
        return;
    }
    next_badge += 1;
    const minted = usys.chanMint(chan, next_badge);
    if (minted.err != .ok) {
        introReply(.refused, 0);
        return;
    }
    slot.* = .{ .used = true, .badge = next_badge, .control = control };
    slot.name.set(name);
    introReply(.introduced, minted.data[1]);
    _ = usys.capDrop(minted.data[1]);
    logf("noticesvc: {s} introduced ({s})", .{ name, if (control) "control" else "poster" });
}

fn connGone(badge: u64) void {
    const c = connOf(badge) orelse return;
    if (c.buf_va != 0) _ = usys.shmUnmap(c.buf_va);
    // Its waits went with it: whoever was waiting has gone.
    for (&waiters) |*w| {
        if (w.used and w.badge == badge) w.used = false;
    }
    if (!c.control) {
        const dead = store.connGone(badge);
        if (dead > 0) logf("noticesvc: {s} has gone; {d} of its notices keep no buttons", .{ c.name.get(), dead });
        changed();
    }
    c.* = .{};
}

// ------------------------------------------------------------ the list

var store: notice.Store = .{};
var last_serial: u64 = 0;
var dirty = false;

fn wallMs() u64 {
    return usys.wallMs() orelse usys.nowMs();
}

/// Whatever changed: held answers that can now be given are given,
/// and the history is to be written.
fn changed() void {
    if (store.serial == last_serial) return;
    last_serial = store.serial;
    dirty = true;
    settle();
}

// ------------------------------------------------------------ held calls

/// A caller held until there is something to answer: a poster's wait
/// for an answer, or a reader's wait for a change. The kernel holds at
/// most eight callers of a channel unanswered; five may wait here, so
/// init's introductions and everyone's ordinary requests always get
/// through.
const Waiter = struct {
    used: bool = false,
    token: u64 = 0,
    badge: u64 = 0,
    kind: enum { answer, change } = .answer,
    id: u64 = 0,
    since: u64 = 0,
    /// When to give up (monotonic ms; 0 = never).
    deadline: u64 = 0,
};
const max_held = 5;
const max_waits_each = 2;
var waiters: [max_held]Waiter = @splat(.{});

fn heldBy(badge: u64) usize {
    var k: usize = 0;
    for (&waiters) |*w| {
        if (w.used and w.badge == badge) k += 1;
    }
    return k;
}

fn freeWaiter() ?*Waiter {
    for (&waiters) |*w| if (!w.used) return w;
    return null;
}

fn stateResp() shared.NoticeResp {
    return .{ .state = .{ .serial = store.serial, .unread = store.unread(), .live = store.liveTotal() } };
}

/// Answer every held call that has its answer now.
fn settle() void {
    const now = usys.nowMs();
    for (&waiters) |*w| {
        if (!w.used) continue;
        switch (w.kind) {
            .answer => {
                const c = connOf(w.badge) orelse {
                    w.used = false;
                    continue;
                };
                if (store.outcome(c.name.get(), w.id)) |o| {
                    _ = usys.replyTypedTo(shared.NoticeResp, chan, .{ .answer = .{ .how = @intFromEnum(o.how), .button = o.button } }, 0, w.token);
                    debugf("noticesvc: #{d} answered for {s} ({s})", .{ w.id, c.name.get(), o.how.word() });
                    w.used = false;
                } else if (w.deadline != 0 and now >= w.deadline) {
                    _ = usys.replyTypedTo(shared.NoticeResp, chan, .{ .answer = .{ .how = @intFromEnum(notice.Outcome.timed_out), .button = 0 } }, 0, w.token);
                    w.used = false;
                }
            },
            .change => {
                if (store.serial != w.since or (w.deadline != 0 and now >= w.deadline)) {
                    _ = usys.replyTypedTo(shared.NoticeResp, chan, stateResp(), 0, w.token);
                    w.used = false;
                }
            },
        }
    }
}

// ------------------------------------------------------------ history

var view: u64 = 0;
var vbuf: [*]u8 = undefined;
const history_name = "history.msh";
const history_tmp = "history.tmp";
const history_bad = "history.bad";
var history_failed = false;

/// The history's text and the values it is made from (and read back
/// into): a fixed arena, reset for each.
var text_mem: [512 << 10]u8 = undefined;
var arena_mem: [2 << 20]u8 = undefined;
var arena: std.heap.FixedBufferAllocator = undefined;

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

/// A replacement cut short by a stop: the temporary is the history
/// when the history is gone, else it is dropped.
fn settleTmp() void {
    if (fsc.fsStat(view, vbuf, history_tmp) == null) return;
    if (fsc.fsStat(view, vbuf, history_name) == null) {
        _ = fsc.fsRename(view, vbuf, history_tmp, history_name);
    } else _ = fsc.fsDelete(view, vbuf, history_tmp);
}

/// Read the history the last session kept. Anything wrong with it (it
/// is in the home, where Files could edit it) means an empty list and
/// one line; the file is put aside as `history.bad`, not lost.
fn loadHistory() void {
    settleTmp();
    const text = fsc.readWhole(view, vbuf, history_name, &text_mem) orelse {
        if (fsc.fsStat(view, vbuf, history_name) != null) {
            warnf("noticesvc: the history in state/notices is larger than {d} KB; starting with an empty list (kept as {s})", .{ text_mem.len >> 10, history_bad });
            putAside();
        }
        return;
    };
    arena.reset();
    var it = mshl.Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = undefined, .call = noHost });
    const v = it.parseData(text) catch {
        warnf("noticesvc: the history in state/notices is not data this service wrote; starting with an empty list (kept as {s})", .{history_bad});
        putAside();
        return;
    };
    store.load(v) catch {
        warnf("noticesvc: the history in state/notices does not hold notices as this service keeps them; starting with an empty list (kept as {s})", .{history_bad});
        putAside();
        return;
    };
    last_serial = store.serial;
    logf("noticesvc: history read: {d} notices, {d} live, {d} bytes", .{ store.n, store.liveTotal(), text.len });
}

fn putAside() void {
    _ = fsc.fsDelete(view, vbuf, history_bad);
    _ = fsc.fsRename(view, vbuf, history_name, history_bad);
}

/// Write the whole list beside the old one and put it in its place:
/// a stop part way leaves the one or the other, never half. The home's
/// filesystem commits within two seconds of a write, and at sign-out.
fn writeHistory() void {
    dirty = false;
    if (view == 0) return;
    arena.reset();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    const v = store.historyValue(a) catch return failWrite("out of memory");
    mshl.writeData(v, a, &out) catch return failWrite("out of memory");
    out.append(a, '\n') catch return failWrite("out of memory");
    const fd = switch (fsc.fsOpen(view, vbuf, history_tmp, 1)) {
        .fd => |f| f,
        .err => |e| return failWrite(@tagName(e)),
    };
    var ok = fsc.fsTruncate(view, fd, 0);
    var off: usize = 0;
    while (ok and off < out.items.len) {
        const n = @min(out.items.len - off, shared.fs_max_io);
        switch (fsc.fsWriteAtR(view, vbuf, fd, off, out.items[off .. off + n])) {
            .ok => off += n,
            .err => |e| {
                fsc.fsClose(view, fd);
                return failWrite(@tagName(e));
            },
        }
    }
    fsc.fsClose(view, fd);
    if (!ok) return failWrite("truncate");
    _ = fsc.fsDelete(view, vbuf, history_name);
    ok = fsc.fsRename(view, vbuf, history_tmp, history_name);
    if (!ok) return failWrite("rename");
    if (history_failed) logf("noticesvc: the history is written again", .{});
    history_failed = false;
    debugf("noticesvc: history written: {d} notices, {d} bytes", .{ store.n, out.items.len });
}

fn failWrite(why: []const u8) void {
    if (!history_failed) warnf("noticesvc: the history could not be written ({s}); the list holds until sign-out, and is tried again at the next change", .{why});
    history_failed = true;
}

// ------------------------------------------------------------ requests

/// The token of the request being served. Every reply names its
/// caller: with a wait held, a reply without one goes to the oldest
/// caller, which is the held one (HACKING, deferred replies).
var cur_token: u64 = 0;

fn reply(rep: shared.NoticeResp) void {
    _ = usys.replyTypedTo(shared.NoticeResp, chan, rep, 0, cur_token);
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

/// An mshl value written into the end's buffer: `data { len }`.
fn answerData(c: *const Conn, v: mshl.Value) void {
    const buf = bufOf(c) orelse return refuse(.no_buffer);
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    mshl.writeData(v, a, &out) catch return refuse(.too_big);
    if (out.items.len > buf.len) return refuse(.too_big);
    @memcpy(buf[0..out.items.len], out.items);
    reply(.{ .data = .{ .len = out.items.len } });
}

fn hold(c: *const Conn, token: u64, w: Waiter) void {
    if ((c.control and heldBy(c.badge) >= 1) or (!c.control and heldBy(c.badge) >= max_waits_each)) return refuse(.busy);
    const slot = freeWaiter() orelse return refuse(.busy);
    slot.* = w;
    slot.used = true;
    slot.token = token;
    slot.badge = c.badge;
}

fn serve(r: usys.IpcResult) void {
    cur_token = r.token;
    if (r.badge == 0) {
        // Init's channel: an introduction, or nothing.
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        const req = shared.decodeMsg(shared.IntroReq, r.data) orelse {
            introReply(.refused, 0);
            return;
        };
        var nb: [24]u8 = undefined;
        switch (req) {
            .introduce => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), false),
            .introduce_control => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), true),
        }
        return;
    }
    const c = connOf(r.badge) orelse {
        // A badge this service never filed: not a client of ours.
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        return refuse(.not_named);
    };
    const req = shared.decodeMsg(shared.NoticeReq, r.data) orelse {
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        return refuse(.malformed);
    };
    if (req != .attach_buf and r.cap != 0) _ = usys.capDrop(r.cap);
    arena.reset();
    const poster_only = switch (req) {
        .send, .list, .clear, .wait => true,
        else => false,
    };
    const control_only = switch (req) {
        .rows, .seen, .dismiss, .press, .changes => true,
        else => false,
    };
    if ((poster_only and c.control) or (control_only and !c.control)) return refuse(.not_yours);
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
            const spec = notice.decode(buf[0..q.len]) catch |e| return refuse(notice.refusalOf(e));
            const p = store.send(.app, c.name.get(), c.badge, spec, usys.nowMs(), wallMs()) catch |e| {
                const why = notice.refusalOf(e);
                logf("noticesvc: refused a notice from {s}: {s}", .{ c.name.get(), @tagName(why) });
                return refuse(why);
            };
            reply(.{ .posted = .{ .id = p.id, .replaced = @intFromBool(p.replaced) } });
            if (p.replaced) {
                debugf("noticesvc: #{d} updated by {s} (title {d} bytes, body {d})", .{ p.id, c.name.get(), spec.title.len, spec.body.len });
            } else logf("noticesvc: #{d} from {s} ({s}; title {d} bytes, body {d}, {d} buttons)", .{ p.id, c.name.get(), @tagName(spec.urgency), spec.title.len, spec.body.len, spec.nbuttons });
            changed();
        },
        .list => answerData(c, store.listValue(arena.allocator(), c.name.get()) catch return refuse(.too_big)),
        .clear => |q| {
            var key: []const u8 = "";
            if (q.id == 0 and q.key_len > 0) {
                const buf = bufOf(c) orelse return refuse(.no_buffer);
                if (q.key_len > @min(buf.len, notice.max_key)) return refuse(.key_long);
                key = buf[0..q.key_len];
            }
            const n = store.clearMine(c.name.get(), q.id, key);
            reply(.{ .done = .{ .n = n } });
            if (n > 0) logf("noticesvc: {s} cleared {d}", .{ c.name.get(), n });
            changed();
        },
        .wait => |q| {
            if (store.find(q.id)) |n| {
                if (!n.sender.eql(c.name.get())) return refuse(.no_such);
            } else if (q.id == 0 or q.id >= store.next_id) return refuse(.no_such);
            if (store.outcome(c.name.get(), q.id)) |o| {
                // Already answered, or dropped from a full history: at once.
                return reply(.{ .answer = .{ .how = @intFromEnum(o.how), .button = o.button } });
            }
            const deadline: u64 = if (q.timeout_ms == 0) 0 else usys.nowMs() + @min(q.timeout_ms, 24 * 3600 * 1000);
            hold(c, r.token, .{ .kind = .answer, .id = q.id, .deadline = deadline });
        },
        .rows => answerData(c, store.listValue(arena.allocator(), null) catch return refuse(.too_big)),
        .seen => |q| {
            const n = store.seen(q.id);
            reply(.{ .done = .{ .n = n } });
            changed();
        },
        .dismiss => |q| {
            store.dismiss(q.id) catch |e| return refuse(notice.refusalOf(e));
            reply(.{ .done = .{ .n = 1 } });
            logf("noticesvc: #{d} dismissed", .{q.id});
            changed();
        },
        .press => |q| {
            const buf = bufOf(c) orelse return refuse(.no_buffer);
            if (q.len > @min(buf.len, notice.max_button)) return refuse(.no_button);
            const i = store.press(q.id, buf[0..q.len]) catch |e| return refuse(notice.refusalOf(e));
            reply(.{ .done = .{ .n = 1 } });
            logf("noticesvc: #{d} answered with its button {d}", .{ q.id, i });
            changed();
        },
        .changes => |q| {
            if (store.serial != q.since or q.timeout_ms == 0) return reply(stateResp());
            hold(c, r.token, .{ .kind = .change, .since = q.since, .deadline = usys.nowMs() + @min(q.timeout_ms, 600_000) });
        },
    }
}

// ------------------------------------------------------------ main

const bit_tick: u64 = 1;
/// The tick: expiries, timeouts, and the history written at most this
/// long after a change.
const tick_ms = 250;

export fn umain(lh: u64, chan_h: u64, _: u64, _: u64, _: u64) callconv(.c) noreturn {
    log_h = lh;
    chan = chan_h;
    arena = std.heap.FixedBufferAllocator.init(&arena_mem);
    const setup = boot.take(chan_h);
    if (setup.has(.view)) {
        view = setup.cap(.view);
        vbuf = @ptrFromInt(fsc.attachBuf(view).va);
        loadHistory();
    } else warnf("noticesvc: no folder for the history; the list lasts until sign-out", .{});
    // Nobody pumps us: a timer interrupts the recv.
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(190);
    const notif = n.data[0];
    if (usys.notifyBind(notif) != .ok) usys.exit(191);
    if (usys.timerArm(notif, usys.msToTicks(tick_ms), bit_tick) != .ok) usys.exit(192);
    logf("noticesvc: up", .{});
    while (true) {
        const r = usys.recvMsg(chan_h);
        switch (r.err) {
            .interrupted => {
                _ = usys.notifyWait(notif);
                const expired = store.expire(wallMs());
                if (expired > 0) logf("noticesvc: {d} expired", .{expired});
                changed();
                settle();
                if (dirty) writeHistory();
            },
            .peer_dead => {
                if (dirty) writeHistory();
                usys.exit(0);
            },
            .client_dead => connGone(r.badge),
            .busy => {
                // Every slot holds a caller: cannot happen with five
                // held at most, but never spin on it.
                usys.sleepMs(10);
            },
            .ok => serve(r),
            else => {},
        }
    }
}
