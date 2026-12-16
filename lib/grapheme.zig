//! Text as a reader counts it: extended grapheme clusters (UAX #29) and
//! the cells a cluster takes in a character grid (UAX #11, with emoji
//! presentation). The one width model for every grid in the system —
//! the Terminal (`user/term.zig`), the prompt's line editor
//! (`user/lineedit.zig`) and the Editor (`lib/editor.zig`, through
//! `lib/medit/uwidth.zig`) — so a column one of them computes is the
//! column the others draw at.
//!
//! Widths, per cluster: 2 when any code point in it is East Asian Wide
//! or Fullwidth or has emoji presentation, or when it carries VS16
//! (U+FE0F, emoji presentation asked for); 0 for a control; 1
//! otherwise, ambiguous width included (a cluster of nothing but marks,
//! standing alone, is 1). That is "the cluster's widest code point",
//! what the terminals that segment by cluster do (kitty, WezTerm, foot,
//! Ghostty, mode 2027): a Devanagari conjunct is one cluster of one
//! cell, a family emoji one cluster of two.
//!
//! The tables are generated: `zig build ucdgen -- grapheme` from the
//! system's /usr/share/unicode-data (lib/grapheme_tables.zig, one u32 a
//! run of code points, 9.3 KB for Unicode 18). Only programs that call
//! into this file link them.

const std = @import("std");
const tables = @import("grapheme_tables.zig");

pub const unicode_version = tables.unicode_version;

/// Grapheme_Cluster_Break, in the generator's order.
pub const Gcb = enum(u4) { other, cr, lf, control, extend, zwj, ri, prepend, spacing_mark, l, v, t, lv, lvt };
/// Indic_Conjunct_Break (GB9.3: a Linker, then Extends, binds a Consonant).
pub const InCB = enum(u2) { none, linker, consonant, extend };

pub const Props = struct {
    gcb: Gcb,
    pict: bool, // Extended_Pictographic
    incb: InCB,
    cells: u2, // the code point's own width: 0, 1 or 2

    fn of(word: u32) Props {
        return .{
            .gcb = @enumFromInt(@as(u4, @truncate(word))),
            .pict = word & 0x10 != 0,
            .incb = @enumFromInt(@as(u2, @truncate(word >> 5))),
            .cells = @truncate(word >> 7),
        };
    }
};

/// The properties of `cp` (a binary search; printable ASCII at once).
pub fn props(cp: u21) Props {
    if (cp >= 0x20 and cp < 0x7f) return .{ .gcb = .other, .pict = false, .incb = .none, .cells = 1 };
    const key = (@as(u32, cp) << 11) | 0x7ff;
    var lo: usize = 0;
    var hi: usize = tables.runs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (tables.runs[mid] <= key) lo = mid + 1 else hi = mid;
    }
    return Props.of(if (lo == 0) 0 else tables.runs[lo - 1]);
}

/// One code point's own cells (0, 1 or 2): what a grid gives it alone.
pub fn cpWidth(cp: u21) u2 {
    if (cp >= 0x20 and cp < 0x7f) return 1;
    return props(cp).cells;
}

// ------------------------------------------------------------- segmenting

/// Where clusters break, one code point at a time: `feed` says whether
/// a cluster boundary falls before the code point it is given. The
/// state is the few facts UAX #29's rules look back for, so a stream
/// (the Terminal's output) is segmented as it arrives.
pub const Breaker = struct {
    started: bool = false,
    prev: Gcb = .other,
    /// An odd number of regional indicators since the last other code point.
    ri_odd: bool = false,
    /// GB11: `pict` after ExtPict Extend*, `zwj` right after its ZWJ.
    emoji: enum { none, pict, zwj } = .none,
    /// GB9.3 (Unicode 18; GB9c before): `linker` after an InCB Linker
    /// and only InCB Extend since.
    conj: enum { none, linker } = .none,

    /// Whether a boundary falls before `cp`; then take it in.
    pub fn feed(b: *Breaker, cp: u21) bool {
        return b.feedProps(props(cp));
    }

    pub fn feedProps(b: *Breaker, p: Props) bool {
        const brk = if (!b.started) true else b.breaksBefore(p);
        b.take(p);
        return brk;
    }

    fn breaksBefore(b: *const Breaker, p: Props) bool {
        const a = b.prev;
        const c = p.gcb;
        if (a == .cr and c == .lf) return false; // GB3
        if (a == .control or a == .cr or a == .lf) return true; // GB4
        if (c == .control or c == .cr or c == .lf) return true; // GB5
        if (a == .l and (c == .l or c == .v or c == .lv or c == .lvt)) return false; // GB6
        if ((a == .lv or a == .v) and (c == .v or c == .t)) return false; // GB7
        if ((a == .lvt or a == .t) and c == .t) return false; // GB8
        if (c == .extend or c == .zwj) return false; // GB9
        if (c == .spacing_mark) return false; // GB9a
        if (a == .prepend) return false; // GB9b
        if (b.conj == .linker and p.incb == .consonant) return false; // GB9.3
        if (b.emoji == .zwj and p.pict) return false; // GB11
        if (a == .ri and c == .ri and b.ri_odd) return false; // GB12, GB13
        return true; // GB999
    }

    fn take(b: *Breaker, p: Props) void {
        b.started = true;
        b.ri_odd = if (p.gcb == .ri) !b.ri_odd else false;
        b.emoji = if (p.pict) .pict else if (p.gcb == .extend and b.emoji == .pict) .pict else if (p.gcb == .zwj and b.emoji == .pict) .zwj else .none;
        b.conj = switch (p.incb) {
            .linker => .linker,
            .extend => b.conj,
            .none, .consonant => .none,
        };
        b.prev = p.gcb;
    }
};

/// A code point decoded from UTF-8: a malformed byte is U+FFFD one byte
/// long, so the next starts after it.
pub const Decoded = struct { cp: u21, len: u3 };

pub fn decode(text: []const u8, at: usize) Decoded {
    const b0 = text[at];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = 0xfffd, .len = 1 };
    if (at + len > text.len) return .{ .cp = 0xfffd, .len = 1 };
    const cp = std.unicode.utf8Decode(text[at .. at + len]) catch return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// A cluster: its bytes from where it was asked for, and its cells.
pub const Cluster = struct { len: usize, width: u2 };

/// The cells of a cluster whose code points have these widths: the
/// widest, VS16 makes it 2, a control 0, marks standing alone 1.
pub const WidthAcc = struct {
    w: u2 = 0,
    control: bool = false,
    first: bool = true,

    pub fn add(a: *WidthAcc, cp: u21, p: Props) void {
        if (a.first and (p.gcb == .control or p.gcb == .cr or p.gcb == .lf)) a.control = true;
        a.first = false;
        if (cp == 0xfe0f) a.w = 2 else a.w = @max(a.w, p.cells);
    }

    pub fn width(a: WidthAcc) u2 {
        if (a.control) return 0;
        return @max(a.w, 1);
    }
};

/// The cluster that starts at `text[at]`.
pub fn next(text: []const u8, at: usize) Cluster {
    var i = at;
    var br: Breaker = .{};
    var acc: WidthAcc = .{};
    while (i < text.len) {
        // Printable ASCII after printable ASCII: a boundary, one cell.
        if (i > at and text[i] >= 0x20 and text[i] < 0x7f and text[i - 1] >= 0x20 and text[i - 1] < 0x7f) break;
        const d = decode(text, i);
        const p = props(d.cp);
        if (br.feedProps(p) and i > at) break;
        acc.add(d.cp, p);
        i += d.len;
    }
    return .{ .len = i - at, .width = acc.width() };
}

/// The cells of `cluster` (its UTF-8 bytes, taken as one cluster).
pub fn clusterWidth(cluster: []const u8) u2 {
    var acc: WidthAcc = .{};
    var i: usize = 0;
    while (i < cluster.len) {
        const d = decode(cluster, i);
        acc.add(d.cp, props(d.cp));
        i += d.len;
    }
    return acc.width();
}

/// The cells `text` takes: its clusters' widths summed.
pub fn width(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] >= 0x20 and text[i] < 0x7f and (i + 1 == text.len or text[i + 1] < 0x80)) {
            n += 1;
            i += 1;
            continue;
        }
        const c = next(text, i);
        n += c.width;
        i += c.len;
    }
    return n;
}

/// A point at or before `at` where a cluster certainly starts: the text's
/// start, or a printable ASCII byte not after a Prepend or a CR.
fn safeStart(text: []const u8, at: usize) usize {
    var s = @min(at, text.len);
    while (s > 0) : (s -= 1) {
        const c = if (s < text.len) text[s] else continue;
        if (c < 0x20 or c >= 0x7f) continue;
        // The code point before it: a Prepend binds what follows.
        var k = s - 1;
        while (k > 0 and text[k] & 0xc0 == 0x80 and s - k < 4) k -= 1;
        if (props(decode(text, k).cp).gcb == .prepend) continue;
        return s;
    }
    return 0;
}

/// The start of the cluster that ends at `at` (`at` itself at 0).
pub fn prevStart(text: []const u8, at: usize) usize {
    if (at == 0) return 0;
    var i = safeStart(text, at - 1);
    while (true) {
        const c = next(text, i);
        if (i + c.len >= at) return i;
        i += c.len;
    }
}

/// The cluster boundary at or after `at` (the end of the cluster `at`
/// falls inside, when it is not one).
pub fn snapForward(text: []const u8, at: usize) usize {
    if (at == 0 or at >= text.len) return @min(at, text.len);
    var i = safeStart(text, at);
    while (i < at) i += next(text, i).len;
    return i;
}

/// The cluster boundary at or before `at`.
pub fn snapBack(text: []const u8, at: usize) usize {
    if (at == 0 or at >= text.len) return @min(at, text.len);
    var i = safeStart(text, at);
    while (true) {
        const n = next(text, i).len;
        if (i + n > at) return i;
        i += n;
    }
}

/// The longest prefix of `text` (whole clusters) that fits in `cells`.
pub fn prefixFitting(text: []const u8, cells: usize) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = next(text, i);
        if (n + c.width > cells) break;
        n += c.width;
        i += c.len;
    }
    return text[0..i];
}

// ------------------------------------------------------- a byte stream

/// UTF-8 decoded as it arrives, a byte at a time: a sequence may be split
/// across writes, and a malformed one becomes U+FFFD per maximal subpart
/// (Unicode §3.9, U+FFFD substitution; what WHATWG's decoder does) — an
/// overlong form, a surrogate, a code point past U+10FFFF, a stray
/// continuation byte, or a sequence cut short by a byte that cannot
/// continue it (that byte is then read afresh, so a stream never loses
/// its place).
pub const Stream = struct {
    need: u2 = 0,
    cp: u21 = 0,
    lo: u8 = 0x80,
    hi: u8 = 0xbf,

    /// Feed one byte; returns the code points it completes (0, 1 or 2).
    pub fn feed(s: *Stream, b: u8, out: *[2]u21) usize {
        if (s.need > 0) {
            if (b >= s.lo and b <= s.hi) {
                s.cp = (s.cp << 6) | (b & 0x3f);
                s.lo = 0x80;
                s.hi = 0xbf;
                s.need -= 1;
                if (s.need > 0) return 0;
                out[0] = s.cp;
                return 1;
            }
            s.need = 0;
            out[0] = 0xfffd;
            return 1 + s.start(b, out[1..2]);
        }
        return s.start(b, out[0..1]);
    }

    /// Whether a sequence is half read.
    pub fn pending(s: *const Stream) bool {
        return s.need > 0;
    }

    fn start(s: *Stream, b: u8, out: *[1]u21) usize {
        s.lo = 0x80;
        s.hi = 0xbf;
        switch (b) {
            0x00...0x7f => {
                out[0] = b;
                return 1;
            },
            0xc2...0xdf => {
                s.need = 1;
                s.cp = b & 0x1f;
            },
            0xe0...0xef => {
                s.need = 2;
                s.cp = b & 0x0f;
                if (b == 0xe0) s.lo = 0xa0; // overlong
                if (b == 0xed) s.hi = 0x9f; // surrogates
            },
            0xf0...0xf4 => {
                s.need = 3;
                s.cp = b & 0x07;
                if (b == 0xf0) s.lo = 0x90; // overlong
                if (b == 0xf4) s.hi = 0x8f; // past U+10FFFF
            },
            else => {
                out[0] = 0xfffd;
                return 1;
            },
        }
        return 0;
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn streamAll(bytes: []const u8, out: []u21) []u21 {
    var s: Stream = .{};
    var n: usize = 0;
    for (bytes) |b| {
        var o: [2]u21 = undefined;
        const k = s.feed(b, &o);
        for (o[0..k]) |cp| {
            out[n] = cp;
            n += 1;
        }
    }
    return out[0..n];
}

test "grapheme: the stream decoder, split sequences and malformed bytes" {
    var buf: [32]u21 = undefined;
    try testing.expectEqualSlices(u21, &.{ 'a', 0xe9, 0xd55c, 0x1f600 }, streamAll("a\xc3\xa9\xed\x95\x9c\xf0\x9f\x98\x80", &buf));
    // Split across writes: the state carries the half-read sequence.
    var s: Stream = .{};
    var o: [2]u21 = undefined;
    try testing.expectEqual(@as(usize, 0), s.feed(0xed, &o));
    try testing.expect(s.pending());
    try testing.expectEqual(@as(usize, 0), s.feed(0x95, &o));
    try testing.expectEqual(@as(usize, 1), s.feed(0x9c, &o));
    try testing.expectEqual(@as(u21, 0xd55c), o[0]);
    // A stray continuation byte, an overlong, a surrogate, past U+10FFFF.
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 'x' }, streamAll("\x80x", &buf));
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 0xfffd, 'x' }, streamAll("\xc0\xafx", &buf));
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 0xfffd, 0xfffd, 'x' }, streamAll("\xe0\x80\xafx", &buf));
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 0xfffd, 0xfffd, 'x' }, streamAll("\xed\xa0\x80x", &buf));
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 0xfffd, 0xfffd, 0xfffd }, streamAll("\xf4\x90\x80\x80", &buf));
    // Cut short: the byte that cannot continue is read afresh, never lost.
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 'a' }, streamAll("\xe2\x82a", &buf));
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 0x1b, '[' }, streamAll("\xc3\x1b[", &buf));
    try testing.expectEqualSlices(u21, &.{ 0xfffd, 0xe9 }, streamAll("\xe2\xc3\xa9", &buf));
    try testing.expectEqualSlices(u21, &.{0xfffd}, streamAll("\xff", &buf));
}

test "grapheme: widths of code points and clusters" {
    try testing.expectEqual(@as(u2, 1), cpWidth('a'));
    try testing.expectEqual(@as(u2, 1), cpWidth(0xe9)); // é
    try testing.expectEqual(@as(u2, 0), cpWidth(0x301)); // combining acute
    try testing.expectEqual(@as(u2, 2), cpWidth(0x4f60)); // 你
    try testing.expectEqual(@as(u2, 2), cpWidth(0xd55c)); // 한
    try testing.expectEqual(@as(u2, 2), cpWidth(0x1f600)); // 😀
    try testing.expectEqual(@as(u2, 2), cpWidth(0xff21)); // fullwidth A
    try testing.expectEqual(@as(u2, 1), cpWidth(0xff76)); // halfwidth katakana
    try testing.expectEqual(@as(u2, 1), cpWidth(0x3b1)); // α: ambiguous is 1
    try testing.expectEqual(@as(u2, 1), cpWidth(0x263a)); // ☺ text presentation
    try testing.expectEqual(@as(u2, 0), cpWidth(0x200d)); // ZWJ
    try testing.expectEqual(@as(u2, 0), cpWidth(0x07)); // a control
    try testing.expectEqual(@as(usize, 1), width("e\xcc\x81")); // e + acute
    try testing.expectEqual(@as(usize, 2), width("\xe2\x98\xba\xef\xb8\x8f")); // ☺ + VS16
    try testing.expectEqual(@as(usize, 2), width("\xf0\x9f\x87\xb0\xf0\x9f\x87\xb7")); // 🇰🇷 one flag
    try testing.expectEqual(@as(usize, 2), width("\xf0\x9f\x91\xa8\xe2\x80\x8d\xf0\x9f\x91\xa9\xe2\x80\x8d\xf0\x9f\x91\xa7")); // family
    try testing.expectEqual(@as(usize, 2), width("\xe1\x84\x92\xe1\x85\xa1\xe1\x86\xab")); // 한 as jamo L V T
    try testing.expectEqual(@as(usize, 1), width("\xe0\xa4\x95\xe0\xa5\x8d\xe0\xa4\xb7")); // क्ष one conjunct
    try testing.expectEqual(@as(usize, 3), width("\xe0\xa4\xa8\xe0\xa4\xae\xe0\xa4\xb8\xe0\xa5\x8d\xe0\xa4\xa4\xe0\xa5\x87")); // नमस्ते: न म स्ते
    try testing.expectEqual(@as(usize, 12), width("ab \xed\x95\x9c\xea\xb5\xad \xe4\xbd\xa0 e\xcc\x81"));
    try testing.expectEqual(@as(usize, 1), width("\xcc\x81")); // a mark alone
    try testing.expectEqual(@as(usize, 2), width("\xff\xfe")); // two malformed bytes, two U+FFFD
}

test "grapheme: moving by cluster" {
    const s = "a\xe1\x84\x92\xe1\x85\xa1e\xcc\x81\xf0\x9f\x87\xb0\xf0\x9f\x87\xb7z";
    // a | 하(jamo) | é | 🇰🇷 | z
    try testing.expectEqual(@as(usize, 1), next(s, 0).len);
    try testing.expectEqual(@as(usize, 6), next(s, 1).len);
    try testing.expectEqual(@as(usize, 3), next(s, 7).len);
    try testing.expectEqual(@as(usize, 8), next(s, 10).len);
    try testing.expectEqual(@as(usize, 10), prevStart(s, 18));
    try testing.expectEqual(@as(usize, 7), prevStart(s, 10));
    try testing.expectEqual(@as(usize, 1), prevStart(s, 7));
    try testing.expectEqual(@as(usize, 0), prevStart(s, 1));
    try testing.expectEqual(@as(usize, 10), snapForward(s, 8));
    try testing.expectEqual(@as(usize, 7), snapBack(s, 8));
    try testing.expectEqualStrings("a\xe1\x84\x92\xe1\x85\xa1", prefixFitting(s, 3));
    try testing.expectEqualStrings("a", prefixFitting(s, 2));
}

test "grapheme: GraphemeBreakTest.txt" {
    const a = testing.allocator;
    const text = blk: {
        for ([_][]const u8{ "/usr/share/unicode-data/auxiliary", "tools/testdata/ucd/auxiliary" }) |dir| {
            const path = try std.fmt.allocPrint(a, "{s}/GraphemeBreakTest.txt", .{dir});
            defer a.free(path);
            if (std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(4 << 20))) |t| break :blk t else |_| {}
        }
        std.debug.print("grapheme: GraphemeBreakTest.txt not found in /usr/share/unicode-data/auxiliary or tools/testdata/ucd/auxiliary; skipped\n", .{});
        return error.SkipZigTest;
    };
    defer a.free(text);
    var total: usize = 0;
    var passed: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        // ÷ 0020 × 0308 ÷ 0020 ÷ : the bytes, and where clusters start.
        var bytes: [128]u8 = undefined;
        var n: usize = 0;
        var want: [32]usize = undefined;
        var nw: usize = 0;
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        while (it.next()) |tok| {
            if (std.mem.eql(u8, tok, "\u{f7}")) {
                want[nw] = n;
                nw += 1;
            } else if (!std.mem.eql(u8, tok, "\u{d7}")) {
                const cp = try std.fmt.parseInt(u21, tok, 16);
                n += try std.unicode.utf8Encode(cp, bytes[n..]);
            }
        }
        total += 1;
        // The string walk, and the stream (a Breaker fed code points).
        var got: [32]usize = undefined;
        var ng: usize = 0;
        var i: usize = 0;
        while (i < n) {
            got[ng] = i;
            ng += 1;
            i += next(bytes[0..n], i).len;
        }
        got[ng] = n;
        ng += 1;
        var br: Breaker = .{};
        var ok = std.mem.eql(usize, got[0..ng], want[0..nw]);
        var k: usize = 0;
        var wi: usize = 0;
        while (k < n and ok) {
            const d = decode(bytes[0..n], k);
            const brk = br.feed(d.cp);
            const at_want = wi < nw and want[wi] == k;
            if (at_want) wi += 1;
            if (brk != at_want) ok = false;
            k += d.len;
        }
        if (ok) passed += 1 else std.debug.print("grapheme: disagree: {s}\n", .{raw});
    }
    std.debug.print("grapheme: {d}/{d} of GraphemeBreakTest.txt agree (Unicode {s})\n", .{ passed, total, unicode_version });
    try testing.expectEqual(total, passed);
}
