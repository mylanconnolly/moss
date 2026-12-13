//! notice — the notice service's own logic, kept here so the host can
//! test it: what a notice is, the limits a poster is held to, the list
//! and what happens to a notice in it, and the two texts the service
//! writes (the lists it answers with, and the history it keeps in the
//! user's home). user/noticesvc.zig is the service around it; the
//! commands (user/noticecmds.zig) write the wire form of a send with
//! `encode` here and word a refusal with `Refusal.text`.
//!
//! A notice is data the top bar draws, never the sender's widgets: a
//! title, a body, an icon's name, an urgency, a progress, up to three
//! buttons, a key and an expiry. Who posted it is not in the notice the
//! poster sends: the service stamps it from the end the request came
//! on, which init introduced by the unit's name.
//!
//! The states: a notice is `live` (in the list, read or not) until the
//! poster clears it (`cleared`), the user dismisses it (`dismissed`) or
//! presses one of its buttons (`answered`), or its time runs out
//! (`expired`). Every notice, live or not, is kept up to `max_notices`;
//! past that the oldest that is no longer live goes first. A notice's
//! buttons are alive while the end that posted it is: when that end
//! dies (the program exited) the notice stays in the list without them.

const std = @import("std");
const mshl = @import("mshl.zig");

pub const max_title = 80;
pub const max_body = 400;
pub const max_buttons = 3;
/// A button's label, and its id.
pub const max_button = 24;
pub const max_icon = 32;
pub const max_key = 32;
/// A unit's name, as init introduced it.
pub const max_name = 24;
/// A source as muting names it: a unit's name, and for a notice from
/// another node `@node` and its number after it (`net@node2`), which no
/// unit's name can be (`sourceId`).
pub const max_source = max_name + 10;
pub const max_live_per_sender = 20;
/// Every notice the list keeps, live or not.
pub const max_notices = 200;
/// The send rate: a burst of this many, then `per_second` a second.
pub const burst = 10;
pub const per_second = 2;
/// The longest expiry a notice may ask for: a week.
pub const max_expires_s: u32 = 7 * 24 * 3600;
pub const max_senders = 32;
/// The history file's format.
pub const history_version = 1;
/// The preferences file's format, and how many sources may be muted.
pub const prefs_version = 1;
pub const max_muted = 64;

// ------------------------------------------------------------ stamps
//
// A notice's time (`at`, `expires`) is Unix milliseconds when the
// machine knows the time. Before it does (a Pi has no clock of its own:
// the time comes from the network some seconds into the boot) it is the
// milliseconds since boot, marked with `uptime_mark`, and when the time
// becomes known the keeper of the notice converts it (`settle`): the
// wall time it was is the boot's wall time plus the uptime it was, the
// same as now less how long ago, with no guess. Until 2026-12-11 an
// unknown time was stored as the bare uptime, and the bar showed the
// hub's first notices, posted 8 s into a boot, as 20,000 days old.
//
// The mark is bit 62: the stamp stays a positive i64 on the wire.

pub const uptime_mark: u64 = 1 << 62;

/// The time now as a notice keeps it: the wall time, or the uptime
/// marked as such when the wall time is not known.
pub fn stampNow(wall_ms: ?u64, mono_ms: u64) u64 {
    return wall_ms orelse (mono_ms | uptime_mark);
}

pub fn isUptime(t: u64) bool {
    return t & uptime_mark != 0;
}

/// A stamp in wall time, given the boot's wall time (the clock's
/// `boot_epoch_ms`: wall now = boot_epoch + uptime now). A wall stamp,
/// and 0 (none), as they are.
pub fn settled(t: u64, boot_epoch_ms: u64) u64 {
    if (!isUptime(t)) return t;
    return boot_epoch_ms + (t & ~uptime_mark);
}

/// How long ago `at` was, in ms, against `now` (both stamps): null when
/// one is wall time and the other uptime (an age is never measured
/// across the clock becoming known) or `at` is none.
pub fn ageMs(now: u64, at: u64) ?u64 {
    if (at == 0 or isUptime(now) != isUptime(at)) return null;
    return (now & ~uptime_mark) -| (at & ~uptime_mark);
}

pub const Urgency = enum(u8) { low = 0, normal = 1, critical = 2 };
pub const Kind = enum(u8) { app = 0, system = 1, node = 2 };
pub const State = enum(u8) { live = 0, cleared = 1, dismissed = 2, answered = 3, expired = 4 };

/// How a wait for an answer ended.
pub const Outcome = enum(u64) {
    pressed = 1,
    dismissed = 2,
    expired = 3,
    /// The poster cleared it (another of its own requests did).
    cleared = 4,
    timed_out = 5,
    /// Not in the list any more: dropped from a full history.
    gone = 6,

    /// The word a script reads (`notice-ask`'s `err` value).
    pub fn word(o: Outcome) []const u8 {
        return switch (o) {
            .pressed => "pressed",
            .dismissed => "dismissed",
            .expired => "expired",
            .cleared => "cleared",
            .timed_out => "timed-out",
            .gone => "gone",
        };
    }
};

/// Why the service did not do what it was asked. Said in words by the
/// commands: a refusal is never silent, and nothing is cut to fit.
pub const Refusal = enum(u64) {
    malformed = 1,
    title_empty,
    title_long,
    body_long,
    icon_long,
    key_long,
    buttons_many,
    button_long,
    button_empty,
    button_twice,
    not_utf8,
    control_char,
    progress_range,
    expires_range,
    critical,
    too_fast,
    too_many,
    full,
    no_such,
    not_yours,
    no_buffer,
    busy,
    sender_gone,
    no_button,
    not_named,
    too_big,
    name_bad,
    muted_full,
    /// The hub's own (lib/hub.zig): an end of another node's hub when
    /// that node shares nothing, and a relayed row of a start of the
    /// other hub this hub has not been told of.
    not_exported,
    stale,
    /// A notice set for a later time (lib/noticetime.zig, round 6).
    sched_shape,
    sched_many,
    sched_full,
    when_bad,
    when_past,
    no_clock,
    not_alarm,
    snooze_range,
    no_zone,

    pub fn text(r: Refusal) []const u8 {
        return switch (r) {
            .malformed => "the request was not a notice the service could read",
            .title_empty => "a notice needs a title",
            .title_long => "the title is longer than 80 bytes",
            .body_long => "the body is longer than 400 bytes",
            .icon_long => "the icon's name is longer than 32 bytes",
            .key_long => "the key is longer than 32 bytes",
            .buttons_many => "a notice has at most 3 buttons",
            .button_long => "a button's label or id is longer than 24 bytes",
            .button_empty => "a button needs a label and an id",
            .button_twice => "two buttons have the same id",
            .not_utf8 => "the text is not valid UTF-8",
            .control_char => "the text holds a control character (a line break, a tab, an escape)",
            .progress_range => "progress is a number from 0 to 1",
            .expires_range => "expires is a whole number of seconds from 1 to a week",
            .critical => "only the system may post a critical notice",
            .too_fast => "too many notices at once: this program may post 10 at a time, then 2 a second",
            .too_many => "this program has 20 notices in the list: clear one, or update one by its key",
            .full => "the list is full of notices nobody has cleared",
            .no_such => "there is no such notice",
            .not_yours => "that is not this end's to ask",
            .no_buffer => "the service has no buffer from this program",
            .busy => "too many are waiting for answers",
            .sender_gone => "the program that posted it has gone, and nobody would hear the answer",
            .no_button => "that notice has no such button",
            .not_named => "this end was not introduced by init",
            .too_big => "the answer is larger than the program's buffer",
            .name_bad => "a source's name is 1 to 24 bytes of text (and `@node` and a number after it, for another node's)",
            .muted_full => "64 sources are muted already: unmute one first",
            .not_exported => "that node does not share its notices",
            .stale => "the rows are from a start of that node's hub this hub was not told of",
            .sched_shape => "a notice set for a later time has no buttons or progress of its program's (its program may not be there to hear them; snooze and dismiss are the service's)",
            .sched_many => "this program has 50 notices waiting for their time: cancel one",
            .sched_full => "the service holds 200 notices waiting for their time",
            .when_bad => "that is not a time: a time of day is HH:MM or HH:MM:SS, a date YYYY-MM-DD, a wait from 1 second to a week, and only a time of day repeats",
            .when_past => "that time has passed",
            .no_clock => "this machine does not know the time yet",
            .not_alarm => "only a program whose unit file lets it set alarms may make a notice break through do not disturb",
            .snooze_range => "snooze is a whole number of minutes from 1 to 60",
            .no_zone => "the notice service has no way to the session's time zone, so it cannot set a time of day (a wait still works)",
        };
    }
};

/// Text of at most `n` bytes, in place.
pub fn Str(comptime n: usize) type {
    return struct {
        buf: [n]u8 = undefined,
        len: u16 = 0,

        const Self = @This();
        pub fn get(s: *const Self) []const u8 {
            return s.buf[0..s.len];
        }
        pub fn set(s: *Self, v: []const u8) void {
            const k = @min(v.len, n);
            @memcpy(s.buf[0..k], v[0..k]);
            s.len = @intCast(k);
        }
        pub fn eql(s: *const Self, v: []const u8) bool {
            return std.mem.eql(u8, s.get(), v);
        }
    };
}

pub const Button = struct {
    id: Str(max_button) = .{},
    label: Str(max_button) = .{},
};

pub const Notice = struct {
    id: u64 = 0,
    origin: Kind = .app,
    /// The unit that posted it, as init named it.
    sender: Str(max_name) = .{},
    /// The node it came from (0: this machine).
    node: u64 = 0,
    title: Str(max_title) = .{},
    body: Str(max_body) = .{},
    icon: Str(max_icon) = .{},
    key: Str(max_key) = .{},
    buttons: [max_buttons]Button = @splat(.{}),
    nbuttons: u8 = 0,
    urgency: Urgency = .normal,
    /// Thousandths, or none.
    progress: ?u16 = null,
    /// When it was posted (or last updated by its key), and when it
    /// expires (0: never), in the service's clock: milliseconds since
    /// 1970 when the machine knows the time.
    at: u64 = 0,
    expires: u64 = 0,
    read: bool = false,
    state: State = .live,
    /// The pressed button's index, when `answered`.
    answer: u8 = 0,
    /// The end that posted it, while that end lives: its buttons can
    /// be pressed only then. 0 once it has died, and for a notice read
    /// back from the history.
    conn: u64 = 0,
    /// A machine notice's sequence number at the hub (lib/hub.zig), in
    /// the hub's start the store's `hub_nonce` names; 0 for every other.
    hub: u64 = 0,
    /// A notice set for a later time (lib/noticetime.zig) when it came
    /// due: its buttons are the service's own (`snooze`, `dismiss`),
    /// which the service carries out itself, so they work with nobody
    /// listening. `snooze_min` is the snooze's minutes (0: no snooze).
    owned: bool = false,
    snooze_min: u8 = 0,
    /// It may break through do not disturb: an alarm or timer from a
    /// unit whose file lets it set alarms (`alarms: true`).
    alarm: bool = false,
    /// When it was due (wall ms), for one that came due late (the
    /// session was down, the clock was set past it); 0 when on time.
    late: u64 = 0,

    pub fn live(n: *const Notice) bool {
        return n.state == .live;
    }

    /// The name it is muted and counted by (`sourceId`): its sender, and
    /// the node after it when it came from another node.
    pub fn source(n: *const Notice, buf: *[max_source]u8) []const u8 {
        return sourceId(buf, n.sender.get(), n.node);
    }
};

/// A send, as the poster asked for it: slices into the request buffer.
pub const Spec = struct {
    title: []const u8,
    body: []const u8 = "",
    icon: []const u8 = "",
    key: []const u8 = "",
    urgency: Urgency = .normal,
    progress: ?u16 = null,
    expires_s: u32 = 0,
    buttons: [max_buttons]struct { id: []const u8 = "", label: []const u8 = "" } = @splat(.{}),
    nbuttons: u8 = 0,
};

// ------------------------------------------------------------ the wire

const wire_version = 1;
const wire_head = 10;

/// The send's wire form, written by the commands into the buffer the
/// service reads: a version, the urgency, the number of buttons, a
/// flag for progress, the progress, the expiry, then each text as a
/// 16-bit length and its bytes (title, body, icon, key, and an id and
/// a label per button). Null when `out` is too small.
pub fn encode(spec: Spec, out: []u8) ?usize {
    if (out.len < wire_head) return null;
    out[0] = wire_version;
    out[1] = @intFromEnum(spec.urgency);
    out[2] = spec.nbuttons;
    out[3] = @intFromBool(spec.progress != null);
    std.mem.writeInt(u16, out[4..6], spec.progress orelse 0, .little);
    std.mem.writeInt(u32, out[6..10], spec.expires_s, .little);
    var at: usize = wire_head;
    const texts = [_][]const u8{ spec.title, spec.body, spec.icon, spec.key };
    for (texts) |t| at = put(out, at, t) orelse return null;
    for (spec.buttons[0..@min(spec.nbuttons, max_buttons)]) |b| {
        at = put(out, at, b.id) orelse return null;
        at = put(out, at, b.label) orelse return null;
    }
    return at;
}

fn put(out: []u8, at: usize, t: []const u8) ?usize {
    if (t.len > 0xffff or at + 2 + t.len > out.len) return null;
    std.mem.writeInt(u16, out[at..][0..2], @intCast(t.len), .little);
    @memcpy(out[at + 2 .. at + 2 + t.len], t);
    return at + 2 + t.len;
}

fn take(in: []const u8, at: *usize) ?[]const u8 {
    if (at.* + 2 > in.len) return null;
    const n = std.mem.readInt(u16, in[at.*..][0..2], .little);
    if (at.* + 2 + n > in.len) return null;
    const t = in[at.* + 2 .. at.* + 2 + n];
    at.* += 2 + n;
    return t;
}

/// Read a send from the buffer: its shape only (`validate` says
/// whether the service takes it). Every length is checked against what
/// is there; a send that is not one is `malformed`.
pub fn decode(in: []const u8) Err!Spec {
    if (in.len < wire_head or in[0] != wire_version) return error.malformed;
    const urgency = std.enums.fromInt(Urgency, in[1]) orelse return error.malformed;
    const nb = in[2];
    if (nb > max_buttons) return error.buttons_many;
    if (in[3] > 1) return error.malformed;
    const prog = std.mem.readInt(u16, in[4..6], .little);
    var spec: Spec = .{
        .title = "",
        .urgency = urgency,
        .progress = if (in[3] == 1) prog else null,
        .expires_s = std.mem.readInt(u32, in[6..10], .little),
        .nbuttons = nb,
    };
    var at: usize = wire_head;
    spec.title = take(in, &at) orelse return error.malformed;
    spec.body = take(in, &at) orelse return error.malformed;
    spec.icon = take(in, &at) orelse return error.malformed;
    spec.key = take(in, &at) orelse return error.malformed;
    for (spec.buttons[0..nb]) |*b| {
        b.id = take(in, &at) orelse return error.malformed;
        b.label = take(in, &at) orelse return error.malformed;
    }
    if (at != in.len) return error.malformed;
    return spec;
}

fn textOk(t: []const u8) ?Refusal {
    if (!std.unicode.utf8ValidateSlice(t)) return .not_utf8;
    for (t) |c| if (c < 0x20 or c == 0x7f) return .control_char;
    // C1 controls, U+0080..U+009F, written as C2 80..C2 9F.
    var i: usize = 0;
    while (i + 1 < t.len) : (i += 1) {
        if (t[i] == 0xc2 and t[i + 1] >= 0x80 and t[i + 1] <= 0x9f) return .control_char;
    }
    return null;
}

/// Whether the service takes this send from a poster of `kind`. Every
/// limit is a refusal with its reason, never a cut.
pub fn validate(spec: Spec, kind: Kind) ?Refusal {
    if (spec.title.len == 0) return .title_empty;
    if (spec.title.len > max_title) return .title_long;
    if (spec.body.len > max_body) return .body_long;
    if (spec.icon.len > max_icon) return .icon_long;
    if (spec.key.len > max_key) return .key_long;
    if (spec.nbuttons > max_buttons) return .buttons_many;
    for (spec.buttons[0..spec.nbuttons], 0..) |b, i| {
        if (b.id.len == 0 or b.label.len == 0) return .button_empty;
        if (b.id.len > max_button or b.label.len > max_button) return .button_long;
        for (spec.buttons[0..i]) |o| if (std.mem.eql(u8, o.id, b.id)) return .button_twice;
    }
    inline for (.{ "title", "body", "icon", "key" }) |f| if (textOk(@field(spec, f))) |r| return r;
    for (spec.buttons[0..spec.nbuttons]) |b| {
        if (textOk(b.id)) |r| return r;
        if (textOk(b.label)) |r| return r;
    }
    if (spec.progress) |p| if (p > 1000) return .progress_range;
    if (spec.expires_s > max_expires_s) return .expires_range;
    if (spec.urgency == .critical and kind == .app) return .critical;
    return null;
}

// ------------------------------------------------------------ preferences

/// Whether `name` may name a source: what init could have introduced (a
/// unit's name, 1 to 24 bytes of text without controls).
pub fn nameOk(name: []const u8) bool {
    return name.len > 0 and name.len <= max_name and textOk(name) == null;
}

/// Whether `name` may name a source to mute: a unit's name, or one with
/// a node after it (`sourceId`).
pub fn sourceOk(name: []const u8) bool {
    return name.len > 0 and name.len <= max_source and textOk(name) == null;
}

/// The name a source is muted and counted by: the unit's name for a
/// notice of this machine, and `NAME@nodeN` for one another node's hub
/// posted (a unit `net` there is not this machine's `net`). Into `buf`.
pub fn sourceId(buf: *[max_source]u8, name: []const u8, node: u64) []const u8 {
    if (node == 0) {
        const k = @min(name.len, max_source);
        @memcpy(buf[0..k], name[0..k]);
        return buf[0..k];
    }
    return std.fmt.bufPrint(buf, "{s}@node{d}", .{ name[0..@min(name.len, max_name)], node }) catch buf[0..0];
}

/// What the user chose about what is shown, owned by the service and
/// kept in its own folder (`state/notices/prefs.msh`): do not disturb,
/// and the sources whose notices are kept quiet. Changed only by a
/// request on a preferences or control end.
pub const Prefs = struct {
    /// Do not disturb: no banner but a critical one. Notices are still
    /// listed and counted.
    quiet: bool = false,
    muted: [max_muted]Str(max_source) = undefined,
    nmuted: usize = 0,

    pub fn isMuted(p: *const Prefs, name: []const u8) bool {
        for (p.muted[0..p.nmuted]) |*m| if (m.eql(name)) return true;
        return false;
    }

    /// Mute (`on`) or unmute `name`: whether that changed anything.
    pub fn mute(p: *Prefs, name: []const u8, on: bool) Err!bool {
        if (!sourceOk(name)) return error.name_bad;
        for (p.muted[0..p.nmuted], 0..) |*m, i| {
            if (!m.eql(name)) continue;
            if (on) return false;
            std.mem.copyForwards(Str(max_source), p.muted[i .. p.nmuted - 1], p.muted[i + 1 .. p.nmuted]);
            p.nmuted -= 1;
            return true;
        }
        if (!on) return false;
        if (p.nmuted == max_muted) return error.muted_full;
        p.muted[p.nmuted] = .{};
        p.muted[p.nmuted].set(name);
        p.nmuted += 1;
        return true;
    }

    /// Whether a notice of this urgency from this source counts as
    /// unread for the bell: a muted source's do not, unless critical.
    pub fn counts(p: *const Prefs, urgency: Urgency, sender: []const u8) bool {
        return urgency == .critical or !p.isMuted(sender);
    }

    /// The muted names as an mshl list.
    fn mutedValue(p: *const Prefs, a: std.mem.Allocator) mshl.Error!mshl.Value {
        const items = try a.alloc(mshl.Value, p.nmuted);
        for (p.muted[0..p.nmuted], items) |*m, *it| it.* = try str(a, m.get());
        return .{ .list = items };
    }

    /// What a preferences end reads: `{ quiet, muted }`.
    pub fn value(p: *const Prefs, a: std.mem.Allocator) mshl.Error!mshl.Value {
        return rec(a, &.{ "quiet", "muted" }, &.{ .{ .bool = p.quiet }, try p.mutedValue(a) });
    }

    /// The file: `{ version, quiet, muted }`.
    pub fn fileValue(p: *const Prefs, a: std.mem.Allocator) mshl.Error!mshl.Value {
        return rec(a, &.{ "version", "quiet", "muted" }, &.{ .{ .int = prefs_version }, .{ .bool = p.quiet }, try p.mutedValue(a) });
    }

    /// Read the file back, strictly: anything not as this service wrote
    /// it (another version, a key missing, a name that is not one, the
    /// same name twice, more than 64) is refused whole, and the
    /// preferences are the defaults.
    pub fn load(p: *Prefs, v: mshl.Value) error{Invalid}!void {
        p.* = .{};
        errdefer p.* = .{};
        if (v != .record) return error.Invalid;
        if (intOf(v.record.get("version")) != prefs_version) return error.Invalid;
        if (v.record.keys.len != 3) return error.Invalid;
        p.quiet = boolOf(v.record.get("quiet")) orelse return error.Invalid;
        const l = v.record.get("muted") orelse return error.Invalid;
        if (l != .list or l.list.len > max_muted) return error.Invalid;
        for (l.list) |item| {
            const name = if (item == .str) item.str else return error.Invalid;
            if (p.isMuted(name)) return error.Invalid;
            if (!(p.mute(name, true) catch return error.Invalid)) return error.Invalid;
        }
    }
};

/// The banner stamp: whether a notice may show as a banner, decided
/// here once, from the urgency, do not disturb and the muted sources.
/// The service stamps every row it answers with it; the bar obeys the
/// stamp and does not decide again. `critical` always may (it pierces
/// do not disturb and a mute: it is the system's alone); `low` never
/// does; `normal` may unless do not disturb is on or its source is
/// muted.
///
/// An alarm (a notice set for a later time by a unit whose file lets it
/// set alarms, `alarm: true`) of urgency `normal` breaks through do not
/// disturb, as an alarm clock does; a mute still holds it, since the
/// user named that application.
pub fn mayBanner(p: *const Prefs, urgency: Urgency, sender: []const u8, alarm: bool) bool {
    return switch (urgency) {
        .critical => true,
        .low => false,
        .normal => (!p.quiet or alarm) and !p.isMuted(sender),
    };
}

// ------------------------------------------------------------ the ends

/// The three kinds of end init introduces: a poster's (`notices`), the
/// control end (`noticectl`, the top bar's) and the preferences end
/// (`noticeprefs`, Settings').
pub const EndKind = enum { poster, control, prefs };

/// What an end may ask (shared.NoticeReq, by the same names).
pub const Op = enum { attach_buf, send, list, clear, wait, rows, seen, dismiss, press, changes, prefs, set_quiet, mute, sources, dismiss_all, schedule, scheduled, cancel, enable };

/// Whether an end of this kind may ask this: the service's one rule of
/// who may do what. A poster posts and sees its own. The control end
/// reads every notice and answers for the user, and sets the
/// preferences (the bar's do-not-disturb switch). The preferences end
/// sets the preferences, names the sources and their counts, and
/// clears the whole list, and no more: it reads no notice's text and
/// presses no button.
pub fn endMay(kind: EndKind, op: Op) bool {
    return switch (op) {
        .attach_buf => true,
        .send, .list, .clear, .wait => kind == .poster,
        .rows, .seen, .dismiss, .press, .changes => kind == .control,
        .prefs, .set_quiet, .mute, .sources, .dismiss_all => kind != .poster,
        // Notices set for a later time: a poster sets its own, and lists,
        // cancels and switches its own; the control end every one.
        .schedule => kind == .poster,
        .scheduled, .cancel, .enable => kind != .prefs,
    };
}

// ------------------------------------------------------------ for posters

/// `text` made fit for a notice of at most `max` bytes, into `out`:
/// control characters (C0, DEL, C1) become spaces, bytes that are not
/// UTF-8 become `?`, and a text too long is cut on a character boundary
/// and ends with an ellipsis. What a poster that shows the user's own
/// words (a command line, an error) does before it sends, since the
/// service refuses rather than cuts. `out` must hold `max` bytes.
pub fn fitText(out: []u8, text: []const u8, max: usize) []const u8 {
    const ell = "\u{2026}";
    const cap = @min(max, out.len);
    var n: usize = 0;
    var i: usize = 0;
    var cut = false;
    while (i < text.len) {
        // One character of the input, made safe, in `ch`.
        var ch: [4]u8 = undefined;
        var cl: usize = 1;
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (len == 0 or i + len > text.len or !std.unicode.utf8ValidateSlice(text[i .. i + len])) {
            ch[0] = '?';
            i += 1;
        } else {
            const cp = std.unicode.utf8Decode(text[i .. i + len]) catch '?';
            if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) {
                ch[0] = ' ';
            } else {
                @memcpy(ch[0..len], text[i .. i + len]);
                cl = len;
            }
            i += len;
        }
        if (n + cl > cap) {
            cut = true;
            break;
        }
        @memcpy(out[n .. n + cl], ch[0..cl]);
        n += cl;
    }
    if (!cut) return out[0..n];
    // Make room for the ellipsis: back off whole characters.
    if (cap < ell.len) return out[0..0];
    while (n + ell.len > cap) {
        n -= 1;
        while (n > 0 and out[n] & 0xc0 == 0x80) n -= 1;
    }
    @memcpy(out[n .. n + ell.len], ell);
    return out[0 .. n + ell.len];
}

/// The Terminal's notice for a long command: whether to post one. A
/// command that took at least `threshold_s` seconds (0: never) and
/// ended while the window was not focused. `focused` null is a console
/// that could not say (a serial line, no window): nothing is posted.
pub fn longCommandPosts(elapsed_ms: u64, threshold_s: u64, focused: ?bool) bool {
    if (threshold_s == 0) return false;
    if (elapsed_ms < threshold_s * 1000) return false;
    const f = focused orelse return false;
    return !f;
}

/// The long command's notice, written into `title_buf` (80 bytes) and
/// `body_buf` (400): "Finished: COMMAND" and "Took 12 s." or "Took 2
/// min 5 s. It failed: ERROR", each cut to fit.
pub fn longCommandText(title_buf: *[max_title]u8, body_buf: *[max_body]u8, command: []const u8, elapsed_ms: u64, failed: ?[]const u8) struct { title: []const u8, body: []const u8 } {
    const head = "Finished: ";
    @memcpy(title_buf[0..head.len], head);
    const cmd = fitText(title_buf[head.len..], command, max_title - head.len);
    var took: [48]u8 = undefined;
    const t = tookText(&took, elapsed_ms);
    var raw: [max_body + 64]u8 = undefined;
    const joined = if (failed) |why|
        std.fmt.bufPrint(&raw, "Took {s}. It failed: {s}", .{ t, why[0..@min(why.len, max_body)] }) catch raw[0..0]
    else
        std.fmt.bufPrint(&raw, "Took {s}.", .{t}) catch raw[0..0];
    return .{ .title = title_buf[0 .. head.len + cmd.len], .body = fitText(body_buf, joined, max_body) };
}

fn tookText(buf: []u8, ms: u64) []const u8 {
    const s = ms / 1000;
    if (s < 60) return std.fmt.bufPrint(buf, "{d} s", .{s}) catch "";
    if (s < 3600) return std.fmt.bufPrint(buf, "{d} min {d} s", .{ s / 60, s % 60 }) catch "";
    return std.fmt.bufPrint(buf, "{d} h {d} min", .{ s / 3600, (s % 3600) / 60 }) catch "";
}

// ------------------------------------------------------------ the list

const Sender = struct {
    name: Str(max_name) = .{},
    used: bool = false,
    /// Sends it may make now, in thousandths.
    milli: u32 = burst * 1000,
    at_ms: u64 = 0,
};

pub const Posted = struct { id: u64, replaced: bool };

/// How a notice set for a later time is put in the list when it comes
/// due (`Store.putScheduled`).
pub const Owned = struct {
    snooze_min: u8 = 0,
    dismiss: bool = false,
    alarm: bool = false,
    late_ms: u64 = 0,
};

/// "Snooze 10 min", for a snooze of 1 to 60 minutes.
pub fn snoozeLabel(min: u8) []const u8 {
    const labels = comptime blk: {
        var l: [61][]const u8 = undefined;
        for (&l, 0..) |*x, i| x.* = std.fmt.comptimePrint("Snooze {d} min", .{i});
        break :blk l;
    };
    return labels[@min(min, 60)];
}

pub const Store = struct {
    notices: [max_notices]Notice = undefined,
    n: usize = 0,
    next_id: u64 = 1,
    /// Bumped by every change a reader of the list would see.
    serial: u64 = 1,
    senders: [max_senders]Sender = @splat(.{}),
    /// The machine notices' cursor: which start of the hub they are from
    /// and the change count read up to (lib/hub.zig `Feed`'s two words,
    /// kept here so the history keeps them).
    hub_nonce: u64 = 0,
    hub_serial: u64 = 0,
    /// The hub has answered with `hub_nonce` since this store was made:
    /// the cursor is not only the history's word. Never kept: a store
    /// read back from the file has not met the hub (`meetHub`).
    hub_met: bool = false,

    pub fn find(s: *Store, id: u64) ?*Notice {
        for (s.notices[0..s.n]) |*n| if (n.id == id) return n;
        return null;
    }

    pub fn liveOf(s: *const Store, sender: []const u8) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (n.live() and n.hub == 0 and n.origin == .app and n.sender.eql(sender)) k += 1;
        }
        return k;
    }

    /// Live notices not yet seen, for the bell: a muted source's are
    /// left out (`Prefs.counts`).
    pub fn unread(s: *const Store, p: *const Prefs) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            var sb: [max_source]u8 = undefined;
            if (n.live() and !n.read and p.counts(n.urgency, n.source(&sb))) k += 1;
        }
        return k;
    }

    /// Dismiss every live notice (the user's "Clear all"). How many.
    pub fn dismissAll(s: *Store) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!n.live()) continue;
            n.state = .dismissed;
            n.read = true;
            k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    /// The sources the service knows, each once: the names in
    /// `introduced` (every unit init introduced to post), every sender
    /// in the list (live or kept), and every muted name; each with
    /// whether it is muted and its live and unread notices. Names only
    /// and counts: no notice's text.
    pub fn sourcesValue(s: *const Store, a: std.mem.Allocator, p: *const Prefs, introduced: []const []const u8) mshl.Error!mshl.Value {
        var names: std.ArrayList([]const u8) = .empty;
        const add = struct {
            fn f(l: *std.ArrayList([]const u8), al: std.mem.Allocator, name: []const u8) mshl.Error!void {
                if (name.len == 0) return;
                for (l.items) |x| if (std.mem.eql(u8, x, name)) return;
                try l.append(al, name);
            }
        }.f;
        for (introduced) |n| try add(&names, a, n);
        for (s.notices[0..s.n]) |*n| {
            var sb: [max_source]u8 = undefined;
            try add(&names, a, try a.dupe(u8, n.source(&sb)));
        }
        for (p.muted[0..p.nmuted]) |*m| try add(&names, a, m.get());
        const items = try a.alloc(mshl.Value, names.items.len);
        for (names.items, items) |name, *it| {
            var live: i64 = 0;
            var unseen: i64 = 0;
            for (s.notices[0..s.n]) |*n| {
                var sb: [max_source]u8 = undefined;
                if (!n.live() or !std.mem.eql(u8, n.source(&sb), name)) continue;
                live += 1;
                if (!n.read) unseen += 1;
            }
            it.* = try rec(a, &.{ "name", "muted", "live", "unread" }, &.{ try str(a, name), .{ .bool = p.isMuted(name) }, .{ .int = live }, .{ .int = unseen } });
        }
        return .{ .list = items };
    }

    pub fn liveTotal(s: *const Store) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (n.live()) k += 1;
        }
        return k;
    }

    fn senderFor(s: *Store, name: []const u8, now_ms: u64) *Sender {
        for (&s.senders) |*x| if (x.used and x.name.eql(name)) return x;
        // A new one takes a free entry, else the one heard from longest
        // ago (a full table is 32 programs: more than a session runs).
        var pick: *Sender = &s.senders[0];
        for (&s.senders) |*x| {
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

    /// Spend one send of `name`'s: refilled at `per_second` up to
    /// `burst`, by the monotonic clock.
    fn spend(s: *Store, name: []const u8, now_ms: u64) bool {
        const x = s.senderFor(name, now_ms);
        const gained = (now_ms -| x.at_ms) * per_second; // thousandths
        x.milli = @intCast(@min(@as(u64, x.milli) + gained, burst * 1000));
        x.at_ms = now_ms;
        if (x.milli < 1000) return false;
        x.milli -= 1000;
        return true;
    }

    /// Room for one more: the oldest notice no longer live goes when
    /// the list is at its bound.
    fn room(s: *Store) bool {
        if (s.n < max_notices) return true;
        for (s.notices[0..s.n], 0..) |*n, i| {
            if (n.live()) continue;
            std.mem.copyForwards(Notice, s.notices[i .. s.n - 1], s.notices[i + 1 .. s.n]);
            s.n -= 1;
            return true;
        }
        return false;
    }

    fn fill(n: *Notice, spec: Spec, wall_ms: u64) void {
        n.title.set(spec.title);
        n.body.set(spec.body);
        n.icon.set(spec.icon);
        n.key.set(spec.key);
        n.nbuttons = spec.nbuttons;
        n.buttons = @splat(.{});
        for (spec.buttons[0..spec.nbuttons], 0..) |b, i| {
            n.buttons[i].id.set(b.id);
            n.buttons[i].label.set(b.label);
        }
        n.urgency = spec.urgency;
        n.progress = spec.progress;
        n.at = wall_ms;
        n.expires = if (spec.expires_s == 0) 0 else wall_ms + @as(u64, spec.expires_s) * 1000;
        n.read = false;
        n.state = .live;
        n.answer = 0;
        n.owned = false;
        n.snooze_min = 0;
        n.alarm = false;
        n.late = 0;
    }

    /// Post from `sender` (the unit init introduced this end as), on
    /// the end `conn`. A key the sender used on a live notice updates
    /// that notice in place, keeping its id.
    pub fn send(s: *Store, kind: Kind, sender: []const u8, conn: u64, spec: Spec, mono_ms: u64, wall_ms: u64) Err!Posted {
        if (validate(spec, kind)) |r| return errOf(r);
        if (!s.spend(sender, mono_ms)) return error.too_fast;
        if (spec.key.len > 0) {
            for (s.notices[0..s.n]) |*n| {
                if (!n.live() or n.origin != kind or n.hub != 0 or !n.sender.eql(sender) or !n.key.eql(spec.key)) continue;
                fill(n, spec, wall_ms);
                n.conn = conn;
                s.serial += 1;
                return .{ .id = n.id, .replaced = true };
            }
        }
        if (s.liveOf(sender) >= max_live_per_sender) return error.too_many;
        if (!s.room()) return error.full;
        const n = &s.notices[s.n];
        n.* = .{ .id = s.next_id, .origin = kind, .conn = conn };
        n.sender.set(sender);
        fill(n, spec, wall_ms);
        s.n += 1;
        s.next_id += 1;
        s.serial += 1;
        return .{ .id = n.id, .replaced = false };
    }

    /// Clear `sender`'s own: `id`, or (id 0) the one with `key`, or
    /// (both empty) every live one. How many were cleared.
    pub fn clearMine(s: *Store, sender: []const u8, id: u64, key: []const u8) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.origin != .app or !n.sender.eql(sender)) continue;
            if (id != 0 and n.id != id) continue;
            if (id == 0 and key.len > 0 and !n.key.eql(key)) continue;
            n.state = .cleared;
            k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    /// Mark `id` read, or (0) every live one. How many changed.
    pub fn seen(s: *Store, id: u64) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.read) continue;
            if (id != 0 and n.id != id) continue;
            n.read = true;
            k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    pub fn dismiss(s: *Store, id: u64) Err!void {
        const n = s.find(id) orelse return error.no_such;
        if (!n.live()) return error.no_such;
        n.state = .dismissed;
        n.read = true;
        s.serial += 1;
    }

    /// The user pressed `button` (its id) on `id`: answered, and out of
    /// the list. Refused when the poster has gone: a button nobody can
    /// hear is not offered, and pressing one is not pretended.
    /// A notice whose buttons are the service's own (`owned`, a notice
    /// set for a later time) can be pressed with its poster gone: the
    /// service carries the button out. Its `dismiss` dismisses it; its
    /// `snooze` answers it, and the service sets it again
    /// (lib/noticetime.zig `Plan.snooze`).
    pub fn press(s: *Store, id: u64, button: []const u8) Err!u8 {
        const n = s.find(id) orelse return error.no_such;
        if (!n.live()) return error.no_such;
        if (n.conn == 0 and !n.owned) return error.sender_gone;
        for (n.buttons[0..n.nbuttons], 0..) |*b, i| {
            if (!b.id.eql(button)) continue;
            n.state = if (n.owned and b.id.eql("dismiss")) .dismissed else .answered;
            n.answer = @intCast(i);
            n.read = true;
            s.serial += 1;
            return @intCast(i);
        }
        return error.no_button;
    }

    /// The time became known: every stamp taken by uptime converted to
    /// wall time. How many notices changed.
    pub fn settle(s: *Store, boot_epoch_ms: u64) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!isUptime(n.at) and !isUptime(n.expires)) continue;
            n.at = settled(n.at, boot_epoch_ms);
            n.expires = settled(n.expires, boot_epoch_ms);
            k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    /// Notices whose time has come: expired. How many.
    pub fn expire(s: *Store, wall_ms: u64) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.expires == 0 or n.expires > wall_ms) continue;
            n.state = .expired;
            k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    /// The earliest expiry of a live notice (0: none).
    pub fn nextExpiry(s: *const Store) u64 {
        var at: u64 = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.expires == 0) continue;
            if (at == 0 or n.expires < at) at = n.expires;
        }
        return at;
    }

    /// The end `conn` died: its notices stay, without their buttons.
    pub fn connGone(s: *Store, conn: u64) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (n.conn != conn) continue;
            n.conn = 0;
            if (n.live() and n.nbuttons > 0) k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    /// How a wait on `id` by `sender` ends now, or null while it is
    /// still live.
    pub fn outcome(s: *Store, sender: []const u8, id: u64) ?struct { how: Outcome, button: u8 } {
        const n = s.find(id) orelse return .{ .how = .gone, .button = 0 };
        if (n.origin != .app or !n.sender.eql(sender)) return .{ .how = .gone, .button = 0 };
        return switch (n.state) {
            .live => null,
            .answered => .{ .how = .pressed, .button = n.answer },
            .dismissed => .{ .how = .dismissed, .button = 0 },
            .expired => .{ .how = .expired, .button = 0 },
            .cleared => .{ .how = .cleared, .button = 0 },
        };
    }

    // -------------------------------------------------------- machine notices

    /// A machine notice read from the hub (lib/hub.zig), sequence number
    /// `seq`, from system unit `source` of node `node` (0: this machine;
    /// else the node the hub's relay stamped, never the poster's word):
    /// listed as a notice of origin `system`, or `node` for another
    /// node's, counted, bannered, quieted and muted like any other (one
    /// from another node by `sourceId`, so muting this machine's `net`
    /// does not mute node 2's).
    /// One this store already holds by that number, in any state (the
    /// user dismissed it, it expired), is not taken again: a dismissal
    /// holds. A key the same source has a live machine notice under
    /// replaces that one in place (its id kept, unread again). Whether
    /// anything changed.
    pub fn putMachine(s: *Store, seq: u64, source: []const u8, node: u64, spec: Spec, at_wall: u64, expires_wall: u64) bool {
        if (seq == 0 or validate(spec, .system) != null or !nameOk(source)) return false;
        for (s.notices[0..s.n]) |*n| if (n.hub == seq) return false;
        var plain = spec;
        plain.nbuttons = 0;
        plain.progress = null;
        plain.expires_s = 0;
        if (spec.key.len > 0) for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.hub == 0 or n.node != node or !n.sender.eql(source) or !n.key.eql(spec.key)) continue;
            fill(n, plain, at_wall);
            n.expires = expires_wall;
            n.hub = seq;
            s.serial += 1;
            return true;
        };
        if (!s.room()) return false;
        const n = &s.notices[s.n];
        n.* = .{ .id = s.next_id, .origin = if (node == 0) .system else .node, .node = node, .hub = seq };
        n.sender.set(source);
        fill(n, plain, at_wall);
        n.expires = expires_wall;
        s.n += 1;
        s.next_id += 1;
        s.serial += 1;
        return true;
    }

    /// The hub's live numbers: a live machine notice not among them was
    /// withdrawn (or went by its time) there, and is cleared here. How
    /// many.
    pub fn clearMachine(s: *Store, live: []const u64) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.hub == 0) continue;
            if (std.mem.indexOfScalar(u64, live, n.hub) != null) continue;
            n.state = .cleared;
            k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    /// What a look at the hub found of its start (`meetHub`).
    pub const HubStart = enum {
        /// The start the cursor names: read on from it.
        same,
        /// The first hub this store has a cursor for (a history without
        /// one, or none): nothing was held of another.
        first,
        /// Another start than the one this store met: the hub was
        /// started again while it was watched.
        restarted,
        /// Another start than the one the history named, before this
        /// store met any: an earlier boot's hub (its rows do not outlive
        /// a boot), or one started again while nobody was watching.
        /// Which, the store cannot tell, and does not say.
        earlier,
    };

    /// The hub answered `changes` with `nonce`. Another start than the
    /// cursor's drops every machine notice held (`dropMachine`) and puts
    /// the cursor at 0 of the new one; `dropped` is how many went.
    pub fn meetHub(s: *Store, nonce: u64) struct { start: HubStart, dropped: usize } {
        const met = s.hub_met;
        s.hub_met = true;
        if (nonce == s.hub_nonce) return .{ .start = .same, .dropped = 0 };
        const start: HubStart = if (s.hub_nonce == 0) .first else if (met) .restarted else .earlier;
        const k = s.dropMachine();
        s.hub_nonce = nonce;
        s.hub_serial = 0;
        return .{ .start = start, .dropped = k };
    }

    /// Another start of the hub: every machine notice goes, in any
    /// state, since its number means nothing to the new one. How many.
    pub fn dropMachine(s: *Store) usize {
        var k: usize = 0;
        var i: usize = 0;
        while (i < s.n) {
            if (s.notices[i].hub != 0) {
                std.mem.copyForwards(Notice, s.notices[i .. s.n - 1], s.notices[i + 1 .. s.n]);
                s.n -= 1;
                k += 1;
            } else i += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    /// The service's own notice about the session (the home filling):
    /// origin `system`, from `source`, which no unit names; a key
    /// replaces its live one. Not from the hub, and not rate-limited:
    /// the service posts only when a level changes.
    pub fn putSystem(s: *Store, source: []const u8, spec: Spec, wall_ms: u64) bool {
        if (validate(spec, .system) != null) return false;
        if (spec.key.len > 0) for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.origin != .system or n.hub != 0 or !n.sender.eql(source) or !n.key.eql(spec.key)) continue;
            fill(n, spec, wall_ms);
            s.serial += 1;
            return true;
        };
        if (!s.room()) return false;
        const n = &s.notices[s.n];
        n.* = .{ .id = s.next_id, .origin = .system };
        n.sender.set(source);
        fill(n, spec, wall_ms);
        s.n += 1;
        s.next_id += 1;
        s.serial += 1;
        return true;
    }

    /// A notice set for a later time came due (lib/noticetime.zig): it
    /// is listed as `sender`'s, origin `app`, as if that program had
    /// posted it now, whether or not it is running. Not rate-limited
    /// and not held to the 20 live a program may post (what may be set
    /// for later is held to its own limit when it is set). A key the
    /// sender has a live notice under replaces it in place. Its buttons
    /// are the service's own: `Snooze N min` and `Dismiss` with a
    /// snooze, `Dismiss` alone when asked for. `late_ms` is when it was
    /// due, for one that came due late (0: on time). The id, or null
    /// when the list is full of live notices.
    pub fn putScheduled(s: *Store, sender: []const u8, spec: Spec, wall_ms: u64, o: Owned) ?u64 {
        var plain = spec;
        plain.progress = null;
        plain.nbuttons = 0;
        if (o.snooze_min > 0) {
            plain.buttons[0] = .{ .id = "snooze", .label = snoozeLabel(o.snooze_min) };
            plain.buttons[1] = .{ .id = "dismiss", .label = "Dismiss" };
            plain.nbuttons = 2;
        } else if (o.dismiss) {
            plain.buttons[0] = .{ .id = "dismiss", .label = "Dismiss" };
            plain.nbuttons = 1;
        }
        if (validate(plain, .app) != null) return null;
        var target: ?*Notice = null;
        if (spec.key.len > 0) for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.origin != .app or n.hub != 0 or !n.sender.eql(sender) or !n.key.eql(spec.key)) continue;
            target = n;
            break;
        };
        if (target == null) {
            if (!s.room()) return null;
            target = &s.notices[s.n];
            target.?.* = .{ .id = s.next_id, .origin = .app };
            target.?.sender.set(sender);
            s.n += 1;
            s.next_id += 1;
        }
        const n = target.?;
        fill(n, plain, wall_ms);
        n.conn = 0;
        n.owned = plain.nbuttons > 0;
        n.snooze_min = o.snooze_min;
        n.alarm = o.alarm;
        n.late = o.late_ms;
        s.serial += 1;
        return n.id;
    }

    /// The service's own notice under `key` is no longer so. How many.
    pub fn clearSystem(s: *Store, source: []const u8, key: []const u8) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (!n.live() or n.origin != .system or n.hub != 0 or !n.sender.eql(source) or !n.key.eql(key)) continue;
            n.state = .cleared;
            k += 1;
        }
        if (k > 0) s.serial += 1;
        return k;
    }

    // -------------------------------------------------------- texts

    /// The live notices, newest first, as an mshl list: `sender` null
    /// for every one (the control end's rows), else only that
    /// sender's. Buttons only while the poster can hear them. With
    /// `prefs` (the control end's rows) each row carries the banner
    /// stamp (`banner`, `mayBanner`) and whether its source is muted.
    pub fn listValue(s: *const Store, a: std.mem.Allocator, sender: ?[]const u8, prefs: ?*const Prefs) mshl.Error!mshl.Value {
        var count: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (n.live() and (sender == null or (n.origin == .app and n.sender.eql(sender.?)))) count += 1;
        }
        const items = try a.alloc(mshl.Value, count);
        var k: usize = 0;
        var i = s.n;
        while (i > 0) {
            i -= 1;
            const n = &s.notices[i];
            if (!n.live() or (sender != null and (n.origin != .app or !n.sender.eql(sender.?)))) continue;
            items[k] = try rowValue(a, n, prefs);
            k += 1;
        }
        return .{ .list = items };
    }

    /// The history: every notice kept, live or not, as an mshl record
    /// a later session reads back with `load`.
    pub fn historyValue(s: *const Store, a: std.mem.Allocator) mshl.Error!mshl.Value {
        const items = try a.alloc(mshl.Value, s.n);
        for (s.notices[0..s.n], 0..) |*n, i| items[i] = try keptValue(a, n);
        return try rec(a, &.{ "version", "next", "notices", "hub_nonce", "hub_serial" }, &.{ .{ .int = history_version }, .{ .int = @intCast(s.next_id) }, .{ .list = items }, .{ .int = @intCast(s.hub_nonce) }, .{ .int = @intCast(s.hub_serial) } });
    }

    /// Read a history back, replacing what is held. Everything in it is
    /// checked as a send is: a file that is not one this service wrote
    /// (an edit, a torn write, a later version) is refused whole, and
    /// the list starts empty. Every notice read back has dead buttons:
    /// nobody who posted it is listening.
    pub fn load(s: *Store, v: mshl.Value) error{Invalid}!void {
        s.* = .{};
        errdefer s.* = .{};
        if (v != .record) return error.Invalid;
        if (intOf(v.record.get("version")) != history_version) return error.Invalid;
        const next = intOf(v.record.get("next")) orelse return error.Invalid;
        const list = v.record.get("notices") orelse return error.Invalid;
        if (list != .list or list.list.len > max_notices) return error.Invalid;
        var top: u64 = 0;
        for (list.list) |item| {
            const n = &s.notices[s.n];
            try readKept(item, n);
            for (s.notices[0..s.n]) |*o| if (o.id == n.id) return error.Invalid;
            top = @max(top, n.id);
            s.n += 1;
        }
        if (next < 1 or @as(u64, @intCast(next)) <= top) return error.Invalid;
        s.next_id = @intCast(next);
        // The machine notices' cursor (since round 4; a history without
        // it has none, and reads the hub afresh).
        if (v.record.get("hub_nonce")) |hn| {
            const nonce = intOf(hn) orelse return error.Invalid;
            const serial = intOf(v.record.get("hub_serial")) orelse return error.Invalid;
            if (nonce < 0 or serial < 0) return error.Invalid;
            s.hub_nonce = @intCast(nonce);
            s.hub_serial = @intCast(serial);
        }
    }
};

/// The error a store operation answers with: one per refusal, by the
/// same name (checked below).
pub const Err = error{
    malformed,
    title_empty,
    title_long,
    body_long,
    icon_long,
    key_long,
    buttons_many,
    button_long,
    button_empty,
    button_twice,
    not_utf8,
    control_char,
    progress_range,
    expires_range,
    critical,
    too_fast,
    too_many,
    full,
    no_such,
    not_yours,
    no_buffer,
    busy,
    sender_gone,
    no_button,
    not_named,
    too_big,
    name_bad,
    muted_full,
    not_exported,
    stale,
    sched_shape,
    sched_many,
    sched_full,
    when_bad,
    when_past,
    no_clock,
    not_alarm,
    snooze_range,
    no_zone,
};

pub fn errOf(r: Refusal) Err {
    inline for (@typeInfo(Refusal).@"enum".fields) |f| {
        if (@intFromEnum(r) == f.value) return @field(Err, f.name);
    }
    unreachable;
}

/// The refusal an error from the store stands for.
pub fn refusalOf(e: Err) Refusal {
    inline for (@typeInfo(Refusal).@"enum".fields) |f| {
        if (e == @field(Err, f.name)) return @field(Refusal, f.name);
    }
    return .malformed;
}

fn rec(a: std.mem.Allocator, keys: []const []const u8, vals: []const mshl.Value) mshl.Error!mshl.Value {
    const k = try a.dupe([]const u8, keys);
    const v = try a.dupe(mshl.Value, vals);
    return .{ .record = .{ .keys = k, .vals = v } };
}

fn str(a: std.mem.Allocator, t: []const u8) mshl.Error!mshl.Value {
    return .{ .str = try a.dupe(u8, t) };
}

fn buttonsValue(a: std.mem.Allocator, n: *const Notice, alive_only: bool) mshl.Error!mshl.Value {
    const shown: usize = if (alive_only and n.conn == 0 and !n.owned) 0 else n.nbuttons;
    const items = try a.alloc(mshl.Value, shown);
    for (items, 0..) |*it, i| {
        it.* = try rec(a, &.{ "id", "label" }, &.{ try str(a, n.buttons[i].id.get()), try str(a, n.buttons[i].label.get()) });
    }
    return .{ .list = items };
}

fn originValue(a: std.mem.Allocator, n: *const Notice) mshl.Error!mshl.Value {
    return rec(a, &.{ "kind", "name", "node" }, &.{ try str(a, @tagName(n.origin)), try str(a, n.sender.get()), .{ .int = @intCast(n.node) } });
}

/// A live notice as a reader sees it; with the preferences, stamped
/// with whether it may banner and whether its source is muted.
fn rowValue(a: std.mem.Allocator, n: *const Notice, prefs: ?*const Prefs) mshl.Error!mshl.Value {
    const progress: mshl.Value = if (n.progress) |p| .{ .float = @as(f64, @floatFromInt(p)) / 1000.0 } else .nothing;
    var sb: [max_source]u8 = undefined;
    if (prefs) |pp| return rec(a, &.{ "id", "title", "body", "icon", "urgency", "progress", "buttons", "key", "at", "expires", "read", "origin", "banner", "muted", "late" }, &.{
        .{ .int = @intCast(n.id) },
        try str(a, n.title.get()),
        try str(a, n.body.get()),
        try str(a, n.icon.get()),
        try str(a, @tagName(n.urgency)),
        progress,
        try buttonsValue(a, n, true),
        try str(a, n.key.get()),
        .{ .int = @intCast(n.at) },
        .{ .int = @intCast(n.expires) },
        .{ .bool = n.read },
        try originValue(a, n),
        .{ .bool = mayBanner(pp, n.urgency, n.source(&sb), n.alarm) },
        .{ .bool = pp.isMuted(n.source(&sb)) },
        .{ .int = @intCast(n.late) },
    });
    return rec(a, &.{ "id", "title", "body", "icon", "urgency", "progress", "buttons", "key", "at", "expires", "read", "origin", "late" }, &.{
        .{ .int = @intCast(n.id) },
        try str(a, n.title.get()),
        try str(a, n.body.get()),
        try str(a, n.icon.get()),
        try str(a, @tagName(n.urgency)),
        progress,
        try buttonsValue(a, n, true),
        try str(a, n.key.get()),
        .{ .int = @intCast(n.at) },
        .{ .int = @intCast(n.expires) },
        .{ .bool = n.read },
        try originValue(a, n),
        .{ .int = @intCast(n.late) },
    });
}

/// A notice as the history keeps it (every field, the buttons whether
/// alive or not, the state and the answer).
fn keptValue(a: std.mem.Allocator, n: *const Notice) mshl.Error!mshl.Value {
    return rec(a, &.{ "id", "kind", "sender", "node", "title", "body", "icon", "key", "urgency", "progress", "buttons", "at", "expires", "read", "state", "answer", "hub", "owned", "snooze", "alarm", "late" }, &.{
        .{ .int = @intCast(n.id) },
        try str(a, @tagName(n.origin)),
        try str(a, n.sender.get()),
        .{ .int = @intCast(n.node) },
        try str(a, n.title.get()),
        try str(a, n.body.get()),
        try str(a, n.icon.get()),
        try str(a, n.key.get()),
        try str(a, @tagName(n.urgency)),
        .{ .int = if (n.progress) |p| p else -1 },
        try buttonsValue(a, n, false),
        .{ .int = @intCast(n.at) },
        .{ .int = @intCast(n.expires) },
        .{ .bool = n.read },
        try str(a, @tagName(n.state)),
        .{ .int = n.answer },
        .{ .int = @intCast(n.hub) },
        .{ .bool = n.owned },
        .{ .int = n.snooze_min },
        .{ .bool = n.alarm },
        .{ .int = @intCast(n.late) },
    });
}

fn intOf(v: ?mshl.Value) ?i64 {
    const x = v orelse return null;
    return if (x == .int) x.int else null;
}

fn strOf(v: ?mshl.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .str) x.str else null;
}

fn boolOf(v: ?mshl.Value) ?bool {
    const x = v orelse return null;
    return if (x == .bool) x.bool else null;
}

fn readKept(v: mshl.Value, n: *Notice) error{Invalid}!void {
    if (v != .record) return error.Invalid;
    const r = v.record;
    const id = intOf(r.get("id")) orelse return error.Invalid;
    const node = intOf(r.get("node")) orelse return error.Invalid;
    const at = intOf(r.get("at")) orelse return error.Invalid;
    const expires = intOf(r.get("expires")) orelse return error.Invalid;
    const progress = intOf(r.get("progress")) orelse return error.Invalid;
    const answer = intOf(r.get("answer")) orelse return error.Invalid;
    if (id < 1 or node < 0 or at < 0 or expires < 0 or progress < -1 or progress > 1000 or answer < 0 or answer >= max_buttons) return error.Invalid;
    const kind = std.meta.stringToEnum(Kind, strOf(r.get("kind")) orelse return error.Invalid) orelse return error.Invalid;
    const urgency = std.meta.stringToEnum(Urgency, strOf(r.get("urgency")) orelse return error.Invalid) orelse return error.Invalid;
    const state = std.meta.stringToEnum(State, strOf(r.get("state")) orelse return error.Invalid) orelse return error.Invalid;
    const sender = strOf(r.get("sender")) orelse return error.Invalid;
    if (sender.len == 0 or sender.len > max_name or textOk(sender) != null) return error.Invalid;
    var spec: Spec = .{
        .title = strOf(r.get("title")) orelse return error.Invalid,
        .body = strOf(r.get("body")) orelse return error.Invalid,
        .icon = strOf(r.get("icon")) orelse return error.Invalid,
        .key = strOf(r.get("key")) orelse return error.Invalid,
        .urgency = urgency,
        .progress = if (progress < 0) null else @intCast(progress),
    };
    const bl = r.get("buttons") orelse return error.Invalid;
    if (bl != .list or bl.list.len > max_buttons) return error.Invalid;
    for (bl.list, 0..) |b, i| {
        if (b != .record) return error.Invalid;
        spec.buttons[i] = .{ .id = strOf(b.record.get("id")) orelse return error.Invalid, .label = strOf(b.record.get("label")) orelse return error.Invalid };
    }
    spec.nbuttons = @intCast(bl.list.len);
    // The system's own may be critical; a stored notice is checked as
    // its kind would have been.
    if (validate(spec, kind) != null) return error.Invalid;
    if (state == .answered and answer >= spec.nbuttons) return error.Invalid;
    n.* = .{ .id = @intCast(id), .origin = kind, .node = @intCast(node) };
    n.sender.set(sender);
    // An uptime stamp of a boot gone (the session ended before the
    // time was known) means nothing now: no time, rather than a wrong one.
    Store.fill(n, spec, if (isUptime(@intCast(at))) 0 else @intCast(at));
    n.expires = if (isUptime(@intCast(expires))) 0 else @intCast(expires);
    n.read = boolOf(r.get("read")) orelse return error.Invalid;
    n.state = state;
    n.answer = @intCast(answer);
    n.conn = 0;
    // A machine notice's number at the hub (since round 4: absent is 0).
    if (r.get("hub")) |hv| {
        const hub = intOf(hv) orelse return error.Invalid;
        if (hub < 0 or (hub > 0 and kind != .system and kind != .node)) return error.Invalid;
        n.hub = @intCast(hub);
    }
    // A notice set for a later time (since round 6: absent is none).
    if (r.get("owned")) |ov| {
        n.owned = if (ov == .bool) ov.bool else return error.Invalid;
        const sn = intOf(r.get("snooze")) orelse return error.Invalid;
        const late = intOf(r.get("late")) orelse return error.Invalid;
        if (sn < 0 or sn > 60 or late < 0) return error.Invalid;
        n.snooze_min = @intCast(sn);
        n.alarm = boolOf(r.get("alarm")) orelse return error.Invalid;
        n.late = @intCast(late);
        if (n.owned and (kind != .app or n.nbuttons == 0)) return error.Invalid;
    }
}

// ------------------------------------------------------------ tests

const testing = std.testing;

fn testSpec(title: []const u8) Spec {
    return .{ .title = title, .body = "body" };
}

test "the wire carries a send whole, and refuses one that is not" {
    var spec: Spec = .{ .title = "Update ready", .body = "Restart to finish", .icon = "refresh", .key = "upd", .urgency = .low, .progress = 500, .expires_s = 60, .nbuttons = 2 };
    spec.buttons[0] = .{ .id = "now", .label = "Restart" };
    spec.buttons[1] = .{ .id = "later", .label = "Later" };
    var buf: [512]u8 = undefined;
    const len = encode(spec, &buf).?;
    const back = try decode(buf[0..len]);
    try testing.expectEqualStrings("Update ready", back.title);
    try testing.expectEqualStrings("Restart to finish", back.body);
    try testing.expectEqualStrings("refresh", back.icon);
    try testing.expectEqualStrings("upd", back.key);
    try testing.expectEqual(Urgency.low, back.urgency);
    try testing.expectEqual(@as(?u16, 500), back.progress);
    try testing.expectEqual(@as(u32, 60), back.expires_s);
    try testing.expectEqual(@as(u8, 2), back.nbuttons);
    try testing.expectEqualStrings("later", back.buttons[1].id);
    try testing.expectEqualStrings("Later", back.buttons[1].label);
    // Every cut of it is malformed, never read past its end.
    for (0..len) |cut| try testing.expectError(error.malformed, decode(buf[0..cut]));
    // A byte too many is too.
    buf[len] = 0;
    try testing.expectError(error.malformed, decode(buf[0 .. len + 1]));
    // A length that points past the end.
    var bad = buf;
    std.mem.writeInt(u16, bad[wire_head..][0..2], 0xffff, .little);
    try testing.expectError(error.malformed, decode(bad[0..len]));
    // Garbage, many times over, never crashes the reader.
    var prng = std.Random.DefaultPrng.init(7);
    var junk: [64]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&junk);
        junk[0] = wire_version;
        _ = decode(junk[0..prng.random().uintLessThan(usize, junk.len)]) catch {};
    }
}

test "limits refuse with a reason and cut nothing" {
    try testing.expectEqual(@as(?Refusal, null), validate(testSpec("x" ** 80), .app));
    try testing.expectEqual(@as(?Refusal, .title_long), validate(testSpec("x" ** 81), .app));
    try testing.expectEqual(@as(?Refusal, .title_empty), validate(testSpec(""), .app));
    try testing.expectEqual(@as(?Refusal, .body_long), validate(.{ .title = "t", .body = "b" ** 401 }, .app));
    try testing.expectEqual(@as(?Refusal, .control_char), validate(testSpec("two\nlines"), .app));
    try testing.expectEqual(@as(?Refusal, .control_char), validate(.{ .title = "t", .body = "tab\there" }, .app));
    try testing.expectEqual(@as(?Refusal, .control_char), validate(testSpec("c1 \xc2\x85"), .app));
    try testing.expectEqual(@as(?Refusal, .not_utf8), validate(testSpec("bad \xff"), .app));
    try testing.expectEqual(@as(?Refusal, null), validate(testSpec("caf\xc3\xa9 \xe2\x9c\x93"), .app));
    try testing.expectEqual(@as(?Refusal, .critical), validate(.{ .title = "t", .urgency = .critical }, .app));
    try testing.expectEqual(@as(?Refusal, null), validate(.{ .title = "t", .urgency = .critical }, .system));
    try testing.expectEqual(@as(?Refusal, .progress_range), validate(.{ .title = "t", .progress = 1001 }, .app));
    try testing.expectEqual(@as(?Refusal, .expires_range), validate(.{ .title = "t", .expires_s = max_expires_s + 1 }, .app));
    var s: Spec = .{ .title = "t", .nbuttons = 2 };
    s.buttons[0] = .{ .id = "a", .label = "A" };
    s.buttons[1] = .{ .id = "a", .label = "B" };
    try testing.expectEqual(@as(?Refusal, .button_twice), validate(s, .app));
    s.buttons[1] = .{ .id = "b", .label = "x" ** 25 };
    try testing.expectEqual(@as(?Refusal, .button_long), validate(s, .app));
    s.buttons[1] = .{ .id = "b", .label = "" };
    try testing.expectEqual(@as(?Refusal, .button_empty), validate(s, .app));
    // Each refusal has words, and the error set maps back to it.
    inline for (@typeInfo(Refusal).@"enum".fields) |f| {
        const r: Refusal = @field(Refusal, f.name);
        try testing.expect(r.text().len > 0);
        try testing.expectEqual(r, refusalOf(errOf(r)));
    }
}

test "a key updates in place; the rate and the per-sender cap hold" {
    var st: Store = .{};
    const a = try st.send(.app, "terminal", 5, .{ .title = "one", .key = "k" }, 0, 1000);
    const b = try st.send(.app, "terminal", 5, .{ .title = "two", .key = "k" }, 0, 2000);
    try testing.expectEqual(a.id, b.id);
    try testing.expect(b.replaced);
    try testing.expectEqualStrings("two", st.find(a.id).?.title.get());
    try testing.expectEqual(@as(usize, 1), st.liveTotal());
    // The same key from another sender is its own notice.
    const c = try st.send(.app, "calendar", 6, .{ .title = "three", .key = "k" }, 0, 2000);
    try testing.expect(c.id != a.id);
    // Two sent of a burst of ten: eight more go at once, the next is
    // refused, and half a second later one more is allowed.
    for (0..8) |_| _ = try st.send(.app, "terminal", 5, testSpec("x"), 0, 0);
    try testing.expectError(error.too_fast, st.send(.app, "terminal", 5, testSpec("x"), 0, 0));
    _ = try st.send(.app, "terminal", 5, testSpec("x"), 500, 0);
    try testing.expectError(error.too_fast, st.send(.app, "terminal", 5, testSpec("x"), 500, 0));
    // Twenty live from one sender is its cap.
    var t: u64 = 10_000;
    while (st.liveOf("terminal") < max_live_per_sender) : (t += 10_000) _ = try st.send(.app, "terminal", 5, testSpec("x"), t, 0);
    try testing.expectError(error.too_many, st.send(.app, "terminal", 5, testSpec("x"), t, 0));
    // ... but its key still updates one in place.
    _ = try st.send(.app, "terminal", 5, .{ .title = "again", .key = "k" }, t + 10_000, 0);
    // And clearing one makes room.
    try testing.expectEqual(@as(usize, 1), st.clearMine("terminal", 0, "k"));
    _ = try st.send(.app, "terminal", 5, testSpec("x"), t + 20_000, 0);
    try testing.expectEqual(@as(usize, max_live_per_sender), st.clearMine("terminal", 0, ""));
    try testing.expectEqual(@as(usize, 1), st.liveTotal());
}

test "press, dismiss, expire and a sender's exit end a wait the right way" {
    var st: Store = .{};
    var spec: Spec = .{ .title = "q", .nbuttons = 2 };
    spec.buttons[0] = .{ .id = "yes", .label = "Yes" };
    spec.buttons[1] = .{ .id = "no", .label = "No" };
    const p = try st.send(.app, "app", 9, spec, 0, 100);
    try testing.expect(st.outcome("app", p.id) == null);
    try testing.expectError(error.no_button, st.press(p.id, "maybe"));
    try testing.expectEqual(@as(u8, 1), try st.press(p.id, "no"));
    try testing.expectEqual(Outcome.pressed, st.outcome("app", p.id).?.how);
    try testing.expectEqual(@as(u8, 1), st.outcome("app", p.id).?.button);
    try testing.expectEqual(Outcome.gone, st.outcome("other", p.id).?.how);
    const d = try st.send(.app, "app", 9, spec, 0, 100);
    try st.dismiss(d.id);
    try testing.expectEqual(Outcome.dismissed, st.outcome("app", d.id).?.how);
    try testing.expectError(error.no_such, st.dismiss(d.id));
    const e = try st.send(.app, "app", 9, .{ .title = "soon", .expires_s = 2 }, 0, 1000);
    try testing.expectEqual(@as(u64, 3000), st.nextExpiry());
    try testing.expectEqual(@as(usize, 0), st.expire(2999));
    try testing.expectEqual(@as(usize, 1), st.expire(3000));
    try testing.expectEqual(Outcome.expired, st.outcome("app", e.id).?.how);
    const g = try st.send(.app, "app", 9, spec, 0, 100);
    try testing.expectEqual(@as(usize, 1), st.connGone(9));
    try testing.expectError(error.sender_gone, st.press(g.id, "yes"));
    // It is still in the list, without its buttons.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try st.listValue(arena.allocator(), null, null);
    try testing.expectEqual(@as(usize, 1), rows.list.len);
    try testing.expectEqual(@as(usize, 0), rows.list[0].record.get("buttons").?.list.len);
    try testing.expectEqualStrings("app", rows.list[0].record.get("origin").?.record.get("name").?.str);
    const none: Prefs = .{};
    try testing.expectEqual(@as(usize, 1), st.unread(&none));
    try testing.expectEqual(@as(usize, 1), st.seen(0));
    try testing.expectEqual(@as(usize, 0), st.unread(&none));
}

test "the history is bounded, oldest cleared first" {
    var st: Store = .{};
    var t: u64 = 0;
    // Ten senders, twenty each, fill the list with live notices.
    var name: [8]u8 = undefined;
    for (0..10) |si| {
        const nm = std.fmt.bufPrint(&name, "app{d}", .{si}) catch unreachable;
        for (0..20) |_| {
            t += 1000;
            _ = try st.send(.app, nm, si + 1, testSpec("x"), t, 0);
        }
    }
    try testing.expectEqual(@as(usize, max_notices), st.n);
    try testing.expectError(error.full, st.send(.app, "late", 99, testSpec("x"), t + 1000, 0));
    // Clear one in the middle: the next send takes its place, and the
    // oldest live ones stay.
    const victim = st.notices[50].id;
    try testing.expectEqual(@as(usize, 1), st.clearMine("app2", victim, ""));
    const fresh = try st.send(.app, "late", 99, testSpec("x"), t + 2000, 0);
    try testing.expect(st.find(victim) == null);
    try testing.expect(st.find(fresh.id) != null);
    try testing.expect(st.find(1) != null);
}

test "a history read back is the list it was, buttons dead; a bad one is refused whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st: Store = .{};
    var spec: Spec = .{ .title = "Kept \"quoted\" caf\xc3\xa9", .body = "a body", .key = "kept", .progress = 250, .nbuttons = 1 };
    spec.buttons[0] = .{ .id = "ok", .label = "OK" };
    const p = try st.send(.app, "noticecheck", 3, spec, 0, 1234);
    const q = try st.send(.app, "noticecheck", 3, testSpec("gone"), 0, 1300);
    try st.dismiss(q.id);
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try st.historyValue(a), a, &out);

    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    var back: Store = .{};
    try back.load(try it.parseData(out.items));
    try testing.expectEqual(@as(usize, 2), back.n);
    const n = back.find(p.id).?;
    try testing.expectEqualStrings(spec.title, n.title.get());
    try testing.expectEqual(@as(?u16, 250), n.progress);
    try testing.expectEqual(@as(u64, 0), n.conn);
    try testing.expectEqual(State.dismissed, back.find(q.id).?.state);
    try testing.expectEqual(st.next_id, back.next_id);
    // The next id never repeats one the file holds.
    const r = try back.send(.app, "noticecheck", 4, testSpec("new"), 0, 0);
    try testing.expect(r.id > q.id);
    // Edited files are refused whole, and leave the list empty.
    const bad = [_][]const u8{
        "nonsense",
        "{ version: 2, next: 3, notices: [] }",
        "{ version: 1, next: 1, notices: [{ id: 1 }] }",
        "{ version: 1, next: 0, notices: [] }",
        "[1, 2, 3]",
    };
    for (bad) |text| {
        const v = it.parseData(text) catch {
            continue;
        };
        try testing.expectError(error.Invalid, back.load(v));
        try testing.expectEqual(@as(usize, 0), back.n);
    }
    // A title made too long in the file, and two notices with one id.
    const long = try std.mem.replaceOwned(u8, a, out.items, "a body", "b" ** 401);
    try testing.expectError(error.Invalid, back.load(try it.parseData(long)));
    const twice = try std.mem.replaceOwned(u8, a, out.items, "id: 2,", "id: 1,");
    try testing.expectError(error.Invalid, back.load(try it.parseData(twice)));
}

test "which end may ask what" {
    // The preferences end cannot read the notices or answer for the user.
    for ([_]Op{ .rows, .press, .dismiss, .seen, .changes, .send, .list, .clear, .wait }) |op| try testing.expect(!endMay(.prefs, op));
    for ([_]Op{ .prefs, .set_quiet, .mute, .sources, .dismiss_all, .attach_buf }) |op| try testing.expect(endMay(.prefs, op));
    // The control end does all the preferences end does, and its own.
    for (std.enums.values(Op)) |op| {
        if (endMay(.prefs, op)) try testing.expect(endMay(.control, op));
    }
    try testing.expect(endMay(.control, .press) and endMay(.control, .rows));
    // A poster neither reads the list nor sets anything.
    for ([_]Op{ .rows, .press, .prefs, .set_quiet, .mute, .sources, .dismiss_all }) |op| try testing.expect(!endMay(.poster, op));
    try testing.expect(endMay(.poster, .send));
    try testing.expect(!endMay(.control, .send));
}

test "the banner stamp: quiet, urgency and a muted source" {
    var p: Prefs = .{};
    // Every case of the three, written out.
    const cases = [_]struct { quiet: bool, muted: bool, u: Urgency, want: bool }{
        .{ .quiet = false, .muted = false, .u = .low, .want = false },
        .{ .quiet = false, .muted = false, .u = .normal, .want = true },
        .{ .quiet = false, .muted = false, .u = .critical, .want = true },
        .{ .quiet = true, .muted = false, .u = .low, .want = false },
        .{ .quiet = true, .muted = false, .u = .normal, .want = false },
        .{ .quiet = true, .muted = false, .u = .critical, .want = true },
        .{ .quiet = false, .muted = true, .u = .low, .want = false },
        .{ .quiet = false, .muted = true, .u = .normal, .want = false },
        .{ .quiet = false, .muted = true, .u = .critical, .want = true },
        .{ .quiet = true, .muted = true, .u = .normal, .want = false },
        .{ .quiet = true, .muted = true, .u = .critical, .want = true },
    };
    for (cases) |c| {
        p = .{ .quiet = c.quiet };
        if (c.muted) _ = try p.mute("calendar", true);
        try testing.expectEqual(c.want, mayBanner(&p, c.u, "calendar", false));
        // Another source is not muted by calendar's mute.
        if (c.muted and !c.quiet and c.u == .normal) try testing.expect(mayBanner(&p, c.u, "terminal", false));
    }
    // A muted source's notices are kept and listed, stamped, and leave
    // the bell's unread count; a critical one still counts.
    var st: Store = .{};
    p = .{};
    _ = try p.mute("calendar", true);
    _ = try st.send(.app, "calendar", 1, testSpec("muted"), 0, 1);
    _ = try st.send(.app, "terminal", 2, testSpec("loud"), 0, 2);
    _ = try st.send(.system, "calendar", 3, .{ .title = "fire", .urgency = .critical }, 0, 3);
    try testing.expectEqual(@as(usize, 2), st.unread(&p));
    try testing.expectEqual(@as(usize, 3), st.liveTotal());
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try st.listValue(arena.allocator(), null, &p);
    try testing.expectEqual(@as(usize, 3), rows.list.len);
    // Newest first: the critical, the loud, the muted.
    try testing.expect(rows.list[0].record.get("banner").?.bool);
    try testing.expect(rows.list[1].record.get("banner").?.bool);
    try testing.expect(!rows.list[2].record.get("banner").?.bool);
    try testing.expect(rows.list[2].record.get("muted").?.bool);
    // A poster's own list carries no stamp.
    const mine = try st.listValue(arena.allocator(), "calendar", null);
    try testing.expect(mine.list[0].record.get("banner") == null);
    // Sources: the introduced, those in the list, the muted, once each.
    _ = try p.mute("gone-app", true);
    const src = try st.sourcesValue(arena.allocator(), &p, &.{ "terminal", "softupdate" });
    try testing.expectEqual(@as(usize, 4), src.list.len);
    try testing.expectEqualStrings("terminal", src.list[0].record.get("name").?.str);
    try testing.expectEqualStrings("softupdate", src.list[1].record.get("name").?.str);
    try testing.expectEqualStrings("calendar", src.list[2].record.get("name").?.str);
    try testing.expectEqual(@as(i64, 2), src.list[2].record.get("live").?.int);
    try testing.expect(src.list[2].record.get("muted").?.bool);
    try testing.expectEqualStrings("gone-app", src.list[3].record.get("name").?.str);
    try testing.expect(src.list[3].record.get("title") == null);
    try testing.expectEqual(@as(usize, 3), st.dismissAll());
    try testing.expectEqual(@as(usize, 0), st.liveTotal());
}

test "preferences: bounded, written and read back strictly" {
    var p: Prefs = .{ .quiet = true };
    try testing.expect(try p.mute("terminal", true));
    try testing.expect(!try p.mute("terminal", true));
    try testing.expect(try p.mute("terminal", false));
    try testing.expect(!try p.mute("terminal", false));
    try testing.expectError(error.name_bad, p.mute("", true));
    try testing.expectError(error.name_bad, p.mute("x" ** (max_source + 1), true));
    try testing.expectError(error.name_bad, p.mute("a\nb", true));
    var name: [8]u8 = undefined;
    for (0..max_muted) |i| _ = try p.mute(std.fmt.bufPrint(&name, "app{d}", .{i}) catch unreachable, true);
    try testing.expectError(error.muted_full, p.mute("one-more", true));
    try testing.expect(p.isMuted("app63"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try p.fileValue(a), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    var back: Prefs = .{};
    try back.load(try it.parseData(out.items));
    try testing.expect(back.quiet);
    try testing.expectEqual(@as(usize, max_muted), back.nmuted);
    try testing.expect(back.isMuted("app0") and back.isMuted("app63"));
    const bad = [_][]const u8{
        "nonsense",
        "{ version: 2, quiet: false, muted: [] }",
        "{ version: 1, quiet: 1, muted: [] }",
        "{ version: 1, quiet: false }",
        "{ version: 1, quiet: false, muted: [terminal, terminal] }",
        "{ version: 1, quiet: false, muted: [\"\"] }",
        "{ version: 1, quiet: false, muted: [3] }",
        "{ version: 1, quiet: false, muted: [], extra: 1 }",
        "[1]",
    };
    for (bad) |text| {
        const v = it.parseData(text) catch continue;
        back.quiet = true;
        try testing.expectError(error.Invalid, back.load(v));
        try testing.expect(!back.quiet and back.nmuted == 0);
    }
    // Sixty-five names is one too many.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "{ version: 1, quiet: false, muted: [");
    for (0..max_muted + 1) |i| try many.print(a, "n{d}, ", .{i});
    try many.appendSlice(a, "] }");
    try testing.expectError(error.Invalid, back.load(try it.parseData(many.items)));
}

test "text is fitted on a character boundary, with an ellipsis" {
    var buf: [max_title]u8 = undefined;
    try testing.expectEqualStrings("short", fitText(&buf, "short", 80));
    // Controls become spaces; bytes that are not UTF-8 become '?'.
    try testing.expectEqualStrings("a b c?d", fitText(&buf, "a\tb\x1bc\xffd", 80));
    try testing.expectEqualStrings("x y", fitText(&buf, "x\xc2\x85y", 80));
    // Exactly the limit is kept whole; one more is cut.
    const eighty = "x" ** 80;
    try testing.expectEqualStrings(eighty, fitText(&buf, eighty, 80));
    const cut = fitText(&buf, eighty ++ "y", 80);
    try testing.expectEqual(@as(usize, 80), cut.len);
    try testing.expect(std.mem.endsWith(u8, cut, "\u{2026}"));
    try testing.expectEqual(@as(?Refusal, null), validate(.{ .title = cut }, .app));
    // A cut never splits a character: three-byte characters to the end.
    const wide = "\u{2713}" ** 40; // 120 bytes
    for (10..81) |max| {
        const f = fitText(&buf, wide, max);
        try testing.expect(f.len <= max);
        try testing.expect(std.unicode.utf8ValidateSlice(f));
        try testing.expect(std.mem.endsWith(u8, f, "\u{2026}"));
    }
    // Too small for even the ellipsis: nothing.
    try testing.expectEqualStrings("", fitText(&buf, "abcdef", 2));
    // Whatever goes in, what comes out is a title the service takes.
    var prng = std.Random.DefaultPrng.init(11);
    var junk: [200]u8 = undefined;
    for (0..2000) |_| {
        prng.random().bytes(&junk);
        const n = prng.random().uintLessThan(usize, junk.len);
        const f = fitText(&buf, junk[0..n], max_title);
        if (f.len == 0) continue;
        try testing.expectEqual(@as(?Refusal, null), validate(.{ .title = f }, .app));
    }
}

test "the long command's notice: the threshold, the focus, and its text" {
    try testing.expect(longCommandPosts(10_000, 10, false));
    try testing.expect(!longCommandPosts(9_999, 10, false));
    try testing.expect(!longCommandPosts(60_000, 10, true));
    try testing.expect(!longCommandPosts(60_000, 0, false));
    try testing.expect(!longCommandPosts(60_000, 10, null));
    var tb: [max_title]u8 = undefined;
    var bb: [max_body]u8 = undefined;
    const ok = longCommandText(&tb, &bb, "sleep 12000", 12_400, null);
    try testing.expectEqualStrings("Finished: sleep 12000", ok.title);
    try testing.expectEqualStrings("Took 12 s.", ok.body);
    const long_cmd = "copy " ++ "a/very/long/path/" ** 10;
    const bad = longCommandText(&tb, &bb, long_cmd, 125_000, "no such file: " ++ "z" ** 500);
    try testing.expectEqual(@as(usize, max_title), bad.title.len);
    try testing.expect(std.mem.startsWith(u8, bad.title, "Finished: copy a/very"));
    try testing.expect(std.mem.startsWith(u8, bad.body, "Took 2 min 5 s. It failed: no such file: zzz"));
    try testing.expect(bad.body.len <= max_body);
    try testing.expectEqual(@as(?Refusal, null), validate(.{ .title = bad.title, .body = bad.body }, .app));
    const hours = longCommandText(&tb, &bb, "x", 3 * 3600_000 + 120_000, null);
    try testing.expectEqualStrings("Took 3 h 2 min.", hours.body);
}

test "machine notices: taken once, replaced by key, cleared when withdrawn, dropped for a new hub" {
    var st: Store = .{};
    var p: Prefs = .{};
    // An application named like a system source cannot touch them.
    _ = try st.send(.app, "net", 1, .{ .title = "an app", .key = "net" }, 0, 10);
    try testing.expect(st.putMachine(3, "net", 0, .{ .title = "Connected", .key = "net" }, 100, 0));
    try testing.expect(!st.putMachine(3, "net", 0, .{ .title = "Connected", .key = "net" }, 100, 0));
    try testing.expectEqual(@as(usize, 2), st.liveTotal());
    try testing.expectEqual(@as(usize, 1), st.liveOf("net"));
    try testing.expectEqual(@as(usize, 1), st.clearMine("net", 0, "net"));
    try testing.expectEqual(@as(usize, 1), st.liveTotal());
    const m = for (st.notices[0..st.n]) |*n| {
        if (n.hub == 3) break n;
    } else unreachable;
    try testing.expectEqual(Kind.system, m.origin);
    const id = m.id;
    // A critical one from the system: banners through do not disturb.
    p.quiet = true;
    try testing.expect(st.putMachine(5, "thermal", 0, .{ .title = "Hot", .urgency = .critical }, 200, 0));
    try testing.expect(mayBanner(&p, .critical, "thermal", false));
    try testing.expect(!mayBanner(&p, .normal, "net", false));
    // Replaced by key: the same notice, a new number, unread again.
    _ = st.seen(0);
    try testing.expect(st.putMachine(7, "net", 0, .{ .title = "Network lost", .key = "net" }, 300, 0));
    try testing.expectEqual(@as(u64, 7), st.find(id).?.hub);
    try testing.expectEqualStrings("Network lost", st.find(id).?.title.get());
    try testing.expect(!st.find(id).?.read);
    // Dismissed stays dismissed: the same number is not taken again.
    try st.dismiss(id);
    try testing.expect(!st.putMachine(7, "net", 0, .{ .title = "Network lost", .key = "net" }, 300, 0));
    try testing.expectEqual(State.dismissed, st.find(id).?.state);
    // Withdrawn at the hub: 5 is no longer live there.
    try testing.expectEqual(@as(usize, 1), st.clearMachine(&.{7}));
    try testing.expectEqual(@as(usize, 0), st.liveTotal());
    // The history keeps the numbers and the cursor.
    st.hub_nonce = 99;
    st.hub_serial = 7;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try st.historyValue(a), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    var back: Store = .{};
    try back.load(try it.parseData(out.items));
    try testing.expectEqual(@as(u64, 99), back.hub_nonce);
    try testing.expectEqual(@as(u64, 7), back.hub_serial);
    try testing.expectEqual(@as(u64, 7), back.find(id).?.hub);
    // Read back, the cursor is the history's word: the hub's start it
    // names has not been met. The same start (this service started again
    // while the hub ran on) keeps everything.
    try testing.expect(!back.hub_met);
    var same = back;
    try testing.expectEqual(Store.HubStart.same, same.meetHub(99).start);
    try testing.expectEqual(back.n, same.n);
    try testing.expectEqual(@as(u64, 7), same.hub_serial);
    // Another start before any was met: the history's is an earlier one
    // (an earlier boot's hub, on the Pi on 2026-12-12), not a hub seen
    // starting again. Every machine notice goes, the app's stays.
    const kept = back.meetHub(123);
    try testing.expectEqual(Store.HubStart.earlier, kept.start);
    try testing.expectEqual(@as(usize, 2), kept.dropped);
    try testing.expectEqual(@as(usize, 1), back.n);
    try testing.expectEqual(@as(u64, 123), back.hub_nonce);
    try testing.expectEqual(@as(u64, 0), back.hub_serial);
    try testing.expect(back.hub_met);
    // Met, and then another start: that one was started again.
    try testing.expectEqual(Store.HubStart.same, back.meetHub(123).start);
    try testing.expectEqual(Store.HubStart.restarted, back.meetHub(124).start);
    // A store with no cursor meets its first hub.
    var fresh: Store = .{};
    try testing.expectEqual(Store.HubStart.first, fresh.meetHub(5).start);
    try testing.expectEqual(Store.HubStart.restarted, fresh.meetHub(6).start);
    // An app's notice cannot claim a hub number in a file.
    const forged = try std.mem.replaceOwned(u8, a, out.items, "hub: 0", "hub: 4");
    try testing.expectError(error.Invalid, back.load(try it.parseData(forged)));
    // The service's own: replaced by key, cleared.
    try testing.expect(st.putSystem("home", .{ .title = "Your home is nearly full", .key = "home-full" }, 1));
    try testing.expect(st.putSystem("home", .{ .title = "Your home is full", .key = "home-full", .urgency = .critical }, 2));
    try testing.expectEqual(@as(usize, 1), st.liveTotal());
    try testing.expectEqual(@as(usize, 1), st.clearSystem("home", "home-full"));
}

test "another node's machine notices: origin node, their own source to mute, kept in the history" {
    var st: Store = .{};
    var p: Prefs = .{};
    // This machine's `net` and node 2's `net` are two sources.
    try testing.expect(st.putMachine(3, "net", 0, .{ .title = "Connected", .key = "net" }, 100, 0));
    try testing.expect(st.putMachine(4, "net", 2, .{ .title = "Connected", .key = "net" }, 100, 0));
    try testing.expectEqual(@as(usize, 2), st.liveTotal());
    const remote = for (st.notices[0..st.n]) |*n| {
        if (n.hub == 4) break n;
    } else unreachable;
    try testing.expectEqual(Kind.node, remote.origin);
    try testing.expectEqual(@as(u64, 2), remote.node);
    var sb: [max_source]u8 = undefined;
    try testing.expectEqualStrings("net@node2", remote.source(&sb));
    try testing.expectEqualStrings("net", sourceId(&sb, "net", 0));
    try testing.expectEqualStrings("a-unit-name-of-24-bytes!@node65535", sourceId(&sb, "a-unit-name-of-24-bytes!", 65535));
    // A key replaces only the same node's: node 2's update leaves ours.
    const id = remote.id;
    try testing.expect(st.putMachine(9, "net", 2, .{ .title = "Network lost", .key = "net" }, 200, 0));
    try testing.expectEqual(@as(usize, 2), st.liveTotal());
    try testing.expectEqualStrings("Network lost", st.find(id).?.title.get());
    try testing.expectEqualStrings("Connected", st.find(1).?.title.get());
    // Muting node 2's leaves this machine's counted, and the other way.
    try testing.expectEqual(@as(usize, 2), st.unread(&p));
    try testing.expect(try p.mute("net@node2", true));
    try testing.expectEqual(@as(usize, 1), st.unread(&p));
    try testing.expect(!mayBanner(&p, .normal, st.find(id).?.source(&sb), false));
    try testing.expect(mayBanner(&p, .normal, st.find(1).?.source(&sb), false));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try st.listValue(a, null, &p);
    var muted_rows: usize = 0;
    for (rows.list) |r| {
        const o = r.record.get("origin").?.record;
        if (r.record.get("muted").?.bool) {
            muted_rows += 1;
            try testing.expectEqualStrings("node", o.get("kind").?.str);
            try testing.expectEqual(@as(i64, 2), o.get("node").?.int);
            try testing.expectEqualStrings("net", o.get("name").?.str);
        }
    }
    try testing.expectEqual(@as(usize, 1), muted_rows);
    // The sources name both.
    const srcs = try st.sourcesValue(a, &p, &.{});
    try testing.expectEqual(@as(usize, 2), srcs.list.len);
    // A name too long for a source is refused; one with a node fits.
    try testing.expectError(error.name_bad, p.mute("x" ** (max_source + 1), true));
    try testing.expect(try p.mute("a-unit-name-of-24-bytes!@node65535", true));
    // Kept in the history as a node's, and read back so.
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try st.historyValue(a), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    var back: Store = .{};
    try back.load(try it.parseData(out.items));
    try testing.expectEqual(Kind.node, back.find(id).?.origin);
    try testing.expectEqual(@as(u64, 2), back.find(id).?.node);
    var pout: std.ArrayList(u8) = .empty;
    try mshl.writeData(try p.fileValue(a), a, &pout);
    var pback: Prefs = .{};
    try pback.load(try it.parseData(pout.items));
    try testing.expect(pback.isMuted("net@node2"));
}

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

test "a notice stamped before the time was known is settled when it is" {
    // Posted 7.9 s into a boot whose wall time is not known.
    const at = stampNow(null, 7_900);
    try std.testing.expect(isUptime(at));
    // The time becomes known at uptime 16 s: 2026-12-11 14:42:18 UTC.
    const wall_now: u64 = 1_797_000_138_000;
    const boot_epoch = wall_now - 16_000;
    const at_wall = settled(at, boot_epoch);
    // now - (uptime_now - uptime_then)
    try std.testing.expectEqual(wall_now - (16_000 - 7_900), at_wall);
    try std.testing.expectEqual(@as(?u64, 8_100), ageMs(wall_now, at_wall));
    // Never an age across the jump; one within the unknown stretch.
    try std.testing.expectEqual(@as(?u64, null), ageMs(wall_now, at));
    try std.testing.expectEqual(@as(?u64, 2_100), ageMs(stampNow(null, 10_000), at));
    // Wall stamps and "none" are left alone.
    try std.testing.expectEqual(wall_now, settled(wall_now, boot_epoch));
    try std.testing.expectEqual(@as(u64, 0), settled(0, boot_epoch));
    try std.testing.expectEqual(@as(?u64, null), ageMs(wall_now, 0));
    // A store's notices, expiry too.
    var st: Store = .{};
    _ = try st.send(.app, "clock", 1, .{ .title = "early", .expires_s = 60 }, 7_900, at);
    _ = try st.send(.app, "clock", 1, .{ .title = "late" }, 20_000, wall_now + 4_000);
    // Not expired while unknown, nor at the moment it is known.
    try std.testing.expectEqual(@as(usize, 0), st.expire(stampNow(null, 9_000)));
    try std.testing.expectEqual(@as(usize, 1), st.settle(boot_epoch));
    try std.testing.expectEqual(at_wall, st.notices[0].at);
    try std.testing.expectEqual(at_wall + 60_000, st.notices[0].expires);
    try std.testing.expectEqual(wall_now + 4_000, st.notices[1].at);
    try std.testing.expectEqual(@as(usize, 0), st.settle(boot_epoch));
    try std.testing.expectEqual(@as(usize, 0), st.expire(wall_now + 1_000));
    try std.testing.expectEqual(@as(usize, 1), st.expire(at_wall + 60_000));
}
