//! The Brahmic shapers. Indic (Devanagari, Bengali, Gurmukhi, Gujarati,
//! Oriya, Tamil, Telugu, Kannada, Malayalam) follows Microsoft's
//! "Developing OpenType Fonts for <script>" specifications, both the
//! current model (`dev2`, `bng2`, ...) and the old one (`deva`, ...):
//!
//!  1. Each character gets a category and a position from the Unicode
//!     Indic_Syllabic_Category and Indic_Positional_Category (shape/ucd.zig)
//!     and the script (`classify`).
//!  2. The text is cut into syllables by the grammar of the spec
//!     (consonant, vowel, standalone, symbol, broken clusters: `findSyllables`),
//!     a broken one getting a dotted circle to sit on.
//!  3. Initial reordering (`initialReorder`, after `locl`/`ccmp`): the base
//!     consonant is found (asking the font which consonants have below-
//!     or post-base forms), a leading Ra + virama becomes a reph if the
//!     font makes one, pre-base matras move before the consonants, and
//!     each glyph is masked for the basic features it may take.
//!  4. The basic features, one stage each: nukt akhn rphf rkrf pref blwf
//!     abvf half pstf vatu cjct.
//!  5. Final reordering (`finalReorder`): the pre-base matra moves up to
//!     the last half form, the reph to its script's place, a pre-base
//!     reordering consonant (Malayalam/Telugu/Kannada ra) before the base.
//!  6. The presentation features: init pres abvs blws psts haln, then
//!     the common ones and GPOS (abvm blwm dist kern mark mkmk).
//!
//! Khmer and Myanmar have syllable models of their own (`khmer`,
//! `myanmar` below); Sinhala, Meetei Mayek and the scripts without a
//! dedicated shaper use the Universal Shaping Engine's cluster model
//! (`use*` below).

const std = @import("std");
const shape = @import("../shape.zig");
const ot = shape.ot;
const ucd = shape.ucd;
const Shaping = shape.Shaping;
const Info = ot.Info;
const tag = shape.tag;

// ------------------------------------------------------------ categories

pub const Cat = enum(u8) { x, c, v, n, h, zwnj, zwj, m, sm, a, placeholder, dotted, rs, repha, ra, symbol, cs, cm, vs };

fn bit(c: Cat) u32 {
    return @as(u32, 1) << @as(u5, @intCast(@intFromEnum(c)));
}
fn bits(cs: []const Cat) u32 {
    var m: u32 = 0;
    for (cs) |c| m |= bit(c);
    return m;
}

pub const Pos = enum(u8) {
    start = 0,
    ra_reph = 1,
    pre_m = 2,
    pre_c = 3,
    base_c = 4,
    after_main = 5,
    above_c = 6,
    before_sub = 7,
    below_c = 8,
    after_sub = 9,
    before_post = 10,
    post_c = 11,
    after_post = 12,
    smvd = 14,
    end = 15,
};

fn catOf(g: Info) Cat {
    return @enumFromInt(g.cat);
}
fn posOf(g: Info) Pos {
    return @enumFromInt(g.spos);
}

/// Whether `g` is still a `c` character: a glyph GSUB made by ligating
/// is no longer any one of the characters it came from.
fn isCat(g: Info, c: Cat) bool {
    return g.props & ot.LIGATED == 0 and catOf(g) == c;
}

const consonant_like = bits(&.{ .c, .cs, .ra, .cm, .v, .placeholder, .dotted });
fn isConsonant(g: Info) bool {
    return g.props & ot.LIGATED == 0 and consonant_like & bit(catOf(g)) != 0;
}
fn isJoiner(g: Info) bool {
    return isCat(g, .zwj) or isCat(g, .zwnj);
}
fn isHalant(g: Info) bool {
    return isCat(g, .h);
}

const ScriptKind = enum { deva, beng, guru, gujr, orya, taml, telu, knda, mlym, other };

fn kindOf(s: shape.Script) ScriptKind {
    return switch (s) {
        .devanagari => .deva,
        .bengali => .beng,
        .gurmukhi => .guru,
        .gujarati => .gujr,
        .oriya => .orya,
        .tamil => .taml,
        .telugu => .telu,
        .kannada => .knda,
        .malayalam => .mlym,
        else => .other,
    };
}

const RephMode = enum { implicit, explicit, log_repha };

/// Per script: the virama, where reph goes, how it is requested, and
/// whether pre-base consonants may take below-base forms. From the
/// script specifications.
const Config = struct { virama: u32, reph_pos: Pos, reph_mode: RephMode, blwf_post_only: bool };

fn configOf(k: ScriptKind) Config {
    return switch (k) {
        .deva => .{ .virama = 0x094D, .reph_pos = .before_post, .reph_mode = .implicit, .blwf_post_only = false },
        .beng => .{ .virama = 0x09CD, .reph_pos = .after_sub, .reph_mode = .implicit, .blwf_post_only = false },
        .guru => .{ .virama = 0x0A4D, .reph_pos = .before_sub, .reph_mode = .implicit, .blwf_post_only = false },
        .gujr => .{ .virama = 0x0ACD, .reph_pos = .before_post, .reph_mode = .implicit, .blwf_post_only = false },
        .orya => .{ .virama = 0x0B4D, .reph_pos = .after_main, .reph_mode = .implicit, .blwf_post_only = false },
        .taml => .{ .virama = 0x0BCD, .reph_pos = .after_post, .reph_mode = .implicit, .blwf_post_only = false },
        .telu => .{ .virama = 0x0C4D, .reph_pos = .after_post, .reph_mode = .explicit, .blwf_post_only = true },
        .knda => .{ .virama = 0x0CCD, .reph_pos = .after_post, .reph_mode = .implicit, .blwf_post_only = true },
        .mlym => .{ .virama = 0x0D4D, .reph_pos = .after_main, .reph_mode = .log_repha, .blwf_post_only = false },
        .other => .{ .virama = 0, .reph_pos = .before_post, .reph_mode = .implicit, .blwf_post_only = false },
    };
}

fn isRa(cp: u32) bool {
    return switch (cp) {
        0x0930, 0x09B0, 0x09F0, 0x0AB0, 0x0B30, 0x0BB0, 0x0C30, 0x0CB0, 0x0D30 => true,
        else => false,
    };
}

/// Where a dependent vowel sits, by its positional category and script.
fn matraPos(cp: u32, ipc: ucd.Ipc, k: ScriptKind) Pos {
    const name = @tagName(ipc);
    const left = std.mem.eql(u8, name, "Left");
    if (left) return .pre_m;
    const has_right = std.mem.indexOf(u8, name, "Right") != null;
    const has_top = std.mem.indexOf(u8, name, "Top") != null;
    const has_bottom = std.mem.indexOf(u8, name, "Bottom") != null;
    if (has_right) return switch (k) {
        .deva => .after_sub,
        .beng, .guru, .orya, .taml, .mlym => .after_post,
        .telu => if (cp <= 0x0C42) .before_sub else .after_sub,
        .knda => if (cp < 0x0CC3 or cp > 0x0CD6) .before_sub else .after_sub,
        else => .after_sub,
    };
    if (has_top) return switch (k) {
        .guru => .after_post,
        .orya => .after_main,
        .telu, .knda => .before_sub,
        else => .after_sub,
    };
    if (has_bottom) return switch (k) {
        .guru, .taml, .mlym => .after_post,
        .telu, .knda => .before_sub,
        else => .after_sub,
    };
    return .after_sub;
}

/// Category and initial position of a code point in an Indic run.
fn classify(cp: u32, k: ScriptKind) struct { cat: Cat, pos: Pos } {
    switch (cp) {
        0x200C => return .{ .cat = .zwnj, .pos = .end },
        0x200D => return .{ .cat = .zwj, .pos = .end },
        0x25CC => return .{ .cat = .dotted, .pos = .end },
        0x00A0, 0x00D7, 0x2010...0x2014, 0x2022, 0x25FB...0x25FE => return .{ .cat = .placeholder, .pos = .end },
        0x0D4E => return .{ .cat = .repha, .pos = .end },
        // Oriya candrabindu sits before the sub-joined forms (its spec).
        0x0B01 => return .{ .cat = .sm, .pos = .before_sub },
        0xFE00...0xFE0F => return .{ .cat = .vs, .pos = .end },
        else => {},
    }
    const p = shape.props(cp);
    const cat: Cat = switch (p.isc) {
        .Consonant, .Consonant_Dead, .Consonant_Head_Letter, .Consonant_Subjoined, .Consonant_Final, .Consonant_Initial_Postfixed, .Consonant_Succeeding_Repha => .c,
        .Consonant_Medial => .cm,
        .Consonant_Preceding_Repha => .repha,
        .Consonant_With_Stacker => .cs,
        .Consonant_Placeholder, .Number => .placeholder,
        .Vowel_Independent, .Vowel => .v,
        .Vowel_Dependent, .Pure_Killer => .m,
        .Nukta => .n,
        .Virama, .Invisible_Stacker => .h,
        .Bindu, .Visarga, .Syllable_Modifier, .Gemination_Mark => .sm,
        .Cantillation_Mark, .Tone_Mark => .a,
        .Avagraha => .symbol,
        .Register_Shifter => .rs,
        else => .x,
    };
    return switch (cat) {
        .c => .{ .cat = if (isRa(cp)) .ra else .c, .pos = .base_c },
        .v, .placeholder, .cs, .cm => .{ .cat = cat, .pos = .base_c },
        .m => .{ .cat = .m, .pos = matraPos(cp, p.ipc, k) },
        .sm, .a => .{ .cat = cat, .pos = .smvd },
        else => .{ .cat = cat, .pos = .end },
    };
}

// ------------------------------------------------------------ normalization hooks

pub fn preNormalize(s: *Shaping) void {
    s.norm = .composed_no_short_circuit;
}

pub fn decompose(s: *Shaping, cp: u32, out: *[8]u32, n: *usize) bool {
    _ = n;
    _ = out;
    switch (s.kind) {
        .indic => switch (cp) {
            // These stay whole: decomposed they would read as a reph
            // or a different vowel (as Uniscribe and HarfBuzz keep them).
            0x0931, 0x09DC, 0x09DD, 0x0B94 => return blockDecomposition(),
            else => {},
        },
        else => {},
    }
    return false;
}

/// A sentinel the caller tests: `true` from decompose with n == 0 means
/// "keep this code point whole".
fn blockDecomposition() bool {
    return false;
}

pub fn keepWhole(s: *const Shaping, cp: u32) bool {
    return s.kind == .indic and (cp == 0x0931 or cp == 0x09DC or cp == 0x09DD or cp == 0x0B94);
}

pub fn compose(s: *Shaping, a: u32, b: u32) ?u32 {
    _ = s;
    // A split vowel stays split: its parts are what the font positions.
    if (shape.isMarkGc(shape.props(a).gc)) return null;
    // Bengali YYA: excluded from composition, but fonts want it whole.
    if (a == 0x09AF and b == 0x09BC) return 0x09DF;
    return shape.composeCanonical(a, b);
}

// ------------------------------------------------------------ features

const basic = [_][]const u8{ "nukt", "akhn", "rphf", "rkrf", "pref", "blwf", "abvf", "half", "pstf", "vatu", "cjct" };
const basic_global = [_]bool{ true, true, false, true, false, false, false, false, false, true, true };
const presentation = [_][]const u8{ "init", "pres", "abvs", "blws", "psts", "haln" };
const presentation_global = [_]bool{ false, true, true, true, true, true };

fn tagOf(comptime t: []const u8) u32 {
    return tag(t);
}

pub fn collectIndic(s: *Shaping) void {
    const p = &s.plan;
    p.addGsubPause(null);
    p.add(tag("locl"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.add(tag("ccmp"), shape.F_GLOBAL | shape.F_PER_SYLLABLE);
    p.addGsubPause(initialReorder);
    inline for (basic, basic_global) |t, g| {
        p.add(tag(t), shape.F_MANUAL_JOINERS | shape.F_PER_SYLLABLE | (if (g) shape.F_GLOBAL else 0));
        p.addGsubPause(null);
    }
    p.addGsubPause(finalReorder);
    inline for (presentation, presentation_global) |t, g| {
        p.add(tag(t), shape.F_MANUAL_JOINERS | shape.F_PER_SYLLABLE | (if (g) shape.F_GLOBAL else 0));
    }
    s.zero_marks = .none;
    s.norm = .composed_no_short_circuit;
}

pub fn collectKhmer(s: *Shaping) void {
    khmer.collect(s);
}
pub fn collectMyanmar(s: *Shaping) void {
    myanmar.collect(s);
}
pub fn collectUse(s: *Shaping) void {
    use.collect(s);
}

pub fn setupMasks(s: *Shaping) void {
    switch (s.kind) {
        .indic => setupIndic(s),
        .khmer => khmer.setup(s),
        .myanmar => myanmar.setup(s),
        .use => use.setup(s),
        else => {},
    }
}

// ------------------------------------------------------------ syllables

/// Sets of possible syllable ends, as bits relative to the start: the
/// grammar is evaluated over all paths at once, and the longest wins.
const Ends = u64;
const max_syllable = 63;

const Gram = struct {
    cats: []const Info,
    start: usize,
    limit: usize,

    pub fn step(g: Gram, set: Ends, mask: u32) Ends {
        var out: Ends = 0;
        var rest = set;
        while (rest != 0) {
            const k: u6 = @intCast(@ctz(rest));
            rest &= rest - 1;
            const i = g.start + k;
            if (k == max_syllable or i >= g.limit) continue;
            // (Categories are raw: each shaper has its own set, all < 32.)
            if (g.cats[i].cat < 32 and mask & (@as(u32, 1) << @as(u5, @intCast(g.cats[i].cat))) != 0) out |= @as(Ends, 1) << (k + 1);
        }
        return out;
    }
    pub fn opt(g: Gram, set: Ends, mask: u32) Ends {
        return set | g.step(set, mask);
    }
    pub fn star(g: Gram, set: Ends, comptime f: fn (Gram, Ends) Ends) Ends {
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

// The Indic grammar (after the script specifications' syllable rules):
//   c  = C | Ra ;  z = ZWJ | ZWNJ ;  reph = Ra H | Repha
//   n  = ((ZWNJ? RS)? (N N?)?)
//   cn = c ZWJ? n
//   matra_group = z* M N? H?
//   syllable_tail = (z? SM SM? ZWNJ?)? A*
//   halant_group = z? H (ZWJ N?)?
//   final_halant_group = halant_group | H ZWNJ
//   halant_or_matra_group = final_halant_group | matra_group*
//   complex_syllable_tail = (halant_group cn)* CM? halant_or_matra_group syllable_tail
//                           (CM: Gurmukhi yakash, after the last consonant)
//   consonant_syllable = (Repha | CS)? cn complex_syllable_tail
//   vowel_syllable = reph? V n (ZWJ | complex_syllable_tail)
//   standalone_cluster = ((Repha | CS)? PLACEHOLDER | reph? DOTTEDCIRCLE) n complex_syllable_tail
//   symbol_cluster = Symbol syllable_tail
//   broken_cluster = reph? n complex_syllable_tail

const G = struct {
    const c_ = bits(&.{ .c, .ra });
    const z = bits(&.{ .zwj, .zwnj });

    fn n(g: Gram, s: Ends) Ends {
        const rs = g.step(g.opt(s, bit(.zwnj)), bit(.rs));
        const t = s | rs;
        const n1 = g.step(t, bit(.n));
        return t | n1 | g.step(n1, bit(.n));
    }
    fn cn(g: Gram, s: Ends) Ends {
        return n(g, g.opt(g.step(s, c_), bit(.zwj)));
    }
    fn reph(g: Gram, s: Ends) Ends {
        return g.step(g.step(s, bit(.ra)), bit(.h)) | g.step(s, bit(.repha));
    }
    fn zstar1(g: Gram, s: Ends) Ends {
        return g.step(s, z);
    }
    fn matraGroup(g: Gram, s: Ends) Ends {
        const m = g.step(g.star(s, zstar1), bit(.m));
        return g.opt(g.opt(m, bit(.n)), bit(.h));
    }
    fn astar1(g: Gram, s: Ends) Ends {
        return g.step(s, bit(.a));
    }
    fn tail(g: Gram, s: Ends) Ends {
        const sm = g.step(g.opt(s, z), bit(.sm));
        const t = s | g.opt(g.opt(sm, bit(.sm)), bit(.zwnj));
        return g.star(t, astar1);
    }
    fn halantGroup(g: Gram, s: Ends) Ends {
        const h = g.step(g.opt(s, z), bit(.h));
        const j = g.step(h, bit(.zwj));
        return h | j | g.step(j, bit(.n));
    }
    fn finalHalantGroup(g: Gram, s: Ends) Ends {
        return halantGroup(g, s) | g.step(g.step(s, bit(.h)), bit(.zwnj));
    }
    fn hcn(g: Gram, s: Ends) Ends {
        return cn(g, halantGroup(g, s));
    }
    fn complexTail(g: Gram, s: Ends) Ends {
        const t = g.opt(g.star(s, hcn), bit(.cm));
        const hm = finalHalantGroup(g, t) | g.star(t, matraGroup);
        return tail(g, hm);
    }
    fn consonant(g: Gram) Ends {
        const s0 = g.opt(1, bits(&.{ .repha, .cs }));
        return complexTail(g, cn(g, s0));
    }
    fn vowel(g: Gram) Ends {
        const s0 = 1 | reph(g, 1);
        const v = n(g, g.step(s0, bit(.v)));
        return g.step(v, bit(.zwj)) | complexTail(g, v);
    }
    fn standalone(g: Gram) Ends {
        const a = g.step(g.opt(1, bits(&.{ .repha, .cs })), bit(.placeholder));
        const b = g.step(1 | reph(g, 1), bit(.dotted));
        return complexTail(g, n(g, a | b));
    }
    fn symbol(g: Gram) Ends {
        return tail(g, g.step(1, bit(.symbol)));
    }
    fn broken(g: Gram) Ends {
        return complexTail(g, n(g, 1 | reph(g, 1)));
    }
};

pub const Syl = enum(u4) { consonant, vowel, standalone, symbol, broken, other };

pub const SylMatch = struct { syl: Syl, len: usize };

fn longest(e: Ends) usize {
    if (e <= 1) return 0;
    return 63 - @clz(e);
}

/// Number the syllables (serial << 4 | type) over the whole buffer with
/// `match`, which gives a syllable's type and length at a position.
fn numberSyllables(s: *Shaping, comptime match: fn (Gram) SylMatch) void {
    const b = &s.buf;
    var i: usize = 0;
    var serial: u8 = 1;
    while (i < b.len) {
        const g = Gram{ .cats = b.info[0..b.len], .start = i, .limit = @min(b.len, i + max_syllable) };
        const r = match(g);
        const len = @max(r.len, 1);
        const ty: Syl = if (r.len == 0) .other else r.syl;
        for (b.info[i..@min(i + len, b.len)]) |*x| x.syllable = (serial << 4) | @intFromEnum(ty);
        serial = if (serial == 15) 1 else serial + 1;
        i += len;
    }
}

fn indicMatch(g: Gram) SylMatch {
    const cands = [_]SylMatch{
        .{ .syl = .consonant, .len = longest(G.consonant(g)) },
        .{ .syl = .vowel, .len = longest(G.vowel(g)) },
        .{ .syl = .standalone, .len = longest(G.standalone(g)) },
        .{ .syl = .symbol, .len = longest(G.symbol(g)) },
        .{ .syl = .broken, .len = longest(G.broken(g)) },
    };
    var best = cands[0];
    for (cands[1..]) |c| if (c.len > best.len) {
        best = c;
    };
    return .{ .syl = best.syl, .len = best.len };
}

fn sylType(g: Info) Syl {
    return @enumFromInt(@as(u4, @truncate(g.syllable)));
}

/// The syllable starting at `start`: its end.
fn sylEnd(b: *const ot.Buffer, start: usize) usize {
    var e = start + 1;
    while (e < b.len and b.info[e].syllable == b.info[start].syllable) e += 1;
    return e;
}

/// Give each broken cluster a dotted circle to sit on (after a leading
/// reph), as the script specifications ask, when the font has one.
fn insertDottedCircles(s: *Shaping, broken: Syl, comptime reph_len: fn (*const ot.Buffer, usize, usize) usize) void {
    const b = &s.buf;
    const dc = s.glyphOf(0x25CC);
    if (dc == 0) return;
    var count: usize = 0;
    for (0..b.len) |i| {
        if (sylType(b.info[i]) == broken and (i == 0 or b.info[i - 1].syllable != b.info[i].syllable)) count += 1;
    }
    if (count == 0 or !b.ensure(b.len + count)) return;
    b.clearOutput();
    var last_syl: u8 = 0;
    while (b.idx < b.len) {
        const g = b.info[b.idx];
        if (sylType(g) == broken and g.syllable != last_syl) {
            last_syl = g.syllable;
            const end = sylEnd(b, b.idx);
            const rl = reph_len(b, b.idx, end);
            for (0..rl) |_| b.nextGlyph();
            var d = g;
            d.cp = 0x25CC;
            d.gid = dc;
            s.setProps(&d);
            d.cat = @intFromEnum(Cat.dotted);
            d.spos = @intFromEnum(Pos.base_c);
            d.mask = s.plan.global_mask;
            d.props = if (s.gdef.hasClasses()) s.gdef.props(dc) else ot.BASE;
            d.cluster = b.info[b.idx].cluster;
            b.out[b.out_len] = d;
            b.out_len += 1;
            continue;
        }
        b.nextGlyph();
    }
    b.sync();
    // Now a standalone cluster.
    for (b.info[0..b.len]) |*g| if (sylType(g.*) == broken) {
        g.syllable = (g.syllable & 0xF0) | @intFromEnum(Syl.standalone);
    };
}

fn indicRephLen(b: *const ot.Buffer, start: usize, end: usize) usize {
    if (start + 1 < end and catOf(b.info[start]) == .ra and catOf(b.info[start + 1]) == .h) return 2;
    if (catOf(b.info[start]) == .repha) return 1;
    return 0;
}

fn setupIndic(s: *Shaping) void {
    const k = kindOf(s.opts.script);
    for (s.buf.info[0..s.buf.len]) |*g| {
        const c = classify(g.cp, k);
        g.cat = @intFromEnum(c.cat);
        g.spos = @intFromEnum(c.pos);
    }
    numberSyllables(s, indicMatch);
    insertDottedCircles(s, .broken, indicRephLen);
}

// ------------------------------------------------------------ asking the font

fn featureWouldApply(s: *Shaping, t: u32, glyphs: []const u16) bool {
    const ls = s.plan.gsub_langsys;
    const fi = s.gsub.findFeature(ls, t) orelse return false;
    const ft = s.gsub.feature(fi);
    for (0..ot.clampCount(ft, 2, 4, 2)) |i| {
        if (ot.wouldApply(s.gsub, ot.rd16(ft, 4 + i * 2), glyphs)) return true;
    }
    return false;
}

/// Below-base, post-base or base: what the font does with virama + this
/// consonant (or this consonant + virama, the old model's order).
fn consonantPosition(s: *Shaping, gid: u16, virama: u16) Pos {
    if (virama == 0) return .base_c;
    const pairs = [_][2]u16{ .{ virama, gid }, .{ gid, virama } };
    for (pairs) |p| {
        if (featureWouldApply(s, tag("blwf"), &p) or featureWouldApply(s, tag("vatu"), &p)) return .below_c;
    }
    for (pairs) |p| if (featureWouldApply(s, tag("pstf"), &p)) return .post_c;
    for (pairs) |p| if (featureWouldApply(s, tag("pref"), &p)) return .post_c;
    return .base_c;
}

// ------------------------------------------------------------ initial reordering

fn initialReorder(s: *Shaping) void {
    const b = &s.buf;
    const k = kindOf(s.opts.script);
    const cfg = configOf(k);
    const virama = s.glyphOf(cfg.virama);
    // Consonant positions, asked once per glyph.
    var cache_g: [64]u16 = undefined;
    var cache_p: [64]Pos = undefined;
    var nc: usize = 0;
    for (b.info[0..b.len]) |*g| {
        if (catOf(g.*) != .c and catOf(g.*) != .ra) continue;
        var found: ?Pos = null;
        for (cache_g[0..nc], cache_p[0..nc]) |cg, cp| if (cg == g.gid) {
            found = cp;
        };
        const p = found orelse blk: {
            const p = consonantPosition(s, g.gid, virama);
            if (nc < cache_g.len) {
                cache_g[nc] = g.gid;
                cache_p[nc] = p;
                nc += 1;
            }
            break :blk p;
        };
        g.spos = @intFromEnum(p);
    }
    var i: usize = 0;
    while (i < b.len) {
        const end = sylEnd(b, i);
        switch (sylType(b.info[i])) {
            .consonant, .vowel, .standalone => reorderSyllable(s, cfg, k, i, end),
            else => {},
        }
        i = end;
    }
}

fn oldSpec(s: *const Shaping) bool {
    const t = s.plan.script_tag[0];
    return t != 0 and (t & 0xff) != '2';
}

fn reorderSyllable(s: *Shaping, cfg: Config, k: ScriptKind, start: usize, end: usize) void {
    const b = &s.buf;
    const info = b.info;
    const old = oldSpec(s);
    const rphf = s.plan.maskOf(tag("rphf"));
    const half = s.plan.maskOf(tag("half"));
    const blwf = s.plan.maskOf(tag("blwf"));
    const abvf = s.plan.maskOf(tag("abvf"));
    const pstf = s.plan.maskOf(tag("pstf"));
    const pref = s.plan.maskOf(tag("pref"));

    // 1. Reph: a leading Ra + virama (+ ZWJ in the explicit model), or a
    // reph character, when the font has a reph for it.
    var base = end;
    var has_reph = false;
    var limit = start;
    if (rphf != 0 and start + 3 <= end and
        ((cfg.reph_mode == .implicit and !isJoiner(info[start + 2])) or
            (cfg.reph_mode == .explicit and catOf(info[start + 2]) == .zwj)))
    {
        const g2 = [_]u16{ info[start].gid, info[start + 1].gid };
        const g3 = [_]u16{ info[start].gid, info[start + 1].gid, info[start + 2].gid };
        if (featureWouldApply(s, tag("rphf"), &g2) or (cfg.reph_mode == .explicit and featureWouldApply(s, tag("rphf"), &g3))) {
            limit += 2;
            while (limit < end and isJoiner(info[limit])) limit += 1;
            base = start;
            has_reph = true;
        }
    } else if (cfg.reph_mode == .log_repha and catOf(info[start]) == .repha) {
        limit += 1;
        while (limit < end and isJoiner(info[limit])) limit += 1;
        base = start;
        has_reph = true;
    }

    // 2. The base consonant: from the end, the last consonant without a
    // below- or post-base form (post-base forms follow below-base ones);
    // ZWJ after a virama asks for a half form and ends the search.
    {
        var seen_below = false;
        var j = end;
        while (j > limit) {
            j -= 1;
            const g = info[j];
            if (isConsonant(g)) {
                const p = posOf(g);
                if (p != .below_c and (p != .post_c or seen_below)) {
                    base = j;
                    break;
                }
                if (p == .below_c) seen_below = true;
                base = j;
            } else if (start < j and catOf(g) == .zwj and catOf(info[j - 1]) == .h) {
                break;
            }
        }
        // A syllable whose only consonant is the Ra: no reph, Ra is the base.
        if (has_reph and base == start and limit - base <= 2) has_reph = false;
    }

    // 3. Positions.
    for (info[start..@min(base, end)]) |*g| {
        if (posOf(g.*) != .pre_m) g.spos = @intFromEnum(@as(Pos, @enumFromInt(@min(@intFromEnum(Pos.pre_c), g.spos))));
    }
    if (base < end) info[base].spos = @intFromEnum(Pos.base_c);
    if (has_reph) info[start].spos = @intFromEnum(Pos.ra_reph);
    // The old model: the first virama after the base moves after the last consonant.
    if (old and base < end) {
        var first_h: ?usize = null;
        var j = base + 1;
        while (j < end) : (j += 1) if (isHalant(info[j])) {
            first_h = j;
            break;
        };
        if (first_h) |h| {
            var last_c: ?usize = null;
            var q = h + 1;
            while (q < end) : (q += 1) if (isConsonant(info[q])) {
                last_c = q;
            };
            if (last_c) |lc| {
                const t = info[h];
                std.mem.copyForwards(Info, info[h..lc], info[h + 1 .. lc + 1]);
                info[lc] = t;
            }
        }
    }
    // Joiners, nuktas, viramas and register shifters go with what precedes.
    {
        var last: Pos = .start;
        for (start..end) |j| {
            const c = catOf(info[j]);
            if (c == .zwj or c == .zwnj or c == .n or c == .rs or c == .h or c == .cm) {
                info[j].spos = @intFromEnum(last);
                if (c == .h and last == .pre_m) {
                    // A virama does not follow a left matra out of place.
                    var q = j;
                    while (q > start) : (q -= 1) {
                        if (posOf(info[q - 1]) != .pre_m) {
                            info[j].spos = info[q - 1].spos;
                            break;
                        }
                    }
                }
            } else if (posOf(info[j]) != .smvd) {
                last = posOf(info[j]);
            }
        }
    }
    // A post-base consonant owns what lies between it and the last
    // consonant or matra before it.
    if (base < end) {
        var last = base;
        for (base + 1..end) |j| {
            if (isConsonant(info[j])) {
                for (last + 1..j) |q| {
                    if (@intFromEnum(posOf(info[q])) < @intFromEnum(Pos.smvd)) info[q].spos = info[j].spos;
                }
                last = j;
            } else if (catOf(info[j]) == .m) last = j;
        }
    }

    // 4. Sort the syllable by position (stable), keeping each glyph's
    // original index to know which clusters to merge.
    var orig: [max_syllable + 1]u8 = undefined;
    const n = end - start;
    if (n <= max_syllable) {
        for (0..n) |j| orig[j] = @intCast(j);
        // Insertion sort carrying the original indices.
        var j: usize = 1;
        while (j < n) : (j += 1) {
            const x = info[start + j];
            const xo = orig[j];
            var q = j;
            while (q > 0 and info[start + q - 1].spos > x.spos) : (q -= 1) {
                info[start + q] = info[start + q - 1];
                orig[q] = orig[q - 1];
            }
            info[start + q] = x;
            orig[q] = xo;
        }
        // Base again, and a run of left matras flipped back to logical order.
        base = end;
        var first_l: usize = end;
        var last_l: usize = end;
        for (start..end) |q| {
            if (posOf(info[q]) == .base_c) {
                base = q;
                break;
            }
            if (posOf(info[q]) == .pre_m) {
                if (first_l == end) first_l = q;
                last_l = q;
            }
        }
        if (first_l < last_l) {
            std.mem.reverse(Info, info[first_l .. last_l + 1]);
            std.mem.reverse(u8, orig[first_l - start .. last_l + 1 - start]);
            var from = first_l;
            for (first_l..last_l + 1) |q| {
                if (catOf(info[q]) == .m) {
                    std.mem.reverse(Info, info[from .. q + 1]);
                    std.mem.reverse(u8, orig[from - start .. q + 1 - start]);
                    from = q + 1;
                }
            }
        }
        // After the base, glyphs that moved share a cluster with what
        // they moved across.
        if (old) {
            if (base < end) b.mergeClusters(base, end);
        } else if (base < end) {
            var done: [max_syllable + 1]bool = .{false} ** (max_syllable + 1);
            for (base - start..n) |q| {
                if (done[q]) continue;
                var lo = q;
                var hi = q;
                var p = orig[q];
                done[q] = true;
                while (p != q) {
                    lo = @min(lo, p);
                    hi = @max(hi, p);
                    done[p] = true;
                    p = orig[p];
                }
                if (hi > lo) b.mergeClusters(@max(base, start + lo), start + hi + 1);
            }
        }
    }

    // 5. Masks for the basic features.
    {
        var j = start;
        while (j < end and posOf(info[j]) == .ra_reph) : (j += 1) info[j].mask |= rphf;
        var pre = half;
        if (!old and !cfg.blwf_post_only) pre |= blwf;
        for (info[start..@min(base, end)]) |*g| g.mask |= pre;
        if (base < end) for (info[base + 1 .. end]) |*g| {
            g.mask |= blwf | abvf | pstf;
        };
    }
    if (old and k == .deva) {
        // Old model: Ra + virama before the base still takes blwf (vattu).
        var j = start;
        while (j + 1 < base) : (j += 1) {
            if (catOf(info[j]) == .ra and catOf(info[j + 1]) == .h and (j + 2 == base or catOf(info[j + 2]) != .zwj)) {
                info[j].mask |= blwf;
                info[j + 1].mask |= blwf;
            }
        }
    }
    // A pre-base reordering consonant: the first virama + consonant
    // after the base that the font's pref forms.
    if (pref != 0 and base + 2 < end) {
        var j = base + 1;
        while (j + 1 < end) : (j += 1) {
            const g2 = [_]u16{ info[j].gid, info[j + 1].gid };
            if (featureWouldApply(s, tag("pref"), &g2)) {
                info[j].mask |= pref;
                info[j + 1].mask |= pref;
                break;
            }
        }
    }
    // ZWNJ takes away the half form of what precedes it.
    for (start + 1..end) |j| {
        if (catOf(info[j]) != .zwnj) continue;
        var q = j;
        while (q > start) {
            q -= 1;
            info[q].mask &= ~half;
            if (isConsonant(info[q])) break;
        }
    }
}

// ------------------------------------------------------------ final reordering

fn ligated(g: Info) bool {
    return g.props & ot.LIGATED != 0;
}
fn substituted(g: Info) bool {
    return g.props & ot.SUBSTITUTED != 0;
}
fn multiplied(g: Info) bool {
    return g.props & ot.MULTIPLIED != 0;
}
fn markGc(g: Info) bool {
    const gc = g.uflags & ot.GC_MASK;
    return gc == ot.GC_MN or gc == ot.GC_MC or gc == ot.GC_ME;
}

/// A virama glyph left standing (not consumed into a conjunct or form).
fn standaloneHalant(g: Info) bool {
    return isHalant(g) and !ligated(g);
}

fn finalReorder(s: *Shaping) void {
    const b = &s.buf;
    const cfg = configOf(kindOf(s.opts.script));
    const virama = s.glyphOf(cfg.virama);
    // A virama glyph the font substituted (e.g. by ccmp) is still one.
    if (virama != 0) {
        for (b.info[0..b.len]) |*g| {
            if (g.gid == virama and catOf(g.*) != .h and !substituted(g.*)) g.cat = @intFromEnum(Cat.h);
        }
    }
    var i: usize = 0;
    while (i < b.len) {
        const end = sylEnd(b, i);
        switch (sylType(b.info[i])) {
            .consonant, .vowel, .standalone => finalSyllable(s, cfg, i, end),
            else => {},
        }
        i = end;
    }
}

fn moveGlyph(info: []Info, from: usize, to: usize) void {
    const t = info[from];
    if (from < to) {
        std.mem.copyForwards(Info, info[from..to], info[from + 1 .. to + 1]);
    } else if (from > to) {
        std.mem.copyBackwards(Info, info[to + 1 .. from + 1], info[to..from]);
    }
    info[to] = t;
}

fn finalSyllable(s: *Shaping, cfg: Config, start: usize, end: usize) void {
    const b = &s.buf;
    const info = b.info;
    const k = kindOf(s.opts.script);
    const pref_mask = s.plan.maskOf(tag("pref"));
    const init_mask = s.plan.maskOf(tag("init"));

    // 1. The base: the first glyph at or after the base position; a pref
    // candidate that formed nothing hands the role on.
    var base = start;
    var try_pref = pref_mask != 0;
    while (base < end) : (base += 1) {
        if (@intFromEnum(posOf(info[base])) >= @intFromEnum(Pos.base_c)) {
            if (try_pref and base + 1 < end) {
                for (base + 1..end) |q| {
                    if (info[q].mask & pref_mask != 0) {
                        if (!(substituted(info[q]) and ligated(info[q]) and !multiplied(info[q]))) {
                            // The pref candidate formed nothing: the base is here.
                            base = q;
                            while (base < end and isHalant(info[base])) base += 1;
                            if (base < end) info[base].spos = @intFromEnum(Pos.base_c);
                            try_pref = false;
                        }
                        break;
                    }
                }
            }
            if (k == .mlym) {
                // Malayalam: skip over unformed below-base consonants.
                var q = base + 1;
                while (q < end) {
                    while (q < end and isJoiner(info[q])) q += 1;
                    if (q == end or !isHalant(info[q])) break;
                    q += 1;
                    while (q < end and isJoiner(info[q])) q += 1;
                    if (q < end and isConsonant(info[q]) and posOf(info[q]) == .below_c) {
                        base = q;
                        info[base].spos = @intFromEnum(Pos.base_c);
                    }
                    q += 1;
                }
            }
            if (start < base and @intFromEnum(posOf(info[base])) > @intFromEnum(Pos.base_c)) base -= 1;
            break;
        }
    }
    if (base == end and start < base and isCat(info[base - 1], .zwj)) base -= 1;
    if (base < end) {
        while (start < base and (isCat(info[base], .n) or isHalant(info[base]))) base -= 1;
    }

    // 2. Pre-base matras (sorted to the front by initial reordering) move
    // up toward the base: after the last virama left standing before the
    // base (and a joiner after it), or — Malayalam and Tamil — right
    // before the base. Without such a virama they stay where they are.
    // (A reph sorts ahead of them, so they need not be at the start.)
    var first_m = start;
    while (first_m < base and first_m < end and posOf(info[first_m]) != .pre_m) first_m += 1;
    if (first_m < base and first_m < end and start + 1 < end) {
        // (When the base was consumed into a ligature, base == end.)
        var target: usize = if (base == end) base - 2 else base - 1;
        if (k != .mlym and k != .taml) {
            while (true) {
                while (target > first_m and !(isCat(info[target], .m) or isHalant(info[target]))) target -= 1;
                if (isHalant(info[target]) and posOf(info[target]) != .pre_m) {
                    // A virama + ZWJ asked for a half form: not a stop.
                    if (target + 1 < end and isCat(info[target + 1], .zwj) and target > first_m) {
                        target -= 1;
                        continue;
                    }
                    if (target + 1 < end and isCat(info[target + 1], .zwnj)) target += 1;
                } else target = first_m;
                break;
            }
        }
        if (target > first_m and posOf(info[target]) != .pre_m) {
            // Move each pre-base matra, last first, to the target; the
            // matras and what follows them up to the base share a cluster.
            var q = target;
            while (q > first_m) {
                q -= 1;
                if (posOf(info[q]) != .pre_m) continue;
                moveGlyph(info, q, target);
                target -= 1;
            }
            b.mergeClusters(target + 1, @min(end, base + 1));
        } else {
            b.mergeClusters(first_m, @min(end, base + 1));
        }
    }

    // 3. Reph, if it formed: after the first virama left standing before
    // the base (not in scripts whose reph goes after post-base forms);
    // otherwise after the base and whatever follows it up to the
    // script's reph position (after the main consonant, before or after
    // the sub-joined forms, before or after the post-base forms), so
    // before any later matra, syllable modifier or vedic sign.
    if (start + 1 < end and posOf(info[start]) == .ra_reph and
        ((catOf(info[start]) == .repha) != (ligated(info[start]) and !multiplied(info[start]))))
    {
        const rp = @intFromEnum(cfg.reph_pos);
        var new_reph: usize = start;
        var found = false;
        if (cfg.reph_pos != .after_post) {
            var q = start + 1;
            while (q < base and !isHalant(info[q])) q += 1;
            if (q < base) {
                if (q + 1 < base and isJoiner(info[q + 1])) q += 1;
                new_reph = q;
                found = true;
            }
        }
        if (!found) {
            new_reph = if (base < end) base else start;
            while (new_reph + 1 < end and @intFromEnum(posOf(info[new_reph + 1])) <= rp) new_reph += 1;
            // Ending after a matra + virama: before the virama, with the matra.
            if (new_reph > start and isHalant(info[new_reph])) {
                var q = base + 1;
                while (q < new_reph) : (q += 1) if (isCat(info[q], .m)) {
                    new_reph -= 1;
                    break;
                };
            }
        }
        if (new_reph > start) {
            b.mergeClusters(start, new_reph + 1);
            moveGlyph(info, start, new_reph);
            if (start < base and base <= new_reph) base -= 1;
        }
    }

    // 4. Pre-base reordering consonant: a pref glyph the font formed
    // moves before the base, after the last standing virama.
    if (try_pref and base + 1 < end) {
        for (base + 1..end) |q| {
            if (info[q].mask & pref_mask == 0) continue;
            if (substituted(info[q]) and ligated(info[q]) and !multiplied(info[q])) {
                var new_pos = base;
                if (k != .mlym and k != .taml) {
                    while (new_pos > start and !(isCat(info[new_pos - 1], .m) or isHalant(info[new_pos - 1]))) new_pos -= 1;
                    if (new_pos > start and isCat(info[new_pos - 1], .m)) {
                        const old = new_pos;
                        var r = base;
                        while (r > old and !isHalant(info[r])) r -= 1;
                        new_pos = if (r > old) r + 1 else base;
                    } else if (new_pos > start and isHalant(info[new_pos - 1])) {
                        if (new_pos < end and isJoiner(info[new_pos])) new_pos += 1;
                    } else new_pos = base;
                }
                if (new_pos < q) {
                    b.mergeClusters(new_pos, q + 1);
                    moveGlyph(info, q, new_pos);
                    if (new_pos <= base and base < q) base += 1;
                }
            }
            break;
        }
    }

    // 5. init: a word-initial pre-base matra.
    if (posOf(info[start]) == .pre_m and init_mask != 0) {
        if (start == 0 or !(markGc(info[start - 1]) or catOf(info[start - 1]) != .x or info[start - 1].uflags & ot.GC_MASK == 5)) info[start].mask |= init_mask;
    }
}

// ------------------------------------------------------------ Khmer, Myanmar, USE

const khmer = @import("khmer.zig");
const myanmar = @import("myanmar.zig");
const use = @import("use.zig");

pub const internal = struct {
    pub const Gram_ = Gram;
    pub const Ends_ = Ends;
    pub const numberSyllables_ = numberSyllables;
    pub const sylEnd_ = sylEnd;
    pub const sylType_ = sylType;
    pub const insertDottedCircles_ = insertDottedCircles;
    pub const featureWouldApply_ = featureWouldApply;
    pub const moveGlyph_ = moveGlyph;
    pub const longest_ = longest;
};
