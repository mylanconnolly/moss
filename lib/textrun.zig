//! Text runs: a run of text in one face, one script and one direction
//! becomes positioned glyphs. This is the one entry point every text
//! path calls (the web engine's `FaceFonts`, the font service's
//! `layout`): the bidirectional algorithm (`lib/bidi.zig`) decides each
//! run's direction before it gets here, and the OpenType shaper
//! (`lib/shape.zig`) is behind it for the scripts that need one.
//!
//! Two paths, chosen per run (`needsShaper`):
//!
//! - `simple`: one glyph per code point from the cmap at the font's
//!   advance. Latin, Greek, Cyrillic, Hangul, Han and every other script
//!   that needs nothing but a face, as long as the run has no combining
//!   mark — nearly all text. No allocation, no tables.
//! - the shaper (`Shaper.run`): the Brahmic scripts, Sinhala, Meetei
//!   Mayek, Khmer, Myanmar, Thai and Lao always; any other script's run
//!   when it carries a combining mark (so `e` + U+0301 is placed by the
//!   face's `mark` anchors instead of sitting where its advance put it).
//!   It needs scratch and keeps a bounded cache of shaped runs: a
//!   `Shaper` the caller owns, made from one block of memory it asks for
//!   the first time a run needs it. A caller with no `Shaper` (or a block
//!   it could not get) draws such a run `simple`: wrong, but never
//!   nothing.
//!
//! A script whose need is not yet built (`script.renders` false: a
//! script with no compared shaper model) is drawn as boxes (`.notdef`),
//! honestly, rather than wrongly.
//!
//! A right-to-left run (`Run.direction`, the bidi level's parity: the
//! caller resolves `lib/bidi.zig` and cuts its text at level changes) is
//! handed over in logical order and comes back in visual order; a
//! paired bracket in it is mirrored here (`simple`) or by the shaper, as
//! HarfBuzz does, so callers pass the text's own characters. `Visual`
//! is a line's clusters in display order, the caret and selection model
//! the editors share.
//!
//! Units are the face's (font units, `face.units_per_em` to the em): a
//! run shaped once is good at every size and zoom, which is what lets
//! the cache key leave the size out.
const std = @import("std");
const font = @import("font.zig");
const script = @import("script.zig");
const shaper = @import("shape.zig");
const bidi = @import("bidi.zig");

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
    /// A BCP 47 language tag as the document gave it ("mr", "ne-NP",
    /// "ur"), or "": picks an OpenType language system where the face
    /// has one (`otLanguage`).
    lang: []const u8 = "",
};

/// One positioned glyph, in the face's units: the shaper's own type, so
/// there is one glyph in the system. `cluster` is the byte offset in
/// `Run.text` of the first code point of the cluster the glyph belongs
/// to; glyphs of one cluster share it, and in visual order the clusters
/// rise (ltr) or fall (rtl). A cluster is the unit a caret steps over and
/// a line never breaks inside. Offsets move the glyph from its pen
/// position without moving the pen; `y_offset` is upward.
pub const Glyph = shaper.Glyph;

/// The ISO 15924 script the shaper is told, from the Script property's
/// enum: the one mapping (`script.iso`, generated from
/// PropertyValueAliases.txt beside the script table).
pub fn otScript(s: Script) shaper.Script {
    return @enumFromInt(script.iso(s));
}

/// The OpenType language system tag for a BCP 47 tag's primary subtag,
/// or null (the script's default). Only languages whose faces here
/// carry a language system of their own, or will (Urdu's Nastaliq), are
/// listed: a tag a face lacks falls to the default anyway.
pub fn otLanguage(lang: []const u8) ?u32 {
    var primary = lang;
    if (std.mem.indexOfAny(u8, lang, "-_")) |i| primary = lang[0..i];
    if (primary.len < 2 or primary.len > 3) return null;
    var low: [3]u8 = undefined;
    for (primary, 0..) |c, i| low[i] = std.ascii.toLower(c);
    const p = low[0..primary.len];
    const table = [_]struct { []const u8, []const u8 }{
        .{ "hi", "HIN " },  .{ "mr", "MAR " },  .{ "ne", "NEP " },  .{ "sa", "SAN " },
        .{ "kok", "KOK " }, .{ "mai", "MTH " }, .{ "bho", "BHO " }, .{ "new", "NEW " },
        .{ "bn", "BEN " },  .{ "as", "ASM " },  .{ "pa", "PAN " },  .{ "gu", "GUJ " },
        .{ "or", "ORI " },  .{ "ta", "TAM " },  .{ "te", "TEL " },  .{ "kn", "KAN " },
        .{ "ml", "MAL " },  .{ "si", "SNH " },  .{ "mni", "MNI " }, .{ "km", "KHM " },
        .{ "my", "BRM " },  .{ "shn", "SHN " }, .{ "mnw", "MON " }, .{ "th", "THA " },
        .{ "lo", "LAO " },  .{ "ur", "URD " },  .{ "fa", "FAR " },  .{ "sd", "SND " },
        .{ "ks", "KSH " },  .{ "ps", "PAS " },  .{ "ug", "UYG " },  .{ "ar", "ARA " },
        .{ "he", "IWR " },  .{ "yi", "JII " },  .{ "sr", "SRB " },  .{ "mk", "MKD " },
        .{ "bg", "BGR " },  .{ "ru", "RUS " },  .{ "uk", "UKR " },  .{ "ro", "ROM " },
        .{ "mo", "MOL " },  .{ "pl", "PLK " },  .{ "tr", "TRK " },  .{ "az", "AZE " },
        .{ "vi", "VIT " },  .{ "nl", "NLD " },  .{ "ca", "CAT " },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], p)) return std.mem.readInt(u32, e[1][0..4], .big);
    return null;
}

/// Whether a run of `s` goes through the OpenType shaper: always for the
/// scripts that need one (once built), and Thai and Lao (their tone marks
/// stack over upper vowels only by the face's GPOS), and for any other
/// script's run that carries a combining mark. Nothing else does: ASCII,
/// precomposed Latin, Hangul syllables and Han cost a cmap lookup a code
/// point, as before.
pub fn needsShaper(s: Script, text: []const u8) bool {
    switch (script.need(s)) {
        // The right-to-left scripts: Arabic's joining forms, Hebrew's
        // marks and presentation forms, a mirrored bracket by the face's
        // own `rtlm` — always shaped (cached: a word is shaped once).
        .shaper, .bidi => return true,
        .none => {},
    }
    if (s == .thai or s == .lao) return true;
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] < 0xcc) { // below U+0300: no mark
            at += 1;
            continue;
        }
        const d = script.decode(text, at);
        if (script.of(d.cp) == .inherited and !invisible(d.cp) and d.cp != 0x200c and d.cp != 0x200d) return true;
        at += d.len;
    }
    return false;
}

/// The features a shaped run of `s` turns off. A Latin (Greek, Cyrillic…)
/// run reaches the shaper only for its marks, so it keeps the advances
/// `simple` gives the same letters elsewhere: no kerning, no ligatures —
/// a word's width must not depend on whether it carries an accent. The
/// scripts that are always shaped keep every default (Thai's kerning is
/// part of how its marks clear each other).
fn defaultFeatures(s: Script) []const shaper.Feature {
    if (script.need(s) != .none or s == .thai or s == .lao) return &.{};
    const off = comptime [_]shaper.Feature{
        .{ .tag = shaper.tag("kern"), .value = 0 },
        .{ .tag = shaper.tag("liga"), .value = 0 },
        .{ .tag = shaper.tag("clig"), .value = 0 },
        .{ .tag = shaper.tag("calt"), .value = 0 },
    };
    return &off;
}

/// One glyph per code point from the cmap, each at the font's advance,
/// in logical order reversed for a right-to-left run, whose paired
/// brackets are mirrored (L4, as the shaper does: the face's glyph for
/// the mirror where it has one). Default-ignorable code points take no
/// glyph (they shape nothing here). Stops at `out.len` glyphs.
pub fn simple(face: *const font.Font, run: Run, out: []Glyph) []Glyph {
    var n: usize = 0;
    var at: usize = 0;
    const rtl = run.direction == .rtl;
    while (at < run.text.len and n < out.len) {
        const d = script.decode(run.text, at);
        defer at += d.len;
        if (invisible(d.cp)) continue;
        var gid = face.glyphIndex(d.cp);
        if (rtl) if (bidi.mirrorOf(d.cp)) |m| {
            const mg = face.glyphIndex(m);
            if (mg != 0) gid = mg;
        };
        out[n] = .{ .glyph_id = gid, .cluster = @intCast(at), .x_advance = face.advance(gid), .y_advance = 0, .x_offset = 0, .y_offset = 0 };
        n += 1;
    }
    if (run.direction == .rtl) std.mem.reverse(Glyph, out[0..n]);
    return out[0..n];
}

/// Every visible code point a box: the face's .notdef at its advance.
fn boxes(face: *const font.Font, run: Run, out: []Glyph) []Glyph {
    var n: usize = 0;
    var at: usize = 0;
    while (at < run.text.len and n < out.len) {
        const d = script.decode(run.text, at);
        defer at += d.len;
        if (invisible(d.cp)) continue;
        // A space is a space in any script: only letters become boxes.
        const sp = d.cp == ' ' or d.cp == 0xa0;
        const gid: u16 = if (sp) face.glyphIndex(d.cp) else 0;
        out[n] = .{ .glyph_id = gid, .cluster = @intCast(at), .x_advance = face.advance(gid), .y_advance = 0, .x_offset = 0, .y_offset = 0 };
        n += 1;
    }
    if (run.direction == .rtl) std.mem.reverse(Glyph, out[0..n]);
    return out[0..n];
}

/// Shape `run` in `face` into `out`, glyphs in visual order (for a
/// right-to-left run the first glyph is the run's last cluster). The
/// shaper is used when the run needs it and `sh` is given; `face_key`
/// names the face in `sh`'s cache (the caller's face index: two faces
/// must not share one). Never fails: past `out.len` glyphs the rest of
/// the run is not drawn (`out.len >= 2 * run.text.len` always holds a
/// run; `simple` needs `run.text.len`).
pub fn shape(sh: ?*Shaper, face: *const font.Font, face_key: u16, run: Run, out: []Glyph) []Glyph {
    if (!script.renders(run.script)) return boxes(face, run, out);
    if (sh) |s| if (needsShaper(run.script, run.text)) return s.run(face, face_key, run, out);
    return simple(face, run, out);
}

/// Unicode's default-ignorable format characters a text carries for
/// bidi, joining and line breaking: they have no glyph and no width.
pub fn invisible(cp: u21) bool {
    return switch (cp) {
        0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b...0x180f, 0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff0...0xfff8, 0xe0000...0xe0fff => true,
        else => false,
    };
}

// ------------------------------------------------------------ the shaper

/// The longest text the shaper is handed at once, in bytes. A longer run
/// (a Thai or Khmer sentence has no spaces; a segment is cut at 256
/// bytes) is shaped in pieces cut at a cluster boundary (`safeCut`), so
/// the scratch is fixed: `scratch_bytes`. 128 bytes is 42 Devanagari
/// code points, longer than any word; a piece boundary inside a word
/// costs only cross-cluster kerning there.
pub const max_shaped = 128;

/// The shaper's scratch for one piece: its worst case for `max_shaped`
/// bytes (`shape.scratchBound` + `resultBound`), so a fixed buffer of
/// this size never runs out whatever the text and the face.
pub const scratch_bytes = shaper.scratchBound(max_shaped) + shaper.resultBound(max_shaped);

/// Where a run longer than `limit` bytes may be cut: the last code point
/// boundary at or before `start + limit` that starts a new cluster — after
/// a space if there is one, else before a code point that is not a mark,
/// a joiner or the consonant after a virama. Always past `start`.
pub fn safeCut(text: []const u8, start: usize, limit: usize) usize {
    const end = @min(text.len, start + limit);
    if (end == text.len) return end;
    // After the last space.
    var i = end;
    while (i > start) : (i -= 1) if (text[i - 1] == ' ') return i;
    // Else before a cluster start, walking back code point by code point.
    i = end;
    while (i > start) {
        while (i > start and text[i] & 0xc0 == 0x80) i -= 1; // a code point's start
        if (i == start) break;
        if (startsCluster(text, i)) return i;
        i -= 1;
    }
    // One cluster longer than the limit (63 marks on a letter): cut at
    // the code point boundary, as a shaper's own syllable cap does.
    i = end;
    while (i > start + 1 and text[i] & 0xc0 == 0x80) i -= 1;
    return if (i > start) i else end;
}

fn startsCluster(text: []const u8, at: usize) bool {
    const cp = script.decode(text, at).cp;
    const p = shaper.props(cp);
    if (shaper.isMarkGc(p.gc) or cp == 0x200c or cp == 0x200d or cp == 0x34f) return false;
    // The code point before: a virama (or ZWJ) joins what follows it.
    var j = at - 1;
    while (j > 0 and text[j] & 0xc0 == 0x80) j -= 1;
    const before = script.decode(text, j).cp;
    if (before == 0x200d) return false;
    return shaper.props(before).ccc != 9;
}

/// A glyph as the cache keeps it (10 bytes): a run piece is at most
/// `max_shaped` bytes and font units fit 16 bits.
const Packed = extern struct { id: u16, cluster: u16, x_advance: i16, x_offset: i16, y_offset: i16 };

/// How a caller sizes its `Shaper`: the cache's entries (runs), the
/// glyphs and the text bytes they hold. The whole cache is cleared when
/// any of the three is full.
pub const Config = struct {
    entries: u32,
    glyphs: u32,
    text: u32,

    /// The web engine's (`FaceFonts`): a page lays out and paints the
    /// same words many times (min/max-content, every line, every band).
    pub const web: Config = .{ .entries = 4096, .glyphs = 24576, .text = 65536 };
    /// The font service's: labels, menus, a field's value.
    pub const ui: Config = .{ .entries = 512, .glyphs = 4096, .text = 8192 };
};

/// What a caller that shapes owns: the shaper's scratch and the cache of
/// shaped runs, carved from one block (`bytesFor`) the caller asks for
/// the first time a run needs it (a process whose text never needs the
/// shaper never asks). No global state.
pub const Shaper = struct {
    scratch: []u8,
    entries: []Entry,
    glyphs: []Packed,
    text: []u8,
    n_entries: u32 = 0,
    n_glyphs: u32 = 0,
    n_text: u32 = 0,
    /// Counters for the caller's report: runs found in the cache, runs
    /// shaped (each a miss), and how often the cache was cleared.
    hits: u64 = 0,
    misses: u64 = 0,
    clears: u64 = 0,

    const Entry = struct {
        hash: u64 = 0, // 0: empty
        meta: u64 = 0, // face key, script, language
        text_off: u32 = 0,
        glyph_off: u32 = 0,
        text_len: u16 = 0,
        glyph_len: u16 = 0,
    };

    /// Bytes of the block for `cfg`: the scratch and the cache.
    pub fn bytesFor(cfg: Config) usize {
        return std.mem.alignForward(usize, scratch_bytes, 16) + cfg.entries * @sizeOf(Entry) + cfg.glyphs * @sizeOf(Packed) + cfg.text;
    }

    /// A shaper over `block` (`bytesFor(cfg)` bytes, 8-aligned).
    pub fn init(block: []u8, cfg: Config) Shaper {
        std.debug.assert(block.len >= bytesFor(cfg));
        std.debug.assert(std.math.isPowerOfTwo(cfg.entries));
        var at: usize = 0;
        const scratch = block[0..scratch_bytes];
        at = std.mem.alignForward(usize, scratch_bytes, 16);
        const entries: []Entry = @alignCast(std.mem.bytesAsSlice(Entry, block[at..][0 .. cfg.entries * @sizeOf(Entry)]));
        at += cfg.entries * @sizeOf(Entry);
        const glyphs: []Packed = @alignCast(std.mem.bytesAsSlice(Packed, block[at..][0 .. cfg.glyphs * @sizeOf(Packed)]));
        at += cfg.glyphs * @sizeOf(Packed);
        var s: Shaper = .{ .scratch = scratch, .entries = entries, .glyphs = glyphs, .text = block[at..][0..cfg.text] };
        s.clear();
        return s;
    }

    pub fn clear(s: *Shaper) void {
        for (s.entries) |*e| e.hash = 0;
        s.n_entries = 0;
        s.n_glyphs = 0;
        s.n_text = 0;
        s.clears += 1;
    }

    /// Shape `run` (any length: pieces of at most `max_shaped` bytes cut
    /// at clusters) into `out`, from the cache where it can.
    pub fn run(s: *Shaper, face: *const font.Font, face_key: u16, r: Run, out: []Glyph) []Glyph {
        var n: usize = 0;
        var start: usize = 0;
        // Where each piece's glyphs begin (for a right-to-left run's order).
        var firsts: [32]usize = undefined;
        var pieces: usize = 0;
        while (start < r.text.len and n < out.len) {
            const end = safeCut(r.text, start, max_shaped);
            var p = r;
            p.text = r.text[start..end];
            if (pieces < firsts.len) firsts[pieces] = n;
            pieces += 1;
            const got = s.piece(face, face_key, p, out[n..]);
            for (got) |*g| g.cluster += @intCast(start);
            n += got.len;
            start = end;
        }
        // A right-to-left run's pieces go right to left too: each is in
        // visual order already, so the pieces swap ends.
        if (r.direction == .rtl and pieces > 1 and pieces <= firsts.len) {
            std.mem.reverse(Glyph, out[0..n]);
            // Piece k (glyphs firsts[k]..firsts[k+1] before the reverse)
            // now sits at n-firsts[k+1] .. n-firsts[k]: reverse each back.
            for (0..pieces) |k| {
                const a = firsts[k];
                const b = if (k + 1 < pieces) firsts[k + 1] else n;
                std.mem.reverse(Glyph, out[n - b .. n - a]);
            }
        }
        return out[0..n];
    }

    fn metaOf(face_key: u16, r: Run) u64 {
        const lang: u64 = otLanguage(r.lang) orelse 0;
        return @as(u64, face_key) << 48 | @as(u64, @intFromEnum(r.script)) << 40 | @as(u64, @intFromEnum(r.direction)) << 32 | lang;
    }

    fn hashOf(meta: u64, text: []const u8) u64 {
        const h = std.hash.Wyhash.hash(meta, text);
        return if (h == 0) 1 else h;
    }

    fn piece(s: *Shaper, face: *const font.Font, face_key: u16, r: Run, out: []Glyph) []Glyph {
        const meta = metaOf(face_key, r);
        const h = hashOf(meta, r.text);
        const mask = s.entries.len - 1;
        var slot: usize = @intCast(h & mask);
        while (s.entries[slot].hash != 0) : (slot = (slot + 1) & mask) {
            const e = &s.entries[slot];
            if (e.hash == h and e.meta == meta and std.mem.eql(u8, s.text[e.text_off..][0..e.text_len], r.text)) {
                s.hits += 1;
                const n = @min(e.glyph_len, out.len);
                for (s.glyphs[e.glyph_off..][0..n], out[0..n]) |p, *g| g.* = .{
                    .glyph_id = p.id,
                    .cluster = p.cluster,
                    .x_advance = p.x_advance,
                    .y_advance = 0,
                    .x_offset = p.x_offset,
                    .y_offset = p.y_offset,
                };
                return out[0..n];
            }
        }
        s.misses += 1;
        var fba = std.heap.FixedBufferAllocator.init(s.scratch);
        const opts: shaper.Options = .{
            .script = otScript(r.script),
            .direction = if (r.direction == .rtl) .rtl else .ltr,
            .language = otLanguage(r.lang),
            .features = defaultFeatures(r.script),
        };
        const got = shaper.shape(fba.allocator(), face, opts, r.text) catch return simple(face, r, out);
        const n = @min(got.len, out.len);
        @memcpy(out[0..n], got[0..n]);
        s.store(h, meta, r.text, got);
        return out[0..n];
    }

    fn store(s: *Shaper, h: u64, meta: u64, text: []const u8, got: []const Glyph) void {
        for (got) |g| {
            if (g.y_advance != 0 or !fits(g.x_advance) or !fits(g.x_offset) or !fits(g.y_offset)) return;
        }
        if (s.n_entries + 1 > s.entries.len * 3 / 4 or s.n_glyphs + got.len > s.glyphs.len or s.n_text + text.len > s.text.len) {
            s.clear();
            if (got.len > s.glyphs.len or text.len > s.text.len) return;
        }
        const mask = s.entries.len - 1;
        var slot: usize = @intCast(h & mask);
        while (s.entries[slot].hash != 0) slot = (slot + 1) & mask;
        s.entries[slot] = .{ .hash = h, .meta = meta, .text_off = s.n_text, .glyph_off = s.n_glyphs, .text_len = @intCast(text.len), .glyph_len = @intCast(got.len) };
        @memcpy(s.text[s.n_text..][0..text.len], text);
        for (got, s.glyphs[s.n_glyphs..][0..got.len]) |g, *p| p.* = .{
            .id = g.glyph_id,
            .cluster = @intCast(g.cluster),
            .x_advance = @intCast(g.x_advance),
            .x_offset = @intCast(g.x_offset),
            .y_offset = @intCast(g.y_offset),
        };
        s.n_entries += 1;
        s.n_glyphs += @intCast(got.len);
        s.n_text += @intCast(text.len);
    }

    fn fits(v: i32) bool {
        return v >= std.math.minInt(i16) and v <= std.math.maxInt(i16);
    }
};

// ------------------------------------------------------------ clusters

/// A cluster boundary on a line of text: its byte offset and the pen x
/// there (in the caller's units, from the text's start). A text's stops
/// run from {0, 0} to {text.len, its width}, one per cluster between, in
/// logical order (left to right for left-to-right text).
pub const Stop = struct { at: u32, x: f32 };

/// Append the stops of a shaped left-to-right run that starts at byte
/// `base` of the caller's text and pen `x0`: one where each cluster
/// begins. `scale` turns font units into the caller's; `extra` is added
/// to every glyph with an advance (synthesized bold). Returns the pen
/// after the run. Stops past `out` are dropped (the pen is still right).
pub fn appendStops(glyphs: []const Glyph, base: usize, x0: f32, scale: f32, extra: f32, out: []Stop, n: *usize) f32 {
    var pen = x0;
    var last: ?u32 = null;
    for (glyphs) |g| {
        if (last == null or g.cluster != last.?) {
            if (n.* < out.len and (n.* == 0 or out[n.* - 1].at < base + g.cluster)) {
                out[n.*] = .{ .at = @intCast(base + g.cluster), .x = pen };
                n.* += 1;
            }
            last = g.cluster;
        }
        pen += @as(f32, @floatFromInt(g.x_advance)) * scale;
        if (g.x_advance != 0) pen += extra;
    }
    return pen;
}

/// `appendStops` for a right-to-left run (glyphs in visual order, the
/// clusters falling): a cluster's caret stop is its right edge, where its
/// first character begins. Stops are appended in visual order (offsets
/// falling); the caller reverses what it built so that the list runs in
/// logical order with x falling.
pub fn appendStopsRtl(glyphs: []const Glyph, base: usize, x0: f32, scale: f32, extra: f32, out: []Stop, n: *usize) f32 {
    var pen = x0;
    var k: usize = 0;
    while (k < glyphs.len) {
        const c = glyphs[k].cluster;
        while (k < glyphs.len and glyphs[k].cluster == c) : (k += 1) {
            pen += @as(f32, @floatFromInt(glyphs[k].x_advance)) * scale;
            if (glyphs[k].x_advance != 0) pen += extra;
        }
        if (n.* < out.len and (n.* == 0 or out[n.* - 1].at > base + c)) {
            out[n.*] = .{ .at = @intCast(base + c), .x = pen };
            n.* += 1;
        }
    }
    return pen;
}

/// The one helper for everything that maps between text and x on a
/// shaped line: a caret rests only on a stop, an x maps to the nearest
/// stop, the width of a prefix is the x of its stop — taken from the
/// whole text's shaping, never from shaping the prefix alone (a prefix
/// shapes to other glyphs: a Devanagari conjunct cut in half).
pub const Stops = struct {
    list: []const Stop,

    /// The x of the stop at or before `at` (the caret's x for a caret at
    /// `at`, which is a stop when it came from this list).
    pub fn x(s: Stops, at: usize) f32 {
        var best: f32 = 0;
        for (s.list) |st| {
            if (st.at > at) break;
            best = st.x;
        }
        return best;
    }

    /// The width of `text[0..at]`: `x(at)`.
    pub fn width(s: Stops, at: usize) f32 {
        return s.x(at);
    }

    /// The stop nearest `px` (a click): its offset.
    pub fn hit(s: Stops, px: f32) usize {
        if (s.list.len == 0) return 0;
        var best = s.list[0];
        for (s.list[1..]) |st| {
            if (@abs(st.x - px) < @abs(best.x - px)) best = st;
        }
        return best.at;
    }

    /// The last stop whose x is at most `w` (truncation: the longest
    /// prefix of whole clusters that fits).
    pub fn fit(s: Stops, w: f32) usize {
        var best: usize = 0;
        for (s.list) |st| {
            if (st.x > w + 0.001) break;
            best = st.at;
        }
        return best;
    }

    /// The first stop after `at`, else the last one.
    pub fn next(s: Stops, at: usize) usize {
        for (s.list) |st| if (st.at > at) return st.at;
        return if (s.list.len > 0) s.list[s.list.len - 1].at else at;
    }

    /// The last stop before `at`, else 0.
    pub fn prev(s: Stops, at: usize) usize {
        var best: usize = 0;
        for (s.list) |st| {
            if (st.at >= at) break;
            best = st.at;
        }
        return best;
    }

    /// The stop at or before `at` (a position snapped to a cluster).
    pub fn floor(s: Stops, at: usize) usize {
        var best: usize = 0;
        for (s.list) |st| {
            if (st.at > at) break;
            best = st.at;
        }
        return best;
    }

    pub fn isStop(s: Stops, at: usize) bool {
        for (s.list) |st| if (st.at == at) return true;
        return false;
    }
};

// ------------------------------------------------------------ visual lines

/// Which side of a direction boundary a caret belongs to (`bidi.Bias`):
/// `next` draws it at the character starting at its offset, `prev` at
/// the one ending there. Typing leaves a caret `prev`.
pub const Bias = bidi.Bias;
pub const Caret = bidi.Caret;
pub const Side = bidi.Side;

/// One cluster of a line as drawn: bytes `[start, end)` of the line's
/// text, its x extent, and whether its run reads right to left.
pub const Cell = struct { start: u32, end: u32, x0: f32, x1: f32, rtl: bool = false };

/// A line of text as displayed — its clusters left to right — and the
/// caret and selection model every editor shares (the web engine's
/// fields, the toolkit's): `bidi.Line`'s edges with a cluster for a
/// cell. Display edges run from 0 (left of the leftmost cell) to
/// `cells.len`; a caret is an offset and a bias, and `caretAt`/`edgeOf`
/// are inverses, so `move` visits every edge once, crossing a direction
/// boundary where the two sides of one offset are drawn apart. A
/// selection is logical and drawn as the cells inside it.
pub const Visual = struct {
    cells: []const Cell,
    /// The text's length (an empty line has no cells).
    len: usize = 0,
    width: f32 = 0,
    /// The paragraph's direction: a right-to-left field aligns right, and
    /// an empty line's caret stands at its right.
    rtl: bool = false,

    /// Whether anything reads right to left (else this is the logical
    /// model, and a caller may keep its plain path).
    pub fn mixed(v: Visual) bool {
        if (v.rtl) return true;
        for (v.cells) |c| if (c.rtl) return true;
        return false;
    }

    /// The x of display edge `e`.
    pub fn edgeX(v: Visual, e: usize) f32 {
        if (v.cells.len == 0) return if (v.rtl) v.width else 0;
        if (e == 0) return v.cells[0].x0;
        return v.cells[@min(e, v.cells.len) - 1].x1;
    }

    /// The display edge where caret `c` is drawn.
    pub fn edgeOf(v: Visual, c: Caret) usize {
        var starts: ?usize = null; // the cell starting at the offset
        var ends: ?usize = null; // the cell ending there
        var inside: ?usize = null;
        for (v.cells, 0..) |cell, i| {
            if (cell.start == c.offset) starts = i;
            if (cell.end == c.offset) ends = i;
            if (cell.start < c.offset and c.offset < cell.end) inside = i;
        }
        if (starts == null and ends == null) if (inside) |i| {
            starts = i; // inside a cluster: at its start
        };
        if (starts) |i| if (c.bias == .next or ends == null) return if (v.cells[i].rtl) i + 1 else i;
        if (ends) |i| return if (v.cells[i].rtl) i else i + 1;
        if (v.cells.len == 0) return 0;
        // Nothing starts or ends there (invisible characters): the
        // logical start or end, wherever the paragraph draws it.
        const at_end = c.offset >= v.len;
        return if (at_end != v.rtl) v.cells.len else 0;
    }

    /// The caret drawn at display edge `e`: the cell right of it decides,
    /// or at the rightmost edge the one left of it.
    pub fn caretAt(v: Visual, e: usize) Caret {
        const n = v.cells.len;
        if (n == 0) return .{ .offset = 0 };
        if (e < n) {
            const c = v.cells[e];
            return if (c.rtl) .{ .offset = c.end, .bias = .prev } else .{ .offset = c.start, .bias = .next };
        }
        const c = v.cells[n - 1];
        return if (c.rtl) .{ .offset = c.start, .bias = .next } else .{ .offset = c.end, .bias = .prev };
    }

    /// The caret's x.
    pub fn x(v: Visual, c: Caret) f32 {
        return v.edgeX(v.edgeOf(c));
    }

    /// The caret nearest a click at `px`.
    pub fn hit(v: Visual, px: f32) Caret {
        var best: usize = 0;
        var best_d: f32 = std.math.inf(f32);
        for (0..v.cells.len + 1) |e| {
            const d = @abs(v.edgeX(e) - px);
            if (d < best_d) {
                best_d = d;
                best = e;
            }
        }
        return v.caretAt(best);
    }

    /// One display edge left or right, clamped at the line's ends.
    pub fn move(v: Visual, c: Caret, side: Side) Caret {
        const e = v.edgeOf(c);
        return switch (side) {
            .left => v.caretAt(e -| 1),
            .right => v.caretAt(@min(e + 1, v.cells.len)),
        };
    }

    /// The logical selection `[a, b)` as x ranges, left to right, the
    /// touching ones merged: one highlight rectangle each.
    pub fn selection(v: Visual, a: usize, b: usize, out: [][2]f32) [][2]f32 {
        var n: usize = 0;
        for (v.cells) |c| {
            if (c.start < a or c.end > b or c.start == c.end) continue;
            if (n > 0 and @abs(out[n - 1][1] - c.x0) < 0.01) {
                out[n - 1][1] = c.x1;
                continue;
            }
            if (n == out.len) break;
            out[n] = .{ c.x0, c.x1 };
            n += 1;
        }
        return out[0..n];
    }

    /// A stretch of the line drawn as one string: bytes `[start, end)`
    /// in one direction, its left edge at `x`.
    pub const Piece = struct { start: usize, end: usize, x: f32, rtl: bool };

    /// The next piece from display cell `i.*` (advanced past it): the
    /// cells that read on in one direction (a right-to-left piece's
    /// logical ranges fall from the left). Draw each with its direction.
    pub fn nextPiece(v: Visual, i: *usize) ?Piece {
        if (i.* >= v.cells.len) return null;
        const c0 = v.cells[i.*];
        var p: Piece = .{ .start = c0.start, .end = c0.end, .x = c0.x0, .rtl = c0.rtl };
        i.* += 1;
        while (i.* < v.cells.len) : (i.* += 1) {
            const c = v.cells[i.*];
            if (c.rtl != p.rtl) break;
            if (p.rtl) {
                if (c.end != p.start) break;
                p.start = c.start;
            } else {
                if (c.start != p.end) break;
                p.end = c.end;
            }
        }
        return p;
    }

    /// One glyph of a laid-out line, as a font service hands it over (in
    /// display order): its pen x, its cluster's first byte, its direction.
    pub const RunGlyph = struct { x: f32, cluster: u32, rtl: bool };

    /// The cells of a line laid out already (a font service's glyph run,
    /// display order): each run of glyphs of one cluster a cell, its
    /// extent to the next cell's pen (the last to `width`), its end the
    /// next cluster in logical order. `glyph(ctx, i)` reads glyph `i`.
    pub fn fromRun(len: usize, width: f32, base_rtl: bool, n: usize, ctx: anytype, comptime glyph: fn (@TypeOf(ctx), usize) RunGlyph, out: []Cell) Visual {
        var k: usize = 0;
        var i: usize = 0;
        while (i < n and k < out.len) {
            const g = glyph(ctx, i);
            var j = i + 1;
            while (j < n and glyph(ctx, j).cluster == g.cluster) j += 1;
            const x1 = if (j < n) glyph(ctx, j).x else width;
            out[k] = .{ .start = g.cluster, .end = @intCast(len), .x0 = @min(g.x, x1), .x1 = @max(g.x, x1), .rtl = g.rtl };
            k += 1;
            i = j;
        }
        const cells = out[0..k];
        for (cells) |*c| for (cells) |o| {
            if (o.start > c.start and o.start < c.end) c.end = o.start;
        };
        return .{ .cells = cells, .len = len, .width = width, .rtl = base_rtl };
    }

    /// The line's stops in logical order, each at the width of the text
    /// before it (`Stops` for truncation and wrapping, which cut a
    /// logical prefix: its width is the sum of its cells wherever they
    /// are drawn). `out` needs `cells.len + 1`.
    pub fn logicalStops(v: Visual, out: []Stop) []Stop {
        var n: usize = 0;
        var at: u32 = 0;
        var pen: f32 = 0;
        while (n + 1 < out.len) {
            // The cell starting at `at` (or the next one after it).
            var best: ?Cell = null;
            for (v.cells) |c| if (c.start >= at and (best == null or c.start < best.?.start)) {
                best = c;
            };
            const c = best orelse break;
            out[n] = .{ .at = if (n == 0) 0 else c.start, .x = pen };
            n += 1;
            pen += c.x1 - c.x0;
            at = c.start + 1;
        }
        out[n] = .{ .at = @intCast(v.len), .x = pen };
        return out[0 .. n + 1];
    }

    /// The cells of a line from its visual runs (`bidi.Line.runs`: byte
    /// ranges of `text`, left to right) and each run's stops
    /// (`stopsOf(ctx, run text, rtl, buf)`: logical order, x from the
    /// run's left, falling for a right-to-left run). `out` needs a cell
    /// per cluster; `stop_buf` holds one run's stops.
    pub fn build(text: []const u8, runs: []const bidi.Run, base_rtl: bool, ctx: anytype, comptime stopsOf: fn (@TypeOf(ctx), []const u8, bool, []Stop) []const Stop, stop_buf: []Stop, out: []Cell) Visual {
        var n: usize = 0;
        var pen: f32 = 0;
        for (runs) |r| {
            const rtl = r.rtl();
            const st = stopsOf(ctx, text[r.start..r.end], rtl, stop_buf);
            if (st.len == 0) continue;
            const w = if (rtl) st[0].x else st[st.len - 1].x;
            const first = n;
            var k: usize = 0;
            while (k + 1 < st.len and n < out.len) : (k += 1) {
                const xa = st[k].x;
                const xb = st[k + 1].x;
                out[n] = .{ .start = @intCast(r.start + st[k].at), .end = @intCast(r.start + st[k + 1].at), .x0 = pen + @min(xa, xb), .x1 = pen + @max(xa, xb), .rtl = rtl };
                n += 1;
            }
            if (rtl) std.mem.reverse(Cell, out[first..n]);
            pen += w;
        }
        return .{ .cells = out[0..n], .len = text.len, .width = pen, .rtl = base_rtl };
    }
};

/// The stops of `text` one per code point at `advanceOf(prefix)`: the
/// fallback for a text measurer that has no shaped runs (the test faces,
/// a bitmap font). `measure(ctx, prefix)` is the width of a prefix.
pub fn codePointStops(text: []const u8, ctx: anytype, comptime measure: fn (@TypeOf(ctx), []const u8) f32, out: []Stop) []Stop {
    var n: usize = 0;
    var at: usize = 0;
    while (n < out.len) {
        out[n] = .{ .at = @intCast(at), .x = if (at == 0) 0 else measure(ctx, text[0..at]) };
        n += 1;
        if (at >= text.len) break;
        at += script.decode(text, at).len;
        at = @min(at, text.len);
    }
    return out[0..n];
}

/// Where text with no spaces may break, as UAX #14's class SA without a
/// dictionary: Thai, Lao, Khmer and Myanmar write words without spaces,
/// so a line may break between any two clusters of theirs (a dictionary
/// breaker would pick word ends; this keeps a long sentence inside the
/// line instead of overflowing it).
pub fn breaksAnywhere(s: Script) bool {
    return switch (s) {
        .thai, .lao, .khmer, .myanmar, .tai_tham, .tai_viet, .new_tai_lue => true,
        else => false,
    };
}

/// Whether `text` has a code point of a `breaksAnywhere` script.
pub fn hasBreakAnywhere(text: []const u8) bool {
    var at: usize = 0;
    while (at < text.len) {
        if (text[at] < 0xe0) { // below U+0800: none of them
            at += 1;
            continue;
        }
        const d = script.decode(text, at);
        if (breaksAnywhere(script.of(d.cp))) return true;
        at += d.len;
    }
    return false;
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
/// `max_len` bytes, cut after a space where there is one, else at a
/// cluster boundary (`safeCut`), never inside a cluster.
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
            }
            // Cut at the length cap: after the last space when there was
            // one, else at a cluster boundary (a shaper's clusters never
            // span a space, and never a cut).
            if (capped) at = safeCut(text[0..item.end], start, self.max_len);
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

test "textrun: simple is one glyph per code point at the font's advance, clusters at bytes" {
    const face = try plexMono();
    var buf: [16]Glyph = undefined;
    const g = shape(null, &face, 0, .{ .text = "a\u{200d}é b", .script = .latin }, &buf);
    try testing.expectEqual(@as(usize, 4), g.len); // the joiner takes no glyph
    try testing.expectEqual(@as(u32, 0), g[0].cluster);
    try testing.expectEqual(@as(u32, 4), g[1].cluster); // after a (1) + ZWJ (3)
    try testing.expectEqual(@as(u32, 6), g[2].cluster);
    try testing.expectEqual(@as(u32, 7), g[3].cluster);
    try testing.expect(g[0].glyph_id != 0 and g[1].glyph_id != 0);
    try testing.expectEqual(@as(i32, face.advance(g[0].glyph_id)), g[0].x_advance);
    const r = shape(null, &face, 0, .{ .text = "ab", .script = .latin, .direction = .rtl }, &buf);
    try testing.expectEqual(@as(u32, 1), r[0].cluster); // visual order
    try testing.expectEqual(@as(usize, 2), shape(null, &face, 0, .{ .text = "abc", .script = .latin }, buf[0..2]).len);
}

test "textrun: a script whose need is not met is boxes, its spaces spaces" {
    const face = try plexMono();
    var buf: [16]Glyph = undefined;
    const g = shape(null, &face, 0, .{ .text = "\u{1b13} \u{1b14}", .script = .balinese, .direction = .rtl }, &buf);
    try testing.expectEqual(@as(usize, 3), g.len);
    try testing.expectEqual(@as(u16, 0), g[0].glyph_id);
    try testing.expect(g[1].glyph_id != 0); // the space
    try testing.expectEqual(@as(u16, 0), g[2].glyph_id);
}

test "textrun: the script names map to ISO 15924 and languages to OpenType" {
    try testing.expectEqual(shaper.Script.devanagari, otScript(.devanagari));
    try testing.expectEqual(shaper.Script.myanmar, otScript(.myanmar));
    try testing.expectEqual(shaper.Script.meetei_mayek, otScript(.meetei_mayek));
    try testing.expectEqual(shaper.Script.latin, otScript(.latin));
    try testing.expectEqual(shaper.Script.common, otScript(.common));
    try testing.expectEqual(shaper.Script.fromIso("Ethi"), otScript(.ethiopic));
    try testing.expectEqual(shaper.tag("MAR "), otLanguage("mr").?);
    try testing.expectEqual(shaper.tag("NEP "), otLanguage("ne-NP").?);
    try testing.expectEqual(shaper.tag("URD "), otLanguage("UR").?);
    try testing.expectEqual(@as(?u32, null), otLanguage(""));
    try testing.expectEqual(@as(?u32, null), otLanguage("en"));
}

test "textrun: which runs reach the shaper" {
    try testing.expect(!needsShaper(.latin, "plain words"));
    try testing.expect(!needsShaper(.latin, "précis")); // precomposed
    try testing.expect(needsShaper(.latin, "pre\u{301}cis"));
    try testing.expect(!needsShaper(.hangul, "한국어"));
    try testing.expect(needsShaper(.thai, "ไทย"));
    try testing.expect(needsShaper(.devanagari, "हिन्दी"));
    try testing.expect(needsShaper(.hebrew, "\u{5e9}\u{5b8}"));
    try testing.expect(needsShaper(.arabic, "\u{628}\u{627}"));
}

test "textrun: cuts fall between clusters" {
    // क्षत्रिय: क ् ष त ् र ि य — never after a virama, never before a sign.
    const t = "क्षत्रिय";
    var at: usize = 9;
    while (at < t.len) : (at += 1) {
        const c = safeCut(t, 0, at);
        try testing.expect(c > 0 and c <= at);
        try testing.expect(startsCluster(t, c));
    }
    try testing.expectEqual(@as(usize, 9), safeCut(t, 0, 12)); // before त (क्ष is 9 bytes)
    try testing.expectEqual(@as(usize, 21), safeCut(t, 0, 23)); // before य, not before ि
    try testing.expectEqual(@as(usize, 6), safeCut("ab cd ef", 0, 7)); // after a space
    try testing.expectEqual(@as(usize, 1), safeCut("e\u{301}\u{301}x", 0, 2)); // a cluster longer than the limit: code points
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

test "textrun: segments follow the face that has the text, marks stay with their base" {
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

test "textrun: stops map x to clusters and back" {
    const g = [_]Glyph{
        .{ .glyph_id = 1, .cluster = 0, .x_advance = 100, .y_advance = 0, .x_offset = 0, .y_offset = 0 },
        .{ .glyph_id = 2, .cluster = 0, .x_advance = 0, .y_advance = 0, .x_offset = -50, .y_offset = 0 }, // a mark
        .{ .glyph_id = 3, .cluster = 3, .x_advance = 200, .y_advance = 0, .x_offset = 0, .y_offset = 0 },
        .{ .glyph_id = 4, .cluster = 9, .x_advance = 100, .y_advance = 0, .x_offset = 0, .y_offset = 0 },
    };
    var buf: [8]Stop = undefined;
    var n: usize = 0;
    const end = appendStops(&g, 0, 0, 0.1, 0, &buf, &n);
    buf[n] = .{ .at = 12, .x = end };
    n += 1;
    const s: Stops = .{ .list = buf[0..n] };
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expectEqual(@as(f32, 10), s.x(3));
    try testing.expectEqual(@as(f32, 10), s.x(5)); // inside a cluster: its start
    try testing.expectEqual(@as(f32, 40), s.width(12));
    try testing.expectEqual(@as(usize, 3), s.hit(12));
    try testing.expectEqual(@as(usize, 9), s.hit(29));
    try testing.expectEqual(@as(usize, 9), s.next(3));
    try testing.expectEqual(@as(usize, 3), s.prev(9));
    try testing.expectEqual(@as(usize, 0), s.prev(3));
    try testing.expectEqual(@as(usize, 3), s.fit(29));
    try testing.expectEqual(@as(usize, 3), s.floor(8));
    try testing.expect(!s.isStop(5) and s.isStop(9));
    // Round trips: every stop's x hits back to it.
    for (s.list) |st| try testing.expectEqual(@as(usize, st.at), s.hit(st.x));
}

// The joined entry point against the shaper itself, on the bundled faces
// (read from assets/fonts as `zig build test` runs, from the root).

fn assetFace(name: []const u8) !font.Font {
    var path: [96]u8 = undefined;
    const p = try std.fmt.bufPrint(&path, "assets/fonts/{s}", .{name});
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, p, std.heap.page_allocator, .limited(8 << 20));
    return font.Font.parse(bytes);
}

const TestShaper = struct {
    block: []u8,
    sh: Shaper,
    fn init() !*TestShaper {
        const t = try testing.allocator.create(TestShaper);
        t.block = try testing.allocator.alignedAlloc(u8, .@"16", Shaper.bytesFor(.ui));
        t.sh = Shaper.init(t.block, .ui);
        return t;
    }
    fn deinit(t: *TestShaper) void {
        testing.allocator.free(t.block);
        testing.allocator.destroy(t);
    }
};

/// The run through `shape` equals `lib/shape.zig`'s own output.
fn expectShaped(sh: *Shaper, face: *const font.Font, s: Script, text: []const u8, lang: []const u8) ![]const Glyph {
    const S = struct {
        var buf: [512]Glyph = undefined;
    };
    const got = shape(sh, face, 1, .{ .text = text, .script = s, .lang = lang }, &S.buf);
    const want = try shaper.shape(testing.allocator, face, .{ .script = otScript(s), .direction = .ltr, .language = otLanguage(lang), .features = defaultFeatures(s) }, text);
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(Glyph, want, got);
    return got;
}

test "textrun: the joined entry point gives the shaper's glyphs" {
    const t = try TestShaper.init();
    defer t.deinit();
    const sh = &t.sh;
    // A Devanagari conjunct and a pre-base vowel: fewer glyphs than code
    // points, and three clusters (क्ष, त्रि, य).
    const deva = try assetFace("NotoSansDevanagari-Regular.ttf");
    const k = try expectShaped(sh, &deva, .devanagari, "क्षत्रिय", "");
    try testing.expect(k.len < 8);
    var clusters: usize = 0;
    for (k, 0..) |g, i| {
        if (i == 0 or g.cluster != k[i - 1].cluster) clusters += 1;
    }
    try testing.expectEqual(@as(usize, 3), clusters);
    // Marathi's language system reaches the face.
    _ = try expectShaped(sh, &deva, .devanagari, "झाला", "mr");
    // A Tamil split vowel: கொ is ெ + க + ா, one cluster, the first drawn first.
    const tamil = try assetFace("NotoSansTamil-Regular.ttf");
    const ko = try expectShaped(sh, &tamil, .tamil, "கொ", "");
    try testing.expectEqual(@as(usize, 3), ko.len);
    for (ko) |g| try testing.expectEqual(@as(u32, 0), g.cluster);
    try testing.expect(ko[0].glyph_id != tamil.glyphIndex(0x0b95)); // not க first
    // Thai: sara am split, its nikhahit back on the consonant under the
    // tone mark; a tone mark stacked over an upper vowel.
    const thai = try assetFace("IBMPlexSansThai-Regular.ttf");
    const nam = try expectShaped(sh, &thai, .thai, "น้ำ", "th");
    try testing.expect(nam.len >= 3);
    const stacked = try expectShaped(sh, &thai, .thai, "ปั้น", "th");
    try testing.expectEqual(@as(usize, 4), stacked.len);
    // Myanmar medials: ကြွ (ka, medial ra before the base, medial wa).
    const mym = try assetFace("NotoSansMyanmar-Regular.ttf");
    const kya = try expectShaped(sh, &mym, .myanmar, "ကြွ", "my");
    try testing.expect(kya[0].glyph_id != mym.glyphIndex(0x1000)); // medial ra is drawn first
    // A Latin base and a combining mark the face has no precomposed form
    // of: the mark has no advance and sits by its anchor.
    const noto = try assetFace("NotoSans-Regular.ttf");
    const q = try expectShaped(sh, &noto, .latin, "q\u{301}", "");
    try testing.expectEqual(@as(usize, 2), q.len);
    try testing.expectEqual(@as(i32, 0), q[1].x_advance);
    try testing.expect(q[1].x_offset != 0 or q[1].y_offset != 0);
    try testing.expectEqual(@as(u32, 0), q[1].cluster);
    // Latin keeps simple's advances: no kerning in a shaped Latin run.
    var buf: [16]Glyph = undefined;
    const plain = simple(&noto, .{ .text = "AV", .script = .latin }, &buf);
    const av = shape(sh, &noto, 1, .{ .text = "AV\u{301}", .script = .latin }, buf[2..]);
    try testing.expectEqual(plain[0].x_advance, av[0].x_advance);
}

test "textrun: the cache returns identical runs, keyed by face and language" {
    const t = try TestShaper.init();
    defer t.deinit();
    const sh = &t.sh;
    const deva = try assetFace("NotoSansDevanagari-Regular.ttf");
    var a: [64]Glyph = undefined;
    var b: [64]Glyph = undefined;
    const first = shape(sh, &deva, 3, .{ .text = "हिन्दी", .script = .devanagari }, &a);
    try testing.expectEqual(@as(u64, 0), sh.hits);
    const again = shape(sh, &deva, 3, .{ .text = "हिन्दी", .script = .devanagari }, &b);
    try testing.expectEqual(@as(u64, 1), sh.hits);
    try testing.expectEqualSlices(Glyph, first, again);
    // Another language or face is another entry.
    _ = shape(sh, &deva, 3, .{ .text = "हिन्दी", .script = .devanagari, .lang = "mr" }, &b);
    _ = shape(sh, &deva, 4, .{ .text = "हिन्दी", .script = .devanagari }, &b);
    try testing.expectEqual(@as(u64, 1), sh.hits);
    try testing.expectEqual(@as(u64, 3), sh.misses);
    // Filling it clears it whole, and it keeps working.
    var text: [12]u8 = undefined;
    for (0..Config.ui.entries) |i| {
        const s = std.fmt.bufPrint(&text, "क{d}", .{i}) catch unreachable;
        _ = shape(sh, &deva, 3, .{ .text = s, .script = .devanagari }, &b);
    }
    try testing.expect(sh.clears > 1);
    try testing.expectEqualSlices(Glyph, first, shape(sh, &deva, 3, .{ .text = "हिन्दी", .script = .devanagari }, &b));
}

test "textrun: the fixed scratch holds the worst piece, and long runs are cut at clusters" {
    const t = try TestShaper.init();
    defer t.deinit();
    const sh = &t.sh;
    const deva = try assetFace("NotoSansDevanagari-Regular.ttf");
    // 42 viramas with nothing to sit on: each a broken cluster that gets
    // a dotted circle, the piece at its longest (126 bytes).
    var worst: [126]u8 = undefined;
    for (0..42) |i| @memcpy(worst[i * 3 ..][0..3], "्");
    _ = try expectShaped(sh, &deva, .devanagari, &worst, "");
    // A run longer than a piece: the same glyphs as its pieces, cut
    // between clusters (never a virama and its consonant apart).
    const khmer = try assetFace("NotoSansKhmer-Regular.ttf");
    var long: [400]u8 = undefined;
    var n: usize = 0;
    while (n + 18 <= long.len) : (n += 18) @memcpy(long[n..][0..18], "ស្ត្រី");
    var out: [800]Glyph = undefined;
    const g = shape(sh, &khmer, 1, .{ .text = long[0..n], .script = .khmer }, &out);
    var whole: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 18) {
        const one = shape(sh, &khmer, 1, .{ .text = "ស្ត្រី", .script = .khmer }, out[600..]);
        whole += one.len;
    }
    try testing.expectEqual(whole, g.len);
    for (g, 0..) |x, k| if (k > 0) try testing.expect(x.cluster >= g[k - 1].cluster);
}
