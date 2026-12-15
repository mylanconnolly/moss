//! OpenType Layout: GDEF, the common tables (ScriptList, FeatureList,
//! LookupList, Coverage, ClassDef) and the GSUB/GPOS lookup engine that
//! runs over a glyph buffer. Written from the OpenType specification.
//!
//! Font files are untrusted input. Every read here goes through `rd16`/
//! `rd32`/`at`, which return zero or an empty slice past the end of the
//! table they read: a malformed offset or count can make a lookup fail or
//! do something meaningless, never read outside the GSUB/GPOS/GDEF table
//! the shaper was handed. Every count used as a loop bound is clamped by
//! the bytes actually present (`clampCount`), lookup nesting is bounded
//! (`max_nesting`) and the whole run carries an operation budget
//! (`Buffer.ops`) that every lookup application and rule attempt spends,
//! so a hostile font ends in bounded time with a partial result.

const std = @import("std");

// ------------------------------------------------------------ reading

pub fn tag(comptime s: []const u8) u32 {
    if (s.len != 4) @compileError("tags are four bytes");
    return @as(u32, s[0]) << 24 | @as(u32, s[1]) << 16 | @as(u32, s[2]) << 8 | s[3];
}

pub inline fn rd16(t: []const u8, o: usize) u16 {
    if (o >= t.len or t.len - o < 2) return 0;
    return @as(u16, t[o]) << 8 | t[o + 1];
}

pub inline fn rdi16(t: []const u8, o: usize) i16 {
    return @bitCast(rd16(t, o));
}

pub inline fn rd32(t: []const u8, o: usize) u32 {
    if (o >= t.len or t.len - o < 4) return 0;
    return @as(u32, t[o]) << 24 | @as(u32, t[o + 1]) << 16 | @as(u32, t[o + 2]) << 8 | t[o + 3];
}

/// The subtable at offset `o` from the start of `t`: the rest of `t` (a
/// subtable's own extent is not recorded, so it is bounded by its parent),
/// or empty for a null (zero) or out-of-range offset.
pub inline fn at(t: []const u8, o: usize) []const u8 {
    if (o == 0 or o >= t.len) return &.{};
    return t[o..];
}

/// A record count at `count_off`, clamped to the records of `size` bytes
/// that fit between `first` and the end of `t`.
pub inline fn clampCount(t: []const u8, count_off: usize, first: usize, size: usize) usize {
    const n: usize = rd16(t, count_off);
    if (first >= t.len) return 0;
    return @min(n, (t.len - first) / size);
}

// ------------------------------------------------------------ Coverage, ClassDef

/// The coverage index of `g` in a Coverage table (formats 1 and 2), or null.
pub fn coverage(t: []const u8, g: u16) ?u16 {
    switch (rd16(t, 0)) {
        1 => {
            const n = clampCount(t, 2, 4, 2);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const v = rd16(t, 4 + mid * 2);
                if (g < v) hi = mid else if (g > v) lo = mid + 1 else return @intCast(mid);
            }
            return null;
        },
        2 => {
            const n = clampCount(t, 2, 4, 6);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const r = 4 + mid * 6;
                const start = rd16(t, r);
                const end = rd16(t, r + 2);
                if (g < start) hi = mid else if (g > end) lo = mid + 1 else {
                    const idx = @as(u32, rd16(t, r + 4)) + (g - start);
                    return if (idx > 0xffff) null else @intCast(idx);
                }
            }
            return null;
        },
        else => return null,
    }
}

/// The class of `g` in a ClassDef table (formats 1 and 2); 0 if absent.
pub fn classOf(t: []const u8, g: u16) u16 {
    switch (rd16(t, 0)) {
        1 => {
            const start = rd16(t, 2);
            const n = clampCount(t, 4, 6, 2);
            if (g < start or g - start >= n) return 0;
            return rd16(t, 6 + @as(usize, g - start) * 2);
        },
        2 => {
            const n = clampCount(t, 2, 4, 6);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const r = 4 + mid * 6;
                if (g < rd16(t, r)) hi = mid else if (g > rd16(t, r + 2)) lo = mid + 1 else return rd16(t, r + 4);
            }
            return 0;
        },
        else => return 0,
    }
}

// ------------------------------------------------------------ GDEF

/// Glyph properties: the GDEF class as lookup-flag bits (so `props &
/// flag & 0x0E` is "this lookup ignores this glyph"), what GSUB did to
/// the glyph, and the mark attachment class in the high byte.
pub const BASE: u16 = 0x02;
pub const LIGATURE: u16 = 0x04;
pub const MARK: u16 = 0x08;
pub const CLASS_MASK: u16 = 0x0E;
pub const SUBSTITUTED: u16 = 0x10;
pub const LIGATED: u16 = 0x20;
pub const MULTIPLIED: u16 = 0x40;
pub const PRESERVE: u16 = SUBSTITUTED | LIGATED | MULTIPLIED;

// Lookup flags.
pub const RIGHT_TO_LEFT: u32 = 0x1;
pub const IGNORE_FLAGS: u32 = 0x0E;
pub const USE_MARK_FILTERING_SET: u32 = 0x10;
pub const MARK_ATTACHMENT_TYPE: u32 = 0xFF00;

pub const Gdef = struct {
    class_def: []const u8 = &.{},
    mark_attach: []const u8 = &.{},
    mark_sets: []const u8 = &.{},

    pub fn init(t: []const u8) Gdef {
        if (rd16(t, 0) != 1) return .{};
        var g = Gdef{ .class_def = at(t, rd16(t, 4)), .mark_attach = at(t, rd16(t, 10)) };
        if (rd16(t, 2) >= 2) g.mark_sets = at(t, rd16(t, 12));
        return g;
    }

    pub fn hasClasses(g: Gdef) bool {
        return g.class_def.len != 0;
    }

    /// The glyph's properties from GDEF (class + mark attachment class).
    pub fn props(g: Gdef, gid: u16) u16 {
        return switch (classOf(g.class_def, gid)) {
            1 => BASE,
            2 => LIGATURE,
            3 => MARK | (@as(u16, @truncate(classOf(g.mark_attach, gid))) << 8),
            else => 0, // 0 unclassified, 4 component: neither base, ligature nor mark
        };
    }

    pub fn markSetCovers(g: Gdef, set: u32, gid: u16) bool {
        const t = g.mark_sets;
        if (rd16(t, 0) != 1) return false;
        const n = clampCount(t, 2, 4, 4);
        if (set >= n) return false;
        return coverage(at(t, rd32(t, 4 + set * 4)), gid) != null;
    }
};

// ------------------------------------------------------------ GSUB/GPOS header

pub const Layout = struct {
    t: []const u8 = &.{},
    scripts: []const u8 = &.{},
    features: []const u8 = &.{},
    lookups: []const u8 = &.{},

    pub fn init(t: []const u8) Layout {
        if (rd16(t, 0) != 1) return .{};
        return .{ .t = t, .scripts = at(t, rd16(t, 4)), .features = at(t, rd16(t, 6)), .lookups = at(t, rd16(t, 8)) };
    }

    pub fn present(l: Layout) bool {
        return l.t.len != 0;
    }

    /// The Script table for `script_tag`, if the font has one.
    pub fn findScript(l: Layout, script_tag: u32) ?[]const u8 {
        const n = clampCount(l.scripts, 0, 2, 6);
        for (0..n) |i| {
            const r = 2 + i * 6;
            if (rd32(l.scripts, r) == script_tag) return at(l.scripts, rd16(l.scripts, r + 4));
        }
        return null;
    }

    /// The LangSys for `lang` in a Script table, falling back to its
    /// default LangSys (empty when there is neither).
    pub fn langSys(script: []const u8, lang: ?u32) []const u8 {
        if (lang) |want| {
            const n = clampCount(script, 2, 4, 6);
            for (0..n) |i| {
                const r = 4 + i * 6;
                if (rd32(script, r) == want) {
                    const ls = at(script, rd16(script, r + 4));
                    if (ls.len != 0) return ls;
                }
            }
        }
        return at(script, rd16(script, 0));
    }

    pub fn featureCount(l: Layout) usize {
        return clampCount(l.features, 0, 2, 6);
    }

    pub fn featureTag(l: Layout, fi: usize) u32 {
        if (fi >= l.featureCount()) return 0;
        return rd32(l.features, 2 + fi * 6);
    }

    /// The Feature table of feature index `fi`.
    pub fn feature(l: Layout, fi: usize) []const u8 {
        if (fi >= l.featureCount()) return &.{};
        return at(l.features, rd16(l.features, 2 + fi * 6 + 4));
    }

    /// The feature index for `ftag` among a LangSys's features, or null.
    pub fn findFeature(l: Layout, ls: []const u8, ftag: u32) ?u16 {
        const n = clampCount(ls, 4, 6, 2);
        for (0..n) |i| {
            const fi = rd16(ls, 6 + i * 2);
            if (l.featureTag(fi) == ftag) return fi;
        }
        return null;
    }

    pub fn requiredFeature(ls: []const u8) ?u16 {
        if (ls.len < 4) return null;
        const fi = rd16(ls, 2);
        return if (fi == 0xffff) null else fi;
    }

    pub fn lookupCount(l: Layout) usize {
        return clampCount(l.lookups, 0, 2, 2);
    }

    pub fn lookup(l: Layout, li: usize) Lookup {
        if (li >= l.lookupCount()) return .{};
        return Lookup.init(at(l.lookups, rd16(l.lookups, 2 + li * 2)));
    }
};

pub const Lookup = struct {
    t: []const u8 = &.{},
    kind: u16 = 0,
    flag: u16 = 0,
    mark_set: u16 = 0,
    n_sub: usize = 0,

    fn init(t: []const u8) Lookup {
        var l = Lookup{ .t = t, .kind = rd16(t, 0), .flag = rd16(t, 2), .n_sub = clampCount(t, 4, 6, 2) };
        if (l.flag & USE_MARK_FILTERING_SET != 0) l.mark_set = rd16(t, 6 + l.n_sub * 2);
        return l;
    }

    pub fn props(l: Lookup) u32 {
        return @as(u32, l.flag) | (@as(u32, l.mark_set) << 16);
    }

    pub fn sub(l: Lookup, i: usize) []const u8 {
        return at(l.t, rd16(l.t, 6 + i * 2));
    }

    /// Subtable `i` with any Extension wrapper (GSUB 7 / GPOS 9) removed,
    /// and its real lookup type.
    pub fn resolved(l: Lookup, i: usize, ext_kind: u16) struct { t: []const u8, kind: u16 } {
        const s = l.sub(i);
        if (l.kind == ext_kind and rd16(s, 0) == 1) {
            const k = rd16(s, 2);
            if (k == ext_kind) return .{ .t = &.{}, .kind = 0 }; // an extension of an extension
            return .{ .t = at(s, rd32(s, 4)), .kind = k };
        }
        return .{ .t = s, .kind = l.kind };
    }

    /// The lookup's type after unwrapping extensions (from subtable 0).
    pub fn realKind(l: Lookup, ext_kind: u16) u16 {
        if (l.kind != ext_kind or l.n_sub == 0) return l.kind;
        return l.resolved(0, ext_kind).kind;
    }
};

// ------------------------------------------------------------ the buffer

/// One glyph of the run being shaped.
pub const Info = struct {
    cp: u32 = 0, // the code point it came from (for glyphs from GSUB, the source's)
    cluster: u32 = 0,
    mask: u32 = 0, // which features apply here
    gid: u16 = 0,
    props: u16 = 0, // glyph props (see BASE ... MULTIPLIED, mark attachment class << 8)
    /// Ligature tracking: bits 5..7 the ligature id, bit 4 "this is the
    /// ligature itself", bits 0..3 its component count (ligature) or the
    /// component a mark sits on (marks; 0 = none).
    lig: u8 = 0,
    syllable: u8 = 0, // a shaper's syllable serial (and type)
    cat: u8 = 0, // a shaper's category
    spos: u8 = 0, // a shaper's position
    ccc: u8 = 0, // canonical combining class (shapers may adjust it)
    uflags: u8 = 0, // UF_* below
    aux: u16 = 0, // a shaper's per-glyph scratch
};

// uflags: the coarse general category in bits 0..2, then:
pub const UF_IGNORABLE: u8 = 0x08; // Default_Ignorable_Code_Point (and not hidden)
pub const UF_CONTINUATION: u8 = 0x10; // joins the previous grapheme
pub const UF_ZWJ: u8 = 0x20;
pub const UF_ZWNJ: u8 = 0x40;
pub const UF_HIDDEN: u8 = 0x80; // ignorable that matching never sees past (CGJ etc.)
pub const GC_MASK: u8 = 0x07;
pub const GC_MN: u8 = 1;
pub const GC_MC: u8 = 2;
pub const GC_ME: u8 = 3;

pub fn ligId(i: Info) u8 {
    return i.lig >> 5;
}
pub fn isLigBase(i: Info) bool {
    return i.lig & 0x10 != 0;
}
pub fn ligComp(i: Info) u8 {
    return if (isLigBase(i)) 0 else i.lig & 0x0F;
}
pub fn ligNumComps(i: Info) u8 {
    if (i.props & LIGATURE != 0 and isLigBase(i)) return i.lig & 0x0F;
    return 1;
}
fn setLigForLigature(i: *Info, id: u8, n: usize) void {
    i.lig = (id << 5) | 0x10 | @as(u8, @intCast(@min(n, 15)));
}
fn setLigForMark(i: *Info, id: u8, comp: usize) void {
    i.lig = (id << 5) | @as(u8, @intCast(@min(comp, 15)));
}
pub fn isMark(i: Info) bool {
    return i.props & MARK != 0;
}

/// A glyph's position, in font units. `chain` is the relative index of
/// the glyph it is attached to (0 = none), `attach` its kind.
pub const Pos = struct {
    x_advance: i32 = 0,
    y_advance: i32 = 0,
    x_offset: i32 = 0,
    y_offset: i32 = 0,
    chain: i16 = 0,
    attach: u8 = 0,
};
pub const ATTACH_MARK: u8 = 1;
pub const ATTACH_CURSIVE: u8 = 2;

pub const BufError = error{OutOfMemory};

/// The glyph run under transformation. GSUB passes stream `info` into
/// `out` (so a glyph can become several, or several one) and swap; the
/// logical sequence mid-pass is `out[0..out_len] ++ info[idx..len]`.
pub const Buffer = struct {
    a: std.mem.Allocator,
    info: []Info,
    out: []Info,
    pos: []Pos = &.{},
    len: usize = 0,
    out_len: usize = 0,
    idx: usize = 0,
    have_output: bool = false,
    /// Hard ceiling on the glyph count (multiple substitution stops
    /// applying beyond it).
    max_len: usize,
    /// The operation budget (see the file comment).
    ops: i64,
    next_lig_id: u8 = 1,
    backward: bool = false, // the run's direction is right to left

    pub fn init(a: std.mem.Allocator, n: usize, max_len: usize) BufError!Buffer {
        const cap = @max(n + n / 2 + 16, 32);
        const info = try a.alloc(Info, cap);
        errdefer a.free(info);
        const out = try a.alloc(Info, cap);
        return .{ .a = a, .info = info, .out = out, .max_len = @max(max_len, cap), .ops = @intCast(@max(n * 256, 1 << 16)) };
    }

    pub fn deinit(b: *Buffer) void {
        b.a.free(b.info);
        b.a.free(b.out);
        if (b.pos.len != 0) b.a.free(b.pos);
    }

    /// Room for `n` glyphs in both arrays (bounded by max_len).
    pub fn ensure(b: *Buffer, n: usize) bool {
        if (n <= b.info.len and n <= b.out.len) return true;
        if (n > b.max_len) return false;
        const cap = @min(@max(n, b.info.len * 2), b.max_len);
        const ni = b.a.realloc(b.info, cap) catch return false;
        b.info = ni;
        const no = b.a.realloc(b.out, cap) catch return false;
        b.out = no;
        return true;
    }

    pub fn clearOutput(b: *Buffer) void {
        b.have_output = true;
        b.out_len = 0;
        b.idx = 0;
    }

    /// End a streaming pass: the rest of `info` follows `out`, which
    /// becomes the buffer.
    pub fn sync(b: *Buffer) void {
        std.debug.assert(b.have_output);
        const rest = b.len - b.idx;
        if (b.out_len + rest <= b.out.len) {
            @memcpy(b.out[b.out_len .. b.out_len + rest], b.info[b.idx..b.len]);
            b.out_len += rest;
        }
        const t = b.info;
        b.info = b.out;
        b.out = t;
        b.len = b.out_len;
        b.have_output = false;
        b.out_len = 0;
        b.idx = 0;
    }

    pub fn cur(b: *Buffer) *Info {
        return &b.info[b.idx];
    }

    /// Glyphs before the cursor (the output so far, or in place).
    pub fn backLen(b: *const Buffer) usize {
        return if (b.have_output) b.out_len else b.idx;
    }
    pub fn back(b: *Buffer, i: usize) *Info {
        return if (b.have_output) &b.out[i] else &b.info[i];
    }

    pub fn nextGlyph(b: *Buffer) void {
        if (b.have_output) {
            b.out[b.out_len] = b.info[b.idx];
            b.out_len += 1;
        }
        b.idx += 1;
    }

    pub fn skipGlyph(b: *Buffer) void {
        b.idx += 1;
    }

    /// Copy the current glyph to the output as `gid` without advancing.
    pub fn outputGlyph(b: *Buffer, gid: u16) bool {
        if (!b.ensure(b.out_len + 1 + (b.len - b.idx))) return false;
        var i = b.info[b.idx];
        i.gid = gid;
        b.out[b.out_len] = i;
        b.out_len += 1;
        return true;
    }

    pub fn replaceGlyph(b: *Buffer, gid: u16) void {
        if (b.have_output) {
            var i = b.info[b.idx];
            i.gid = gid;
            b.out[b.out_len] = i;
            b.out_len += 1;
        } else b.info[b.idx].gid = gid;
        b.idx += 1;
    }

    /// Move the cursor to logical position `i` (counted in the logical
    /// sequence `out ++ info[idx..]`), shuttling glyphs between the arrays.
    pub fn moveTo(b: *Buffer, i: usize) bool {
        if (!b.have_output) {
            if (i > b.len) return false;
            b.idx = i;
            return true;
        }
        if (b.out_len < i) {
            const n = i - b.out_len;
            if (b.idx + n > b.len or b.out_len + n > b.out.len) return false;
            @memcpy(b.out[b.out_len .. b.out_len + n], b.info[b.idx .. b.idx + n]);
            b.idx += n;
            b.out_len += n;
        } else if (b.out_len > i) {
            const n = b.out_len - i;
            if (b.idx < n) {
                // Make room before idx: shift the unread input right.
                const shift = n - b.idx;
                if (!b.ensure(b.len + shift)) return false;
                std.mem.copyBackwards(Info, b.info[b.idx + shift .. b.len + shift], b.info[b.idx..b.len]);
                b.len += shift;
                b.idx += shift;
            }
            b.idx -= n;
            b.out_len -= n;
            @memcpy(b.info[b.idx .. b.idx + n], b.out[b.out_len .. b.out_len + n]);
        }
        return true;
    }

    /// Give glyphs [start, end) of `info` one cluster value (the least),
    /// extending the range over neighbours that already share a boundary
    /// cluster so clusters stay contiguous.
    pub fn mergeClusters(b: *Buffer, start_in: usize, end_in: usize) void {
        var start = start_in;
        var end = end_in;
        if (end <= start + 1) return;
        var c: u32 = b.info[start].cluster;
        for (b.info[start + 1 .. end]) |g| c = @min(c, g.cluster);
        while (end < b.len and b.info[end - 1].cluster == b.info[end].cluster) end += 1;
        while (start > b.idx and b.info[start - 1].cluster == b.info[start].cluster) start -= 1;
        // Reaching the cursor: the glyphs already output may share it.
        if (b.have_output and start == b.idx and b.idx < b.len) {
            var k = b.out_len;
            while (k > 0 and b.out[k - 1].cluster == b.info[start].cluster) : (k -= 1) b.out[k - 1].cluster = c;
        } else if (!b.have_output) {
            while (start > 0 and b.info[start - 1].cluster == b.info[start].cluster) start -= 1;
        }
        for (b.info[start..end]) |*g| g.cluster = c;
    }

    /// The same over output glyphs [start, end).
    pub fn mergeOutClusters(b: *Buffer, start_in: usize, end_in: usize) void {
        var start = start_in;
        var end = end_in;
        if (end <= start + 1) return;
        var c: u32 = b.out[start].cluster;
        for (b.out[start + 1 .. end]) |g| c = @min(c, g.cluster);
        while (start > 0 and b.out[start - 1].cluster == b.out[start].cluster) start -= 1;
        while (end < b.out_len and b.out[end - 1].cluster == b.out[end].cluster) end += 1;
        if (end == b.out_len) {
            var k = b.idx;
            while (k < b.len and b.info[k].cluster == b.out[end - 1].cluster) : (k += 1) b.info[k].cluster = c;
        }
        for (b.out[start..end]) |*g| g.cluster = c;
    }

    /// Drop the current glyph (an empty multiple substitution), folding
    /// its cluster into a neighbour so no cluster value disappears.
    pub fn deleteGlyph(b: *Buffer) void {
        const c = b.info[b.idx].cluster;
        if (b.idx + 1 < b.len and b.info[b.idx + 1].cluster == c) {
            b.idx += 1;
            return;
        }
        if (b.out_len > 0) {
            const prev = b.out[b.out_len - 1].cluster;
            if (c < prev) {
                var k = b.out_len;
                while (k > 0 and b.out[k - 1].cluster == prev) : (k -= 1) b.out[k - 1].cluster = c;
            }
        } else if (b.idx + 1 < b.len) {
            b.mergeClusters(b.idx, b.idx + 2);
        }
        b.idx += 1;
    }

    pub fn allocLigId(b: *Buffer) u8 {
        const id = b.next_lig_id;
        b.next_lig_id = if (id >= 7) 1 else id + 1;
        return id;
    }
};

// ------------------------------------------------------------ applying lookups

pub const max_nesting = 8;
pub const max_context = 64;

pub const Table = enum { gsub, gpos };

/// What a pass of one lookup needs: the tables, the mask and flags it runs
/// under, and the shaper-supplied pieces of the font.
pub const Ctx = struct {
    buf: *Buffer,
    layout: Layout,
    gdef: Gdef,
    table: Table,
    /// Glyph props of a glyph that has just been produced by GSUB (GDEF,
    /// or kept from before when the font has no GDEF classes).
    lookup_mask: u32 = 1,
    lookup_props: u32 = 0,
    lookup_index: usize = 0,
    auto_zwj: bool = true,
    auto_zwnj: bool = true,
    per_syllable: bool = false,
    value: u32 = 1, // the feature value (alternate index for GSUB 3)
    depth: u8 = 0,
    num_glyphs: u16 = 0xffff,

    fn spend(c: *Ctx, n: i64) bool {
        c.buf.ops -= n;
        return c.buf.ops > 0;
    }

    pub fn checkGlyph(c: *const Ctx, i: Info, lookup_props: u32) bool {
        const gp: u32 = i.props;
        if (gp & lookup_props & IGNORE_FLAGS != 0) return false;
        if (gp & MARK != 0) {
            if (lookup_props & USE_MARK_FILTERING_SET != 0) return c.gdef.markSetCovers(lookup_props >> 16, i.gid);
            if (lookup_props & MARK_ATTACHMENT_TYPE != 0) return (lookup_props & MARK_ATTACHMENT_TYPE) == (gp & MARK_ATTACHMENT_TYPE);
        }
        return true;
    }

    /// The glyph props for a glyph GSUB just put in place.
    fn newProps(c: *const Ctx, old: u16, gid: u16, extra: u16) u16 {
        if (c.gdef.hasClasses()) return c.gdef.props(gid) | (old & PRESERVE) | extra | SUBSTITUTED;
        return old | extra | SUBSTITUTED;
    }

    fn setGlyph(c: *const Ctx, i: *Info, gid: u16, extra: u16) void {
        i.props = c.newProps(i.props, gid, extra);
        i.gid = gid;
    }
};

// --- matching sequences of glyphs past what a lookup ignores

const Skip = enum { no, maybe, yes };
const Match = enum { no, maybe, yes };

/// How a context rule's values are compared with glyphs: glyph ids,
/// classes in a ClassDef, or Coverage offsets from the subtable start.
pub const Matcher = struct {
    kind: enum { glyph, class, coverage } = .glyph,
    data: []const u8 = &.{}, // the ClassDef, or the subtable coverages are relative to

    fn matches(m: Matcher, value: u16, g: u16) bool {
        return switch (m.kind) {
            .glyph => value == g,
            .class => classOf(m.data, g) == value,
            .coverage => coverage(at(m.data, value), g) != null,
        };
    }
};

/// Walks forward through `info` or backward through the glyphs before
/// the cursor, skipping what the lookup ignores.
const Skippy = struct {
    c: *Ctx,
    i: usize, // current index (the last accepted glyph)
    end: usize, // forward: limit in info; backward: unused
    num_items: usize,
    mask: u32,
    lookup_props: u32,
    ignore_zwj: bool,
    ignore_zwnj: bool,
    syllable: u8,
    values: []const u8 = &.{}, // u16 array the matcher compares against
    matcher: ?Matcher = null,
    vi: usize = 0, // index of the next value

    fn init(c: *Ctx, start: usize, num_items: usize, in_context: bool) Skippy {
        const b = c.buf;
        const syl: u8 = if (c.per_syllable and b.idx < b.len) b.info[b.idx].syllable else 0;
        return .{
            .c = c,
            .i = start,
            .end = b.len,
            .num_items = num_items,
            .mask = if (in_context) 0xffff_ffff else c.lookup_mask,
            .lookup_props = c.lookup_props,
            .ignore_zwnj = c.table == .gpos or (in_context and c.auto_zwnj),
            .ignore_zwj = c.table == .gpos or in_context or c.auto_zwj,
            .syllable = syl,
        };
    }

    fn maySkip(s: *const Skippy, info: Info) Skip {
        if (!s.c.checkGlyph(info, s.lookup_props)) return .yes;
        if (info.uflags & UF_IGNORABLE != 0 and info.uflags & UF_HIDDEN == 0 and
            (s.ignore_zwnj or info.uflags & UF_ZWNJ == 0) and
            (s.ignore_zwj or info.uflags & UF_ZWJ == 0)) return .maybe;
        return .no;
    }

    fn mayMatch(s: *const Skippy, info: Info) Match {
        if (info.mask & s.mask == 0) return .no;
        if (s.syllable != 0 and s.syllable != info.syllable) return .no;
        if (s.matcher) |m| {
            return if (m.matches(rd16(s.values, s.vi * 2), info.gid)) .yes else .no;
        }
        return .maybe;
    }

    fn accept(s: *Skippy, info: Info) ?bool {
        const sk = s.maySkip(info);
        if (sk == .yes) return null;
        const m = s.mayMatch(info);
        if (m == .yes or (m == .maybe and sk == .no)) {
            s.num_items -= 1;
            s.vi += 1;
            return true;
        }
        if (sk == .no) return false;
        return null;
    }

    fn next(s: *Skippy) bool {
        const b = s.c.buf;
        while (s.i + s.num_items < s.end) {
            s.i += 1;
            if (s.accept(b.info[s.i])) |r| return r;
        }
        return false;
    }

    /// Backward over the glyphs before the cursor; `i` counts down from
    /// the starting index, which is one past the first glyph examined.
    fn prev(s: *Skippy) bool {
        const b = s.c.buf;
        while (s.i >= s.num_items and s.i > 0) {
            s.i -= 1;
            if (s.accept(b.back(s.i).*)) |r| return r;
        }
        return false;
    }
};

const MatchResult = struct {
    count: usize,
    positions: [max_context]usize,
    end: usize, // index in info one past the last matched glyph
    total_components: usize,
};

/// Match the input sequence at the cursor: the current glyph (already
/// known to match) and `n - 1` more, compared with `values`.
fn matchInput(c: *Ctx, n: usize, values: []const u8, m: Matcher, r: *MatchResult) bool {
    if (n > max_context or n == 0) return false;
    if (!c.spend(@intCast(n))) return false;
    const b = c.buf;
    var s = Skippy.init(c, b.idx, n - 1, false);
    s.values = values;
    s.matcher = m;
    r.positions[0] = b.idx;
    const first = b.info[b.idx];
    const first_id = ligId(first);
    const first_comp = ligComp(first);
    var total = @as(usize, ligNumComps(first));
    var k: usize = 1;
    while (k < n) : (k += 1) {
        if (!s.next()) return false;
        const g = b.info[s.i];
        r.positions[k] = s.i;
        // Do not ligate marks that sit on different components of an
        // earlier ligature: a mark sitting on a component only goes with
        // glyphs on that same component.
        const id = ligId(g);
        const comp = ligComp(g);
        if (first_id != 0 and first_comp != 0) {
            if (id != first_id or comp != first_comp) return false;
        } else if (id != 0 and comp != 0 and id != first_id) return false;
        total += ligNumComps(g);
    }
    r.count = n;
    r.end = s.i + 1;
    r.total_components = total;
    return true;
}

fn matchBacktrack(c: *Ctx, n: usize, values: []const u8, m: Matcher) bool {
    if (n == 0) return true;
    if (!c.spend(@intCast(n))) return false;
    var s = Skippy.init(c, c.buf.backLen(), n, true);
    s.values = values;
    s.matcher = m;
    var k: usize = 0;
    while (k < n) : (k += 1) if (!s.prev()) return false;
    return true;
}

fn matchLookahead(c: *Ctx, n: usize, values: []const u8, m: Matcher, start: usize) bool {
    if (n == 0) return true;
    if (!c.spend(@intCast(n))) return false;
    var s = Skippy.init(c, start - 1, n, true);
    s.values = values;
    s.matcher = m;
    var k: usize = 0;
    while (k < n) : (k += 1) if (!s.next()) return false;
    return true;
}

/// Run a rule's nested lookups (SequenceLookupRecords: `nrec` × (seq
/// index, lookup index) at `recs`) over the matched input, then leave
/// the cursor after it.
fn applyRecords(c: *Ctx, r: *MatchResult, recs: []const u8, nrec: usize) void {
    const b = c.buf;
    var count = r.count;
    var pos = r.positions;
    var end: isize = undefined;
    if (b.have_output) {
        // To logical positions: out[0..out_len] ++ info[idx..].
        const base: isize = @as(isize, @intCast(b.out_len)) - @as(isize, @intCast(b.idx));
        for (pos[0..count]) |*p| p.* = @intCast(@as(isize, @intCast(p.*)) + base);
        end = @as(isize, @intCast(r.end)) + base;
    } else end = @intCast(r.end);

    var k: usize = 0;
    while (k < nrec and count > 0) : (k += 1) {
        if (!c.spend(1)) break;
        const seq = rd16(recs, k * 4);
        const li = rd16(recs, k * 4 + 2);
        if (seq >= count) continue;
        const orig_len: isize = @intCast(b.backLen() + b.len - b.idx);
        if (!b.moveTo(pos[seq])) break;
        if (!recurse(c, li)) continue;
        if (!b.have_output) continue; // GPOS: no glyph count change
        const new_len: isize = @intCast(b.backLen() + b.len - b.idx);
        var delta = new_len - orig_len;
        if (delta == 0) continue;
        end += delta;
        if (end < @as(isize, @intCast(pos[seq]))) {
            // A ligature ate beyond the matched input: keep the end sane.
            delta += @as(isize, @intCast(pos[seq])) - end;
            end = @intCast(pos[seq]);
        }
        var nxt: usize = seq + 1;
        if (delta > 0) {
            const d: usize = @intCast(delta);
            if (count + d > max_context) break;
            // The glyph at `seq` became 1 + d glyphs: open d positions.
            std.mem.copyBackwards(usize, pos[nxt + d .. count + d], pos[nxt..count]);
            for (nxt..nxt + d) |j| pos[j] = pos[j - 1] + 1;
            nxt += d;
            count += d;
            for (pos[nxt..count]) |*p| p.* = @intCast(@as(isize, @intCast(p.*)) + delta);
        } else {
            // Glyphs after `seq` were consumed: drop their positions.
            const want: usize = @intCast(-delta);
            const d = @min(want, count - nxt);
            std.mem.copyForwards(usize, pos[nxt .. count - d], pos[nxt + d .. count]);
            count -= d;
            for (pos[nxt..count]) |*p| p.* = @intCast(@as(isize, @intCast(p.*)) + delta);
        }
    }
    _ = b.moveTo(@intCast(@max(end, 0)));
}

/// Apply lookup `li` at the cursor (a nested lookup of a context rule).
fn recurse(c: *Ctx, li: u16) bool {
    if (c.depth >= max_nesting) return false;
    if (c.buf.idx >= c.buf.len) return false;
    const l = c.layout.lookup(li);
    const saved_props = c.lookup_props;
    const saved_index = c.lookup_index;
    c.lookup_props = l.props();
    c.lookup_index = li;
    c.depth += 1;
    defer {
        c.depth -= 1;
        c.lookup_props = saved_props;
        c.lookup_index = saved_index;
    }
    return applyLookupAt(c, l);
}

/// Try each subtable of `l` at the cursor until one applies.
pub fn applyLookupAt(c: *Ctx, l: Lookup) bool {
    const ext: u16 = if (c.table == .gsub) 7 else 9;
    var i: usize = 0;
    while (i < l.n_sub) : (i += 1) {
        if (!c.spend(1)) return false;
        const s = l.resolved(i, ext);
        const ok = switch (c.table) {
            .gsub => applyGsub(c, s.kind, s.t),
            .gpos => applyGpos(c, s.kind, s.t),
        };
        if (ok) return true;
    }
    return false;
}

/// Run one lookup over the whole buffer (a GSUB or GPOS pass).
pub fn applyLookup(c: *Ctx, li: usize) void {
    const b = c.buf;
    const l = c.layout.lookup(li);
    c.lookup_props = l.props();
    c.lookup_index = li;
    c.depth = 0;
    if (b.len == 0 or l.n_sub == 0) return;
    if (c.table == .gsub and l.realKind(7) == 8) {
        // Reverse chaining: in place, last glyph first.
        b.have_output = false;
        var i: usize = b.len;
        while (i > 0) {
            i -= 1;
            b.idx = i;
            if (!c.spend(1)) break;
            const g = b.info[i];
            if (g.mask & c.lookup_mask != 0 and c.checkGlyph(g, c.lookup_props)) {
                var k: usize = 0;
                while (k < l.n_sub) : (k += 1) {
                    const s = l.resolved(k, 7);
                    if (s.kind == 8 and reverseChain(c, s.t)) break;
                }
            }
        }
        b.idx = 0;
        return;
    }
    if (c.table == .gsub) b.clearOutput() else {
        b.have_output = false;
        b.idx = 0;
    }
    while (b.idx < b.len) {
        if (!c.spend(1)) {
            // Out of budget: leave the rest untouched.
            break;
        }
        const g = b.info[b.idx];
        if (g.mask & c.lookup_mask != 0 and c.checkGlyph(g, c.lookup_props) and applyLookupAt(c, l)) continue;
        b.nextGlyph();
    }
    if (c.table == .gsub) b.sync() else b.idx = 0;
}

// --- GSUB

fn applyGsub(c: *Ctx, kind: u16, t: []const u8) bool {
    const b = c.buf;
    const g = b.info[b.idx].gid;
    switch (kind) {
        1 => { // single
            const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
            const ng: u16 = switch (rd16(t, 0)) {
                1 => g +% rd16(t, 4),
                2 => blk: {
                    if (ci >= clampCount(t, 4, 6, 2)) return false;
                    break :blk rd16(t, 6 + @as(usize, ci) * 2);
                },
                else => return false,
            };
            c.setGlyph(b.cur(), ng, 0);
            b.replaceGlyph(ng);
            return true;
        },
        2 => { // multiple
            if (rd16(t, 0) != 1) return false;
            const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
            if (ci >= clampCount(t, 4, 6, 2)) return false;
            const seq = at(t, rd16(t, 6 + @as(usize, ci) * 2));
            const n = clampCount(seq, 0, 2, 2);
            if (n == 1) {
                const ng = rd16(seq, 2);
                c.setGlyph(b.cur(), ng, 0);
                b.replaceGlyph(ng);
                return true;
            }
            if (n == 0) {
                // Spec-forbidden but used: delete the glyph.
                if (!b.have_output) return false;
                b.deleteGlyph();
                return true;
            }
            if (!b.have_output) return false;
            if (!b.ensure(b.out_len + n + (b.len - b.idx))) return false;
            // A glyph that is (part of) a ligature keeps that identity;
            // otherwise each output is numbered as a component of the
            // sequence (so marks attach to its first glyph).
            const in_lig = ligId(b.cur().*);
            for (0..n) |k| {
                const ng = rd16(seq, 2 + k * 2);
                var i = b.info[b.idx];
                c.setGlyph(&i, ng, MULTIPLIED);
                if (in_lig == 0) setLigForMark(&i, 0, k);
                b.out[b.out_len] = i;
                b.out_len += 1;
            }
            b.skipGlyph();
            return true;
        },
        3 => { // alternate
            if (rd16(t, 0) != 1) return false;
            const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
            if (ci >= clampCount(t, 4, 6, 2)) return false;
            const set = at(t, rd16(t, 6 + @as(usize, ci) * 2));
            const n = clampCount(set, 0, 2, 2);
            if (c.value == 0 or c.value > n) return false;
            const ng = rd16(set, 2 + (c.value - 1) * 2);
            c.setGlyph(b.cur(), ng, 0);
            b.replaceGlyph(ng);
            return true;
        },
        4 => return ligature(c, t, g),
        5 => return context(c, t, g),
        6 => return chainContext(c, t, g),
        else => return false, // 8 is only run as its own reverse pass; 7 unwrapped
    }
}

fn ligature(c: *Ctx, t: []const u8, g: u16) bool {
    if (rd16(t, 0) != 1) return false;
    const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
    if (ci >= clampCount(t, 4, 6, 2)) return false;
    const set = at(t, rd16(t, 6 + @as(usize, ci) * 2));
    const n = clampCount(set, 0, 2, 2);
    for (0..n) |k| {
        if (!c.spend(1)) return false;
        const lig = at(set, rd16(set, 2 + k * 2));
        const comps: usize = rd16(lig, 2);
        if (comps == 0 or comps > max_context) continue;
        if (lig.len < 4 + (comps - 1) * 2) continue;
        var r: MatchResult = undefined;
        if (comps == 1) {
            r.count = 1;
            r.positions[0] = c.buf.idx;
            r.end = c.buf.idx + 1;
            r.total_components = ligNumComps(c.buf.info[c.buf.idx]);
        } else if (!matchInput(c, comps, lig[4..], .{}, &r)) continue;
        ligate(c, &r, rd16(lig, 0));
        return true;
    }
    return false;
}

/// Replace the matched glyphs by one ligature glyph. Marks skipped over
/// between the components stay, after the ligature, remembering which
/// component they were on (for mark-to-ligature positioning).
fn ligate(c: *Ctx, r: *const MatchResult, lig_gid: u16) void {
    const b = c.buf;
    if (!b.have_output) return;
    const first = b.info[r.positions[0]];
    var is_base_lig = first.props & BASE != 0;
    var is_mark_lig = first.props & MARK != 0;
    for (r.positions[1..r.count]) |p| {
        if (b.info[p].props & MARK == 0) {
            is_base_lig = false;
            is_mark_lig = false;
            break;
        }
    }
    const is_lig = !is_base_lig and !is_mark_lig;
    const klass: u16 = if (is_lig) LIGATURE else 0;
    const lig_id: u8 = if (is_lig) b.allocLigId() else 0;
    var last_lig_id = ligId(b.info[b.idx]);
    var last_num = @as(usize, ligNumComps(b.info[b.idx]));
    var so_far = last_num;

    b.mergeClusters(b.idx, r.end);
    const cur = b.cur();
    if (is_lig) {
        setLigForLigature(cur, lig_id, r.total_components);
        // A ligature formed from a nonspacing mark is not one any more.
        if (cur.uflags & GC_MASK == GC_MN) cur.uflags &= ~GC_MASK;
    }
    if (c.gdef.hasClasses()) {
        c.setGlyph(cur, lig_gid, LIGATED);
    } else {
        cur.props = (cur.props & ~CLASS_MASK) | klass | LIGATED | SUBSTITUTED;
        if (klass == 0) cur.props |= first.props & CLASS_MASK;
        cur.gid = lig_gid;
    }
    b.nextGlyph();

    for (1..r.count) |k| {
        while (b.idx < r.positions[k] and b.idx < b.len) {
            if (is_lig) {
                const m = b.cur();
                var this_comp: usize = ligComp(m.*);
                if (this_comp == 0) this_comp = last_num;
                const new_comp = so_far - last_num + @min(this_comp, last_num);
                setLigForMark(m, lig_id, new_comp);
            }
            b.nextGlyph();
        }
        if (b.idx >= b.len) return;
        last_lig_id = ligId(b.info[b.idx]);
        last_num = ligNumComps(b.info[b.idx]);
        so_far += last_num;
        b.skipGlyph();
    }
    if (!is_mark_lig and last_lig_id != 0) {
        // Marks after the last component that were on a component of it.
        var i = b.idx;
        while (i < b.len and ligId(b.info[i]) == last_lig_id) : (i += 1) {
            const this_comp: usize = ligComp(b.info[i]);
            if (this_comp == 0) break;
            const new_comp = so_far - last_num + @min(this_comp, last_num);
            setLigForMark(&b.info[i], lig_id, new_comp);
        }
    }
}

// --- contexts (GSUB 5/6, GPOS 7/8)

/// One rule: input values (excluding the first glyph), the rule's
/// lookup records, and optional backtrack/lookahead.
const Rule = struct {
    back: []const u8 = &.{},
    nback: usize = 0,
    input: []const u8 = &.{},
    ninput: usize = 0, // including the first glyph
    ahead: []const u8 = &.{},
    nahead: usize = 0,
    recs: []const u8 = &.{},
    nrec: usize = 0,
};

fn tryRule(c: *Ctx, rule: Rule, mb: Matcher, mi: Matcher, ma: Matcher) bool {
    if (!c.spend(1)) return false;
    var r: MatchResult = undefined;
    if (rule.ninput == 0) return false;
    if (rule.ninput == 1) {
        r.count = 1;
        r.positions[0] = c.buf.idx;
        r.end = c.buf.idx + 1;
        r.total_components = 1;
    } else if (!matchInput(c, rule.ninput, rule.input, mi, &r)) return false;
    if (!matchLookahead(c, rule.nahead, rule.ahead, ma, r.end)) return false;
    if (!matchBacktrack(c, rule.nback, rule.back, mb)) return false;
    applyRecords(c, &r, rule.recs, rule.nrec);
    return true;
}

/// A (non-chained) rule at `t`: glyphCount, seqLookupCount, input[], records.
fn plainRule(t: []const u8) Rule {
    const n: usize = rd16(t, 0);
    const nrec: usize = rd16(t, 2);
    if (n == 0 or n > max_context) return .{};
    const input = at(t, 4);
    const recs_off = 4 + (n - 1) * 2;
    if (recs_off > t.len) return .{};
    return .{ .input = input, .ninput = n, .recs = t[@min(recs_off, t.len)..], .nrec = @min(nrec, (t.len - @min(recs_off, t.len)) / 4) };
}

/// A chained rule at `t`: backtrack, input, lookahead, records.
fn chainRule(t: []const u8) Rule {
    var o: usize = 0;
    const nb: usize = rd16(t, o);
    const back = at(t, o + 2);
    o += 2 + nb * 2;
    const ni: usize = rd16(t, o);
    const input = at(t, o + 2);
    if (ni == 0 or ni > max_context or nb > max_context) return .{};
    o += 2 + (ni - 1) * 2;
    const na: usize = rd16(t, o);
    const ahead = at(t, o + 2);
    if (na > max_context) return .{};
    o += 2 + na * 2;
    const nr: usize = rd16(t, o);
    o += 2;
    if (o > t.len) return .{};
    return .{ .back = back, .nback = nb, .input = input, .ninput = ni, .ahead = ahead, .nahead = na, .recs = t[o..], .nrec = @min(nr, (t.len - o) / 4) };
}

fn context(c: *Ctx, t: []const u8, g: u16) bool {
    switch (rd16(t, 0)) {
        1 => {
            const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
            if (ci >= clampCount(t, 4, 6, 2)) return false;
            const set = at(t, rd16(t, 6 + @as(usize, ci) * 2));
            const n = clampCount(set, 0, 2, 2);
            for (0..n) |k| if (tryRule(c, plainRule(at(set, rd16(set, 2 + k * 2))), .{}, .{}, .{})) return true;
            return false;
        },
        2 => {
            _ = coverage(at(t, rd16(t, 2)), g) orelse return false;
            const cd = at(t, rd16(t, 4));
            const cls = classOf(cd, g);
            if (cls >= clampCount(t, 6, 8, 2)) return false;
            const set = at(t, rd16(t, 8 + @as(usize, cls) * 2));
            const n = clampCount(set, 0, 2, 2);
            const m = Matcher{ .kind = .class, .data = cd };
            for (0..n) |k| if (tryRule(c, plainRule(at(set, rd16(set, 2 + k * 2))), m, m, m)) return true;
            return false;
        },
        3 => {
            const n: usize = rd16(t, 2);
            const nrec: usize = rd16(t, 4);
            if (n == 0 or n > max_context) return false;
            if (coverage(at(t, rd16(t, 6)), g) == null) return false;
            const recs_off = 6 + n * 2;
            if (recs_off > t.len) return false;
            const rule = Rule{ .input = at(t, 8), .ninput = n, .recs = t[recs_off..], .nrec = @min(nrec, (t.len - recs_off) / 4) };
            const m = Matcher{ .kind = .coverage, .data = t };
            return tryRule(c, rule, m, m, m);
        },
        else => return false,
    }
}

fn chainContext(c: *Ctx, t: []const u8, g: u16) bool {
    switch (rd16(t, 0)) {
        1 => {
            const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
            if (ci >= clampCount(t, 4, 6, 2)) return false;
            const set = at(t, rd16(t, 6 + @as(usize, ci) * 2));
            const n = clampCount(set, 0, 2, 2);
            for (0..n) |k| if (tryRule(c, chainRule(at(set, rd16(set, 2 + k * 2))), .{}, .{}, .{})) return true;
            return false;
        },
        2 => {
            _ = coverage(at(t, rd16(t, 2)), g) orelse return false;
            const bcd = at(t, rd16(t, 4));
            const icd = at(t, rd16(t, 6));
            const acd = at(t, rd16(t, 8));
            const cls = classOf(icd, g);
            if (cls >= clampCount(t, 10, 12, 2)) return false;
            const set = at(t, rd16(t, 12 + @as(usize, cls) * 2));
            const n = clampCount(set, 0, 2, 2);
            for (0..n) |k| {
                if (tryRule(c, chainRule(at(set, rd16(set, 2 + k * 2))), .{ .kind = .class, .data = bcd }, .{ .kind = .class, .data = icd }, .{ .kind = .class, .data = acd })) return true;
            }
            return false;
        },
        3 => {
            var o: usize = 2;
            const nb: usize = rd16(t, o);
            const back = at(t, o + 2);
            o += 2 + nb * 2;
            const ni: usize = rd16(t, o);
            if (ni == 0 or ni > max_context or nb > max_context) return false;
            if (coverage(at(t, rd16(t, o + 2)), g) == null) return false;
            const input = at(t, o + 4);
            o += 2 + ni * 2;
            const na: usize = rd16(t, o);
            if (na > max_context) return false;
            const ahead = at(t, o + 2);
            o += 2 + na * 2;
            const nr: usize = rd16(t, o);
            o += 2;
            if (o > t.len) return false;
            const rule = Rule{ .back = back, .nback = nb, .input = input, .ninput = ni, .ahead = ahead, .nahead = na, .recs = t[o..], .nrec = @min(nr, (t.len - o) / 4) };
            const m = Matcher{ .kind = .coverage, .data = t };
            return tryRule(c, rule, m, m, m);
        },
        else => return false,
    }
}

/// GSUB 8: one glyph replaced in place, given backtrack and lookahead
/// coverages. Run by `applyLookup` from the end of the buffer.
fn reverseChain(c: *Ctx, t: []const u8) bool {
    if (rd16(t, 0) != 1) return false;
    const b = c.buf;
    const g = b.info[b.idx].gid;
    const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
    var o: usize = 4;
    const nb: usize = rd16(t, o);
    const back = at(t, o + 2);
    o += 2 + nb * 2;
    const na: usize = rd16(t, o);
    const ahead = at(t, o + 2);
    o += 2 + na * 2;
    const ns = clampCount(t, o, o + 2, 2);
    if (ci >= ns or nb > max_context or na > max_context) return false;
    const m = Matcher{ .kind = .coverage, .data = t };
    if (!matchBacktrack(c, nb, back, m)) return false;
    if (!matchLookahead(c, na, ahead, m, b.idx + 1)) return false;
    const ng = rd16(t, o + 2 + @as(usize, ci) * 2);
    c.setGlyph(&b.info[b.idx], ng, 0);
    return true;
}

// --- GPOS

const Value = struct { xp: i32 = 0, yp: i32 = 0, xa: i32 = 0, ya: i32 = 0 };

fn valueSize(fmt: u16) usize {
    return @as(usize, @popCount(fmt & 0xff)) * 2;
}

fn readValue(t: []const u8, o: usize, fmt: u16) Value {
    var v = Value{};
    var p = o;
    if (fmt & 1 != 0) {
        v.xp = rdi16(t, p);
        p += 2;
    }
    if (fmt & 2 != 0) {
        v.yp = rdi16(t, p);
        p += 2;
    }
    if (fmt & 4 != 0) {
        v.xa = rdi16(t, p);
        p += 2;
    }
    if (fmt & 8 != 0) v.ya = rdi16(t, p);
    return v;
}

fn addValue(p: *Pos, v: Value) void {
    p.x_offset += v.xp;
    p.y_offset += v.yp;
    p.x_advance += v.xa;
    // Horizontal runs: a y advance has nothing to move.
}

fn anchor(t: []const u8) ?[2]i32 {
    if (t.len == 0) return null;
    const f = rd16(t, 0);
    if (f < 1 or f > 3) return null;
    return .{ rdi16(t, 2), rdi16(t, 4) };
}

fn applyGpos(c: *Ctx, kind: u16, t: []const u8) bool {
    const b = c.buf;
    const g = b.info[b.idx].gid;
    switch (kind) {
        1 => {
            const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
            const vf = rd16(t, 4);
            switch (rd16(t, 0)) {
                1 => addValue(&b.pos[b.idx], readValue(t, 6, vf)),
                2 => {
                    const n = clampCount(t, 6, 8, valueSize(vf) + @intFromBool(valueSize(vf) == 0));
                    if (ci >= n) return false;
                    addValue(&b.pos[b.idx], readValue(t, 8 + @as(usize, ci) * valueSize(vf), vf));
                },
                else => return false,
            }
            b.idx += 1;
            return true;
        },
        2 => return pairPos(c, t, g),
        3 => return cursive(c, t, g),
        4 => return markBase(c, t, g),
        5 => return markLig(c, t, g),
        6 => return markMark(c, t, g),
        7 => return context(c, t, g),
        8 => return chainContext(c, t, g),
        else => return false,
    }
}

fn pairPos(c: *Ctx, t: []const u8, g: u16) bool {
    const b = c.buf;
    const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
    var s = Skippy.init(c, b.idx, 1, false);
    if (!s.next()) return false;
    const j = s.i;
    const g2 = b.info[j].gid;
    const vf1 = rd16(t, 4);
    const vf2 = rd16(t, 6);
    const s1 = valueSize(vf1);
    const s2 = valueSize(vf2);
    switch (rd16(t, 0)) {
        1 => {
            if (ci >= clampCount(t, 8, 10, 2)) return false;
            const set = at(t, rd16(t, 10 + @as(usize, ci) * 2));
            const rec = 2 + s1 + s2;
            const n = clampCount(set, 0, 2, rec);
            var lo: usize = 0;
            var hi: usize = n;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const o = 2 + mid * rec;
                const sg = rd16(set, o);
                if (g2 < sg) hi = mid else if (g2 > sg) lo = mid + 1 else {
                    addValue(&b.pos[b.idx], readValue(set, o + 2, vf1));
                    addValue(&b.pos[j], readValue(set, o + 2 + s1, vf2));
                    b.idx = if (s2 != 0) j + 1 else j;
                    return true;
                }
            }
            return false;
        },
        2 => {
            const c1 = classOf(at(t, rd16(t, 8)), g);
            const c2 = classOf(at(t, rd16(t, 10)), g2);
            const n1: usize = rd16(t, 12);
            const n2: usize = rd16(t, 14);
            if (c1 >= n1 or c2 >= n2) return false;
            const rec = s1 + s2;
            const o = 16 + (@as(usize, c1) * n2 + c2) * rec;
            if (rec != 0 and o + rec > t.len) return false;
            addValue(&b.pos[b.idx], readValue(t, o, vf1));
            addValue(&b.pos[j], readValue(t, o + s1, vf2));
            b.idx = if (s2 != 0) j + 1 else j;
            return true;
        },
        else => return false,
    }
}

fn cursive(c: *Ctx, t: []const u8, g: u16) bool {
    if (rd16(t, 0) != 1) return false;
    const b = c.buf;
    const n = clampCount(t, 4, 6, 4);
    const ci = coverage(at(t, rd16(t, 2)), g) orelse return false;
    if (ci >= n) return false;
    const entry = anchor(at(t, rd16(t, 6 + @as(usize, ci) * 4))) orelse return false;
    // The previous glyph's exit meets this glyph's entry.
    var s = Skippy.init(c, b.idx, 1, false);
    if (!s.prev()) return false;
    const i = s.i;
    const pci = coverage(at(t, rd16(t, 2)), b.info[i].gid) orelse return false;
    if (pci >= n) return false;
    const exit = anchor(at(t, rd16(t, 6 + @as(usize, pci) * 4 + 2))) orelse return false;
    const j = b.idx;
    const p = b.pos;
    if (b.backward) {
        const d = exit[0] + p[i].x_offset;
        p[i].x_advance -= d;
        p[i].x_offset -= d;
        p[j].x_advance = entry[0] + p[j].x_offset;
    } else {
        p[i].x_advance = exit[0] + p[i].x_offset;
        const d = entry[0] + p[j].x_offset;
        p[j].x_advance -= d;
        p[j].x_offset -= d;
    }
    // Cross-stream: the child hangs off its parent. With RIGHT_TO_LEFT
    // the first glyph (logically) is the child, else the second.
    var child = i;
    var parent = j;
    var yoff = entry[1] - exit[1];
    if (c.lookup_props & RIGHT_TO_LEFT == 0) {
        child = j;
        parent = i;
        yoff = -yoff;
    }
    // Break a cycle: the parent must not already hang off the child.
    reverseCursiveChain(p, parent, child);
    p[child].attach = ATTACH_CURSIVE;
    p[child].chain = @intCast(@as(isize, @intCast(parent)) - @as(isize, @intCast(child)));
    p[child].y_offset = yoff;
    b.idx += 1;
    return true;
}

fn reverseCursiveChain(p: []Pos, i: usize, new_parent: usize) void {
    var cur = i;
    var guard: usize = 0;
    var prev_parent = new_parent;
    _ = &prev_parent;
    // Walk up from i; if the chain reaches new_parent, flip it so i
    // becomes a root before it is attached under new_parent.
    while (guard < p.len) : (guard += 1) {
        const ch = p[cur].chain;
        if (ch == 0 or p[cur].attach != ATTACH_CURSIVE) return;
        const up: usize = @intCast(@as(isize, @intCast(cur)) + ch);
        if (up >= p.len) return;
        if (up == new_parent) {
            p[cur].chain = 0;
            p[cur].attach = 0;
            p[cur].y_offset = 0;
            return;
        }
        cur = up;
    }
}

/// The mark's class and anchor from a MarkArray.
fn markRecord(marks: []const u8, mi: u16) ?struct { class: u16, anchor: [2]i32 } {
    const n = clampCount(marks, 0, 2, 4);
    if (mi >= n) return null;
    const o = 2 + @as(usize, mi) * 4;
    const a = anchor(at(marks, rd16(marks, o + 2))) orelse return null;
    return .{ .class = rd16(marks, o), .anchor = a };
}

fn attachMark(c: *Ctx, mark_anchor: [2]i32, base_anchor: [2]i32, j: usize) void {
    const b = c.buf;
    const p = &b.pos[b.idx];
    p.x_offset = base_anchor[0] - mark_anchor[0];
    p.y_offset = base_anchor[1] - mark_anchor[1];
    p.attach = ATTACH_MARK;
    p.chain = @intCast(@as(isize, @intCast(j)) - @as(isize, @intCast(b.idx)));
    b.idx += 1;
}

/// Search back from the mark at the cursor for the glyph it sits on,
/// skipping marks (whatever the lookup's own flags). Of a multiple
/// substitution's sequence the first glyph is the base, unless the
/// subtable's base coverage (`cov`) names a later one itself.
fn findBase(c: *Ctx, cov: []const u8) ?usize {
    const b = c.buf;
    var s = Skippy.init(c, b.idx, 1, false);
    s.lookup_props = @as(u32, @intCast(IGNORE_FLAGS & MARK));
    s.mask = 0xffff_ffff;
    while (true) {
        if (!s.prev()) return null;
        const j = s.i;
        const gi = b.info[j];
        if (gi.props & MULTIPLIED != 0 and ligComp(gi) != 0 and j > 0) {
            const pv = b.info[j - 1];
            if (pv.props & MARK == 0 and pv.props & MULTIPLIED != 0 and ligId(pv) == ligId(gi) and ligComp(pv) + 1 == ligComp(gi) and
                coverage(cov, gi.gid) == null)
            {
                s.num_items = 1;
                continue;
            }
        }
        return j;
    }
}

fn markBase(c: *Ctx, t: []const u8, g: u16) bool {
    if (rd16(t, 0) != 1) return false;
    const b = c.buf;
    const mi = coverage(at(t, rd16(t, 2)), g) orelse return false;
    const j = findBase(c, at(t, rd16(t, 4))) orelse return false;
    const bi = coverage(at(t, rd16(t, 4)), b.info[j].gid) orelse return false;
    const ncls: usize = rd16(t, 6);
    const m = markRecord(at(t, rd16(t, 8)), mi) orelse return false;
    if (m.class >= ncls) return false;
    const bases = at(t, rd16(t, 10));
    const nb = clampCount(bases, 0, 2, ncls * 2);
    if (bi >= nb) return false;
    const ba = anchor(at(bases, rd16(bases, 2 + (@as(usize, bi) * ncls + m.class) * 2))) orelse return false;
    attachMark(c, m.anchor, ba, j);
    return true;
}

fn markLig(c: *Ctx, t: []const u8, g: u16) bool {
    if (rd16(t, 0) != 1) return false;
    const b = c.buf;
    const mi = coverage(at(t, rd16(t, 2)), g) orelse return false;
    const j = findBase(c, at(t, rd16(t, 4))) orelse return false;
    const li = coverage(at(t, rd16(t, 4)), b.info[j].gid) orelse return false;
    const ncls: usize = rd16(t, 6);
    const m = markRecord(at(t, rd16(t, 8)), mi) orelse return false;
    if (m.class >= ncls) return false;
    const ligs = at(t, rd16(t, 10));
    if (li >= clampCount(ligs, 0, 2, 2)) return false;
    const la = at(ligs, rd16(ligs, 2 + @as(usize, li) * 2));
    const ncomp = clampCount(la, 0, 2, ncls * 2);
    if (ncomp == 0) return false;
    // The component the mark was on when the ligature formed, else the last.
    const mark = b.info[b.idx];
    const lig = b.info[j];
    const comp: usize = if (ligId(lig) != 0 and ligId(lig) == ligId(mark) and ligComp(mark) > 0)
        @min(@as(usize, ligComp(mark)), ncomp) - 1
    else
        ncomp - 1;
    const ba = anchor(at(la, rd16(la, 2 + (comp * ncls + m.class) * 2))) orelse return false;
    attachMark(c, m.anchor, ba, j);
    return true;
}

fn markMark(c: *Ctx, t: []const u8, g: u16) bool {
    if (rd16(t, 0) != 1) return false;
    const b = c.buf;
    const mi = coverage(at(t, rd16(t, 2)), g) orelse return false;
    var s = Skippy.init(c, b.idx, 1, false);
    s.lookup_props = c.lookup_props & ~IGNORE_FLAGS;
    s.mask = 0xffff_ffff;
    if (!s.prev()) return false;
    const j = s.i;
    const prev = b.info[j];
    if (prev.props & MARK == 0) return false;
    const cur = b.info[b.idx];
    const id1 = ligId(cur);
    const id2 = ligId(prev);
    const c1 = ligComp(cur);
    const c2 = ligComp(prev);
    const same = if (id1 == id2) (id1 == 0 or c1 == c2) else ((id1 > 0 and c1 == 0) or (id2 > 0 and c2 == 0));
    if (!same) return false;
    const m2i = coverage(at(t, rd16(t, 4)), prev.gid) orelse return false;
    const ncls: usize = rd16(t, 6);
    const m = markRecord(at(t, rd16(t, 8)), mi) orelse return false;
    if (m.class >= ncls) return false;
    const m2 = at(t, rd16(t, 10));
    if (m2i >= clampCount(m2, 0, 2, ncls * 2)) return false;
    const ba = anchor(at(m2, rd16(m2, 2 + (@as(usize, m2i) * ncls + m.class) * 2))) orelse return false;
    attachMark(c, m.anchor, ba, j);
    return true;
}

// --- asking the font

/// Whether GSUB lookup `li` would substitute exactly `glyphs`, with
/// nothing before or after them: how a shaper asks the font which
/// consonants have below-base, post-base or pre-base forms, and whether
/// Ra + virama makes a reph, before it reorders a syllable.
pub fn wouldApply(l: Layout, li: usize, glyphs: []const u16) bool {
    if (glyphs.len == 0 or glyphs.len > max_context) return false;
    const lk = l.lookup(li);
    for (0..@min(lk.n_sub, 256)) |i| {
        const s = lk.resolved(i, 7);
        if (subWouldApply(s.kind, s.t, glyphs)) return true;
    }
    return false;
}

fn seqMatches(m: Matcher, values: []const u8, glyphs: []const u16) bool {
    for (glyphs, 0..) |g, k| if (!m.matches(rd16(values, k * 2), g)) return false;
    return true;
}

fn subWouldApply(kind: u16, t: []const u8, glyphs: []const u16) bool {
    const g0 = glyphs[0];
    switch (kind) {
        1, 2, 3, 8 => return glyphs.len == 1 and coverage(at(t, rd16(t, 2)), g0) != null,
        4 => {
            if (rd16(t, 0) != 1) return false;
            const ci = coverage(at(t, rd16(t, 2)), g0) orelse return false;
            if (ci >= clampCount(t, 4, 6, 2)) return false;
            const set = at(t, rd16(t, 6 + @as(usize, ci) * 2));
            for (0..clampCount(set, 0, 2, 2)) |k| {
                const lig = at(set, rd16(set, 2 + k * 2));
                if (rd16(lig, 2) != glyphs.len) continue;
                if (seqMatches(.{}, at(lig, 4), glyphs[1..])) return true;
            }
            return false;
        },
        5, 6 => {
            const chained = kind == 6;
            switch (rd16(t, 0)) {
                1, 2 => {
                    _ = coverage(at(t, rd16(t, 2)), g0) orelse return false;
                    var m = Matcher{};
                    var key: u16 = g0;
                    var sets_off: usize = 4;
                    if (rd16(t, 0) == 1) {
                        key = coverage(at(t, rd16(t, 2)), g0).?;
                    } else {
                        const cd = at(t, rd16(t, if (chained) 6 else 4));
                        m = .{ .kind = .class, .data = cd };
                        key = classOf(cd, g0);
                        sets_off = if (chained) 10 else 6;
                    }
                    if (key >= clampCount(t, sets_off, sets_off + 2, 2)) return false;
                    const set = at(t, rd16(t, sets_off + 2 + @as(usize, key) * 2));
                    for (0..clampCount(set, 0, 2, 2)) |k| {
                        const rt = at(set, rd16(set, 2 + k * 2));
                        const r = if (chained) chainRule(rt) else plainRule(rt);
                        if (r.nback != 0 or r.nahead != 0 or r.ninput != glyphs.len) continue;
                        if (seqMatches(m, r.input, glyphs[1..])) return true;
                    }
                    return false;
                },
                3 => {
                    const m = Matcher{ .kind = .coverage, .data = t };
                    if (!chained) {
                        if (rd16(t, 2) != glyphs.len) return false;
                        return seqMatches(m, at(t, 6), glyphs);
                    }
                    if (rd16(t, 2) != 0) return false;
                    if (rd16(t, 4) != glyphs.len) return false;
                    if (rd16(t, 6 + glyphs.len * 2) != 0) return false;
                    return seqMatches(m, at(t, 6), glyphs);
                },
                else => return false,
            }
        },
        else => return false,
    }
}

/// Resolve attachment chains into offsets relative to each glyph's own
/// pen position, in logical order (`backward`: the run is drawn right to
/// left, so the glyphs between sit on the other side).
pub fn propagateAttachments(b: *Buffer) void {
    const p = b.pos[0..b.len];
    for (0..p.len) |i| resolve(p, i, b.backward, 0);
}

fn resolve(p: []Pos, i: usize, backward: bool, depth: usize) void {
    const ch = p[i].chain;
    if (ch == 0 or depth > 64) return;
    p[i].chain = 0;
    const jj = @as(isize, @intCast(i)) + ch;
    if (jj < 0 or jj >= @as(isize, @intCast(p.len))) return;
    const j: usize = @intCast(jj);
    resolve(p, j, backward, depth + 1);
    if (p[i].attach == ATTACH_CURSIVE) {
        p[i].y_offset += p[j].y_offset;
        return;
    }
    p[i].x_offset += p[j].x_offset;
    p[i].y_offset += p[j].y_offset;
    // Pen positions: the mark is drawn from its own, the anchor was the base's.
    if (j < i) {
        if (backward) {
            for (j + 1..i + 1) |k| p[i].x_offset += p[k].x_advance;
        } else {
            for (j..i) |k| p[i].x_offset -= p[k].x_advance;
        }
    } else {
        if (backward) {
            for (i + 1..j + 1) |k| p[i].x_offset -= p[k].x_advance;
        } else {
            for (i..j) |k| p[i].x_offset += p[k].x_advance;
        }
    }
}
