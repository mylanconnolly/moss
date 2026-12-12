//! The kept log's rules, shared by the keeper (user/logkeep.zig), which
//! writes the machine's log to the system volume, and by the commands
//! that read it back (`log-boots`, `log-rows`, `log-text`, `log-limits`).
//! Pure, so the host tests them: the names of the files, the format of
//! a kept line, how a boot's log is split and bounded, and which boots
//! the limits let go.
//!
//! The folder (`state/log`):
//!
//!   boot-000042-00.log   the start of boot 42, kept whatever follows
//!   boot-000042-03.log   later segments: the newest two are kept
//!   boot-000042-04.log
//!   boot-000042.start    the boot's start, Unix ms, once the clock is known
//!   limits.msh           the limits (written by the keeper alone)
//!
//! The numbers sort: a name's order is the boots' order, and a boot's
//! segments' order. A boot's number is one past the highest the folder
//! holds, so it does not depend on the wall clock, which may not be
//! known when the keeper starts. A gap in the segment numbers is where
//! lines were dropped to stay within `max_boot`; the reader says so.
//!
//! A segment is plain text, one record a line (format version 1):
//!
//!   # moss-log 1 boot=42 seg=0 first=1 build=dev board=virt started=2026-12-10T18:04:05Z
//!   17 +2.318 2026-12-10T18:04:07.431Z [fontsvc] fontsvc: up (ui 16px)
//!   18 +2.320 - [info ] gic: ready
//!
//! A line starting `#` is the segment's header: what makes a file that
//! has left the machine say what it is. Every other line is a record:
//! its sequence number in the boot (from 1, one more each line, never
//! reused: with the boot's number it is a cursor that a reader, or a
//! shipper some day, can resume from), the time since the boot began
//! (always), the wall-clock time (`-` while the machine did not know
//! it), and the line as the kernel's ring holds it without its stamp:
//! `[source] message`, where the kernel's own lines carry their level
//! as the source (`info`, `warn`, `error`, `debug`).

const std = @import("std");

/// 2 since the kept ring: a record's number carries the line's place in
/// the kernel's log (`seq@pos`), and a header names the boot's `nonce`.
/// A reader takes 1 as well.
pub const format_version = 2;

// ------------------------------------------------------------ limits
/// The four limits, in the units of the settings file. Whichever is
/// reached first lets boots go, oldest first; this boot is never let
/// go, only kept within `max_boot`.
pub const Limits = struct {
    /// Boots kept, this one included.
    keep_boots: u32 = 8,
    /// Days a boot is kept after it began; 0 = no age limit. A boot
    /// whose start is not known (the clock was not set while it ran)
    /// is never let go by age, only by count or size.
    keep_days: u32 = 30,
    /// Bytes the folder may hold: the ceiling.
    max_total: u64 = 16 << 20,
    /// Bytes one boot may hold.
    max_boot: u64 = 2 << 20,
};

pub const defaults: Limits = .{};
/// What the keeper takes at most and at least, whatever the file says.
pub const most: Limits = .{ .keep_boots = 100, .keep_days = 3650, .max_total = 1 << 30, .max_boot = 64 << 20 };
pub const least: Limits = .{ .keep_boots = 1, .keep_days = 0, .max_total = 256 << 10, .max_boot = 64 << 10 };

/// The limits within bounds, and whether any had to be moved. A boot
/// may not be larger than the folder.
pub fn clamp(l: Limits) struct { limits: Limits, clamped: bool } {
    var o = l;
    o.keep_boots = std.math.clamp(l.keep_boots, least.keep_boots, most.keep_boots);
    o.keep_days = std.math.clamp(l.keep_days, least.keep_days, most.keep_days);
    o.max_total = std.math.clamp(l.max_total, least.max_total, most.max_total);
    o.max_boot = std.math.clamp(l.max_boot, least.max_boot, @min(most.max_boot, o.max_total));
    return .{ .limits = o, .clamped = !std.meta.eql(o, l) };
}

/// A boot as the limits see it.
pub const Kept = struct {
    n: u32,
    size: u64,
    /// Seconds since 1970 when it began; null when not known.
    start_s: ?i64 = null,
    current: bool = false,
};

/// Why a boot goes.
pub const Why = enum { keep, count, age, size };

/// Which boots the limits let go: `out[i]` for `boots[i]`, oldest
/// first. `now_s` is null when the clock is not known (no boot goes by
/// age then). The current boot is never let go.
pub fn forget(boots: []const Kept, l: Limits, now_s: ?i64, out: []Why) void {
    for (out[0..boots.len]) |*w| w.* = .keep;
    // Age.
    if (l.keep_days > 0) if (now_s) |now| {
        for (boots, 0..) |b, i| {
            if (b.current) continue;
            const s = b.start_s orelse continue;
            if (now - s > @as(i64, l.keep_days) * 86400) out[i] = .age;
        }
    };
    // Count: the newest `keep_boots` stay, the current among them.
    var kept: usize = 0;
    for (out[0..boots.len]) |w| if (w == .keep) {
        kept += 1;
    };
    for (boots, 0..) |b, i| {
        if (kept <= l.keep_boots) break;
        if (b.current or out[i] != .keep) continue;
        out[i] = .count;
        kept -= 1;
    }
    // Size: the oldest go until what stays fits.
    var total: u64 = 0;
    for (boots, 0..) |b, i| if (out[i] == .keep) {
        total += b.size;
    };
    for (boots, 0..) |b, i| {
        if (total <= l.max_total) break;
        if (b.current or out[i] != .keep) continue;
        out[i] = .size;
        total -= b.size;
    }
}

// ------------------------------------------------------------ segments
/// A boot's log: its first half in segment 0, kept to the end of the
/// boot; then segments of a quarter each, the newest two kept.
pub const tail_segments: u32 = 2;

pub fn segLimit(seg: u32, max_boot: u64) u64 {
    return if (seg == 0) max_boot / 2 else max_boot / 4;
}

/// `boot-000042-00.log`.
pub fn segName(out: []u8, boot: u32, seg: u32) []const u8 {
    return std.fmt.bufPrint(out, "boot-{d:0>6}-{d:0>2}.log", .{ boot, seg % 100 }) catch out[0..0];
}

/// `boot-000042.start`.
pub fn startName(out: []u8, boot: u32) []const u8 {
    return std.fmt.bufPrint(out, "boot-{d:0>6}.start", .{boot}) catch out[0..0];
}

pub const limits_name = "limits.msh";
pub const limits_tmp = "limits.msh.tmp";

/// What a file in the folder is: a segment of a boot, or its start.
pub const Name = struct { boot: u32, seg: ?u32 };

/// The file's place, or null for a name that is not a boot's.
pub fn parseName(name: []const u8) ?Name {
    if (!std.mem.startsWith(u8, name, "boot-") or name.len < 5 + 6) return null;
    const boot = std.fmt.parseInt(u32, name[5..11], 10) catch return null;
    const rest = name[11..];
    if (std.mem.eql(u8, rest, ".start")) return .{ .boot = boot, .seg = null };
    if (rest.len != 7 or rest[0] != '-' or !std.mem.endsWith(u8, rest, ".log")) return null;
    const seg = std.fmt.parseInt(u32, rest[1..3], 10) catch return null;
    return .{ .boot = boot, .seg = seg };
}

/// Where the next `n` bytes go, given the segment being written, its
/// size and how many later segments exist: on in it, or a new segment
/// and, once `tail_segments` later ones exist, the oldest of them to
/// delete. A batch is never split: a segment ends a little short of its
/// limit rather than in the middle of a line. Later segments are
/// numbered 1 to 99 and round again (two digits in the name); only the
/// newest two exist, and each one's header names the one before it
/// (`after=`), which is how a reader orders them and sees a gap.
pub const Place = struct { seg: u32, fresh: bool, drop: ?u32 = null };

pub fn place(seg: u32, size: u64, n: u64, max_boot: u64, tails: u32) Place {
    if (size == 0 or size + n <= segLimit(seg, max_boot)) return .{ .seg = seg, .fresh = false };
    const next = nextSeg(seg);
    const drop: ?u32 = if (tails >= tail_segments) back(next, tail_segments) else null;
    return .{ .seg = next, .fresh = true, .drop = drop };
}

pub fn nextSeg(seg: u32) u32 {
    return if (seg >= 99) 1 else seg + 1;
}

/// The later segment `k` before `n`, round 1..99.
fn back(n: u32, k: u32) u32 {
    return ((n - 1 + 99 - k) % 99) + 1;
}

// ------------------------------------------------------------ lines
/// A record's parts. `time` is what a table shows: the wall clock's
/// time of day when it was known, else the time since boot.
pub const Parts = struct {
    seq: ?u64 = null,
    /// The line's place in the kernel's log of its boot (format 2).
    pos: ?u64 = null,
    up: []const u8 = "",
    wall: []const u8 = "",
    time: []const u8,
    source: []const u8,
    message: []const u8,
};

/// `[source] message` and the ring's stamp before it, or a kept
/// record's three fields before it. The kernel's own levels read as
/// source `kernel`.
pub fn parseLine(line: []const u8) Parts {
    var rest = line;
    var p: Parts = .{ .time = "", .source = "", .message = line };
    if (rest.len > 0 and rest[0] >= '0' and rest[0] <= '9') kept: {
        // A kept record: `seq +up wall [source] message`.
        const a = std.mem.indexOfScalar(u8, rest, ' ') orelse break :kept;
        const id = rest[0..a];
        const at = std.mem.indexOfScalar(u8, id, '@');
        const seq = std.fmt.parseInt(u64, id[0 .. at orelse id.len], 10) catch break :kept;
        const pos: ?u64 = if (at) |i| (std.fmt.parseInt(u64, id[i + 1 ..], 10) catch break :kept) else null;
        const r1 = rest[a + 1 ..];
        if (r1.len == 0 or r1[0] != '+') break :kept;
        const b = std.mem.indexOfScalar(u8, r1, ' ') orelse break :kept;
        const r2 = r1[b + 1 ..];
        const c = std.mem.indexOfScalar(u8, r2, ' ') orelse break :kept;
        p.seq = seq;
        p.pos = pos;
        p.up = r1[0..b];
        p.wall = r2[0..c];
        p.time = if (p.wall.len >= 23 and p.wall[10] == 'T') p.wall[11..23] else if (p.wall.len > 1) p.wall else p.up;
        rest = r2[c + 1 ..];
        return sourced(p, rest);
    }
    const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return p;
    p.time = rest[0..sp];
    return sourced(p, rest[sp + 1 ..]);
}

fn sourced(p0: Parts, rest: []const u8) Parts {
    var p = p0;
    p.message = rest;
    if (rest.len < 2 or rest[0] != '[') return p;
    const rb = std.mem.indexOfScalar(u8, rest, ']') orelse return p;
    p.source = std.mem.trim(u8, rest[1..rb], " ");
    for ([_][]const u8{ "info", "warn", "error", "debug" }) |lv| {
        if (std.mem.eql(u8, p.source, lv)) p.source = "kernel";
    }
    p.message = rest[rb + 1 ..];
    if (p.message.len > 0 and p.message[0] == ' ') p.message = p.message[1..];
    return p;
}

/// A ring line's stamp, read: `+12.345` is milliseconds since boot;
/// `03:14:22.123` is the wall clock's time of day.
pub const Stamp = union(enum) { up_ms: u64, day_ms: u64, none };

pub fn parseStamp(line: []const u8) struct { stamp: Stamp, rest: []const u8 } {
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return .{ .stamp = .none, .rest = line };
    const t = line[0..sp];
    const rest = line[sp + 1 ..];
    if (t.len >= 2 and t[0] == '+') {
        const dot = std.mem.indexOfScalar(u8, t, '.') orelse return .{ .stamp = .none, .rest = line };
        const s = std.fmt.parseInt(u64, t[1..dot], 10) catch return .{ .stamp = .none, .rest = line };
        const ms = std.fmt.parseInt(u64, t[dot + 1 ..], 10) catch return .{ .stamp = .none, .rest = line };
        return .{ .stamp = .{ .up_ms = s * 1000 + ms }, .rest = rest };
    }
    if (t.len == 12 and t[2] == ':' and t[5] == ':' and t[8] == '.') {
        const h = std.fmt.parseInt(u64, t[0..2], 10) catch return .{ .stamp = .none, .rest = line };
        const m = std.fmt.parseInt(u64, t[3..5], 10) catch return .{ .stamp = .none, .rest = line };
        const s = std.fmt.parseInt(u64, t[6..8], 10) catch return .{ .stamp = .none, .rest = line };
        const ms = std.fmt.parseInt(u64, t[9..12], 10) catch return .{ .stamp = .none, .rest = line };
        return .{ .stamp = .{ .day_ms = ((h * 60 + m) * 60 + s) * 1000 + ms }, .rest = rest };
    }
    return .{ .stamp = .none, .rest = line };
}

const day_ms: u64 = 86_400_000;

/// A line's time since boot, from its stamp: a time of day is taken on
/// the day that puts it at or just before `read_wall_ms` (when the line
/// was read: it cannot be from the future, and the ring holds less than
/// a day). `epoch_ms` is when the boot began; `read_up_ms` the time
/// since boot at the reading, for a line with no stamp.
pub fn upMs(stamp: Stamp, epoch_ms: u64, read_wall_ms: u64, read_up_ms: u64) u64 {
    return switch (stamp) {
        .up_ms => |u| u,
        .none => read_up_ms,
        .day_ms => |d| blk: {
            if (epoch_ms == 0) break :blk read_up_ms;
            var wall = (read_wall_ms / day_ms) * day_ms + d;
            if (wall > read_wall_ms + 60_000) wall -|= day_ms;
            break :blk if (wall > epoch_ms) wall - epoch_ms else 0;
        },
    };
}

// ------------------------------------------------------------ trouble
/// A line that says something went wrong, as the ring holds it (its
/// stamp first): what the keeper writes and has committed at once
/// rather than within the second and the filesystem's two. Only what
/// the system already says reliably, no level invented:
///   - the kernel's own warnings and errors (`[warn ]`, `[error]`): a
///     domain's fault and its killing, its frames, a refusal;
///   - init's word that a unit died and was restarted, ran out of
///     restarts after failing, an essential one exited, a step failed;
///   - a spawn refused for want of room (the kernel's `info` line);
///   - a program out of memory, and a window whose update crashed.
pub fn isTrouble(line: []const u8) bool {
    const p = parseLine(line);
    if (p.message.len == 0 and p.source.len == 0) return false;
    // The kernel's level is the bracketed word itself, before it reads
    // as `kernel`.
    const lb = std.mem.indexOfScalar(u8, line, '[') orelse return false;
    const tag = line[lb..];
    if (std.mem.startsWith(u8, tag, "[warn ]") or std.mem.startsWith(u8, tag, "[error]")) return true;
    if (std.mem.startsWith(u8, tag, "[info ]")) {
        return std.mem.startsWith(u8, p.message, "spawn by ") and std.mem.indexOf(u8, p.message, " refused: ") != null;
    }
    if (std.mem.eql(u8, p.source, "init")) {
        for ([_][]const u8{
            "init: unit died;",
            "init: unit failed (exit",
            "init: essential unit exited",
            "init: drill step failed",
            "init: step failed",
        }) |w| if (std.mem.startsWith(u8, p.message, w)) return true;
        return false;
    }
    if (std.mem.indexOf(u8, p.message, ": out of memory") != null) return true;
    if (std.mem.startsWith(u8, p.message, "gui: update crashed")) return true;
    return false;
}

/// When trouble is read, how soon it goes to the disk: at once, but at
/// most one forced commit each `gap_ms`, and no more than `burst` in a
/// `window_ms`; past that (a service crashing in a loop) the keeper
/// keeps its usual pace until the window has passed, and says so once.
pub const Pace = struct {
    pub const gap_ms: u64 = 250;
    pub const window_ms: u64 = 10_000;
    pub const burst: u32 = 8;

    last_ms: ?u64 = null,
    window_start: u64 = 0,
    in_window: u32 = 0,
    told: bool = false,

    pub const Now = enum { force, later, wait_gap, quiet };

    /// Trouble was read at `now`: force a commit, wait for the gap to
    /// pass (the next round forces it), or stay at the usual pace —
    /// `quiet` the first time that happens in a window (say so), then
    /// `later`.
    pub fn trouble(p: *Pace, now: u64) Now {
        if (now -| p.window_start >= window_ms) {
            p.window_start = now;
            p.in_window = 0;
            p.told = false;
        }
        if (p.in_window >= burst) {
            if (p.told) return .later;
            p.told = true;
            return .quiet;
        }
        if (p.last_ms) |l| if (now -| l < gap_ms) return .wait_gap;
        p.last_ms = now;
        p.in_window += 1;
        return .force;
    }
};

/// Does a line pass the filters: `text` anywhere in it (capitals
/// matter) and, unless `source` is empty, from that source exactly.
pub fn matches(line: []const u8, text: []const u8, source: []const u8) bool {
    if (text.len > 0 and std.mem.indexOf(u8, line, text) == null) return false;
    if (source.len > 0 and !std.mem.eql(u8, parseLine(line).source, source)) return false;
    return true;
}

/// A header's field: `boot=42` -> "42".
pub fn headerField(line: []const u8, key: []const u8) ?[]const u8 {
    if (line.len == 0 or line[0] != '#') return null;
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    while (it.next()) |tok| {
        if (tok.len > key.len and std.mem.startsWith(u8, tok, key) and tok[key.len] == '=') return tok[key.len + 1 ..];
    }
    return null;
}

/// A quoted field of the build record (`version: "dev"`), without a
/// parser: the record is the build's own, three short fields.
pub fn buildField(text: []const u8, key: []const u8) []const u8 {
    var kb: [32]u8 = undefined;
    const k = std.fmt.bufPrint(&kb, "{s}: \"", .{key}) catch return "-";
    const at = std.mem.indexOf(u8, text, k) orelse return "-";
    const v = text[at + k.len ..];
    const end = std.mem.indexOfScalar(u8, v, '"') orelse return "-";
    for (v[0..end]) |c| if (c <= ' ') return "-";
    return if (end == 0) "-" else v[0..end];
}

test "names sort and read back" {
    var b: [40]u8 = undefined;
    try std.testing.expectEqualStrings("boot-000042-00.log", segName(&b, 42, 0));
    try std.testing.expectEqualStrings("boot-000007.start", startName(&b, 7));
    const n = parseName("boot-000042-03.log").?;
    try std.testing.expectEqual(@as(u32, 42), n.boot);
    try std.testing.expectEqual(@as(?u32, 3), n.seg);
    try std.testing.expectEqual(@as(?u32, null), parseName("boot-000042.start").?.seg);
    try std.testing.expect(parseName("boot-00042-00.log") == null);
    try std.testing.expect(parseName("limits.msh") == null);
    try std.testing.expect(parseName("boot-000042-00.log.tmp") == null);
    try std.testing.expect(parseName("boot-0000x2-00.log") == null);
    var c: [40]u8 = undefined;
    try std.testing.expect(std.mem.order(u8, segName(&b, 9, 0), segName(&c, 10, 0)) == .lt);
    try std.testing.expect(std.mem.order(u8, segName(&b, 10, 2), segName(&c, 10, 11)) == .lt);
}

test "a boot stays within max_boot: the head, then the newest two segments" {
    const max_boot: u64 = 2 << 20;
    var seg: u32 = 0;
    var tails: u32 = 0;
    var sizes = [_]u64{0} ** 100;
    var live = [_]bool{false} ** 100;
    live[0] = true;
    const batch: u64 = 60 << 10;
    var written: u64 = 0;
    var rolls: u32 = 0;
    while (written < 200 << 20) : (written += batch) {
        const p = place(seg, sizes[seg], batch, max_boot, tails);
        if (p.fresh) {
            rolls += 1;
            live[p.seg] = true;
            sizes[p.seg] = 0;
            tails += 1;
            if (p.drop) |d| {
                try std.testing.expect(d >= 1 and live[d] and d != p.seg);
                live[d] = false;
                sizes[d] = 0;
                tails -= 1;
            }
        }
        seg = p.seg;
        sizes[seg] += batch;
        var held: u64 = 0;
        var n_tails: u32 = 0;
        for (sizes, live, 0..) |sz, l, i| if (l) {
            held += sz;
            if (i > 0) n_tails += 1;
        };
        try std.testing.expect(held <= max_boot);
        try std.testing.expect(n_tails <= tail_segments);
        try std.testing.expectEqual(n_tails, tails);
        try std.testing.expect(live[0]); // the head is never dropped
    }
    try std.testing.expect(rolls > 200); // the numbers went round 99 -> 1
}

test "a segment is not split, and an empty one takes any batch" {
    const mb: u64 = 2 << 20;
    try std.testing.expect(!place(0, 0, mb, mb, 0).fresh);
    try std.testing.expect(!place(0, mb / 2 - 10, 10, mb, 0).fresh);
    const p = place(0, mb / 2 - 10, 11, mb, 0);
    try std.testing.expect(p.fresh and p.seg == 1 and p.drop == null);
    try std.testing.expectEqual(@as(?u32, null), place(1, mb / 4, 1, mb, 1).drop);
    try std.testing.expectEqual(@as(?u32, 1), place(2, mb / 4, 1, mb, 2).drop);
    try std.testing.expectEqual(@as(?u32, 98), place(99, mb / 4, 1, mb, 2).drop);
    try std.testing.expectEqual(@as(u32, 1), place(99, mb / 4, 1, mb, 2).seg);
    try std.testing.expectEqual(@as(?u32, 99), place(1, mb / 4, 1, mb, 2).drop);
}

test "limits: clamped into bounds, a boot no larger than the folder" {
    const c = clamp(.{ .keep_boots = 0, .keep_days = 99999, .max_total = 1 << 40, .max_boot = 1 << 40 });
    try std.testing.expect(c.clamped);
    try std.testing.expectEqual(@as(u32, 1), c.limits.keep_boots);
    try std.testing.expectEqual(@as(u32, 3650), c.limits.keep_days);
    try std.testing.expectEqual(@as(u64, 1 << 30), c.limits.max_total);
    try std.testing.expectEqual(@as(u64, 64 << 20), c.limits.max_boot);
    const d = clamp(.{ .max_total = 1 << 20, .max_boot = 4 << 20 });
    try std.testing.expectEqual(@as(u64, 1 << 20), d.limits.max_boot);
    try std.testing.expect(!clamp(defaults).clamped);
}

fn whys(boots: []const Kept, l: Limits, now: ?i64) [16]Why {
    var out: [16]Why = undefined;
    forget(boots, l, now, &out);
    return out;
}

test "limits: count, age and size, oldest first, this boot never" {
    const day: i64 = 86400;
    const now: i64 = 100 * day;
    const boots = [_]Kept{
        .{ .n = 1, .size = 100, .start_s = now - 40 * day }, // old: age
        .{ .n = 2, .size = 100, .start_s = null }, // undated: never by age
        .{ .n = 3, .size = 100, .start_s = now - 2 * day },
        .{ .n = 4, .size = 100, .start_s = now - 1 * day },
        .{ .n = 5, .size = 100, .start_s = now - 50 * day, .current = true }, // the current boot: never
    };
    var w = whys(&boots, .{ .keep_boots = 8, .keep_days = 30, .max_total = 1 << 20, .max_boot = 64 << 10 }, now);
    try std.testing.expectEqualSlices(Why, &.{ .age, .keep, .keep, .keep, .keep }, w[0..5]);
    // No clock: nothing goes by age.
    w = whys(&boots, .{ .keep_boots = 8, .keep_days = 30, .max_total = 1 << 20, .max_boot = 64 << 10 }, null);
    try std.testing.expectEqualSlices(Why, &.{ .keep, .keep, .keep, .keep, .keep }, w[0..5]);
    // Count: three kept, the current one among them.
    w = whys(&boots, .{ .keep_boots = 3, .keep_days = 0, .max_total = 1 << 20, .max_boot = 64 << 10 }, now);
    try std.testing.expectEqualSlices(Why, &.{ .count, .count, .keep, .keep, .keep }, w[0..5]);
    // Size: what stays fits in 250 bytes, the oldest go first.
    w = whys(&boots, .{ .keep_boots = 8, .keep_days = 0, .max_total = 250, .max_boot = 64 << 10 }, now);
    try std.testing.expectEqualSlices(Why, &.{ .size, .size, .size, .keep, .keep }, w[0..5]);
    // One boot kept: only the current one, whatever its age or size.
    w = whys(&boots, .{ .keep_boots = 1, .keep_days = 1, .max_total = 1, .max_boot = 1 }, now);
    try std.testing.expectEqual(Why.keep, w[4]);
    for (w[0..4]) |x| try std.testing.expect(x != .keep);
    // Age first, then count among what is left.
    w = whys(&boots, .{ .keep_boots = 3, .keep_days = 30, .max_total = 1 << 20, .max_boot = 64 << 10 }, now);
    try std.testing.expectEqualSlices(Why, &.{ .age, .count, .keep, .keep, .keep }, w[0..5]);
}

test "a record's parts, and a ring line's" {
    const k = parseLine("17 +2.318 2026-12-10T18:04:07.431Z [fontsvc] fontsvc: up (ui 16px)");
    try std.testing.expectEqual(@as(?u64, 17), k.seq);
    try std.testing.expectEqualStrings("+2.318", k.up);
    try std.testing.expectEqualStrings("18:04:07.431", k.time);
    try std.testing.expectEqualStrings("fontsvc", k.source);
    try std.testing.expectEqualStrings("fontsvc: up (ui 16px)", k.message);
    const u = parseLine("18 +2.320 - [info ] gic: ready");
    try std.testing.expectEqualStrings("+2.320", u.time);
    try std.testing.expectEqualStrings("kernel", u.source);
    try std.testing.expectEqualStrings("gic: ready", u.message);
    const r = parseLine("18:16:30.532 [fontsvc] fontsvc: family 'IBM Plex Sans'");
    try std.testing.expectEqual(@as(?u64, null), r.seq);
    try std.testing.expectEqualStrings("18:16:30.532", r.time);
    try std.testing.expectEqualStrings("fontsvc", r.source);
    try std.testing.expectEqualStrings("fontsvc: family 'IBM Plex Sans'", r.message);
    const p = parseLine("+0.012 [warn ] x");
    try std.testing.expectEqualStrings("kernel", p.source);
    try std.testing.expect(matches("18:16:30.532 [fontsvc] up", "up", "fontsvc"));
    try std.testing.expect(!matches("18:16:30.532 [fontsvc] up", "", "init"));
    try std.testing.expect(!matches("18:16:30.532 [fontsvc] up", "Up", ""));
    try std.testing.expect(matches("3 +1.000 - [init] init: x", "", "init"));
}

test "a stamp becomes the time since boot" {
    const s1 = parseStamp("+12.345 [init] x");
    try std.testing.expectEqual(@as(u64, 12345), s1.stamp.up_ms);
    try std.testing.expectEqualStrings("[init] x", s1.rest);
    const s2 = parseStamp("03:14:22.123 [init] x");
    try std.testing.expectEqual(@as(u64, ((3 * 60 + 14) * 60 + 22) * 1000 + 123), s2.stamp.day_ms);
    // Boot at 23:59:00 on some day; a line at 00:00:30 the next day,
    // read at 00:00:31: 90 s after boot.
    const epoch: u64 = 20000 * day_ms + 86_340_000;
    const read = 20001 * day_ms + 31_000;
    try std.testing.expectEqual(@as(u64, 90_000), upMs(.{ .day_ms = 30_000 }, epoch, read, read - epoch));
    // A line at 23:59:30, read just after midnight: the day before.
    try std.testing.expectEqual(@as(u64, 30_000), upMs(.{ .day_ms = 86_370_000 }, epoch, read, read - epoch));
    try std.testing.expectEqual(@as(u64, 777), upMs(.none, epoch, read, 777));
    try std.testing.expect(parseStamp("hello").stamp == .none);
}

test "a header's fields, and the build's" {
    const h = "# moss-log 1 boot=42 seg=0 first=1 build=dev started=unknown";
    try std.testing.expectEqualStrings("42", headerField(h, "boot").?);
    try std.testing.expectEqualStrings("1", headerField(h, "first").?);
    try std.testing.expect(headerField(h, "node") == null);
    try std.testing.expect(headerField("1 +0.1 - x", "boot") == null);
    try std.testing.expectEqualStrings("dev", buildField("{ board: \"virt\", version: \"dev\", build: 1 }\n", "version"));
    try std.testing.expectEqualStrings("-", buildField("{ }", "version"));
}

test "trouble: the lines that say something went wrong, taken from the drills' logs" {
    const yes = [_][]const u8{
        "21:30:28.147 [warn ] domain services: fault at EL0 — data abort, lower EL (esr=0x92000046 far=0x10 elr=0x400218); killing it",
        "23:30:26.108 [warn ] domain fontsvc: fault in user mode — SIMD exception (vector=19 error=0x0 addr=0x0 rip=0x402a36); killing it",
        "21:30:28.148 [warn ]   user frames (2): 400080 ffffff80400a87b4",
        "+0.430 [warn ] smmu: DMA refused — C_BAD_STE sid=24 addr=0x0",
        "+1.000 [error] something the kernel calls an error",
        "21:30:28.258 [init] init: unit died; restarted it (one-for-one): logsvc",
        "21:27:40.802 [init] init: essential unit exited; shutting down: gui-nodevm",
        "21:27:41.000 [init] init: unit failed (exit 1) and has no restarts left; leaving it down: calculator",
        "21:27:41.000 [init] init: drill step failed (exit 3): apply",
        "21:28:11.538 [webpage] webpage: out of memory while parsing the document",
        "21:28:11.538 [console] mshrun: scripts/console.msh: out of memory (line heap 414/1024 KB)",
        "21:29:09.385 [mshrun] gui: update crashed — recovering",
        "21:29:09.385 [info ] spawn by users refused: QuotaExceeded",
        // A kept record reads the same way.
        "17 +2.318 2026-12-10T18:04:07.431Z [warn ] domain services: fault at EL0; killing it",
    };
    for (yes) |l| std.testing.expect(isTrouble(l)) catch |e| {
        std.debug.print("not trouble: {s}\n", .{l});
        return e;
    };
    const no = [_][]const u8{
        "21:27:44.735 [init] init: unit exceeded its restart budget; leaving it down: win-demo",
        "21:27:44.735 [init] init: unit exited (exit 0); down until it is started again: settings",
        "21:27:44.735 [init] init: unit exited (exit 0) after its 5 restarts; leaving it down: dock",
        "21:00:25.406 [init] init: power request: restart",
        "+0.057 [info ] tables: 64 domains, 256 threads",
        "21:28:14.210 [mshrun] mshrun: install: refused: not confirmed",
        "21:00:46.452 [logkeep] logkeep: keeping this boot's log as boot 2",
        "21:00:50.219 [mshrun] console: filter 'out of memory' matched=0",
        "",
        "no stamp or source",
    };
    for (no) |l| std.testing.expect(!isTrouble(l)) catch |e| {
        std.debug.print("trouble: {s}\n", .{l});
        return e;
    };
}

test "trouble is forced to the disk at most every 250 ms, and a storm is not" {
    var p: Pace = .{};
    try std.testing.expectEqual(Pace.Now.force, p.trouble(1000));
    try std.testing.expectEqual(Pace.Now.wait_gap, p.trouble(1100));
    try std.testing.expectEqual(Pace.Now.force, p.trouble(1250));
    // Six more, a gap apart: eight in the window.
    var t: u64 = 1250;
    for (0..6) |_| {
        t += 250;
        try std.testing.expectEqual(Pace.Now.force, p.trouble(t));
    }
    t += 250;
    try std.testing.expectEqual(Pace.Now.quiet, p.trouble(t));
    t += 250;
    try std.testing.expectEqual(Pace.Now.later, p.trouble(t));
    // A new window: forced again.
    try std.testing.expectEqual(Pace.Now.force, p.trouble(1000 + Pace.window_ms));
}

test "format 2: a record's place in the kernel's log, and a recovered one" {
    const k = parseLine("17@20345 +2.318 2026-12-10T18:04:07.431Z [fontsvc] fontsvc: up");
    try std.testing.expectEqual(@as(?u64, 17), k.seq);
    try std.testing.expectEqual(@as(?u64, 20345), k.pos);
    try std.testing.expectEqualStrings("fontsvc", k.source);
    // Recovered after the boot ended: no time since boot, the ring's
    // own stamp as the wall clock's.
    const r = parseLine("18@20400 +? 18:04:09.002 [info ] restart-test: restart requested");
    try std.testing.expectEqual(@as(?u64, 20400), r.pos);
    try std.testing.expectEqualStrings("18:04:09.002", r.time);
    try std.testing.expectEqualStrings("kernel", r.source);
    // Format 1 still reads.
    try std.testing.expectEqual(@as(?u64, null), parseLine("17 +2.318 - [init] x").pos);
    try std.testing.expect(parseLine("17@x +2.318 - [init] x").seq == null);
    try std.testing.expectEqualStrings("ab12", headerField("# moss-log 2 boot=3 nonce=ab12 first=1", "nonce").?);
}
