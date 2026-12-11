//! Time zones: what the clocks of a place say at an instant.
//!
//! The data is the IANA time zone database, as every system has it:
//! for each zone (`America/Chicago`), the instants at which its clocks
//! changed and what they changed to, and a rule for the years after the
//! last of those (`CST6CDT,M3.2.0,M11.1.0`). `tools/tzgen.zig` distils
//! the compiled database of the machine the system is built on into one
//! file, `assets/locale/tz.db`, which is read here.
//!
//! Nothing here keeps a zone's offset as a number to be added: a zone's
//! offset is a fact about a zone and an instant, and "UTC-6" is wrong
//! for Chicago half the year. `Zone.at` answers for one instant: the
//! last change at or before it, or the rule when the instant is past
//! every change the file holds.
//!
//! Pure and host-tested (against what Python's `zoneinfo` says of the
//! same database, for every zone, at instants across a century).
//!
//! The file, little-endian:
//!   "MOSSTZ1\n"  u16 version length, the version ("2026f")
//!   u32 zone count, then for each zone in order of name:
//!     u16 name length, the name, u32 where its data begins in the file
//!   a zone's data:
//!     u8 kinds of local time, each: i32 seconds east of UTC, u8 summer
//!        time or not, u8 abbreviation length, the abbreviation
//!     u8 the kind in force before the first change
//!     u32 changes, each: i64 the instant (Unix seconds), u8 the kind
//!     u16 rule length, the rule (a POSIX TZ string; empty for none)
const std = @import("std");
const civil = @import("civil.zig");

pub const magic = "MOSSTZ1\n";

/// What a zone's clocks say at an instant.
pub const Info = struct {
    /// Seconds east of UTC: local time is UTC plus this.
    offset: i32,
    /// Summer ("daylight saving") time is in force.
    dst: bool,
    /// What the zone calls it then (`CDT`, `+0330`). Borrowed from the
    /// database or from the rule it was read out of.
    abbrev: []const u8,
};

pub const utc: Info = .{ .offset = 0, .dst = false, .abbrev = "UTC" };

pub const Error = error{BadDb};

pub const Db = struct {
    bytes: []const u8 = "",
    version: []const u8 = "",
    count: usize = 0,
    /// Where the list of zones begins.
    index: usize = 0,

    pub fn parse(bytes: []const u8) Error!Db {
        if (bytes.len < magic.len + 6 or !std.mem.eql(u8, bytes[0..magic.len], magic)) return Error.BadDb;
        var at: usize = magic.len;
        const vlen = std.mem.readInt(u16, bytes[at..][0..2], .little);
        at += 2;
        if (at + vlen + 4 > bytes.len) return Error.BadDb;
        const version = bytes[at .. at + vlen];
        at += vlen;
        const count = std.mem.readInt(u32, bytes[at..][0..4], .little);
        at += 4;
        var db: Db = .{ .bytes = bytes, .version = version, .count = count, .index = at };
        // Walked once, so nothing after this reads past the end.
        var it = db.zones();
        var seen: usize = 0;
        while (it.next()) |z| : (seen += 1) {
            _ = z.checked() catch return Error.BadDb;
        }
        if (seen != count) return Error.BadDb;
        return db;
    }

    pub const Iterator = struct {
        db: *const Db,
        at: usize,
        left: usize,

        pub fn next(it: *Iterator) ?Zone {
            if (it.left == 0) return null;
            const b = it.db.bytes;
            if (it.at + 2 > b.len) return null;
            const nlen = std.mem.readInt(u16, b[it.at..][0..2], .little);
            if (it.at + 2 + nlen + 4 > b.len) return null;
            const name = b[it.at + 2 .. it.at + 2 + nlen];
            const off = std.mem.readInt(u32, b[it.at + 2 + nlen ..][0..4], .little);
            it.at += 2 + nlen + 4;
            it.left -= 1;
            if (off > b.len) return null;
            return .{ .name = name, .data = b[off..] };
        }
    };

    pub fn zones(db: *const Db) Iterator {
        return .{ .db = db, .at = db.index, .left = db.count };
    }

    /// The zone of that name, exactly as the database spells it.
    pub fn find(db: *const Db, name: []const u8) ?Zone {
        var it = db.zones();
        while (it.next()) |z| {
            if (std.mem.eql(u8, z.name, name)) return z;
        }
        return null;
    }
};

pub const Zone = struct {
    name: []const u8,
    data: []const u8,

    const Parts = struct { kinds: []const u8, nkinds: usize, first: u8, changes: []const u8, nchanges: usize, rule: []const u8 };

    /// The zone's data laid out, every length checked against the file.
    fn checked(z: Zone) Error!Parts {
        const d = z.data;
        if (d.len < 1) return Error.BadDb;
        const nkinds = d[0];
        var pos: usize = 1;
        const kinds_at = pos;
        for (0..nkinds) |_| {
            if (pos + 6 > d.len) return Error.BadDb;
            const alen = d[pos + 5];
            pos += 6 + alen;
            if (pos > d.len) return Error.BadDb;
        }
        const kinds = d[kinds_at..pos];
        if (pos + 5 > d.len) return Error.BadDb;
        const first = d[pos];
        const nchanges = std.mem.readInt(u32, d[pos + 1 ..][0..4], .little);
        pos += 5;
        if (nkinds == 0 or first >= nkinds) return Error.BadDb;
        const span = @as(usize, nchanges) * 9;
        if (pos + span + 2 > d.len) return Error.BadDb;
        const changes = d[pos .. pos + span];
        for (0..nchanges) |i| if (changes[i * 9 + 8] >= nkinds) return Error.BadDb;
        pos += span;
        const rlen = std.mem.readInt(u16, d[pos..][0..2], .little);
        pos += 2;
        if (pos + rlen > d.len) return Error.BadDb;
        return .{ .kinds = kinds, .nkinds = nkinds, .first = first, .changes = changes, .nchanges = nchanges, .rule = d[pos .. pos + rlen] };
    }

    fn kind(p: Parts, want: u8) Info {
        var pos: usize = 0;
        var i: u8 = 0;
        while (true) : (i += 1) {
            const alen = p.kinds[pos + 5];
            if (i == want) return .{
                .offset = std.mem.readInt(i32, p.kinds[pos..][0..4], .little),
                .dst = p.kinds[pos + 4] != 0,
                .abbrev = p.kinds[pos + 6 .. pos + 6 + alen],
            };
            pos += 6 + alen;
        }
    }

    /// What this zone's clocks say at `unix` (seconds since 1970, UTC).
    pub fn at(z: Zone, unix: i64) Info {
        const p = z.checked() catch return utc;
        // The last change at or before the instant.
        var lo: usize = 0;
        var hi: usize = p.nchanges;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const when = std.mem.readInt(i64, p.changes[mid * 9 ..][0..8], .little);
            if (when <= unix) lo = mid + 1 else hi = mid;
        }
        if (lo == p.nchanges and p.rule.len > 0) {
            // Past every change the file holds: the rule says.
            if (posixAt(p.rule, unix)) |info| return info;
        }
        if (lo == 0) return kind(p, p.first);
        return kind(p, p.changes[(lo - 1) * 9 + 8]);
    }

    /// The zone with its data cut to its own bytes (`data` as found
    /// runs on to the file's end): what can be copied out of the file
    /// and read again alone, as the serial console's driver does. Null
    /// for data that does not read.
    pub fn own(z: Zone) ?Zone {
        const p = z.checked() catch return null;
        const end = (@intFromPtr(p.rule.ptr) - @intFromPtr(z.data.ptr)) + p.rule.len;
        return .{ .name = z.name, .data = z.data[0..end] };
    }

    /// The rule for the years after the last recorded change.
    pub fn rule(z: Zone) []const u8 {
        const p = z.checked() catch return "";
        return p.rule;
    }
};

// ------------------------------------------------------------ the rule
//
// A POSIX TZ string: `std offset [dst [offset] [,start[/time],end[/time]]]`.
// The offset is hours WEST of UTC, the sign the other way from everyone
// else's; `<+0330>-3:30` is a zone with no name but its offset. A date
// is `Mm.w.d` (month, which week, which weekday; week 5 is the last),
// `Jn` (the nth day, never counting 29 February) or `n` (the nth day
// from 0, counting it).

const Scan = struct {
    s: []const u8,
    i: usize = 0,

    fn peek(p: *Scan) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }

    fn name(p: *Scan) ?[]const u8 {
        if (p.peek() == '<') {
            const start = p.i + 1;
            const end = std.mem.indexOfScalarPos(u8, p.s, start, '>') orelse return null;
            p.i = end + 1;
            return p.s[start..end];
        }
        const start = p.i;
        while (std.ascii.isAlphabetic(p.peek())) p.i += 1;
        return if (p.i - start >= 3) p.s[start..p.i] else null;
    }

    fn number(p: *Scan) ?i64 {
        const start = p.i;
        var v: i64 = 0;
        while (std.ascii.isDigit(p.peek())) : (p.i += 1) v = v * 10 + (p.peek() - '0');
        return if (p.i > start) v else null;
    }

    /// `[+-]h[:m[:s]]` as seconds, signed as written.
    fn hms(p: *Scan) ?i64 {
        var sign: i64 = 1;
        if (p.peek() == '-') {
            sign = -1;
            p.i += 1;
        } else if (p.peek() == '+') p.i += 1;
        var total = (p.number() orelse return null) * 3600;
        if (p.peek() == ':') {
            p.i += 1;
            total += (p.number() orelse return null) * 60;
            if (p.peek() == ':') {
                p.i += 1;
                total += p.number() orelse return null;
            }
        }
        return sign * total;
    }
};

const Day = union(enum) { month: struct { m: u8, w: u8, d: u8 }, julian: u16, zero: u16 };
const Turn = struct { day: Day, time: i64 = 7200 };

fn turn(p: *Scan) ?Turn {
    var t: Turn = undefined;
    if (p.peek() == 'M') {
        p.i += 1;
        const m = p.number() orelse return null;
        if (p.peek() != '.') return null;
        p.i += 1;
        const w = p.number() orelse return null;
        if (p.peek() != '.') return null;
        p.i += 1;
        const d = p.number() orelse return null;
        if (m < 1 or m > 12 or w < 1 or w > 5 or d > 6) return null;
        t = .{ .day = .{ .month = .{ .m = @intCast(m), .w = @intCast(w), .d = @intCast(d) } } };
    } else if (p.peek() == 'J') {
        p.i += 1;
        const n = p.number() orelse return null;
        if (n < 1 or n > 365) return null;
        t = .{ .day = .{ .julian = @intCast(n) } };
    } else {
        const n = p.number() orelse return null;
        if (n > 365) return null;
        t = .{ .day = .{ .zero = @intCast(n) } };
    }
    if (p.peek() == '/') {
        p.i += 1;
        t.time = p.hms() orelse return null;
    }
    return t;
}

fn leap(year: i64) bool {
    return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
}

/// The Unix second, were the clocks on UTC, at which `t` falls in `year`.
fn turnIn(year: i64, t: Turn) i64 {
    const jan1 = @divExact(civil.toUnix(year, 1, 1, 0, 0, 0), 86400);
    const day: i64 = switch (t.day) {
        .zero => |n| jan1 + n,
        // Day 60 is 1 March in every year: 29 February has no number.
        .julian => |n| jan1 + (n - 1) + @as(i64, @intFromBool(leap(year) and n >= 60)),
        .month => |md| blk: {
            const first = @divExact(civil.toUnix(year, md.m, 1, 0, 0, 0), 86400);
            // 1970-01-01 was a Thursday; 0 is Sunday here.
            const wd = @mod(first + 4, 7);
            var d = first + @mod(@as(i64, md.d) - wd, 7) + (@as(i64, md.w) - 1) * 7;
            const next = if (md.m == 12) @divExact(civil.toUnix(year + 1, 1, 1, 0, 0, 0), 86400) else @divExact(civil.toUnix(year, md.m + 1, 1, 0, 0, 0), 86400);
            while (d >= next) d -= 7; // "week 5" is the last there is
            break :blk d;
        },
    };
    return day * 86400 + t.time;
}

/// What a POSIX TZ string says the clocks read at `unix`; null for a
/// string that is not one.
pub fn posixAt(text: []const u8, unix: i64) ?Info {
    var p = Scan{ .s = text };
    const std_name = p.name() orelse return null;
    const std_west = p.hms() orelse return null;
    const standard: Info = .{ .offset = @intCast(-std_west), .dst = false, .abbrev = std_name };
    if (p.i == text.len) return standard;
    const dst_name = p.name() orelse return null;
    var dst_west = std_west - 3600;
    if (p.peek() != ',' and p.i < text.len) dst_west = p.hms() orelse return null;
    const summer: Info = .{ .offset = @intCast(-dst_west), .dst = true, .abbrev = dst_name };
    // Summer time with no dates is the United States' of the day it was
    // written, which no file in the database relies on: standard time.
    if (p.peek() != ',') return standard;
    p.i += 1;
    const start = turn(&p) orelse return null;
    if (p.peek() != ',') return null;
    p.i += 1;
    const end = turn(&p) orelse return null;
    // The year the instant falls in on the zone's own standard clock.
    // The turns are written in local time: summer begins by the
    // standard clock and ends by the summer one.
    const year = civil.fromUnix(unix - std_west).year;
    const begins = turnIn(year, start) + std_west;
    const ends = turnIn(year, end) + dst_west;
    const in_summer = if (begins < ends) unix >= begins and unix < ends else unix >= begins or unix < ends;
    return if (in_summer) summer else standard;
}

// ---------------------------------------------------------------- tests

test "tz: a rule in the north, in the south, and with no summer" {
    // Chicago: summer from the second Sunday of March to the first of
    // November, 2 a.m. local.
    const chicago = "CST6CDT,M3.2.0,M11.1.0";
    try std.testing.expectEqual(@as(i32, -6 * 3600), posixAt(chicago, civil.toUnix(2030, 1, 15, 12, 0, 0)).?.offset);
    try std.testing.expectEqual(@as(i32, -5 * 3600), posixAt(chicago, civil.toUnix(2030, 7, 15, 12, 0, 0)).?.offset);
    // The second Sunday of March 2030 is the 10th: 07:59:59 UTC is
    // still standard time, 08:00:00 is summer.
    try std.testing.expect(!posixAt(chicago, civil.toUnix(2030, 3, 10, 7, 59, 59)).?.dst);
    try std.testing.expect(posixAt(chicago, civil.toUnix(2030, 3, 10, 8, 0, 0)).?.dst);
    try std.testing.expectEqualStrings("CDT", posixAt(chicago, civil.toUnix(2030, 3, 10, 8, 0, 0)).?.abbrev);
    // It ends on 3 November 2030 at 2 a.m. summer time, 07:00 UTC.
    try std.testing.expect(posixAt(chicago, civil.toUnix(2030, 11, 3, 6, 59, 59)).?.dst);
    try std.testing.expect(!posixAt(chicago, civil.toUnix(2030, 11, 3, 7, 0, 0)).?.dst);
    // Sydney: summer across the new year.
    const sydney = "AEST-10AEDT,M10.1.0,M4.1.0/3";
    try std.testing.expectEqual(@as(i32, 11 * 3600), posixAt(sydney, civil.toUnix(2030, 1, 15, 0, 0, 0)).?.offset);
    try std.testing.expectEqual(@as(i32, 10 * 3600), posixAt(sydney, civil.toUnix(2030, 7, 15, 0, 0, 0)).?.offset);
    // A zone named by its offset, and one that never changes.
    try std.testing.expectEqual(@as(i32, 3 * 3600 + 1800), posixAt("<+0330>-3:30", 0).?.offset);
    try std.testing.expectEqualStrings("+0330", posixAt("<+0330>-3:30", 0).?.abbrev);
    try std.testing.expectEqual(@as(i32, 9 * 3600), posixAt("JST-9", 1_900_000_000).?.offset);
    // Not a rule.
    try std.testing.expect(posixAt("", 0) == null);
    try std.testing.expect(posixAt("X", 0) == null);
    try std.testing.expect(posixAt("CST6CDT,M13.1.0,M11.1.0", 0) == null);
}

test "tz: the database answers as the IANA database does, for every zone" {
    // The fixture is what Python's zoneinfo says of the same release:
    // lines of `zone unix offset dst abbrev`, for every zone at instants
    // from 1975 to 2075 that fall either side of its changes.
    const db = try Db.parse(@embedFile("testdata/tz.db"));
    const fixture = @embedFile("testdata/tz-fixture.txt");
    var lines = std.mem.tokenizeScalar(u8, fixture, '\n');
    var checked: usize = 0;
    var zone_name: []const u8 = "";
    var zone: Zone = undefined;
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const name = f.next().?;
        const unix = try std.fmt.parseInt(i64, f.next().?, 10);
        const offset = try std.fmt.parseInt(i32, f.next().?, 10);
        const dst = f.next().?[0] == '1';
        const abbrev = f.next().?;
        if (!std.mem.eql(u8, name, zone_name)) {
            // Cut to its own bytes (`own`), as the serial console's
            // driver is sent it: the fixture proves the cut loses nothing.
            zone = (db.find(name) orelse {
                std.debug.print("tz: the database has no {s}\n", .{name});
                return error.TestUnexpectedResult;
            }).own().?;
            zone_name = name;
        }
        const got = zone.at(unix);
        if (got.offset != offset or got.dst != dst or !std.mem.eql(u8, got.abbrev, abbrev)) {
            std.debug.print("tz: {s} at {d}: {d} {} {s}, and the database says {d} {} {s}\n", .{ name, unix, got.offset, got.dst, got.abbrev, offset, dst, abbrev });
            return error.TestUnexpectedResult;
        }
        checked += 1;
    }
    try std.testing.expect(checked > 10_000);
    try std.testing.expect(db.count > 300);
    try std.testing.expect(db.find("Nowhere/Atall") == null);
}

test "tz: every zone's own data fits the page the console is sent" {
    // user/uart.zig keeps a zone in 8 KB; the shell sends it in a page.
    const db = try Db.parse(@embedFile("testdata/tz.db"));
    var it = db.zones();
    var n: usize = 0;
    while (it.next()) |z| : (n += 1) {
        const o = z.own() orelse return error.TestUnexpectedResult;
        try std.testing.expect(o.data.len <= 8192 - 64);
        try std.testing.expectEqual(z.at(1797000138).offset, o.at(1797000138).offset);
    }
    try std.testing.expect(n > 300);
}

test "tz: a file that is cut short or is something else is refused, not read" {
    const whole = @embedFile("testdata/tz.db");
    try std.testing.expectError(Error.BadDb, Db.parse(""));
    try std.testing.expectError(Error.BadDb, Db.parse("not a zone database at all"));
    var cut: usize = magic.len;
    while (cut < whole.len) : (cut += 997) {
        try std.testing.expectError(Error.BadDb, Db.parse(whole[0..cut]));
    }
}
