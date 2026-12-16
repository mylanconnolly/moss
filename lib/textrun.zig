//! Shaping: a run of text in one face, one script and one direction
//! becomes positioned glyphs. This is the one entry point every text
//! path calls (the web engine's `FaceFonts`, the font service's
//! `layout`), so the stages of the world-scripts arc plug in here and
//! nowhere else: the bidirectional algorithm (`lib/bidi.zig`, stage 2)
//! decides each run's direction before it gets here, and an OpenType
//! shaper (GSUB/GPOS, stage 2 for Arabic, stage 3 for the Brahmic
//! scripts) replaces `simple` for the scripts that need one.
//!
//! Today every run takes `simple`: one glyph per code point from the
//! cmap at the font's advance — which is right for the scripts whose
//! `script.need` is `.none` — and a script whose need is not yet met is
//! drawn as boxes (`.notdef`), honestly, rather than wrongly.
//!
//! Units are the face's (font units, `face.units_per_em` to the em):
//! a run shaped once is good at every size, and a caller scales.
const std = @import("std");
const font = @import("font.zig");
const script = @import("script.zig");

pub const Script = script.Script;

pub const Direction = enum(u1) { ltr, rtl };

/// What is shaped: a run the caller itemized (one script, one face,
/// one direction — the bidi level's parity).
pub const Run = struct {
    /// UTF-8, logical order. Default-ignorable code points (ZWJ, ZWNJ,
    /// the direction marks, variation selectors) stay in it: a shaper
    /// reads them; none of them is drawn.
    text: []const u8,
    script: Script,
    direction: Direction = .ltr,
    /// A BCP 47 language subtag, lowercase ("ur", "pa"), or "" — picks
    /// an OpenType language system where a face has one.
    lang: []const u8 = "",
};

/// One positioned glyph. Offsets move the glyph from its pen position
/// without moving the pen; the advance moves the pen.
pub const Glyph = struct {
    /// The glyph's index in the run's face (0 = .notdef, a box).
    id: u16,
    /// The byte offset in `Run.text` of the first code point of the
    /// cluster this glyph belongs to. Glyphs of one cluster share it;
    /// a cluster is the unit a caret steps over and a line never breaks
    /// inside. In visual order the clusters rise (ltr) or fall (rtl).
    cluster: u32,
    x_advance: i32,
    y_advance: i32 = 0,
    x_offset: i32 = 0,
    y_offset: i32 = 0,
};

pub const Error = error{
    /// `out` cannot hold the run's glyphs: shape a shorter run (break
    /// it after a space) or pass a larger buffer.
    NoRoom,
};

/// Shape `run` in `face` into `out`, glyphs in visual order (for a
/// right-to-left run the first glyph is the run's last cluster).
/// `out.len >= run.text.len` is always enough for `simple`; a shaper
/// may need more (a split vowel sign is two glyphs for one code point).
pub fn shape(face: *const font.Font, run: Run, out: []Glyph) Error![]Glyph {
    // Stage 2 and 3 dispatch here: `.bidi` scripts to the Arabic and
    // Hebrew shaping, `.shaper` scripts to the OpenType engine, once
    // `script.met` lists their need.
    if (!script.renders(run.script)) return boxes(face, run, out);
    return simple(face, run, out);
}

/// One glyph per code point from the cmap, each at the font's advance,
/// in logical order reversed for a right-to-left run. Default-ignorable
/// code points take no glyph (they shape nothing here).
pub fn simple(face: *const font.Font, run: Run, out: []Glyph) Error![]Glyph {
    var n: usize = 0;
    var at: usize = 0;
    while (at < run.text.len) {
        const d = script.decode(run.text, at);
        defer at += d.len;
        if (invisible(d.cp)) continue;
        if (n == out.len) return error.NoRoom;
        const gid = face.glyphIndex(d.cp);
        out[n] = .{ .id = gid, .cluster = @intCast(at), .x_advance = face.advance(gid) };
        n += 1;
    }
    if (run.direction == .rtl) std.mem.reverse(Glyph, out[0..n]);
    return out[0..n];
}

/// Every visible code point a box: the face's .notdef at its advance.
fn boxes(face: *const font.Font, run: Run, out: []Glyph) Error![]Glyph {
    var n: usize = 0;
    var at: usize = 0;
    while (at < run.text.len) {
        const d = script.decode(run.text, at);
        defer at += d.len;
        if (invisible(d.cp)) continue;
        if (n == out.len) return error.NoRoom;
        // A space is a space in any script: only letters become boxes.
        const sp = d.cp == ' ' or d.cp == 0xa0;
        const gid: u16 = if (sp) face.glyphIndex(d.cp) else 0;
        out[n] = .{ .id = gid, .cluster = @intCast(at), .x_advance = face.advance(gid) };
        n += 1;
    }
    if (run.direction == .rtl) std.mem.reverse(Glyph, out[0..n]);
    return out[0..n];
}

/// Unicode's default-ignorable format characters a text carries for
/// bidi, joining and line breaking: they have no glyph and no width.
pub fn invisible(cp: u21) bool {
    return switch (cp) {
        0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b...0x180f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff0...0xfff8, 0xe0000...0xe0fff => true,
        else => false,
    };
}

// ------------------------------------------------------------ segments

/// One stretch of a text set in one face: bytes [start, end), with the
/// script it was itemized as and the face's index in the caller's set.
pub const Segment = struct { start: usize, end: usize, script: Script, face: u8 };

/// Splits a text into `Segment`s: script runs (`script.Itemizer`), each
/// cut where the face that has the next code point changes. `Picker`
/// is the caller's face set: `fn pick(ctx, cp, run_script) u8`, the
/// face for one code point in a run of that script. A combining mark
/// (or any code point) the current face has stays in its segment, so a
/// base and its marks are shaped together. Segments are at most
/// `max_len` bytes, cut after a space where there is one, so a caller's
/// fixed glyph buffer of `max_len` entries always suffices for `simple`.
pub fn Segmenter(comptime Ctx: type, comptime pick: fn (Ctx, u21, Script) u8, comptime has: fn (Ctx, u8, u21) bool) type {
    return struct {
        const Self = @This();
        ctx: Ctx,
        items: script.Itemizer,
        item: ?script.Item = null,
        at: usize = 0,
        max_len: usize = 256,

        pub fn init(ctx: Ctx, text: []const u8) Self {
            return .{ .ctx = ctx, .items = .{ .text = text } };
        }

        pub fn next(self: *Self) ?Segment {
            const text = self.items.text;
            if (self.item == null or self.at >= self.item.?.end) {
                self.item = self.items.next() orelse return null;
                self.at = self.item.?.start;
            }
            const item = self.item.?;
            const start = self.at;
            var face: ?u8 = null;
            var at = start;
            var last_space: usize = 0;
            var capped = false;
            while (at < item.end) {
                const d = script.decode(text, at);
                if (at + d.len - start > self.max_len) {
                    capped = true;
                    break;
                }
                if (!invisible(d.cp)) {
                    if (face) |f| {
                        if (!has(self.ctx, f, d.cp)) {
                            const p = pick(self.ctx, d.cp, item.script);
                            if (p != f) break;
                        }
                    } else face = pick(self.ctx, d.cp, item.script);
                }
                at += d.len;
                if (d.cp == ' ') last_space = at;
            }
            // Cut at the length cap: after the last space when there was
            // one (a shaper's clusters never span a space).
            if (capped and last_space > start) at = last_space;
            if (at == start) at += script.decode(text, at).len; // never stall
            self.at = at;
            return .{ .start = start, .end = at, .script = item.script, .face = face orelse pick(self.ctx, ' ', item.script) };
        }
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn plexMono() !font.Font {
    return font.Font.parse(@embedFile("tthint/plexmono.ttf"));
}

test "shape: simple is one glyph per code point at the font's advance, clusters at bytes" {
    const face = try plexMono();
    var buf: [16]Glyph = undefined;
    const g = try shape(&face, .{ .text = "a\u{200d}é b", .script = .latin }, &buf);
    try testing.expectEqual(@as(usize, 4), g.len); // the joiner takes no glyph
    try testing.expectEqual(@as(u32, 0), g[0].cluster);
    try testing.expectEqual(@as(u32, 4), g[1].cluster); // after a (1) + ZWJ (3)
    try testing.expectEqual(@as(u32, 6), g[2].cluster);
    try testing.expectEqual(@as(u32, 7), g[3].cluster);
    try testing.expect(g[0].id != 0 and g[1].id != 0);
    try testing.expectEqual(@as(i32, face.advance(g[0].id)), g[0].x_advance);
    const r = try shape(&face, .{ .text = "ab", .script = .latin, .direction = .rtl }, &buf);
    try testing.expectEqual(@as(u32, 1), r[0].cluster); // visual order
    try testing.expectError(error.NoRoom, shape(&face, .{ .text = "abc", .script = .latin }, buf[0..2]));
}

test "shape: a script whose need is not met is boxes, its spaces spaces" {
    const face = try plexMono();
    var buf: [16]Glyph = undefined;
    const g = try shape(&face, .{ .text = "\u{5e9} \u{5dc}", .script = .hebrew, .direction = .rtl }, &buf);
    try testing.expectEqual(@as(usize, 3), g.len);
    try testing.expectEqual(@as(u16, 0), g[0].id);
    try testing.expect(g[1].id != 0); // the space
    try testing.expectEqual(@as(u16, 0), g[2].id);
}

const TestFaces = struct {
    // Face 0 has ASCII; face 1 has everything else.
    fn pick(_: void, cp: u21, _: Script) u8 {
        return if (cp < 0x80) 0 else 1;
    }
    fn has(_: void, f: u8, cp: u21) bool {
        return (cp < 0x80) == (f == 0) or (f == 0 and cp == 0x301);
    }
};

test "shape: segments follow the face that has the text, marks stay with their base" {
    const Seg = Segmenter(void, TestFaces.pick, TestFaces.has);
    const text = "ab\u{301}c 한국 x";
    var it = Seg.init({}, text);
    const a = it.next().?;
    try testing.expectEqualStrings("ab\u{301}c ", text[a.start..a.end]);
    try testing.expectEqual(@as(u8, 0), a.face);
    const b = it.next().?;
    try testing.expectEqual(Script.hangul, b.script);
    try testing.expectEqual(@as(u8, 1), b.face);
    try testing.expectEqualStrings("한국", text[b.start..b.end]);
    const c = it.next().?;
    try testing.expectEqual(@as(u8, 0), c.face); // the space after, in the hangul run, then x
    try testing.expectEqualStrings(" ", text[c.start..c.end]);
    const d = it.next().?;
    try testing.expectEqualStrings("x", text[d.start..d.end]);
    try testing.expect(it.next() == null);
    // The cap cuts after a space.
    var capped = Seg.init({}, "aaaa bbbb cccc");
    capped.max_len = 8;
    const e = capped.next().?;
    try testing.expectEqualStrings("aaaa ", "aaaa bbbb cccc"[e.start..e.end]);
}
