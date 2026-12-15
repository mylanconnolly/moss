//! The Universal Shaping Engine (Microsoft's "Creating and supporting
//! OpenType fonts for the Universal Shaping Engine"): one cluster model
//! for the complex scripts without a shaper of their own — here Sinhala,
//! Meetei Mayek and Tibetan, and any other script routed to it.
//!
//! Each character's USE category comes from its Indic_Syllabic_Category
//! and, for signs, its Indic_Positional_Category (pre-, above-, below-,
//! post-base). A cluster is (repha) base (nukta/modifiers)* (virama base
//! | subjoined)* medials vowels vowel-modifiers syllable-modifiers
//! finals; a cluster without a base is broken and sits on a dotted
//! circle. Shaping: locl ccmp nukt akhn; rphf (a glyph it forms becomes
//! a repha); pref (a glyph it forms becomes a pre-base vowel); rkrf abvf
//! blwf half pstf vatu cjct; then reordering — the repha moves to just
//! before the first post-base glyph, pre-base vowels and vowel modifiers
//! move to the front of the cluster or just after the last virama — and
//! abvs blws haln pres psts, with marks zeroed before GPOS.

const std = @import("std");
const shape = @import("../shape.zig");
const ot = shape.ot;
const ucd = shape.ucd;
const indic = @import("indic.zig");
const Shaping = shape.Shaping;
const Info = ot.Info;
const tag = shape.tag;
const Gram = indic.internal.Gram_;
const Ends = indic.internal.Ends_;

pub const U = enum(u8) {
    o, // other
    b, // base: consonant, independent vowel
    gb, // generic base: placeholder, dotted circle, NBSP
    r, // repha
    h, // virama (visible) or invisible stacker
    hvm, // pure killer: joins consonants, ends a cluster
    cm, // consonant modifier: nukta, gemination, killer
    sub, // subjoined consonant
    m_pre,
    m_abv,
    m_blw,
    m_pst, // medial consonants
    v_pre,
    v_abv,
    v_blw,
    v_pst, // dependent vowels
    vm_pre,
    vm_abv,
    vm_blw,
    vm_pst, // vowel modifiers: bindu, visarga, tone marks
    sm, // syllable modifiers
    f_abv,
    f_blw,
    f_pst, // final consonants
    fm, // final modifiers
    zwnj,
    zwj,
    vs, // variation selector
    cgj,
    s, // symbol
    hn, // number joiner
};

fn bit(c: U) u32 {
    return @as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)));
}
fn bits(cs: []const U) u32 {
    var m: u32 = 0;
    for (cs) |c| m |= bit(c);
    return m;
}

fn catOf(g: Info) U {
    return @enumFromInt(g.cat);
}

const Side = enum { pre, abv, blw, pst };

fn side(ipc: ucd.Ipc) Side {
    const n = @tagName(ipc);
    if (std.mem.eql(u8, n, "Left") or std.mem.eql(u8, n, "Visual_Order_Left")) return .pre;
    if (std.mem.indexOf(u8, n, "Right") != null) return .pst;
    if (std.mem.startsWith(u8, n, "Top") or std.mem.eql(u8, n, "Overstruck")) return .abv;
    if (std.mem.startsWith(u8, n, "Bottom")) return .blw;
    return .pst;
}

fn bySide(s_: Side, pre: U, abv: U, blw: U, pst: U) U {
    return switch (s_) {
        .pre => pre,
        .abv => abv,
        .blw => blw,
        .pst => pst,
    };
}

fn classify(cp: u32) U {
    switch (cp) {
        0x200C => return .zwnj,
        0x200D => return .zwj,
        0x034F => return .cgj,
        0x25CC, 0x00A0, 0x00D7, 0x2010...0x2014, 0x2022, 0x25FB...0x25FE => return .gb,
        0xFE00...0xFE0F => return .vs,
        else => {},
    }
    const p = shape.props(cp);
    const sd = side(p.ipc);
    return switch (p.isc) {
        .Consonant, .Consonant_Dead, .Consonant_Head_Letter, .Consonant_Initial_Postfixed, .Consonant_With_Stacker, .Vowel_Independent, .Vowel, .Number, .Tone_Letter, .Consonant_Prefixed => .b,
        .Consonant_Placeholder => .gb,
        .Consonant_Preceding_Repha => .r,
        .Virama, .Invisible_Stacker => .h,
        .Nukta, .Gemination_Mark, .Consonant_Killer => .cm,
        .Consonant_Subjoined => .sub,
        .Consonant_Medial => bySide(sd, .m_pre, .m_abv, .m_blw, .m_pst),
        .Pure_Killer => .hvm,
        .Vowel_Dependent => bySide(sd, .v_pre, .v_abv, .v_blw, .v_pst),
        .Bindu, .Visarga, .Tone_Mark, .Register_Shifter => bySide(sd, .vm_pre, .vm_abv, .vm_blw, .vm_pst),
        .Syllable_Modifier, .Cantillation_Mark => .sm,
        .Consonant_Final, .Consonant_Succeeding_Repha => bySide(sd, .f_abv, .f_abv, .f_blw, .f_pst),
        .Number_Joiner => .hn,
        .Avagraha => .s,
        else => blk: {
            // Marks of these scripts the Indic categories leave out.
            if (shape.isMarkGc(p.gc)) break :blk bySide(sd, .vm_pre, .vm_abv, .vm_blw, .vm_pst);
            break :blk .o;
        },
    };
}

// ------------------------------------------------------------ clusters

// The cluster grammar (after the USE specification; joiners, nuktas
// and variation selectors may come between any of the parts):
//   base      = B | GB
//   joined    = ((H | HVM) ZWJ? B | SUB) mods
//   tail      = M* V* H? VM* SM* F* FM?
//   standard  = R? base mods joined* (tail | (H | HVM) (ZWJ | ZWNJ)?)
//   broken    = R? mods joined* tail          (not empty, not a lone final)
// A visible virama may follow the vowel signs (Sinhala ේ is ෙ + ් + ...)
// but not a vowel modifier; a pure killer (Meetei apun iyek) only joins
// consonants or ends a cluster of them.
const G = struct {
    const base = bits(&.{ .b, .gb });
    const any_m = bits(&.{ .cm, .vs, .cgj, .zwj, .zwnj });
    const med = bits(&.{ .m_pre, .m_abv, .m_blw, .m_pst });
    const vow = bits(&.{ .v_pre, .v_abv, .v_blw, .v_pst });
    const vmod = bits(&.{ .vm_pre, .vm_abv, .vm_blw, .vm_pst });
    const fin = bits(&.{ .f_abv, .f_blw, .f_pst });

    fn mods1(g: Gram, s: Ends) Ends {
        return g.step(s, bits(&.{ .cm, .vs, .cgj }));
    }
    fn mods(g: Gram, s: Ends) Ends {
        return g.star(s, mods1);
    }
    fn joined1(g: Gram, s: Ends) Ends {
        const h = g.step(s, bits(&.{ .h, .hvm }));
        const viah = g.step(g.opt(h, bit(.zwj)), base);
        return mods(g, viah | g.step(s, bit(.sub)));
    }
    fn group(g: Gram, s: Ends, mask: u32) Ends {
        var acc = s;
        var frontier = s;
        while (frontier != 0) {
            const nxt = g.step(frontier, mask | any_m) & ~acc;
            acc |= nxt;
            frontier = nxt;
        }
        return acc;
    }
    fn tail(g: Gram, s: Ends) Ends {
        var t = group(g, s, med);
        // A pure killer may follow vowel signs above or below, not after.
        t = group(g, t, bits(&.{ .v_pre, .v_abv, .v_blw }));
        t = g.opt(t, bit(.hvm));
        t = group(g, t, vow);
        t = g.opt(t, bit(.h));
        t = group(g, t, vmod);
        t = group(g, t, bit(.sm));
        t = group(g, t, fin);
        return g.opt(t, bit(.fm));
    }
    fn after(g: Gram, s: Ends) Ends {
        const j = g.star(s, joined1);
        const h = g.step(j, bits(&.{ .h, .hvm }));
        return tail(g, j) | h | g.step(h, bits(&.{ .zwj, .zwnj }));
    }
    fn standard(g: Gram) Ends {
        const s0 = g.opt(1, bit(.r));
        return after(g, mods(g, g.step(s0, base)));
    }
    fn broken(g: Gram) Ends {
        const first = g.cats[g.start];
        if (fin & (@as(u32, 1) << @as(u5, @intCast(@min(first.cat, 31)))) != 0) return 1;
        const s0 = g.opt(1, bit(.r));
        return after(g, mods(g, s0)) & ~@as(Ends, 1);
    }
};

fn useMatch(g: Gram) indic.SylMatch {
    const a = indic.internal.longest_(G.standard(g));
    const b = indic.internal.longest_(G.broken(g));
    if (a == 0 and b == 0) return .{ .syl = .other, .len = 0 };
    if (a >= b) return .{ .syl = .consonant, .len = a };
    return .{ .syl = .broken, .len = b };
}

fn rephLen(b: *const ot.Buffer, start: usize, end: usize) usize {
    _ = end;
    return if (catOf(b.info[start]) == .r) 1 else 0;
}

// ------------------------------------------------------------ features

pub fn collect(s: *Shaping) void {
    const p = &s.plan;
    p.addGsubPause(null);
    p.add(tag("locl"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.add(tag("ccmp"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.add(tag("nukt"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.add(tag("akhn"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ | shape.F_PER_SYLLABLE);
    p.addGsubPause(clearSubstituted);
    p.add(tag("rphf"), shape.F_MANUAL_ZWJ | shape.F_PER_SYLLABLE);
    p.addGsubPause(recordRphf);
    p.addGsubPause(clearSubstituted);
    p.add(tag("pref"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ | shape.F_PER_SYLLABLE);
    p.addGsubPause(recordPref);
    for ([_][]const u8{ "rkrf", "abvf", "blwf", "half", "pstf", "vatu", "cjct" }) |t| {
        p.add(tag4(t), shape.F_GLOBAL | shape.F_MANUAL_ZWJ | shape.F_PER_SYLLABLE);
    }
    p.addGsubPause(reorder);
    p.addGsubPause(null);
    for ([_][]const u8{ "abvs", "blws", "haln", "pres", "psts" }) |t| {
        p.add(tag4(t), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    }
    s.zero_marks = .early;
    s.norm = .composed_no_short_circuit;
}

fn tag4(t: []const u8) u32 {
    return @as(u32, t[0]) << 24 | @as(u32, t[1]) << 16 | @as(u32, t[2]) << 8 | t[3];
}

pub fn setup(s: *Shaping) void {
    const b = &s.buf;
    for (b.info[0..b.len]) |*g| g.cat = @intFromEnum(classify(g.cp));
    indic.internal.numberSyllables_(s, useMatch);
    insertDotted(s);
    // rphf may apply at the start of each cluster: to a repha character,
    // or to the first three glyphs (Ra + virama [+ ZWJ]).
    const rphf = s.plan.maskOf(tag("rphf"));
    var i: usize = 0;
    while (i < b.len) {
        const end = indic.internal.sylEnd_(b, i);
        const n: usize = if (catOf(b.info[i]) == .r) 1 else @min(3, end - i);
        for (b.info[i .. i + n]) |*g| g.mask |= rphf;
        i = end;
    }
}

fn insertDotted(s: *Shaping) void {
    indic.internal.insertDottedCircles_(s, .broken, rephLen);
    // The inserted circles are generic bases.
    for (s.buf.info[0..s.buf.len]) |*g| {
        if (g.cp == 0x25CC) g.cat = @intFromEnum(U.gb);
    }
}

fn clearSubstituted(s: *Shaping) void {
    for (s.buf.info[0..s.buf.len]) |*g| g.props &= ~ot.SUBSTITUTED;
}

/// A glyph rphf formed is a repha (only the first in a cluster).
fn recordRphf(s: *Shaping) void {
    const b = &s.buf;
    const mask = s.plan.maskOf(tag("rphf"));
    if (mask == 0) return;
    var i: usize = 0;
    while (i < b.len) {
        const end = indic.internal.sylEnd_(b, i);
        for (b.info[i..end]) |*g| {
            if (g.mask & mask == 0) break;
            if (g.props & ot.SUBSTITUTED != 0) {
                g.cat = @intFromEnum(U.r);
                break;
            }
        }
        i = end;
    }
}

/// A glyph pref formed is a pre-base vowel for reordering.
fn recordPref(s: *Shaping) void {
    const b = &s.buf;
    for (b.info[0..b.len]) |*g| {
        if (g.props & ot.SUBSTITUTED != 0) g.cat = @intFromEnum(U.v_pre);
    }
}

const post_base = bits(&.{ .f_abv, .f_blw, .f_pst, .m_pst, .v_abv, .v_blw, .v_pst, .vm_abv, .vm_blw, .vm_pst });

fn isHalant(g: Info) bool {
    return (catOf(g) == .h or catOf(g) == .hvm) and g.props & ot.LIGATED == 0;
}

fn reorder(s: *Shaping) void {
    const b = &s.buf;
    var i: usize = 0;
    while (i < b.len) {
        const end = indic.internal.sylEnd_(b, i);
        const ty = indic.internal.sylType_(b.info[i]);
        if (ty == .consonant or ty == .broken or ty == .standalone) reorderCluster(b, i, end);
        i = end;
    }
}

fn reorderCluster(b: *ot.Buffer, start: usize, end: usize) void {
    const info = b.info;
    // The repha forward: before the first post-base glyph, else to the end.
    if (catOf(info[start]) == .r and end - start > 1) {
        var q = start + 1;
        while (q < end) : (q += 1) {
            const post = post_base & bit(catOf(info[q])) != 0 or isHalant(info[q]);
            if (post or q == end - 1) {
                const to = if (post) q - 1 else q;
                b.mergeClusters(start, to + 1);
                indic.internal.moveGlyph_(info, start, to);
                break;
            }
        }
    }
    // Pre-base vowels and modifiers back: to the start, or after the last
    // virama before them.
    var j = start;
    for (start..end) |q| {
        const c = catOf(info[q]);
        if (isHalant(info[q])) {
            j = q + 1;
        } else if ((c == .v_pre or c == .vm_pre) and ot.ligComp(info[q]) == 0 and j < q) {
            b.mergeClusters(j, q + 1);
            indic.internal.moveGlyph_(info, q, j);
        }
    }
}
