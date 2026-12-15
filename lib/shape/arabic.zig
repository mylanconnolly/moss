//! The Arabic shaper: cursive joining for the scripts whose letters join
//! (Arabic and the languages written in it: Persian, Urdu, Pashto,
//! Sindhi, Kurdish, Uyghur ...; also Syriac and N'Ko, which join by the
//! same Unicode joining types).
//!
//! Each letter's joining type (ArabicShaping.txt via shape/ucd.zig: R
//! joins to the letter before it, D to both sides, L to the one after,
//! C causes joining, U never joins, T is transparent) drives a left-to-
//! right pass in logical order that gives each letter its form: isolated,
//! final, medial or initial. The forms are features (`isol fina medi
//! init`, Syriac's `fin2 fin3 med2`) whose masks are set per glyph, each
//! applied in its own GSUB stage, then the ligature features (`rlig`
//! with lam-alef, `calt`, `liga`), then the positioning features (`curs`
//! for cursive attachment, `kern`, `mark`, `mkmk`). ZWJ (type C) joins
//! the letters around it, ZWNJ (type U) separates them; marks (type T)
//! are skipped by the state machine.
//!
//! Before shaping, normalization reorders marks by the shaping combining
//! class (shadda before the vowels, see shape.zig `shapingCcc`) and then
//! by the Arabic Mark Transient Reordering Algorithm (UTR #53): modifier
//! combining marks (hamza above/below, small high/low marks) move to the
//! start of their run of marks, next to the letter they modify, so a
//! font's hamza-on-letter ligatures and mark anchors see them first.

const shape = @import("../shape.zig");
const ot = shape.ot;
const Shaping = shape.Shaping;

const Form = enum(u8) { none = 0, isol, fina, fin2, fin3, medi, med2, init };

const form_tags = [_]u32{ shape.tag("isol"), shape.tag("fina"), shape.tag("fin2"), shape.tag("fin3"), shape.tag("medi"), shape.tag("med2"), shape.tag("init") };

pub fn collectFeatures(s: *Shaping) void {
    const p = &s.plan;
    p.add(shape.tag("stch"), shape.F_GLOBAL);
    p.addGsubPause(null);
    p.add(shape.tag("ccmp"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    p.add(shape.tag("locl"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    p.addGsubPause(null);
    for (form_tags) |t| {
        p.add(t, shape.F_MANUAL_ZWJ);
        p.addGsubPause(null);
    }
    p.add(shape.tag("rlig"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    p.addGsubPause(null);
    p.add(shape.tag("calt"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    p.addGsubPause(null);
    p.add(shape.tag("rclt"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    p.add(shape.tag("liga"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    p.add(shape.tag("clig"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    p.add(shape.tag("mset"), shape.F_GLOBAL | shape.F_MANUAL_ZWJ);
    s.zero_marks = .late;
}

const Jt = shape.ucd.Jt;

fn joiningType(cp: u32, uflags: u8) Jt {
    const p = shape.props(cp);
    if (p.jt == .U and uflags & ot.UF_IGNORABLE != 0 and cp != 0x200C) return .T;
    return p.jt;
}

pub fn setupMasks(s: *Shaping) void {
    const b = &s.buf;
    var prev: ?usize = null; // the last letter that can join, with its type
    var prev_jt: Jt = .U;
    for (0..b.len) |i| {
        const g = &b.info[i];
        const jt = joiningType(g.cp, g.uflags);
        if (jt == .T) {
            g.aux = @intFromEnum(Form.none);
            continue;
        }
        const joins_before = jt == .R or jt == .D or jt == .C;
        if (prev != null and joins_before and (prev_jt == .D or prev_jt == .L or prev_jt == .C)) {
            const pf: Form = @enumFromInt(b.info[prev.?].aux);
            b.info[prev.?].aux = @intFromEnum(switch (pf) {
                .isol => Form.init,
                .fina => Form.medi,
                else => pf,
            });
            g.aux = @intFromEnum(Form.fina);
        } else {
            g.aux = @intFromEnum(Form.isol);
        }
        prev = i;
        prev_jt = jt;
    }
    // C characters (ZWJ, tatweel when typed as a joiner) take no form.
    for (b.info[0..b.len]) |*g| {
        const f: Form = @enumFromInt(g.aux);
        if (f == .none) continue;
        if (joiningType(g.cp, g.uflags) == .C) continue;
        g.mask |= s.plan.maskOf(form_tags[@intFromEnum(f) - 1]);
    }
}

/// Modifier combining marks (UTR #53): they modify the letter and must
/// be next to it, whatever their combining class.
fn isModifierMark(cp: u32) bool {
    return switch (cp) {
        0x0654, 0x0655, 0x0658, 0x06DC, 0x06E3, 0x06E7, 0x06E8, 0x08CA, 0x08CB, 0x08CD, 0x08CE, 0x08CF, 0x08D3, 0x08F3 => true,
        else => false,
    };
}

/// Within the mark run [start, end), move the modifier marks of class
/// 220 (below) and then 230 (above) to the front.
pub fn reorderMarks(s: *Shaping, start_in: usize, end: usize) void {
    const info = s.buf.info;
    var start = start_in;
    for ([_]u8{ 220, 230 }) |cc| {
        var i = start;
        while (i < end and info[i].ccc != cc) i += 1;
        if (i == end) continue;
        var j = i;
        while (j < end and info[j].ccc == cc and isModifierMark(info[j].cp)) j += 1;
        if (j == i) continue;
        // Rotate [start, j) so that [i, j) comes first.
        var tmp: [32]ot.Info = undefined;
        const n = j - i;
        @memcpy(tmp[0..n], info[i..j]);
        var k = i;
        while (k > start) : (k -= 1) info[k - 1 + n] = info[k - 1];
        @memcpy(info[start .. start + n], tmp[0..n]);
        // Their class no longer orders them (they lead the run).
        for (info[start .. start + n]) |*m| m.ccc = if (cc == 220) 25 else 26;
        start += n;
    }
}
