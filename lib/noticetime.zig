//! noticetime — notices set for a later time (round 6): the notice
//! service's plan of what is to appear when, kept here so the host can
//! test it. user/noticesvc.zig holds one `Plan`; the commands
//! (user/noticecmds.zig: `notice-at`, `notice-in`, `notice-scheduled`,
//! `notice-cancel`, `notice-enable`) write the wire form with `encode`.
//!
//! A program hands the service a notice and a time, and may exit: the
//! service shows the notice when it is due, as that program's (the end
//! it came on names the sender, as for any notice). Two kinds of time:
//!
//! - `at`: a wall time in the user's zone ("07:00", a date and a time).
//!   It follows the clock: a clock set forward past it brings it due
//!   (late), one set back leaves it waiting, and a change of zone moves
//!   the instant so that it is still 07:00 where the user is. It may
//!   repeat: every day, every weekday (Monday to Friday) or every week.
//! - `in`: a wait ("10m"), on the monotonic clock: setting the wall
//!   clock does not move it. Kept across sign-out by the wall time it
//!   was then due, since a monotonic clock does not outlive a session.
//!
//! The plan is kept in the user's home (`state/notices/scheduled.msh`,
//! the service's folder), so what was set survives sign-out and restart.
//! One whose time passed while the session was down comes due at the
//! next start, marked late (`Fire.late`): the bar says when it was due.
//!
//! What a sender may set is held to `max_per_sender` (a refusal says so),
//! and it lists, cancels and switches only its own; the control end sees
//! and cancels every one. A notice set for later has no buttons of its
//! program's (it may not be there to hear them): the service offers its
//! own, `Snooze N min` and `Dismiss`, and carries them out itself
//! (`Plan.snooze`).

const std = @import("std");
const mshl = @import("mshl.zig");
const notice = @import("notice.zig");

const Str = notice.Str;
const Err = notice.Err;

pub const max_per_sender = 50;
pub const max_items = 200;
/// The longest wait: a week.
pub const max_in_s: u32 = 7 * 24 * 3600;
pub const max_snooze_min = 60;
/// Came due more than this after its time: late (the session was down,
/// the clock was set past it).
pub const late_after_s: i64 = 60;
pub const file_version = 1;

pub const How = enum(u8) { at = 0, in = 1 };
pub const Repeat = enum(u8) { none = 0, daily = 1, weekdays = 2, weekly = 3 };

/// The user's zone, as the service asks the locale service for it: the
/// offset east of UTC, in seconds, at an instant.
pub const Zone = struct {
    ctx: *anyopaque,
    offsetAt: *const fn (ctx: *anyopaque, unix: i64) i64,

    pub fn offset(z: Zone, unix: i64) i64 {
        return z.offsetAt(z.ctx, unix);
    }
};

/// The clocks now: the wall clock (Unix seconds; null when the machine
/// does not know the time) and the monotonic one (ms since boot).
pub const Now = struct { wall: ?i64, mono_ms: u64 };

// ------------------------------------------------------------ civil time
//
// Local times are kept as "local seconds": the Unix second the same
// date and time would be in UTC. (shared/civil.zig is out of this
// module's reach; the arithmetic is Hinnant's, as there.)

pub fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct { year: i64, month: u8, day: u8, hour: u8, minute: u8, second: u8, weekday: u8 };

pub fn civilOf(secs: i64) Civil {
    const days = @divFloor(secs, 86400);
    const rem = secs - days * 86400;
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u8 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{
        .year = if (m <= 2) y + 1 else y,
        .month = m,
        .day = d,
        .hour = @intCast(@divFloor(rem, 3600)),
        .minute = @intCast(@divFloor(@mod(rem, 3600), 60)),
        .second = @intCast(@mod(rem, 60)),
        .weekday = @intCast(@mod(days + 3, 7) + 1),
    };
}

pub fn localSecs(year: i64, month: u8, day: u8, hour: u8, minute: u8, second: u8) i64 {
    return daysFromCivil(year, month, day) * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

fn daysIn(year: i64, month: u8) u8 {
    return switch (month) {
        2 => if ((@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// The instant a local time names in `zone`. In the hour a clock skips
/// (spring forward), the instant it would have been by the offset before
/// (02:30 that never was comes at 03:30); in the hour a clock repeats
/// (fall back), the first. Assumes no two changes of offset within 14
/// hours of each other, which no zone has.
pub fn localToUnix(zone: Zone, local: i64) i64 {
    const span = 14 * 3600;
    const before = zone.offset(local - span);
    const after = zone.offset(local + span);
    const a = local - before;
    const b = local - after;
    const a_ok = a + zone.offset(a) == local;
    const b_ok = b + zone.offset(b) == local;
    if (a_ok and b_ok) return @min(a, b);
    if (a_ok) return a;
    if (b_ok) return b;
    return a;
}

pub fn unixToLocal(zone: Zone, unix: i64) i64 {
    return unix + zone.offset(unix);
}

/// The next local time after `local` (an occurrence that came due) by
/// the repeat: the next day, the next weekday (a Friday's is Monday's),
/// or a week on. `none` has no next.
pub fn nextLocal(local: i64, repeat: Repeat) ?i64 {
    return switch (repeat) {
        .none => null,
        .daily => local + 86400,
        .weekly => local + 7 * 86400,
        .weekdays => blk: {
            var t = local + 86400;
            while (civilOf(t).weekday > 5) t += 86400;
            break :blk t;
        },
    };
}

/// The first occurrence of a repeat at or after `local`: a weekday's on
/// a weekday.
fn firstLocal(local: i64, repeat: Repeat) i64 {
    var t = local;
    if (repeat == .weekdays) while (civilOf(t).weekday > 5) {
        t += 86400;
    };
    return t;
}

// ------------------------------------------------------------ the wire

/// When, as a program asks for it.
pub const When = struct {
    how: How = .in,
    /// `at`: a date (all 0: the next time the time of day comes) and a
    /// time of day, in the user's zone.
    year: u16 = 0,
    month: u8 = 0,
    day: u8 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    /// `in`: seconds.
    in_s: u32 = 0,
    repeat: Repeat = .none,
};

pub const Options = struct {
    /// Offer `Snooze N min` and `Dismiss` (1 to 60; 0: no snooze).
    snooze_min: u8 = 0,
    /// Offer `Dismiss` alone.
    dismiss: bool = false,
    /// Break through do not disturb: only from an end init introduced
    /// with `alarms: true`.
    alarm: bool = false,
    enabled: bool = true,
};

const wire_version = 1;
pub const wire_head = 16;

/// The schedule's wire form, written by the commands into the buffer
/// the service reads: a version, how, the repeat, flags (alarm 1,
/// dismiss 2, disabled 4), the snooze, the date and time (year as 16
/// bits), the wait (32 bits), then the notice in lib/notice.zig's wire
/// form. Null when `out` is too small.
pub fn encode(spec: notice.Spec, when: When, opts: Options, out: []u8) ?usize {
    if (out.len < wire_head) return null;
    out[0] = wire_version;
    out[1] = @intFromEnum(when.how);
    out[2] = @intFromEnum(when.repeat);
    out[3] = @as(u8, @intFromBool(opts.alarm)) | @as(u8, @intFromBool(opts.dismiss)) << 1 | @as(u8, @intFromBool(!opts.enabled)) << 2;
    out[4] = opts.snooze_min;
    std.mem.writeInt(u16, out[5..7], when.year, .little);
    out[7] = when.month;
    out[8] = when.day;
    out[9] = when.hour;
    out[10] = when.minute;
    out[11] = when.second;
    std.mem.writeInt(u32, out[12..16], when.in_s, .little);
    const n = notice.encode(spec, out[wire_head..]) orelse return null;
    return wire_head + n;
}

pub const Decoded = struct { spec: notice.Spec, when: When, opts: Options };

pub fn decode(in: []const u8) Err!Decoded {
    if (in.len < wire_head or in[0] != wire_version) return error.malformed;
    const how = std.enums.fromInt(How, in[1]) orelse return error.malformed;
    const repeat = std.enums.fromInt(Repeat, in[2]) orelse return error.malformed;
    if (in[3] & ~@as(u8, 7) != 0) return error.malformed;
    return .{
        .spec = try notice.decode(in[wire_head..]),
        .when = .{
            .how = how,
            .repeat = repeat,
            .year = std.mem.readInt(u16, in[5..7], .little),
            .month = in[7],
            .day = in[8],
            .hour = in[9],
            .minute = in[10],
            .second = in[11],
            .in_s = std.mem.readInt(u32, in[12..16], .little),
        },
        .opts = .{
            .alarm = in[3] & 1 != 0,
            .dismiss = in[3] & 2 != 0,
            .enabled = in[3] & 4 == 0,
            .snooze_min = in[4],
        },
    };
}

// ------------------------------------------------------------ text a script writes

/// A wait as a script writes it: `90`, `90s`, `10m`, `1h30m`, `2h`,
/// `1d`. Seconds, or null when it is not one (or not 1 s to a week).
pub fn parseWait(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    var total: u64 = 0;
    var num: u64 = 0;
    var digits = false;
    for (text) |c| {
        switch (c) {
            '0'...'9' => {
                num = num * 10 + (c - '0');
                if (num > max_in_s) return null;
                digits = true;
            },
            's', 'm', 'h', 'd' => {
                if (!digits) return null;
                total += num * @as(u64, switch (c) {
                    's' => 1,
                    'm' => 60,
                    'h' => 3600,
                    else => 86400,
                });
                num = 0;
                digits = false;
            },
            else => return null,
        }
    }
    total += num; // a bare number is seconds
    if (total < 1 or total > max_in_s) return null;
    return @intCast(total);
}

/// A time as a script writes it: `07:00`, `7:05:30`, `2026-12-24 18:00`
/// (or with a `T`). Into `w` (how `at`); false when it is not one.
pub fn parseAt(text: []const u8, w: *When) bool {
    w.* = .{ .how = .at, .repeat = w.repeat };
    var t = text;
    if (t.len > 10 and (t[10] == ' ' or t[10] == 'T') and t[4] == '-' and t[7] == '-') {
        const y = std.fmt.parseInt(u16, t[0..4], 10) catch return false;
        const m = std.fmt.parseInt(u8, t[5..7], 10) catch return false;
        const d = std.fmt.parseInt(u8, t[8..10], 10) catch return false;
        if (y < 1970 or m < 1 or m > 12 or d < 1 or d > daysIn(y, m)) return false;
        w.year = y;
        w.month = m;
        w.day = d;
        t = t[11..];
    }
    var it = std.mem.splitScalar(u8, t, ':');
    const hs = it.next() orelse return false;
    const ms = it.next() orelse return false;
    const ss = it.next();
    if (it.next() != null) return false;
    if (hs.len < 1 or hs.len > 2 or ms.len != 2) return false;
    w.hour = std.fmt.parseInt(u8, hs, 10) catch return false;
    w.minute = std.fmt.parseInt(u8, ms, 10) catch return false;
    if (ss) |x| {
        if (x.len != 2) return false;
        w.second = std.fmt.parseInt(u8, x, 10) catch return false;
    }
    return w.hour < 24 and w.minute < 60 and w.second < 60;
}

// ------------------------------------------------------------ the plan

pub const Item = struct {
    id: u64 = 0,
    sender: Str(notice.max_name) = .{},
    title: Str(notice.max_title) = .{},
    body: Str(notice.max_body) = .{},
    icon: Str(notice.max_icon) = .{},
    key: Str(notice.max_key) = .{},
    urgency: notice.Urgency = .normal,
    expires_s: u32 = 0,
    how: How = .in,
    repeat: Repeat = .none,
    /// `at`: the local time it is next due.
    local: i64 = 0,
    /// The instant it is next due (Unix seconds): for `at`, from `local`
    /// as the zone stood when it was worked out; for `in`, as the wall
    /// clock said when it was set (0: the machine did not know).
    due: i64 = 0,
    /// `in`: the monotonic ms it is due, in this run of the service; 0
    /// for one read back from the file, which goes by `due`.
    due_mono: u64 = 0,
    snooze_min: u8 = 0,
    dismiss: bool = false,
    alarm: bool = false,
    enabled: bool = true,

    pub fn spec(it: *const Item) notice.Spec {
        return .{ .title = it.title.get(), .body = it.body.get(), .icon = it.icon.get(), .key = it.key.get(), .urgency = it.urgency, .expires_s = it.expires_s };
    }

    /// Whether it is due now.
    pub fn isDue(it: *const Item, now: Now) bool {
        if (!it.enabled) return false;
        if (it.how == .in and it.due_mono != 0) return now.mono_ms >= it.due_mono;
        // A wait read back from the file that was set when the machine
        // did not know the time: when it is due is not known; it comes
        // now rather than never.
        if (it.due == 0) return true;
        const wall = now.wall orelse return false;
        return wall >= it.due;
    }

    /// Seconds until it is due (0 when due), by the clock it goes by.
    pub fn left(it: *const Item, now: Now) i64 {
        if (it.how == .in and it.due_mono != 0) return @intCast((it.due_mono -| now.mono_ms + 999) / 1000);
        const wall = now.wall orelse return 0;
        return @max(it.due - wall, 0);
    }

    /// Its due instant by the wall clock now (an `in` worked out from
    /// the monotonic clock), for the file and the list.
    pub fn wallDue(it: *const Item, now: Now) i64 {
        if (it.how == .in and it.due_mono != 0) {
            const wall = now.wall orelse return it.due;
            return wall + it.left(now);
        }
        return it.due;
    }
};

/// One that came due, as the service lists it.
pub const Fire = struct {
    item: Item,
    /// When it was due (Unix seconds), when it came more than a minute
    /// after; 0 when on time.
    late: i64,
};

pub const Added = struct { id: u64, replaced: bool };

pub const Plan = struct {
    items: [max_items]Item = undefined,
    n: usize = 0,
    next_id: u64 = 1,
    /// Bumped by every change the file would show.
    serial: u64 = 1,

    pub fn find(p: *Plan, id: u64) ?*Item {
        for (p.items[0..p.n]) |*it| if (it.id == id) return it;
        return null;
    }

    pub fn countOf(p: *const Plan, sender: []const u8) usize {
        var k: usize = 0;
        for (p.items[0..p.n]) |*it| {
            if (it.sender.eql(sender)) k += 1;
        }
        return k;
    }

    /// Set a notice for later from `sender` (the name the end was
    /// introduced by). `may_alarm`: the end was introduced with
    /// `alarms: true`. The same sender's key replaces its waiting one in
    /// place (its id kept). Every limit is a refusal with its reason.
    pub fn add(p: *Plan, sender: []const u8, may_alarm: bool, spec: notice.Spec, when: When, opts: Options, now: Now, zone: Zone) Err!Added {
        if (notice.validate(spec, .app)) |r| return notice.errOf(r);
        if (spec.nbuttons != 0 or spec.progress != null) return error.sched_shape;
        if (opts.alarm and !may_alarm) return error.not_alarm;
        if (opts.snooze_min > max_snooze_min) return error.snooze_range;
        var it: Item = .{
            .urgency = spec.urgency,
            .expires_s = spec.expires_s,
            .how = when.how,
            .repeat = when.repeat,
            .snooze_min = opts.snooze_min,
            .dismiss = opts.dismiss,
            .alarm = opts.alarm,
            .enabled = opts.enabled,
        };
        it.sender.set(sender);
        it.title.set(spec.title);
        it.body.set(spec.body);
        it.icon.set(spec.icon);
        it.key.set(spec.key);
        switch (when.how) {
            .in => {
                if (when.in_s < 1 or when.in_s > max_in_s or when.repeat != .none) return error.when_bad;
                it.due_mono = now.mono_ms + @as(u64, when.in_s) * 1000;
                it.due = if (now.wall) |w| w + when.in_s else 0;
            },
            .at => {
                const wall = now.wall orelse return error.no_clock;
                if (when.hour > 23 or when.minute > 59 or when.second > 59) return error.when_bad;
                const dated = when.year != 0 or when.month != 0 or when.day != 0;
                const now_local = unixToLocal(zone, wall);
                var local: i64 = undefined;
                if (dated) {
                    if (when.year < 1970 or when.month < 1 or when.month > 12 or when.day < 1 or when.day > daysIn(when.year, when.month)) return error.when_bad;
                    local = localSecs(when.year, when.month, when.day, when.hour, when.minute, when.second);
                    local = firstLocal(local, when.repeat);
                    if (localToUnix(zone, local) <= wall) {
                        if (when.repeat == .none) return error.when_past;
                        local = advance(local, when.repeat, zone, wall);
                    }
                } else {
                    const c = civilOf(now_local);
                    local = firstLocal(localSecs(c.year, c.month, c.day, when.hour, when.minute, when.second), when.repeat);
                    if (localToUnix(zone, local) <= wall) {
                        local = if (when.repeat == .none) local + 86400 else advance(local, when.repeat, zone, wall);
                    }
                }
                it.local = local;
                it.due = localToUnix(zone, local);
            },
        }
        if (spec.key.len > 0) for (p.items[0..p.n]) |*o| {
            if (!o.sender.eql(sender) or !o.key.eql(spec.key)) continue;
            it.id = o.id;
            o.* = it;
            p.serial += 1;
            return .{ .id = it.id, .replaced = true };
        };
        if (p.countOf(sender) >= max_per_sender) return error.sched_many;
        if (p.n == max_items) return error.sched_full;
        it.id = p.next_id;
        p.next_id += 1;
        p.items[p.n] = it;
        p.n += 1;
        p.serial += 1;
        return .{ .id = it.id, .replaced = false };
    }

    /// The next occurrence of a repeat whose time is after `wall`.
    fn advance(local: i64, repeat: Repeat, zone: Zone, wall: i64) i64 {
        var t = local;
        while (localToUnix(zone, t) <= wall) t = nextLocal(t, repeat) orelse return t;
        return t;
    }

    /// Take one that is due now into `out`, and set its next time (a
    /// repeat) or let it go. A repeat that missed several times (the
    /// session was down three days) comes once, late, and is set for its
    /// next time after now. False when none is due.
    pub fn takeDue(p: *Plan, now: Now, zone: Zone, out: *Fire) bool {
        for (p.items[0..p.n], 0..) |*it, i| {
            if (!it.isDue(now)) continue;
            var late: i64 = 0;
            if (now.wall) |wall| {
                const in_run = it.how == .in and it.due_mono != 0;
                if (!in_run and it.due != 0 and wall - it.due > late_after_s) late = it.due;
            }
            out.* = .{ .item = it.*, .late = late };
            const wall = now.wall orelse 0;
            if (it.how == .at and it.repeat != .none) {
                it.local = advance(nextLocal(it.local, it.repeat).?, it.repeat, zone, wall);
                it.due = localToUnix(zone, it.local);
            } else {
                std.mem.copyForwards(Item, p.items[i .. p.n - 1], p.items[i + 1 .. p.n]);
                p.n -= 1;
            }
            p.serial += 1;
            return true;
        }
        return false;
    }

    /// The zone changed (or its rules): every `at` keeps its local time
    /// and its instant is worked out again. One that is now past comes
    /// due at the next look, as with a clock set forward. Whether any
    /// instant moved.
    pub fn rezone(p: *Plan, zone: Zone) bool {
        var moved = false;
        for (p.items[0..p.n]) |*it| {
            if (it.how != .at) continue;
            const due = localToUnix(zone, it.local);
            if (due != it.due) moved = true;
            it.due = due;
        }
        if (moved) p.serial += 1;
        return moved;
    }

    /// Cancel `sender`'s own (null: the control end, any one): `id`, or
    /// (id 0) the one with `key`. How many.
    pub fn cancel(p: *Plan, sender: ?[]const u8, id: u64, key: []const u8) usize {
        var k: usize = 0;
        var i: usize = 0;
        while (i < p.n) {
            const it = &p.items[i];
            const mine = sender == null or it.sender.eql(sender.?);
            const hit = mine and (if (id != 0) it.id == id else key.len > 0 and it.key.eql(key));
            if (hit) {
                std.mem.copyForwards(Item, p.items[i .. p.n - 1], p.items[i + 1 .. p.n]);
                p.n -= 1;
                k += 1;
            } else i += 1;
        }
        if (k > 0) p.serial += 1;
        return k;
    }

    /// Switch `sender`'s own (null: any) on or off. A repeat switched
    /// on again is set for its next time after now; a one-off whose time
    /// passed while it was off comes due at once.
    pub fn enable(p: *Plan, sender: ?[]const u8, id: u64, on: bool, now: Now, zone: Zone) Err!bool {
        const it = p.find(id) orelse return error.no_such;
        if (sender) |s| if (!it.sender.eql(s)) return error.no_such;
        if (it.enabled == on) return false;
        it.enabled = on;
        if (on and it.how == .at and it.repeat != .none) {
            if (now.wall) |wall| {
                it.local = advance(it.local, it.repeat, zone, wall);
                it.due = localToUnix(zone, it.local);
            }
        }
        p.serial += 1;
        return true;
    }

    /// The user pressed Snooze on a notice that came due: the same
    /// notice, from the same sender, `min` minutes on, once. Held to the
    /// sender's limit like any other.
    pub fn snooze(p: *Plan, sender: []const u8, n: *const notice.Notice, min: u8, now: Now, zone: Zone) Err!Added {
        var spec: notice.Spec = .{ .title = n.title.get(), .body = n.body.get(), .icon = n.icon.get(), .urgency = n.urgency };
        spec.key = "";
        return p.add(sender, n.alarm, spec, .{ .how = .in, .in_s = @as(u32, min) * 60 }, .{ .snooze_min = min, .alarm = n.alarm }, now, zone);
    }

    // -------------------------------------------------------- texts

    /// What is waiting, soonest first, as an mshl list: `sender` null for
    /// every one (the control end, each with its sender), else that
    /// sender's.
    pub fn listValue(p: *const Plan, a: std.mem.Allocator, sender: ?[]const u8, now: Now) mshl.Error!mshl.Value {
        var picked: std.ArrayList(*const Item) = .empty;
        for (p.items[0..p.n]) |*it| {
            if (sender == null or it.sender.eql(sender.?)) try picked.append(a, it);
        }
        const S = struct {
            fn lt(nw: Now, x: *const Item, y: *const Item) bool {
                if (x.enabled != y.enabled) return x.enabled;
                return x.wallDue(nw) < y.wallDue(nw);
            }
        };
        std.mem.sort(*const Item, picked.items, now, S.lt);
        const items = try a.alloc(mshl.Value, picked.items.len);
        for (picked.items, items) |it, *v| v.* = try itemValue(a, it, now, sender == null);
        return .{ .list = items };
    }

    /// The file: `{ version, next, items }`, each `in` by the wall time it
    /// is due now.
    pub fn fileValue(p: *const Plan, a: std.mem.Allocator, now: Now) mshl.Error!mshl.Value {
        const items = try a.alloc(mshl.Value, p.n);
        for (p.items[0..p.n], items) |*it, *v| {
            var tb: [24]u8 = undefined;
            v.* = try rec(a, &.{ "id", "sender", "title", "body", "icon", "key", "urgency", "expires", "how", "repeat", "local", "due", "snooze", "dismiss", "alarm", "enabled" }, &.{
                .{ .int = @intCast(it.id) },
                try str(a, it.sender.get()),
                try str(a, it.title.get()),
                try str(a, it.body.get()),
                try str(a, it.icon.get()),
                try str(a, it.key.get()),
                try str(a, @tagName(it.urgency)),
                .{ .int = it.expires_s },
                try str(a, @tagName(it.how)),
                try str(a, @tagName(it.repeat)),
                try str(a, if (it.how == .at) localText(&tb, it.local) else ""),
                .{ .int = it.wallDue(now) },
                .{ .int = it.snooze_min },
                .{ .bool = it.dismiss },
                .{ .bool = it.alarm },
                .{ .bool = it.enabled },
            });
        }
        return rec(a, &.{ "version", "next", "items" }, &.{ .{ .int = file_version }, .{ .int = @intCast(p.next_id) }, .{ .list = items } });
    }

    /// Read the file back, strictly: anything not as this service wrote
    /// it is refused whole, and the plan is empty.
    pub fn load(p: *Plan, v: mshl.Value) error{Invalid}!void {
        p.* = .{};
        errdefer p.* = .{};
        if (v != .record) return error.Invalid;
        if (intOf(v.record.get("version")) != file_version) return error.Invalid;
        const next = intOf(v.record.get("next")) orelse return error.Invalid;
        const l = v.record.get("items") orelse return error.Invalid;
        if (l != .list or l.list.len > max_items) return error.Invalid;
        var top: u64 = 0;
        for (l.list) |x| {
            const it = &p.items[p.n];
            try readItem(x, it);
            for (p.items[0..p.n]) |*o| {
                if (o.id == it.id) return error.Invalid;
                if (it.key.len > 0 and o.key.eql(it.key.get()) and o.sender.eql(it.sender.get())) return error.Invalid;
            }
            if (p.countOf(it.sender.get()) >= max_per_sender) return error.Invalid;
            top = @max(top, it.id);
            p.n += 1;
        }
        if (next < 1 or @as(u64, @intCast(next)) <= top) return error.Invalid;
        p.next_id = @intCast(next);
    }
};

/// `2026-12-24T07:00:00`, a local time.
pub fn localText(buf: *[24]u8, local: i64) []const u8 {
    const c = civilOf(local);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(@max(c.year, 0))), c.month, c.day, c.hour, c.minute, c.second }) catch buf[0..0];
}

fn parseLocal(t: []const u8) ?i64 {
    if (t.len != 19 or t[4] != '-' or t[7] != '-' or t[10] != 'T' or t[13] != ':' or t[16] != ':') return null;
    const y = std.fmt.parseInt(u16, t[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, t[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, t[8..10], 10) catch return null;
    const hh = std.fmt.parseInt(u8, t[11..13], 10) catch return null;
    const mm = std.fmt.parseInt(u8, t[14..16], 10) catch return null;
    const ss = std.fmt.parseInt(u8, t[17..19], 10) catch return null;
    if (y < 1970 or m < 1 or m > 12 or d < 1 or d > daysIn(y, m) or hh > 23 or mm > 59 or ss > 59) return null;
    return localSecs(y, m, d, hh, mm, ss);
}

fn itemValue(a: std.mem.Allocator, it: *const Item, now: Now, with_sender: bool) mshl.Error!mshl.Value {
    var tb: [24]u8 = undefined;
    const local = if (it.how == .at) localText(&tb, it.local) else "";
    const date = if (local.len >= 10) local[0..10] else "";
    const time = if (local.len >= 16) local[11..16] else "";
    const keys = [_][]const u8{ "id", "title", "body", "icon", "key", "urgency", "how", "repeat", "date", "time", "due", "left", "snooze", "dismiss", "alarm", "enabled", "sender" };
    const vals = [_]mshl.Value{
        .{ .int = @intCast(it.id) },
        try str(a, it.title.get()),
        try str(a, it.body.get()),
        try str(a, it.icon.get()),
        try str(a, it.key.get()),
        try str(a, @tagName(it.urgency)),
        try str(a, @tagName(it.how)),
        try str(a, @tagName(it.repeat)),
        try str(a, date),
        try str(a, time),
        .{ .int = it.wallDue(now) },
        .{ .int = it.left(now) },
        .{ .int = it.snooze_min },
        .{ .bool = it.dismiss },
        .{ .bool = it.alarm },
        .{ .bool = it.enabled },
        try str(a, it.sender.get()),
    };
    return rec(a, keys[0 .. keys.len - @intFromBool(!with_sender)], vals[0 .. vals.len - @intFromBool(!with_sender)]);
}

fn readItem(v: mshl.Value, it: *Item) error{Invalid}!void {
    if (v != .record) return error.Invalid;
    const r = v.record;
    if (r.keys.len != 16) return error.Invalid;
    const id = intOf(r.get("id")) orelse return error.Invalid;
    const expires = intOf(r.get("expires")) orelse return error.Invalid;
    const due = intOf(r.get("due")) orelse return error.Invalid;
    const snooze_min = intOf(r.get("snooze")) orelse return error.Invalid;
    if (id < 1 or expires < 0 or expires > notice.max_expires_s or due < 0 or snooze_min < 0 or snooze_min > max_snooze_min) return error.Invalid;
    const sender = strOf(r.get("sender")) orelse return error.Invalid;
    if (!notice.nameOk(sender)) return error.Invalid;
    const urgency = std.meta.stringToEnum(notice.Urgency, strOf(r.get("urgency")) orelse return error.Invalid) orelse return error.Invalid;
    const how = std.meta.stringToEnum(How, strOf(r.get("how")) orelse return error.Invalid) orelse return error.Invalid;
    const repeat = std.meta.stringToEnum(Repeat, strOf(r.get("repeat")) orelse return error.Invalid) orelse return error.Invalid;
    const spec: notice.Spec = .{
        .title = strOf(r.get("title")) orelse return error.Invalid,
        .body = strOf(r.get("body")) orelse return error.Invalid,
        .icon = strOf(r.get("icon")) orelse return error.Invalid,
        .key = strOf(r.get("key")) orelse return error.Invalid,
        .urgency = urgency,
        .expires_s = @intCast(expires),
    };
    if (notice.validate(spec, .app) != null) return error.Invalid;
    it.* = .{
        .id = @intCast(id),
        .urgency = urgency,
        .expires_s = @intCast(expires),
        .how = how,
        .repeat = repeat,
        .due = due,
        .snooze_min = @intCast(snooze_min),
        .dismiss = boolOf(r.get("dismiss")) orelse return error.Invalid,
        .alarm = boolOf(r.get("alarm")) orelse return error.Invalid,
        .enabled = boolOf(r.get("enabled")) orelse return error.Invalid,
    };
    it.sender.set(sender);
    it.title.set(spec.title);
    it.body.set(spec.body);
    it.icon.set(spec.icon);
    it.key.set(spec.key);
    const lt = strOf(r.get("local")) orelse return error.Invalid;
    switch (how) {
        .at => it.local = parseLocal(lt) orelse return error.Invalid,
        .in => if (lt.len != 0 or repeat != .none) return error.Invalid,
    }
}

fn rec(a: std.mem.Allocator, keys: []const []const u8, vals: []const mshl.Value) mshl.Error!mshl.Value {
    return .{ .record = .{ .keys = try a.dupe([]const u8, keys), .vals = try a.dupe(mshl.Value, vals) } };
}

fn str(a: std.mem.Allocator, t: []const u8) mshl.Error!mshl.Value {
    return .{ .str = try a.dupe(u8, t) };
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

// ------------------------------------------------------------ tests

const testing = std.testing;

/// A zone for the tests: a fixed offset, or US Central with its 2026
/// changes (8 March 08:00 UTC to summer, 1 November 07:00 UTC back).
const TestZone = struct {
    fixed: ?i64 = null,
    fn offsetAt(ctx: *anyopaque, unix: i64) i64 {
        const z: *TestZone = @ptrCast(@alignCast(ctx));
        if (z.fixed) |f| return f;
        const spring = localSecs(2026, 3, 8, 8, 0, 0);
        const fall = localSecs(2026, 11, 1, 7, 0, 0);
        return if (unix >= spring and unix < fall) -5 * 3600 else -6 * 3600;
    }
    fn zone(z: *TestZone) Zone {
        return .{ .ctx = z, .offsetAt = offsetAt };
    }
};

fn utc(y: i64, m: u8, d: u8, hh: u8, mm: u8, ss: u8) i64 {
    return localSecs(y, m, d, hh, mm, ss);
}

test "local time to an instant: a fixed zone, summer time, and the hours a change skips or repeats" {
    var tz: TestZone = .{};
    const z = tz.zone();
    // A winter 07:00 in Chicago is 13:00 UTC; a summer one 12:00.
    try testing.expectEqual(utc(2026, 1, 15, 13, 0, 0), localToUnix(z, localSecs(2026, 1, 15, 7, 0, 0)));
    try testing.expectEqual(utc(2026, 7, 15, 12, 0, 0), localToUnix(z, localSecs(2026, 7, 15, 7, 0, 0)));
    // 02:30 on 8 March never was: it comes as 03:30 CDT (08:30 UTC).
    try testing.expectEqual(utc(2026, 3, 8, 8, 30, 0), localToUnix(z, localSecs(2026, 3, 8, 2, 30, 0)));
    // 01:30 on 1 November was twice: the first (CDT, 06:30 UTC).
    try testing.expectEqual(utc(2026, 11, 1, 6, 30, 0), localToUnix(z, localSecs(2026, 11, 1, 1, 30, 0)));
    // And back the other way.
    try testing.expectEqual(localSecs(2026, 7, 15, 7, 0, 0), unixToLocal(z, utc(2026, 7, 15, 12, 0, 0)));
    var fixed: TestZone = .{ .fixed = 5 * 3600 + 1800 };
    try testing.expectEqual(utc(2026, 1, 15, 1, 30, 0), localToUnix(fixed.zone(), localSecs(2026, 1, 15, 7, 0, 0)));
}

test "texts a script writes: waits and times" {
    try testing.expectEqual(@as(?u32, 600), parseWait("10m"));
    try testing.expectEqual(@as(?u32, 5400), parseWait("1h30m"));
    try testing.expectEqual(@as(?u32, 90), parseWait("90"));
    try testing.expectEqual(@as(?u32, 90), parseWait("90s"));
    try testing.expectEqual(@as(?u32, 86400), parseWait("1d"));
    try testing.expectEqual(@as(?u32, null), parseWait("8d"));
    try testing.expectEqual(@as(?u32, null), parseWait("0s"));
    try testing.expectEqual(@as(?u32, null), parseWait("m"));
    try testing.expectEqual(@as(?u32, null), parseWait("10x"));
    try testing.expectEqual(@as(?u32, null), parseWait(""));
    var w: When = .{};
    try testing.expect(parseAt("07:00", &w));
    try testing.expectEqual(@as(u8, 7), w.hour);
    try testing.expectEqual(@as(u16, 0), w.year);
    try testing.expect(parseAt("7:05:30", &w));
    try testing.expectEqual(@as(u8, 30), w.second);
    try testing.expect(parseAt("2026-12-24 18:00", &w));
    try testing.expectEqual(@as(u8, 24), w.day);
    try testing.expect(parseAt("2026-12-24T18:00:05", &w));
    try testing.expect(!parseAt("24:00", &w));
    try testing.expect(!parseAt("7:5", &w));
    try testing.expect(!parseAt("2026-02-30 08:00", &w));
    try testing.expect(!parseAt("noon", &w));
}

test "the wire carries a schedule whole, and refuses one that is not" {
    const spec: notice.Spec = .{ .title = "Wake up", .body = "It is time", .key = "alarm-1" };
    var buf: [256]u8 = undefined;
    const len = encode(spec, .{ .how = .at, .hour = 7, .minute = 30, .repeat = .weekdays }, .{ .snooze_min = 10, .alarm = true, .enabled = false }, &buf).?;
    const d = try decode(buf[0..len]);
    try testing.expectEqualStrings("Wake up", d.spec.title);
    try testing.expectEqual(How.at, d.when.how);
    try testing.expectEqual(Repeat.weekdays, d.when.repeat);
    try testing.expectEqual(@as(u8, 30), d.when.minute);
    try testing.expectEqual(@as(u8, 10), d.opts.snooze_min);
    try testing.expect(d.opts.alarm and !d.opts.enabled and !d.opts.dismiss);
    for (0..len) |cut| try testing.expectError(error.malformed, decode(buf[0..cut]));
    var bad = buf;
    bad[2] = 9;
    try testing.expectError(error.malformed, decode(bad[0..len]));
}

const sec = 1000;

fn nowAt(wall: i64, mono: u64) Now {
    return .{ .wall = wall, .mono_ms = mono };
}

test "at: today or tomorrow, a date, the past refused, and repeats daily, on weekdays and weekly" {
    var tz: TestZone = .{};
    const z = tz.zone();
    var p: Plan = .{};
    // Thursday 10 December 2026, 06:00 in Chicago (12:00 UTC).
    const wall = utc(2026, 12, 10, 12, 0, 0);
    const n = nowAt(wall, 0);
    const today = try p.add("clock", true, .{ .title = "today" }, .{ .how = .at, .hour = 7 }, .{}, n, z);
    try testing.expectEqual(utc(2026, 12, 10, 13, 0, 0), p.find(today.id).?.due);
    const tomorrow = try p.add("clock", true, .{ .title = "tomorrow" }, .{ .how = .at, .hour = 5 }, .{}, n, z);
    try testing.expectEqual(utc(2026, 12, 11, 11, 0, 0), p.find(tomorrow.id).?.due);
    const dated = try p.add("clock", true, .{ .title = "eve" }, .{ .how = .at, .year = 2026, .month = 12, .day = 24, .hour = 18 }, .{}, n, z);
    try testing.expectEqual(utc(2026, 12, 25, 0, 0, 0), p.find(dated.id).?.due);
    try testing.expectError(error.when_past, p.add("clock", true, .{ .title = "x" }, .{ .how = .at, .year = 2026, .month = 12, .day = 1, .hour = 8 }, .{}, n, z));
    try testing.expectError(error.when_bad, p.add("clock", true, .{ .title = "x" }, .{ .how = .at, .hour = 24 }, .{}, n, z));
    try testing.expectError(error.when_bad, p.add("clock", true, .{ .title = "x" }, .{ .how = .in, .in_s = 60, .repeat = .daily }, .{}, n, z));
    try testing.expectError(error.no_clock, p.add("clock", true, .{ .title = "x" }, .{ .how = .at, .hour = 7 }, .{}, .{ .wall = null, .mono_ms = 0 }, z));

    // Weekdays at 07:00, set on Thursday at 06:00: Thursday, Friday,
    // then Monday.
    var w: Plan = .{};
    const wd = try w.add("clock", true, .{ .title = "work" }, .{ .how = .at, .hour = 7, .repeat = .weekdays }, .{}, n, z);
    var f: Fire = undefined;
    try testing.expect(!w.takeDue(nowAt(utc(2026, 12, 10, 12, 59, 59), 0), z, &f));
    try testing.expect(w.takeDue(nowAt(utc(2026, 12, 10, 13, 0, 0), 0), z, &f));
    try testing.expectEqual(@as(i64, 0), f.late);
    try testing.expectEqual(utc(2026, 12, 11, 13, 0, 0), w.find(wd.id).?.due);
    try testing.expect(w.takeDue(nowAt(utc(2026, 12, 11, 13, 0, 1), 0), z, &f));
    try testing.expectEqual(utc(2026, 12, 14, 13, 0, 0), w.find(wd.id).?.due);
    // Set on a Saturday, a weekday alarm's first is Monday.
    var sat: Plan = .{};
    const s = try sat.add("clock", true, .{ .title = "work" }, .{ .how = .at, .hour = 7, .repeat = .weekdays }, .{}, nowAt(utc(2026, 12, 12, 12, 0, 0), 0), z);
    try testing.expectEqual(utc(2026, 12, 14, 13, 0, 0), sat.find(s.id).?.due);
    // Weekly from a date: that weekday each week.
    var wk: Plan = .{};
    const k = try wk.add("clock", true, .{ .title = "bins" }, .{ .how = .at, .year = 2026, .month = 12, .day = 7, .hour = 19, .repeat = .weekly }, .{}, n, z);
    try testing.expectEqual(utc(2026, 12, 15, 1, 0, 0), wk.find(k.id).?.due); // Monday the 14th, 19:00 CST
    // Daily across the change back to winter time: still 07:00 local.
    var dl: Plan = .{};
    const dd = try dl.add("clock", true, .{ .title = "wake" }, .{ .how = .at, .hour = 7, .repeat = .daily }, .{}, nowAt(utc(2026, 10, 31, 13, 0, 0), 0), z);
    try testing.expectEqual(utc(2026, 11, 1, 13, 0, 0), dl.find(dd.id).?.due); // already CST on the 1st
    try testing.expect(dl.takeDue(nowAt(utc(2026, 11, 1, 13, 0, 0), 0), z, &f));
    try testing.expectEqual(utc(2026, 11, 2, 13, 0, 0), dl.find(dd.id).?.due);
}

test "in: on the monotonic clock, whatever the wall clock does" {
    var tz: TestZone = .{ .fixed = 0 };
    const z = tz.zone();
    var p: Plan = .{};
    const a = try p.add("terminal", false, .{ .title = "tea" }, .{ .how = .in, .in_s = 600 }, .{}, nowAt(1_000_000, 50 * sec), z);
    var f: Fire = undefined;
    // The wall clock set a day forward: not due.
    try testing.expect(!p.takeDue(nowAt(1_000_000 + 86400, 60 * sec), z, &f));
    // Set an hour back: still not; due on the monotonic clock, on time.
    try testing.expect(!p.takeDue(nowAt(1_000_000 - 3600, 649 * sec), z, &f));
    try testing.expectEqual(@as(i64, 1), p.find(a.id).?.left(nowAt(0, 649 * sec)));
    try testing.expect(p.takeDue(nowAt(1_000_000 - 3600, 650 * sec), z, &f));
    try testing.expectEqual(@as(i64, 0), f.late);
    try testing.expectEqualStrings("tea", f.item.title.get());
    try testing.expectEqual(@as(usize, 0), p.n);
    // Without a wall clock a wait still works.
    _ = try p.add("terminal", false, .{ .title = "x" }, .{ .how = .in, .in_s = 1 }, .{}, .{ .wall = null, .mono_ms = 0 }, z);
    try testing.expect(p.takeDue(.{ .wall = null, .mono_ms = 1000 }, z, &f));
}

test "at follows the wall clock: set forward it comes late, set back it waits; a zone change moves the instant" {
    var tz: TestZone = .{ .fixed = -6 * 3600 };
    const z = tz.zone();
    var p: Plan = .{};
    const wall = utc(2026, 12, 10, 12, 0, 0); // 06:00 local
    const one = try p.add("clock", true, .{ .title = "once" }, .{ .how = .at, .hour = 7 }, .{}, nowAt(wall, 0), z);
    const rep = try p.add("clock", true, .{ .title = "daily" }, .{ .how = .at, .hour = 8, .repeat = .daily }, .{}, nowAt(wall, 0), z);
    var f: Fire = undefined;
    // The clock set back an hour: nothing yet.
    try testing.expect(!p.takeDue(nowAt(wall - 3600, 1), z, &f));
    // Set forward to 09:30 local: both come, late, once each.
    const later = utc(2026, 12, 10, 15, 30, 0);
    try testing.expect(p.takeDue(nowAt(later, 2), z, &f));
    try testing.expectEqual(one.id, f.item.id);
    try testing.expectEqual(utc(2026, 12, 10, 13, 0, 0), f.late);
    try testing.expect(p.takeDue(nowAt(later, 2), z, &f));
    try testing.expectEqual(rep.id, f.item.id);
    try testing.expectEqual(utc(2026, 12, 10, 14, 0, 0), f.late);
    try testing.expect(!p.takeDue(nowAt(later, 2), z, &f));
    // The repeat is set for tomorrow 08:00; the clock set back past
    // today's 08:00 does not bring it again.
    try testing.expectEqual(utc(2026, 12, 11, 14, 0, 0), p.find(rep.id).?.due);
    try testing.expect(!p.takeDue(nowAt(utc(2026, 12, 10, 14, 30, 0), 3), z, &f));
    // The user moves to New York: still 08:00 where they are.
    tz.fixed = -5 * 3600;
    try testing.expect(p.rezone(z));
    try testing.expectEqual(utc(2026, 12, 11, 13, 0, 0), p.find(rep.id).?.due);
    try testing.expect(!p.rezone(z));
}

test "late: a time that passed while the session was down comes once, marked; a repeat goes on after now" {
    var tz: TestZone = .{ .fixed = 0 };
    const z = tz.zone();
    var p: Plan = .{};
    const wall = utc(2026, 12, 10, 6, 0, 0);
    _ = try p.add("clock", true, .{ .title = "daily" }, .{ .how = .at, .hour = 7, .repeat = .daily }, .{}, nowAt(wall, 0), z);
    _ = try p.add("timer", false, .{ .title = "wait" }, .{ .how = .in, .in_s = 30 }, .{}, nowAt(wall, 0), z);
    // Signed out: written, read back three days later (a new run of the
    // service: the monotonic clock starts again).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try p.fileValue(a, nowAt(wall + 10, 10 * sec)), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = struct {
        fn f(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
            return null;
        }
    }.f });
    var back: Plan = .{};
    try back.load(try it.parseData(out.items));
    try testing.expectEqual(@as(usize, 2), back.n);
    const later = utc(2026, 12, 13, 9, 0, 0);
    var f: Fire = undefined;
    var seen: usize = 0;
    while (back.takeDue(nowAt(later, 1), z, &f)) : (seen += 1) {
        if (std.mem.eql(u8, f.item.title.get(), "daily")) try testing.expectEqual(utc(2026, 12, 10, 7, 0, 0), f.late);
        if (std.mem.eql(u8, f.item.title.get(), "wait")) try testing.expectEqual(wall + 30, f.late);
    }
    try testing.expectEqual(@as(usize, 2), seen);
    try testing.expectEqual(@as(usize, 1), back.n);
    try testing.expectEqual(utc(2026, 12, 14, 7, 0, 0), back.items[0].due);
    // Read back on time (within a minute of its time), a wait is not late.
    var again: Plan = .{};
    try again.load(try it.parseData(out.items));
    _ = again.cancel(null, 1, "");
    try testing.expect(again.takeDue(nowAt(wall + 45, 1), z, &f));
    try testing.expectEqual(@as(i64, 0), f.late);
}

test "a sender's limit, its own only, keys replace; the control end sees and cancels all" {
    var tz: TestZone = .{ .fixed = 0 };
    const z = tz.zone();
    var p: Plan = .{};
    const n = nowAt(1_000_000, 0);
    for (0..max_per_sender) |_| _ = try p.add("clock", true, .{ .title = "x" }, .{ .how = .in, .in_s = 60 }, .{}, n, z);
    try testing.expectError(error.sched_many, p.add("clock", true, .{ .title = "x" }, .{ .how = .in, .in_s = 60 }, .{}, n, z));
    // Another sender is not held by clock's.
    const t = try p.add("terminal", false, .{ .title = "t", .key = "k" }, .{ .how = .in, .in_s = 60 }, .{}, n, z);
    const t2 = try p.add("terminal", false, .{ .title = "t2", .key = "k" }, .{ .how = .in, .in_s = 90 }, .{}, n, z);
    try testing.expectEqual(t.id, t2.id);
    try testing.expect(t2.replaced);
    try testing.expectEqualStrings("t2", p.find(t.id).?.title.get());
    // Its own only: clock cannot cancel terminal's, nor switch it.
    try testing.expectEqual(@as(usize, 0), p.cancel("clock", t.id, ""));
    try testing.expectError(error.no_such, p.enable("clock", t.id, false, n, z));
    try testing.expectEqual(@as(usize, 1), p.cancel("terminal", 0, "k"));
    // The control end lists every one, with its sender, and cancels any.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const all = try p.listValue(arena.allocator(), null, n);
    try testing.expectEqual(@as(usize, max_per_sender), all.list.len);
    try testing.expectEqualStrings("clock", all.list[0].record.get("sender").?.str);
    const mine = try p.listValue(arena.allocator(), "clock", n);
    try testing.expect(mine.list[0].record.get("sender") == null);
    try testing.expectEqual(@as(usize, 1), p.cancel(null, p.items[3].id, ""));
    // Limits and shapes refused with their reasons.
    var q: Plan = .{};
    try testing.expectError(error.not_alarm, q.add("terminal", false, .{ .title = "x" }, .{ .how = .in, .in_s = 60 }, .{ .alarm = true }, n, z));
    try testing.expectError(error.snooze_range, q.add("clock", true, .{ .title = "x" }, .{ .how = .in, .in_s = 60 }, .{ .snooze_min = 61 }, n, z));
    var b: notice.Spec = .{ .title = "x", .nbuttons = 1 };
    b.buttons[0] = .{ .id = "a", .label = "A" };
    try testing.expectError(error.sched_shape, q.add("clock", true, b, .{ .how = .in, .in_s = 60 }, .{}, n, z));
    try testing.expectError(error.critical, q.add("clock", true, .{ .title = "x", .urgency = .critical }, .{ .how = .in, .in_s = 60 }, .{}, n, z));
}

test "switched off it waits; on again a repeat goes on from now" {
    var tz: TestZone = .{ .fixed = 0 };
    const z = tz.zone();
    var p: Plan = .{};
    const wall = utc(2026, 12, 10, 6, 0, 0);
    const a = try p.add("clock", true, .{ .title = "wake" }, .{ .how = .at, .hour = 7, .repeat = .daily }, .{}, nowAt(wall, 0), z);
    try testing.expect(try p.enable("clock", a.id, false, nowAt(wall, 0), z));
    try testing.expect(!try p.enable("clock", a.id, false, nowAt(wall, 0), z));
    var f: Fire = undefined;
    try testing.expect(!p.takeDue(nowAt(utc(2026, 12, 12, 8, 0, 0), 0), z, &f));
    try testing.expect(try p.enable(null, a.id, true, nowAt(utc(2026, 12, 12, 8, 0, 0), 0), z));
    try testing.expectEqual(utc(2026, 12, 13, 7, 0, 0), p.find(a.id).?.due);
}

test "snooze: the service sets the notice again, from its sender, and the store presses its own buttons" {
    var tz: TestZone = .{ .fixed = 0 };
    const z = tz.zone();
    var st: notice.Store = .{};
    var p: Plan = .{};
    const id = st.putScheduled("clock", .{ .title = "Alarm", .body = "07:00", .key = "alarm-1" }, 1000, .{ .snooze_min = 10, .alarm = true }).?;
    const n = st.find(id).?;
    try testing.expect(n.owned and n.conn == 0 and n.nbuttons == 2);
    try testing.expectEqualStrings("Snooze 10 min", n.buttons[0].label.get());
    // Pressed with nobody listening: the service's own button works.
    try testing.expectEqual(@as(u8, 0), try st.press(id, "snooze"));
    try testing.expectEqual(notice.State.answered, n.state);
    const s = try p.snooze("clock", n, n.snooze_min, nowAt(100, 5 * sec), z);
    const it = p.find(s.id).?;
    try testing.expectEqual(@as(u64, 605 * sec), it.due_mono);
    try testing.expect(it.alarm and it.snooze_min == 10 and it.key.len == 0);
    // Dismiss dismisses.
    const d = st.putScheduled("clock", .{ .title = "Timer" }, 1000, .{ .dismiss = true }).?;
    try testing.expectEqual(@as(u8, 0), try st.press(d, "dismiss"));
    try testing.expectEqual(notice.State.dismissed, st.find(d).?.state);
    // The row offers the buttons though its sender is not there; the
    // banner stamp lets an alarm through do not disturb, not a mute.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prefs: notice.Prefs = .{ .quiet = true };
    const late = st.putScheduled("clock", .{ .title = "Wake" }, 1000, .{ .snooze_min = 5, .alarm = true, .late_ms = 500 }).?;
    const plain = st.putScheduled("terminal", .{ .title = "Tea" }, 1000, .{}).?;
    const rows = try st.listValue(arena.allocator(), null, &prefs);
    for (rows.list) |r| {
        const rid: u64 = @intCast(r.record.get("id").?.int);
        if (rid == late) {
            try testing.expectEqual(@as(usize, 2), r.record.get("buttons").?.list.len);
            try testing.expect(r.record.get("banner").?.bool);
            try testing.expectEqual(@as(i64, 500), r.record.get("late").?.int);
        }
        if (rid == plain) try testing.expect(!r.record.get("banner").?.bool);
    }
    _ = try prefs.mute("clock", true);
    try testing.expect(!notice.mayBanner(&prefs, .normal, "clock", true));
}

test "the file: a bad one is refused whole" {
    var tz: TestZone = .{ .fixed = 0 };
    const z = tz.zone();
    var p: Plan = .{};
    const n = nowAt(utc(2026, 12, 10, 6, 0, 0), 0);
    _ = try p.add("clock", true, .{ .title = "a", .key = "alarm-1" }, .{ .how = .at, .hour = 7, .repeat = .weekdays }, .{ .snooze_min = 10, .alarm = true }, n, z);
    _ = try p.add("clock", true, .{ .title = "b" }, .{ .how = .in, .in_s = 60 }, .{ .dismiss = true, .enabled = false }, n, z);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try mshl.writeData(try p.fileValue(a, n), a, &out);
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = struct {
        fn f(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
            return null;
        }
    }.f });
    var back: Plan = .{};
    try back.load(try it.parseData(out.items));
    try testing.expectEqual(@as(usize, 2), back.n);
    try testing.expectEqual(p.items[0].due, back.items[0].due);
    try testing.expectEqual(p.items[0].local, back.items[0].local);
    try testing.expect(back.items[0].alarm and back.items[0].snooze_min == 10 and back.items[0].repeat == .weekdays);
    try testing.expect(!back.items[1].enabled and back.items[1].dismiss);
    try testing.expectEqual(p.next_id, back.next_id);
    const cases = [_][2][]const u8{
        .{ "version: 1", "version: 2" },
        .{ "how: \"in\"", "how: later" },
        .{ "sender: clock, title: a", "sender: \"\", title: a" },
        .{ "repeat: weekdays", "repeat: hourly" },
        .{ "local: \"2026-12-10T07:00:00\"", "local: \"2026-12-10T25:00:00\"" },
        .{ "snooze: 10", "snooze: 99" },
    };
    for (cases) |c| {
        const bad = try std.mem.replaceOwned(u8, a, out.items, c[0], c[1]);
        try testing.expect(!std.mem.eql(u8, bad, out.items));
        try testing.expectError(error.Invalid, back.load(it.parseData(bad) catch continue));
        try testing.expectEqual(@as(usize, 0), back.n);
    }
}
