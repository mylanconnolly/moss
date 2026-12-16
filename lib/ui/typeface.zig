//! Text as the toolkit sees it: a `Typeface` measures and paints strings
//! in a role, and that is all a painter may ask of it. The frame
//! implements one over the font service's glyph runs and its shared
//! atlas; a test implements one over fixed cells (`Fixed`), so a painter
//! runs on the host and its pixels can be asserted.
const std = @import("std");
const Canvas = @import("canvas.zig").Canvas;
const textrun = @import("../textrun.zig");
const Clusters = @import("text.zig").Clusters;
const Visuals = @import("text.zig").Visuals;

/// A text role: the system font's sizes. Values match the wire's
/// FontRole, which the frame maps at its boundary.
pub const Role = enum(u8) { ui = 0, title = 1, mono = 2, display = 3 };

pub const Metrics = struct {
    /// Row-to-row advance.
    line: usize,
    /// Baseline below the row's top.
    ascent: usize,
};

pub const Typeface = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        measure: *const fn (ctx: *anyopaque, role: Role, s: []const u8) usize,
        metrics: *const fn (ctx: *anyopaque, role: Role) Metrics,
        /// Paint `s` with its row's top-left at (x, y_top), blending `fg`
        /// by glyph coverage over what is already on the canvas. `bg` is
        /// for a bitmap fallback that paints whole cells; a coverage
        /// renderer ignores it.
        draw: *const fn (ctx: *anyopaque, canvas: *const Canvas, x: usize, y_top: usize, role: Role, s: []const u8, fg: u32, bg: u32) void,
        /// The cluster stops of `s` (`textrun.Stop`: byte offset and x,
        /// from 0 to s.len) as the text is shaped whole. Null: one stop
        /// per code point at its prefix's width.
        stops: ?*const fn (ctx: *anyopaque, role: Role, s: []const u8, out: []textrun.Stop) []textrun.Stop = null,
        /// `s` as displayed: its clusters left to right, the text one
        /// bidi paragraph whose direction is its first strong character
        /// (`textrun.Visual`; the font service lays it out so). Null:
        /// every cluster left to right, from the stops.
        visual: ?*const fn (ctx: *anyopaque, role: Role, s: []const u8, out: []textrun.Cell) textrun.Visual = null,
    };

    pub fn measure(self: Typeface, role: Role, s: []const u8) usize {
        return self.vtable.measure(self.ctx, role, s);
    }

    /// Where a caret may rest in `s` and at what x, a cluster at a time
    /// (a Devanagari syllable, a base and its marks): `textrun.Stops`
    /// maps x to text and back. `out` holds `s.len + 1` stops at most.
    pub fn stops(self: Typeface, role: Role, s: []const u8, out: []textrun.Stop) textrun.Stops {
        if (self.vtable.stops) |f| return .{ .list = f(self.ctx, role, s, out) };
        const M = struct {
            face: Typeface,
            role: Role,
            fn w(m: @This(), prefix: []const u8) f32 {
                return @floatFromInt(m.face.measure(m.role, prefix));
            }
        };
        return .{ .list = textrun.codePointStops(s, M{ .face = self, .role = role }, M.w, out) };
    }

    /// The editor's view of this face in `role`: its cluster stops, for
    /// a caret that steps a cluster at a time (`text.Clusters`). `self`
    /// must outlive the editor that holds it.
    pub fn clusters(self: *const Typeface) Clusters {
        return .{ .ctx = @ptrCast(@constCast(self)), .stops = clusterStops };
    }
    fn clusterStops(ctx: *anyopaque, s: []const u8, out: []textrun.Stop) []const textrun.Stop {
        const self: *const Typeface = @ptrCast(@alignCast(ctx));
        return self.stops(.ui, s, out).list;
    }
    /// `s` as displayed (`VTable.visual`): what a caret, a click and a
    /// selection on a line of both directions are measured against.
    pub fn visual(self: Typeface, role: Role, s: []const u8, out: []textrun.Cell) textrun.Visual {
        if (self.vtable.visual) |f| return f(self.ctx, role, s, out);
        var st: [257]textrun.Stop = undefined;
        const list = self.stops(role, s[0..@min(s.len, st.len - 1)], &st).list;
        var n: usize = 0;
        var k: usize = 0;
        while (k + 1 < list.len and n < out.len) : (k += 1) {
            out[n] = .{ .start = list[k].at, .end = list[k + 1].at, .x0 = list[k].x, .x1 = list[k + 1].x };
            n += 1;
        }
        return .{ .cells = out[0..n], .len = s.len, .width = if (list.len > 0) list[list.len - 1].x else 0 };
    }

    /// The editor's view of the displayed line in `role` `.ui`
    /// (`text.Visuals`): Left and Right move on screen. `self` must
    /// outlive the editor.
    pub fn visuals(self: *const Typeface) Visuals {
        return .{ .ctx = @ptrCast(@constCast(self)), .line = visualLine };
    }
    fn visualLine(ctx: *anyopaque, s: []const u8, out: []textrun.Cell) textrun.Visual {
        const self: *const Typeface = @ptrCast(@alignCast(ctx));
        return self.visual(.ui, s, out);
    }

    pub fn line(self: Typeface, role: Role) usize {
        return self.vtable.metrics(self.ctx, role).line;
    }
    pub fn ascent(self: Typeface, role: Role) usize {
        return self.vtable.metrics(self.ctx, role).ascent;
    }
    pub fn draw(self: Typeface, canvas: *const Canvas, x: usize, y_top: usize, role: Role, s: []const u8, fg: u32, bg: u32) void {
        self.vtable.draw(self.ctx, canvas, x, y_top, role, s, fg, bg);
    }

    /// Draw `s`, truncated with an ellipsis to fit `maxw` pixels, cut
    /// between clusters (never inside a syllable or between a letter and
    /// its mark) — a list cell in a fixed column. The prefix's width is
    /// its stop on the whole string as shaped, not the prefix shaped
    /// alone.
    pub fn drawTrunc(self: Typeface, canvas: *const Canvas, x: usize, y_top: usize, role: Role, s: []const u8, maxw: usize, fg: u32, bg: u32) void {
        if (self.measure(role, s) <= maxw) return self.draw(canvas, x, y_top, role, s, fg, bg);
        const ell = "…";
        const ellw = self.measure(role, ell);
        var buf: [192]u8 = undefined;
        var st: [buf.len - 8 + 1]textrun.Stop = undefined;
        // At most what the buffer holds, at a code point; where that is
        // short of the end it may be inside a cluster, so its end is no
        // stop to cut at.
        var cut = @min(s.len, buf.len - 8);
        while (cut > 0 and cut < s.len and s[cut] & 0xc0 == 0x80) cut -= 1;
        const head = s[0..cut];
        const stops_ = self.stops(role, head, &st);
        var i = stops_.fit(@floatFromInt(maxw -| ellw));
        if (i == head.len and head.len < s.len) i = stops_.prev(i);
        @memcpy(buf[0..i], s[0..i]);
        @memcpy(buf[i .. i + ell.len], ell);
        self.draw(canvas, x, y_top, role, buf[0 .. i + ell.len], fg, bg);
    }
};

pub fn utf8Len(b: u8) usize {
    return if (b < 0x80) 1 else if (b >> 5 == 0b110) 2 else if (b >> 4 == 0b1110) 3 else if (b >> 3 == 0b11110) 4 else 1;
}

/// The test typeface: every code point is a `cell_w`×`cell_h` cell whose
/// glyph is a solid block inset by one pixel, so a test can find ink
/// where a label was painted and nothing where it was not. Roles differ
/// only in cell height, so a title measures taller than body text.
pub const Fixed = struct {
    cell_w: usize = 8,
    cell_h: usize = 16,

    pub fn face(self: *Fixed) Typeface {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }
    const vtable: Typeface.VTable = .{ .measure = measure, .metrics = metrics, .draw = draw };

    fn count(s: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) : (i += utf8Len(s[i])) n += 1;
        return n;
    }
    fn cellH(self: *const Fixed, role: Role) usize {
        return switch (role) {
            .title => self.cell_h + self.cell_h / 2,
            .display => 2 * self.cell_h,
            else => self.cell_h,
        };
    }
    fn measure(ctx: *anyopaque, role: Role, s: []const u8) usize {
        const self: *Fixed = @ptrCast(@alignCast(ctx));
        _ = role;
        return count(s) * self.cell_w;
    }
    fn metrics(ctx: *anyopaque, role: Role) Metrics {
        const self: *Fixed = @ptrCast(@alignCast(ctx));
        const h = self.cellH(role);
        return .{ .line = h, .ascent = h * 3 / 4 };
    }
    fn draw(ctx: *anyopaque, canvas: *const Canvas, x: usize, y_top: usize, role: Role, s: []const u8, fg: u32, bg: u32) void {
        _ = bg;
        const self: *Fixed = @ptrCast(@alignCast(ctx));
        const h = self.cellH(role);
        var cx = x;
        var i: usize = 0;
        while (i < s.len) : (i += utf8Len(s[i])) {
            if (s[i] != ' ') canvas.fillRect(cx + 1, y_top + 1, self.cell_w -| 2, h -| 2, fg);
            cx += self.cell_w;
        }
    }
};

/// One glyph of a run laid out ahead of time: where its coverage sits in
/// an 8-bit atlas, and where it lands from the pen origin and the
/// baseline (`top` negative above it). The font service's run in the
/// toolkit's own terms; the frame converts at its boundary.
pub const Glyph = struct { pen_x: i32, atlas_x: u16, atlas_y: u16, w: u16, h: u16, left: i16, top: i16 };

/// A face over runs laid out ahead of time: each string a painter will
/// ask for is recorded once (its glyphs, its width), with the metrics of
/// the roles they are in and a coverage atlas that does not change under
/// them. Painting then needs nothing but memory — the compositor's keep
/// question is drawn this way, so a font service that stops answering
/// after the question was laid out cannot take the question down. A
/// string that was not recorded measures 0 and paints nothing; the
/// painter is run over what was recorded, and nothing else.
pub const Recorded = struct {
    pub const max_runs = 32;
    pub const max_glyphs = 1024;
    pub const max_text = 1024;

    atlas: [*]const u8 = undefined,
    atlas_w: usize = 0,
    atlas_h: usize = 0,
    metrics: [4]Metrics = @splat(.{ .line = 0, .ascent = 0 }),
    runs: [max_runs]Run = undefined,
    nruns: usize = 0,
    glyphs: [max_glyphs]Glyph = undefined,
    nglyphs: usize = 0,
    text: [max_text]u8 = undefined,
    ntext: usize = 0,

    const Run = struct { role: Role, text_off: usize, text_len: usize, glyph_off: usize, glyph_len: usize, width: usize };

    pub fn init(atlas: [*]const u8, atlas_w: usize, atlas_h: usize) Recorded {
        return .{ .atlas = atlas, .atlas_w = atlas_w, .atlas_h = atlas_h };
    }

    pub fn face(self: *Recorded) Typeface {
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }
    const vtable: Typeface.VTable = .{ .measure = measure, .metrics = metricsOf, .draw = draw };

    pub fn setMetrics(self: *Recorded, role: Role, m: Metrics) void {
        self.metrics[@intFromEnum(role)] = m;
    }

    /// Record `s` in `role` as laid out (`glyphs`, `width`). False when
    /// it does not fit or a glyph reaches outside the atlas: a run from
    /// another program is checked here, before anything blits it.
    pub fn add(self: *Recorded, role: Role, s: []const u8, glyphs: []const Glyph, width: usize) bool {
        if (self.nruns == max_runs or self.ntext + s.len > max_text or self.nglyphs + glyphs.len > max_glyphs) return false;
        for (glyphs) |g| {
            if (@as(usize, g.atlas_x) + g.w > self.atlas_w or @as(usize, g.atlas_y) + g.h > self.atlas_h) return false;
        }
        @memcpy(self.text[self.ntext..][0..s.len], s);
        @memcpy(self.glyphs[self.nglyphs..][0..glyphs.len], glyphs);
        self.runs[self.nruns] = .{ .role = role, .text_off = self.ntext, .text_len = s.len, .glyph_off = self.nglyphs, .glyph_len = glyphs.len, .width = width };
        self.nruns += 1;
        self.ntext += s.len;
        self.nglyphs += glyphs.len;
        return true;
    }

    fn find(self: *const Recorded, role: Role, s: []const u8) ?*const Run {
        for (self.runs[0..self.nruns]) |*r| {
            if (r.role == role and std.mem.eql(u8, self.text[r.text_off..][0..r.text_len], s)) return r;
        }
        return null;
    }
    fn measure(ctx: *anyopaque, role: Role, s: []const u8) usize {
        const self: *const Recorded = @ptrCast(@alignCast(ctx));
        return if (self.find(role, s)) |r| r.width else 0;
    }
    fn metricsOf(ctx: *anyopaque, role: Role) Metrics {
        const self: *const Recorded = @ptrCast(@alignCast(ctx));
        return self.metrics[@intFromEnum(role)];
    }
    fn draw(ctx: *anyopaque, canvas: *const Canvas, x: usize, y_top: usize, role: Role, s: []const u8, fg: u32, bg: u32) void {
        _ = bg;
        const self: *const Recorded = @ptrCast(@alignCast(ctx));
        const run = self.find(role, s) orelse return;
        const by: i64 = @intCast(y_top + self.metrics[@intFromEnum(role)].ascent);
        for (self.glyphs[run.glyph_off..][0..run.glyph_len]) |g| {
            for (0..g.h) |r| {
                const arow = (@as(usize, g.atlas_y) + r) * self.atlas_w + g.atlas_x;
                for (0..g.w) |c| {
                    const cov = self.atlas[arow + c];
                    if (cov == 0) continue;
                    const dx = @as(i64, @intCast(x)) + g.pen_x + g.left + @as(i64, @intCast(c));
                    const dy = by + g.top + @as(i64, @intCast(r));
                    if (dx < 0 or dy < 0) continue;
                    canvas.blend(@intCast(dx), @intCast(dy), fg, cov);
                }
            }
        }
    }
};

test "a recorded face paints what was laid out and nothing else" {
    // A 4x2 atlas: one 2x2 glyph of full coverage at (1, 0).
    const atlas = [_]u8{ 0, 255, 255, 0, 0, 255, 255, 0 };
    var rec = Recorded.init(&atlas, 4, 2);
    rec.setMetrics(.ui, .{ .line = 10, .ascent = 6 });
    const run = [_]Glyph{
        .{ .pen_x = 0, .atlas_x = 1, .atlas_y = 0, .w = 2, .h = 2, .left = 0, .top = -2 },
        .{ .pen_x = 5, .atlas_x = 1, .atlas_y = 0, .w = 2, .h = 2, .left = 1, .top = -2 },
    };
    try std.testing.expect(rec.add(.ui, "ab", &run, 9));
    // A glyph reaching past the atlas is refused, not blitted later.
    try std.testing.expect(!rec.add(.ui, "x", &[_]Glyph{.{ .pen_x = 0, .atlas_x = 3, .atlas_y = 0, .w = 2, .h = 1, .left = 0, .top = 0 }}, 4));
    const face = rec.face();
    try std.testing.expectEqual(@as(usize, 9), face.measure(.ui, "ab"));
    try std.testing.expectEqual(@as(usize, 0), face.measure(.ui, "abc")); // never laid out
    try std.testing.expectEqual(@as(usize, 0), face.measure(.title, "ab")); // another role
    try std.testing.expectEqual(@as(usize, 10), face.line(.ui));
    var buf: [16 * 12]u32 = @splat(0);
    const c = Canvas.init(&buf, 16, 12);
    face.draw(&c, 2, 1, .ui, "ab", 0xff, 0);
    // Baseline at 1 + 6 = 7; each glyph's rows are 5 and 6.
    try std.testing.expectEqual(@as(u32, 0xff), c.at(2, 5));
    try std.testing.expectEqual(@as(u32, 0xff), c.at(3, 6));
    try std.testing.expectEqual(@as(u32, 0), c.at(4, 5));
    try std.testing.expectEqual(@as(u32, 0xff), c.at(8, 5)); // 2 + 5 + 1
    try std.testing.expectEqual(@as(u32, 0), c.at(2, 7));
    face.draw(&c, 0, 0, .ui, "zz", 0xee, 0); // unknown: nothing
    for (buf) |p| try std.testing.expect(p != 0xee);
}

test "the fixed face measures code points, not bytes, and paints ink per glyph" {
    var fixed: Fixed = .{};
    const face = fixed.face();
    try std.testing.expectEqual(@as(usize, 24), face.measure(.ui, "héy"));
    try std.testing.expectEqual(@as(usize, 16), face.line(.ui));
    try std.testing.expect(face.line(.title) > face.line(.ui));
    var buf: [40 * 20]u32 = @splat(0);
    const c = Canvas.init(&buf, 40, 20);
    face.draw(&c, 0, 0, .ui, "a b", 0xff, 0);
    try std.testing.expectEqual(@as(u32, 0xff), c.at(3, 5)); // 'a'
    try std.testing.expectEqual(@as(u32, 0), c.at(11, 5)); // the space
    try std.testing.expectEqual(@as(u32, 0xff), c.at(19, 5)); // 'b'
    try std.testing.expectEqual(@as(u32, 0), c.at(0, 5)); // the inset edge
}

test "truncation keeps whole characters and always fits" {
    var fixed: Fixed = .{};
    const face = fixed.face();
    var buf: [64 * 16]u32 = @splat(0);
    const c = Canvas.init(&buf, 64, 16);
    // 6 cells fit in 48px; "abcdé" + "…" is 6 cells, so "abcdéfg" becomes "abcd…" or "abcdé…" but never a split é.
    face.drawTrunc(&c, 0, 0, .ui, "abcdéfg", 48, 0xff, 0);
    try std.testing.expectEqual(@as(u32, 0xff), c.at(3, 5)); // first glyph painted
    try std.testing.expectEqual(@as(u32, 0), c.at(51, 5)); // nothing past the limit
    face.drawTrunc(&c, 0, 0, .ui, "ab", 48, 0xff, 0); // fits: painted whole
    try std.testing.expectEqual(@as(u32, 0xff), c.at(11, 5));
}

test "truncation cuts between clusters, at their widths on the whole string" {
    // The fixed face whose clusters are pairs of non-ASCII code points
    // (a consonant and its sign), each pair one cell wide as a shaper
    // would make it: a cut never lands between the two.
    const Paired = struct {
        fn stops(ctx: *anyopaque, role: Role, s: []const u8, out: []textrun.Stop) []textrun.Stop {
            _ = role;
            const self: *Fixed = @ptrCast(@alignCast(ctx));
            var n: usize = 0;
            var at: usize = 0;
            var x: usize = 0;
            while (n < out.len) {
                out[n] = .{ .at = @intCast(at), .x = @floatFromInt(x) };
                n += 1;
                if (at >= s.len) break;
                const two = s[at] >= 0x80;
                at += utf8Len(s[at]);
                if (two and at < s.len) at += utf8Len(s[at]);
                x += self.cell_w;
            }
            return out[0..n];
        }
        fn draw(ctx: *anyopaque, canvas: *const Canvas, x: usize, y_top: usize, role: Role, s: []const u8, fg: u32, bg: u32) void {
            seen_len = s.len;
            @memcpy(seen[0..s.len], s);
            Fixed.draw(ctx, canvas, x, y_top, role, s, fg, bg);
        }
        fn measure(ctx: *anyopaque, role: Role, s: []const u8) usize {
            var st: [64]textrun.Stop = undefined;
            const l = stops(ctx, role, s, &st);
            return @intFromFloat(l[l.len - 1].x);
        }
        var seen: [64]u8 = undefined;
        var seen_len: usize = 0;
        const vtable: Typeface.VTable = .{ .measure = measure, .metrics = Fixed.metrics, .draw = draw, .stops = stops };
    };
    var fixed: Fixed = .{};
    const face: Typeface = .{ .ctx = @ptrCast(&fixed), .vtable = &Paired.vtable };
    var buf: [64 * 16]u32 = @splat(0);
    const c = Canvas.init(&buf, 64, 16);
    // 28 px less the ellipsis' cell is 20: "कि " (two cells) fits, and
    // the next stop is after मी, never between म and ी.
    face.drawTrunc(&c, 0, 0, .ui, "कि मी री", 28, 0xff, 0);
    try std.testing.expectEqualStrings("कि …", Paired.seen[0..Paired.seen_len]);
    face.drawTrunc(&c, 0, 0, .ui, "किमीरीदी", 24, 0xff, 0);
    try std.testing.expectEqualStrings("किमी…", Paired.seen[0..Paired.seen_len]);
}
