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
    p.addGsubPause(recordStretch);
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

/// The joining state machine's columns: the joining types, with Syriac's
/// two joining groups apart (Alaph; Dalath and Rish), whose final forms
/// depend on the letter before them.
const Col = enum(u3) { u, l, r, d, alaph, dalath_rish };

fn column(cp: u32, jt: Jt) Col {
    return switch (cp) {
        0x0710 => .alaph,
        0x0715, 0x0716, 0x072A, 0x072F => .dalath_rish,
        else => switch (jt) {
            .L => .l,
            .R => .r,
            .D, .C => .d,
            else => .u,
        },
    };
}

const Step = struct { prev: Form, cur: Form, next: u3 };

/// The joining state machine of the OpenType Arabic and Syriac shaping
/// specifications: a letter's form from the letter before it, and the
/// form that letter takes once this one joins it. States: 0 after a
/// letter that does not join; 1 after R or an isolated Alaph; 2 after an
/// isolated D or L, which would join; 3 after a final D, which would
/// join; 4 after a final Alaph; 5 after a fin2/fin3 Alaph; 6 after
/// Dalath or Rish. Columns as `Col`.
const machine = [7][6]Step{
    .{ .{ .prev = .none, .cur = .none, .next = 0 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .none, .cur = .isol, .next = 1 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .none, .cur = .isol, .next = 1 }, .{ .prev = .none, .cur = .isol, .next = 6 } },
    .{ .{ .prev = .none, .cur = .none, .next = 0 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .none, .cur = .isol, .next = 1 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .none, .cur = .fin2, .next = 5 }, .{ .prev = .none, .cur = .isol, .next = 6 } },
    .{ .{ .prev = .none, .cur = .none, .next = 0 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .init, .cur = .fina, .next = 1 }, .{ .prev = .init, .cur = .fina, .next = 3 }, .{ .prev = .init, .cur = .fina, .next = 4 }, .{ .prev = .init, .cur = .fina, .next = 6 } },
    .{ .{ .prev = .none, .cur = .none, .next = 0 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .medi, .cur = .fina, .next = 1 }, .{ .prev = .medi, .cur = .fina, .next = 3 }, .{ .prev = .medi, .cur = .fina, .next = 4 }, .{ .prev = .medi, .cur = .fina, .next = 6 } },
    .{ .{ .prev = .none, .cur = .none, .next = 0 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .med2, .cur = .isol, .next = 1 }, .{ .prev = .med2, .cur = .isol, .next = 2 }, .{ .prev = .med2, .cur = .fin2, .next = 5 }, .{ .prev = .med2, .cur = .isol, .next = 6 } },
    .{ .{ .prev = .none, .cur = .none, .next = 0 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .isol, .cur = .isol, .next = 1 }, .{ .prev = .isol, .cur = .isol, .next = 2 }, .{ .prev = .isol, .cur = .fin2, .next = 5 }, .{ .prev = .isol, .cur = .isol, .next = 6 } },
    .{ .{ .prev = .none, .cur = .none, .next = 0 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .none, .cur = .isol, .next = 1 }, .{ .prev = .none, .cur = .isol, .next = 2 }, .{ .prev = .none, .cur = .fin3, .next = 5 }, .{ .prev = .none, .cur = .isol, .next = 6 } },
};

pub fn setupMasks(s: *Shaping) void {
    const b = &s.buf;
    var prev: ?usize = null; // the last letter that is not transparent
    var state: u3 = 0;
    for (0..b.len) |i| {
        const g = &b.info[i];
        const jt = joiningType(g.cp, g.uflags);
        if (jt == .T) {
            g.aux = @intFromEnum(Form.none);
            continue;
        }
        const e = machine[state][@intFromEnum(column(g.cp, jt))];
        if (e.prev != .none) if (prev) |p| {
            b.info[p].aux = @intFromEnum(e.prev);
        };
        g.aux = @intFromEnum(e.cur);
        prev = i;
        state = e.next;
    }
    // C characters (ZWJ, tatweel when typed as a joiner) take no form.
    for (b.info[0..b.len]) |*g| {
        const f: Form = @enumFromInt(g.aux);
        if (f == .none) continue;
        if (joiningType(g.cp, g.uflags) == .C) continue;
        g.mask |= s.plan.maskOf(form_tags[@intFromEnum(f) - 1]);
    }
}

// ------------------------------------------------------------ stretching

/// A glyph `stch` split a character into (Syriac's abbreviation mark,
/// U+070F, in Noto Sans Syriac: two ends, a middle, and two tiles that
/// repeat): its pieces are stretched over the word after it, the line
/// over an abbreviation. Odd pieces repeat, even ones are fixed.
const stch_fixed: u16 = 0x100;
const stch_repeating: u16 = 0x101;

fn recordStretch(s: *Shaping) void {
    for (s.buf.info[0..s.buf.len]) |*g| {
        if (g.props & ot.MULTIPLIED != 0) g.aux = if (ot.ligComp(g.*) % 2 == 1) stch_repeating else stch_fixed;
    }
}

fn isStretch(g: ot.Info) bool {
    return g.aux == stch_fixed or g.aux == stch_repeating;
}

/// Whether a glyph belongs to the word a stretch covers: letters,
/// marks, digits, symbols and default ignorables (not spaces or
/// punctuation).
fn inWord(g: ot.Info) bool {
    if (g.uflags & ot.UF_IGNORABLE != 0) return true;
    const p = shape.props(g.cp);
    if (p.gc == .Zs or p.gc == .Cf) return false;
    if (shape.isMarkGc(p.gc) or p.gc == .Nd) return true;
    // The coarse category has no Po: punctuation by its blocks.
    return switch (g.cp) {
        0x21...0x2F, 0x3A...0x40, 0x5B...0x60, 0x7B...0x7E, 0x2000...0x206F, 0x0700...0x070D, 0x060C, 0x061B, 0x061F, 0x06D4 => false,
        else => g.cp > 0x20,
    };
}

/// After positioning: each run of stretch pieces is laid over the word
/// after it (logically), its repeating pieces copied until they span the
/// word's advance, every piece with no advance of its own. As HarfBuzz
/// does it, so the run compares; past the buffer's bound, unstretched.
pub fn applyStretch(s: *Shaping) void {
    const b = &s.buf;
    var any = false;
    for (b.info[0..b.len]) |g| any = any or isStretch(g);
    if (!any) return;
    const rtl = s.opts.direction == .rtl;
    // Two passes: count the copies, then lay them out from the end.
    var extra: usize = 0;
    for ([_]bool{ false, true }) |cut| {
        const n = b.len;
        if (cut) {
            if (!b.ensure(n + extra)) return;
            const np = s.a.realloc(b.pos, n + extra) catch return;
            b.pos = np;
            // Move the glyphs to the end, then copy them back in order.
            var k = n;
            while (k > 0) {
                k -= 1;
                b.info[k + extra] = b.info[k];
                b.pos[k + extra] = b.pos[k];
            }
        }
        const base: usize = if (cut) extra else 0;
        var w: usize = 0; // write head (cut)
        var i: usize = 0;
        while (i < n) {
            const g = b.info[base + i];
            if (!isStretch(g)) {
                if (cut) {
                    b.info[w] = g;
                    b.pos[w] = b.pos[base + i];
                    w += 1;
                }
                i += 1;
                continue;
            }
            const start = i;
            var w_fixed: i32 = 0;
            var w_rep: i32 = 0;
            var n_rep: i32 = 0;
            while (i < n and isStretch(b.info[base + i])) : (i += 1) {
                const adv: i32 = s.font.advance(b.info[base + i].gid);
                if (b.info[base + i].aux == stch_fixed) w_fixed += adv else {
                    w_rep += adv;
                    n_rep += 1;
                }
            }
            const end = i;
            var w_total: i32 = 0;
            var c = end;
            while (c < n and !isStretch(b.info[base + c]) and inWord(b.info[base + c])) : (c += 1) w_total += b.pos[base + c].x_advance;
            var copies: i32 = 0;
            var remaining = w_total - w_fixed;
            if (remaining > w_rep and w_rep > 0) copies = @divTrunc(remaining, w_rep) - 1;
            var overlap: i32 = 0;
            const shortfall = remaining - w_rep * (copies + 1);
            if (shortfall > 0 and n_rep > 0) {
                copies += 1;
                const excess = (copies + 1) * w_rep - remaining;
                if (excess > 0) {
                    overlap = @divTrunc(excess, copies * n_rep);
                    remaining = 0;
                }
            }
            if (!cut) {
                extra += @intCast(copies * n_rep);
                continue;
            }
            var x = @divTrunc(remaining, 2);
            for (start..end) |q| {
                const piece = b.info[base + q];
                const adv: i32 = s.font.advance(piece.gid);
                const repeat: usize = if (piece.aux == stch_repeating) @intCast(1 + copies) else 1;
                var p = b.pos[base + q];
                p.x_advance = 0;
                for (0..repeat) |r| {
                    if (rtl) {
                        x -= adv;
                        if (r > 0) x += overlap;
                    }
                    p.x_offset = x;
                    b.info[w] = piece;
                    b.pos[w] = p;
                    w += 1;
                    if (!rtl) {
                        x += adv;
                        if (r > 0) x -= overlap;
                    }
                }
            }
        }
        if (cut) b.len = w;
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
