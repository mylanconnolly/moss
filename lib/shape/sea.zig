//! Thai and Lao. Their fonts need little beyond the default features:
//! marks stack by GPOS mark/mkmk, below vowels order before tone marks
//! by the shaping combining class (shape.zig `shapingCcc`). The one
//! reordering is SARA AM (U+0E33, Lao U+0EB3): it is NIKHAHIT + SARA AA
//! drawn as one character, but its NIKHAHIT belongs on the consonant,
//! below any tone mark typed before the SARA AM (น้ำ: na, mai tho,
//! sara am → na, nikhahit, mai tho, sara aa). So each SARA AM is split
//! and its NIKHAHIT moved back over the above-base marks before it.

const shape = @import("../shape.zig");
const ot = shape.ot;
const Shaping = shape.Shaping;

pub fn collectThai(s: *Shaping) void {
    s.zero_marks = .late;
}

pub fn setupThai(s: *Shaping) void {
    _ = s;
}

fn isSaraAm(cp: u32) bool {
    return cp == 0x0E33 or cp == 0x0EB3;
}

/// Above-base marks a NIKHAHIT moves back over (Thai, and Lao at +0x80).
fn isAboveMark(cp: u32) bool {
    const c = cp & ~@as(u32, 0x80);
    return (c >= 0x0E34 and c <= 0x0E37) or (c >= 0x0E47 and c <= 0x0E4E) or c == 0x0E31 or c == 0x0E3B;
}

/// Before normalization: split each SARA AM and seat its NIKHAHIT.
pub fn preprocessThai(s: *Shaping) void {
    const b = &s.buf;
    var count: usize = 0;
    for (b.info[0..b.len]) |g| {
        if (isSaraAm(g.cp)) count += 1;
    }
    if (count == 0 or !b.ensure(b.len + count)) return;
    b.clearOutput();
    while (b.idx < b.len) {
        const g = b.info[b.idx];
        if (!isSaraAm(g.cp)) {
            b.nextGlyph();
            continue;
        }
        var nik = g;
        nik.cp = g.cp + 0x1A; // NIKHAHIT: U+0E4D / U+0ECD
        s.setProps(&nik);
        var aa = g;
        aa.cp = g.cp - 1; // SARA AA: U+0E32 / U+0EB2
        s.setProps(&aa);
        // Back over the above-base marks already output.
        var start = b.out_len;
        while (start > 0 and isAboveMark(b.out[start - 1].cp)) start -= 1;
        // The consonant those marks sit on comes along into the cluster.
        if (start > 0) start -= 1;
        b.out[b.out_len] = nik;
        b.out_len += 1;
        const end = b.out_len;
        // Rotate NIKHAHIT to just after the base.
        if (start + 1 < end - 1) {
            const t = b.out[end - 1];
            var k = end - 1;
            while (k > start + 1) : (k -= 1) b.out[k] = b.out[k - 1];
            b.out[start + 1] = t;
        }
        b.out[b.out_len] = aa;
        b.out_len += 1;
        // The consonant, its marks and both halves are one cluster.
        b.mergeOutClusters(start, b.out_len);
        b.skipGlyph();
    }
    b.sync();
}
