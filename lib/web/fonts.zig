//! Text for layout and paint over real faces: `FaceFonts` is the
//! `layout.Fonts` provider the page domain (and the host's `webshot`)
//! set a page in. The system faces come first — sans, then mono, then
//! any fallbacks — and the `@font-face` faces a page fetched are picked
//! by the family names its styles list. A code point the chosen face
//! lacks is looked for in the others in order, so a script the page's
//! face does not cover still reads; one no face has is a box. Invisible
//! format characters (direction marks, joiners, the soft hyphen) take no
//! room and draw nothing. Glyphs are rasterized by `lib/font` into a
//! bounded cache over a buffer the caller owns.
const std = @import("std");
const font = @import("../font.zig");
const ui = @import("../ui.zig");
const layout = @import("layout.zig");

pub const max_system = 6;
pub const max_web = 8;

/// Rasterizations since the counter was last read: what a paint cost
/// in glyphs it had not seen at that size.
pub var rasterized: usize = 0;
/// How many times the glyph cache was started over (its table or its
/// heap full): each is every glyph on the screen rasterized again.
pub var dropped: usize = 0;

pub const FaceFonts = struct {
    /// Sans first, mono second, then the fallbacks; null where absent.
    system: [max_system]?font.Font = @splat(null),
    /// `@font-face` faces the page fetched, by the family they declare.
    web: [max_web]WebFace = undefined,
    n_web: usize = 0,
    /// Rasterized glyphs by (face, glyph, size): an open-addressed table
    /// — a 512-entry list scanned per glyph drawn was cleared whole once
    /// full, and an article's few sizes of two faces filled it, so every
    /// scroll rasterized again (2026-09-24). Cleared whole only when the
    /// table or the glyph heap is full, which a page rarely reaches.
    cache: [cache_slots]Entry = undefined,
    cache_len: usize = 0,
    glyph_fba: std.heap.FixedBufferAllocator,
    fixed: layout.FixedFonts = .{},
    /// Called once when a web face first draws a glyph (the browser
    /// drill checks a page's text really is set in what it fetched).
    on_web_face_used: ?*const fn (name: []const u8) void = null,

    pub const WebFace = struct { name: [64]u8, name_len: usize, face: font.Font, used: bool = false };
    const Entry = struct { key: u64, glyph: font.Glyph };
    const cache_slots = 4096;
    const cache_fill = cache_slots * 3 / 4;
    const empty_key: u64 = 0;
    const web_base: u8 = max_system;

    pub fn init(glyph_heap: []u8) FaceFonts {
        var self: FaceFonts = .{ .glyph_fba = std.heap.FixedBufferAllocator.init(glyph_heap) };
        self.dropCache();
        return self;
    }

    /// `init` into a pack that already has its home: the struct is
    /// 230 KB (the glyph table), and `init`'s value travels through a
    /// temporary on the caller's stack — the page domain's `umain` held
    /// one for its whole life, which left its parser 190 KB of a 512 KB
    /// stack (2026-10-09).
    pub fn initIn(self: *FaceFonts, glyph_heap: []u8) void {
        self.* = .{ .glyph_fba = std.heap.FixedBufferAllocator.init(glyph_heap) };
        self.dropCache();
    }

    fn cacheKey(idx: u8, gid: u16, size_q: u16) u64 {
        // Never zero (the empty slot): the face index is offset by one.
        return (@as(u64, idx) + 1) << 32 | @as(u64, gid) << 16 | size_q;
    }

    fn cacheSlot(key: u64) usize {
        var h = key *% 0x9e3779b97f4a7c15;
        h ^= h >> 29;
        return @intCast(h & (cache_slots - 1));
    }

    /// A system face at `slot` (0 sans, 1 mono, 2.. fallbacks).
    pub fn setSystem(self: *FaceFonts, slot: usize, face: ?font.Font) void {
        self.system[slot] = face;
        self.dropCache();
    }

    /// Add a fetched face under its family name.
    pub fn addWebFace(self: *FaceFonts, family: []const u8, face: font.Font) bool {
        if (self.n_web == max_web) return false;
        const w = &self.web[self.n_web];
        w.name_len = @min(family.len, w.name.len);
        @memcpy(w.name[0..w.name_len], family[0..w.name_len]);
        w.face = face;
        w.used = false;
        self.n_web += 1;
        return true;
    }

    /// A new page: its web faces go (their bytes went with its arena),
    /// and the glyph cache with them (their indices are reused).
    pub fn forgetWebFaces(self: *FaceFonts) void {
        if (self.n_web == 0) return;
        self.n_web = 0;
        self.dropCache();
    }

    pub fn dropCache(self: *FaceFonts) void {
        dropped += 1;
        for (&self.cache) |*e| e.key = empty_key;
        self.cache_len = 0;
        self.glyph_fba.reset();
    }

    pub fn fonts(self: *FaceFonts) layout.Fonts {
        if (self.primary() == null) return self.fixed.fonts();
        return .{ .ctx = @ptrCast(self), .vtable = &vtable };
    }

    const vtable: layout.Fonts.VTable = .{ .advance = adv, .metrics = met, .draw = draw };

    fn primary(self: *FaceFonts) ?*const font.Font {
        for (&self.system) |*f| if (f.*) |*face| return face;
        return null;
    }

    fn faceAt(self: *FaceFonts, idx: u8) *const font.Font {
        if (idx >= web_base) return &self.web[idx - web_base].face;
        return &self.system[idx].?;
    }

    /// The face the style asks for: the computed family list, first
    /// choice first — a web face by its declared name wins; the generic
    /// families fall to the system ones.
    fn chosen(self: *FaceFonts, f: layout.Font) u8 {
        for (f.families) |fam| {
            for (self.web[0..self.n_web], 0..) |*w, i| {
                if (std.ascii.eqlIgnoreCase(w.name[0..w.name_len], fam)) return web_base + @as(u8, @intCast(i));
            }
            if (std.ascii.eqlIgnoreCase(fam, "monospace") and self.system[1] != null) return 1;
            if (std.ascii.eqlIgnoreCase(fam, "sans-serif") or std.ascii.eqlIgnoreCase(fam, "serif")) break;
        }
        if (f.monospace and self.system[1] != null) return 1;
        for (self.system, 0..) |s, i| if (s != null) return @intCast(i);
        unreachable; // fonts() hands out this vtable only with a face
    }

    const Pick = struct { idx: u8, gid: u16 };

    /// The face and glyph for one code point: the chosen face's, else
    /// the first system face that has it, else the chosen face's box.
    fn pick(self: *FaceFonts, want: u8, cp: u21) Pick {
        const first = self.faceAt(want).glyphIndex(cp);
        if (first != 0 or cp < 0x80) return .{ .idx = want, .gid = first };
        for (&self.system, 0..) |*s, i| if (s.*) |*face| {
            if (i == want) continue;
            const g = face.glyphIndex(cp);
            if (g != 0) return .{ .idx = @intCast(i), .gid = g };
        };
        return .{ .idx = want, .gid = 0 };
    }

    fn scaleOf(face: *const font.Font, size: f64) f64 {
        return size / @as(f64, @floatFromInt(face.units_per_em));
    }

    fn advanceOf(self: *FaceFonts, p: Pick, size: f64) f64 {
        const face = self.faceAt(p.idx);
        return @as(f64, @floatFromInt(face.advance(p.gid))) * scaleOf(face, size);
    }

    /// Bold without a bold face: every face here is a regular one, so a
    /// weight of 600 or more is synthesized — the glyph drawn again this
    /// many pixels to the right, each advance that much wider.
    fn emboldening(f: layout.Font) f64 {
        if (f.weight < 600) return 0;
        return @max(1, @round(f.size / 20));
    }

    fn adv(ctx: *anyopaque, f: layout.Font, text: []const u8) f64 {
        const self: *FaceFonts = @ptrCast(@alignCast(ctx));
        const want = self.chosen(f);
        const bold = emboldening(f);
        var total: f64 = 0;
        var it = CodePoints{ .s = text };
        while (it.next()) |cp| {
            if (invisible(cp)) continue;
            total += self.advanceOf(self.pick(want, cp), f.size) + bold;
        }
        return total;
    }

    fn met(ctx: *anyopaque, f: layout.Font) layout.FontMetrics {
        const self: *FaceFonts = @ptrCast(@alignCast(ctx));
        const face = self.faceAt(self.chosen(f));
        const scale = scaleOf(face, f.size);
        const asc = @as(f64, @floatFromInt(face.ascent)) * scale;
        const desc = -@as(f64, @floatFromInt(face.descent)) * scale;
        return .{ .ascent = @round(@max(asc, f.size * 0.6)), .descent = @round(@max(desc, f.size * 0.15)) };
    }

    fn glyph(self: *FaceFonts, idx: u8, gid: u16, size: f64) ?*const font.Glyph {
        const size_q: u16 = @intFromFloat(@min(65535, @max(0, size * 4)));
        const key = cacheKey(idx, gid, size_q);
        var slot = cacheSlot(key);
        while (self.cache[slot].key != empty_key) : (slot = (slot + 1) & (cache_slots - 1)) {
            if (self.cache[slot].key == key) return &self.cache[slot].glyph;
        }
        // Full: start over. A page rarely uses this many glyph shapes at
        // once; when it does, the miss is a rasterization.
        if (self.cache_len >= cache_fill) {
            self.dropCache();
            slot = cacheSlot(key);
        }
        const face = self.faceAt(idx);
        const g = font.rasterize(face, self.glyph_fba.allocator(), gid, @floatCast(size)) catch |e| switch (e) {
            error.OutOfMemory => blk: {
                self.dropCache();
                slot = cacheSlot(key);
                break :blk font.rasterize(face, self.glyph_fba.allocator(), gid, @floatCast(size)) catch return null;
            },
            else => return null,
        };
        self.cache[slot] = .{ .key = key, .glyph = g };
        self.cache_len += 1;
        rasterized += 1;
        if (idx >= web_base) {
            const w = &self.web[idx - web_base];
            if (!w.used) {
                w.used = true;
                if (self.on_web_face_used) |cb| cb(w.name[0..w.name_len]);
            }
        }
        return &self.cache[slot].glyph;
    }

    fn draw(ctx: *anyopaque, canvas: *const ui.Canvas, f: layout.Font, x: f64, baseline: f64, text: []const u8, color: u32) void {
        const self: *FaceFonts = @ptrCast(@alignCast(ctx));
        if (f.alpha == 0) return;
        const want = self.chosen(f);
        const bold = emboldening(f);
        const smear: usize = @intFromFloat(bold);
        var pen = x;
        var it = CodePoints{ .s = text };
        while (it.next()) |cp| {
            if (invisible(cp)) continue;
            // Past the clip's right edge: the run reads left to right, so
            // nothing after this pen would show (nor needs rasterizing).
            if (pen >= @as(f64, @floatFromInt(canvas.clip_x1))) break;
            const p = self.pick(want, cp);
            if (cp != ' ' and cp != 0xa0) if (self.glyph(p.idx, p.gid, f.size)) |g| {
                // Halves round up, never away from zero: a baseline at
                // -1.5 on the canvas (a line scrolled half out of view)
                // rounded to -2 where the same line at 10.5 rounded to
                // 11, so a glyph stood a row higher once its line crossed
                // the top edge, and a scrolled frame kept the other row
                // (2026-12-15).
                const gx: i64 = @as(i64, @intFromFloat(@floor(pen + 0.5))) + g.left;
                // `top` is the bitmap's top from the baseline, downward
                // (negative above it), as the toolkit reads it.
                const gy: i64 = @as(i64, @intFromFloat(@floor(baseline + 0.5))) + g.top;
                // Wholly outside the clip: not a pixel to blend.
                const off = gy + canvas.offset_y;
                const inside = gx < @as(i64, @intCast(canvas.clip_x1)) and gx + @as(i64, @intCast(g.w + smear)) > @as(i64, @intCast(canvas.clip_x0)) and off < @as(i64, @intCast(canvas.clip_y1)) and off + @as(i64, @intCast(g.h)) > @as(i64, @intCast(canvas.clip_y0));
                for (0..g.h) |row| {
                    if (!inside) break;
                    const y = gy + @as(i64, @intCast(row));
                    if (y < 0) continue;
                    // Emboldened, a pixel takes the most coverage of the
                    // glyph's copies over it (blending each would darken
                    // the edges twice).
                    for (0..g.w + smear) |col| {
                        const xx = gx + @as(i64, @intCast(col));
                        if (xx < 0) continue;
                        var cov: u8 = 0;
                        for (0..smear + 1) |d| {
                            if (col < d or col - d >= g.w) continue;
                            cov = @max(cov, g.cov[row * g.w + col - d]);
                        }
                        canvas.blend(@intCast(xx), @intCast(y), color, if (f.alpha == 255) cov else (@as(u32, cov) * f.alpha + 127) / 255);
                    }
                }
            };
            pen += self.advanceOf(p, f.size) + bold;
        }
    }
};

/// Unicode's default-ignorable format characters a page's text carries
/// for bidi and line breaking: they have no glyph and no width.
pub fn invisible(cp: u21) bool {
    return switch (cp) {
        0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b...0x180f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff0...0xfff8, 0xe0000...0xe0fff => true,
        else => false,
    };
}

const CodePoints = struct {
    s: []const u8,
    i: usize = 0,

    fn next(it: *CodePoints) ?u21 {
        if (it.i >= it.s.len) return null;
        const len = std.unicode.utf8ByteSequenceLength(it.s[it.i]) catch {
            it.i += 1;
            return 0xfffd;
        };
        if (it.i + len > it.s.len) {
            it.i = it.s.len;
            return 0xfffd;
        }
        const cp = std.unicode.utf8Decode(it.s[it.i .. it.i + len]) catch 0xfffd;
        it.i += len;
        return cp;
    }
};

test "fonts: invisible format characters take no room" {
    try std.testing.expect(invisible(0x200e));
    try std.testing.expect(invisible(0xad));
    try std.testing.expect(!invisible('a'));
    try std.testing.expect(!invisible(0x3042));
}

test "fonts: a line half out of the canvas sets its glyphs where it does in view" {
    // A scrolled frame keeps rows painted when the line was in view, and
    // paints a band where the same line is half above the canvas: the
    // glyphs must land on the same document rows either way. A baseline
    // at 10.5 rounded to 11 and one at -1.5 to -2 (half away from zero),
    // so a descender stood a row off once its line crossed the top
    // (the portal's slogan, 2026-12-15).
    const heap = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try std.testing.allocator.create(FaceFonts);
    defer std.testing.allocator.destroy(ff);
    ff.initIn(heap);
    ff.setSystem(0, try font.Font.parse(@embedFile("../tthint/plexmono.ttf")));
    ff.setSystem(1, try font.Font.parse(@embedFile("../tthint/plexmono.ttf")));
    const fs = ff.fonts();
    var a: [40 * 40]u32 = undefined;
    var b: [40 * 40]u32 = undefined;
    const ca = ui.Canvas.init(&a, 40, 40);
    const cb = ui.Canvas.init(&b, 40, 40);
    ca.fillAll(0xffffff);
    cb.fillAll(0xffffff);
    const f: layout.Font = .{ .size = 24 };
    // The same line, scrolled 12 rows further in the second canvas.
    fs.draw(&ca, f, 2.5, 10.5, "gyp", 0);
    fs.draw(&cb, f, 2.5, -1.5, "gyp", 0);
    var inked: usize = 0;
    for (0..28) |r| for (0..40) |x| {
        try std.testing.expectEqual(a[(r + 12) * 40 + x], b[r * 40 + x]);
        if (b[r * 40 + x] != 0xffffff) inked += 1;
    };
    try std.testing.expect(inked > 0);
}
