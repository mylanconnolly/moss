//! The Unicode Bidirectional Algorithm (UAX #9, at the version of
//! lib/bidi_tables.zig), as a library: text in, embedding levels out,
//! then per line the visual runs, and the maps a caret and a selection
//! need. No rendering and no shaping: a caller draws each run in its
//! direction, mirroring characters at odd levels (`displayCodepoint`).
//!
//! Text is UTF-8 and every position is a byte offset, because both
//! callers hold UTF-8 and byte offsets: the line editor (lib/ui/text.zig)
//! keeps its buffer and caret as bytes on code-point boundaries, and the
//! web engine's text runs are byte slices of DOM text. Levels come back
//! one per byte (every byte of a code point carries its level), so a
//! caller indexes them with the offsets it already has and a run is a
//! byte range it can slice, measure and shape. The rules themselves run
//! over code points; `resolveClasses` and `resolveCodepoints` expose
//! that level for the conformance suites and for callers with classes.
//!
//! Memory: the caller owns every output (levels, runs). Resolving a
//! paragraph that needs the algorithm takes scratch from an allocator
//! parameter (about 28 bytes per code point, freed before returning);
//! the line functions take caller buffers and never allocate. A
//! paragraph with no right-to-left character and no explicit formatting
//! character, in an LTR or auto paragraph, is the fast path: one scan
//! of its bytes, levels set to 0, no allocation, and its lines are one
//! run each without a second look.
//!
//! The steps: P2–P3 (with the base direction overridable: `dir=ltr|rtl|
//! auto`), X1–X10 (embeddings, overrides and isolates to depth 125 with
//! overflow counting), W1–W7, N0 (bracket pairs, by canonical
//! equivalence), N1–N2, I1–I2 on `resolve`; L1 (trailing whitespace and
//! separators, which is per line) and L2 (reordering into visual runs)
//! on `Paragraph.line`; L4 as `displayCodepoint`. P1 (splitting at
//! paragraph separators) is `paragraphEnd`, the caller's loop. L3
//! (combining marks after reversal) is the renderer's: a base and its
//! marks are one cluster, drawn together whatever the run's direction.
//! Characters X9 removes (BN and the embedding controls) are given the
//! level of the character before them, so they never split a run.
const std = @import("std");
const tables = @import("bidi_tables.zig");

pub const unicode_version = tables.unicode_version;

/// Bidi_Class.
pub const Class = enum(u5) { L, R, AL, EN, ES, ET, AN, CS, NSM, BN, B, S, WS, ON, LRE, LRO, RLE, RLO, PDF, LRI, RLI, FSI, PDI };

comptime {
    for (tables.class_names, 0..) |name, i| {
        if (!std.mem.eql(u8, name, @tagName(@as(Class, @enumFromInt(i))))) @compileError("bidi_tables.zig's class order differs from Class");
    }
}

/// An embedding level: even is left-to-right, odd right-to-left.
pub const Level = u8;
/// The deepest explicit embedding (BD2).
pub const max_depth: Level = 125;

/// A paragraph's base direction: `ltr` and `rtl` set it (HTML's
/// dir=ltr|rtl, CSS `direction`), `auto` takes it from the first strong
/// character outside isolates and is LTR without one (P2–P3).
pub const Direction = enum { ltr, rtl, auto };

pub const Error = error{OutOfMemory};

// ---------------------------------------------------------------- data

fn lookupClass(cp: u21) Class {
    const runs = &tables.class_runs;
    var lo: usize = 0;
    var hi: usize = runs.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (runs[mid] >> 5 <= cp) lo = mid else hi = mid;
    }
    return @enumFromInt(runs[lo] & 31);
}

const ascii_classes: [128]Class = blk: {
    @setEvalBranchQuota(200_000);
    var t: [128]Class = undefined;
    for (&t, 0..) |*c, i| c.* = lookupClass(i);
    break :blk t;
};

/// The Bidi_Class of a code point.
pub fn classOf(cp: u21) Class {
    if (cp < 0x80) return ascii_classes[cp];
    return lookupClass(cp);
}

/// The BMP's 256-code-point blocks holding any of `needsAlgorithm`'s
/// set: most text (Latin, CJK, Cyrillic, Indic) is outside them and
/// skips the search.
const bmp_rtl_blocks: [256]bool = blk: {
    var t = [_]bool{false} ** 256;
    const b = &tables.rtl_bounds;
    var k: usize = 0;
    while (k < b.len) : (k += 2) {
        const lo = b[k];
        const hi = if (k + 1 < b.len) b[k + 1] - 1 else 0x10FFFF;
        if (lo >= 0x10000) break;
        var blk_i = lo >> 8;
        while (blk_i <= @min(hi, 0xFFFF) >> 8) : (blk_i += 1) t[blk_i] = true;
    }
    break :blk t;
};

/// Whether a code point makes the algorithm necessary: R, AL, AN or an
/// explicit formatting character (the fast path's test).
pub fn needsAlgorithm(cp: u21) bool {
    const b = &tables.rtl_bounds;
    if (cp < b[0]) return false;
    if (cp < 0x10000 and !bmp_rtl_blocks[cp >> 8]) return false;
    if (cp >= b[b.len - 1]) return b.len % 2 == 1;
    var lo: usize = 0;
    var hi: usize = b.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (b[mid] <= cp) lo = mid + 1 else hi = mid;
    }
    return lo % 2 == 1;
}

/// Bidi_Mirroring_Glyph: the character to draw for `cp` at an odd level,
/// or null when it has none (L4).
pub fn mirrorOf(cp: u21) ?u21 {
    const m = &tables.mirrors;
    var lo: usize = 0;
    var hi: usize = m.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (m[mid].cp == cp) return m[mid].glyph;
        if (m[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

/// L4: what to draw for `cp` resolved at `level`.
pub fn displayCodepoint(cp: u21, level: Level) u21 {
    if (level & 1 == 0) return cp;
    return mirrorOf(cp) orelse cp;
}

pub const Bracket = struct { pair: u21, open: bool };

/// Bidi_Paired_Bracket and Bidi_Paired_Bracket_Type.
pub fn bracketOf(cp: u21) ?Bracket {
    const t = &tables.brackets;
    var lo: usize = 0;
    var hi: usize = t.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (t[mid].cp == cp) return .{ .pair = t[mid].pair, .open = t[mid].open };
        if (t[mid].cp < cp) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn bracketCanon(cp: u21) u21 {
    for (tables.bracket_canon) |e| if (e[0] == cp) return e[1];
    return cp;
}

/// Bytes of rodata the tables take.
pub const table_bytes = @sizeOf(@TypeOf(tables.class_runs)) + @sizeOf(@TypeOf(tables.rtl_bounds)) +
    @sizeOf(@TypeOf(tables.brackets)) + @sizeOf(@TypeOf(tables.bracket_canon)) + @sizeOf(@TypeOf(tables.mirrors)) + @sizeOf(@TypeOf(ascii_classes)) + @sizeOf(@TypeOf(bmp_rtl_blocks));

// ---------------------------------------------------------------- UTF-8

const Decoded = struct { cp: u21, len: u3 };

/// The code point at `i`; a malformed sequence is one U+FFFD per byte.
fn decodeAt(text: []const u8, i: usize) Decoded {
    const b = text[i];
    if (b < 0x80) return .{ .cp = b, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + n > text.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(text[i..][0..n]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// Whether `text` needs the algorithm at all: false when it holds no R,
/// AL, AN or explicit formatting character, in which case an LTR or
/// auto paragraph is level 0 throughout. One pass over the bytes: a
/// byte below 0xD6 (ASCII, a continuation, or the lead of a code point
/// below U+0580) is passed over, and a three-byte lead is judged by the
/// block its first two bytes name before anything is decoded. Only
/// leads are looked at, one byte at a time, so a malformed sequence can
/// cost a needless resolve but never hide a real RTL character.
pub fn needsResolution(text: []const u8) bool {
    for (text, 0..) |b, i| {
        if (b < 0xD6) continue;
        if (b >= 0xE0 and b < 0xF0 and i + 1 < text.len and
            !bmp_rtl_blocks[(@as(usize, b & 0x0F) << 4) | ((text[i + 1] >> 2) & 0x0F)]) continue;
        if (needsAlgorithm(decodeAt(text, i).cp)) return true;
    }
    return false;
}

/// P1: the end of the paragraph that starts at `start` — just past its
/// paragraph separator (CR LF counts as one), or the end of the text.
pub fn paragraphEnd(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len) {
        const d = decodeAt(text, i);
        i += d.len;
        if (classOf(d.cp) == .B) {
            if (d.cp == '\r' and i < text.len and text[i] == '\n') i += 1;
            return i;
        }
    }
    return text.len;
}

/// P2–P3 over UTF-8: the direction of the first strong character outside
/// isolates, or null when there is none (an `auto` paragraph is then
/// LTR; a text field may prefer to keep its previous direction).
pub fn firstStrong(text: []const u8) ?Direction {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const d = decodeAt(text, i);
        i += d.len;
        switch (classOf(d.cp)) {
            .L => if (depth == 0) return .ltr,
            .R, .AL => if (depth == 0) return .rtl,
            .LRI, .RLI, .FSI => depth += 1,
            .PDI => depth -|= 1,
            .B => return null,
            else => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------- the rules

const none: u32 = std.math.maxInt(u32);

fn isIsolateInitiator(c: Class) bool {
    return c == .LRI or c == .RLI or c == .FSI;
}

/// Removed by X9: kept in the text, ignored by the rules after X8.
fn isRemoved(c: Class) bool {
    return switch (c) {
        .LRE, .RLE, .LRO, .RLO, .PDF, .BN => true,
        else => false,
    };
}

/// A neutral or isolate formatting character (N1's NI).
fn isNI(c: Class) bool {
    return switch (c) {
        .B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI => true,
        else => false,
    };
}

/// L1's whitespace: what is reset to the paragraph level before a
/// separator and at the end of a line (X9's removed characters among it).
fn isL1Space(c: Class) bool {
    return switch (c) {
        .WS, .LRI, .RLI, .FSI, .PDI, .BN, .LRE, .RLE, .LRO, .RLO, .PDF => true,
        else => false,
    };
}

/// The strong direction a class counts as in N0–N2 (EN and AN as R).
fn strongDir(c: Class) ?Class {
    return switch (c) {
        .L => .L,
        .R, .AL, .EN, .AN => .R,
        else => null,
    };
}

const Pair = struct { open: u32, close: u32 };

const Resolver = struct {
    initial: []const Class,
    cps: ?[]const u21,
    types: []Class,
    levels: []Level,
    /// An isolate initiator's matching PDI (BD9), or `none`.
    match: []u32,
    matched: []bool,
    /// The positions X9 keeps, and where each level run starts in them
    /// (plus a sentinel).
    idx: []u32,
    runs: []u32,
    nruns: usize = 0,
    seq: []u32,
    pairs: []Pair,
    base: Level = 0,

    /// P2–P3 over `[start, end)`, isolates skipped.
    fn firstStrongIn(r: *const Resolver, start: usize, end: usize) ?Level {
        var i = start;
        while (i < end) : (i += 1) {
            switch (r.initial[i]) {
                .L => return 0,
                .R, .AL => return 1,
                .LRI, .RLI, .FSI => {
                    if (r.match[i] == none) return null;
                    i = r.match[i];
                },
                .B => return null,
                else => {},
            }
        }
        return null;
    }

    /// BD9: matching PDIs, with `match` as the open initiators' stack
    /// links while scanning.
    fn matchIsolates(r: *Resolver) void {
        var top: u32 = none;
        for (r.initial, 0..) |c, i| {
            r.match[i] = none;
            r.matched[i] = false;
            switch (c) {
                .LRI, .RLI, .FSI => {
                    r.match[i] = top;
                    top = @intCast(i);
                },
                .PDI => if (top != none) {
                    const o = top;
                    top = r.match[o];
                    r.match[o] = @intCast(i);
                    r.matched[i] = true;
                },
                .B => while (top != none) {
                    const next = r.match[top];
                    r.match[top] = none;
                    top = next;
                },
                else => {},
            }
        }
        while (top != none) {
            const next = r.match[top];
            r.match[top] = none;
            top = next;
        }
    }

    /// X1–X8.
    fn explicit(r: *Resolver) void {
        const Override = enum { none, l, r };
        const Entry = struct { level: Level, override: Override, isolate: bool };
        var stack: [max_depth + 2]Entry = undefined;
        var sp: usize = 1;
        stack[0] = .{ .level = r.base, .override = .none, .isolate = false };
        var overflow_isolates: usize = 0;
        var overflow_embeddings: usize = 0;
        var valid_isolates: usize = 0;
        const n = r.initial.len;
        for (0..n) |i| {
            const c = r.initial[i];
            const top = stack[sp - 1];
            switch (c) {
                .RLE, .LRE, .RLO, .LRO, .RLI, .LRI, .FSI => {
                    const isolate = isIsolateInitiator(c);
                    var rtl = c == .RLE or c == .RLO or c == .RLI;
                    if (c == .FSI) rtl = r.firstStrongIn(i + 1, if (r.match[i] == none) n else r.match[i]) == 1;
                    r.levels[i] = top.level;
                    if (isolate) switch (top.override) {
                        .none => {},
                        .l => r.types[i] = .L,
                        .r => r.types[i] = .R,
                    };
                    const level: Level = if (rtl) (top.level + 1) | 1 else (top.level + 2) & ~@as(Level, 1);
                    if (level <= max_depth and overflow_isolates == 0 and overflow_embeddings == 0) {
                        if (isolate) valid_isolates += 1;
                        stack[sp] = .{ .level = level, .override = switch (c) {
                            .LRO => .l,
                            .RLO => .r,
                            else => .none,
                        }, .isolate = isolate };
                        sp += 1;
                    } else if (isolate) {
                        overflow_isolates += 1;
                    } else if (overflow_isolates == 0) {
                        overflow_embeddings += 1;
                    }
                },
                .PDI => {
                    if (overflow_isolates > 0) {
                        overflow_isolates -= 1;
                    } else if (valid_isolates > 0) {
                        overflow_embeddings = 0;
                        while (!stack[sp - 1].isolate) sp -= 1;
                        sp -= 1;
                        valid_isolates -= 1;
                    }
                    const t = stack[sp - 1];
                    r.levels[i] = t.level;
                    switch (t.override) {
                        .none => {},
                        .l => r.types[i] = .L,
                        .r => r.types[i] = .R,
                    }
                },
                .PDF => {
                    if (overflow_isolates > 0) {} else if (overflow_embeddings > 0) {
                        overflow_embeddings -= 1;
                    } else if (!top.isolate and sp >= 2) {
                        sp -= 1;
                    }
                    r.levels[i] = stack[sp - 1].level;
                },
                .B => {
                    // X8: a separator ends every embedding (only the last
                    // character of a paragraph, when the caller split it).
                    r.levels[i] = r.base;
                    sp = 1;
                    overflow_isolates = 0;
                    overflow_embeddings = 0;
                    valid_isolates = 0;
                },
                .BN => r.levels[i] = top.level,
                else => {
                    r.levels[i] = top.level;
                    switch (top.override) {
                        .none => {},
                        .l => r.types[i] = .L,
                        .r => r.types[i] = .R,
                    }
                },
            }
        }
    }

    /// X9–X10 and BD13: the level runs of what X9 keeps, chained into
    /// isolating run sequences, each resolved as it is assembled.
    fn sequences(r: *Resolver) void {
        var m: usize = 0;
        for (r.initial, 0..) |c, i| if (!isRemoved(c)) {
            r.idx[m] = @intCast(i);
            m += 1;
        };
        const idx = r.idx[0..m];
        r.nruns = 0;
        for (idx, 0..) |i, k| {
            if (k == 0 or r.levels[i] != r.levels[idx[k - 1]]) {
                r.runs[r.nruns] = @intCast(k);
                r.nruns += 1;
            }
        }
        r.runs[r.nruns] = @intCast(m);
        for (0..r.nruns) |run| {
            const first = idx[r.runs[run]];
            if (r.initial[first] == .PDI and r.matched[first]) continue;
            var len: usize = 0;
            var cur = run;
            var last_pos: usize = undefined;
            while (true) {
                const a = r.runs[cur];
                const b = r.runs[cur + 1];
                @memcpy(r.seq[len..][0 .. b - a], idx[a..b]);
                len += b - a;
                last_pos = b - 1;
                const last = idx[last_pos];
                if (!isIsolateInitiator(r.initial[last]) or r.match[last] == none) break;
                cur = r.runOf(r.match[last]) orelse break;
            }
            const seq = r.seq[0..len];
            const level = r.levels[seq[0]];
            const start_pos = r.runs[run];
            const before: Level = if (start_pos == 0) r.base else r.levels[idx[start_pos - 1]];
            const last = seq[len - 1];
            const after: Level = if (isIsolateInitiator(r.initial[last]) or last_pos + 1 >= m) r.base else r.levels[idx[last_pos + 1]];
            const sos: Class = if (@max(level, before) & 1 == 1) .R else .L;
            const eos: Class = if (@max(level, after) & 1 == 1) .R else .L;
            r.resolveSequence(seq, level, sos, eos);
        }
        // I1, I2, once every sequence has its types: X10 compares the
        // explicit levels of neighbouring sequences, so none may move
        // before all are resolved. Removed characters take the level
        // before them (never splitting a run); L1 resets them where they
        // trail.
        for (r.initial, r.types, r.levels, 0..) |c, t, *lv, i| {
            if (isRemoved(c)) {
                lv.* = if (i == 0) r.base else r.levels[i - 1];
            } else if (lv.* & 1 == 0) {
                switch (t) {
                    .R => lv.* += 1,
                    .AN, .EN => lv.* += 2,
                    else => {},
                }
            } else switch (t) {
                .L, .EN, .AN => lv.* += 1,
                else => {},
            }
        }
    }

    /// The level run that starts at text position `pos`.
    fn runOf(r: *const Resolver, pos: u32) ?usize {
        var lo: usize = 0;
        var hi: usize = r.nruns;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const p = r.idx[r.runs[mid]];
            if (p == pos) return mid;
            if (p < pos) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    fn resolveSequence(r: *Resolver, s: []const u32, level: Level, sos: Class, eos: Class) void {
        const t = r.types;
        // W1.
        var prev = sos;
        for (s) |i| {
            if (t[i] == .NSM) t[i] = if (isIsolateInitiator(prev) or prev == .PDI) .ON else prev;
            prev = t[i];
        }
        // W2, W3.
        var strong = sos;
        for (s) |i| switch (t[i]) {
            .L, .R => strong = t[i],
            .AL => {
                strong = .AL;
                t[i] = .R;
            },
            .EN => if (strong == .AL) {
                t[i] = .AN;
            },
            else => {},
        };
        // W4.
        if (s.len >= 3) for (1..s.len - 1) |k| {
            const a = t[s[k - 1]];
            const b = t[s[k + 1]];
            switch (t[s[k]]) {
                .ES => if (a == .EN and b == .EN) {
                    t[s[k]] = .EN;
                },
                .CS => if (a == b and (a == .EN or a == .AN)) {
                    t[s[k]] = a;
                },
                else => {},
            }
        };
        // W5.
        var k: usize = 0;
        while (k < s.len) {
            if (t[s[k]] != .ET) {
                k += 1;
                continue;
            }
            var j = k;
            while (j < s.len and t[s[j]] == .ET) j += 1;
            if ((k > 0 and t[s[k - 1]] == .EN) or (j < s.len and t[s[j]] == .EN)) {
                for (s[k..j]) |i| t[i] = .EN;
            }
            k = j;
        }
        // W6, W7.
        strong = sos;
        for (s) |i| switch (t[i]) {
            .ES, .ET, .CS => t[i] = .ON,
            .L, .R => strong = t[i],
            .EN => if (strong == .L) {
                t[i] = .L;
            },
            else => {},
        };
        const e: Class = if (level & 1 == 1) .R else .L;
        if (r.cps) |cps| r.brackets(s, cps, e, sos);
        // N1, N2.
        k = 0;
        while (k < s.len) {
            if (!isNI(t[s[k]])) {
                k += 1;
                continue;
            }
            var j = k;
            while (j < s.len and isNI(t[s[j]])) j += 1;
            const before = if (k == 0) sos else strongDir(t[s[k - 1]]) orelse e;
            const after = if (j == s.len) eos else strongDir(t[s[j]]) orelse e;
            const d = if (before == after) before else e;
            for (s[k..j]) |i| t[i] = d;
            k = j;
        }
    }

    /// BD16 and N0.
    fn brackets(r: *Resolver, s: []const u32, cps: []const u21, e: Class, sos: Class) void {
        const t = r.types;
        const Open = struct { pair: u21, pos: u32 };
        var stack: [63]Open = undefined;
        var sp: usize = 0;
        var np: usize = 0;
        scan: for (s, 0..) |i, k| {
            if (t[i] != .ON) continue;
            const b = bracketOf(cps[i]) orelse continue;
            if (b.open) {
                if (sp == stack.len) break :scan;
                stack[sp] = .{ .pair = bracketCanon(b.pair), .pos = @intCast(k) };
                sp += 1;
            } else {
                const c = bracketCanon(cps[i]);
                var j = sp;
                while (j > 0) {
                    j -= 1;
                    if (stack[j].pair == c) {
                        r.pairs[np] = .{ .open = stack[j].pos, .close = @intCast(k) };
                        np += 1;
                        sp = j;
                        break;
                    }
                }
            }
        }
        const pairs = r.pairs[0..np];
        std.mem.sort(Pair, pairs, {}, struct {
            fn less(_: void, a: Pair, b: Pair) bool {
                return a.open < b.open;
            }
        }.less);
        const o: Class = if (e == .L) .R else .L;
        for (pairs) |p| {
            var found_e = false;
            var found_o = false;
            for (s[p.open + 1 .. p.close]) |i| {
                const d = strongDir(t[i]) orelse continue;
                if (d == e) {
                    found_e = true;
                    break;
                }
                found_o = true;
            }
            const d: Class = if (found_e) e else if (found_o) blk: {
                var c = sos;
                var k = p.open;
                while (k > 0) {
                    k -= 1;
                    if (strongDir(t[s[k]])) |sd| {
                        c = sd;
                        break;
                    }
                }
                break :blk if (c == o) o else e;
            } else continue;
            for ([_]u32{ p.open, p.close }) |pos| {
                t[s[pos]] = d;
                var k = pos + 1;
                while (k < s.len and r.initial[s[k]] == .NSM) : (k += 1) t[s[k]] = d;
            }
        }
    }
};

/// Resolve a paragraph given its characters' classes (and, for N0's
/// bracket pairs, their code points): `levels` (one per class) receives
/// the levels after I2, before the per-line L1. Returns the paragraph
/// level. A B in the middle ends every embedding, as at a paragraph's
/// end; split paragraphs with `paragraphEnd` first.
pub fn resolveClasses(gpa: std.mem.Allocator, classes: []const Class, cps: ?[]const u21, dir: Direction, levels: []Level) Error!Level {
    std.debug.assert(levels.len == classes.len);
    const n = classes.len;
    if (n == 0) return if (dir == .rtl) 1 else 0;
    const types = try gpa.dupe(Class, classes);
    defer gpa.free(types);
    const match = try gpa.alloc(u32, n);
    defer gpa.free(match);
    const matched = try gpa.alloc(bool, n);
    defer gpa.free(matched);
    const idx = try gpa.alloc(u32, n);
    defer gpa.free(idx);
    const runs = try gpa.alloc(u32, n + 1);
    defer gpa.free(runs);
    const seq = try gpa.alloc(u32, n);
    defer gpa.free(seq);
    const pairs = try gpa.alloc(Pair, if (cps != null) n / 2 + 1 else 0);
    defer gpa.free(pairs);
    var r = Resolver{ .initial = classes, .cps = cps, .types = types, .levels = levels, .match = match, .matched = matched, .idx = idx, .runs = runs, .seq = seq, .pairs = pairs };
    r.matchIsolates();
    r.base = switch (dir) {
        .ltr => 0,
        .rtl => 1,
        .auto => r.firstStrongIn(0, n) orelse 0,
    };
    r.explicit();
    r.sequences();
    return r.base;
}

/// `resolveClasses` for code points.
pub fn resolveCodepoints(gpa: std.mem.Allocator, cps: []const u21, dir: Direction, levels: []Level) Error!Level {
    const classes = try gpa.alloc(Class, cps.len);
    defer gpa.free(classes);
    for (cps, classes) |cp, *c| c.* = classOf(cp);
    return resolveClasses(gpa, classes, cps, dir, levels);
}

/// L1 over one line of classes and their paragraph levels.
pub fn applyL1(classes: []const Class, levels: []Level, base: Level) void {
    var space: ?usize = null;
    for (classes, 0..) |c, i| {
        if (c == .S or c == .B) {
            @memset(levels[space orelse i .. i + 1], base);
            space = null;
        } else if (isL1Space(c)) {
            if (space == null) space = i;
        } else space = null;
    }
    if (space) |s| @memset(levels[s..], base);
}

// ---------------------------------------------------------------- runs

/// A directional run: `[start, end)` at one level, in the units of the
/// levels it was cut from (bytes for a `Line`).
pub const Run = struct {
    start: usize,
    end: usize,
    level: Level,

    pub fn rtl(r: Run) bool {
        return r.level & 1 == 1;
    }
};

/// L2: cut `levels` (an L1-adjusted line, starting at `offset`) into
/// maximal runs of one level and put them in display order, left to
/// right. `out` needs one entry per level change plus one; `levels.len`
/// entries always suffice. A run at an odd level is drawn right to left.
pub fn visualRuns(levels: []const Level, offset: usize, out: []Run) []Run {
    if (levels.len == 0) return out[0..0];
    var n: usize = 0;
    var hi: Level = 0;
    var lo_odd: Level = 255;
    var i: usize = 0;
    while (i < levels.len) {
        var j = i + 1;
        while (j < levels.len and levels[j] == levels[i]) j += 1;
        out[n] = .{ .start = offset + i, .end = offset + j, .level = levels[i] };
        n += 1;
        hi = @max(hi, levels[i]);
        if (levels[i] & 1 == 1) lo_odd = @min(lo_odd, levels[i]);
        i = j;
    }
    const runs = out[0..n];
    if (lo_odd == 255) return runs;
    var level = hi;
    while (level >= lo_odd) : (level -= 1) {
        var k: usize = 0;
        while (k < n) {
            if (runs[k].level < level) {
                k += 1;
                continue;
            }
            var j = k;
            while (j < n and runs[j].level >= level) j += 1;
            std.mem.reverse(Run, runs[k..j]);
            k = j;
        }
        if (level == 0) break;
    }
    return runs;
}

// ---------------------------------------------------------------- paragraphs

/// A resolved paragraph: its text, the caller's level buffer (one level
/// per byte, after I2) and its level.
pub const Paragraph = struct {
    text: []const u8,
    levels: []Level,
    base: Level,
    /// The fast path: nothing needed the algorithm; every level is 0.
    simple: bool,

    pub fn levelAt(p: *const Paragraph, offset: usize) Level {
        return p.levels[offset];
    }

    /// The end of the logical run of one level that starts at `start`:
    /// shaping and measuring happen per such run, before line breaking.
    pub fn runEnd(p: *const Paragraph, start: usize) usize {
        if (p.simple) return p.text.len;
        var i = start + 1;
        while (i < p.text.len and p.levels[i] == p.levels[start]) i += 1;
        return i;
    }

    /// One line, `[start, end)` on code-point boundaries, after line
    /// breaking: applies L1 into `levels_out` (at least `end - start`
    /// long) and L2 into `runs_out` (at least `end - start` long, or one
    /// for the fast path). Never allocates.
    pub fn line(p: *const Paragraph, start: usize, end: usize, levels_out: []Level, runs_out: []Run) Line {
        const n = end - start;
        const lv = levels_out[0..n];
        if (p.simple) {
            @memset(lv, 0);
            const runs = runs_out[0..@min(n, 1)];
            if (n > 0) runs[0] = .{ .start = start, .end = end, .level = 0 };
            return .{ .text = p.text, .start = start, .end = end, .base = 0, .levels = lv, .runs = runs };
        }
        @memcpy(lv, p.levels[start..end]);
        var space: ?usize = null;
        var i = start;
        while (i < end) {
            const d = decodeAt(p.text, i);
            const c = classOf(d.cp);
            const next = @min(end, i + d.len);
            if (c == .S or c == .B) {
                @memset(lv[(space orelse i) - start .. next - start], p.base);
                space = null;
            } else if (isL1Space(c)) {
                if (space == null) space = i;
            } else space = null;
            i = next;
        }
        if (space) |s| @memset(lv[s - start ..], p.base);
        return .{ .text = p.text, .start = start, .end = end, .base = p.base, .levels = lv, .runs = visualRuns(lv, start, runs_out) };
    }
};

/// Resolve one paragraph of UTF-8 `text` (split with `paragraphEnd`):
/// `levels` (exactly `text.len` long, the caller's) receives a level
/// per byte. Scratch comes from `gpa` and is freed before returning;
/// the fast path takes none.
pub fn resolve(gpa: std.mem.Allocator, text: []const u8, dir: Direction, levels: []Level) Error!Paragraph {
    std.debug.assert(levels.len == text.len);
    if (dir != .rtl and !needsResolution(text)) {
        @memset(levels, 0);
        return .{ .text = text, .levels = levels, .base = 0, .simple = true };
    }
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) i += decodeAt(text, i).len;
    const cps = try gpa.alloc(u21, n);
    defer gpa.free(cps);
    const classes = try gpa.alloc(Class, n);
    defer gpa.free(classes);
    const cp_levels = try gpa.alloc(Level, n);
    defer gpa.free(cp_levels);
    i = 0;
    for (cps, classes) |*cp, *c| {
        const d = decodeAt(text, i);
        cp.* = d.cp;
        c.* = classOf(d.cp);
        i += d.len;
    }
    const base = try resolveClasses(gpa, classes, cps, dir, cp_levels);
    i = 0;
    for (cp_levels) |l| {
        const len = decodeAt(text, i).len;
        @memset(levels[i..][0..len], l);
        i += len;
    }
    return .{ .text = text, .levels = levels, .base = base, .simple = false };
}

// ---------------------------------------------------------------- lines

/// Which character a caret position belongs to where the two sides of
/// a logical offset are drawn apart (a direction boundary): `next` is
/// the character starting at `offset` (the caret is before it), `prev`
/// the one ending there (after it). Typing moves a caret with `prev`.
pub const Bias = enum { next, prev };

pub const Caret = struct { offset: usize, bias: Bias = .next };

/// A visual direction on screen, for `Line.move`.
pub const Side = enum { left, right };

/// One laid-out line: its levels after L1 and its runs in display order.
/// A "cell" is a code point's place in display order (0 is leftmost),
/// an "edge" a caret's (0 before the leftmost cell, `cellCount()` after
/// the rightmost).
pub const Line = struct {
    text: []const u8,
    start: usize,
    end: usize,
    base: Level,
    /// L1-adjusted, one per byte of `[start, end)`.
    levels: []const Level,
    /// Display order, left to right; byte ranges of `text`.
    runs: []const Run,

    pub fn levelAt(l: *const Line, offset: usize) Level {
        return l.levels[offset - l.start];
    }

    fn count(l: *const Line, a: usize, b: usize) usize {
        var n: usize = 0;
        var i = a;
        while (i < b) : (n += 1) i += decodeAt(l.text, i).len;
        return n;
    }

    /// The offset of the code point that starts before `offset`.
    fn before(l: *const Line, offset: usize) usize {
        var i = offset - 1;
        while (i > l.start and l.text[i] & 0xC0 == 0x80 and offset - i < 4) i -= 1;
        if (i + decodeAt(l.text, i).len != offset) return offset - 1;
        return i;
    }

    pub fn cellCount(l: *const Line) usize {
        return l.count(l.start, l.end);
    }

    /// Logical to visual: the cell of the code point at `offset`.
    pub fn cellOf(l: *const Line, offset: usize) usize {
        var cells: usize = 0;
        for (l.runs) |r| {
            if (offset >= r.start and offset < r.end) {
                return cells + if (r.rtl()) l.count(offset, r.end) - 1 else l.count(r.start, offset);
            }
            cells += l.count(r.start, r.end);
        }
        return cells;
    }

    /// Visual to logical: the offset of the code point in `cell`, or
    /// `end` past the last.
    pub fn offsetOf(l: *const Line, cell: usize) usize {
        var left = cell;
        for (l.runs) |r| {
            const n = l.count(r.start, r.end);
            if (left < n) {
                const k = if (r.rtl()) n - 1 - left else left;
                var i = r.start;
                for (0..k) |_| i += decodeAt(l.text, i).len;
                return i;
            }
            left -= n;
        }
        return l.end;
    }

    /// The display edge where `caret` is drawn.
    pub fn edgeOf(l: *const Line, caret: Caret) usize {
        const has_next = caret.offset < l.end;
        const has_prev = caret.offset > l.start;
        const use_next = has_next and (caret.bias == .next or !has_prev);
        if (use_next) {
            const cell = l.cellOf(caret.offset);
            return if (l.levelAt(caret.offset) & 1 == 1) cell + 1 else cell;
        }
        if (has_prev) {
            const p = l.before(caret.offset);
            const cell = l.cellOf(p);
            return if (l.levelAt(p) & 1 == 1) cell else cell + 1;
        }
        return 0;
    }

    /// The caret drawn at display `edge`: the character to its right
    /// decides, or for the rightmost edge the one to its left. Inverse of
    /// `edgeOf`.
    pub fn caretAt(l: *const Line, edge: usize) Caret {
        const n = l.cellCount();
        if (n == 0) return .{ .offset = l.start };
        if (edge < n) {
            const o = l.offsetOf(edge);
            if (l.levelAt(o) & 1 == 1) return .{ .offset = o + decodeAt(l.text, o).len, .bias = .prev };
            return .{ .offset = o, .bias = .next };
        }
        const o = l.offsetOf(n - 1);
        if (l.levelAt(o) & 1 == 1) return .{ .offset = o, .bias = .next };
        return .{ .offset = o + decodeAt(l.text, o).len, .bias = .prev };
    }

    /// Visual caret movement: one edge left or right, clamped at the
    /// line's ends (the caller moves to the neighbouring line there).
    pub fn move(l: *const Line, caret: Caret, side: Side) Caret {
        const e = l.edgeOf(caret);
        return switch (side) {
            .left => l.caretAt(e -| 1),
            .right => l.caretAt(@min(e + 1, l.cellCount())),
        };
    }

    /// A logical selection `[a, b)` as display pieces, left to right: the
    /// runs clipped to it (one highlight rectangle each, merged where
    /// they touch). `out` needs `runs.len` entries.
    pub fn selection(l: *const Line, a: usize, b: usize, out: []Run) []Run {
        var n: usize = 0;
        for (l.runs) |r| {
            const s = @max(r.start, a);
            const e = @min(r.end, b);
            if (s < e) {
                out[n] = .{ .start = s, .end = e, .level = r.level };
                n += 1;
            }
        }
        return out[0..n];
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Display order of a line's code points as a string: each run's text,
/// RTL runs reversed by code point — what a reader sees, left to right.
fn visualString(a: std.mem.Allocator, l: *const Line) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (l.runs) |r| {
        if (!r.rtl()) {
            try out.appendSlice(a, l.text[r.start..r.end]);
            continue;
        }
        var i = r.end;
        while (i > r.start) {
            var k = i - 1;
            while (k > r.start and l.text[k] & 0xC0 == 0x80) k -= 1;
            var buf: [4]u8 = undefined;
            const cp = displayCodepoint(decodeAt(l.text, k).cp, r.level);
            const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            try out.appendSlice(a, buf[0..len]);
            i = k;
        }
    }
    return out.toOwnedSlice(a);
}

const Laid = struct {
    arena: std.heap.ArenaAllocator,
    para: Paragraph,
    line: Line,
    fn deinit(s: *Laid) void {
        s.arena.deinit();
    }
};

fn layOut(text: []const u8, dir: Direction) !Laid {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const levels = try a.alloc(Level, text.len);
    const para = try resolve(testing.allocator, text, dir, levels);
    const lv = try a.alloc(Level, text.len);
    const runs = try a.alloc(Run, @max(text.len, 1));
    var s = Laid{ .arena = arena, .para = para, .line = undefined };
    s.line = s.para.line(0, text.len, lv, runs);
    return s;
}

fn expectVisual(text: []const u8, dir: Direction, want: []const u8) !void {
    var s = try layOut(text, dir);
    defer s.deinit();
    const got = try visualString(s.arena.allocator(), &s.line);
    try testing.expectEqualStrings(want, got);
}

test "bidi: the fast path is level 0, one run, no allocation" {
    try testing.expect(!needsResolution("Hello, world! café — naïve 123 (x)"));
    try testing.expect(needsResolution("hi \u{05D0}"));
    try testing.expect(needsResolution("x\u{202B}y")); // RLE
    try testing.expect(needsResolution("\u{0661}")); // Arabic-Indic one: AN
    try testing.expect(!needsResolution("漢字かなカナ 한국어 Ελληνικά Русский 😀"));
    try testing.expect(needsResolution("\u{FEFC}")); // Arabic presentation form
    try testing.expect(needsResolution("\u{10900}")); // Phoenician
    // A truncated sequence before a real RTL letter does not hide it.
    try testing.expect(needsResolution("\xE3\u{05D0}"));
    try testing.expect(needsResolution("\xE3\x81\u{05D0}"));
    var levels: [5]Level = undefined;
    const p = try resolve(testing.failing_allocator, "hello", .auto, &levels);
    try testing.expect(p.simple);
    try testing.expectEqualSlices(Level, &.{ 0, 0, 0, 0, 0 }, &levels);
    var lv: [5]Level = undefined;
    var runs: [1]Run = undefined;
    const l = p.line(0, 5, &lv, &runs);
    try testing.expectEqual(@as(usize, 1), l.runs.len);
    try testing.expectEqual(Run{ .start = 0, .end = 5, .level = 0 }, l.runs[0]);
    // An RTL paragraph of Latin text still needs the rules (it is level 2).
    var lv2: [5]Level = undefined;
    const q = try resolve(testing.allocator, "hello", .rtl, &lv2);
    try testing.expect(!q.simple);
    try testing.expectEqual(@as(Level, 2), lv2[0]);
}

test "bidi: tables" {
    try testing.expectEqual(Class.L, classOf('a'));
    try testing.expectEqual(Class.R, classOf(0x05D0));
    try testing.expectEqual(Class.AL, classOf(0x0627));
    try testing.expectEqual(Class.AN, classOf(0x0661));
    try testing.expectEqual(Class.EN, classOf('7'));
    try testing.expectEqual(Class.FSI, classOf(0x2068));
    try testing.expectEqual(Class.BN, classOf(0x200B));
    try testing.expectEqual(Class.R, classOf(0x05FF)); // unassigned, Hebrew block default
    try testing.expectEqual(Class.ET, classOf(0x20CF)); // unassigned, currency default
    try testing.expectEqual(@as(?u21, ')'), mirrorOf('('));
    try testing.expectEqual(@as(?u21, 0x226B), mirrorOf(0x226A));
    try testing.expectEqual(@as(?u21, null), mirrorOf('a'));
    try testing.expectEqual(@as(u21, '>'), displayCodepoint('<', 1));
    try testing.expectEqual(@as(u21, '<'), displayCodepoint('<', 2));
    try testing.expectEqual(Bracket{ .pair = ']', .open = true }, bracketOf('[').?);
    try testing.expectEqual(Bracket{ .pair = '{', .open = false }, bracketOf('}').?);
    try testing.expect(table_bytes < 16 * 1024);
    // The fast path's set is exactly R, AL, AN and the explicit controls.
    var cp: u21 = 0;
    while (cp < 0x110000) : (cp += 1) {
        const want = switch (classOf(cp)) {
            .R, .AL, .AN, .LRE, .LRO, .RLE, .RLO, .PDF, .LRI, .RLI, .FSI, .PDI => true,
            else => false,
        };
        if (needsAlgorithm(cp) != want) return error.TestUnexpectedResult;
    }
}

test "bidi: Hebrew in an English sentence" {
    // "the word שלום means peace": the Hebrew reads right to left inside
    // an LTR line; everything else keeps its place.
    try expectVisual("the word \u{05E9}\u{05DC}\u{05D5}\u{05DD} means peace", .auto, "the word \u{05DD}\u{05D5}\u{05DC}\u{05E9} means peace");
}

test "bidi: English in a Hebrew sentence" {
    // An RTL paragraph (its first strong letter is Hebrew): the English
    // word is one LTR run, and the runs read right to left.
    const text = "\u{05D0}\u{05D1} hello \u{05D2}";
    try expectVisual(text, .auto, "\u{05D2} hello \u{05D1}\u{05D0}");
    var s = try layOut(text, .auto);
    defer s.deinit();
    try testing.expectEqual(@as(Level, 1), s.para.base);
    try testing.expectEqual(@as(usize, 3), s.line.runs.len);
    try testing.expectEqual(@as(Level, 2), s.line.runs[1].level);
}

test "bidi: numbers and punctuation at boundaries" {
    // European digits after Hebrew stay LTR within the RTL run; the
    // full stop at the end of an RTL paragraph ends up leftmost.
    try expectVisual("\u{05D0} 123.", .rtl, ".123 \u{05D0}");
    // A number between Hebrew words in an LTR paragraph: one RTL stretch,
    // the digits inside it still left to right.
    try expectVisual("a \u{05D0} 12 \u{05D1} b", .ltr, "a \u{05D1} 12 \u{05D0} b");
    // Arabic: Arabic-Indic digits are AN, separated by a CS comma.
    try expectVisual("\u{0627} \u{0661},\u{0662}", .auto, "\u{0661},\u{0662} \u{0627}");
    // A currency sign (ET) joins its number (W5).
    try expectVisual("\u{05D0} $5", .rtl, "$5 \u{05D0}");
}

test "bidi: brackets pair up and mirror" {
    // N0: the parentheses around Hebrew in an RTL paragraph take R and
    // are drawn mirrored.
    try expectVisual("\u{05D0}(\u{05D1})", .rtl, "(\u{05D1})\u{05D0}");
    // In an LTR paragraph, brackets around RTL text with LTR context
    // stay LTR: "a (b) c" pattern from UAX #9.
    try expectVisual("a (\u{05D0}) b", .ltr, "a (\u{05D0}) b");
    // Canonical equivalents pair: U+2329 with U+3009.
    var levels: [3]Level = undefined;
    _ = try resolveCodepoints(testing.allocator, &.{ 0x2329, 0x05D0, 0x3009 }, .ltr, &levels);
    try testing.expectEqualSlices(Level, &.{ 0, 1, 0 }, &levels);
}

test "bidi: isolates keep their content from the context" {
    // "x FSI א PDI 5.": a name from elsewhere, isolated, is resolved
    // alone, and the number after it stays in the English (level 0).
    var levels: [9]Level = undefined;
    const cps = [_]u21{ 'x', ' ', 0x2068, 0x05D0, 0x2069, ' ', '5', '.', ' ' };
    const base = try resolveCodepoints(testing.allocator, &cps, .auto, &levels);
    try testing.expectEqual(@as(Level, 0), base);
    try testing.expectEqualSlices(Level, &.{ 0, 0, 0, 1, 0, 0, 0, 0, 0 }, &levels);
    // Without the isolate the 5 follows the Hebrew (W7 finds R before
    // it, N1 joins the space to both): the number goes with the name.
    var l2: [5]Level = undefined;
    _ = try resolveCodepoints(testing.allocator, &.{ 'x', ' ', 0x05D0, ' ', '5' }, .ltr, &l2);
    try testing.expectEqualSlices(Level, &.{ 0, 0, 1, 1, 2 }, &l2);
    // An isolate's content does not decide an auto paragraph (P2).
    try testing.expectEqual(@as(?Direction, .ltr), firstStrong("\u{2067}\u{05D0}\u{2069}abc"));
    try testing.expectEqual(@as(?Direction, null), firstStrong("123 \u{2068}\u{05D0}"));
}

test "bidi: an RTL paragraph with trailing spaces across a line break" {
    // One RTL paragraph broken into two lines after "אב abc  ": L1 puts
    // each line's trailing spaces at the paragraph level, so they sit at
    // the line's visual end (the left, in RTL), not inside the LTR run.
    const text = "\u{05D0}\u{05D1} abc  \u{05D2} def ";
    var levels: [text.len]Level = undefined;
    const p = try resolve(testing.allocator, text, .auto, &levels);
    try testing.expectEqual(@as(Level, 1), p.base);
    const brk = std.mem.indexOf(u8, text, "\u{05D2}").?;
    var lv: [text.len]Level = undefined;
    var runs: [text.len]Run = undefined;
    const l1 = p.line(0, brk, &lv, &runs);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("  abc \u{05D1}\u{05D0}", try visualString(arena.allocator(), &l1));
    var lv2: [text.len]Level = undefined;
    var runs2: [text.len]Run = undefined;
    const l2 = p.line(brk, text.len, &lv2, &runs2);
    // The space after "def" ends the paragraph: L1 sets it to 1 and it
    // is drawn leftmost, not after "def" inside its LTR run.
    try testing.expectEqual(@as(Level, 1), l2.levelAt(text.len - 1));
    try testing.expectEqualStrings(" def \u{05D2}", try visualString(arena.allocator(), &l2));
    // Same text in an LTR paragraph: trailing spaces go right.
    var lv3: [text.len]Level = undefined;
    const q = try resolve(testing.allocator, "abc \u{05D0} ", .ltr, lv3[0..7]);
    var lv4: [7]Level = undefined;
    var runs4: [7]Run = undefined;
    const l3 = q.line(0, 7, &lv4, &runs4);
    try testing.expectEqualStrings("abc \u{05D0} ", try visualString(arena.allocator(), &l3));
    try testing.expectEqual(@as(Level, 0), l3.levelAt(6));
}

test "bidi: logical to visual maps" {
    // "ab אבג cd" in LTR: cells 0 1 2 | 3 4 5 reversed | 6 7 8.
    const text = "ab \u{05D0}\u{05D1}\u{05D2} cd";
    var s = try layOut(text, .ltr);
    defer s.deinit();
    const l = &s.line;
    try testing.expectEqual(@as(usize, 9), l.cellCount());
    const alef = 3;
    const bet = 5;
    const gimel = 7;
    try testing.expectEqual(@as(usize, 5), l.cellOf(alef));
    try testing.expectEqual(@as(usize, 4), l.cellOf(bet));
    try testing.expectEqual(@as(usize, 3), l.cellOf(gimel));
    try testing.expectEqual(@as(usize, 0), l.cellOf(0));
    try testing.expectEqual(@as(usize, 7), l.cellOf(text.len - 2));
    for (0..l.cellCount()) |cell| try testing.expectEqual(cell, l.cellOf(l.offsetOf(cell)));
    // A selection from 'b' through 'א' is two pieces: "b " on the left
    // and "א" at the right end of the RTL run.
    var out: [8]Run = undefined;
    const pieces = l.selection(1, bet, &out);
    try testing.expectEqual(@as(usize, 2), pieces.len);
    try testing.expectEqual(Run{ .start = 1, .end = 3, .level = 0 }, pieces[0]);
    try testing.expectEqual(Run{ .start = 3, .end = 5, .level = 1 }, pieces[1]);
}

test "bidi: caret movement across a direction boundary" {
    // "ab אב cd", LTR. Display: a b ␠ ב א ␠ c d. Moving right from the
    // start walks every edge once; logically the caret jumps into the
    // RTL word at its far (logical) end and walks back through it.
    const text = "ab \u{05D0}\u{05D1} cd";
    var s = try layOut(text, .ltr);
    defer s.deinit();
    const l = &s.line;
    const n = l.cellCount();
    try testing.expectEqual(@as(usize, 8), n);
    var c = Caret{ .offset = 0 };
    var offsets: [9]usize = undefined;
    for (0..n + 1) |e| {
        try testing.expectEqual(e, l.edgeOf(c));
        offsets[e] = c.offset;
        c = l.move(c, .right);
    }
    // Edge 3 (between ␠ and ב): ב is RTL, so the caret is after it
    // logically (offset 7, the end of ב); edge 4 is after א (5); edge 5
    // (between א and ␠) is before the LTR space: offset 7 again, drawn
    // on the other side of the RTL word.
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2, 7, 5, 7, 8, 9, 10 }, &offsets);
    try testing.expectEqual(@as(usize, n), l.edgeOf(l.move(c, .right)));
    // And back to the left.
    for (0..n) |_| c = l.move(c, .left);
    try testing.expectEqual(@as(usize, 0), l.edgeOf(c));
    // A caret at a direction boundary is drawn on either side by bias.
    try testing.expectEqual(@as(usize, 3), l.edgeOf(.{ .offset = 3, .bias = .prev }));
    try testing.expectEqual(@as(usize, 5), l.edgeOf(.{ .offset = 3, .bias = .next }));
    // RTL paragraph: the start of the text is the rightmost edge.
    var r = try layOut("\u{05D0}\u{05D1}", .auto);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.line.edgeOf(.{ .offset = 0 }));
    try testing.expectEqual(@as(usize, 0), r.line.edgeOf(.{ .offset = 4 }));
    try testing.expectEqual(Caret{ .offset = 2, .bias = .prev }, r.line.move(.{ .offset = 0 }, .left));
}

test "bidi: deep embeddings overflow at depth 125" {
    var cps: [300]u21 = undefined;
    for (cps[0..150]) |*c| c.* = 0x202A; // LRE ×150
    cps[150] = 'a';
    for (cps[151..]) |*c| c.* = 0x202C;
    var levels: [300]Level = undefined;
    _ = try resolveCodepoints(testing.allocator, &cps, .ltr, &levels);
    try testing.expectEqual(@as(Level, 124), levels[150]);
}

test "bidi: paragraphs split at separators" {
    const text = "ab\r\ncd\u{2029}ef";
    try testing.expectEqual(@as(usize, 4), paragraphEnd(text, 0));
    try testing.expectEqual(@as(usize, 9), paragraphEnd(text, 4));
    try testing.expectEqual(text.len, paragraphEnd(text, 9));
}

test "bidi: malformed UTF-8 is U+FFFD per byte" {
    const text = "\u{05D0}\xff\xc0a";
    var levels: [text.len]Level = undefined;
    const p = try resolve(testing.allocator, text, .auto, &levels);
    try testing.expectEqual(@as(Level, 1), p.base);
    var lv: [text.len]Level = undefined;
    var runs: [text.len]Run = undefined;
    const l = p.line(0, text.len, &lv, &runs);
    try testing.expectEqual(@as(usize, 4), l.cellCount());
}

// ---------------------------------------------------------------- conformance

const verbose = false;

fn ucdFile(a: std.mem.Allocator, name: []const u8) ?[]u8 {
    const io = std.testing.io;
    for ([_][]const u8{ "/usr/share/unicode-data", "tools/testdata/ucd" }) |dir| {
        const path = std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }) catch return null;
        if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20))) |t| return t else |_| {}
    }
    return null;
}

/// Which rule a disagreement most likely belongs to, from the classes
/// involved: a coarse bucket for the failure report.
fn bucket(classes: []const Class) []const u8 {
    var has_iso = false;
    var has_emb = false;
    var has_num = false;
    for (classes) |c| switch (c) {
        .LRI, .RLI, .FSI, .PDI => has_iso = true,
        .LRE, .RLE, .LRO, .RLO, .PDF => has_emb = true,
        .EN, .AN, .ES, .ET, .CS => has_num = true,
        else => {},
    };
    if (has_iso) return "X5a-X6a isolates";
    if (has_emb) return "X2-X7 embeddings";
    if (has_num) return "W1-W7 numbers";
    return "N1-N2/I1-I2";
}

/// Failures counted by `bucket`, for the report.
const Fails = struct {
    names: [8][]const u8 = undefined,
    counts: [8]usize = undefined,
    n: usize = 0,

    fn add(f: *Fails, name: []const u8) void {
        for (f.names[0..f.n], 0..) |nm, i| if (std.mem.eql(u8, nm, name)) {
            f.counts[i] += 1;
            return;
        };
        f.names[f.n] = name;
        f.counts[f.n] = 1;
        f.n += 1;
    }

    fn report(f: *const Fails) void {
        for (f.names[0..f.n], f.counts[0..f.n]) |nm, c| std.debug.print("bidi:   {d} failing, {s}\n", .{ c, nm });
    }
};

fn parseClass(s: []const u8) ?Class {
    inline for (@typeInfo(Class).@"enum".fields) |f| if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
    return null;
}

/// The visual order of the non-removed indices of `levels` (cp level).
fn cpOrder(classes: []const Class, levels: []const Level, runs: []Run, out: []u32) []u32 {
    var n: usize = 0;
    for (visualRuns(levels, 0, runs)) |r| {
        var k: usize = 0;
        while (k < r.end - r.start) : (k += 1) {
            const i = if (r.rtl()) r.end - 1 - k else r.start + k;
            if (isRemoved(classes[i])) continue;
            out[n] = @intCast(i);
            n += 1;
        }
    }
    return out[0..n];
}

test "bidi: BidiTest.txt" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const text = ucdFile(arena.allocator(), "BidiTest.txt") orelse {
        std.debug.print("bidi: BidiTest.txt not found in /usr/share/unicode-data or tools/testdata/ucd; skipped\n", .{});
        return error.SkipZigTest;
    };
    var scratch_buf: [1 << 16]u8 = undefined;
    var want_levels: [256]?Level = undefined;
    var nwant: usize = 0;
    var want_order: [256]u32 = undefined;
    var norder: usize = 0;
    var total: usize = 0;
    var passed: usize = 0;
    var fails = Fails{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "@Levels:")) {
            nwant = 0;
            var it = std.mem.tokenizeAny(u8, line["@Levels:".len..], " \t");
            while (it.next()) |tok| : (nwant += 1) want_levels[nwant] = if (tok[0] == 'x') null else try std.fmt.parseInt(Level, tok, 10);
            continue;
        }
        if (std.mem.startsWith(u8, line, "@Reorder:")) {
            norder = 0;
            var it = std.mem.tokenizeAny(u8, line["@Reorder:".len..], " \t");
            while (it.next()) |tok| : (norder += 1) want_order[norder] = try std.fmt.parseInt(u32, tok, 10);
            continue;
        }
        if (line[0] == '@') continue;
        const semi = std.mem.indexOfScalar(u8, line, ';') orelse continue;
        var classes: [256]Class = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, line[0..semi], " \t");
        while (it.next()) |tok| : (n += 1) classes[n] = parseClass(tok) orelse return error.BadClass;
        const bits = try std.fmt.parseInt(u8, std.mem.trim(u8, line[semi + 1 ..], " \t"), 16);
        for ([_]Direction{ .auto, .ltr, .rtl }, 0..) |dir, bit| {
            if (bits & (@as(u8, 1) << @intCast(bit)) == 0) continue;
            total += 1;
            var fba = std.heap.FixedBufferAllocator.init(&scratch_buf);
            var levels: [256]Level = undefined;
            const base = try resolveClasses(fba.allocator(), classes[0..n], null, dir, levels[0..n]);
            applyL1(classes[0..n], levels[0..n], base);
            var ok = nwant == n;
            if (ok) for (0..n) |i| {
                if (want_levels[i]) |w| {
                    if (levels[i] != w) ok = false;
                } else if (!isRemoved(classes[i])) ok = false;
            };
            var runs: [256]Run = undefined;
            var order: [256]u32 = undefined;
            const got = cpOrder(classes[0..n], levels[0..n], &runs, &order);
            if (ok) ok = std.mem.eql(u32, got, want_order[0..norder]);
            if (ok) {
                passed += 1;
            } else {
                fails.add(bucket(classes[0..n]));
                if (verbose) std.debug.print("--- {s} dir={s} got {any}\n", .{ line, @tagName(dir), levels[0..n] });
            }
        }
    }
    std.debug.print("bidi: {d}/{d} of BidiTest.txt agree (Unicode {s})\n", .{ passed, total, unicode_version });
    fails.report();
    try testing.expectEqual(total, passed);
}

test "bidi: BidiCharacterTest.txt, through the UTF-8 API" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const text = ucdFile(arena.allocator(), "BidiCharacterTest.txt") orelse {
        std.debug.print("bidi: BidiCharacterTest.txt not found in /usr/share/unicode-data or tools/testdata/ucd; skipped\n", .{});
        return error.SkipZigTest;
    };
    var scratch_buf: [1 << 18]u8 = undefined;
    var total: usize = 0;
    var passed: usize = 0;
    var fails = Fails{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields: [5][]const u8 = undefined;
        var nf: usize = 0;
        var fit = std.mem.splitScalar(u8, line, ';');
        while (fit.next()) |f| : (nf += 1) {
            if (nf == 5) break;
            fields[nf] = f;
        }
        if (nf != 5) continue;
        total += 1;
        var cps: [256]u21 = undefined;
        var classes: [256]Class = undefined;
        var starts: [256]usize = undefined;
        var utf8: [1024]u8 = undefined;
        var n: usize = 0;
        var blen: usize = 0;
        var it = std.mem.tokenizeAny(u8, fields[0], " ");
        while (it.next()) |tok| : (n += 1) {
            cps[n] = try std.fmt.parseInt(u21, tok, 16);
            classes[n] = classOf(cps[n]);
            starts[n] = blen;
            blen += try std.unicode.utf8Encode(cps[n], utf8[blen..]);
        }
        const dir: Direction = switch (fields[1][0]) {
            '0' => .ltr,
            '1' => .rtl,
            else => .auto,
        };
        const want_base = try std.fmt.parseInt(Level, fields[2], 10);
        var fba = std.heap.FixedBufferAllocator.init(&scratch_buf);
        var levels: [1024]Level = undefined;
        const p = try resolve(fba.allocator(), utf8[0..blen], dir, levels[0..blen]);
        var lv: [1024]Level = undefined;
        var runs: [1024]Run = undefined;
        const l = p.line(0, blen, &lv, &runs);
        var ok = p.base == want_base;
        var lit = std.mem.tokenizeAny(u8, fields[3], " ");
        var k: usize = 0;
        while (lit.next()) |tok| : (k += 1) {
            if (k >= n) {
                ok = false;
                break;
            }
            if (tok[0] == 'x') {
                if (!isRemoved(classes[k])) ok = false;
            } else if (l.levelAt(starts[k]) != try std.fmt.parseInt(Level, tok, 10)) ok = false;
        }
        if (k != n) ok = false;
        // The display order, from the byte runs and the cell maps.
        var oit = std.mem.tokenizeAny(u8, fields[4], " ");
        var cell: usize = 0;
        const cells = l.cellCount();
        while (ok) {
            while (cell < cells and isRemoved(classOf(decodeAt(l.text, l.offsetOf(cell)).cp))) cell += 1;
            const tok = oit.next() orelse {
                if (cell != cells) ok = false;
                break;
            };
            if (cell == cells) {
                ok = false;
                break;
            }
            const want = try std.fmt.parseInt(usize, tok, 10);
            if (l.offsetOf(cell) != starts[want] or l.cellOf(starts[want]) != cell) ok = false;
            cell += 1;
        }
        if (ok) {
            passed += 1;
        } else {
            var has_bracket = false;
            for (cps[0..n]) |cp| has_bracket = has_bracket or bracketOf(cp) != null;
            fails.add(if (has_bracket) "N0 brackets" else bucket(classes[0..n]));
            if (verbose) std.debug.print("--- {s}\n got base {d} levels {any}\n", .{ line, p.base, lv[0..blen] });
        }
    }
    std.debug.print("bidi: {d}/{d} of BidiCharacterTest.txt agree (Unicode {s})\n", .{ passed, total, unicode_version });
    fails.report();
    try testing.expectEqual(total, passed);
}
