//! Khmer (Microsoft's "Developing OpenType Fonts for Khmer Script").
//!
//! A syllable is a consonant (or independent vowel, or placeholder) with
//! its robat or register shifter, then up to two coeng + consonant
//! subscripts, the vowel signs (pre-base, below, above, post-base, each
//! with the above-base modifiers that may come between), and the final
//! modifiers (nikahit, reahmuk, yuukaleapintu). The split vowels (ើ ឿ ៀ ោ
//! ៅ) are decomposed to the pre-base េ plus themselves. Reordering, per
//! syllable: a coeng + RO (the subscript ro drawn left of the base) moves
//! to the syllable's front and is masked for `pref` (what follows it for
//! `cfar`), and a pre-base vowel moves to the very front. Then pref,
//! blwf, abvf, pstf, cfar together in one stage, then pres abvs blws
//! psts. Marks keep their advances (the fonts position them).

const shape = @import("../shape.zig");
const ot = shape.ot;
const indic = @import("indic.zig");
const Shaping = shape.Shaping;
const Info = ot.Info;
const tag = shape.tag;
const Gram = indic.internal.Gram_;
const Ends = indic.internal.Ends_;

const K = enum(u8) { x, c, ra, v, coeng, robatic, xg, yg, v_pre, v_abv, v_blw, v_pst, zwj, zwnj, placeholder, dotted, vs };

fn bit(c: K) u32 {
    return @as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)));
}
fn bits(cs: []const K) u32 {
    var m: u32 = 0;
    for (cs) |c| m |= bit(c);
    return m;
}
fn catOf(g: Info) K {
    return @enumFromInt(g.cat);
}

fn classify(cp: u32) K {
    return switch (cp) {
        0x179A => .ra,
        0x1780...0x1799, 0x179B...0x17A2 => .c,
        0x17A3...0x17B3 => .v,
        0x17D2 => .coeng,
        0x17C9, 0x17CA, 0x17CC => .robatic,
        0x17C6, 0x17CB, 0x17CD...0x17D1, 0x17D3, 0x17DD => .xg,
        0x17C7, 0x17C8 => .yg,
        0x17C1...0x17C3 => .v_pre,
        0x17B7...0x17BA, 0x17BE...0x17C0, 0x17C4...0x17C5 => .v_abv,
        0x17BB...0x17BD => .v_blw,
        0x17B6 => .v_pst,
        0x200D => .zwj,
        0x200C => .zwnj,
        0x00A0, 0x00D7, 0x2010...0x2014, 0x2022, 0x25FB...0x25FE => .placeholder,
        0x25CC => .dotted,
        0xFE00...0xFE0F => .vs,
        else => .x,
    };
}

/// The split vowels: the pre-base េ, then the vowel itself (whose glyph
/// in the font is its remaining part).
pub fn decompose(cp: u32, out: *[8]u32, n: *usize) bool {
    switch (cp) {
        0x17BE, 0x17BF, 0x17C0, 0x17C4, 0x17C5 => {
            out[0] = 0x17C1;
            out[1] = cp;
            n.* = 2;
            return true;
        },
        else => return false,
    }
}

// The syllable grammar (after the Khmer specification):
//   c = C | Ra | V ;  cn = c ((ZWJ | ZWNJ)? Robatic)?
//   xgroup = ((ZWJ | ZWNJ)* Xgroup)*
//   matra_group = VPre? xgroup VBlw? xgroup ((ZWJ | ZWNJ)? VAbv)? xgroup VPst?
//   syllable_tail = xgroup matra_group xgroup (Coeng c)? Ygroup*
//   broken = (Coeng cn)* (Coeng | syllable_tail)
//   consonant_syllable = (cn | PLACEHOLDER | DOTTEDCIRCLE) broken
const G = struct {
    const c_ = bits(&.{ .c, .ra, .v });
    const j = bits(&.{ .zwj, .zwnj });

    fn cn(g: Gram, s: Ends) Ends {
        const c = g.step(s, c_);
        return c | g.step(g.opt(c, j), bit(.robatic));
    }
    fn x1(g: Gram, s: Ends) Ends {
        return g.step(g.star(s, j1), bit(.xg));
    }
    fn j1(g: Gram, s: Ends) Ends {
        return g.step(s, j);
    }
    fn xgroup(g: Gram, s: Ends) Ends {
        return g.star(s, x1);
    }
    fn y1(g: Gram, s: Ends) Ends {
        return g.step(s, bit(.yg));
    }
    fn matra(g: Gram, s: Ends) Ends {
        var t = xgroup(g, g.opt(s, bit(.v_pre)));
        t = xgroup(g, g.opt(t, bit(.v_blw)));
        t = xgroup(g, t | g.step(g.opt(t, j), bit(.v_abv)));
        return g.opt(t, bit(.v_pst));
    }
    fn tail(g: Gram, s: Ends) Ends {
        var t = xgroup(g, matra(g, xgroup(g, s)));
        t = t | g.step(g.step(t, bit(.coeng)), c_);
        return g.star(t, y1);
    }
    fn coengCn(g: Gram, s: Ends) Ends {
        return cn(g, g.step(s, bit(.coeng)));
    }
    fn broken(g: Gram, s: Ends) Ends {
        const t = g.star(s, coengCn);
        return g.step(t, bit(.coeng)) | tail(g, t);
    }
    fn consonant(g: Gram) Ends {
        return broken(g, cn(g, 1) | g.step(1, bits(&.{ .placeholder, .dotted })));
    }
    fn brokenCluster(g: Gram) Ends {
        return broken(g, 1) & ~@as(Ends, 1);
    }
};

fn khmerMatch(g: Gram) indic.SylMatch {
    const a = indic.internal.longest_(G.consonant(g));
    const b = indic.internal.longest_(G.brokenCluster(g));
    if (a == 0 and b == 0) return .{ .syl = .other, .len = 0 };
    if (a >= b) return .{ .syl = .consonant, .len = a };
    return .{ .syl = .broken, .len = b };
}

fn noReph(b: *const ot.Buffer, start: usize, end: usize) usize {
    _ = b;
    _ = start;
    _ = end;
    return 0;
}

pub fn collect(s: *Shaping) void {
    const p = &s.plan;
    p.addGsubPause(null);
    p.add(tag("locl"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.add(tag("ccmp"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.addGsubPause(reorder);
    for ([_][]const u8{ "pref", "blwf", "abvf", "pstf", "cfar" }) |t| p.add(tag4(t), shape.F_MANUAL_JOINERS | shape.F_PER_SYLLABLE);
    p.addGsubPause(clearSyllables);
    for ([_][]const u8{ "pres", "abvs", "blws", "psts" }) |t| p.add(tag4(t), shape.F_GLOBAL | shape.F_MANUAL_JOINERS);
    s.zero_marks = .none;
    s.norm = .composed_no_short_circuit;
}

fn tag4(t: []const u8) u32 {
    return @as(u32, t[0]) << 24 | @as(u32, t[1]) << 16 | @as(u32, t[2]) << 8 | t[3];
}

pub fn setup(s: *Shaping) void {
    const b = &s.buf;
    for (b.info[0..b.len]) |*g| g.cat = @intFromEnum(classify(g.cp));
    indic.internal.numberSyllables_(s, khmerMatch);
    indic.internal.insertDottedCircles_(s, .broken, noReph);
    for (b.info[0..b.len]) |*g| {
        if (g.cp == 0x25CC) g.cat = @intFromEnum(K.dotted);
    }
}

fn clearSyllables(s: *Shaping) void {
    for (s.buf.info[0..s.buf.len]) |*g| g.syllable = 0;
}

fn reorder(s: *Shaping) void {
    const b = &s.buf;
    const pref = s.plan.maskOf(tag("pref"));
    const below = s.plan.maskOf(tag("blwf")) | s.plan.maskOf(tag("abvf")) | s.plan.maskOf(tag("pstf"));
    const cfar = s.plan.maskOf(tag("cfar"));
    var i: usize = 0;
    while (i < b.len) {
        const end = indic.internal.sylEnd_(b, i);
        const ty = indic.internal.sylType_(b.info[i]);
        if (ty == .consonant or ty == .broken or ty == .standalone) reorderSyllable(b, i, end, pref, below, cfar);
        i = end;
    }
}

fn reorderSyllable(b: *ot.Buffer, start: usize, end: usize, pref: u32, below: u32, cfar: u32) void {
    const info = b.info;
    for (info[start + 1 .. end]) |*g| g.mask |= below;
    var coengs: usize = 0;
    var q = start + 1;
    while (q < end) : (q += 1) {
        const c = catOf(info[q]);
        if (c == .coeng and coengs <= 2 and q + 1 < end) {
            coengs += 1;
            if (catOf(info[q + 1]) == .ra) {
                // Coeng + RO: to the front, as a pre-base form.
                info[q].mask |= pref;
                info[q + 1].mask |= pref;
                b.mergeClusters(start, q + 2);
                const t0 = info[q];
                const t1 = info[q + 1];
                var k = q + 1;
                while (k > start + 1) : (k -= 1) info[k] = info[k - 2];
                info[start] = t0;
                info[start + 1] = t1;
                for (info[q + 2 .. end]) |*g| g.mask |= cfar;
                coengs = 2;
            }
        } else if (c == .v_pre) {
            // A pre-base vowel to the very front.
            b.mergeClusters(start, q + 1);
            indic.internal.moveGlyph_(info, q, start);
        }
    }
}
