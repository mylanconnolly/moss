//! The Universal Shaping Engine (Microsoft's "Creating and supporting
//! OpenType fonts for the Universal Shaping Engine"): one cluster model
//! for the complex scripts without a shaper of their own — here Sinhala,
//! Meetei Mayek, Tibetan and Syloti Nagri, and any other script routed
//! to it.
//!
//! Each character's USE category is the specification's mapping of its
//! Indic_Syllabic_Category, Indic_Positional_Category, general category
//! and joining type (`classify`), with the few values Microsoft's own
//! USE data gives differently (`additional`: Tibetan's vowel classes).
//! A cluster is (repha) base (consonant modifiers, virama + base or a
//! subjoined letter)* medials vowels vowel-modifiers finals final-
//! modifiers, each group in the specification's order (`G`); joiners,
//! variation selectors and a ZWNJ before a mark are invisible to it. A
//! cluster without a base is broken and sits on a dotted circle — unless
//! it follows a character no cluster takes (a space, a digit, a tsheg),
//! which then carries it (a "symbol cluster"). Shaping: locl ccmp nukt
//! akhn; rphf (a glyph it forms becomes a repha); pref (a glyph it forms
//! becomes a pre-base vowel); rkrf abvf blwf half pstf vatu cjct; then
//! reordering — the repha moves to just before the first post-base
//! glyph, pre-base vowels and vowel modifiers move to the front of the
//! cluster or just after the last virama — and abvs blws haln pres psts,
//! with marks zeroed before GPOS.

const std = @import("std");
const shape = @import("../shape.zig");
const ot = shape.ot;
const ucd = shape.ucd;
const indic = @import("indic.zig");
const Shaping = shape.Shaping;
const Info = ot.Info;
const tag = shape.tag;
const Ends = indic.internal.Ends_;

/// The USE categories (the specification's names, lowercased; the
/// hieroglyph ones are left out: no script here has them).
pub const U = enum(u8) {
    o, // other: no cluster's
    b, // base: consonant, independent vowel, number
    n, // base number (Brahmi joining numbers)
    gb, // generic base: placeholder, dotted circle, NBSP
    cgj, // joiners, variation selectors, CGJ: invisible to the grammar
    sub, // subjoined consonant
    h, // virama
    hn, // number joiner
    zwnj,
    wj, // word joiner and the other default ignorables
    r, // repha
    cs, // consonant with stacker
    is, // invisible stacker
    sk, // sakot
    hvm, // halant or vowel modifier (Sinhala al-lakuna)
    rk, // reordering killer
    f_abv,
    f_blw,
    f_pst, // final consonants
    m_abv,
    m_blw,
    m_pst,
    m_pre, // medial consonants
    cm_abv,
    cm_blw, // consonant modifiers: nukta, gemination, killer
    v_abv,
    v_blw,
    v_pst,
    v_pre, // dependent vowels
    vm_abv,
    vm_blw,
    vm_pst,
    vm_pre, // vowel modifiers: bindu, visarga, tone marks
    sm_abv,
    sm_blw, // symbol modifiers
    fm_abv,
    fm_blw,
    fm_pst, // final modifiers (syllable modifiers)
};

fn bit(c: U) u64 {
    return @as(u64, 1) << @as(u6, @intCast(@intFromEnum(c)));
}
fn bits(cs: []const U) u64 {
    var m: u64 = 0;
    for (cs) |c| m |= bit(c);
    return m;
}

fn catOf(g: Info) U {
    return @enumFromInt(g.cat);
}

const Side = enum { pre, abv, blw, pst, none };

/// The specification's position classes, per kind of sign.
fn sideOf(kind: enum { f, m, cm, v, vm, sm, fm }, ipc: ucd.Ipc) Side {
    return switch (kind) {
        .f => switch (ipc) {
            .Top => .abv,
            .Bottom => .blw,
            .Right => .pst,
            else => .none,
        },
        .m => switch (ipc) {
            .Top => .abv,
            .Bottom, .Bottom_And_Left, .Bottom_And_Right => .blw,
            .Right => .pst,
            .Left, .Top_And_Bottom_And_Left => .pre,
            else => .none,
        },
        .cm, .sm => switch (ipc) {
            .Top => .abv,
            .Bottom, .Overstruck => .blw,
            else => .none,
        },
        .v => switch (ipc) {
            .Top, .Top_And_Bottom, .Top_And_Bottom_And_Right, .Top_And_Right => .abv,
            .Bottom, .Overstruck, .Bottom_And_Right => .blw,
            .Right => .pst,
            .Left, .Top_And_Left, .Top_And_Left_And_Right, .Left_And_Right => .pre,
            else => .none,
        },
        .vm => switch (ipc) {
            .Top => .abv,
            .Bottom, .Overstruck => .blw,
            .Right => .pst,
            .Left => .pre,
            else => .none,
        },
        .fm => switch (ipc) {
            .Top => .abv,
            .Bottom => .blw,
            .NA => .pst,
            else => .none,
        },
    };
}

fn bySide(s_: Side, pre: U, abv: U, blw: U, pst: U) U {
    return switch (s_) {
        .pre => pre,
        .abv => abv,
        .blw => blw,
        .pst, .none => pst,
    };
}

/// Where Microsoft's USE data (IndicSyllabicCategory-Additional and
/// IndicPositionalCategory-Additional, as HarfBuzz builds its table)
/// gives a category the Unicode properties do not: Tibetan's vowel signs
/// are classed so that the order normalization leaves them in (u before
/// i, e, o: Tibetan's combining classes 132 → 131 and 130 → 132) is the
/// order the grammar wants; its a-chung is a consonant modifier; the
/// rnam bcad (visarga) is no cluster's; head marks are bases.
///
/// These values were read from HarfBuzz 12.3.2's generated USE table
/// (`src/hb-ot-shaper-use-table.hh`, built from Microsoft's USE data in
/// `src/ms-use/`). Credit and both licences: `third_party/harfbuzz/`.
fn additional(cp: u32) ?U {
    return switch (cp) {
        0x0F00, 0x0F01, 0x0F04...0x0F06 => .b,
        0x0F71 => .cm_blw,
        0x0F72, 0x0F7A...0x0F7D, 0x0F80 => .v_blw,
        0x0F74 => .v_abv,
        0x0F7F => .o,
        0x0F86, 0x0F87 => .vm_abv,
        // The generic bases the specification lists (and the dotted
        // circle, a base to HarfBuzz).
        0x25CC => .b,
        0x2015, 0x2022, 0x25FB...0x25FE => .o,
        else => null,
    };
}

pub fn classify(cp: u32) U {
    if (additional(cp)) |u| return u;
    const p = shape.props(cp);
    const mark = shape.isMarkGc(p.gc);
    // Letters, digits and the rest: the coarse general category has no
    // Lo; a non-mark here is taken as a letter where the rules ask.
    const lo = !mark and p.gc == .Other;
    var isc = p.isc;
    // Tibetan signs Unicode gives no category (as the specification).
    if (cp == 0x0F18 or cp == 0x0F19 or cp == 0x0F3E or cp == 0x0F3F) isc = .Vowel_Dependent;
    const jt_letter = (p.jt == .C or p.jt == .D or p.jt == .L or p.jt == .R) and isc != .Joiner;
    switch (isc) {
        .Number, .Consonant, .Consonant_Head_Letter, .Tone_Letter, .Vowel_Independent => return .b,
        else => {},
    }
    if (jt_letter) return .b;
    if (lo and (isc == .Avagraha or isc == .Bindu or isc == .Consonant_Final or isc == .Consonant_Medial or isc == .Consonant_Subjoined or isc == .Vowel or isc == .Vowel_Dependent)) return .b;
    if (isc == .Consonant_Placeholder) return .gb;
    if (cp == 0x00A0) return .gb; // HarfBuzz's placeholder too
    if (isc == .Joiner or (p.ignorable and mark)) return .cgj;
    if (cp == 0x034F or (cp >= 0xFE00 and cp <= 0xFE0F)) return .cgj;
    return switch (isc) {
        .Brahmi_Joining_Number => .n,
        .Consonant_Final => if (!lo) bySide(sideOf(.f, p.ipc), .f_pst, .f_abv, .f_blw, .f_pst) else .b,
        .Consonant_Succeeding_Repha => bySide(sideOf(.f, p.ipc), .f_pst, .f_abv, .f_blw, .f_pst),
        .Syllable_Modifier => bySide(sideOf(.fm, p.ipc), .fm_pst, .fm_abv, .fm_blw, .fm_pst),
        .Consonant_Medial, .Consonant_Initial_Postfixed => bySide(sideOf(.m, p.ipc), .m_pre, .m_abv, .m_blw, .m_pst),
        .Nukta, .Gemination_Mark, .Consonant_Killer => if (sideOf(.cm, p.ipc) == .blw) .cm_blw else .cm_abv,
        .Consonant_Subjoined => .sub,
        .Consonant_With_Stacker => .cs,
        .Virama => if (cp == 0x0DCA) .hvm else .h,
        .Number_Joiner => .hn,
        .Invisible_Stacker => if (cp == 0x1A60) .sk else .is,
        .Non_Joiner => .zwnj,
        .Reordering_Killer => .rk,
        .Consonant_Preceding_Repha, .Consonant_Prefixed => .r,
        .Pure_Killer => bySide(sideOf(.v, p.ipc), .v_pre, .v_abv, .v_blw, .v_pst),
        .Vowel, .Vowel_Dependent => bySide(sideOf(.v, p.ipc), .v_pre, .v_abv, .v_blw, .v_pst),
        .Tone_Mark, .Cantillation_Mark, .Register_Shifter, .Visarga => bySide(sideOf(.vm, p.ipc), .vm_pre, .vm_abv, .vm_blw, .vm_pst),
        .Bindu => bySide(sideOf(.vm, p.ipc), .vm_pre, .vm_abv, .vm_blw, .vm_pst),
        else => if (cp == 0x200C) .zwnj else if (p.ignorable) .wj else .o,
    };
}

// ------------------------------------------------------------ clusters

/// The grammar's view of the buffer from one syllable's start: the
/// glyphs it reads, joiners and variation selectors (and a ZWNJ before
/// a mark) skipped. Position k is the k-th glyph read.
const UGram = struct {
    info: []const Info,
    pos: [max + 1]u32 = undefined, // buffer index of read glyph k; pos[n] the end
    n: usize = 0,

    const max = 63;

    fn cat(g: *const UGram, k: usize) U {
        return catOf(g.info[g.pos[k]]);
    }

    fn step(g: *const UGram, set: Ends, mask: u64) Ends {
        var out: Ends = 0;
        var rest = set;
        while (rest != 0) {
            const k: u6 = @intCast(@ctz(rest));
            rest &= rest - 1;
            if (k >= g.n) continue;
            if (mask & bit(g.cat(k)) != 0) out |= @as(Ends, 1) << (k + 1);
        }
        return out;
    }
    fn opt(g: *const UGram, set: Ends, mask: u64) Ends {
        return set | g.step(set, mask);
    }
    /// c*: any number of glyphs of `mask`.
    fn many(g: *const UGram, set: Ends, mask: u64) Ends {
        var acc = set;
        var frontier = set;
        while (frontier != 0) {
            const nxt = g.step(frontier, mask) & ~acc;
            acc |= nxt;
            frontier = nxt;
        }
        return acc;
    }
    fn star(g: *const UGram, set: Ends, comptime f: fn (*const UGram, Ends) Ends) Ends {
        var acc = set;
        var frontier = set;
        while (frontier != 0) {
            const nxt = f(g, frontier) & ~acc;
            acc |= nxt;
            frontier = nxt;
        }
        return acc;
    }
};

fn skipped(info: []const Info, i: usize) bool {
    const c = catOf(info[i]);
    if (c == .cgj) return true;
    if (c != .zwnj) return false;
    // A ZWNJ before a mark is read through.
    var j = i + 1;
    while (j < info.len and catOf(info[j]) == .cgj) j += 1;
    return j < info.len and shape.isMarkGc(@enumFromInt(@as(u3, @truncate(info[j].uflags))));
}

// The specification's cluster grammar (HarfBuzz's machine is the same):
//   h            = H | HVM | IS | Sk
//   cons_mods    = CMAbv* CMBlw* ((h B | SUB) CMAbv* CMBlw*)*
//   medials      = MPre? MAbv? MBlw? MPst?
//   vowels       = VPre* VAbv* VBlw* VPst* | H
//   vowel_mods   = HVM? VMPre* VMAbv* VMBlw* VMPst*
//   finals       = FAbv* FBlw* FPst*
//   final_mods   = FMAbv* FMBlw* | FMPst?
//   start        = (R | CS)? (B | GB)
//   middle       = cons_mods medials vowels vowel_mods (Sk B)*
//   tail         = middle finals final_mods
//   standard     = start tail;   virama-terminated = start cons_mods (IS | RK)
//   symbol       = (O | GB) any_tail?;   broken = R? any_tail
//   numeral      = N (HN N)*, and N (HN N)* HN
// each optionally followed by a ZWNJ; the longest wins, the first listed
// on a tie.
const G = struct {
    const hh = bits(&.{ .h, .hvm, .is, .sk });

    fn consMods1(g: *const UGram, s: Ends) Ends {
        const j = g.step(g.step(s, hh), bit(.b)) | g.step(s, bit(.sub));
        return g.many(g.many(j, bit(.cm_abv)), bit(.cm_blw));
    }
    fn consMods(g: *const UGram, s: Ends) Ends {
        const t = g.many(g.many(s, bit(.cm_abv)), bit(.cm_blw));
        return g.star(t, consMods1);
    }
    fn middle(g: *const UGram, s0: Ends) Ends {
        var s = consMods(g, s0);
        for ([_]U{ .m_pre, .m_abv, .m_blw, .m_pst }) |c| s = g.opt(s, bit(c));
        var v = s;
        for ([_]U{ .v_pre, .v_abv, .v_blw, .v_pst }) |c| v = g.many(v, bit(c));
        s = v | g.step(s, bit(.h));
        s = g.opt(s, bit(.hvm));
        for ([_]U{ .vm_pre, .vm_abv, .vm_blw, .vm_pst }) |c| s = g.many(s, bit(c));
        return g.star(s, sakotB);
    }
    fn sakotB(g: *const UGram, s: Ends) Ends {
        return g.step(g.step(s, bit(.sk)), bit(.b));
    }
    fn tail(g: *const UGram, s0: Ends) Ends {
        var s = middle(g, s0);
        for ([_]U{ .f_abv, .f_blw, .f_pst }) |c| s = g.many(s, bit(c));
        const fm = g.many(g.many(s, bit(.fm_abv)), bit(.fm_blw));
        return fm | g.step(s, bit(.fm_pst));
    }
    fn viramaTail(g: *const UGram, s: Ends) Ends {
        return g.step(consMods(g, s), bits(&.{ .is, .rk }));
    }
    fn sakotTail(g: *const UGram, s: Ends) Ends {
        return g.step(middle(g, s), bit(.sk));
    }
    fn symbolTail(g: *const UGram, s: Ends) Ends {
        const a = g.many(g.step(g.many(s, bit(.sm_abv)), bit(.sm_abv)), bit(.sm_blw));
        return a | g.step(g.many(s, bit(.sm_blw)), bit(.sm_blw));
    }
    fn anyTail(g: *const UGram, s: Ends) Ends {
        return tail(g, s) | sakotTail(g, s) | symbolTail(g, s) | viramaTail(g, s);
    }
    fn hnN(g: *const UGram, s: Ends) Ends {
        return g.step(g.step(s, bit(.hn)), bit(.n));
    }
    fn start(g: *const UGram) Ends {
        return g.step(g.opt(1, bits(&.{ .r, .cs })), bits(&.{ .b, .gb }));
    }
};

const Kind = enum { virama_terminated, sakot_terminated, standard, number_joiner_terminated, numeral, symbol, fm_alone, broken, other };

fn longest(e: Ends) usize {
    if (e <= 1) return 0;
    return 63 - @clz(e);
}

fn useMatch(g: *const UGram) struct { kind: Kind, len: usize } {
    const s = G.start(g);
    const nums = g.star(g.step(1, bit(.n)), G.hnN);
    const o = g.step(1, bits(&.{ .o, .gb }));
    const rr = g.opt(1, bit(.r));
    const cands = [_]Ends{
        G.viramaTail(g, s),
        G.sakotTail(g, s),
        G.tail(g, s),
        g.step(nums, bit(.hn)),
        nums,
        o | G.anyTail(g, o),
        g.step(1, bit(.fm_pst)),
        G.anyTail(g, rr) | g.star(G.hnN(g, rr), G.hnN) | g.step(g.star(rr, G.hnN), bit(.hn)),
    };
    var best: Kind = .other;
    var best_len: usize = 0;
    for (cands, 0..) |e, i| {
        // A trailing ZWNJ belongs to every cluster but the lone final
        // modifier.
        const ends = if (i == 6) e else g.opt(e, bit(.zwnj));
        const l = longest(ends);
        if (l > best_len) {
            best_len = l;
            best = @enumFromInt(i);
        }
    }
    if (best_len == 0) return .{ .kind = .other, .len = 1 };
    return .{ .kind = best, .len = best_len };
}

/// Number the syllables over the buffer (serial << 4 | indic.Syl type):
/// each standard, virama-terminated and numeral cluster a `consonant`
/// one, a symbol cluster `symbol`, a broken one `broken`, the rest
/// `other`. The glyphs the grammar reads through belong to the syllable
/// before them.
fn numberSyllables(s: *Shaping) void {
    const b = &s.buf;
    const info = b.info[0..b.len];
    var i: usize = 0;
    var serial: u8 = 1;
    // Leading glyphs the grammar skips are a syllable of their own.
    while (i < info.len and skipped(info, i)) : (i += 1) info[i].syllable = (serial << 4) | @intFromEnum(indic.Syl.other);
    if (i > 0) serial += 1;
    while (i < info.len) {
        var g: UGram = .{ .info = info };
        var j = i;
        while (j < info.len and g.n < UGram.max) : (j += 1) {
            if (skipped(info, j)) continue;
            g.pos[g.n] = @intCast(j);
            g.n += 1;
        }
        const m = useMatch(&g);
        // The syllable runs to the next glyph read after it.
        var end: usize = if (m.len < g.n) g.pos[m.len] else info.len;
        if (m.len >= g.n and g.n == UGram.max) end = g.pos[g.n - 1] + 1;
        const ty: indic.Syl = switch (m.kind) {
            .virama_terminated, .sakot_terminated, .standard, .number_joiner_terminated, .numeral => .consonant,
            .symbol => .symbol,
            .broken => .broken,
            .fm_alone, .other => .other,
        };
        for (info[i..end]) |*x| x.syllable = (serial << 4) | @intFromEnum(ty);
        serial = if (serial == 15) 1 else serial + 1;
        i = end;
    }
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
    numberSyllables(s);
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
    // The inserted circles are bases.
    for (s.buf.info[0..s.buf.len]) |*g| {
        if (g.cp == 0x25CC) g.cat = @intFromEnum(U.b);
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

/// A glyph pref formed is a pre-base vowel for reordering (the first in
/// a cluster).
fn recordPref(s: *Shaping) void {
    const b = &s.buf;
    var i: usize = 0;
    while (i < b.len) {
        const end = indic.internal.sylEnd_(b, i);
        for (b.info[i..end]) |*g| if (g.props & ot.SUBSTITUTED != 0) {
            g.cat = @intFromEnum(U.v_pre);
            break;
        };
        i = end;
    }
}

/// What a repha moves in front of (the specification's post-base set,
/// which counts the pre-base medials and vowels too).
const post_base = bits(&.{ .f_abv, .f_blw, .f_pst, .fm_abv, .fm_blw, .fm_pst, .m_abv, .m_blw, .m_pst, .m_pre, .v_abv, .v_blw, .v_pst, .v_pre, .vm_abv, .vm_blw, .vm_pst, .vm_pre });

fn isHalant(g: Info) bool {
    return (catOf(g) == .h or catOf(g) == .hvm or catOf(g) == .is) and g.props & ot.LIGATED == 0;
}

fn reorder(s: *Shaping) void {
    const b = &s.buf;
    var i: usize = 0;
    while (i < b.len) {
        const end = indic.internal.sylEnd_(b, i);
        const ty = indic.internal.sylType_(b.info[i]);
        if (ty == .consonant or ty == .broken or ty == .standalone or ty == .symbol) reorderCluster(b, i, end);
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

test "use: categories as the specification gives them" {
    const t = std.testing;
    try t.expectEqual(U.b, classify(0x0F40)); // ka
    try t.expectEqual(U.sub, classify(0x0F90)); // subjoined ka
    try t.expectEqual(U.v_blw, classify(0x0F72)); // i (Microsoft's class)
    try t.expectEqual(U.v_abv, classify(0x0F74)); // u
    try t.expectEqual(U.cm_blw, classify(0x0F71)); // a-chung
    try t.expectEqual(U.o, classify(0x0F7F)); // rnam bcad
    try t.expectEqual(U.o, classify(0x0F0B)); // tsheg
    try t.expectEqual(U.h, classify(0xA806)); // hasanta
    try t.expectEqual(U.v_blw, classify(0xA82C)); // alternate hasanta
    try t.expectEqual(U.v_pst, classify(0xA823));
    try t.expectEqual(U.hvm, classify(0x0DCA)); // al-lakuna
    try t.expectEqual(U.v_pre, classify(0x0DDA)); // ෛ…, pre-base with more
    try t.expectEqual(U.b, classify(0xABDB)); // Meetei final letters are bases
    try t.expectEqual(U.cgj, classify(0x200D));
    try t.expectEqual(U.zwnj, classify(0x200C));
}
