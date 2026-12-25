//! Text for layout and paint over real faces: `FaceFonts` is the
//! `layout.Fonts` provider the page domain (and the host's `webshot`)
//! set a page in. The system faces come first — sans, then mono, then
//! any fallbacks — and the `@font-face` faces a page fetched are picked
//! by the family names its styles list, as are the named families
//! (`families.zig`: Arial is Arimo, attached through `family_loader` in
//! the style's real bold or italic face). Text is set in runs
//! (`lib/textrun`): itemized by script, cut where the face that has the
//! next code point changes, and each run shaped in its face. A code
//! point the chosen face lacks is looked for in its script's bundled
//! face (`lib/script`'s `faceFor`, attached through `face_loader` the
//! first time a page needs it), then in the other system faces; one no
//! face has is a box, and so is every letter of a script whose shaping
//! is not built yet (`script.renders`). Invisible format characters
//! (direction marks, joiners, the soft hyphen) take no room and draw
//! nothing. Glyphs are rasterized by `lib/font` into a bounded cache
//! over a buffer the caller owns. A run that needs the OpenType shaper
//! (the Brahmic scripts, Thai, a letter with a combining mark) is shaped
//! by a `textrun.Shaper` made the first time one does, from memory the
//! caller hands over then (`shaper_block`), which also caches shaped
//! runs: layout measures and paint draws the same words again and again.
//! Line metrics are the chosen face's (`metrics`); a fallback face sets
//! its glyphs on the same baseline at the same size, and says how far
//! its own ascent and descent reach (`extent`), which a line of
//! `line-height: normal` grows to hold, as browsers do.
const std = @import("std");
const font = @import("../font.zig");
const ui = @import("../ui.zig");
const script = @import("../script.zig");
const shape = @import("../textrun.zig");
const layout = @import("layout.zig");
const families = @import("families.zig");

pub const max_system = 6;
pub const max_web = 8;

/// Rasterizations since the counter was last read: what a paint cost
/// in glyphs it had not seen at that size.
pub var rasterized: usize = 0;
/// How many times the glyph cache was started over (its table or its
/// heap full): each is every glyph on the screen rasterized again.
pub var dropped: usize = 0;

/// Whether each web face is a real bold (declared 600 or heavier): read
/// where runs are measured and drawn, which have the face's index and no
/// `FaceFonts`. One page's faces at a time, as the indices are.
var web_bold: [max_web]bool = @splat(false);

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
    /// The scripts' own faces (`script.Face`), each attached the first
    /// time a run needs it: `face_loader` hands back the face's bytes
    /// (the page domain asks its host, which maps them read from the
    /// assets tier; `webshot` reads the file), or null for none. A page
    /// in Latin alone never asks, and pays nothing.
    script_faces: [script.Face.count]?font.Font = @splat(null),
    script_asked: [script.Face.count]bool = @splat(false),
    face_loader: ?*const fn (face: script.Face) ?[]const u8 = null,
    /// The named families' faces (`families.Face`: Arimo for Arial, and
    /// the rest), each attached the first time a style asks for that
    /// family in that style: `family_loader` hands back the file's bytes
    /// (the page domain asks its host; `webshot` reads the file), or null
    /// for none — the family is then passed over, as a name a browser
    /// lacks. A page that names none of them never asks.
    family_faces: [families.Face.count]?font.Font = @splat(null),
    family_asked: [families.Face.count]bool = @splat(false),
    family_loader: ?*const fn (face: families.Face) ?[]const u8 = null,
    /// The characters drawn as boxes since the page began: no face had
    /// them, or their script's shaping is not built yet.
    missing: Missing = .{},
    /// Where a run is shaped (a field: 6 KB of `undefined` on the stack
    /// is a 6 KB fill per measure in a safe build, ten times the old
    /// cost of measuring a number).
    /// Twice a segment: a shaped run can have more glyphs than bytes (a
    /// split vowel, a dotted circle).
    shape_buf: [2 * max_seg]shape.Glyph = undefined,
    /// Hands over `len` bytes (8-aligned) for the shaper, once, the first
    /// time a run needs it; null keeps such runs unshaped (`simple`). The
    /// page domain maps fresh memory then, so a page in Latin pays
    /// nothing for the shaper.
    shaper_block: ?*const fn (len: usize) ?[]u8 = null,
    shaper: shape.Shaper = undefined,
    shaper_state: enum { unasked, ready, refused } = .unasked,
    /// The style `chosen` is matching a web face for (`webIndex`).
    want_weight: u16 = 400,
    want_italic: bool = false,
    /// The document whose text is being measured or drawn: its web faces
    /// only are matched by name (`ForDoc` sets it around each call).
    doc: u32 = 0,

    /// `doc`: the document whose sheets declared it (0: the page's own; a
    /// frame's, `script.Page.docs`): a family name is matched only in the
    /// document that declared it (`doc` below), so a frame's face never
    /// sets the page's text, nor the page's a frame's.
    pub const WebFace = struct { name: [64]u8, name_len: usize, face: font.Font, used: bool = false, weight: [2]u16 = .{ 400, 400 }, italic: bool = false, doc: u32 = 0 };
    const Entry = struct { key: u64, glyph: font.Glyph };
    const cache_slots = 4096;
    const cache_fill = cache_slots * 3 / 4;
    const empty_key: u64 = 0;
    const script_base: u8 = max_system;
    const family_base: u8 = max_system + script.Face.count;
    const web_base: u8 = family_base + families.Face.count;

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
        if (self.shaper_state == .ready) self.shaper.clear();
    }

    /// Add a fetched face under its family name.
    pub fn addWebFace(self: *FaceFonts, family: []const u8, face: font.Font) bool {
        return self.addWebFaceAs(family, face, .{ 400, 400 }, false);
    }

    /// Add a fetched face with its `@font-face` weight range and style:
    /// a family's faces are told apart by them (`webIndex`).
    pub fn addWebFaceAs(self: *FaceFonts, family: []const u8, face: font.Font, weight: [2]u16, italic: bool) bool {
        return self.addWebFaceFor(0, family, face, weight, italic);
    }

    /// A fetched face of document `doc` (a frame's: matched only in its
    /// text, `ForDoc`).
    pub fn addWebFaceFor(self: *FaceFonts, doc: u32, family: []const u8, face: font.Font, weight: [2]u16, italic: bool) bool {
        if (self.n_web == max_web) return false;
        const w = &self.web[self.n_web];
        w.name_len = @min(family.len, w.name.len);
        @memcpy(w.name[0..w.name_len], family[0..w.name_len]);
        w.face = face;
        w.used = false;
        w.weight = weight;
        w.italic = italic;
        w.doc = doc;
        web_bold[self.n_web] = weight[0] >= 600;
        self.n_web += 1;
        return true;
    }

    /// The web faces of document `doc` let go (a frame's document went):
    /// the others keep their order, and the glyph cache and the shaper's
    /// runs go (they are keyed by face index, which moved).
    pub fn forgetWebFacesOf(self: *FaceFonts, doc: u32) void {
        var k: usize = 0;
        var gone = false;
        for (0..self.n_web) |i| {
            if (self.web[i].doc == doc) {
                gone = true;
                continue;
            }
            self.web[k] = self.web[i];
            web_bold[k] = web_bold[i];
            k += 1;
        }
        if (!gone) return;
        self.n_web = k;
        self.dropCache();
        if (self.shaper_state == .ready) self.shaper.clear();
    }

    /// Faces document `doc` has.
    pub fn webFacesOf(self: *const FaceFonts, doc: u32) usize {
        var n: usize = 0;
        for (self.web[0..self.n_web]) |w| n += @intFromBool(w.doc == doc);
        return n;
    }

    /// The fonts for one document's text: the same faces and caches, its
    /// own web faces matched by name (`FaceFonts.doc` set around each
    /// call). Kept where the layout that holds it can find it as long as
    /// that layout lives (a frame's view).
    pub const ForDoc = struct {
        ff: *FaceFonts,
        doc: u32,

        pub fn fonts(fd: *ForDoc) layout.Fonts {
            if (fd.ff.primary() == null) return fd.ff.fixed.fonts();
            return .{ .ctx = @ptrCast(fd), .vtable = &doc_vtable };
        }

        const doc_vtable: layout.Fonts.VTable = .{ .advance = dAdv, .metrics = dMet, .draw = dDraw, .stops = dStops, .extent = dExtent };

        fn enter(ctx: *anyopaque) struct { ff: *FaceFonts, was: u32 } {
            const fd: *ForDoc = @ptrCast(@alignCast(ctx));
            const was = fd.ff.doc;
            fd.ff.doc = fd.doc;
            return .{ .ff = fd.ff, .was = was };
        }
        fn dAdv(ctx: *anyopaque, f: layout.Font, text: []const u8) f64 {
            const e = enter(ctx);
            defer e.ff.doc = e.was;
            return adv(@ptrCast(e.ff), f, text);
        }
        fn dMet(ctx: *anyopaque, f: layout.Font) layout.FontMetrics {
            const e = enter(ctx);
            defer e.ff.doc = e.was;
            return met(@ptrCast(e.ff), f);
        }
        fn dDraw(ctx: *anyopaque, canvas: *const ui.Canvas, f: layout.Font, x: f64, baseline: f64, text: []const u8, color: u32) void {
            const e = enter(ctx);
            defer e.ff.doc = e.was;
            draw(@ptrCast(e.ff), canvas, f, x, baseline, text, color);
        }
        fn dStops(ctx: *anyopaque, f: layout.Font, text: []const u8, out: []shape.Stop) []shape.Stop {
            const e = enter(ctx);
            defer e.ff.doc = e.was;
            return stopsOf(@ptrCast(e.ff), f, text, out);
        }
        fn dExtent(ctx: *anyopaque, f: layout.Font, text: []const u8) layout.FontMetrics {
            const e = enter(ctx);
            defer e.ff.doc = e.was;
            return extent(@ptrCast(e.ff), f, text);
        }
    };

    /// A new page: its web faces go (their bytes went with its arena),
    /// and the glyph cache with them (their indices are reused).
    pub fn forgetWebFaces(self: *FaceFonts) void {
        self.missing = .{};
        if (self.n_web == 0) return;
        self.n_web = 0;
        self.dropCache();
        // Shaped runs are keyed by face index, and these indices are
        // the next page's faces.
        if (self.shaper_state == .ready) self.shaper.clear();
    }

    /// The shaper, made on first use (null when the caller gave no
    /// memory for it, or could not).
    fn shaperOf(self: *FaceFonts) ?*shape.Shaper {
        switch (self.shaper_state) {
            .ready => return &self.shaper,
            .refused => return null,
            .unasked => {
                self.shaper_state = .refused;
                const get = self.shaper_block orelse return null;
                const block = get(shape.Shaper.bytesFor(.web)) orelse return null;
                self.shaper = shape.Shaper.init(block, .web);
                self.shaper_state = .ready;
                return &self.shaper;
            },
        }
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

    const vtable: layout.Fonts.VTable = .{ .advance = adv, .metrics = met, .draw = draw, .stops = stopsOf, .extent = extent };

    fn primary(self: *FaceFonts) ?*const font.Font {
        for (&self.system) |*f| if (f.*) |*face| return face;
        return null;
    }

    fn faceAt(self: *FaceFonts, idx: u8) *const font.Font {
        if (idx >= web_base) return &self.web[idx - web_base].face;
        if (idx >= family_base) return &self.family_faces[idx - family_base].?;
        if (idx >= script_base) return &self.script_faces[idx - script_base].?;
        return &self.system[idx].?;
    }

    /// A script's face, attached on its first use (once: a face the
    /// loader has not is not asked for again).
    fn scriptFace(self: *FaceFonts, f: script.Face) ?u8 {
        const i = @intFromEnum(f);
        if (!self.script_asked[i]) {
            self.script_asked[i] = true;
            if (self.face_loader) |load| if (load(f)) |bytes| {
                self.script_faces[i] = font.Font.parse(bytes) catch null;
            };
        }
        return if (self.script_faces[i] != null) script_base + i else null;
    }

    /// A named family's face in a style, attached on its first use (once:
    /// a face the loader has not is not asked for again).
    fn familyFace(self: *FaceFonts, fam: families.Family, st: families.Style) ?u8 {
        const i = (families.Face{ .family = fam, .style = st }).index();
        if (!self.family_asked[i]) {
            self.family_asked[i] = true;
            if (self.family_loader) |load| if (load(.{ .family = fam, .style = st })) |bytes| {
                self.family_faces[i] = font.Font.parse(bytes) catch null;
            };
        }
        return if (self.family_faces[i] != null) family_base + @as(u8, @intCast(i)) else null;
    }

    /// A face index that is a real bold face: no emboldening for it (a
    /// named family's bold, or a web face declared 600 or heavier).
    fn realBold(idx: u8) bool {
        if (idx >= web_base) return web_bold[idx - web_base];
        if (idx < family_base) return false;
        return families.Face.at(idx - family_base).?.style.isBold();
    }

    /// The family's web face that best fits the weight and style asked
    /// for (`want_weight`, `want_italic`, set by `chosen`), by CSS Fonts
    /// 4 §5.2's order: the style first, then a weight in the face's
    /// range, else the nearest on the side §5.2 prefers (lighter below
    /// 400, heavier above 500, up to 500 then lighter in between).
    fn webIndex(self: *FaceFonts, name: []const u8) ?usize {
        var best: ?usize = null;
        var best_score: u32 = std.math.maxInt(u32);
        const want = self.want_weight;
        for (self.web[0..self.n_web], 0..) |*w, i| {
            if (w.doc != self.doc) continue;
            if (!std.ascii.eqlIgnoreCase(w.name[0..w.name_len], name)) continue;
            var score: u32 = if (w.italic == self.want_italic) 0 else 100000;
            const lo = w.weight[0];
            const hi = w.weight[1];
            if (want < lo or want > hi) {
                const lighter = want > hi;
                const dist: u32 = if (lighter) want - hi else lo - want;
                const preferred = if (want < 400) lighter else if (want > 500) !lighter else (!lighter and lo <= 500);
                score += if (preferred) dist else 10000 + dist;
            }
            if (score < best_score) {
                best_score = score;
                best = i;
            }
        }
        return best;
    }

    fn firstSystem(self: *FaceFonts) u8 {
        for (self.system, 0..) |s, i| if (s != null) return @intCast(i);
        unreachable; // fonts() hands out this vtable only with a face
    }

    /// The face the style asks for: the computed family list, first
    /// choice first (`families.resolve`) — a web face by its declared
    /// name wins; a named family (Arial: Arimo) in the style's weight and
    /// slant, if its face can be had, else the list goes on; `serif` is
    /// Tinos; the other generic families and the system UI's names are
    /// the system faces.
    fn chosen(self: *FaceFonts, f: layout.Font) u8 {
        const st = families.Style.of(f.weight, f.italic);
        self.want_weight = @max(1, @min(1000, f.weight));
        self.want_italic = f.italic;
        var skip: [families.Family.count]bool = @splat(false);
        while (true) {
            switch (families.resolve(f.families, self, webIndex, skip)) {
                .web => |i| return web_base + @as(u8, @intCast(i)),
                .family => |fam| {
                    if (self.familyFace(fam, st)) |idx| return idx;
                    skip[@intFromEnum(fam)] = true;
                },
                .generic => |g| switch (g) {
                    .mono => return if (self.system[1] != null) 1 else self.firstSystem(),
                    .sans => return self.firstSystem(),
                    .serif => {
                        if (self.familyFace(.tinos, st)) |idx| return idx;
                        skip[@intFromEnum(families.Family.tinos)] = true;
                    },
                },
                .none => {
                    if (f.monospace and self.system[1] != null) return 1;
                    return self.firstSystem();
                },
            }
        }
    }

    /// The face for one code point in a run of `run` script, in a text of
    /// language `lang`: the chosen face's, else the face the language
    /// prefers for the script (Nastaliq for Urdu: `script.faceForLang`),
    /// else the script's own face, else the code point's own script's,
    /// else the first system face that has it, else the chosen face (its
    /// box). The letters of a script not drawn yet stay in the chosen
    /// face: `shape` makes them boxes, and no face is attached for them.
    fn pickFace(self: *FaceFonts, want: u8, cp: u21, run: script.Script, lang: []const u8) u8 {
        if (!script.renders(run)) return want;
        if (cp < 0x80 or self.faceAt(want).glyphIndex(cp) != 0) return want;
        const own = script.of(cp);
        const cands = [_]?script.Face{ script.faceForLang(run, lang), script.faceFor(run), script.faceFor(own) };
        for (cands) |c| if (c) |f| {
            // Han and kana: the packed fallback face, a system one.
            if (f == .han) continue;
            if (self.scriptFace(f)) |idx| if (self.faceAt(idx).glyphIndex(cp) != 0) return idx;
        };
        for (&self.system, 0..) |*s, i| if (s.*) |*face| {
            if (i == want) continue;
            if (face.glyphIndex(cp) != 0) return @intCast(i);
        };
        return want;
    }

    const Pick = struct { self: *FaceFonts, want: u8, lang: []const u8 = "" };
    fn segPick(p: Pick, cp: u21, run: script.Script) u8 {
        return p.self.pickFace(p.want, cp, run, p.lang);
    }
    fn segHas(p: Pick, idx: u8, cp: u21) bool {
        // ASCII is always the asked-for face's (`pickFace`).
        if (cp < 0x80 and idx == p.want) return true;
        return p.self.faceAt(idx).glyphIndex(cp) != 0;
    }
    const Segments = shape.Segmenter(Pick, segPick, segHas);
    const max_seg = 256;

    /// Each run of `text` shaped in its face: `each(ctx, face index,
    /// face, glyphs, the run's first byte in text)` in order, until it
    /// says stop. A glyph that is a box (id 0) is counted as missing, by
    /// the code point it stands for.
    fn runs(self: *FaceFonts, want: u8, lang: []const u8, text: []const u8, ctx: anytype, comptime each: fn (@TypeOf(ctx), u8, *const font.Font, []const shape.Glyph, usize) bool) void {
        return self.runsDir(want, lang, false, text, ctx, each);
    }

    /// `runs` in a direction: a right-to-left text's segments are handed
    /// over right to left (the last first), each shaped right to left, so
    /// `each` always sees glyphs in visual order from the left.
    fn runsDir(self: *FaceFonts, want: u8, lang: []const u8, rtl: bool, text: []const u8, ctx: anytype, comptime each: fn (@TypeOf(ctx), u8, *const font.Font, []const shape.Glyph, usize) bool) void {
        if (rtl) {
            var segs = Segments.init(.{ .self = self, .want = want, .lang = lang }, text);
            segs.max_len = max_seg;
            _ = self.rtlSegments(&segs, lang, ctx, each);
            return;
        }
        const buf = &self.shape_buf;
        // ASCII, the most of what a page measures (a churning page lays
        // out a thousand numbers two hundred times): one run in the
        // asked-for face, as segmenting would make it, without asking.
        if (isAscii(text)) {
            const face = self.faceAt(want);
            var at: usize = 0;
            while (at < text.len) {
                const end = @min(text.len, at + max_seg);
                const glyphs = shape.simple(face, .{ .text = text[at..end], .script = .latin }, buf);
                for (glyphs) |g| if (g.glyph_id == 0) self.missing.note(text[at + g.cluster], .latin);
                if (!each(ctx, want, face, glyphs, at)) return;
                at = end;
            }
            return;
        }
        var segs = Segments.init(.{ .self = self, .want = want, .lang = lang }, text);
        segs.max_len = max_seg;
        while (segs.next()) |seg| {
            const face = self.faceAt(seg.face);
            const sub = text[seg.start..seg.end];
            const run: shape.Run = .{ .text = sub, .script = seg.script, .lang = lang };
            const sh = if (script.renders(seg.script) and shape.needsShaper(seg.script, sub)) self.shaperOf() else null;
            const glyphs = shape.shape(sh, face, seg.face, run, buf);
            for (glyphs) |g| if (g.glyph_id == 0) self.missing.note(script.decode(sub, g.cluster).cp, seg.script);
            if (!each(ctx, seg.face, face, glyphs, seg.start)) return;
        }
    }

    /// Up to 32 segments from `segs`, then (the rest of the text being
    /// further left) the rest first, then these from the last: the right
    /// to left order without a buffer the size of the text.
    fn rtlSegments(self: *FaceFonts, segs: *Segments, lang: []const u8, ctx: anytype, comptime each: fn (@TypeOf(ctx), u8, *const font.Font, []const shape.Glyph, usize) bool) bool {
        var mine: [32]shape.Segment = undefined;
        var n: usize = 0;
        while (n < mine.len) {
            mine[n] = segs.next() orelse break;
            n += 1;
        }
        if (n == mine.len) if (!self.rtlSegments(segs, lang, ctx, each)) return false;
        const text = segs.items.text;
        while (n > 0) {
            n -= 1;
            const seg = mine[n];
            const face = self.faceAt(seg.face);
            const sub = text[seg.start..seg.end];
            const run: shape.Run = .{ .text = sub, .script = seg.script, .direction = .rtl, .lang = lang };
            const sh = if (script.renders(seg.script) and shape.needsShaper(seg.script, sub)) self.shaperOf() else null;
            const glyphs = shape.shape(sh, face, seg.face, run, &self.shape_buf);
            for (glyphs) |g| if (g.glyph_id == 0) self.missing.note(script.decode(sub, g.cluster).cp, seg.script);
            if (!each(ctx, seg.face, face, glyphs, seg.start)) return false;
        }
        return true;
    }

    fn isAscii(text: []const u8) bool {
        for (text) |c| if (c >= 0x80) return false;
        return true;
    }

    fn scaleOf(face: *const font.Font, size: f64) f64 {
        return size / @as(f64, @floatFromInt(face.units_per_em));
    }

    /// Bold without a bold face: a weight of 600 or more set in a regular
    /// face is synthesized — the glyph drawn again this many pixels to
    /// the right, each advance that much wider. A run in a real bold face
    /// (a named family's: `realBold`) is not.
    fn emboldening(f: layout.Font) f64 {
        if (f.weight < 600) return 0;
        return @max(1, @round(f.size / 20));
    }

    const Measure = struct { size: f64, bold: f64, total: f64 = 0 };
    fn measureRun(m: *Measure, idx: u8, face: *const font.Font, glyphs: []const shape.Glyph, _: usize) bool {
        const scale = scaleOf(face, m.size);
        const bold = if (realBold(idx)) 0 else m.bold;
        for (glyphs) |g| {
            m.total += @as(f64, @floatFromInt(g.x_advance)) * scale;
            // Emboldening widens what has width (a mark has none).
            if (g.x_advance != 0) m.total += bold;
        }
        return true;
    }

    fn adv(ctx: *anyopaque, f: layout.Font, text: []const u8) f64 {
        const self: *FaceFonts = @ptrCast(@alignCast(ctx));
        var m: Measure = .{ .size = f.size, .bold = emboldening(f) };
        self.runsDir(self.chosen(f), f.lang, f.rtl, text, &m, measureRun);
        return m.total;
    }

    const StopPen = struct { size: f64, bold: f64, pen: f32 = 0, out: []shape.Stop, n: usize = 0, rtl: bool = false };
    fn stopRun(p: *StopPen, idx: u8, face: *const font.Font, glyphs: []const shape.Glyph, base: usize) bool {
        const f = if (p.rtl) &shape.appendStopsRtl else &shape.appendStops;
        const bold = if (realBold(idx)) 0 else p.bold;
        p.pen = f(glyphs, base, p.pen, @floatCast(scaleOf(face, p.size)), @floatCast(bold), p.out, &p.n);
        return true;
    }

    /// The cluster stops of `text` (`textrun.Stops`): where each cluster
    /// begins along the whole text as shaped, and its end.
    fn stopsOf(ctx: *anyopaque, f: layout.Font, text: []const u8, out: []shape.Stop) []shape.Stop {
        const self: *FaceFonts = @ptrCast(@alignCast(ctx));
        if (out.len < 2) return out[0..0];
        if (f.rtl) return self.stopsRtl(f, text, out);
        // Stop 0 is always {0, 0} (an invisible first code point draws
        // nothing, so no glyph would say so).
        out[0] = .{ .at = 0, .x = 0 };
        var p: StopPen = .{ .size = f.size, .bold = emboldening(f), .out = out[0 .. out.len - 1], .n = 1 };
        self.runs(self.chosen(f), f.lang, text, &p, stopRun);
        out[p.n] = .{ .at = @intCast(text.len), .x = p.pen };
        return out[0 .. p.n + @intFromBool(text.len > 0)];
    }

    /// A right-to-left text's stops: walked from the left (the text's
    /// end, {len, 0}), each cluster's stop its right edge, then put in
    /// logical order — x falls as the offset rises, {0, width} first.
    fn stopsRtl(self: *FaceFonts, f: layout.Font, text: []const u8, out: []shape.Stop) []shape.Stop {
        out[0] = .{ .at = @intCast(text.len), .x = 0 };
        var p: StopPen = .{ .size = f.size, .bold = emboldening(f), .out = out[0 .. out.len - 1], .n = 1, .rtl = true };
        self.runsDir(self.chosen(f), f.lang, true, text, &p, stopRun);
        var n = p.n;
        // Cluster 0's right edge is the width; an invisible first code
        // point has no glyph to say so.
        if (text.len > 0 and (n == 1 or out[n - 1].at != 0)) {
            out[n] = .{ .at = 0, .x = p.pen };
            n += 1;
        }
        if (text.len == 0) n = 1;
        std.mem.reverse(shape.Stop, out[0..n]);
        return out[0..n];
    }

    /// How far the faces `text` is set in reach above and below the
    /// baseline: the chosen face's metrics, or more where a fallback
    /// face's ascent or descent is larger (Myanmar's 1.32 em ascent
    /// beside Plex Sans's 1.025).
    fn extent(ctx: *anyopaque, f: layout.Font, text: []const u8) layout.FontMetrics {
        const self: *FaceFonts = @ptrCast(@alignCast(ctx));
        var m = met(ctx, f);
        if (isAscii(text)) return m;
        const want = self.chosen(f);
        var segs = Segments.init(.{ .self = self, .want = want, .lang = f.lang }, text);
        segs.max_len = max_seg;
        while (segs.next()) |seg| {
            if (seg.face == want) continue;
            const face = self.faceAt(seg.face);
            const scale = scaleOf(face, f.size);
            m.ascent = @max(m.ascent, @round(@as(f64, @floatFromInt(face.ascent)) * scale));
            m.descent = @max(m.descent, @round(-@as(f64, @floatFromInt(face.descent)) * scale));
        }
        return m;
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

    const Pen = struct { self: *FaceFonts, canvas: *const ui.Canvas, f: layout.Font, pen: f64, baseline: f64, color: u32, bold: f64 };

    fn drawRun(p: *Pen, idx: u8, face: *const font.Font, glyphs: []const shape.Glyph, _: usize) bool {
        const canvas = p.canvas;
        const scale = scaleOf(face, p.f.size);
        const bold = if (realBold(idx)) 0 else p.bold;
        const smear: usize = @intFromFloat(bold);
        const space = face.glyphIndex(' ');
        const nbsp = face.glyphIndex(0xa0);
        for (glyphs) |sg| {
            // Past the clip's right edge: the run reads left to right, so
            // nothing after this pen would show (nor needs rasterizing).
            if (p.pen >= @as(f64, @floatFromInt(canvas.clip_x1))) return false;
            const blank = sg.glyph_id != 0 and (sg.glyph_id == space or sg.glyph_id == nbsp);
            if (!blank) if (p.self.glyph(idx, sg.glyph_id, p.f.size)) |g| {
                const ox = @as(f64, @floatFromInt(sg.x_offset)) * scale;
                const oy = @as(f64, @floatFromInt(sg.y_offset)) * scale;
                // Halves round up, never away from zero: a baseline at
                // -1.5 on the canvas (a line scrolled half out of view)
                // rounded to -2 where the same line at 10.5 rounded to
                // 11, so a glyph stood a row higher once its line crossed
                // the top edge, and a scrolled frame kept the other row
                // (2026-12-15).
                const gx: i64 = @as(i64, @intFromFloat(@floor(p.pen + ox + 0.5))) + g.left;
                // `top` is the bitmap's top from the baseline, downward
                // (negative above it), as the toolkit reads it; a glyph's
                // y offset is upward.
                const gy: i64 = @as(i64, @intFromFloat(@floor(p.baseline - oy + 0.5))) + g.top;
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
                        canvas.blend(@intCast(xx), @intCast(y), p.color, if (p.f.alpha == 255) cov else (@as(u32, cov) * p.f.alpha + 127) / 255);
                    }
                }
            };
            p.pen += @as(f64, @floatFromInt(sg.x_advance)) * scale;
            if (sg.x_advance != 0) p.pen += bold;
        }
        return true;
    }

    fn draw(ctx: *anyopaque, canvas: *const ui.Canvas, f: layout.Font, x: f64, baseline: f64, text: []const u8, color: u32) void {
        const self: *FaceFonts = @ptrCast(@alignCast(ctx));
        if (f.alpha == 0) return;
        var p: Pen = .{ .self = self, .canvas = canvas, .f = f, .pen = x, .baseline = baseline, .color = color, .bold = emboldening(f) };
        self.runsDir(self.chosen(f), f.lang, f.rtl, text, &p, drawRun);
    }
};

/// Unicode's default-ignorable format characters: no glyph, no width.
pub const invisible = shape.invisible;

/// The characters a page drew as boxes: each distinct code point once
/// (a bounded set; past it, still counted by script), by script, so a
/// page load can say what it could not show.
pub const Missing = struct {
    seen: [slots]u21 = @splat(0),
    distinct: u32 = 0,
    by_script: [256]u16 = @splat(0),

    const slots = 512;

    pub fn note(m: *Missing, cp: u21, run: script.Script) void {
        if (cp == 0 or cp == ' ' or cp == 0xa0) return;
        var i: usize = (@as(usize, cp) *% 0x9e3779b1) % slots;
        var probes: usize = 0;
        while (m.seen[i] != 0 and probes < slots) : (i = (i + 1) % slots) {
            if (m.seen[i] == cp) return;
            probes += 1;
        }
        if (probes < slots) m.seen[i] = cp;
        m.distinct += 1;
        const own = script.of(cp);
        const s = if (own == .common or own == .inherited) run else own;
        m.by_script[@intFromEnum(s)] +|= 1;
    }

    /// "hebrew 12, arabic 41": the scripts with boxes, most first.
    pub fn scripts(m: *const Missing, out: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(out);
        var done: [256]bool = @splat(false);
        var first = true;
        while (true) {
            var best: ?usize = null;
            for (m.by_script, 0..) |n, i| if (n > 0 and !done[i] and (best == null or n > m.by_script[best.?])) {
                best = i;
            };
            const b = best orelse break;
            done[b] = true;
            w.print("{s}{s} {d}", .{ if (first) "" else ", ", @tagName(@as(script.Script, @enumFromInt(b))), m.by_script[b] }) catch break;
            first = false;
        }
        return w.buffered();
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

// The world-scripts faces, read from assets/fonts as `zig build test`
// runs (from the repository's root).
var test_bytes: [script.Face.count]?[]u8 = @splat(null);
fn testLoader(f: script.Face) ?[]const u8 {
    const i = @intFromEnum(f);
    if (test_bytes[i] == null) {
        var path: [128]u8 = undefined;
        const p = std.fmt.bufPrint(&path, "assets/fonts/{s}", .{f.file()}) catch return null;
        test_bytes[i] = std.Io.Dir.cwd().readFileAlloc(std.testing.io, p, std.heap.page_allocator, .limited(8 << 20)) catch return null;
    }
    return test_bytes[i];
}

pub fn testFaces(heap: []u8) !*FaceFonts {
    const ff = try std.testing.allocator.create(FaceFonts);
    ff.initIn(heap);
    const sans = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "assets/fonts/IBMPlexSans.ttf", std.heap.page_allocator, .limited(4 << 20));
    ff.setSystem(0, try font.Font.parse(sans));
    ff.setSystem(1, try font.Font.parse(@embedFile("../tthint/plexmono.ttf")));
    ff.face_loader = testLoader;
    ff.family_loader = testFamilyLoader;
    ff.shaper_block = testShaperBlock;
    return ff;
}

// The named families' faces, read from assets/fonts likewise; counted,
// so a test can say which were asked for.
var family_bytes: [families.Face.count]?[]u8 = @splat(null);
var family_loads: usize = 0;
fn testFamilyLoader(f: families.Face) ?[]const u8 {
    family_loads += 1;
    const i = f.index();
    if (family_bytes[i] == null) {
        var name: [32]u8 = undefined;
        var path: [128]u8 = undefined;
        const p = std.fmt.bufPrint(&path, "assets/fonts/{s}", .{f.file(&name)}) catch return null;
        family_bytes[i] = std.Io.Dir.cwd().readFileAlloc(std.testing.io, p, std.heap.page_allocator, .limited(2 << 20)) catch return null;
    }
    return family_bytes[i];
}

fn familyIdx(fam: families.Family, st: families.Style) u8 {
    return FaceFonts.family_base + @as(u8, @intCast((families.Face{ .family = fam, .style = st }).index()));
}

/// The advance of ASCII `text` in `face` at `size`, summed from its
/// hmtx: what a browser measures, unkerned.
fn hmtxWidth(face: *const font.Font, text: []const u8, size: f64) f64 {
    var units: u64 = 0;
    for (text) |c| units += face.advance(face.glyphIndex(c));
    return @as(f64, @floatFromInt(units)) * size / @as(f64, @floatFromInt(face.units_per_em));
}

test "fonts: Arial, Times New Roman, Courier New, Calibri and Cambria set in their stand-ins, in each style" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const fs = ff.fonts();
    const text = "The quick brown fox jumps over the lazy dog";
    const cases = [_]struct { name: []const u8, family: families.Family }{
        .{ .name = "Arial", .family = .arimo },
        .{ .name = "times new roman", .family = .tinos },
        .{ .name = "Courier New", .family = .cousine },
        .{ .name = "Calibri", .family = .carlito },
        .{ .name = "Cambria", .family = .caladea },
    };
    for (cases) |c| {
        for ([_]struct { w: u16, i: bool, st: families.Style }{
            .{ .w = 400, .i = false, .st = .regular },
            .{ .w = 700, .i = false, .st = .bold },
            .{ .w = 400, .i = true, .st = .italic },
            .{ .w = 700, .i = true, .st = .bold_italic },
        }) |v| {
            const fams = [_][]const u8{ "Segoe UI", c.name, "sans-serif" };
            const f: layout.Font = .{ .size = 16, .weight = v.w, .italic = v.i, .families = &fams };
            const idx = ff.chosen(f);
            try std.testing.expectEqual(familyIdx(c.family, v.st), idx);
            // Its own name, from its name table.
            var nb: [64]u8 = undefined;
            try std.testing.expectEqualStrings(c.family.name(), ff.faceAt(idx).familyName(&nb));
            // A string's width at 16 px is the sum of the face's own
            // advances: a real bold face is not emboldened again.
            try std.testing.expectApproxEqAbs(hmtxWidth(ff.faceAt(idx), text, 16), fs.advance(f, text), 0.001);
        }
    }
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
}

test "fonts: a web family's faces are told apart by weight and style, and a declared bold is not emboldened" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const fs = ff.fonts();
    // Three faces of one family (the repo's own faces stand in): a
    // regular, a bold declared 600-800, an italic.
    const reg = ff.familyFace(.arimo, .regular).?;
    const bold = ff.familyFace(.arimo, .bold).?;
    const ital = ff.familyFace(.arimo, .italic).?;
    try std.testing.expect(ff.addWebFaceAs("Site Sans", ff.faceAt(reg).*, .{ 400, 400 }, false));
    try std.testing.expect(ff.addWebFaceAs("Site Sans", ff.faceAt(bold).*, .{ 600, 800 }, false));
    try std.testing.expect(ff.addWebFaceAs("Site Sans", ff.faceAt(ital).*, .{ 400, 400 }, true));
    const fams = [_][]const u8{"Site Sans"};
    const web0 = FaceFonts.web_base;
    const cases = [_]struct { w: u16, i: bool, want: u8 }{
        .{ .w = 400, .i = false, .want = web0 },
        .{ .w = 300, .i = false, .want = web0 }, // lighter first: none, then the nearest heavier
        .{ .w = 700, .i = false, .want = web0 + 1 },
        .{ .w = 900, .i = false, .want = web0 + 1 }, // heavier first: none, then the nearest lighter
        .{ .w = 500, .i = false, .want = web0 }, // up to 500, then lighter
        .{ .w = 400, .i = true, .want = web0 + 2 },
        .{ .w = 700, .i = true, .want = web0 + 2 }, // the style before the weight
    };
    for (cases) |c| {
        const f: layout.Font = .{ .size = 16, .weight = c.w, .italic = c.i, .families = &fams };
        try std.testing.expectEqual(c.want, ff.chosen(f));
    }
    // The declared bold is drawn as it is: its own advances.
    const text = "Bold words";
    const f7: layout.Font = .{ .size = 16, .weight = 700, .families = &fams };
    try std.testing.expectApproxEqAbs(hmtxWidth(ff.faceAt(web0 + 1), text, 16), fs.advance(f7, text), 0.001);
    // The regular at 700 would be synthesized: wider than its own.
    ff.forgetWebFaces();
    try std.testing.expect(ff.addWebFaceAs("Site Sans", ff.faceAt(reg).*, .{ 400, 400 }, false));
    try std.testing.expect(fs.advance(f7, text) > hmtxWidth(ff.faceAt(web0), text, 16) + 1);
}

test "fonts: a frame's web face sets the frame's text only, and goes with its document" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const bold = ff.familyFace(.arimo, .bold).?;
    // Frame document 3 declares "Site Sans"; the page does not.
    try std.testing.expect(ff.addWebFaceFor(3, "Site Sans", ff.faceAt(bold).*, .{ 400, 400 }, false));
    const fams = [_][]const u8{"Site Sans"};
    const f: layout.Font = .{ .size = 16, .families = &fams };
    const text = "Frame words";
    var fd: FaceFonts.ForDoc = .{ .ff = ff, .doc = 3 };
    const in_frame = fd.fonts().advance(f, text);
    try std.testing.expectApproxEqAbs(hmtxWidth(ff.faceAt(FaceFonts.web_base), text, 16), in_frame, 0.001);
    // The page's text of that family is the fallback's, as another
    // frame's is.
    const in_page = ff.fonts().advance(f, text);
    try std.testing.expect(@abs(in_page - in_frame) > 1);
    var other: FaceFonts.ForDoc = .{ .ff = ff, .doc = 4 };
    try std.testing.expectApproxEqAbs(in_page, other.fonts().advance(f, text), 0.001);
    try std.testing.expectEqual(@as(u32, 0), ff.doc);
    // The frame's document went: its face with it.
    try std.testing.expectEqual(@as(usize, 1), ff.webFacesOf(3));
    ff.forgetWebFacesOf(3);
    try std.testing.expectEqual(@as(usize, 0), ff.n_web);
    try std.testing.expectApproxEqAbs(in_page, fd.fonts().advance(f, text), 0.001);
}

test "fonts: Arial at 16 px measures with Arimo's metrics" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layOutWith(a, ff, "<body style='margin:0'><span style='font: 16px Arial'>Hello, world</span>", 400);
    const arimo = ff.faceAt(familyIdx(.arimo, .regular));
    // Arial's advances, which Arimo keeps, in 2048ths of an em: H 1479,
    // e 1139, l 455, o 1139, comma and space 569, w 1479, r 682, d 1139 —
    // "Hello, world" is 10,699 units, 83.586 px at 16 px.
    const want = hmtxWidth(arimo, "Hello, world", 16);
    try std.testing.expectEqual(@as(f64, 10699.0 * 16.0 / 2048.0), want);
    // The text as laid out spans that much: its fragments (words) from
    // the first's left edge to the last's right.
    var x0: f64 = std.math.inf(f64);
    var x1: f64 = -std.math.inf(f64);
    for (0..l.fragments.len) |fi| {
        const fr = l.fragments.get(fi);
        if (fr.kind != .text or fr.text.len == 0) continue;
        x0 = @min(x0, fr.x);
        x1 = @max(x1, fr.x + fr.w);
    }
    try std.testing.expectApproxEqAbs(want, x1 - x0, 0.001);
}

test "fonts: a page that names no family asks for none; generic families and fall-through" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const fs = ff.fonts();
    const before = family_loads;
    const plain = [_][]const u8{ "-apple-system", "BlinkMacSystemFont", "Segoe UI", "Roboto", "system-ui", "Arial", "sans-serif" };
    _ = fs.advance(.{ .size = 16, .families = &plain }, "Reddit");
    _ = fs.advance(.{ .size = 16, .weight = 700, .families = &[_][]const u8{"system-ui"} }, "Bold");
    _ = fs.advance(.{ .size = 16 }, "Hello");
    try std.testing.expectEqual(before, family_loads);
    try std.testing.expectEqual(@as(u8, 0), ff.chosen(.{ .size = 16, .families = &plain }));
    try std.testing.expectEqual(@as(u8, 1), ff.chosen(.{ .size = 16, .families = &[_][]const u8{ "Menlo", "monospace" } }));
    try std.testing.expectEqual(@as(u8, 0), ff.chosen(.{ .size = 16, .families = &[_][]const u8{ "Segoe UI", "Roboto" } }));
    // Bold in the system face is still synthesized: a pixel wider a glyph.
    const w4 = fs.advance(.{ .size = 16 }, "Bold");
    const b4 = fs.advance(.{ .size = 16, .weight = 700 }, "Bold");
    try std.testing.expectApproxEqAbs(w4 + 4, b4, 0.001);
    // serif is Tinos, in the style asked; the first name that resolves wins.
    const tinos_i = familyIdx(.tinos, .italic);
    try std.testing.expectEqual(tinos_i, ff.chosen(.{ .size = 16, .italic = true, .families = &[_][]const u8{ "Georgia", "serif" } }));
    const cousine = familyIdx(.cousine, .regular);
    try std.testing.expectEqual(cousine, ff.chosen(.{ .size = 16, .families = &[_][]const u8{ "Consolas", "Courier", "monospace" } }));
    try std.testing.expectEqual(before + 2, family_loads);
    // A Hangul letter in an Arial run falls back through the scripts' faces.
    _ = fs.advance(.{ .size = 16, .families = &[_][]const u8{"Arial"} }, "Hi 한국어");
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
    try std.testing.expect(ff.script_faces[@intFromEnum(script.Face.hangul)] != null);
}

test "fonts: a family whose face cannot be had is passed over, never asked twice" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const Refuse = struct {
        var asked: usize = 0;
        fn load(f: families.Face) ?[]const u8 {
            asked += 1;
            if (f.family == .arimo) return null;
            return testFamilyLoader(f);
        }
    };
    ff.family_loader = Refuse.load;
    const fams = [_][]const u8{ "Arial", "Times", "sans-serif" };
    const tinos = familyIdx(.tinos, .regular);
    try std.testing.expectEqual(tinos, ff.chosen(.{ .size = 16, .families = &fams }));
    try std.testing.expectEqual(tinos, ff.chosen(.{ .size = 16, .families = &fams }));
    try std.testing.expectEqual(@as(usize, 2), Refuse.asked);
    try std.testing.expectEqual(@as(u8, 0), ff.chosen(.{ .size = 16, .families = &[_][]const u8{"Helvetica"} }));
}

test "fonts: Korean, Armenian, Georgian, Amharic, Tifinagh and Ol Chiki set in their own faces" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const fs = ff.fonts();
    const f: layout.Font = .{ .size = 20 };
    const cases = [_]struct { text: []const u8, face: script.Face, cps: usize }{
        .{ .text = "한국어", .face = .hangul, .cps = 3 },
        .{ .text = "Հայերեն", .face = .armenian, .cps = 7 },
        .{ .text = "ქართული", .face = .georgian, .cps = 7 },
        .{ .text = "አማርኛ", .face = .ethiopic, .cps = 4 },
        .{ .text = "ⵜⴰⵎⴰⵣⵉⵖⵜ", .face = .tifinagh, .cps = 8 },
        .{ .text = "ᱥᱟᱱᱛᱟᱲᱤ", .face = .ol_chiki, .cps = 7 },
        .{ .text = "Ɔbɛ ʋ ḓ", .face = .noto_sans, .cps = 4 },
    };
    for (cases) |c| {
        // Not attached before its first use.
        try std.testing.expect(ff.script_faces[@intFromEnum(c.face)] == null);
        const w = fs.advance(f, c.text);
        try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
        try std.testing.expect(ff.script_faces[@intFromEnum(c.face)] != null);
        // Sane advances: each letter between a fifth of an em and one and a half.
        const n: f64 = @floatFromInt(c.cps);
        try std.testing.expect(w > n * f.size * 0.2 and w < n * f.size * 1.5);
        // Its first letter not in the system face is the script face's, not a box.
        var at: usize = 0;
        var first = script.decode(c.text, 0).cp;
        while (ff.faceAt(0).glyphIndex(first) != 0) {
            at += script.decode(c.text, at).len;
            first = script.decode(c.text, at).cp;
        }
        const idx = ff.pickFace(0, first, script.of(first), "");
        try std.testing.expectEqual(FaceFonts.script_base + @intFromEnum(c.face), idx);
        try std.testing.expect(ff.faceAt(idx).glyphIndex(first) != 0);
        // And it inks.
        var px: [200 * 40]u32 = @splat(0xffffff);
        const cv = ui.Canvas.init(&px, 200, 40);
        fs.draw(&cv, f, 2, 28, c.text, 0);
        var inked: usize = 0;
        for (px) |p| if (p != 0xffffff) {
            inked += 1;
        };
        try std.testing.expect(inked > 10 * c.cps);
    }
    // A page in these scripts asked for nothing more.
    try std.testing.expect(ff.script_faces[@intFromEnum(script.Face.arabic)] == null);
    try std.testing.expect(ff.script_faces[@intFromEnum(script.Face.devanagari)] == null);
}

test "fonts: Hebrew and Arabic in their faces, right to left; what no face has is counted" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const fs = ff.fonts();
    const f: layout.Font = .{ .size = 16, .rtl = true };
    const he = fs.advance(f, "שלום עולם");
    const ar = fs.advance(f, "مرحبا");
    try std.testing.expect(he > 40 and ar > 20);
    try std.testing.expect(ff.script_faces[@intFromEnum(script.Face.hebrew)] != null);
    try std.testing.expect(ff.script_faces[@intFromEnum(script.Face.arabic)] != null);
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
    // The stops run in logical order with x falling: the first letter's
    // stop is the right edge, the end's the left.
    var st: [32]shape.Stop = undefined;
    const s = fs.stops(f, "שלום", &st);
    try std.testing.expectEqual(@as(usize, 5), s.list.len);
    try std.testing.expectEqual(@as(u32, 0), s.list[0].at);
    try std.testing.expectApproxEqAbs(fs.advance(f, "שלום"), s.list[0].x, 0.01);
    try std.testing.expectEqual(@as(u32, 8), s.list[4].at);
    try std.testing.expectEqual(@as(f32, 0), s.list[4].x);
    for (s.list[1..], 1..) |x, i| try std.testing.expect(x.x < s.list[i - 1].x and x.at > s.list[i - 1].at);
    // Arabic joins: the first letter of مرحبا is drawn in its initial
    // form (not the cmap's isolated glyph), at the right.
    const Probe = struct {
        first: u16 = 0,
        last: u16 = 0,
        fn each(p: *@This(), _: u8, _: *const font.Font, glyphs: []const shape.Glyph, _: usize) bool {
            p.first = glyphs[glyphs.len - 1].glyph_id; // the visually last is logically first
            p.last = glyphs[0].glyph_id;
            return true;
        }
    };
    var probe: Probe = .{};
    ff.runsDir(0, "", true, "مرحبا", &probe, Probe.each);
    const arabic = ff.faceAt(FaceFonts.script_base + @intFromEnum(script.Face.arabic));
    try std.testing.expect(probe.first != 0 and probe.first != arabic.glyphIndex(0x645));
    // A bracket in a right-to-left run is drawn as its mirror.
    const Ids = struct {
        id: u16 = 0,
        fn each(p: *@This(), _: u8, _: *const font.Font, glyphs: []const shape.Glyph, _: usize) bool {
            p.id = glyphs[0].glyph_id;
            return true;
        }
    };
    var ids: Ids = .{};
    ff.runsDir(0, "", true, "(", &ids, Ids.each);
    try std.testing.expectEqual(ff.faceAt(0).glyphIndex(')'), ids.id);
    // Balinese has no bundled face: boxes, counted.
    _ = fs.advance(.{ .size = 16 }, "ᬓᬔᬕ");
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("balinese 3", ff.missing.scripts(&buf));
    ff.forgetWebFaces();
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
}

test "fonts: Tibetan, Syriac, Thaana, Syloti Nagri and N'Ko in their own faces, shaped" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const fs = ff.fonts();
    // The portal's names.
    const cases = [_]struct { text: []const u8, face: script.Face, rtl: bool }{
        .{ .text = "བོད་ཡིག", .face = .tibetan, .rtl = false },
        .{ .text = "རྫོང་ཁ", .face = .tibetan, .rtl = false },
        .{ .text = "ܐܬܘܪܝܐ", .face = .syriac, .rtl = true },
        .{ .text = "ދިވެހިބަސް", .face = .thaana, .rtl = true },
        .{ .text = "ꠍꠤꠟꠐꠤ", .face = .syloti_nagri, .rtl = false },
        .{ .text = "ߒߞߏ", .face = .nko, .rtl = true },
    };
    const Probe = struct {
        face: u8 = 0,
        n: usize = 0,
        fn each(p: *@This(), idx: u8, _: *const font.Font, glyphs: []const shape.Glyph, _: usize) bool {
            p.face = idx;
            p.n += glyphs.len;
            return true;
        }
    };
    for (cases) |c| {
        const f: layout.Font = .{ .size = 20, .rtl = c.rtl };
        const w = fs.advance(f, c.text);
        try std.testing.expect(w > 20);
        try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
        var probe: Probe = .{};
        ff.runsDir(0, "", c.rtl, c.text, &probe, Probe.each);
        try std.testing.expectEqual(FaceFonts.script_base + @intFromEnum(c.face), probe.face);
    }
    // Syriac joins: Alaph after a joining letter is its final form, not
    // the isolated one the cmap gives.
    const syr = ff.faceAt(FaceFonts.script_base + @intFromEnum(script.Face.syriac));
    const Last = struct {
        id: u16 = 0,
        fn each(p: *@This(), _: u8, _: *const font.Font, glyphs: []const shape.Glyph, _: usize) bool {
            p.id = glyphs[0].glyph_id; // visually leftmost: the logical end
            return true;
        }
    };
    var last: Last = .{};
    ff.runsDir(0, "", true, "ܡܠܟܐ", &last, Last.each);
    try std.testing.expect(last.id != 0 and last.id != syr.glyphIndex(0x0710));
}

test "fonts: Arabic-script runs of Urdu, Shahmukhi, Saraiki and Kashmiri are Nastaliq; Arabic is Naskh" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const Faces = struct {
        seen: [8]u8 = undefined,
        n: usize = 0,
        fn each(p: *@This(), idx: u8, _: *const font.Font, _: []const shape.Glyph, _: usize) bool {
            if (p.n < p.seen.len) p.seen[p.n] = idx;
            p.n += 1;
            return true;
        }
        fn has(p: *const @This(), idx: u8) bool {
            for (p.seen[0..@min(p.n, p.seen.len)]) |s| if (s == idx) return true;
            return false;
        }
    };
    const nastaliq = FaceFonts.script_base + @intFromEnum(script.Face.nastaliq);
    const naskh = FaceFonts.script_base + @intFromEnum(script.Face.arabic);
    for ([_][]const u8{ "ur", "ur-PK", "pnb", "skr", "ks", "pa-Arab" }) |lang| {
        var p: Faces = .{};
        ff.runsDir(0, lang, true, "اردو زبان", &p, Faces.each);
        try std.testing.expect(p.has(nastaliq) and !p.has(naskh));
    }
    for ([_][]const u8{ "", "ar", "fa", "pa" }) |lang| {
        var p: Faces = .{};
        ff.runsDir(0, lang, true, "اردو زبان", &p, Faces.each);
        try std.testing.expect(p.has(naskh) and !p.has(nastaliq));
    }
    // Latin in an Urdu text stays in the system face.
    var p: Faces = .{};
    ff.runsDir(0, "ur", false, "Wikipedia", &p, Faces.each);
    try std.testing.expect(p.has(0) and !p.has(nastaliq));
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
    // Nastaliq's line: taller than Naskh's (2.5 em against 1.5).
    const ur = ff.fonts().extent(.{ .size = 20, .rtl = true, .lang = "ur" }, "اردو");
    const ar = ff.fonts().extent(.{ .size = 20, .rtl = true, .lang = "ar" }, "اردو");
    try std.testing.expect(ur.ascent + ur.descent > ar.ascent + ar.descent + 15);
}

test "fonts: a taller fallback face grows a line of line-height normal, not a fixed one" {
    const html = @import("html.zig");
    const style = @import("style.zig");
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Chrome measured (tools/webref --same-fonts, scripts.html): a line
    // of Korean in Plex Sans KR (hhea 1.085/0.415 em) is 3 px taller at
    // 18 px than one of Latin in Plex Sans (1.025/0.275), Myanmar's 15.
    var heights: [4]f64 = undefined;
    var widths: [4]f64 = undefined;
    for ([_][]const u8{ "<p>Hello world, this is moss</p>", "<p>Hello 한국어, this is moss</p>", "<p style='line-height:30px'>Hello world</p>", "<p style='line-height:30px'>Hello 한국어</p>" }, 0..) |src, k| {
        const doc = try html.parse(a, src, .{});
        const env: style.Env = .{ .width = 400, .height = 300 };
        const sheets = try style.collectDocumentSheets(a, doc, env);
        const styles = try a.create(style.Styles);
        styles.* = try style.compute(a, doc, sheets, env);
        const l = try layout.layoutDocument(a, doc, styles, ff.fonts(), 400, 300);
        var found = false;
        for (0..l.boxes.len) |bi| {
            const b = l.boxes.get(bi);
            if (b.lines.items.len == 0) continue;
            try std.testing.expectEqual(@as(usize, 1), b.lines.items.len);
            heights[k] = b.lines.items[0].h;
            widths[k] = b.lines.items[0].w;
            found = true;
        }
        try std.testing.expect(found);
    }
    try std.testing.expect(heights[1] > heights[0]);
    try std.testing.expect(heights[1] - heights[0] < 4.5);
    try std.testing.expectEqual(heights[2], heights[3]); // a fixed line height holds
    try std.testing.expect(widths[1] > 0);
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
}

fn testShaperBlock(len: usize) ?[]u8 {
    return std.heap.page_allocator.alignedAlloc(u8, .@"16", len) catch null;
}

fn layOutWith(a: std.mem.Allocator, ff: *FaceFonts, src: []const u8, w: f64) !*layout.Layout {
    const html = @import("html.zig");
    const style = @import("style.zig");
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = w, .height = 300 };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    return layout.layoutDocument(a, doc, styles, ff.fonts(), w, 300);
}

test "fonts: a shaped word's stops are its clusters, at x along the word as drawn" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    const fs = ff.fonts();
    const f: layout.Font = .{ .size = 20 };
    var buf: [64]shape.Stop = undefined;
    // क्ष | त्रि | य, and the end.
    const s = fs.stops(f, "क्षत्रिय", &buf);
    try std.testing.expectEqual(@as(usize, 4), s.list.len);
    try std.testing.expectEqual(@as(u32, 9), s.list[1].at);
    try std.testing.expectEqual(@as(u32, 21), s.list[2].at);
    try std.testing.expectApproxEqAbs(fs.advance(f, "क्षत्रिय"), s.list[3].x, 0.01);
    try std.testing.expect(ff.shaper_state == .ready);
    // A Latin prefix and a shaped word: one list over both runs.
    const m = fs.stops(f, "ab कि", &buf);
    try std.testing.expectEqual(@as(usize, 5), m.list.len); // a b ␠ कि end
    try std.testing.expectEqual(@as(u32, 3), m.list[3].at);
    // A web field's editor steps those clusters.
    const Ctx = struct {
        var fonts_: layout.Fonts = undefined;
        fn stops(_: *anyopaque, text: []const u8, out: []shape.Stop) []const shape.Stop {
            return fonts_.stops(.{ .size = 20 }, text, out).list;
        }
    };
    Ctx.fonts_ = fs;
    var e: ui.text.EditorOf(64) = .{};
    var dummy: u8 = 0;
    e.clusters = .{ .ctx = @ptrCast(&dummy), .stops = Ctx.stops };
    e.seed("क्षत्रिय");
    e.apply(.left);
    try std.testing.expectEqual(@as(usize, 21), e.cursor);
    e.apply(.left);
    try std.testing.expectEqual(@as(usize, 9), e.cursor);
    e.apply(.end);
    e.apply(.backspace); // य goes, a code point
    try std.testing.expectEqualStrings("क्षत्रि", e.buf[0..e.len]);
    e.apply(.backspace); // the vowel sign alone
    try std.testing.expectEqualStrings("क्षत्र", e.buf[0..e.len]);
}

test "fonts: Thai, Lao, Khmer and Myanmar wrap between clusters; Hindi between words" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const texts = [_][]const u8{ "ภาษาไทยวิกิพีเดียสารานุกรมเสรีน้ำที่นี่ปั้นกำลัง", "ພາສາລາວວິກິພີເດຍສາລານຸກົມເສລີນ້ຳ", "ភាសាខ្មែរវិគីភីឌាសព្វវចនាធិប្បាយស្ត្រី", "မြန်မာဘာသာဝီကီပီးဒီးယားလွတ်လပ်သောကြွ" };
    for (texts) |t| {
        const src = try std.fmt.allocPrint(a, "<body style='margin:0'><p style='margin:0;width:120px;font-size:16px'>{s}</p>", .{t});
        const l = try layOutWith(a, ff, src, 400);
        var lines: usize = 0;
        for (0..l.boxes.len) |bi| {
            const b = l.boxes.get(bi);
            for (b.lines.items) |ln| {
                lines += 1;
                try std.testing.expect(ln.w <= 120.5);
            }
        }
        try std.testing.expect(lines >= 2);
        // Never inside a cluster: every line starts at a stop of the whole.
        var st: [512]shape.Stop = undefined;
        const whole = ff.fonts().stops(.{ .size = 16 }, t, &st);
        for (0..l.fragments.len) |fi| {
            const fr = l.fragments.get(fi);
            if (fr.kind != .text or fr.text.len == 0) continue;
            const at = std.mem.indexOf(u8, t, fr.text) orelse continue;
            try std.testing.expect(whole.isStop(at));
        }
    }
    // Hindi has spaces: its words are not cut.
    const l = try layOutWith(a, ff, "<body style='margin:0'><p style='margin:0;width:120px;font-size:16px'>हिन्दी विकिपीडिया क्षत्रिय श्री हिन्दी</p>", 400);
    const words = [_][]const u8{ "हिन्दी", "विकिपीडिया", "क्षत्रिय", "श्री", " " };
    for (0..l.fragments.len) |fi| {
        const fr = l.fragments.get(fi);
        if (fr.kind != .text) continue;
        var whole_word = false;
        for (words) |w| whole_word = whole_word or std.mem.eql(u8, w, fr.text);
        try std.testing.expect(whole_word);
    }
}

test "fonts: Tibetan wraps after its tsheg and shad, never before a shad" {
    const heap = try std.testing.allocator.alloc(u8, 2 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One "word" to the space-cutter: syllables joined by tsheg, a shad
    // after a tsheg at the end.
    const t = "བོད་ཀྱི་སྐད་ཡིག་ནི་བོད་ཡུལ་དང་ཉེ་འཁོར་གྱི་ས་ཁུལ་ཏུ་བེད་སྤྱོད་བྱེད་ཀ་།";
    const src = try std.fmt.allocPrint(a, "<body style='margin:0'><p style='margin:0;width:150px;font-size:16px'>{s}</p>", .{t});
    const l = try layOutWith(a, ff, src, 400);
    var lines: usize = 0;
    for (0..l.boxes.len) |bi| {
        const b = l.boxes.get(bi);
        for (b.lines.items) |ln| {
            lines += 1;
            try std.testing.expect(ln.w <= 150.5);
        }
    }
    try std.testing.expect(lines >= 3);
    // Every fragment is whole syllables, ending with a tsheg or the
    // text's end; no line starts with the shad.
    var prev_y: f64 = -1;
    for (0..l.fragments.len) |fi| {
        const fr = l.fragments.get(fi);
        if (fr.kind != .text or fr.text.len == 0) continue;
        try std.testing.expect(std.mem.endsWith(u8, fr.text, "་") or std.mem.endsWith(u8, t, fr.text));
        if (fr.y != prev_y) try std.testing.expect(!std.mem.startsWith(u8, fr.text, "།"));
        prev_y = fr.y;
    }
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
}
