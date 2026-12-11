//! notice — the commands a program uses with its session's notice
//! service (user/noticesvc.zig; the guide is docs/notices.md). In every
//! program that runs msh (the shell, mshrun); each says plainly when the
//! program was not given the end it needs, and does nothing else: there
//! is no fallback to printing a notice or logging it.
//!
//! A poster's (`notices`): `notice-send`, `notice-ask`, `notice-list`,
//! `notice-clear`. The control end's (`noticectl`, the top bar's):
//! `notice-rows`, `notice-press`, `notice-dismiss`, `notice-seen`,
//! `notice-changes`. The preferences' (`noticeprefs`, Settings', and
//! answered on the control end too): `notice-prefs`, `notice-quiet`,
//! `notice-mute`, `notice-unmute`, `notice-sources`,
//! `notice-dismiss-all`.
//!
//! A program that holds the preferences end and not the control end
//! asks the control end's questions on the end it holds, and the
//! service refuses them: what that end may do is the service's rule
//! (`notice.endMay`), said once, there, and not guessed at here.
//!
//! Notices set for a later time (lib/noticetime.zig), on a poster's end:
//! `notice-at`, `notice-in`; and `notice-scheduled`, `notice-cancel`,
//! `notice-enable`, which on the control end (where held) reach every
//! one, else this poster's own.
//!
//! The machine's notice hub (user/noticehub.zig), for a system unit
//! given it: `hub-send` and `hub-withdraw` on a source's end
//! (`hubpost`), `hub-rows` on the issuer's (`hubwatch`, every row) or
//! else a source's (its own rows). A session's programs hold neither.
//!
//! The hub's link to other nodes (user/hublink.zig), for whoever holds
//! the machine's init (an administrator's session, the serial console, a
//! system unit given its init): `hub-follow`, `hub-unfollow`,
//! `hub-follows` and `hub-export`. The link service is reached by name
//! through that init, and is the one to say what it will do.
//!
//! Nothing a script passes says who it is: the service knows the end.
//! An option this does not know is refused, not passed along.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const notice = mosslib.notice;
const nt = mosslib.noticetime;
const hub = mosslib.hub;
const mshl = mosslib.mshl;
const hubclient = @import("hubclient.zig");
const Value = mshl.Value;

pub const command_names = [_][]const u8{ "notice-at", "notice-in", "notice-scheduled", "notice-cancel", "notice-enable", "notice-send", "notice-ask", "notice-list", "notice-clear", "notice-rows", "notice-press", "notice-dismiss", "notice-seen", "notice-changes", "notice-prefs", "notice-quiet", "notice-mute", "notice-unmute", "notice-sources", "notice-dismiss-all", "hub-send", "hub-withdraw", "hub-rows", "hub-follow", "hub-unfollow", "hub-follows", "hub-export" };

const End = struct {
    chan: u64 = 0,
    buf: ?[]u8 = null,
    pages: u64,
};
var post: End = .{ .pages = 8 };
var ctl: End = .{ .pages = 64 };
var pref: End = .{ .pages = 16 };

var hub_post: hubclient.End = .{ .pages = 4 };
var hub_watch: hubclient.End = .{ .pages = 16 };
/// This program's init, to be introduced to the hub again when it was
/// started again (`InitRequest.reintroduce`: init knows the program by
/// the badge of this end, and gives only what its unit file gives).
var init_chan: u64 = 0;
/// The machine's init, through which the hub's link service is reached
/// by name: an administrator's session's `sysinit`, else this program's
/// own init (the machine's, for a system unit or the serial console).
var link_init: u64 = 0;

/// The ends this program was handed (0: not handed).
pub fn setup(notices_cap: u64, control_cap: u64, prefs_cap: u64) void {
    post.chan = notices_cap;
    ctl.chan = control_cap;
    pref.chan = prefs_cap;
}

/// The machine's notice hub's ends this program was handed (a system
/// unit's: a source's `hubpost`, the issuer's `hubwatch`).
pub fn setupHub(post_cap: u64, watch_cap: u64, init_cap: u64, machine_init: u64) void {
    hub_post.chan = post_cap;
    hub_watch.chan = watch_cap;
    init_chan = init_cap;
    link_init = if (machine_init != 0) machine_init else init_cap;
}

/// The hub has gone (started again, or stopped): ask init for this
/// program's end of it again, as its unit file gives it under `tag`.
/// Init starts the hub if it is stopped. Whether there is a new end.
fn hubAgain(e: *hubclient.End, tag: shared.CapTag) bool {
    if (init_chan == 0) return false;
    switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, init_chan, .{ .reintroduce = .{ .tag = @intFromEnum(tag), .index = 0 } }, 0)) {
        .ok => |ok| {
            if (ok.rep != .connected or ok.cap == 0) {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                return false;
            }
            e.reset();
            e.chan = ok.cap;
            return true;
        },
        .err => return false,
    }
}

/// The end the preferences are asked on: the control end where held
/// (the bar), else the preferences end (Settings), else none.
fn prefsEnd() ?*End {
    if (ctl.chan != 0) return &ctl;
    if (pref.chan != 0) return &pref;
    return null;
}

/// The end the control end's questions go on: the control end, or the
/// preferences end, where the service refuses them.
fn controlEnd() ?*End {
    return prefsEnd();
}

const sent_result = mshl.resultShape(.int, .string);
const word_result = mshl.resultShape(.string, .string);
const bool_result = mshl.resultShape(.bool, .string);

pub fn signature(name: []const u8) ?mshl.Signature {
    const is = std.mem.eql;
    if (is(u8, name, "notice-send")) return .{ .params = &.{ .{ .name = "title", .shape = .string }, .{ .name = "body", .shape = .string }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = sent_result };
    if (is(u8, name, "notice-ask")) return .{ .params = &.{ .{ .name = "title", .shape = .string }, .{ .name = "body", .shape = .string }, .{ .name = "buttons", .shape = .list }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = word_result };
    if (is(u8, name, "notice-list")) return .{ .ret = .list };
    if (is(u8, name, "notice-at") or is(u8, name, "notice-in")) return .{ .params = &.{ .{ .name = "when", .shape = .{ .one_of = &.{ .int, .string } } }, .{ .name = "title", .shape = .string }, .{ .name = "body", .shape = .{ .one_of = &.{ .string, .record } }, .optional = true }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = sent_result };
    if (is(u8, name, "notice-scheduled")) return .{ .ret = .list };
    if (is(u8, name, "notice-cancel")) return .{ .params = &.{.{ .name = "which", .shape = .{ .one_of = &.{ .int, .string } } }}, .ret = .int };
    if (is(u8, name, "notice-enable")) return .{ .params = &.{ .{ .name = "id", .shape = .int }, .{ .name = "state", .shape = .{ .one_of = &.{ .bool, .string } }, .optional = true } }, .ret = bool_result };
    if (is(u8, name, "notice-clear")) return .{ .params = &.{.{ .name = "which", .shape = .{ .one_of = &.{ .int, .string } }, .optional = true }}, .ret = .int };
    if (is(u8, name, "notice-rows")) return .{ .ret = .list };
    if (is(u8, name, "notice-press")) return .{ .params = &.{ .{ .name = "id", .shape = .int }, .{ .name = "button", .shape = .string } }, .ret = sent_result };
    if (is(u8, name, "notice-dismiss")) return .{ .params = &.{.{ .name = "id", .shape = .int }}, .ret = sent_result };
    if (is(u8, name, "notice-seen")) return .{ .params = &.{.{ .name = "id", .shape = .int, .optional = true }}, .ret = .int };
    if (is(u8, name, "notice-changes")) return .{ .params = &.{ .{ .name = "since", .shape = .int, .optional = true }, .{ .name = "timeout", .shape = .int, .optional = true } }, .ret = .record };
    if (is(u8, name, "notice-prefs")) return .{ .ret = .record };
    if (is(u8, name, "notice-quiet")) return .{ .params = &.{.{ .name = "state", .shape = .{ .one_of = &.{ .bool, .string } }, .optional = true }}, .ret = bool_result };
    if (is(u8, name, "notice-mute") or is(u8, name, "notice-unmute")) return .{ .params = &.{.{ .name = "source", .shape = .string }}, .ret = bool_result };
    if (is(u8, name, "notice-sources")) return .{ .ret = .list };
    if (is(u8, name, "notice-dismiss-all")) return .{ .ret = sent_result };
    if (is(u8, name, "hub-send")) return .{ .params = &.{ .{ .name = "title", .shape = .string }, .{ .name = "body", .shape = .string }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = sent_result };
    if (is(u8, name, "hub-withdraw")) return .{ .params = &.{.{ .name = "key", .shape = .string }}, .ret = sent_result };
    if (is(u8, name, "hub-rows")) return .{ .params = &.{.{ .name = "since", .shape = .int, .optional = true }}, .ret = .list };
    if (is(u8, name, "hub-follow")) return .{ .params = &.{ .{ .name = "node", .shape = .int }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = bool_result };
    if (is(u8, name, "hub-unfollow")) return .{ .params = &.{.{ .name = "node", .shape = .int }}, .ret = bool_result };
    if (is(u8, name, "hub-follows")) return .{ .ret = .record };
    if (is(u8, name, "hub-export")) return .{ .params = &.{.{ .name = "mode", .shape = .string, .optional = true }}, .ret = word_result };
    return null;
}

/// The end's buffer, attached to the service on first use.
fn bufOf(e: *End) ?[]u8 {
    if (e.buf) |b| return b;
    const sh = usys.shmCreate(e.pages);
    if (sh.err != .ok) return null;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(sh.data[0]);
        return null;
    }
    switch (usys.callTyped(shared.NoticeReq, shared.NoticeResp, e.chan, .attach_buf, sh.data[0])) {
        .ok => |rep| if (rep != .done) {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
            return null;
        },
        .err => {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
            return null;
        },
    }
    e.buf = @as([*]u8, @ptrFromInt(m.data[0]))[0 .. e.pages * 4096];
    return e.buf;
}

fn ask(e: *End, req: shared.NoticeReq) ?shared.NoticeResp {
    return switch (usys.callTyped(shared.NoticeReq, shared.NoticeResp, e.chan, req, 0)) {
        .ok => |r| r,
        .err => null,
    };
}

fn whyText(code: u64) []const u8 {
    const r: notice.Refusal = std.enums.fromInt(notice.Refusal, code) orelse .malformed;
    return r.text();
}

const gone_text = "the notice service has gone (the session is ending, or it stopped)";

fn errText(it: *mshl.Interp, text: []const u8) mshl.Error!Value {
    return it.mkResult(false, .{ .str = try it.arena.dupe(u8, text) });
}

fn refused(it: *mshl.Interp, rep: shared.NoticeResp) mshl.Error!Value {
    return switch (rep) {
        .refused => |r| errText(it, whyText(r.why)),
        else => errText(it, "the notice service gave an answer this program does not know"),
    };
}

fn noPoster(it: *mshl.Interp, name: []const u8) mshl.Error {
    return it.fail("{s}: this program holds no `notices` capability: its unit file does not give it the session's notice service", .{name});
}

fn noControl(it: *mshl.Interp, name: []const u8) mshl.Error {
    return it.fail("{s}: this program holds no `noticectl` capability (the notice service's control end, which the top bar holds)", .{name});
}

fn noPrefs(it: *mshl.Interp, name: []const u8) mshl.Error {
    return it.fail("{s}: this program holds neither `noticeprefs` (the notice service's preferences end, which Settings holds) nor `noticectl`", .{name});
}

/// A send's options, into `spec`; the text of what is wrong, or null.
fn options(spec: *notice.Spec, opts: ?Value, allow_buttons: bool) ?[]const u8 {
    const o = opts orelse return null;
    if (o != .record) return "options are a record";
    for (o.record.keys, o.record.vals) |k, v| {
        const is = std.mem.eql;
        if (is(u8, k, "icon")) {
            if (v != .str) return "icon is a string (an icon's name)";
            spec.icon = v.str;
        } else if (is(u8, k, "key")) {
            if (v != .str) return "key is a string";
            spec.key = v.str;
        } else if (is(u8, k, "urgency")) {
            if (v != .str) return "urgency is low, normal or critical";
            spec.urgency = std.meta.stringToEnum(notice.Urgency, v.str) orelse return "urgency is low, normal or critical";
        } else if (is(u8, k, "progress")) {
            const f: f64 = switch (v) {
                .float => |x| x,
                .int => |x| @floatFromInt(x),
                .nothing => {
                    spec.progress = null;
                    continue;
                },
                else => return notice.Refusal.progress_range.text(),
            };
            if (!(f >= 0 and f <= 1)) return notice.Refusal.progress_range.text();
            spec.progress = @intFromFloat(@round(f * 1000));
        } else if (is(u8, k, "expires")) {
            if (v != .int or v.int < 1 or v.int > notice.max_expires_s) return notice.Refusal.expires_range.text();
            spec.expires_s = @intCast(v.int);
        } else if (is(u8, k, "buttons") and allow_buttons) {
            if (buttons(spec, v)) |why| return why;
        } else if (is(u8, k, "timeout") and !allow_buttons) {
            // notice-ask's, read by it.
        } else return "an option this command does not know (icon, urgency, progress, key, buttons, expires; and timeout for notice-ask)";
    }
    return null;
}

fn buttons(spec: *notice.Spec, v: Value) ?[]const u8 {
    if (v != .list) return "buttons are a list: of labels, or of { id, label }";
    if (v.list.len > notice.max_buttons) return notice.Refusal.buttons_many.text();
    for (v.list, 0..) |b, i| {
        switch (b) {
            .str => |s| spec.buttons[i] = .{ .id = s, .label = s },
            .record => |r| {
                const id = r.get("id") orelse return "a button is a label, or { id, label }";
                const label = r.get("label") orelse return "a button is a label, or { id, label }";
                if (id != .str or label != .str) return "a button's id and label are strings";
                spec.buttons[i] = .{ .id = id.str, .label = label.str };
            },
            else => return "a button is a label, or { id, label }",
        }
    }
    spec.nbuttons = @intCast(v.list.len);
    return null;
}

/// Post `spec`: the notice's id, or the refusal as an `err` value.
fn postSpec(it: *mshl.Interp, spec: notice.Spec) mshl.Error!union(enum) { id: u64, answer: Value } {
    const buf = bufOf(&post) orelse return .{ .answer = try errText(it, gone_text) };
    const len = notice.encode(spec, buf) orelse return .{ .answer = try errText(it, "the notice is larger than this program's buffer for it") };
    const rep = ask(&post, .{ .send = .{ .len = len } }) orelse return .{ .answer = try errText(it, gone_text) };
    return switch (rep) {
        .posted => |p| .{ .id = p.id },
        else => .{ .answer = try refused(it, rep) },
    };
}

fn dataValue(it: *mshl.Interp, e: *End, rep: shared.NoticeResp, name: []const u8) mshl.Error!Value {
    const buf = e.buf orelse return it.fail("{s}: no buffer", .{name});
    return switch (rep) {
        .data => |d| blk: {
            if (d.len > buf.len) return it.fail("{s}: the service answered past the buffer", .{name});
            const text = try it.arena.dupe(u8, buf[0..d.len]);
            break :blk it.parseData(text) catch it.fail("{s}: the service's answer is not data", .{name});
        },
        .refused => |r| it.fail("{s}: {s}", .{ name, whyText(r.why) }),
        else => it.fail("{s}: the notice service gave an answer this program does not know", .{name}),
    };
}

/// A schedule's options, into `spec`, `when` and `opts`; the text of
/// what is wrong, or null.
fn schedOptions(spec: *notice.Spec, when: *nt.When, opts: *nt.Options, o: Value) ?[]const u8 {
    if (o != .record) return "options are a record";
    const is = std.mem.eql;
    for (o.record.keys, o.record.vals) |k, v| {
        if (is(u8, k, "icon") or is(u8, k, "key") or is(u8, k, "urgency") or is(u8, k, "expires")) {
            var one = [_][]const u8{k};
            var vals = [_]Value{v};
            if (options(spec, .{ .record = .{ .keys = &one, .vals = &vals } }, false)) |why| return why;
        } else if (is(u8, k, "repeat")) {
            if (v != .str) return "repeat is none, daily, weekdays or weekly";
            when.repeat = std.meta.stringToEnum(nt.Repeat, v.str) orelse return "repeat is none, daily, weekdays or weekly";
        } else if (is(u8, k, "snooze")) {
            if (v != .int or v.int < 0 or v.int > nt.max_snooze_min) return notice.Refusal.snooze_range.text();
            opts.snooze_min = @intCast(v.int);
        } else if (is(u8, k, "dismiss")) {
            if (v != .bool) return "dismiss is true or false";
            opts.dismiss = v.bool;
        } else if (is(u8, k, "alarm")) {
            if (v != .bool) return "alarm is true or false";
            opts.alarm = v.bool;
        } else if (is(u8, k, "enabled")) {
            if (v != .bool) return "enabled is true or false";
            opts.enabled = v.bool;
        } else return "an option this command does not know (icon, urgency, key, expires, repeat, snooze, dismiss, alarm, enabled)";
    }
    return null;
}

/// The end the plan's questions go on: the control end where held (every
/// one), else the poster's (its own).
fn planEnd() ?*End {
    if (ctl.chan != 0) return &ctl;
    if (post.chan != 0) return &post;
    return null;
}

fn noPlan(it: *mshl.Interp, name: []const u8) mshl.Error {
    return it.fail("{s}: this program holds neither `notices` nor `noticectl`: its unit file does not give it the session's notice service", .{name});
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, _: ?Value) mshl.Error!?Value {
    const is = std.mem.eql;
    if (is(u8, name, "notice-at") or is(u8, name, "notice-in")) {
        if (post.chan == 0) return noPoster(it, name);
        var when: nt.When = .{};
        const at = is(u8, name, "notice-at");
        switch (args[0]) {
            .str => |t| if (at) {
                if (!nt.parseAt(t, &when)) return try errText(it, "a time is HH:MM or HH:MM:SS, after a date YYYY-MM-DD if not the next one");
            } else {
                when = .{ .how = .in, .in_s = nt.parseWait(t) orelse return try errText(it, "a wait is seconds, or 90s, 10m, 1h30m, 2h, 1d: from 1 second to a week") };
            },
            .int => |n| {
                if (at) return try errText(it, "a time is HH:MM or HH:MM:SS, after a date YYYY-MM-DD if not the next one");
                if (n < 1 or n > nt.max_in_s) return try errText(it, "a wait is seconds, or 90s, 10m, 1h30m, 2h, 1d: from 1 second to a week");
                when = .{ .how = .in, .in_s = @intCast(n) };
            },
            else => unreachable,
        }
        var spec: notice.Spec = .{ .title = args[1].str };
        var opts: nt.Options = .{};
        var o: ?Value = if (args.len > 3) args[3] else null;
        if (args.len > 2) switch (args[2]) {
            .str => |b| spec.body = b,
            .record => {
                if (o != null) return try errText(it, "options come once, after the body");
                o = args[2];
            },
            else => {},
        };
        if (o) |ov| if (schedOptions(&spec, &when, &opts, ov)) |why| return try errText(it, why);
        if (when.how == .in and when.repeat != .none) return try errText(it, notice.Refusal.when_bad.text());
        const buf = bufOf(&post) orelse return try errText(it, gone_text);
        const len = nt.encode(spec, when, opts, buf) orelse return try errText(it, "the notice is larger than this program's buffer for it");
        const rep = ask(&post, .{ .schedule = .{ .len = len } }) orelse return try errText(it, gone_text);
        return switch (rep) {
            .posted => |p| try it.mkResult(true, .{ .int = @intCast(p.id) }),
            else => try refused(it, rep),
        };
    }
    if (is(u8, name, "notice-scheduled")) {
        const e = planEnd() orelse return noPlan(it, name);
        _ = bufOf(e) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        const rep = ask(e, .scheduled) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return try dataValue(it, e, rep, name);
    }
    if (is(u8, name, "notice-cancel")) {
        const e = planEnd() orelse return noPlan(it, name);
        const buf = bufOf(e) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        var req: shared.NoticeReq = .{ .cancel = .{ .id = 0, .key_len = 0 } };
        switch (args[0]) {
            .int => |n| {
                if (n < 1) return .{ .int = 0 };
                req.cancel.id = @intCast(n);
            },
            .str => |k| {
                if (k.len == 0 or k.len > notice.max_key) return .{ .int = 0 };
                @memcpy(buf[0..k.len], k);
                req.cancel.key_len = k.len;
            },
            else => {},
        }
        const rep = ask(e, req) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return switch (rep) {
            .done => |d| .{ .int = @intCast(d.n) },
            .refused => |r| it.fail("{s}: {s}", .{ name, whyText(r.why) }),
            else => it.fail("{s}: the notice service gave an answer this program does not know", .{name}),
        };
    }
    if (is(u8, name, "notice-enable")) {
        const e = planEnd() orelse return noPlan(it, name);
        if (args[0].int < 1) return try errText(it, notice.Refusal.no_such.text());
        const on: bool = if (args.len > 1) switch (args[1]) {
            .bool => |b| b,
            .str => |w| if (is(u8, w, "on")) true else if (is(u8, w, "off")) false else return try errText(it, "notice-enable takes on or off"),
            else => return try errText(it, "notice-enable takes on or off"),
        } else true;
        const rep = ask(e, .{ .enable = .{ .id = @intCast(args[0].int), .on = @intFromBool(on) } }) orelse return try errText(it, gone_text);
        return switch (rep) {
            .done => try it.mkResult(true, .{ .bool = on }),
            else => try refused(it, rep),
        };
    }
    if (is(u8, name, "notice-send") or is(u8, name, "notice-ask")) {
        if (post.chan == 0) return noPoster(it, name);
        const asking = is(u8, name, "notice-ask");
        var spec: notice.Spec = .{ .title = args[0].str, .body = args[1].str };
        const opts: ?Value = if (asking) (if (args.len > 3) args[3] else null) else (if (args.len > 2) args[2] else null);
        if (options(&spec, opts, !asking)) |why| return try errText(it, why);
        var timeout_ms: u64 = 0;
        if (asking) {
            if (buttons(&spec, args[2])) |why| return try errText(it, why);
            if (spec.nbuttons == 0) return try errText(it, "notice-ask needs at least one button");
            if (opts) |o| if (o.record.get("timeout")) |t| {
                if (t != .int or t.int < 1 or t.int > 24 * 3600) return try errText(it, "timeout is a whole number of seconds, from 1 to a day");
                timeout_ms = @as(u64, @intCast(t.int)) * 1000;
            };
        }
        const id = switch (try postSpec(it, spec)) {
            .id => |id| id,
            .answer => |v| return v,
        };
        if (!asking) return try it.mkResult(true, .{ .int = @intCast(id) });
        // Held by the service until the notice is answered, dismissed,
        // cleared or expired, or the timeout passes. If the service
        // dies, the call ends with it.
        const rep = ask(&post, .{ .wait = .{ .id = id, .timeout_ms = timeout_ms } }) orelse return try errText(it, notice.Outcome.gone.word());
        return switch (rep) {
            .answer => |a| blk: {
                const how = std.enums.fromInt(notice.Outcome, a.how) orelse .gone;
                if (how == .pressed and a.button < spec.nbuttons) break :blk try it.mkResult(true, .{ .str = try it.arena.dupe(u8, spec.buttons[a.button].id) });
                break :blk try errText(it, how.word());
            },
            else => try refused(it, rep),
        };
    }
    if (is(u8, name, "notice-list")) {
        if (post.chan == 0) return noPoster(it, name);
        _ = bufOf(&post) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        const rep = ask(&post, .list) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return try dataValue(it, &post, rep, name);
    }
    if (is(u8, name, "notice-clear")) {
        if (post.chan == 0) return noPoster(it, name);
        const buf = bufOf(&post) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        var req: shared.NoticeReq = .{ .clear = .{ .id = 0, .key_len = 0 } };
        if (args.len > 0) switch (args[0]) {
            .int => |n| {
                if (n < 1) return .{ .int = 0 };
                req.clear.id = @intCast(n);
            },
            .str => |k| {
                if (k.len == 0 or k.len > notice.max_key) return .{ .int = 0 };
                @memcpy(buf[0..k.len], k);
                req.clear.key_len = k.len;
            },
            else => {},
        };
        const rep = ask(&post, req) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return switch (rep) {
            .done => |d| .{ .int = @intCast(d.n) },
            .refused => |r| it.fail("{s}: {s}", .{ name, whyText(r.why) }),
            else => it.fail("{s}: the notice service gave an answer this program does not know", .{name}),
        };
    }
    if (is(u8, name, "notice-rows")) {
        const e = controlEnd() orelse return noControl(it, name);
        _ = bufOf(e) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        const rep = ask(e, .rows) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return try dataValue(it, e, rep, name);
    }
    if (is(u8, name, "notice-press") or is(u8, name, "notice-dismiss")) {
        const e = controlEnd() orelse return noControl(it, name);
        const buf = bufOf(e) orelse return try errText(it, gone_text);
        if (args[0].int < 1) return try errText(it, notice.Refusal.no_such.text());
        const id: u64 = @intCast(args[0].int);
        const req: shared.NoticeReq = if (is(u8, name, "notice-press")) blk: {
            const b = args[1].str;
            if (b.len == 0 or b.len > notice.max_button) return try errText(it, notice.Refusal.no_button.text());
            @memcpy(buf[0..b.len], b);
            break :blk .{ .press = .{ .id = id, .len = b.len } };
        } else .{ .dismiss = .{ .id = id } };
        const rep = ask(e, req) orelse return try errText(it, gone_text);
        return switch (rep) {
            .done => try it.mkResult(true, .{ .int = @intCast(id) }),
            else => try refused(it, rep),
        };
    }
    if (is(u8, name, "notice-seen")) {
        const e = controlEnd() orelse return noControl(it, name);
        const id: u64 = if (args.len > 0) @intCast(@max(args[0].int, 0)) else 0;
        const rep = ask(e, .{ .seen = .{ .id = id } }) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return switch (rep) {
            .done => |d| .{ .int = @intCast(d.n) },
            .refused => |r| it.fail("{s}: {s}", .{ name, whyText(r.why) }),
            else => it.fail("{s}: the notice service gave an answer this program does not know", .{name}),
        };
    }
    if (is(u8, name, "notice-changes")) {
        const e = controlEnd() orelse return noControl(it, name);
        const since: u64 = if (args.len > 0) @intCast(@max(args[0].int, 0)) else 0;
        const timeout: u64 = if (args.len > 1) @intCast(@max(args[1].int, 0)) else 0;
        const rep = ask(e, .{ .changes = .{ .since = since, .timeout_ms = timeout } }) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return switch (rep) {
            .state => |st| try mshl.toValue(it.arena, .{
                .serial = @as(i64, @intCast(st.serial)),
                .unread = @as(i64, @intCast(st.counts & 0xffff_ffff)),
                .live = @as(i64, @intCast(st.counts >> 32)),
                .quiet = st.flags & 1 != 0,
            }),
            .refused => |r| it.fail("{s}: {s}", .{ name, whyText(r.why) }),
            else => it.fail("{s}: the notice service gave an answer this program does not know", .{name}),
        };
    }
    if (is(u8, name, "notice-prefs") or is(u8, name, "notice-sources")) {
        const e = prefsEnd() orelse return noPrefs(it, name);
        _ = bufOf(e) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        const rep = ask(e, if (is(u8, name, "notice-prefs")) .prefs else .sources) orelse return it.fail("{s}: {s}", .{ name, gone_text });
        return try dataValue(it, e, rep, name);
    }
    if (is(u8, name, "notice-quiet")) {
        const e = prefsEnd() orelse return noPrefs(it, name);
        const on: bool = if (args.len > 0) switch (args[0]) {
            .bool => |b| b,
            .str => |w| if (is(u8, w, "on")) true else if (is(u8, w, "off")) false else return try errText(it, "notice-quiet takes on or off"),
            else => return try errText(it, "notice-quiet takes on or off"),
        } else true;
        const rep = ask(e, .{ .set_quiet = .{ .on = @intFromBool(on) } }) orelse return try errText(it, gone_text);
        return switch (rep) {
            .done => try it.mkResult(true, .{ .bool = on }),
            else => try refused(it, rep),
        };
    }
    if (is(u8, name, "notice-mute") or is(u8, name, "notice-unmute")) {
        const e = prefsEnd() orelse return noPrefs(it, name);
        const buf = bufOf(e) orelse return try errText(it, gone_text);
        const src = args[0].str;
        if (!notice.sourceOk(src)) return try errText(it, notice.Refusal.name_bad.text());
        @memcpy(buf[0..src.len], src);
        const rep = ask(e, .{ .mute = .{ .len = src.len, .on = @intFromBool(is(u8, name, "notice-mute")) } }) orelse return try errText(it, gone_text);
        return switch (rep) {
            .done => |d| try it.mkResult(true, .{ .bool = d.n != 0 }),
            else => try refused(it, rep),
        };
    }
    if (is(u8, name, "notice-dismiss-all")) {
        const e = prefsEnd() orelse return noPrefs(it, name);
        const rep = ask(e, .dismiss_all) orelse return try errText(it, gone_text);
        return switch (rep) {
            .done => |d| try it.mkResult(true, .{ .int = @intCast(d.n) }),
            else => try refused(it, rep),
        };
    }
    if (is(u8, name, "hub-send")) {
        if (hub_post.chan == 0) return noHubPost(it, name);
        var spec: notice.Spec = .{ .title = args[0].str, .body = args[1].str };
        var audience: hub.Audience = .everyone;
        if (args.len > 2) {
            if (args[2] != .record) return try errText(it, "options are a record");
            for (args[2].record.keys, args[2].record.vals) |k, v| {
                if (is(u8, k, "audience")) {
                    if (v != .str) return try errText(it, "audience is everyone or admins");
                    audience = std.meta.stringToEnum(hub.Audience, v.str) orelse return try errText(it, "audience is everyone or admins");
                } else if (is(u8, k, "icon") or is(u8, k, "key") or is(u8, k, "urgency") or is(u8, k, "expires")) {
                    var one = [_][]const u8{k};
                    var vals = [_]Value{v};
                    if (options(&spec, .{ .record = .{ .keys = &one, .vals = &vals } }, false)) |why| return try errText(it, why);
                } else return try errText(it, "an option this command does not know (audience, icon, urgency, key, expires)");
            }
        }
        var outcome = hubclient.post(&hub_post, spec, audience);
        if (outcome == .gone and hubAgain(&hub_post, .hubpost)) outcome = hubclient.post(&hub_post, spec, audience);
        return switch (outcome) {
            .seq => |q| try it.mkResult(true, .{ .int = @intCast(q) }),
            .refused => |r| try errText(it, r.text()),
            .gone => try errText(it, hub_gone_text),
        };
    }
    if (is(u8, name, "hub-withdraw")) {
        if (hub_post.chan == 0) return noHubPost(it, name);
        const key = args[0].str;
        if (key.len == 0 or key.len > notice.max_key) return try errText(it, notice.Refusal.key_long.text());
        const n = hubclient.withdraw(&hub_post, key) orelse (if (hubAgain(&hub_post, .hubpost)) hubclient.withdraw(&hub_post, key) else null) orelse return try errText(it, hub_gone_text);
        return try it.mkResult(true, .{ .int = @intCast(n) });
    }
    if (is(u8, name, "hub-rows")) {
        const e = if (hub_watch.chan != 0) &hub_watch else if (hub_post.chan != 0) &hub_post else return it.fail("{s}: this program holds neither `hubwatch` nor `hubpost` (the machine's notice hub, which system units are given)", .{name});
        const since: u64 = if (args.len > 0) @intCast(@max(args[0].int, 0)) else 0;
        const tag: shared.CapTag = if (e == &hub_watch) .hubwatch else .hubpost;
        const text = hubclient.rows(e, since) orelse (if (hubAgain(e, tag)) hubclient.rows(e, since) else null) orelse return it.fail("{s}: {s}", .{ name, hub_gone_text });
        const dup = try it.arena.dupe(u8, text);
        const v = it.parseData(dup) catch return it.fail("{s}: the hub's answer is not data", .{name});
        if (v != .record) return it.fail("{s}: the hub's answer is not data", .{name});
        return v.record.get("rows") orelse it.fail("{s}: the hub's answer is not data", .{name});
    }
    if (is(u8, name, "hub-follow") or is(u8, name, "hub-unfollow") or is(u8, name, "hub-follows") or is(u8, name, "hub-export")) return linkCall(it, name, args);
    return null;
}

const hub_gone_text = "the machine's notice hub has gone (it stopped, or is starting again)";

/// The hub's link service, reached by name through the machine's init
/// (init starts it if it is not running). The channel is the caller's
/// to drop.
fn linkChan(it: *mshl.Interp) mshl.Error!union(enum) { chan: u64, err: Value } {
    if (link_init == 0) return .{ .err = try errText(it, "this program holds no init to reach the hub's link service through") };
    const w = shared.strToWords("hublink");
    return switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, link_init, .{ .connect_named = .{ .a = w[0], .b = w[1] } }, 0)) {
        .ok => |ok| if (ok.rep == .connected and ok.cap != 0) .{ .chan = ok.cap } else blk: {
            if (ok.cap != 0) _ = usys.capDrop(ok.cap);
            break :blk .{ .err = try errText(it, "no link service here: this init has no hublink unit, or would not start it") };
        },
        .err => |e| .{ .err = try errText(it, if (e == .denied) "this init will not hand out the hub's link service" else "no link service here: this init has no hublink unit, or would not start it") },
    };
}

fn linkAsk(chan: u64, req: shared.HubLinkReq, cap: u64) ?shared.HubLinkResp {
    return switch (usys.callTyped(shared.HubLinkReq, shared.HubLinkResp, chan, req, cap)) {
        .ok => |r| r,
        .err => null,
    };
}

const link_gone_text = "the hub's link service did not answer";

fn linkWhy(why: u64) []const u8 {
    const r: hub.LinkRefusal = std.enums.fromInt(hub.LinkRefusal, why) orelse .malformed;
    return r.text();
}

fn linkRefused(it: *mshl.Interp, rep: shared.HubLinkResp) mshl.Error!Value {
    return switch (rep) {
        .refused => |r| try errText(it, linkWhy(r.why)),
        else => try errText(it, "the hub's link service gave an answer this program does not know"),
    };
}

fn linkCall(it: *mshl.Interp, name: []const u8, args: []const Value) mshl.Error!?Value {
    const is = std.mem.eql;
    const lc = switch (try linkChan(it)) {
        .chan => |c| c,
        .err => |v| return v,
    };
    defer _ = usys.capDrop(lc);
    if (is(u8, name, "hub-follow") or is(u8, name, "hub-unfollow")) {
        if (args[0].int < 1 or args[0].int > 0xffff) return try errText(it, hub.LinkRefusal.node_bad.text());
        const node: u64 = @intCast(args[0].int);
        if (is(u8, name, "hub-unfollow")) {
            const rep = linkAsk(lc, .{ .unfollow = .{ .node = node } }, 0) orelse return try errText(it, link_gone_text);
            return switch (rep) {
                .done => try it.mkResult(true, .{ .bool = true }),
                else => try linkRefused(it, rep),
            };
        }
        var flags: u64 = 0;
        if (args.len > 1) {
            if (args[1] != .record) return try errText(it, "options are a record");
            for (args[1].record.keys, args[1].record.vals) |k, v| {
                if (is(u8, k, "audience")) {
                    if (v != .str) return try errText(it, "audience is everyone or admins");
                    const aud = std.meta.stringToEnum(hub.Audience, v.str) orelse return try errText(it, "audience is everyone or admins");
                    if (aud == .everyone) flags |= 1;
                } else if (is(u8, k, "critical")) {
                    if (v != .bool) return try errText(it, "critical is true or false");
                    if (v.bool) flags |= 2;
                } else return try errText(it, "an option this command does not know (audience, critical)");
            }
        }
        const rep = linkAsk(lc, .{ .follow = .{ .node = node, .flags = flags } }, 0) orelse return try errText(it, link_gone_text);
        return switch (rep) {
            .done => |d| try it.mkResult(true, .{ .bool = d.n != 0 }),
            else => try linkRefused(it, rep),
        };
    }
    if (is(u8, name, "hub-export")) {
        var mode: u64 = 3;
        if (args.len > 0) mode = @intFromEnum(std.meta.stringToEnum(hub.Export, args[0].str) orelse return try errText(it, "export is off, everyone or admins"));
        const rep = linkAsk(lc, .{ .set_export = .{ .mode = mode } }, 0) orelse return try errText(it, link_gone_text);
        return switch (rep) {
            .done => |d| try it.mkResult(true, .{ .str = @tagName(std.enums.fromInt(hub.Export, d.n) orelse .off) }),
            else => try linkRefused(it, rep),
        };
    }
    if (is(u8, name, "hub-follows")) {
        const pages = 4;
        const sh = usys.shmCreate(pages);
        if (sh.err != .ok) return it.fail("{s}: no memory for the answer", .{name});
        const m = usys.shmMap(sh.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(sh.data[0]);
            return it.fail("{s}: no memory for the answer", .{name});
        }
        defer {
            _ = usys.shmUnmap(m.data[0]);
            _ = usys.capDrop(sh.data[0]);
        }
        // The buffer goes with the request (a copy of the cap: ours stays,
        // to read the answer with).
        const rep = linkAsk(lc, .list, sh.data[0]) orelse return it.fail("{s}: {s}", .{ name, link_gone_text });
        const buf = @as([*]const u8, @ptrFromInt(m.data[0]))[0 .. pages * 4096];
        return switch (rep) {
            .data => |d| blk: {
                if (d.len > buf.len) return it.fail("{s}: the answer is larger than its buffer", .{name});
                const text = try it.arena.dupe(u8, buf[0..d.len]);
                const v = it.parseData(text) catch return it.fail("{s}: the link service's answer is not data", .{name});
                break :blk v;
            },
            .refused => |r| it.fail("{s}: {s}", .{ name, linkWhy(r.why) }),
            else => it.fail("{s}: the link service gave an answer this program does not know", .{name}),
        };
    }
    return null;
}

fn noHubPost(it: *mshl.Interp, name: []const u8) mshl.Error {
    return it.fail("{s}: this program holds no `hubpost` capability: its unit file does not give it the machine's notice hub", .{name});
}

// ------------------------------------------------------------ for the bar
//
// The top bar's Zig side (user/barnotices.zig) drives the control end
// directly, on its 100 ms tick: the same end and buffer the control
// commands use. `null` is a call that failed: the service has gone.

pub fn controlHeld() bool {
    return ctl.chan != 0;
}

pub const State = struct { serial: u64, unread: u64, live: u64, quiet: bool };

pub fn controlChanges(since: u64) ?State {
    if (ctl.chan == 0) return null;
    return switch (ask(&ctl, .{ .changes = .{ .since = since, .timeout_ms = 0 } }) orelse return null) {
        .state => |st| .{ .serial = st.serial, .unread = st.counts & 0xffff_ffff, .live = st.counts >> 32, .quiet = st.flags & 1 != 0 },
        else => null,
    };
}

/// Do not disturb on or off: the bar's switch in the list's header.
pub fn controlSetQuiet(on: bool) Outcome {
    return outcomeOf(ask(&ctl, .{ .set_quiet = .{ .on = @intFromBool(on) } }));
}

/// The rows as the service wrote them (mshl data), valid until the next
/// call on the control end.
pub fn controlRows() ?[]const u8 {
    const buf = bufOf(&ctl) orelse return null;
    return switch (ask(&ctl, .rows) orelse return null) {
        .data => |d| if (d.len <= buf.len) buf[0..d.len] else null,
        else => null,
    };
}

pub const Outcome = enum { done, refused, gone };

pub fn controlPress(id: u64, button: []const u8) Outcome {
    const buf = bufOf(&ctl) orelse return .gone;
    if (button.len == 0 or button.len > notice.max_button) return .refused;
    @memcpy(buf[0..button.len], button);
    return outcomeOf(ask(&ctl, .{ .press = .{ .id = id, .len = button.len } }));
}

pub fn controlDismiss(id: u64) Outcome {
    return outcomeOf(ask(&ctl, .{ .dismiss = .{ .id = id } }));
}

pub fn controlSeen(id: u64) Outcome {
    return outcomeOf(ask(&ctl, .{ .seen = .{ .id = id } }));
}

fn outcomeOf(rep: ?shared.NoticeResp) Outcome {
    const r = rep orelse return .gone;
    return if (r == .done) .done else .refused;
}

// ------------------------------------------------------------ for a host
//
// A program that posts on its own account, not as a script's command
// (the shell, when a long command ends): the same end, the same buffer.

pub fn posterHeld() bool {
    return post.chan != 0;
}

pub const Posted = union(enum) { id: u64, refused: []const u8 };

/// Post `spec` on this program's `notices` end: its id, or the words of
/// why not (a refusal, or the service gone).
pub fn hostPost(spec: notice.Spec) Posted {
    const buf = bufOf(&post) orelse return .{ .refused = gone_text };
    const len = notice.encode(spec, buf) orelse return .{ .refused = "the notice is larger than this program's buffer for it" };
    const rep = ask(&post, .{ .send = .{ .len = len } }) orelse return .{ .refused = gone_text };
    return switch (rep) {
        .posted => |p| .{ .id = p.id },
        .refused => |r| .{ .refused = whyText(r.why) },
        else => .{ .refused = "the notice service gave an answer this program does not know" },
    };
}
