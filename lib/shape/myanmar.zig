//! Myanmar (Microsoft's "Developing OpenType Fonts for Myanmar Script"),
//! which also serves Shan, Mon, Karen and the other languages written in
//! it (`mym2`, else `mymr`).
//!
//! A syllable is an optional kinzi (NGA, RA or Mon NGA + ASAT + VIRAMA),
//! a base, stacked consonants (VIRAMA + consonant), then asat, the medials
//! (ya, ra, wa, ha and Mon's), the vowels (pre-base, above, below,
//! post-base, with their dot below and asat), Pwo tones, visarga and tone
//! marks. Reordering, per syllable, as the spec gives it: kinzi moves
//! after the base, medial ra and the pre-base vowel before it, below-base
//! vowels and marks settle around the subjoined forms; the syllable is
//! stably sorted by position, clusters merged over every move. Then rphf,
//! pref, blwf, pstf each in a stage of their own, and pres abvs blws psts;
//! marks are zeroed before GPOS.

const shape = @import("../shape.zig");
const ot = shape.ot;
const indic = @import("indic.zig");
const Shaping = shape.Shaping;
const Info = ot.Info;
const tag = shape.tag;
const Gram = indic.internal.Gram_;
const Ends = indic.internal.Ends_;
const Pos = indic.Pos;

const M = enum(u8) { x, c, ra, iv, gb, dotted, h, as, my, mr, mw, mh, ml, v_pre, v_abv, v_blw, v_pst, a, db, sm, pt, vs, zwj, zwnj, p };

fn bit(c: M) u32 {
    return @as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)));
}
fn bits(cs: []const M) u32 {
    var m: u32 = 0;
    for (cs) |c| m |= bit(c);
    return m;
}
fn catOf(g: Info) M {
    return @enumFromInt(g.cat);
}

fn classify(cp: u32) M {
    switch (cp) {
        0x1004, 0x101B, 0x105A => return .ra,
        0x1039 => return .h,
        0x103A => return .as,
        0x103B, 0x105E...0x105F => return .my,
        0x103C => return .mr,
        0x103D, 0x1082 => return .mw,
        0x103E => return .mh,
        0x1060 => return .ml,
        0x1036 => return .a,
        0x1037 => return .db,
        0x1038, 0x1087...0x108D, 0x108F, 0x109A...0x109B => return .sm,
        0x1063...0x1064, 0x1069...0x106D => return .pt,
        0x1040...0x1049, 0x1090...0x1099, 0x00A0, 0x00D7, 0x2010...0x2014, 0x2022, 0x25FB...0x25FE => return .gb,
        0x104A...0x104B => return .p,
        0x25CC => return .dotted,
        0x200C => return .zwnj,
        0x200D => return .zwj,
        0xFE00...0xFE0F => return .vs,
        else => {},
    }
    const p = shape.props(cp);
    const n = @tagName(p.ipc);
    return switch (p.isc) {
        .Consonant, .Consonant_Placeholder => .c,
        .Vowel_Independent => .iv,
        .Vowel_Dependent => if (std.mem.eql(u8, n, "Left")) .v_pre else if (std.mem.startsWith(u8, n, "Top")) .v_abv else if (std.mem.startsWith(u8, n, "Bottom")) .v_blw else .v_pst,
        .Bindu => .a,
        .Tone_Mark, .Visarga => .sm,
        else => .x,
    };
}

const std = @import("std");

// The syllable grammar (after the Myanmar specification):
//   k = Ra As H                                   (kinzi)
//   medial_group = MY? As? MR? ((MW MH? ML? | MH ML? | ML) As?)?
//   main_vowel_group = (VPre VS?)* VAbv* VBlw* A* (DB As?)?
//   post_vowel_group = VPst MH? ML? As* VAbv* A* (DB As?)?
//   pwo_tone_group = PT A* DB? As?
//   complex_tail = As* medial_group main_vowel_group post_vowel_group*
//                  pwo_tone_group* SM* (ZWJ | ZWNJ)?
//   tail = (H (C | Ra | IV) VS?)* (H | complex_tail)
//   consonant_syllable = k? (C | Ra | IV | GB | DOTTEDCIRCLE) VS? tail
//   broken_cluster = k? VS? tail
const G = struct {
    const c_ = bits(&.{ .c, .ra });
    fn kinzi(g: Gram, s: Ends) Ends {
        return g.step(g.step(g.step(s, bit(.ra)), bit(.as)), bit(.h));
    }
    fn stepStar(g: Gram, s: Ends, mask: u32) Ends {
        var acc = s;
        var f = s;
        while (f != 0) {
            const nx = g.step(f, mask) & ~acc;
            acc |= nx;
            f = nx;
        }
        return acc;
    }
    fn medial(g: Gram, s: Ends) Ends {
        var t = g.opt(g.opt(g.opt(s, bit(.my)), bit(.as)), bit(.mr));
        const w = g.opt(g.opt(g.step(t, bit(.mw)), bit(.mh)), bit(.ml));
        const h = g.opt(g.step(t, bit(.mh)), bit(.ml));
        const l = g.step(t, bit(.ml));
        const x = w | h | l;
        t = t | x | g.step(x, bit(.as));
        return t;
    }
    fn dbAs(g: Gram, s: Ends) Ends {
        const d = g.step(s, bit(.db));
        return s | d | g.step(d, bit(.as));
    }
    fn vpreVs(g: Gram, s: Ends) Ends {
        return g.opt(g.step(s, bit(.v_pre)), bit(.vs));
    }
    fn mainVowel(g: Gram, s: Ends) Ends {
        var t = g.star(s, vpreVs);
        t = stepStar(g, t, bit(.v_abv));
        t = stepStar(g, t, bit(.v_blw));
        t = stepStar(g, t, bit(.a));
        return dbAs(g, t);
    }
    fn postVowel1(g: Gram, s: Ends) Ends {
        var t = g.step(s, bit(.v_pst));
        t = g.opt(g.opt(t, bit(.mh)), bit(.ml));
        t = stepStar(g, t, bit(.as));
        t = stepStar(g, t, bit(.v_abv));
        t = stepStar(g, t, bit(.a));
        return dbAs(g, t);
    }
    fn pwo1(g: Gram, s: Ends) Ends {
        var t = stepStar(g, g.step(s, bit(.pt)), bit(.a));
        t = g.opt(t, bit(.db));
        return g.opt(t, bit(.as));
    }
    fn complexTail(g: Gram, s: Ends) Ends {
        var t = stepStar(g, s, bit(.as));
        t = mainVowel(g, medial(g, t));
        t = g.star(t, postVowel1);
        t = g.star(t, pwo1);
        t = stepStar(g, t, bit(.sm));
        return g.opt(t, bits(&.{ .zwj, .zwnj }));
    }
    fn stack1(g: Gram, s: Ends) Ends {
        return g.opt(g.step(g.step(s, bit(.h)), c_ | bit(.iv)), bit(.vs));
    }
    fn tail(g: Gram, s: Ends) Ends {
        const t = g.star(s, stack1);
        return g.step(t, bit(.h)) | complexTail(g, t);
    }
    fn consonant(g: Gram) Ends {
        const s0 = 1 | kinzi(g, 1);
        return tail(g, g.opt(g.step(s0, c_ | bits(&.{ .iv, .gb, .dotted })), bit(.vs)));
    }
    fn broken(g: Gram) Ends {
        const s0 = g.opt(1 | kinzi(g, 1), bit(.vs));
        return tail(g, s0) & ~@as(Ends, 1);
    }
};

fn myanmarMatch(g: Gram) indic.SylMatch {
    const a = indic.internal.longest_(G.consonant(g));
    const b = indic.internal.longest_(G.broken(g));
    if (a == 0 and b == 0) return .{ .syl = .other, .len = 0 };
    if (a >= b) return .{ .syl = .consonant, .len = a };
    // A joiner on its own is not a broken cluster: it needs no circle.
    const first = catOf(g.cats[g.start]);
    if (b == 1 and (first == .zwj or first == .zwnj)) return .{ .syl = .other, .len = 1 };
    return .{ .syl = .broken, .len = b };
}

fn kinziLen(b: *const ot.Buffer, start: usize, end: usize) usize {
    if (start + 3 <= end and catOf(b.info[start]) == .ra and catOf(b.info[start + 1]) == .as and catOf(b.info[start + 2]) == .h) return 3;
    return 0;
}

pub fn collect(s: *Shaping) void {
    const p = &s.plan;
    p.addGsubPause(null);
    p.add(tag("locl"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.add(tag("ccmp"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.addGsubPause(reorder);
    for ([_][]const u8{ "rphf", "pref", "blwf", "pstf" }) |t| {
        p.add(tag4(t), shape.F_GLOBAL | shape.F_MANUAL_ZWJ | shape.F_PER_SYLLABLE);
        p.addGsubPause(null);
    }
    p.addGsubPause(clearSyllables);
    for ([_][]const u8{ "pres", "abvs", "blws", "psts" }) |t| p.add(tag4(t), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    s.zero_marks = .early;
    s.norm = .composed_no_short_circuit;
}

fn tag4(t: []const u8) u32 {
    return @as(u32, t[0]) << 24 | @as(u32, t[1]) << 16 | @as(u32, t[2]) << 8 | t[3];
}

pub fn setup(s: *Shaping) void {
    const b = &s.buf;
    for (b.info[0..b.len]) |*g| g.cat = @intFromEnum(classify(g.cp));
    indic.internal.numberSyllables_(s, myanmarMatch);
    indic.internal.insertDottedCircles_(s, .broken, kinziLen);
    for (b.info[0..b.len]) |*g| {
        if (g.cp == 0x25CC) g.cat = @intFromEnum(M.dotted);
    }
}

fn clearSyllables(s: *Shaping) void {
    for (s.buf.info[0..s.buf.len]) |*g| g.syllable = 0;
}

fn reorder(s: *Shaping) void {
    const b = &s.buf;
    var i: usize = 0;
    while (i < b.len) {
        const end = indic.internal.sylEnd_(b, i);
        const ty = indic.internal.sylType_(b.info[i]);
        if (ty == .consonant or ty == .broken or ty == .standalone) reorderSyllable(b, i, end);
        i = end;
    }
}

fn isBase(g: Info) bool {
    return bits(&.{ .c, .ra, .iv, .gb, .dotted }) & bit(catOf(g)) != 0;
}

fn set(g: *Info, p: Pos) void {
    g.spos = @intFromEnum(p);
}

fn reorderSyllable(b: *ot.Buffer, start: usize, end: usize) void {
    const info = b.info;
    const kinzi = kinziLen(b, start, end) == 3;
    const limit = if (kinzi) start + 3 else start;
    var base = end;
    for (limit..end) |q| {
        if (isBase(info[q])) {
            base = q;
            break;
        }
    }
    if (base == end and !kinzi) base = limit;
    var i = start;
    if (kinzi) {
        while (i < start + 3) : (i += 1) set(&info[i], .after_main);
    }
    while (i < base and i < end) : (i += 1) set(&info[i], .pre_c);
    if (i < end) {
        set(&info[i], .base_c);
        i += 1;
    }
    var pos: Pos = .after_main;
    while (i < end) : (i += 1) {
        const c = catOf(info[i]);
        if (c == .mr) {
            set(&info[i], .pre_c);
            continue;
        }
        if (c == .v_pre) {
            set(&info[i], .pre_m);
            continue;
        }
        if (c == .vs) {
            info[i].spos = info[i - 1].spos;
            continue;
        }
        if (pos == .after_main and c == .v_blw) {
            pos = .below_c;
            set(&info[i], pos);
            continue;
        }
        if (pos == .below_c and c == .a) {
            set(&info[i], .before_sub);
            continue;
        }
        if (pos == .below_c and c == .v_blw) {
            set(&info[i], pos);
            continue;
        }
        if (pos == .below_c and c != .a) {
            pos = .after_sub;
            set(&info[i], pos);
            continue;
        }
        set(&info[i], pos);
    }
    // Stable insertion sort by position; a glyph moved back shares a
    // cluster with everything it passed.
    var q = start + 1;
    while (q < end) : (q += 1) {
        var j = q;
        while (j > start and info[j - 1].spos > info[q].spos) j -= 1;
        if (j == q) continue;
        b.mergeClusters(j, q + 1);
        indic.internal.moveGlyph_(info, q, j);
    }
}
