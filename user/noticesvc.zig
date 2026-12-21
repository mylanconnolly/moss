//! noticesvc — the session's notice service: one per signed-in
//! graphical session, started with it (eager: what is set for later
//! must come with nobody asking), and gone with the session.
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
//! count a reader (the top bar) watches. The preferences end
//! (`noticeprefs`, a `prefs: true` give: Settings') sets do not disturb
//! and the muted sources, names the sources, and clears the list; it
//! reads no notice's text and presses nothing (`notice.endMay`).
//!
//! The preferences are this service's, since it decides what is shown:
//! kept beside the history (`state/notices/prefs.msh`), changed only by
//! a request on a preferences or control end, and stamped on every row
//! the control end reads (`banner`: whether it may show as a banner),
//! so the bar obeys one rule decided here.
//!
//! The machine's notices (lib/hub.zig, user/noticehub.zig) come in
//! too: the session manager hands this service the session's `hubfeed`
//! end, and on it this service asks for a subscription to the hub, for
//! this user's audience (the manager decides it from the record). Each
//! tick it asks the hub what changed and reads the rows above its
//! cursor; each is a notice of origin `system` from the unit that posted
//! it, listed, counted, bannered, quieted and muted like any other. One
//! the user dismisses stays dismissed here (and nowhere else); one the
//! hub withdraws goes. A subscription that dies (the hub was started
//! again) is asked for anew; another start's nonce drops every machine
//! notice and reads afresh. The hub never reaches in: this service asks.
//!
//! And one notice of its own: the home filling up (90%, then 97%), from
//! the home's own figures (`statfs` on this service's view of it, which
//! the home's filesystem service answers), as origin `system`, `home`.
//!
//! Notices set for a later time (lib/noticetime.zig, round 6): a poster
//! hands the service a notice and a time ("at" a wall time in the
//! user's zone, or "in" a wait on the monotonic clock) and may exit; the
//! service shows it, as that poster's, when it is due. The plan is kept
//! beside the history (`state/notices/scheduled.msh`), so it survives
//! sign-out; one whose time passed while the session was down comes due
//! at the next start, marked late. The user's zone is the locale
//! service's (the session's `locale` end): the service asks it what the
//! offset is at an instant, and every second what the zone is, and
//! works every "at" out again when it changes. A notice that came due
//! carries the service's own buttons (`Snooze N min`, `Dismiss`), which
//! the service carries out itself, its poster gone or not. A poster
//! introduced with `alarms: true` (the Clock) may make one break through
//! do not disturb; no other end can.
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
const nt = mosslib.noticetime;
const hub = mosslib.hub;
const mshl = mosslib.mshl;
const hubclient = @import("hubclient.zig");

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
    kind: notice.EndKind = .poster,
    /// Introduced with `alarms: true`: its notices set for later may
    /// break through do not disturb.
    alarms: bool = false,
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
fn introduce(name: []const u8, kind: notice.EndKind, alarms: bool) void {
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
    slot.* = .{ .used = true, .badge = next_badge, .kind = kind, .alarms = alarms };
    slot.name.set(name);
    introReply(.introduced, minted.data[1]);
    _ = usys.capDrop(minted.data[1]);
    logf("noticesvc: {s} introduced ({s}{s})", .{ name, @tagName(kind), if (alarms) ", may set alarms" else "" });
}

fn connGone(badge: u64) void {
    const c = connOf(badge) orelse return;
    if (c.buf_va != 0) _ = usys.shmUnmap(c.buf_va);
    // Its waits went with it: whoever was waiting has gone.
    for (&waiters) |*w| {
        if (w.used and w.badge == badge) w.used = false;
    }
    if (c.kind == .poster) {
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
var prefs: notice.Prefs = .{};
var prefs_dirty = false;

/// The time now as a notice keeps it: wall time, or uptime marked as
/// such while the machine does not know the time (lib/notice.zig,
/// "stamps").
fn wallMs() u64 {
    return notice.stampNow(usys.wallMs(), usys.nowMs());
}

/// Once the time is known, notices stamped before it (its own, the
/// machine's copied from the hub, those set for later that came due)
/// are given their wall time.
fn settleStamps() void {
    const c = usys.clockGet();
    if (c.source == .none) return;
    const k = store.settle(c.boot_epoch_ms);
    if (k == 0) return;
    logf("noticesvc: the time is known; {d} notices posted before it given their wall time", .{k});
    dirty = true;
    changed();
}

/// A preference changed: what a reader sees changed with it (the
/// banner stamps, the unread count), so the change count moves; and
/// the preferences are to be written.
fn prefsChanged() void {
    prefs_dirty = true;
    store.serial += 1;
    last_serial = store.serial; // the list itself is as it was: no history to write
    settle();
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
    const counts = @as(u64, store.unread(&prefs)) | (@as(u64, store.liveTotal()) << 32);
    return .{ .state = .{ .serial = store.serial, .counts = counts, .flags = @intFromBool(prefs.quiet) } };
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
const prefs_name = "prefs.msh";
const prefs_tmp = "prefs.tmp";
const prefs_bad = "prefs.bad";
var prefs_failed = false;

/// The history's text and the values it is made from (and read back
/// into): an arena, reset for each. Both reserved (`usys.reserved`;
/// DESIGN, "Committed memory"): the text is committed while the files
/// are read at start and given back after; the arena is committed as a
/// request's values grow into it, and what one grew past a step goes
/// back at the next reset, so the service holds what its lists need,
/// not the 2.5 MB it was charged at spawn until 2026-12-21. A refused
/// commit is the arena's out of memory (`too_big`), or a file not read.
var text_mem: [512 << 10]u8 align(4096) linksection(usys.reserved) = undefined;
var text_held = false;
var arena_mem: [2 << 20]u8 align(4096) linksection(usys.reserved) = undefined;
var arena_bits: [mosslib.commit.Region.bitsFor(arena_mem.len)]u64 = undefined;
var arena_reg: mosslib.commit.Region = undefined;
var arena: mosslib.commit.Bump = undefined;

/// The arena empty again, what it grew past a step given back.
fn arenaReset() void {
    arena.reset();
    _ = arena_reg.trim(0, arena_reg.mem.len);
}

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

/// A replacement cut short by a stop: the temporary is the file when
/// the file is gone, else it is dropped.
fn settleTmp(tmp: []const u8, name: []const u8) void {
    if (fsc.fsStat(view, vbuf, tmp) == null) return;
    if (fsc.fsStat(view, vbuf, name) == null) {
        _ = fsc.fsRename(view, vbuf, tmp, name);
    } else _ = fsc.fsDelete(view, vbuf, tmp);
}

/// Read the history the last session kept. Anything wrong with it (it
/// is in the home, where Files could edit it) means an empty list and
/// one line; the file is put aside as `history.bad`, not lost.
fn loadHistory() void {
    settleTmp(history_tmp, history_name);
    if (!text_held) return;
    const text = fsc.readWhole(view, vbuf, history_name, &text_mem) orelse {
        if (fsc.fsStat(view, vbuf, history_name) != null) {
            warnf("noticesvc: the history in state/notices is larger than {d} KB; starting with an empty list (kept as {s})", .{ text_mem.len >> 10, history_bad });
            putAside();
        }
        return;
    };
    arenaReset();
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
    putAsideAs(history_name, history_bad);
}

fn putAsideAs(name: []const u8, bad: []const u8) void {
    _ = fsc.fsDelete(view, vbuf, bad);
    _ = fsc.fsRename(view, vbuf, name, bad);
}

/// Read the preferences the user last set. A file this service did not
/// write (an edit, a torn write) means the defaults (do not disturb
/// off, nothing muted), one line, and the file kept as `prefs.bad`:
/// never a guess at what part of it meant.
fn loadPrefs() void {
    settleTmp(prefs_tmp, prefs_name);
    var small: [8 << 10]u8 = undefined;
    const text = fsc.readWhole(view, vbuf, prefs_name, &small) orelse {
        if (fsc.fsStat(view, vbuf, prefs_name) != null) {
            warnf("noticesvc: the preferences in state/notices are too large to be this service's; the defaults hold (kept as {s})", .{prefs_bad});
            putAsideAs(prefs_name, prefs_bad);
        }
        return;
    };
    arenaReset();
    var it = mshl.Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = undefined, .call = noHost });
    const v = it.parseData(text) catch {
        warnf("noticesvc: the preferences in state/notices are not data this service wrote; the defaults hold (kept as {s})", .{prefs_bad});
        putAsideAs(prefs_name, prefs_bad);
        return;
    };
    prefs.load(v) catch {
        warnf("noticesvc: the preferences in state/notices are not as this service keeps them; the defaults hold (kept as {s})", .{prefs_bad});
        putAsideAs(prefs_name, prefs_bad);
        return;
    };
    logf("noticesvc: preferences read: quiet={} muted={d}", .{ prefs.quiet, prefs.nmuted });
}

/// Write the whole list beside the old one and put it in its place:
/// a stop part way leaves the one or the other, never half. The home's
/// filesystem commits within two seconds of a write, and at sign-out.
fn writeHistory() void {
    dirty = false;
    if (view == 0) return;
    arenaReset();
    const a = arena.allocator();
    const v = store.historyValue(a) catch return failWrite("out of memory");
    const why = writeValue(v, history_tmp, history_name) orelse {
        if (history_failed) logf("noticesvc: the history is written again", .{});
        history_failed = false;
        debugf("noticesvc: history written: {d} notices", .{store.n});
        return;
    };
    failWrite(why);
}

fn failWrite(why: []const u8) void {
    if (!history_failed) warnf("noticesvc: the history could not be written ({s}); the list holds until sign-out, and is tried again at the next change", .{why});
    history_failed = true;
}

fn writePrefs() void {
    prefs_dirty = false;
    if (view == 0) return;
    arenaReset();
    const v = prefs.fileValue(arena.allocator()) catch return;
    if (writeValue(v, prefs_tmp, prefs_name)) |why| {
        if (!prefs_failed) warnf("noticesvc: the preferences could not be written ({s}); they hold until sign-out, and are tried again at the next change", .{why});
        prefs_failed = true;
        return;
    }
    if (prefs_failed) logf("noticesvc: the preferences are written again", .{});
    prefs_failed = false;
    logf("noticesvc: preferences written: quiet={} muted={d}", .{ prefs.quiet, prefs.nmuted });
}

/// Write `v` beside `name` as `tmp` and put it in its place: a stop
/// part way leaves the one or the other, never half. The home's
/// filesystem commits within two seconds of a write, and at sign-out.
/// Null when written, else what failed.
fn writeValue(v: mshl.Value, tmp: []const u8, name: []const u8) ?[]const u8 {
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    mshl.writeData(v, a, &out) catch return "out of memory";
    out.append(a, '\n') catch return "out of memory";
    const fd = switch (fsc.fsOpen(view, vbuf, tmp, 1)) {
        .fd => |f| f,
        .err => |e| return @tagName(e),
    };
    const ok = fsc.fsTruncate(view, fd, 0);
    var off: usize = 0;
    while (ok and off < out.items.len) {
        const n = @min(out.items.len - off, shared.fs_max_io);
        switch (fsc.fsWriteAtR(view, vbuf, fd, off, out.items[off .. off + n])) {
            .ok => off += n,
            .err => |e| {
                fsc.fsClose(view, fd);
                return @tagName(e);
            },
        }
    }
    fsc.fsClose(view, fd);
    if (!ok) return "truncate";
    _ = fsc.fsDelete(view, vbuf, name);
    if (!fsc.fsRename(view, vbuf, tmp, name)) return "rename";
    return null;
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
    if ((c.kind != .poster and heldBy(c.badge) >= 1) or (c.kind == .poster and heldBy(c.badge) >= max_waits_each)) return refuse(.busy);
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
            .introduce => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), .poster, false),
            .introduce_control => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), .control, false),
            .introduce_prefs => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), .prefs, false),
            .introduce_alarms => |q| introduce(shared.wordsToStr(&nb, .{ q.a, q.b, q.c }), .poster, true),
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
    arenaReset();
    const op = std.meta.stringToEnum(notice.Op, @tagName(req)) orelse return refuse(.malformed);
    if (!notice.endMay(c.kind, op)) {
        if (c.kind == .prefs) logf("noticesvc: {s}'s preferences end asked for {s}: refused", .{ c.name.get(), @tagName(req) });
        return refuse(.not_yours);
    }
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
        .list => answerData(c, store.listValue(arena.allocator(), c.name.get(), null) catch return refuse(.too_big)),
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
        .rows => {
            // The bar has read the list once: what comes due now is new
            // to it, and banners.
            bar_primed = true;
            answerData(c, store.listValue(arena.allocator(), null, &prefs) catch return refuse(.too_big));
        },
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
            if (store.find(q.id)) |n| if (n.owned) ownedButton(n, i);
            changed();
        },
        .changes => |q| {
            if (store.serial != q.since or q.timeout_ms == 0) return reply(stateResp());
            hold(c, r.token, .{ .kind = .change, .since = q.since, .deadline = usys.nowMs() + @min(q.timeout_ms, 600_000) });
        },
        .prefs => answerData(c, prefs.value(arena.allocator()) catch return refuse(.too_big)),
        .set_quiet => |q| {
            const on = q.on != 0;
            const was = prefs.quiet;
            prefs.quiet = on;
            reply(.{ .done = .{ .n = @intFromBool(was != on) } });
            if (was == on) return;
            logf("noticesvc: do not disturb {s} (by {s})", .{ if (on) "on" else "off", c.name.get() });
            prefsChanged();
        },
        .mute => |q| {
            const buf = bufOf(c) orelse return refuse(.no_buffer);
            if (q.len > @min(buf.len, notice.max_source)) return refuse(.name_bad);
            var nb: [notice.max_source]u8 = undefined;
            @memcpy(nb[0..q.len], buf[0..q.len]);
            const name = nb[0..q.len];
            const did = prefs.mute(name, q.on != 0) catch |e| return refuse(notice.refusalOf(e));
            reply(.{ .done = .{ .n = @intFromBool(did) } });
            if (!did) return;
            logf("noticesvc: {s} {s} (by {s}; {d} muted)", .{ name, if (q.on != 0) "muted" else "unmuted", c.name.get(), prefs.nmuted });
            prefsChanged();
        },
        .sources => {
            var names: [max_conns][]const u8 = undefined;
            var k: usize = 0;
            for (&conns) |*x| {
                if (!x.used or x.kind != .poster) continue;
                names[k] = x.name.get();
                k += 1;
            }
            answerData(c, store.sourcesValue(arena.allocator(), &prefs, names[0..k]) catch return refuse(.too_big));
        },
        .dismiss_all => {
            const n = store.dismissAll();
            reply(.{ .done = .{ .n = n } });
            logf("noticesvc: all {d} dismissed (by {s})", .{ n, c.name.get() });
            changed();
        },
        .schedule => |q| {
            const buf = bufOf(c) orelse return refuse(.no_buffer);
            if (q.len > buf.len) return refuse(.malformed);
            const d = nt.decode(buf[0..q.len]) catch |e| return refuse(notice.refusalOf(e));
            if (d.when.how == .at and !zoneKnown()) {
                // The first look at the zone may not have come yet.
                zone_next_ms = 0;
                zonePoll();
                if (!zoneKnown()) return refuse(if (loc_ok) .no_clock else .no_zone);
            }
            const added = plan.add(c.name.get(), c.alarms, d.spec, d.when, d.opts, nowPair(), theZone()) catch |e| {
                const why = notice.refusalOf(e);
                logf("noticesvc: refused a schedule from {s}: {s}", .{ c.name.get(), @tagName(why) });
                return refuse(why);
            };
            // On the home before the answer: a program that sets one and
            // ends the session at once (signs out) must find it there.
            writePlan();
            reply(.{ .posted = .{ .id = added.id, .replaced = @intFromBool(added.replaced) } });
            const it = plan.find(added.id).?;
            logf("noticesvc: scheduled #{d} for {s} ({s} {s}, in {d} s{s}; title {d} bytes){s}", .{ added.id, c.name.get(), @tagName(d.when.how), @tagName(d.when.repeat), it.left(nowPair()), if (d.opts.alarm) ", an alarm" else "", d.spec.title.len, if (added.replaced) " replacing" else "" });
        },
        .scheduled => answerData(c, plan.listValue(arena.allocator(), if (c.kind == .control) null else c.name.get(), nowPair()) catch return refuse(.too_big)),
        .cancel => |q| {
            var key: []const u8 = "";
            if (q.id == 0) {
                const buf = bufOf(c) orelse return refuse(.no_buffer);
                if (q.key_len == 0 or q.key_len > @min(buf.len, notice.max_key)) return refuse(.key_long);
                key = buf[0..q.key_len];
            }
            const n = plan.cancel(if (c.kind == .control) null else c.name.get(), q.id, key);
            if (n > 0) writePlan();
            reply(.{ .done = .{ .n = n } });
            if (n > 0) logf("noticesvc: {s} cancelled {d} scheduled", .{ c.name.get(), n });
        },
        .enable => |q| {
            const did = plan.enable(if (c.kind == .control) null else c.name.get(), q.id, q.on != 0, nowPair(), theZone()) catch |e| return refuse(notice.refusalOf(e));
            if (did) writePlan();
            reply(.{ .done = .{ .n = @intFromBool(did) } });
            if (did) logf("noticesvc: scheduled #{d} switched {s} (by {s})", .{ q.id, if (q.on != 0) "on" else "off", c.name.get() });
        },
    }
}

// ------------------------------------------------------------ later

var plan: nt.Plan = .{};
var plan_serial: u64 = 1;
const plan_name = "scheduled.msh";
const plan_tmp = "scheduled.tmp";
const plan_bad = "scheduled.bad";
var plan_failed = false;
/// The bar has read the rows once (or long enough has passed): a notice
/// that comes due at the session's start would otherwise be in the
/// list before the bar first looked, and get no banner.
var bar_primed = false;
var started_ms: u64 = 0;
const prime_wait_ms = 10_000;

fn nowPair() nt.Now {
    const w = usys.wallMs();
    return .{ .wall = if (w) |x| @intCast(x / 1000) else null, .mono_ms = usys.nowMs() };
}

/// The user's zone, from the locale service: its own end, registered
/// for a badge and a buffer of its own.
var loc_chan: u64 = 0;
var loc_buf: [*]u8 = undefined;
var loc_ok = false;
var zone_name: [48]u8 = undefined;
var zone_len: usize = 0;
var zone_seen = false;
var zone_next_ms: u64 = 0;
var zone_failed_said = false;

fn localeSetup(ch: u64) void {
    if (ch == 0) return;
    loc_chan = ch;
    switch (usys.callTypedCap(shared.LocaleReq, shared.LocaleResp, ch, .register, 0)) {
        .ok => |ok| if (ok.rep == .registered and ok.cap != 0) {
            loc_chan = ok.cap;
        },
        .err => return,
    }
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return;
    loc_buf = @ptrFromInt(m.data[0]);
    switch (usys.callTypedCap(shared.LocaleReq, shared.LocaleResp, loc_chan, .attach_buf, sh.data[0])) {
        .ok => |ok| loc_ok = ok.rep == .ok,
        .err => {},
    }
}

fn zoneKnown() bool {
    return loc_ok and zone_seen;
}

fn offsetAt(_: *anyopaque, unix: i64) i64 {
    if (!loc_ok) return 0;
    return switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, loc_chan, .{ .at = .{ .unix = @bitCast(unix) } }, 0)) {
        .ok => |r| switch (r) {
            .now => |n| @bitCast(n.offset),
            else => 0,
        },
        .err => 0,
    };
}

var zone_ctx: u8 = 0;
fn theZone() nt.Zone {
    return .{ .ctx = &zone_ctx, .offsetAt = offsetAt };
}

/// Once a second: which zone the session is in. A change (Settings, a
/// first look at the start) works every "at" out again.
fn zonePoll() void {
    if (!loc_ok) return;
    const now = usys.nowMs();
    if (now < zone_next_ms) return;
    zone_next_ms = now + 1000;
    const r = switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, loc_chan, .now, 0)) {
        .ok => |rep| switch (rep) {
            .now => |n| n,
            else => {
                // The machine does not know the time yet.
                return;
            },
        },
        .err => {
            if (!zone_failed_said) warnf("noticesvc: the locale service has gone; times of day stay as they were set", .{});
            zone_failed_said = true;
            loc_ok = false;
            return;
        },
    };
    const text = loc_buf[0..@min(@as(usize, @intCast(r.flags >> 1)), 4096)];
    const name = std.mem.sliceTo(text, '\n');
    if (zone_seen and std.mem.eql(u8, name, zone_name[0..zone_len])) return;
    const first = !zone_seen;
    zone_len = @min(name.len, zone_name.len);
    @memcpy(zone_name[0..zone_len], name[0..zone_len]);
    zone_seen = true;
    if (plan.rezone(theZone()) or !first) logf("noticesvc: the zone is {s}; times of day follow it", .{zone_name[0..zone_len]});
}

/// What is due now comes into the list, as its sender's. Held until the
/// zone is known (an "at" read back from the file is worked out in it
/// first) and the bar has looked once.
fn fireDue() void {
    if (plan.n == 0) return;
    // (A machine that does not know the time has no zone to wait for:
    // its waits still come.)
    if (loc_ok and !zone_seen and usys.wallMs() != null) return;
    if (!bar_primed and usys.nowMs() < started_ms + prime_wait_ms) return;
    var f: nt.Fire = undefined;
    var k: usize = 0;
    while (k < 16 and plan.takeDue(nowPair(), theZone(), &f)) : (k += 1) {
        const late_ms: u64 = if (f.late > 0) @as(u64, @intCast(f.late)) * 1000 else 0;
        const id = store.putScheduled(f.item.sender.get(), f.item.spec(), wallMs(), .{ .snooze_min = f.item.snooze_min, .dismiss = f.item.dismiss, .alarm = f.item.alarm, .late_ms = late_ms }) orelse {
            warnf("noticesvc: scheduled #{d} from {s} came due and the list is full of live notices; it is dropped", .{ f.item.id, f.item.sender.get() });
            continue;
        };
        logf("noticesvc: scheduled #{d} from {s} came due as #{d}{s}{s}", .{ f.item.id, f.item.sender.get(), id, if (f.late > 0) " (late)" else "", if (f.item.alarm) " (an alarm)" else "" });
    }
    if (k > 0) changed();
}

/// A button of the service's own was pressed on a notice that came due:
/// `snooze` sets it again (`dismiss` was carried out by the press).
fn ownedButton(n: *const notice.Notice, i: u8) void {
    if (i >= n.nbuttons or !n.buttons[i].id.eql("snooze") or n.snooze_min == 0) return;
    const s = plan.snooze(n.sender.get(), n, n.snooze_min, nowPair(), theZone()) catch |e| {
        warnf("noticesvc: #{d} could not be snoozed: {s}", .{ n.id, @tagName(notice.refusalOf(e)) });
        return;
    };
    logf("noticesvc: #{d} snoozed {d} min as scheduled #{d}", .{ n.id, n.snooze_min, s.id });
}

fn loadPlan() void {
    settleTmp(plan_tmp, plan_name);
    if (!text_held) return;
    const text = fsc.readWhole(view, vbuf, plan_name, &text_mem) orelse {
        if (fsc.fsStat(view, vbuf, plan_name) != null) {
            warnf("noticesvc: the notices set for later in state/notices are too large to be this service's; none are kept (kept as {s})", .{plan_bad});
            putAsideAs(plan_name, plan_bad);
        }
        return;
    };
    arenaReset();
    var it = mshl.Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = undefined, .call = noHost });
    const v = it.parseData(text) catch {
        warnf("noticesvc: the notices set for later in state/notices are not data this service wrote; none are kept (kept as {s})", .{plan_bad});
        putAsideAs(plan_name, plan_bad);
        return;
    };
    plan.load(v) catch {
        warnf("noticesvc: the notices set for later in state/notices are not as this service keeps them; none are kept (kept as {s})", .{plan_bad});
        putAsideAs(plan_name, plan_bad);
        return;
    };
    plan_serial = plan.serial;
    logf("noticesvc: {d} notices set for later read", .{plan.n});
}

fn writePlan() void {
    plan_serial = plan.serial;
    if (view == 0) return;
    arenaReset();
    const v = plan.fileValue(arena.allocator(), nowPair()) catch return;
    if (writeValue(v, plan_tmp, plan_name)) |why| {
        if (!plan_failed) warnf("noticesvc: the notices set for later could not be written ({s}); they hold until sign-out, and are tried again at the next change", .{why});
        plan_failed = true;
        return;
    }
    if (plan_failed) logf("noticesvc: the notices set for later are written again", .{});
    plan_failed = false;
    debugf("noticesvc: {d} notices set for later written", .{plan.n});
}

// ------------------------------------------------------------ machine notices

/// The session's `hubfeed` end (the session manager's), and the
/// subscription it gave (an end of the hub). 0: this session has no way
/// to the machine's notices (a manager given no hub, a console session).
var feed_chan: u64 = 0;
var sub: hubclient.End = .{ .pages = 16 };
/// When to ask for a subscription again after one was not had.
var sub_retry_ms: u64 = 0;
var sub_refused_said = false;
var incoming: [hub.max_rows]hub.Incoming = undefined;
var live_seqs: [hub.max_rows]u64 = undefined;

/// One look at the hub: what changed since the cursor, and the rows
/// above it when something did. Never waits on the hub for more than
/// the question: the hub answers at once.
fn hubSync() void {
    if (feed_chan == 0) return;
    const now = usys.nowMs();
    if (sub.chan == 0) {
        if (now < sub_retry_ms) return;
        switch (usys.callTypedCap(shared.SessReq, shared.SessResp, feed_chan, .hub_watch, 0)) {
            .ok => |ok| {
                if (ok.rep != .ok or ok.cap == 0) {
                    if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                    if (!sub_refused_said) warnf("noticesvc: the session manager gave no subscription to the machine's notices; asking again every 5 s", .{});
                    sub_refused_said = true;
                    sub_retry_ms = now + 5000;
                    return;
                }
                sub.chan = ok.cap;
                sub_refused_said = false;
                logf("noticesvc: subscribed to the machine's notices", .{});
            },
            .err => {
                // The session manager has gone: so has the session.
                feed_chan = 0;
                return;
            },
        }
    }
    const st = switch (sub.ask(.{ .changes = .{ .since = store.hub_serial } }) orelse {
        sub.reset();
        sub_retry_ms = now + 1000;
        logf("noticesvc: the machine's notice hub has gone; asking for a new subscription", .{});
        return;
    }) {
        .state => |x| x,
        else => return,
    };
    var feed: hub.Feed = .{ .nonce = store.hub_nonce, .serial = store.hub_serial };
    const step = feed.observe(st.nonce, st.serial);
    // Which start of the hub the cursor was of, and what this service
    // knows of it: a cursor read from the history and never met here
    // is of an earlier start, which is not a hub seen starting again
    // (a new boot's hub, every time a user first signs in).
    const met = store.meetHub(st.nonce);
    switch (met.start) {
        .same, .first => {},
        .restarted => logf("noticesvc: the machine's notice hub started again; {d} machine notices dropped, reading afresh", .{met.dropped}),
        .earlier => if (met.dropped > 0) logf("noticesvc: {d} machine notices kept from an earlier start of the hub dropped, reading afresh", .{met.dropped}),
    }
    switch (step) {
        .none => return,
        .reset => dirty = true,
        .read => {},
    }
    const text = hubclient.rows(&sub, feed.serial) orelse {
        // A new hub's subscription has no buffer yet, or it has gone:
        // the next tick asks again.
        sub.reset();
        sub_retry_ms = now + 1000;
        return;
    };
    arenaReset();
    var it = mshl.Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = undefined, .call = noHost });
    const v = it.parseData(text) catch return;
    const got = hub.readRows(v, &incoming, &live_seqs) orelse return;
    if (got.nonce != store.hub_nonce) return; // started again between the two questions: the next tick resets
    var added: usize = 0;
    for (incoming[0..got.nrows]) |*m| {
        if (store.putMachine(m.seq, m.source, m.node, m.spec, m.at, m.expires)) {
            added += 1;
            debugf("noticesvc: machine notice {d} from {s} ({s})", .{ m.seq, m.source, @tagName(m.spec.urgency) });
        }
    }
    const gone = store.clearMachine(live_seqs[0..got.nlive]);
    store.hub_serial = got.serial;
    dirty = true;
    if (added > 0 or gone > 0) logf("noticesvc: machine notices: {d} new, {d} withdrawn, {d} live at the hub", .{ added, gone, got.nlive });
    changed();
}

/// The home's fullness, as its filesystem service says through this
/// service's view, at most once every 30 s.
var home_gauge = hub.homeGauge();
var home_next_ms: u64 = 0;
const home_every_ms = 30_000;

fn homeCheck() void {
    if (view == 0) return;
    const now = usys.nowMs();
    if (now < home_next_ms) return;
    home_next_ms = now + home_every_ms;
    const st = fsc.fsStatfs(view) orelse return;
    const pct = hub.percentUsed(st.free_blocks, st.total_blocks) orelse return;
    const level = home_gauge.update(pct) orelse return;
    var body_b: [notice.max_body]u8 = undefined;
    switch (level) {
        .none => {
            if (store.clearSystem("home", "home-full") > 0) logf("noticesvc: the home has room again ({d}%)", .{pct});
        },
        .warn, .crit => {
            const crit = level == .crit;
            const body = std.fmt.bufPrint(&body_b, "Only {d}% of its room is left. Delete what you no longer need, or ask an administrator for more room.", .{100 - pct}) catch "";
            _ = store.putSystem("home", .{
                .title = if (crit) "Your home is full" else "Your home is nearly full",
                .body = body,
                .icon = "disks",
                .key = "home-full",
                .urgency = if (crit) .critical else .normal,
            }, wallMs());
            logf("noticesvc: the home is {d}% full", .{pct});
        },
    }
    changed();
}

// ------------------------------------------------------------ main

const bit_tick: u64 = 1;
/// The tick: expiries, timeouts, and the history written at most this
/// long after a change.
const tick_ms = 250;

export fn umain(lh: u64, chan_h: u64, _: u64, _: u64, _: u64) callconv(.c) noreturn {
    log_h = lh;
    chan = chan_h;
    arena_reg = usys.reservedRegion(&arena_mem, &arena_bits);
    arena_reg.step = 64 << 10;
    arena = mosslib.commit.Bump.init(&arena_reg, arena_mem.len);
    const setup = boot.take(chan_h);
    if (setup.has(.view)) {
        view = setup.cap(.view);
        vbuf = @ptrFromInt(fsc.attachBuf(view).va);
        loadPrefs();
        text_held = usys.memCommitAt(@intFromPtr(&text_mem), text_mem.len).err == .ok;
        if (!text_held) warnf("noticesvc: no memory to read the history and the notices set for later; starting with neither", .{});
        loadHistory();
        loadPlan();
        if (text_held) _ = usys.memDecommitAt(@intFromPtr(&text_mem), text_mem.len);
        text_held = false;
    } else warnf("noticesvc: no folder for the history; the list lasts until sign-out", .{});
    started_ms = usys.nowMs();
    localeSetup(setup.cap(.locale));
    if (!loc_ok) warnf("noticesvc: no way to the session's time zone; a notice set for a time of day is refused (a wait still works)", .{});
    feed_chan = setup.cap(.hubfeed);
    if (feed_chan == 0) logf("noticesvc: no way to the machine's notices in this session (the session manager holds no hub)", .{});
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
                settleStamps();
                const expired = store.expire(wallMs());
                if (expired > 0) logf("noticesvc: {d} expired", .{expired});
                changed();
                zonePoll();
                fireDue();
                hubSync();
                homeCheck();
                settle();
                if (dirty) writeHistory();
                if (prefs_dirty) writePrefs();
                if (plan.serial != plan_serial) writePlan();
            },
            .peer_dead => {
                if (dirty) writeHistory();
                if (prefs_dirty) writePrefs();
                // Each wait written by the wall time it is due now.
                if (plan.n > 0 or plan.serial != plan_serial) writePlan();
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
