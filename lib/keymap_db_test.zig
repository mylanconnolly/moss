//! The shipped layouts database (assets/keyboard/layouts.db, made by
//! tools/kbdgen.zig from third_party/xkeyboard-config, xorgproto and libX11) against
//! the golden values the generator wrote from the same xkb sources
//! (lib/testdata/keyboard-golden.txt: every key's four levels and Caps),
//! and the seat typing on real layouts: German, AZERTY, Dvorak, Russian,
//! Hebrew, Hindi Inscript, Amharic, US International, and Compose.
const std = @import("std");
const keymap = @import("keymap.zig");
const db_bytes = @embedFile("layouts_db");
const golden = @embedFile("keyboard_golden");
const testing = std.testing;
const Event = keymap.Event;

fn db() !keymap.Db {
    return keymap.Db.init(db_bytes);
}

test "every layout's every key is what the xkb sources say" {
    const d = try db();
    var l: keymap.Layout = .{};
    var loaded: ?usize = null;
    var lines = std.mem.splitScalar(u8, golden, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const name = it.next().?;
        const i = d.find(name) orelse return error.MissingLayout;
        if (loaded != i) {
            d.load(i, &l);
            loaded = i;
        }
        const code = try std.fmt.parseInt(u16, it.next().?, 10);
        for (0..4) |s| try testing.expectEqual(try std.fmt.parseInt(u32, it.next().?, 16), l.keys[code].syms[s]);
        try testing.expectEqual(try std.fmt.parseInt(u8, it.next().?, 10), @intFromEnum(l.keys[code].caps));
        n += 1;
    }
    try testing.expect(n > 1500);
    try testing.expectEqual(@as(usize, 36), d.n);
    // The built-in US layout is the database's.
    d.load(d.find("us").?, &l);
    for (keymap.us.keys, l.keys) |a, b| try testing.expectEqual(a.syms, b.syms);
}

const Rig = struct {
    s: keymap.Seat,
    layouts: [2]keymap.Layout = .{ .{}, .{} },

    fn init(r: *Rig, name: []const u8) !void {
        const d = try db();
        d.load(d.find(name) orelse return error.MissingLayout, &r.layouts[0]);
        d.load(d.find("us").?, &r.layouts[1]);
        r.s = .init(&r.layouts[0]);
        r.s.setLayouts(&.{&r.layouts[0]}, &.{if (r.layouts[0].latin) &r.layouts[0] else &r.layouts[1]}, null);
        r.s.compose = d.compose;
    }
    fn press(r: *Rig, c: u16) ?Event {
        var o: keymap.Out = .{};
        r.s.feed(c, true, 0, &o);
        var u: keymap.Out = .{};
        r.s.feed(c, false, 0, &u);
        if (o.n == 0) return null;
        return Event.unpack(o.words[o.n - 1]);
    }
    fn text(r: *Rig, c: u16) ?u21 {
        return (r.press(c) orelse return null).text();
    }
    fn hold(r: *Rig, c: u16, down: bool) void {
        var o: keymap.Out = .{};
        r.s.feed(c, down, 0, &o);
    }
    /// Type `codes` and collect the text they made, as UTF-8.
    fn typed(r: *Rig, codes: []const u16, buf: []u8) []const u8 {
        var n: usize = 0;
        for (codes) |c| {
            var o: keymap.Out = .{};
            r.s.feed(c, true, 0, &o);
            r.s.feed(c, false, 0, &o);
            for (o.events()) |w| if (Event.unpack(w).text()) |cp| {
                n += std.unicode.utf8Encode(cp, buf[n..]) catch 0;
            };
        }
        return buf[0..n];
    }
};

test "German: Y and Z swapped, umlauts, Caps on them, a dead key, AltGr" {
    var r: Rig = undefined;
    try r.init("de");
    var buf: [64]u8 = undefined;
    // The keys at US z, y; then ü ö ä.
    try testing.expectEqualStrings("yz\u{fc}\u{f6}\u{e4}\u{df}", r.typed(&.{ 44, 21, 26, 39, 40, 12 }, &buf));
    _ = r.press(58); // Caps Lock
    try testing.expectEqualStrings("\u{d6}Z", r.typed(&.{ 39, 21 }, &buf));
    _ = r.press(58);
    // Dead acute (the key right of ß), then e: é.
    try testing.expectEqualStrings("\u{e9}", r.typed(&.{ 13, 18 }, &buf));
    // AltGr-Q: @; AltGr-E: €.
    r.hold(100, true);
    try testing.expectEqualStrings("@\u{20ac}", r.typed(&.{ 16, 18 }, &buf));
    r.hold(100, false);
    // Cmd on the key printed Z (US y position): Undo.
    r.hold(125, true);
    try testing.expectEqual(@as(u8, keymap.action.undo), r.press(21).?.action);
    r.hold(125, false);
}

test "AZERTY: the key printed Z is Cmd-Z, the key printed A is Cmd-A" {
    var r: Rig = undefined;
    try r.init("fr");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("azq,\u{e9}", r.typed(&.{ 16, 17, 30, 50, 3 }, &buf));
    r.hold(125, true);
    try testing.expectEqual(@as(u8, keymap.action.undo), r.press(17).?.action);
    try testing.expectEqual(@as(u8, keymap.action.select_all), r.press(16).?.action);
    // The key at US W is printed Z on AZERTY? No: at US W is Z, at US Z
    // is W: Cmd there closes the window.
    try testing.expectEqual(@as(u8, keymap.action.close_window), r.press(44).?.action);
    r.hold(125, false);
    // Circumflex is dead: ^ then e is ê.
    try testing.expectEqualStrings("\u{ea}", r.typed(&.{ 26, 18 }, &buf));
}

test "Dvorak: Cmd-C is the key printed C" {
    var r: Rig = undefined;
    try r.init("us(dvorak)");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("c", r.typed(&.{23}, &buf));
    r.hold(125, true);
    try testing.expectEqual(@as(u8, keymap.action.copy), r.press(23).?.action);
    try testing.expectEqual(@as(u8, 0), r.press(46).?.action); // US C's position is J here
    r.hold(125, false);
}

test "Russian and Hebrew: their letters typed, shortcuts by US position" {
    var r: Rig = undefined;
    try r.init("ru");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("\u{43f}\u{440}\u{438}\u{432}\u{435}\u{442}", r.typed(&.{ 34, 35, 48, 32, 20, 49 }, &buf));
    r.hold(125, true);
    try testing.expectEqual(@as(u8, keymap.action.copy), r.press(46).?.action);
    r.hold(125, false);
    r.hold(29, true);
    try testing.expectEqual(@as(u8, 3), r.press(46).?.legacy());
    r.hold(29, false);
    var h: Rig = undefined;
    try h.init("il");
    try testing.expectEqualStrings("\u{5e9}\u{5dc}\u{5d5}\u{5dd}", h.typed(&.{ 30, 37, 22, 24 }, &buf));
    h.hold(125, true);
    try testing.expectEqual(@as(u8, keymap.action.copy), h.press(46).?.action);
    h.hold(125, false);
}

test "Hindi Inscript: consonant and vowel sign; Amharic: a vowel's dead key" {
    var r: Rig = undefined;
    try r.init("in(deva)");
    var buf: [32]u8 = undefined;
    // k, then the vowel sign i (key F): \u{915}\u{93f}.
    try testing.expectEqualStrings("\u{915}\u{93f}", r.typed(&.{ 37, 33 }, &buf));
    var a: Rig = undefined;
    try a.init("et");
    // dead u, then h (ሀ): ሁ.
    try testing.expectEqualStrings("\u{1201}", a.typed(&.{ 22, 35 }, &buf));
}

test "US International's dead keys, and the Compose key on the libX11 table" {
    var r: Rig = undefined;
    try r.init("us(intl)");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("\u{e9}", r.typed(&.{ 40, 18 }, &buf));
    r.hold(42, true);
    _ = r.press(41); // Shift + dead grave: dead tilde
    r.hold(42, false);
    try testing.expectEqualStrings("\u{f1}", r.typed(&.{49}, &buf));
    try testing.expectEqualStrings("'", r.typed(&.{ 40, 57 }, &buf));
    var u: Rig = undefined;
    try u.init("us");
    u.s.compose_key = keymap.code.rmeta;
    try testing.expectEqualStrings("\u{153}\u{df}", u.typed(&.{ 126, 24, 18, 126, 31, 31 }, &buf));
}
