//! Locale-aware formatting commands for the shell and scripts: fmt-number,
//! fmt-int, fmt-money, fmt-date, fmt-time, `locales`, and the session-locale
//! controls (sessionlocale / locale-default). They are a thin client of the
//! shared locale service (localesvc): the values and locale tag go over the
//! service's request buffer and the formatted string comes back, so the
//! whole session formats against one CLDR parse and one shared locale — set
//! `sessionlocale de-DE` in one program and every program's `fmt-*` follows,
//! the way a font-scale push reaches every text client through fontsvc.
//!
//! No formatting or CLDR parsing lives here any more; it is all in localesvc
//! (over the pure `lib/locale` the host tests cover). This module only
//! marshals a request and hands back the string the service produced.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const Value = mshl.Value;

var chan: u64 = 0; // the localesvc channel (badged after register)
var buf: [*]u8 = undefined; // our request/response buffer, shared with localesvc
var buf_len: usize = 0;
var buf_ok = false;
var log_h: u64 = 0;

pub fn setup(locale_chan: u64, glog: u64) void {
    chan = locale_chan;
    log_h = glog;
    if (chan == 0) return;
    // Register for a badged channel so our buffer is our own (concurrent
    // clients on one localesvc otherwise trample a shared buffer — the same
    // reason fontsvc registers its clients).
    switch (usys.callTypedCap(shared.LocaleReq, shared.LocaleResp, chan, .register, 0)) {
        .ok => |ok| if (ok.rep == .registered and ok.cap != 0) {
            chan = ok.cap;
        },
        .err => {},
    }
    const sh = usys.shmCreate(1);
    if (sh.err != .ok) return;
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) return;
    buf = @ptrFromInt(m.data[0]);
    buf_len = m.data[1] * 4096;
    switch (usys.callTypedCap(shared.LocaleReq, shared.LocaleResp, chan, .attach_buf, sh.data[0])) {
        .ok => |ok| buf_ok = ok.rep == .ok,
        .err => {},
    }
}

pub fn on() bool {
    return chan != 0 and buf_ok;
}

/// The session's zone at an instant, for a program that shows recorded
/// times (the log's): seconds east of UTC, and what the zone called it
/// (`CST`), at most 15 bytes. Null without the locale service.
pub const ZoneAt = struct { offset: i64, abbrev: [16]u8 = undefined, abbrev_len: usize = 0 };

pub fn zoneAt(unix: i64) ?ZoneAt {
    if (!on() or unix < 0) return null;
    const rep = switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .{ .at = .{ .unix = @bitCast(unix) } }, 0)) {
        .ok => |rep| switch (rep) {
            .now => |n| n,
            else => return null,
        },
        .err => return null,
    };
    var z: ZoneAt = .{ .offset = @bitCast(rep.offset) };
    const text = buf[0..@intCast(@min(rep.flags >> 1, buf_len))];
    var parts = std.mem.splitScalar(u8, text, '\n');
    _ = parts.first();
    const ab = parts.next() orelse "";
    z.abbrev_len = @min(ab.len, z.abbrev.len);
    @memcpy(z.abbrev[0..z.abbrev_len], ab[0..z.abbrev_len]);
    return z;
}

/// An instant's time of day as the session's locale and zone write it
/// (`7:00 AM`), into `out`; null without the locale service.
pub fn timeAt(out: []u8, unix: i64) ?[]const u8 {
    if (unix <= 0) return null;
    return switch (fmtCall(4, @bitCast(unix), "", "", 0)) {
        .s => |t| blk: {
            const n = @min(t.len, out.len);
            @memcpy(out[0..n], t[0..n]);
            break :blk out[0..n];
        },
        .err => null,
    };
}

// -------------------------------------------------------------- arguments

fn numOf(v: Value) ?f64 {
    return switch (v) {
        .int => |x| @floatFromInt(x),
        .float => |x| x,
        else => null,
    };
}

fn strAt(args: []const Value, i: usize) ?[]const u8 {
    if (i < args.len and args[i] == .str) return args[i].str;
    return null;
}

fn strValue(it: *mshl.Interp, s: []const u8) mshl.Error!Value {
    return .{ .str = try it.arena.dupe(u8, s) };
}

/// Send one `fmt` to localesvc: stage the tag (and, for money, the currency
/// code) in the buffer, ask for `kind`, and return the formatted string in
/// the buffer, or a loc_err code. `tag` empty = the session default.
const FmtOut = union(enum) { s: []const u8, err: u64 };
fn fmtCall(kind: u64, arg: u64, tag: []const u8, currency: []const u8, width: u64) FmtOut {
    if (!on()) return .{ .err = 0 };
    if (tag.len + currency.len > buf_len) return .{ .err = 0 };
    @memcpy(buf[0..tag.len], tag);
    if (currency.len > 0) @memcpy(buf[tag.len .. tag.len + currency.len], currency);
    // `extra`: the currency length for money, the width for date/time.
    const extra: u64 = if (kind == 2) currency.len else width;
    const meta: u64 = (kind & 0xff) | (@as(u64, tag.len) << 8) | (extra << 32);
    return switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .{ .fmt = .{ .arg = arg, .meta = meta } }, 0)) {
        .ok => |rep| switch (rep) {
            .formatted => |f| .{ .s = buf[0..@intCast(@min(f.len, buf_len))] },
            .loc_err => |e| .{ .err = e.code },
            else => .{ .err = 0 },
        },
        .err => .{ .err = 0 },
    };
}

// -------------------------------------------------------------- dispatch

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, _: ?Value) mshl.Error!?Value {
    if (!on()) return null;

    if (std.mem.eql(u8, name, "fmt-number")) {
        const v = numOf(args[0]) orelse return it.fail("fmt-number: a number expected", .{});
        return switch (fmtCall(0, @bitCast(v), strAt(args, 1) orelse "", "", 0)) {
            .s => |s| try strValue(it, s),
            .err => it.fail("fmt-number: no locale data", .{}),
        };
    }
    if (std.mem.eql(u8, name, "fmt-int")) {
        if (args[0] != .int) return it.fail("fmt-int: an integer expected", .{});
        return switch (fmtCall(1, @bitCast(args[0].int), strAt(args, 1) orelse "", "", 0)) {
            .s => |s| try strValue(it, s),
            .err => it.fail("fmt-int: no locale data", .{}),
        };
    }
    if (std.mem.eql(u8, name, "fmt-money")) {
        const v = numOf(args[0]) orelse return it.fail("fmt-money: a number expected", .{});
        if (args[1] != .str) return it.fail("fmt-money: a currency code expected", .{});
        return switch (fmtCall(2, @bitCast(v), strAt(args, 2) orelse "", args[1].str, 0)) {
            .s => |s| try strValue(it, s),
            .err => it.fail("fmt-money: no locale data", .{}),
        };
    }
    if (std.mem.eql(u8, name, "fmt-date") or std.mem.eql(u8, name, "fmt-time")) {
        const is_time = name[4] == 't';
        const tag = strAt(args, 0) orelse "";
        const width: u64 = if (!is_time) (if (strAt(args, 1)) |w| (if (std.mem.eql(u8, w, "long")) 1 else 0) else 0) else 0;
        // An instant to format (Unix seconds), after the locale (and the
        // width, for a date); none is now.
        const at_i: usize = if (is_time) 1 else 2;
        const at: i64 = if (at_i < args.len and args[at_i] == .int) args[at_i].int else 0;
        if (at < 0) return it.fail("{s}: an instant is Unix seconds, from 1970", .{name});
        return switch (fmtCall(if (is_time) 4 else 3, @bitCast(at), tag, "", width)) {
            .s => |s| try it.mkResult(true, try strValue(it, s)),
            .err => |code| try it.mkResult(false, .{ .str = if (code == 10) "no_clock" else "no_locale" }),
        };
    }
    if (std.mem.eql(u8, name, "sessionlocale")) {
        const tag = strAt(args, 0) orelse "";
        if (tag.len > buf_len) return it.fail("sessionlocale: tag too long", .{});
        @memcpy(buf[0..tag.len], tag);
        return switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .{ .set_default = .{ .taglen = tag.len } }, 0)) {
            .ok => |rep| switch (rep) {
                .ok => try it.mkResult(true, try strValue(it, if (tag.len > 0) tag else "en-US")),
                else => try it.mkResult(false, try strValue(it, "no_locale")),
            },
            .err => it.fail("sessionlocale: the locale service did not answer", .{}),
        };
    }
    if (std.mem.eql(u8, name, "locale-default")) {
        return switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .get_default, 0)) {
            .ok => |rep| switch (rep) {
                .formatted => |f| try strValue(it, buf[0..@intCast(@min(f.len, buf_len))]),
                else => try strValue(it, "en-US"),
            },
            .err => try strValue(it, "en-US"),
        };
    }
    if (std.mem.eql(u8, name, "locales")) {
        const len: usize = switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .locales, 0)) {
            .ok => |rep| switch (rep) {
                .formatted => |f| @intCast(@min(f.len, buf_len)),
                else => return it.fail("locales: no locale data", .{}),
            },
            .err => return it.fail("locales: the locale service did not answer", .{}),
        };
        // "rel\ntag1\ntag2..." — the release on the first line, then the tags.
        var lines = std.mem.splitScalar(u8, buf[0..len], '\n');
        const rel = lines.first();
        var rows: std.ArrayList(Value) = .empty;
        while (lines.next()) |tag| {
            if (tag.len == 0) continue;
            try rows.append(it.arena, try strValue(it, tag));
        }
        const keys = try it.arena.alloc([]const u8, 2);
        keys[0] = "cldr";
        keys[1] = "locales";
        const vals = try it.arena.alloc(Value, 2);
        vals[0] = try strValue(it, rel);
        vals[1] = .{ .list = try rows.toOwnedSlice(it.arena) };
        return .{ .record = .{ .keys = keys, .vals = vals } };
    }
    if (std.mem.eql(u8, name, "timezones")) {
        // Asked for in pieces: the names are more than one buffer holds.
        var rows: std.ArrayList(Value) = .empty;
        var release: []const u8 = "";
        while (true) {
            const from = rows.items.len;
            const len: usize = switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .{ .zones = .{ .from = from } }, 0)) {
                .ok => |rep| switch (rep) {
                    .formatted => |f| @intCast(@min(f.len, buf_len)),
                    else => return it.fail("timezones: no time zone data", .{}),
                },
                .err => return it.fail("timezones: the locale service did not answer", .{}),
            };
            var lines = std.mem.tokenizeScalar(u8, buf[0..len], '\n');
            if (from == 0) release = try it.arena.dupe(u8, lines.next() orelse "");
            const before = rows.items.len;
            while (lines.next()) |zone| try rows.append(it.arena, try strValue(it, zone));
            if (rows.items.len == before) break;
        }
        // With a phrase, only the zones whose names hold it, in either
        // case: there are three hundred, and a list of them is searched.
        var kept: std.ArrayList(Value) = .empty;
        const phrase = strAt(args, 0) orelse "";
        for (rows.items) |r| {
            if (phrase.len == 0 or std.ascii.indexOfIgnoreCase(r.str, phrase) != null) try kept.append(it.arena, r);
        }
        return try mshl.toValue(it.arena, .{ .tzdata = release, .zones = kept.items });
    }
    if (std.mem.eql(u8, name, "sessionzone")) {
        const zone = strAt(args, 0) orelse "";
        if (zone.len > buf_len) return it.fail("sessionzone: name too long", .{});
        @memcpy(buf[0..zone.len], zone);
        return switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .{ .set_zone = .{ .len = zone.len } }, 0)) {
            .ok => |rep| switch (rep) {
                .ok => try it.mkResult(true, try strValue(it, if (zone.len > 0) zone else "UTC")),
                else => try it.mkResult(false, try strValue(it, "no_zone")),
            },
            .err => it.fail("sessionzone: the locale service did not answer", .{}),
        };
    }
    // `month-of [YEAR MONTH]`: a month laid out as a calendar shows it,
    // in the session's zone and locale. With no arguments, this month.
    if (std.mem.eql(u8, name, "month-of")) {
        const now = switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .now, 0)) {
            .ok => |rep| switch (rep) {
                .now => |n| n,
                else => return try it.mkResult(false, try strValue(it, "no_clock")),
            },
            .err => return it.fail("month-of: the locale service did not answer", .{}),
        };
        const today = shared.civil.fromUnix(@as(i64, @bitCast(now.unix)) + @as(i64, @bitCast(now.offset)));
        const year: i64 = if (args.len > 0 and args[0] == .int) args[0].int else today.year;
        const month: i64 = if (args.len > 1 and args[1] == .int) args[1].int else today.month;
        if (month < 1 or month > 12 or year < 1 or year > 9999) return it.fail("month-of: a year from 1 to 9999 and a month from 1 to 12", .{});
        const len: usize = switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .names, 0)) {
            .ok => |rep| switch (rep) {
                .formatted => |f| @intCast(@min(f.len, buf_len)),
                else => return try it.mkResult(false, try strValue(it, "no_locale")),
            },
            .err => return it.fail("month-of: the locale service did not answer", .{}),
        };
        var lines = std.mem.splitScalar(u8, try it.arena.dupe(u8, buf[0..len]), '\n');
        var months: [12][]const u8 = undefined;
        var days: [7][]const u8 = undefined;
        for (&months) |*m| m.* = lines.next() orelse "";
        for (&days) |*d| d.* = lines.next() orelse "";
        const sunday_first = std.mem.eql(u8, lines.next() orelse "1", "0");
        // The first of the month, and the first of the next: the
        // weekday of the one, and how many days lie between them.
        const first = shared.civil.fromUnix(shared.civil.toUnix(year, @intCast(month), 1, 12, 0, 0));
        const next = shared.civil.toUnix(if (month == 12) year + 1 else year, @intCast(if (month == 12) 1 else month + 1), 1, 12, 0, 0);
        const ndays: i64 = @divFloor(next - shared.civil.toUnix(year, @intCast(month), 1, 12, 0, 0), 86400);
        // Columns the first day is in from the week's start (weekday
        // is 1 for Monday to 7 for Sunday).
        const lead: i64 = if (sunday_first) @mod(@as(i64, first.weekday), 7) else @as(i64, first.weekday) - 1;
        var head: std.ArrayList(Value) = .empty;
        for (0..7) |i| try head.append(it.arena, try strValue(it, days[(i + @as(usize, if (sunday_first) 0 else 1)) % 7]));
        // Cells, a week to a row: 0 where the month has no day.
        var cells: std.ArrayList(Value) = .empty;
        var at: i64 = -lead;
        while (at < ndays or @mod(at + lead, 7) != 0) : (at += 1) try cells.append(it.arena, .{ .int = if (at >= 0 and at < ndays) at + 1 else 0 });
        return try it.mkResult(true, try mshl.toValue(it.arena, .{
            .year = year,
            .month = month,
            .name = try it.arena.dupe(u8, months[@intCast(month - 1)]),
            .days = ndays,
            .weekdays = head.items,
            .cells = cells.items,
            .today = if (today.year == year and today.month == month) @as(i64, today.day) else @as(i64, 0),
        }));
    }
    if (std.mem.eql(u8, name, "time-now")) {
        const rep = switch (usys.callTyped(shared.LocaleReq, shared.LocaleResp, chan, .now, 0)) {
            .ok => |rep| switch (rep) {
                .now => |n| n,
                else => return try it.mkResult(false, try strValue(it, "no_clock")),
            },
            .err => return it.fail("time-now: the locale service did not answer", .{}),
        };
        const unix: i64 = @bitCast(rep.unix);
        const offset: i64 = @bitCast(rep.offset);
        const text = buf[0..@intCast(@min(rep.flags >> 1, buf_len))];
        var parts = std.mem.splitScalar(u8, text, '\n');
        const zone = parts.first();
        const abbrev = parts.next() orelse "";
        const c = shared.civil.fromUnix(unix + offset);
        return try it.mkResult(true, try mshl.toValue(it.arena, .{
            .unix = unix,
            .zone = try it.arena.dupe(u8, zone),
            .abbrev = try it.arena.dupe(u8, abbrev),
            .offset = offset,
            .summer = rep.flags & 1 != 0,
            .year = c.year,
            .month = @as(i64, c.month),
            .day = @as(i64, c.day),
            .hour = @as(i64, c.hour),
            .minute = @as(i64, c.minute),
            .second = @as(i64, c.second),
            .weekday = @as(i64, c.weekday),
        }));
    }
    return null;
}

// ------------------------------------------------------------- signatures

const num_or_int: mshl.Shape = .{ .one_of = &.{ .int, .float } };
const loc_param: mshl.Param = .{ .name = "locale", .shape = .string, .optional = true };
const dt_result = mshl.resultShape(.string, .string);
const now_result = mshl.resultShape(.record, .string);

pub fn signature(name: []const u8) ?mshl.Signature {
    if (std.mem.eql(u8, name, "fmt-number"))
        return .{ .params = &.{ .{ .name = "value", .shape = num_or_int }, loc_param }, .ret = .string };
    if (std.mem.eql(u8, name, "fmt-int"))
        return .{ .params = &.{ .{ .name = "value", .shape = .int }, loc_param }, .ret = .string };
    if (std.mem.eql(u8, name, "fmt-money"))
        return .{ .params = &.{ .{ .name = "value", .shape = num_or_int }, .{ .name = "currency", .shape = .string }, loc_param }, .ret = .string };
    if (std.mem.eql(u8, name, "fmt-date"))
        return .{ .params = &.{ loc_param, .{ .name = "width", .shape = .string, .optional = true }, .{ .name = "at", .shape = .int, .optional = true } }, .ret = dt_result };
    if (std.mem.eql(u8, name, "fmt-time"))
        return .{ .params = &.{ loc_param, .{ .name = "at", .shape = .int, .optional = true } }, .ret = dt_result };
    if (std.mem.eql(u8, name, "locales"))
        return .{ .ret = .record };
    if (std.mem.eql(u8, name, "sessionlocale"))
        return .{ .params = &.{.{ .name = "tag", .shape = .string, .optional = true }}, .ret = dt_result };
    if (std.mem.eql(u8, name, "locale-default"))
        return .{ .ret = .string };
    if (std.mem.eql(u8, name, "timezones"))
        return .{ .params = &.{.{ .name = "phrase", .shape = .string, .optional = true }}, .ret = .record };
    if (std.mem.eql(u8, name, "sessionzone"))
        return .{ .params = &.{.{ .name = "zone", .shape = .string, .optional = true }}, .ret = dt_result };
    if (std.mem.eql(u8, name, "time-now"))
        return .{ .ret = now_result };
    if (std.mem.eql(u8, name, "month-of"))
        return .{ .params = &.{ .{ .name = "year", .shape = .int, .optional = true }, .{ .name = "month", .shape = .int, .optional = true } }, .ret = now_result };
    return null;
}

pub const command_names = [_][]const u8{ "fmt-number", "fmt-int", "fmt-money", "fmt-date", "fmt-time", "locales", "sessionlocale", "locale-default", "timezones", "sessionzone", "time-now", "month-of" };
