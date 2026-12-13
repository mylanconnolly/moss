//! The words of a boot's arguments that a person sets, and how the
//! line that holds them is rewritten.
//!
//! A boot's arguments are one line of words (the Pi's cmdline.txt).
//! Most are the system's: `profile=`, `root=`, `interactive`,
//! `unattended`, and anything else this file does not know. They are
//! carried through untouched, in order. The rest are flags: `quiet`,
//! `debug=NAMES`, `display=firmware` or `display=flip` (which display
//! the machine uses: the Pi's display driver is the default, the
//! firmware's picture the explicit choice; a unit file's `display:`)
//! and `try=NAME` (`settable`). `try=NAME` names a trial
//! (a unit file's `trial: NAME`, the display driver's first) and is for
//! one boot only: it is never standing, so a boot that hangs in a trial
//! is followed by one without it, however it ended. Nothing here can add, drop or
//! change a system word, so no flag can point a boot at another
//! partition.
//!
//! Flags are standing (every boot) or for the next boot only. A line
//! with flags for one boot says so in itself, so nothing else needs to
//! be written at the same moment:
//!
//!   profile=serial root=G debug=nvme once later:quiet
//!
//! boots with `debug=nvme`; `once` marks it, and each `later:` word is
//! a standing flag set aside. Whoever reads the arguments at boot
//! knows none of `once` or `later:quiet` as a flag and passes over
//! them. `settle` is what the line becomes after such a boot has
//! started: `profile=serial root=G quiet`.

const std = @import("std");

pub const Error = error{ NotAFlag, TooLong, OneBootOnly };

const later = "later:";
const once = "once";

/// A word a person may set: `quiet`, `display=firmware`,
/// `display=flip`, `try=NAME`, or `debug=` and names (letters, digits,
/// `-`, `_`, separated by commas).
pub fn settable(word: []const u8) bool {
    if (std.mem.eql(u8, word, "quiet")) return true;
    if (isTry(word)) return true;
    if (displayChoice(word) != null) return true;
    if (!std.mem.startsWith(u8, word, "debug=")) return false;
    const names = word[6..];
    if (names.len == 0) return false;
    for (names) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ',')) return false;
    }
    return true;
}

/// The displays a boot may choose (`display=NAME`): the firmware's
/// picture, or the display driver's flips (the default when the
/// arguments name none, so `flip` is only ever said to be explicit).
/// Any other name is not a flag, so a typo is refused when it is set
/// instead of quietly choosing nothing.
pub const displays = [_][]const u8{ "firmware", "flip" };

/// The display a `display=NAME` word chooses, or null when the word is
/// not one.
pub fn displayChoice(word: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, word, "display=")) return null;
    const name = word["display=".len..];
    for (displays) |d| if (std.mem.eql(u8, d, name)) return d;
    return null;
}

/// `try=NAME`: a trial, one name (letters, digits, `-`, `_`; at most 24).
pub fn isTry(word: []const u8) bool {
    if (!std.mem.startsWith(u8, word, "try=")) return false;
    const name = word[4..];
    if (name.len == 0 or name.len > 24) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    }
    return true;
}

fn words(line: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, line, " \t\r\n");
}

/// Whether the line's flags are for one boot, with standing ones set
/// aside.
pub fn pending(line: []const u8) bool {
    var it = words(line);
    while (it.next()) |w| if (std.mem.eql(u8, w, once)) return true;
    return false;
}

const Out = struct {
    buf: []u8,
    n: usize = 0,

    fn word(o: *Out, prefix: []const u8, w: []const u8) Error!void {
        const sep: usize = @intFromBool(o.n != 0);
        if (o.n + sep + prefix.len + w.len > o.buf.len) return Error.TooLong;
        if (sep != 0) {
            o.buf[o.n] = ' ';
            o.n += 1;
        }
        @memcpy(o.buf[o.n..][0..prefix.len], prefix);
        o.n += prefix.len;
        @memcpy(o.buf[o.n..][0..w.len], w);
        o.n += w.len;
    }

    fn done(o: *Out) []const u8 {
        return o.buf[0..o.n];
    }
};

const Kind = enum { system, flag, set_aside, mark };

fn kindOf(w: []const u8) Kind {
    if (std.mem.eql(u8, w, once)) return .mark;
    if (std.mem.startsWith(u8, w, later)) return .set_aside;
    return if (settable(w)) .flag else .system;
}

/// The standing flags, space-separated, into `out`.
pub fn standing(line: []const u8, out: []u8) Error![]const u8 {
    const p = pending(line);
    var o: Out = .{ .buf = out };
    var it = words(line);
    while (it.next()) |w| switch (kindOf(w)) {
        // A trial is never standing: a line that holds one without
        // `once` (written by hand) has it dropped here, so settling or
        // setting any flags takes it out.
        .flag => if (!p and !isTry(w)) try o.word("", w),
        .set_aside => if (p) try o.word("", w[later.len..]),
        else => {},
    };
    return o.done();
}

/// The flags for the next boot only (none unless `pending`).
pub fn next(line: []const u8, out: []u8) Error![]const u8 {
    var o: Out = .{ .buf = out };
    if (!pending(line)) return o.done();
    var it = words(line);
    while (it.next()) |w| if (kindOf(w) == .flag) try o.word("", w);
    return o.done();
}

fn checked(flags: []const u8) Error!void {
    var it = words(flags);
    while (it.next()) |w| if (!settable(w)) return Error.NotAFlag;
}

fn compose(line: []const u8, now: []const u8, aside: ?[]const u8, out: []u8) Error![]const u8 {
    var o: Out = .{ .buf = out };
    var it = words(line);
    while (it.next()) |w| if (kindOf(w) == .system) try o.word("", w);
    it = words(now);
    while (it.next()) |w| try o.word("", w);
    if (aside) |a| {
        try o.word("", once);
        it = words(a);
        while (it.next()) |w| try o.word(later, w);
    }
    if (o.n == o.buf.len) return Error.TooLong;
    o.buf[o.n] = '\n';
    o.n += 1;
    return o.done();
}

/// The line with `flags` as the standing ones. Flags waiting for the
/// next boot stay waiting.
pub fn setStanding(line: []const u8, flags: []const u8, out: []u8) Error![]const u8 {
    try checked(flags);
    var it = words(flags);
    while (it.next()) |w| if (isTry(w)) return Error.OneBootOnly;
    if (!pending(line)) return compose(line, flags, null, out);
    var keep: [256]u8 = undefined;
    return compose(line, try next(line, &keep), flags, out);
}

/// The line with `flags` for the next boot only (none is a boot with
/// no flags), the standing ones set aside.
pub fn setNext(line: []const u8, flags: []const u8, out: []u8) Error![]const u8 {
    try checked(flags);
    var keep: [256]u8 = undefined;
    return compose(line, flags, try standing(line, &keep), out);
}

/// The line once its one boot has started: the standing flags back.
/// Null when there is nothing to put back.
pub fn settle(line: []const u8, out: []u8) Error!?[]const u8 {
    if (!pending(line)) return null;
    var keep: [256]u8 = undefined;
    return try compose(line, try standing(line, &keep), null, out);
}

const testing = std.testing;

test "what a person may set" {
    try testing.expect(settable("quiet"));
    try testing.expect(settable("debug=nvme"));
    try testing.expect(settable("debug=nvme,net-rp1,all"));
    try testing.expect(!settable("debug="));
    try testing.expect(!settable("root=05050505-0505-0505-0505-050505050505"));
    try testing.expect(!settable("profile=serial"));
    try testing.expect(!settable("unattended"));
    try testing.expect(!settable("once"));
    try testing.expect(!settable("later:quiet"));
    try testing.expect(!settable("debug=a b"));
}

test "the display is a flag: firmware or flip, standing or for one boot" {
    try testing.expect(settable("display=firmware"));
    try testing.expect(settable("display=flip"));
    try testing.expect(!settable("display="));
    try testing.expect(!settable("display=hdmi"));
    try testing.expect(!settable("display=firmware,flip"));
    try testing.expectEqualStrings("firmware", displayChoice("display=firmware").?);
    try testing.expect(displayChoice("profile=firmware") == null);
    var b: [256]u8 = undefined;
    var s: [256]u8 = undefined;
    const line = "profile=serial root=G\n";
    const a = try setStanding(line, "display=firmware", &b);
    try testing.expectEqualStrings("profile=serial root=G display=firmware\n", a);
    try testing.expectEqualStrings("display=firmware", try standing(a, &s));
    // For one boot: the standing choice set aside, and back after it.
    var b2: [256]u8 = undefined;
    const n = try setNext(a, "", &b2);
    try testing.expectEqualStrings("profile=serial root=G once later:display=firmware\n", n);
    var b3: [256]u8 = undefined;
    try testing.expectEqualStrings(a, (try settle(n, &b3)).?);
    var b4: [256]u8 = undefined;
    try testing.expectEqualStrings("profile=serial root=G display=firmware once\n", try setNext(line, "display=firmware", &b4));
}

test "a trial is for the next boot only, and settling takes it out" {
    try testing.expect(settable("try=hvs"));
    try testing.expect(settable("try=hvs565"));
    try testing.expect(!settable("try="));
    try testing.expect(!settable("try=a,b"));
    try testing.expect(!settable("try=../x"));
    var b: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    var s: [64]u8 = undefined;
    const line = "profile=serial root=G quiet\n";
    const a = try setNext(line, "try=hvs", &b);
    try testing.expectEqualStrings("profile=serial root=G try=hvs once later:quiet\n", a);
    try testing.expectEqualStrings("try=hvs", try next(a, &s));
    try testing.expectEqualStrings("quiet", try standing(a, &s));
    try testing.expectEqualStrings(line, (try settle(a, &b2)).?);
    // Never standing: refused as such, and dropped from a line that has
    // one without `once`.
    try testing.expectError(Error.OneBootOnly, setStanding(line, "try=hvs", &b));
    try testing.expectError(Error.OneBootOnly, setStanding(a, "quiet try=hvs", &b));
    try testing.expectEqualStrings("quiet", try standing("root=G quiet try=hvs\n", &s));
    try testing.expectEqualStrings("root=G debug=gfx\n", try setStanding("root=G quiet try=hvs\n", "debug=gfx", &b));
}

test "standing flags replace the old ones and leave the system's words" {
    var b: [256]u8 = undefined;
    var s: [64]u8 = undefined;
    const line = "profile=serial interactive root=G\n";
    const a = try setStanding(line, "quiet debug=nvme", &b);
    try testing.expectEqualStrings("profile=serial interactive root=G quiet debug=nvme\n", a);
    var b2: [256]u8 = undefined;
    const c = try setStanding(a, "debug=net", &b2);
    try testing.expectEqualStrings("profile=serial interactive root=G debug=net\n", c);
    try testing.expectEqualStrings("debug=net", try standing(c, &s));
    try testing.expectEqualStrings("", try next(c, &s));
    var b3: [256]u8 = undefined;
    try testing.expectEqualStrings("profile=serial interactive root=G\n", try setStanding(c, "", &b3));
}

test "flags for one boot set the standing ones aside, and settle puts them back" {
    var b: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    var s: [64]u8 = undefined;
    const line = "profile=serial interactive root=G quiet\n";
    const a = try setNext(line, "debug=all", &b);
    try testing.expectEqualStrings("profile=serial interactive root=G debug=all once later:quiet\n", a);
    try testing.expect(pending(a));
    try testing.expectEqualStrings("quiet", try standing(a, &s));
    try testing.expectEqualStrings("debug=all", try next(a, &s));
    try testing.expectEqualStrings(line, (try settle(a, &b2)).?);
    try testing.expectEqual(@as(?[]const u8, null), try settle(line, &b2));
}

test "one boot with no flags at all, from a quiet system" {
    var b: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const a = try setNext("root=G quiet\n", "", &b);
    try testing.expectEqualStrings("root=G once later:quiet\n", a);
    try testing.expectEqualStrings("root=G quiet\n", (try settle(a, &b2)).?);
}

test "set twice before the restart: the standing ones are not lost" {
    var b: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    var b3: [256]u8 = undefined;
    const a = try setNext("root=G quiet\n", "debug=nvme", &b);
    const c = try setNext(a, "debug=net", &b2);
    try testing.expectEqualStrings("root=G debug=net once later:quiet\n", c);
    const d = try setStanding(c, "debug=fs", &b3);
    try testing.expectEqualStrings("root=G debug=net once later:debug=fs\n", d);
    try testing.expectEqualStrings("root=G debug=fs\n", (try settle(d, &b)).?);
}

test "a system word is never a flag, whoever asks" {
    var b: [256]u8 = undefined;
    const line = "profile=serial root=G\n";
    try testing.expectError(Error.NotAFlag, setStanding(line, "root=H", &b));
    try testing.expectError(Error.NotAFlag, setNext(line, "quiet profile=blk", &b));
    try testing.expectError(Error.NotAFlag, setNext(line, "once", &b));
    try testing.expectError(Error.NotAFlag, setStanding(line, "later:root=H", &b));
    var small: [8]u8 = undefined;
    try testing.expectError(Error.TooLong, setStanding(line, "quiet", &small));
}

test "the reader of a one-boot line sees only that boot's flags" {
    // What root does: whole words, `quiet` and `debug=`.
    const line = "root=G debug=nvme once later:quiet later:debug=all\n";
    var it = words(line);
    var quiet = false;
    var debugs: usize = 0;
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, "quiet")) quiet = true;
        if (std.mem.startsWith(u8, w, "debug=")) debugs += 1;
    }
    try testing.expect(!quiet);
    try testing.expectEqual(@as(usize, 1), debugs);
}
