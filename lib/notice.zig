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

    pub fn live(n: *const Notice) bool {
        return n.state == .live;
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

// ------------------------------------------------------------ the list

const Sender = struct {
    name: Str(max_name) = .{},
    used: bool = false,
    /// Sends it may make now, in thousandths.
    milli: u32 = burst * 1000,
    at_ms: u64 = 0,
};

pub const Posted = struct { id: u64, replaced: bool };

pub const Store = struct {
    notices: [max_notices]Notice = undefined,
    n: usize = 0,
    next_id: u64 = 1,
    /// Bumped by every change a reader of the list would see.
    serial: u64 = 1,
    senders: [max_senders]Sender = @splat(.{}),

    pub fn find(s: *Store, id: u64) ?*Notice {
        for (s.notices[0..s.n]) |*n| if (n.id == id) return n;
        return null;
    }

    pub fn liveOf(s: *const Store, sender: []const u8) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (n.live() and n.sender.eql(sender)) k += 1;
        }
        return k;
    }

    pub fn unread(s: *const Store) usize {
        var k: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (n.live() and !n.read) k += 1;
        }
        return k;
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
    }

    /// Post from `sender` (the unit init introduced this end as), on
    /// the end `conn`. A key the sender used on a live notice updates
    /// that notice in place, keeping its id.
    pub fn send(s: *Store, kind: Kind, sender: []const u8, conn: u64, spec: Spec, mono_ms: u64, wall_ms: u64) Err!Posted {
        if (validate(spec, kind)) |r| return errOf(r);
        if (!s.spend(sender, mono_ms)) return error.too_fast;
        if (spec.key.len > 0) {
            for (s.notices[0..s.n]) |*n| {
                if (!n.live() or !n.sender.eql(sender) or !n.key.eql(spec.key)) continue;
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
            if (!n.live() or !n.sender.eql(sender)) continue;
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
    pub fn press(s: *Store, id: u64, button: []const u8) Err!u8 {
        const n = s.find(id) orelse return error.no_such;
        if (!n.live()) return error.no_such;
        if (n.conn == 0) return error.sender_gone;
        for (n.buttons[0..n.nbuttons], 0..) |*b, i| {
            if (!b.id.eql(button)) continue;
            n.state = .answered;
            n.answer = @intCast(i);
            n.read = true;
            s.serial += 1;
            return @intCast(i);
        }
        return error.no_button;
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
        if (!n.sender.eql(sender)) return .{ .how = .gone, .button = 0 };
        return switch (n.state) {
            .live => null,
            .answered => .{ .how = .pressed, .button = n.answer },
            .dismissed => .{ .how = .dismissed, .button = 0 },
            .expired => .{ .how = .expired, .button = 0 },
            .cleared => .{ .how = .cleared, .button = 0 },
        };
    }

    // -------------------------------------------------------- texts

    /// The live notices, newest first, as an mshl list: `sender` null
    /// for every one (the control end's rows), else only that
    /// sender's. Buttons only while the poster can hear them.
    pub fn listValue(s: *const Store, a: std.mem.Allocator, sender: ?[]const u8) mshl.Error!mshl.Value {
        var count: usize = 0;
        for (s.notices[0..s.n]) |*n| {
            if (n.live() and (sender == null or n.sender.eql(sender.?))) count += 1;
        }
        const items = try a.alloc(mshl.Value, count);
        var k: usize = 0;
        var i = s.n;
        while (i > 0) {
            i -= 1;
            const n = &s.notices[i];
            if (!n.live() or (sender != null and !n.sender.eql(sender.?))) continue;
            items[k] = try rowValue(a, n);
            k += 1;
        }
        return .{ .list = items };
    }

    /// The history: every notice kept, live or not, as an mshl record
    /// a later session reads back with `load`.
    pub fn historyValue(s: *const Store, a: std.mem.Allocator) mshl.Error!mshl.Value {
        const items = try a.alloc(mshl.Value, s.n);
        for (s.notices[0..s.n], 0..) |*n, i| items[i] = try keptValue(a, n);
        return try rec(a, &.{ "version", "next", "notices" }, &.{ .{ .int = history_version }, .{ .int = @intCast(s.next_id) }, .{ .list = items } });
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
    const shown: usize = if (alive_only and n.conn == 0) 0 else n.nbuttons;
    const items = try a.alloc(mshl.Value, shown);
    for (items, 0..) |*it, i| {
        it.* = try rec(a, &.{ "id", "label" }, &.{ try str(a, n.buttons[i].id.get()), try str(a, n.buttons[i].label.get()) });
    }
    return .{ .list = items };
}

fn originValue(a: std.mem.Allocator, n: *const Notice) mshl.Error!mshl.Value {
    return rec(a, &.{ "kind", "name", "node" }, &.{ try str(a, @tagName(n.origin)), try str(a, n.sender.get()), .{ .int = @intCast(n.node) } });
}

/// A live notice as a reader sees it.
fn rowValue(a: std.mem.Allocator, n: *const Notice) mshl.Error!mshl.Value {
    const progress: mshl.Value = if (n.progress) |p| .{ .float = @as(f64, @floatFromInt(p)) / 1000.0 } else .nothing;
    return rec(a, &.{ "id", "title", "body", "icon", "urgency", "progress", "buttons", "key", "at", "expires", "read", "origin" }, &.{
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
    });
}

/// A notice as the history keeps it (every field, the buttons whether
/// alive or not, the state and the answer).
fn keptValue(a: std.mem.Allocator, n: *const Notice) mshl.Error!mshl.Value {
    return rec(a, &.{ "id", "kind", "sender", "node", "title", "body", "icon", "key", "urgency", "progress", "buttons", "at", "expires", "read", "state", "answer" }, &.{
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
    Store.fill(n, spec, @intCast(at));
    n.expires = @intCast(expires);
    n.read = boolOf(r.get("read")) orelse return error.Invalid;
    n.state = state;
    n.answer = @intCast(answer);
    n.conn = 0;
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
        _ = decode(junk[0 .. prng.random().uintLessThan(usize, junk.len)]) catch {};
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
    const rows = try st.listValue(arena.allocator(), null);
    try testing.expectEqual(@as(usize, 1), rows.list.len);
    try testing.expectEqual(@as(usize, 0), rows.list[0].record.get("buttons").?.list.len);
    try testing.expectEqualStrings("app", rows.list[0].record.get("origin").?.record.get("name").?.str);
    try testing.expectEqual(@as(usize, 1), st.unread());
    try testing.expectEqual(@as(usize, 1), st.seen(0));
    try testing.expectEqual(@as(usize, 0), st.unread());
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

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}
