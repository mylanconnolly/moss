//! OpenType Layout engine tests on hand-built tables (stage A): every
//! GSUB and GPOS lookup type, lookup flags, and fonts whose tables are
//! truncated or corrupted (the engine must fail lookups, never read out
//! of bounds or run unbounded).
const std = @import("std");
const shape = @import("../shape.zig");
const ot = shape.ot;
const testing = std.testing;
const A = std.mem.Allocator;

// ------------------------------------------------------------ assembling

const Bytes = std.ArrayList(u8);

fn w16(b: *Bytes, a: A, v: anytype) void {
    const x: u16 = @truncate(@as(u32, @bitCast(@as(i32, @intCast(v)))));
    b.append(a, @intCast(x >> 8)) catch unreachable;
    b.append(a, @intCast(x & 0xff)) catch unreachable;
}
fn w32(b: *Bytes, a: A, v: u32) void {
    w16(b, a, v >> 16);
    w16(b, a, v & 0xffff);
}

/// A table with trailing subtables: `head` holds fixed fields where
/// `link` patches 16-bit offsets to the parts appended after it.
const T = struct {
    b: Bytes = .empty,
    links: std.ArrayList(struct { at: usize, part: []const u8, wide: bool }) = .empty,

    fn u16_(t: *T, a: A, v: anytype) void {
        w16(&t.b, a, v);
    }
    fn link(t: *T, a: A, part: []const u8) void {
        t.links.append(a, .{ .at = t.b.items.len, .part = part, .wide = false }) catch unreachable;
        w16(&t.b, a, 0);
    }
    fn link32(t: *T, a: A, part: []const u8) void {
        t.links.append(a, .{ .at = t.b.items.len, .part = part, .wide = true }) catch unreachable;
        w32(&t.b, a, 0);
    }
    fn done(t: *T, a: A) []const u8 {
        for (t.links.items) |l| {
            const off = t.b.items.len;
            if (l.wide) {
                std.mem.writeInt(u32, t.b.items[l.at..][0..4], @intCast(off), .big);
            } else {
                std.mem.writeInt(u16, t.b.items[l.at..][0..2], @intCast(off), .big);
            }
            t.b.appendSlice(a, l.part) catch unreachable;
        }
        return t.b.items;
    }
};

fn cov(a: A, glyphs: []const u16) []const u8 {
    var t = T{};
    t.u16_(a, 1);
    t.u16_(a, glyphs.len);
    for (glyphs) |g| t.u16_(a, g);
    return t.done(a);
}

/// ClassDef format 2 from (first, last, class) ranges.
fn classDef(a: A, ranges: []const [3]u16) []const u8 {
    var t = T{};
    t.u16_(a, 2);
    t.u16_(a, ranges.len);
    for (ranges) |r| for (r) |v| t.u16_(a, v);
    return t.done(a);
}

const LookupDef = struct { kind: u16, flag: u16 = 0, subs: []const []const u8, mark_set: u16 = 0 };
const FeatureDef = struct { tag: u32, lookups: []const u16 };

/// A GSUB/GPOS table: script DFLT, a default LangSys with every feature.
fn layout(a: A, features: []const FeatureDef, lookups: []const LookupDef) []const u8 {
    var langsys = T{};
    langsys.u16_(a, 0);
    langsys.u16_(a, 0xffff);
    langsys.u16_(a, features.len);
    for (0..features.len) |i| langsys.u16_(a, i);
    var script = T{};
    script.link(a, langsys.done(a));
    script.u16_(a, 0);
    var sl = T{};
    sl.u16_(a, 1);
    w32(&sl.b, a, ot.tag("DFLT"));
    sl.link(a, script.done(a));
    var fl = T{};
    fl.u16_(a, features.len);
    for (features) |f| {
        var ft = T{};
        ft.u16_(a, 0);
        ft.u16_(a, f.lookups.len);
        for (f.lookups) |l| ft.u16_(a, l);
        w32(&fl.b, a, f.tag);
        fl.link(a, ft.done(a));
    }
    var ll = T{};
    ll.u16_(a, lookups.len);
    for (lookups) |l| {
        var lt = T{};
        lt.u16_(a, l.kind);
        lt.u16_(a, l.flag);
        lt.u16_(a, l.subs.len);
        for (l.subs) |s| lt.link(a, s);
        if (l.flag & 0x10 != 0) lt.u16_(a, l.mark_set);
        ll.link(a, lt.done(a));
    }
    var h = T{};
    h.u16_(a, 1);
    h.u16_(a, 0);
    h.link(a, sl.done(a));
    h.link(a, fl.done(a));
    h.link(a, ll.done(a));
    return h.done(a);
}

/// GDEF with glyph classes, mark attachment classes and mark sets.
fn gdef(a: A, classes: []const [3]u16, attach: []const [3]u16, sets: []const []const u16) []const u8 {
    var t = T{};
    t.u16_(a, 1);
    t.u16_(a, 2);
    t.link(a, classDef(a, classes));
    t.u16_(a, 0);
    t.u16_(a, 0);
    t.link(a, classDef(a, attach));
    var ms = T{};
    ms.u16_(a, 1);
    ms.u16_(a, sets.len);
    for (sets) |s| ms.link32(a, cov(a, s));
    t.link(a, ms.done(a));
    return t.done(a);
}

// The test font: 'a'..'z' are glyphs 1..26 (bases), U+0300..U+0302 are
// 27..29 (marks), glyphs 30..63 exist for substitutions. Every glyph
// advances 500, marks 100 (zeroed by shaping).
const n_glyphs = 64;

fn sfnt(a: A, extra: []const struct { tag: []const u8, data: []const u8 }) []const u8 {
    var tables: std.ArrayList(struct { tag: u32, data: []const u8 }) = .empty;
    var head = Bytes.empty;
    head.appendNTimes(a, 0, 54) catch unreachable;
    head.items[18] = 0x03;
    head.items[19] = 0xE8;
    var maxp = Bytes.empty;
    w32(&maxp, a, 0x00005000);
    w16(&maxp, a, n_glyphs);
    var hhea = Bytes.empty;
    hhea.appendNTimes(a, 0, 36) catch unreachable;
    hhea.items[35] = n_glyphs;
    var hmtx = Bytes.empty;
    for (0..n_glyphs) |g| {
        w16(&hmtx, a, @as(u16, if (g >= 27 and g <= 29) 100 else 500));
        w16(&hmtx, a, 0);
    }
    var loca = Bytes.empty;
    for (0..n_glyphs + 1) |_| w16(&loca, a, 0);
    var cmap = Bytes.empty;
    w16(&cmap, a, 0);
    w16(&cmap, a, 1);
    w16(&cmap, a, 3);
    w16(&cmap, a, 10);
    w32(&cmap, a, 12);
    w16(&cmap, a, 12);
    w16(&cmap, a, 0);
    w32(&cmap, a, 16 + 3 * 12);
    w32(&cmap, a, 0);
    w32(&cmap, a, 3);
    for ([_][3]u32{ .{ 0x20, 0x20, 31 }, .{ 0x61, 0x7a, 1 }, .{ 0x300, 0x302, 27 } }) |g| for (g) |v| w32(&cmap, a, v);
    tables.append(a, .{ .tag = ot.tag("head"), .data = head.items }) catch unreachable;
    tables.append(a, .{ .tag = ot.tag("maxp"), .data = maxp.items }) catch unreachable;
    tables.append(a, .{ .tag = ot.tag("hhea"), .data = hhea.items }) catch unreachable;
    tables.append(a, .{ .tag = ot.tag("hmtx"), .data = hmtx.items }) catch unreachable;
    tables.append(a, .{ .tag = ot.tag("loca"), .data = loca.items }) catch unreachable;
    tables.append(a, .{ .tag = ot.tag("glyf"), .data = &.{ 0, 0, 0, 0 } }) catch unreachable;
    tables.append(a, .{ .tag = ot.tag("cmap"), .data = cmap.items }) catch unreachable;
    for (extra) |e| tables.append(a, .{ .tag = std.mem.readInt(u32, e.tag[0..4], .big), .data = e.data }) catch unreachable;
    var out = Bytes.empty;
    w32(&out, a, 0x00010000);
    w16(&out, a, tables.items.len);
    w16(&out, a, 0);
    w16(&out, a, 0);
    w16(&out, a, 0);
    var off: u32 = @intCast(12 + tables.items.len * 16);
    for (tables.items) |t| {
        w32(&out, a, t.tag);
        w32(&out, a, 0);
        w32(&out, a, off);
        w32(&out, a, @intCast(t.data.len));
        off += @intCast((t.data.len + 3) & ~@as(usize, 3));
    }
    for (tables.items) |t| {
        out.appendSlice(a, t.data) catch unreachable;
        while (out.items.len % 4 != 0) out.append(a, 0) catch unreachable;
    }
    return out.items;
}

const std_gdef_classes = [_][3]u16{ .{ 1, 26, 1 }, .{ 27, 29, 3 }, .{ 30, 39, 1 }, .{ 40, 45, 2 }, .{ 46, 49, 3 } };

fn shapeWith(a: A, gsub: ?[]const u8, gpos: ?[]const u8, gd: ?[]const u8, text: []const u8, dir: shape.Direction) ![]shape.Glyph {
    var extra: std.ArrayList(struct { tag: []const u8, data: []const u8 }) = .empty;
    if (gsub) |g| try extra.append(a, .{ .tag = "GSUB", .data = g });
    if (gpos) |g| try extra.append(a, .{ .tag = "GPOS", .data = g });
    try extra.append(a, .{ .tag = "GDEF", .data = gd orelse gdef(a, &std_gdef_classes, &.{}, &.{}) });
    const data = sfnt(a, @ptrCast(extra.items));
    const f = try shape.font.Font.parse(data);
    return shape.shape(a, &f, .{ .script = .latin, .direction = dir }, text);
}

fn gids(a: A, run: []const shape.Glyph) []const u16 {
    const o = a.alloc(u16, run.len) catch unreachable;
    for (run, o) |g, *x| x.* = g.glyph_id;
    return o;
}

fn clusters(a: A, run: []const shape.Glyph) []const u32 {
    const o = a.alloc(u32, run.len) catch unreachable;
    for (run, o) |g, *x| x.* = g.cluster;
    return o;
}

fn gsubOnly(a: A, lookups: []const LookupDef, text: []const u8) ![]const u16 {
    const g = layout(a, &.{.{ .tag = ot.tag("ccmp"), .lookups = &.{0} }}, lookups);
    return gids(a, try shapeWith(a, g, null, null, text, .ltr));
}

// ------------------------------------------------------------ tables

test "coverage and classdef formats, bounded by the table" {
    const c1 = [_]u8{ 0, 1, 0, 3, 0, 3, 0, 7, 0, 9 };
    try testing.expectEqual(@as(?u16, 1), ot.coverage(&c1, 7));
    try testing.expectEqual(@as(?u16, null), ot.coverage(&c1, 8));
    // Truncated: the count says 3 but only one glyph is present.
    try testing.expectEqual(@as(?u16, null), ot.coverage(c1[0..6], 9));
    try testing.expectEqual(@as(?u16, 0), ot.coverage(c1[0..6], 3));
    // Format 2: glyphs 10..19 from coverage index 5.
    const c2 = [_]u8{ 0, 2, 0, 1, 0, 10, 0, 19, 0, 5 };
    try testing.expectEqual(@as(?u16, 8), ot.coverage(&c2, 13));
    try testing.expectEqual(@as(?u16, null), ot.coverage(&c2, 20));
    const cd1 = [_]u8{ 0, 1, 0, 4, 0, 2, 0, 7, 0, 9 };
    try testing.expectEqual(@as(u16, 9), ot.classOf(&cd1, 5));
    try testing.expectEqual(@as(u16, 0), ot.classOf(&cd1, 6));
    try testing.expectEqual(@as(u16, 0), ot.classOf(cd1[0..8], 5));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cd2 = classDef(arena.allocator(), &.{ .{ 1, 5, 2 }, .{ 9, 9, 4 } });
    try testing.expectEqual(@as(u16, 2), ot.classOf(cd2, 3));
    try testing.expectEqual(@as(u16, 4), ot.classOf(cd2, 9));
    try testing.expectEqual(@as(u16, 0), ot.classOf(cd2, 7));
}

// ------------------------------------------------------------ GSUB

fn single1(a: A, glyphs: []const u16, delta: i32) []const u8 {
    var t = T{};
    t.u16_(a, 1);
    t.link(a, cov(a, glyphs));
    t.u16_(a, delta);
    return t.done(a);
}

fn single2(a: A, glyphs: []const u16, subs: []const u16) []const u8 {
    var t = T{};
    t.u16_(a, 2);
    t.link(a, cov(a, glyphs));
    t.u16_(a, subs.len);
    for (subs) |s| t.u16_(a, s);
    return t.done(a);
}

test "GSUB 1 single substitution, both formats" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualSlices(u16, &.{ 31, 2, 33 }, try gsubOnly(a, &.{.{ .kind = 1, .subs = &.{single1(a, &.{ 1, 3 }, 30)} }}, "abc"));
    try testing.expectEqualSlices(u16, &.{ 1, 50, 3 }, try gsubOnly(a, &.{.{ .kind = 1, .subs = &.{single2(a, &.{2}, &.{50})} }}, "abc"));
}

test "GSUB 2 multiple and 3 alternate substitution" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seq = T{};
    seq.u16_(a, 3);
    for ([_]u16{ 40, 41, 42 }) |g| seq.u16_(a, g);
    var m = T{};
    m.u16_(a, 1);
    m.link(a, cov(a, &.{2}));
    m.u16_(a, 1);
    m.link(a, seq.done(a));
    const g = layout(a, &.{.{ .tag = ot.tag("ccmp"), .lookups = &.{0} }}, &.{.{ .kind = 2, .subs = &.{m.done(a)} }});
    const run = try shapeWith(a, g, null, null, "abc", .ltr);
    try testing.expectEqualSlices(u16, &.{ 1, 40, 41, 42, 3 }, gids(a, run));
    try testing.expectEqualSlices(u32, &.{ 0, 1, 1, 1, 2 }, clusters(a, run));
    // An empty sequence deletes the glyph.
    var empty = T{};
    empty.u16_(a, 0);
    var d = T{};
    d.u16_(a, 1);
    d.link(a, cov(a, &.{2}));
    d.u16_(a, 1);
    d.link(a, empty.done(a));
    try testing.expectEqualSlices(u16, &.{ 1, 3 }, try gsubOnly(a, &.{.{ .kind = 2, .subs = &.{d.done(a)} }}, "abc"));
    // Alternates: the feature value picks one (1-based).
    var set = T{};
    set.u16_(a, 2);
    set.u16_(a, 44);
    set.u16_(a, 45);
    var alt = T{};
    alt.u16_(a, 1);
    alt.link(a, cov(a, &.{1}));
    alt.u16_(a, 1);
    alt.link(a, set.done(a));
    const ga = layout(a, &.{.{ .tag = ot.tag("salt"), .lookups = &.{0} }}, &.{.{ .kind = 3, .subs = &.{alt.done(a)} }});
    const f = try shape.font.Font.parse(sfnt(a, &.{ .{ .tag = "GSUB", .data = ga }, .{ .tag = "GDEF", .data = gdef(a, &std_gdef_classes, &.{}, &.{}) } }));
    const r2 = try shape.shape(a, &f, .{ .script = .latin, .direction = .ltr, .features = &.{.{ .tag = ot.tag("salt"), .value = 2 }} }, "ab");
    try testing.expectEqualSlices(u16, &.{ 45, 2 }, gids(a, r2));
    const r0 = try shape.shape(a, &f, .{ .script = .latin, .direction = .ltr }, "ab");
    try testing.expectEqualSlices(u16, &.{ 1, 2 }, gids(a, r0)); // salt is not on by default
}

fn ligSubst(a: A, first: u16, ligs: []const struct { comps: []const u16, lig: u16 }) []const u8 {
    var set = T{};
    set.u16_(a, ligs.len);
    for (ligs) |l| {
        var lt = T{};
        lt.u16_(a, l.lig);
        lt.u16_(a, l.comps.len + 1);
        for (l.comps) |c| lt.u16_(a, c);
        set.link(a, lt.done(a));
    }
    var t = T{};
    t.u16_(a, 1);
    t.link(a, cov(a, &.{first}));
    t.u16_(a, 1);
    t.link(a, set.done(a));
    return t.done(a);
}

test "GSUB 4 ligatures: first match wins, marks skipped and remembered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // f + f + i → 40, f + f → 41 ('f' = 6, 'i' = 9).
    const lig = ligSubst(a, 6, &.{ .{ .comps = &.{ 6, 9 }, .lig = 40 }, .{ .comps = &.{6}, .lig = 41 } });
    const g = layout(a, &.{.{ .tag = ot.tag("liga"), .lookups = &.{0} }}, &.{.{ .kind = 4, .flag = 0x08, .subs = &.{lig} }});
    var run = try shapeWith(a, g, null, null, "office", .ltr);
    try testing.expectEqualSlices(u16, &.{ 15, 40, 3, 5 }, gids(a, run));
    try testing.expectEqualSlices(u32, &.{ 0, 1, 4, 5 }, clusters(a, run));
    run = try shapeWith(a, g, null, null, "offa", .ltr);
    try testing.expectEqualSlices(u16, &.{ 15, 41, 1 }, gids(a, run));
    // IgnoreMarks: f + U+0300 + f ligates, the mark follows the ligature.
    run = try shapeWith(a, g, null, null, "f\u{300}f", .ltr);
    try testing.expectEqualSlices(u16, &.{ 41, 27 }, gids(a, run));
    try testing.expectEqualSlices(u32, &.{ 0, 0 }, clusters(a, run));
    // Without the flag the mark blocks the match.
    const g2 = layout(a, &.{.{ .tag = ot.tag("liga"), .lookups = &.{0} }}, &.{.{ .kind = 4, .subs = &.{lig} }});
    run = try shapeWith(a, g2, null, null, "f\u{300}f", .ltr);
    try testing.expectEqualSlices(u16, &.{ 6, 27, 6 }, gids(a, run));
    // A ZWNJ blocks a ligature; a ZWJ does not.
    run = try shapeWith(a, g, null, null, "f\u{200c}f", .ltr);
    try testing.expectEqual(@as(usize, 3), run.len);
    run = try shapeWith(a, g, null, null, "f\u{200d}f", .ltr);
    try testing.expectEqual(@as(u16, 41), run[0].glyph_id);
}

/// A nested-lookup record list.
fn recs(t: *T, a: A, r: []const [2]u16) void {
    for (r) |x| {
        t.u16_(a, x[0]);
        t.u16_(a, x[1]);
    }
}

test "GSUB 5 context, formats 1, 2 and 3" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const to_x = single1(a, &.{ 1, 2, 3 }, 23); // a→x, b→y, c→z
    // Format 1: "a b" → a's lookup at index 1.
    var rule = T{};
    rule.u16_(a, 2);
    rule.u16_(a, 1);
    rule.u16_(a, 2);
    recs(&rule, a, &.{.{ 1, 1 }});
    var rs = T{};
    rs.u16_(a, 1);
    rs.link(a, rule.done(a));
    var c1 = T{};
    c1.u16_(a, 1);
    c1.link(a, cov(a, &.{1}));
    c1.u16_(a, 1);
    c1.link(a, rs.done(a));
    try testing.expectEqualSlices(u16, &.{ 1, 25, 3, 1, 3 }, try gsubOnly(a, &.{ .{ .kind = 5, .subs = &.{c1.done(a)} }, .{ .kind = 1, .subs = &.{to_x} } }, "abcac"));
    // Format 2: classes (a,b)=1, c=2; rule "1 2" → the first glyph.
    var r2 = T{};
    r2.u16_(a, 2);
    r2.u16_(a, 1);
    r2.u16_(a, 2);
    recs(&r2, a, &.{.{ 0, 1 }});
    var crs = T{};
    crs.u16_(a, 1);
    crs.link(a, r2.done(a));
    var c2 = T{};
    c2.u16_(a, 2);
    c2.link(a, cov(a, &.{ 1, 2 }));
    c2.link(a, classDef(a, &.{ .{ 1, 2, 1 }, .{ 3, 3, 2 } }));
    c2.u16_(a, 2);
    c2.u16_(a, 0); // class 0: no rules
    c2.link(a, crs.done(a));
    try testing.expectEqualSlices(u16, &.{ 1, 25, 3, 24, 3 }, try gsubOnly(a, &.{ .{ .kind = 5, .subs = &.{c2.done(a)} }, .{ .kind = 1, .subs = &.{to_x} } }, "abcac"));
    // Format 3: coverages [a][c] → both glyphs.
    var c3 = T{};
    c3.u16_(a, 3);
    c3.u16_(a, 2);
    c3.u16_(a, 2);
    c3.link(a, cov(a, &.{1}));
    c3.link(a, cov(a, &.{3}));
    recs(&c3, a, &.{ .{ 0, 1 }, .{ 1, 1 } });
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3, 24, 26 }, try gsubOnly(a, &.{ .{ .kind = 5, .subs = &.{c3.done(a)} }, .{ .kind = 1, .subs = &.{to_x} } }, "abcac"));
}

test "GSUB 6 chaining context, formats 1, 2 and 3, with a nested ligature and multiple" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const to_x = single1(a, &.{ 1, 2, 3, 4 }, 23);
    // Format 1: backtrack a, input b, lookahead c → b.
    var rule = T{};
    rule.u16_(a, 1);
    rule.u16_(a, 1);
    rule.u16_(a, 1);
    rule.u16_(a, 1);
    rule.u16_(a, 3);
    rule.u16_(a, 1);
    recs(&rule, a, &.{.{ 0, 1 }});
    var rs = T{};
    rs.u16_(a, 1);
    rs.link(a, rule.done(a));
    var c1 = T{};
    c1.u16_(a, 1);
    c1.link(a, cov(a, &.{2}));
    c1.u16_(a, 1);
    c1.link(a, rs.done(a));
    try testing.expectEqualSlices(u16, &.{ 1, 25, 3, 2, 3 }, try gsubOnly(a, &.{ .{ .kind = 6, .subs = &.{c1.done(a)} }, .{ .kind = 1, .subs = &.{to_x} } }, "abcbc"));
    // Format 2: backtrack class 1 (a), input class 1 (b), lookahead none.
    var r2 = T{};
    r2.u16_(a, 1);
    r2.u16_(a, 1);
    r2.u16_(a, 1);
    r2.u16_(a, 0);
    r2.u16_(a, 1);
    recs(&r2, a, &.{.{ 0, 1 }});
    var crs = T{};
    crs.u16_(a, 1);
    crs.link(a, r2.done(a));
    var c2 = T{};
    c2.u16_(a, 2);
    c2.link(a, cov(a, &.{2}));
    c2.link(a, classDef(a, &.{.{ 1, 1, 1 }}));
    c2.link(a, classDef(a, &.{.{ 2, 2, 1 }}));
    c2.link(a, classDef(a, &.{}));
    c2.u16_(a, 2);
    c2.u16_(a, 0);
    c2.link(a, crs.done(a));
    try testing.expectEqualSlices(u16, &.{ 1, 25, 3, 2 }, try gsubOnly(a, &.{ .{ .kind = 6, .subs = &.{c2.done(a)} }, .{ .kind = 1, .subs = &.{to_x} } }, "abcb"));
    // Format 3: input [a][b] lookahead [c]: ligate a+b (lookup 1), then
    // the glyph after the ligature (formerly c, now index 1) → multiple.
    var seq = T{};
    seq.u16_(a, 2);
    seq.u16_(a, 50);
    seq.u16_(a, 51);
    var mult = T{};
    mult.u16_(a, 1);
    mult.link(a, cov(a, &.{3}));
    mult.u16_(a, 1);
    mult.link(a, seq.done(a));
    var c3 = T{};
    c3.u16_(a, 3);
    c3.u16_(a, 0);
    c3.u16_(a, 3);
    c3.link(a, cov(a, &.{1}));
    c3.link(a, cov(a, &.{2}));
    c3.link(a, cov(a, &.{3}));
    c3.u16_(a, 0);
    c3.u16_(a, 2);
    recs(&c3, a, &.{ .{ 0, 1 }, .{ 1, 2 } });
    const lk = [_]LookupDef{ .{ .kind = 6, .subs = &.{c3.done(a)} }, .{ .kind = 4, .subs = &.{ligSubst(a, 1, &.{.{ .comps = &.{2}, .lig = 42 }})} }, .{ .kind = 2, .subs = &.{mult.done(a)} } };
    try testing.expectEqualSlices(u16, &.{ 42, 50, 51, 4 }, try gsubOnly(a, &lk, "abcd"));
}

test "GSUB 7 extension and 8 reverse chaining" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ext = T{};
    ext.u16_(a, 1);
    ext.u16_(a, 1);
    ext.link32(a, single1(a, &.{1}, 29));
    try testing.expectEqualSlices(u16, &.{ 30, 2 }, try gsubOnly(a, &.{.{ .kind = 7, .subs = &.{ext.done(a)} }}, "ab"));
    // Reverse: b → x when followed by b-or-x; run from the end, each
    // decision sees the already-replaced glyph after it.
    var r = T{};
    r.u16_(a, 1);
    r.link(a, cov(a, &.{2}));
    r.u16_(a, 0);
    r.u16_(a, 1);
    r.link(a, cov(a, &.{ 2, 24 }));
    r.u16_(a, 1);
    r.u16_(a, 24);
    try testing.expectEqualSlices(u16, &.{ 24, 24, 2, 3 }, try gsubOnly(a, &.{.{ .kind = 8, .subs = &.{r.done(a)} }}, "bbbc"));
}

test "lookup flags: mark filtering set and mark attachment type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a + b ligate across marks; only marks in set 0 (U+0300) or of
    // attachment class 1 (U+0301) are skipped.
    const gd = gdef(a, &std_gdef_classes, &.{ .{ 28, 28, 1 }, .{ 29, 29, 2 } }, &.{&.{27}});
    const lig = ligSubst(a, 1, &.{.{ .comps = &.{2}, .lig = 42 }});
    for ([_]struct { flag: u16, text: []const u8, ligated: bool }{
        .{ .flag = 0x10, .text = "a\u{300}b", .ligated = false }, // set members are kept, so they block
        .{ .flag = 0x10, .text = "a\u{301}b", .ligated = true }, // non-members skipped
        .{ .flag = 0x100, .text = "a\u{301}b", .ligated = false }, // class 1 kept
        .{ .flag = 0x100, .text = "a\u{302}b", .ligated = true },
    }) |case| {
        const g = layout(a, &.{.{ .tag = ot.tag("liga"), .lookups = &.{0} }}, &.{.{ .kind = 4, .flag = case.flag, .mark_set = 0, .subs = &.{lig} }});
        const run = try shapeWith(a, g, null, gd, case.text, .ltr);
        try testing.expectEqual(case.ligated, run[0].glyph_id == 42);
    }
}

// ------------------------------------------------------------ GPOS

fn anchorT(a: A, x: i16, y: i16) []const u8 {
    var t = T{};
    t.u16_(a, 1);
    t.u16_(a, x);
    t.u16_(a, y);
    return t.done(a);
}

fn gposOnly(a: A, ftag: u32, lookups: []const LookupDef, text: []const u8, dir: shape.Direction) ![]shape.Glyph {
    var idx: [8]u16 = undefined;
    for (0..lookups.len) |i| idx[i] = @intCast(i);
    const g = layout(a, &.{.{ .tag = ftag, .lookups = idx[0..1] }}, lookups);
    return shapeWith(a, null, g, null, text, dir);
}

test "GPOS 1 single and 2 pair adjustment (both formats)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = T{};
    s.u16_(a, 1);
    s.link(a, cov(a, &.{1}));
    s.u16_(a, 0x5); // x placement + x advance
    s.u16_(a, 10);
    s.u16_(a, -50);
    var run = try gposOnly(a, ot.tag("kern"), &.{.{ .kind = 1, .subs = &.{s.done(a)} }}, "ab", .ltr);
    try testing.expectEqual(@as(i32, 10), run[0].x_offset);
    try testing.expectEqual(@as(i32, 450), run[0].x_advance);
    // Pair format 1: a,v kerned by -80.
    var ps = T{};
    ps.u16_(a, 1);
    ps.u16_(a, 22);
    ps.u16_(a, -80);
    var p1 = T{};
    p1.u16_(a, 1);
    p1.link(a, cov(a, &.{1}));
    p1.u16_(a, 4);
    p1.u16_(a, 0);
    p1.u16_(a, 1);
    p1.link(a, ps.done(a));
    run = try gposOnly(a, ot.tag("kern"), &.{.{ .kind = 2, .subs = &.{p1.done(a)} }}, "ava", .ltr);
    try testing.expectEqual(@as(i32, 420), run[0].x_advance);
    try testing.expectEqual(@as(i32, 500), run[1].x_advance);
    // Pair format 2: class 1 = {a}, class2 1 = {v,w}: -30 on the first,
    // +5 placement on the second.
    var p2 = T{};
    p2.u16_(a, 2);
    p2.link(a, cov(a, &.{1}));
    p2.u16_(a, 4);
    p2.u16_(a, 1);
    p2.link(a, classDef(a, &.{.{ 1, 1, 1 }}));
    p2.link(a, classDef(a, &.{.{ 22, 23, 1 }}));
    p2.u16_(a, 2);
    p2.u16_(a, 2);
    for ([_]i16{ 0, 0, 0, 0, 0, 0, -30, 5 }) |v| p2.u16_(a, v);
    run = try gposOnly(a, ot.tag("kern"), &.{.{ .kind = 2, .subs = &.{p2.done(a)} }}, "aw", .ltr);
    try testing.expectEqual(@as(i32, 470), run[0].x_advance);
    try testing.expectEqual(@as(i32, 5), run[1].x_offset);
}

test "GPOS 3 cursive attachment, left to right and right to left" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Every letter: entry (0, 100), exit (400, 0).
    var t = T{};
    t.u16_(a, 1);
    t.link(a, cov(a, &.{ 1, 2, 3 }));
    t.u16_(a, 3);
    for (0..3) |_| {
        t.link(a, anchorT(a, 0, 100));
        t.link(a, anchorT(a, 400, 0));
    }
    const sub = t.done(a);
    var run = try gposOnly(a, ot.tag("curs"), &.{.{ .kind = 3, .subs = &.{sub} }}, "abc", .ltr);
    try testing.expectEqual(@as(i32, 400), run[0].x_advance);
    try testing.expectEqual(@as(i32, 400), run[1].x_advance);
    // Without RIGHT_TO_LEFT the later glyph hangs off the earlier: each
    // is raised by entry - exit relative to the one before.
    try testing.expectEqual(@as(i32, -100), run[1].y_offset);
    try testing.expectEqual(@as(i32, -200), run[2].y_offset);
    run = try gposOnly(a, ot.tag("curs"), &.{.{ .kind = 3, .flag = 1, .subs = &.{sub} }}, "abc", .rtl);
    // Visual order: c b a. With RIGHT_TO_LEFT the earlier glyph hangs
    // off the later one; the last glyph stays on the baseline.
    try testing.expectEqual(@as(i32, 0), run[0].y_offset);
    try testing.expectEqual(@as(i32, 100), run[1].y_offset);
    try testing.expectEqual(@as(i32, 200), run[2].y_offset);
}

fn markArray(a: A, marks: []const struct { class: u16, x: i16, y: i16 }) []const u8 {
    var t = T{};
    t.u16_(a, marks.len);
    for (marks) |m| {
        t.u16_(a, m.class);
        t.link(a, anchorT(a, m.x, m.y));
    }
    return t.done(a);
}

test "GPOS 4 mark-to-base, 5 mark-to-ligature, 6 mark-to-mark" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // U+0300 (27) class 0 anchored at (50, 0); bases a..c anchor (250, 700).
    var ba = T{};
    ba.u16_(a, 3);
    for (0..3) |_| ba.link(a, anchorT(a, 250, 700));
    var mb = T{};
    mb.u16_(a, 1);
    mb.link(a, cov(a, &.{27}));
    mb.link(a, cov(a, &.{ 1, 2, 3 }));
    mb.u16_(a, 1);
    mb.link(a, markArray(a, &.{.{ .class = 0, .x = 50, .y = 0 }}));
    mb.link(a, ba.done(a));
    var run = try gposOnly(a, ot.tag("mark"), &.{.{ .kind = 4, .subs = &.{mb.done(a)} }}, "b\u{300}", .ltr);
    // The mark's pen is after b (500): 250 - 50 - 500.
    try testing.expectEqual(@as(i32, -300), run[1].x_offset);
    try testing.expectEqual(@as(i32, 700), run[1].y_offset);
    try testing.expectEqual(@as(i32, 0), run[1].x_advance);
    // Right to left: the mark is drawn before (left of) its base.
    run = try gposOnly(a, ot.tag("mark"), &.{.{ .kind = 4, .subs = &.{mb.done(a)} }}, "b\u{300}", .rtl);
    try testing.expectEqual(@as(u16, 27), run[0].glyph_id);
    try testing.expectEqual(@as(i32, 200), run[0].x_offset);

    // Mark-to-ligature: f+f → 41 (a two-component ligature), a mark
    // typed after each f lands on that component's anchor.
    const lig = ligSubst(a, 6, &.{.{ .comps = &.{6}, .lig = 41 }});
    var comp = T{};
    comp.u16_(a, 2);
    comp.link(a, anchorT(a, 100, 600));
    comp.link(a, anchorT(a, 400, 600));
    var la = T{};
    la.u16_(a, 1);
    la.link(a, comp.done(a));
    var ml = T{};
    ml.u16_(a, 1);
    ml.link(a, cov(a, &.{27}));
    ml.link(a, cov(a, &.{41}));
    ml.u16_(a, 1);
    ml.link(a, markArray(a, &.{.{ .class = 0, .x = 0, .y = 0 }}));
    ml.link(a, la.done(a));
    const gsub = layout(a, &.{.{ .tag = ot.tag("liga"), .lookups = &.{0} }}, &.{.{ .kind = 4, .flag = 0x08, .subs = &.{lig} }});
    const gpos = layout(a, &.{.{ .tag = ot.tag("mark"), .lookups = &.{0} }}, &.{.{ .kind = 5, .subs = &.{ml.done(a)} }});
    run = try shapeWith(a, gsub, gpos, null, "f\u{300}f\u{300}", .ltr);
    try testing.expectEqualSlices(u16, &.{ 41, 27, 27 }, gids(a, run));
    try testing.expectEqual(@as(i32, 100 - 500), run[1].x_offset);
    try testing.expectEqual(@as(i32, 400 - 500), run[2].x_offset);

    // Mark-to-mark: U+0301 (28) stacks on U+0300 at (50, 300).
    var m2 = T{};
    m2.u16_(a, 1);
    m2.link(a, anchorT(a, 50, 300));
    var mm = T{};
    mm.u16_(a, 1);
    mm.link(a, cov(a, &.{28}));
    mm.link(a, cov(a, &.{27}));
    mm.u16_(a, 1);
    mm.link(a, markArray(a, &.{.{ .class = 0, .x = 50, .y = 0 }}));
    mm.link(a, m2.done(a));
    const gp = layout(a, &.{.{ .tag = ot.tag("mark"), .lookups = &.{ 0, 1 } }}, &.{ .{ .kind = 4, .subs = &.{mb.done(a)} }, .{ .kind = 6, .subs = &.{mm.done(a)} } });
    run = try shapeWith(a, null, gp, null, "b\u{300}\u{301}", .ltr);
    try testing.expectEqual(@as(i32, -300), run[2].x_offset);
    try testing.expectEqual(@as(i32, 1000), run[2].y_offset);
}

test "GPOS 7/8 contextual positioning and 9 extension" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = T{};
    s.u16_(a, 1);
    s.link(a, cov(a, &.{ 1, 2 }));
    s.u16_(a, 0x4);
    s.u16_(a, -100);
    // Chain format 3: input [b] after backtrack [a] → lookup 1 (via ext).
    var c = T{};
    c.u16_(a, 3);
    c.u16_(a, 1);
    c.link(a, cov(a, &.{1}));
    c.u16_(a, 1);
    c.link(a, cov(a, &.{2}));
    c.u16_(a, 0);
    c.u16_(a, 1);
    recs(&c, a, &.{.{ 0, 1 }});
    var ext = T{};
    ext.u16_(a, 1);
    ext.u16_(a, 1);
    ext.link32(a, s.done(a));
    const run = try gposOnly(a, ot.tag("kern"), &.{ .{ .kind = 8, .subs = &.{c.done(a)} }, .{ .kind = 9, .subs = &.{ext.done(a)} } }, "abb", .ltr);
    try testing.expectEqual(@as(i32, 500), run[0].x_advance);
    try testing.expectEqual(@as(i32, 400), run[1].x_advance);
    try testing.expectEqual(@as(i32, 500), run[2].x_advance);
}

// ------------------------------------------------------------ hostile tables

test "self-referencing and deeply nested lookups end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A context lookup whose rule applies itself at the same position.
    var c3 = T{};
    c3.u16_(a, 3);
    c3.u16_(a, 1);
    c3.u16_(a, 1);
    c3.link(a, cov(a, &.{1}));
    recs(&c3, a, &.{.{ 0, 0 }});
    const run = try gsubOnly(a, &.{.{ .kind = 5, .subs = &.{c3.done(a)} }}, "aaaa");
    try testing.expectEqual(@as(usize, 4), run.len);
    // A multiple substitution that feeds itself: bounded growth.
    var seq = T{};
    seq.u16_(a, 3);
    for (0..3) |_| seq.u16_(a, 1);
    var m = T{};
    m.u16_(a, 1);
    m.link(a, cov(a, &.{1}));
    m.u16_(a, 1);
    m.link(a, seq.done(a));
    var cc = T{};
    cc.u16_(a, 3);
    cc.u16_(a, 1);
    cc.u16_(a, 3);
    cc.link(a, cov(a, &.{1}));
    recs(&cc, a, &.{ .{ 0, 1 }, .{ 0, 0 }, .{ 1, 0 } });
    const run2 = try gsubOnly(a, &.{ .{ .kind = 5, .subs = &.{cc.done(a)} }, .{ .kind = 2, .subs = &.{m.done(a)} } }, "aa");
    try testing.expect(run2.len <= @max(2 * shape.max_growth + 16, 32));
}

/// Shape a few strings with `data` (any outcome but a crash is fine).
fn survive(a: A, data: []const u8, script: shape.Script, dir: shape.Direction, texts: []const []const u8) void {
    const f = shape.font.Font.parse(data) catch return;
    for (texts) |t| {
        const r = shape.shape(a, &f, .{ .script = script, .direction = dir }, t) catch continue;
        a.free(r);
    }
}

test "truncated and corrupted layout tables fail lookups, never read out of bounds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Synthetic: every table above, truncated at each length.
    const lig = ligSubst(a, 6, &.{.{ .comps = &.{ 6, 9 }, .lig = 40 }});
    const g = layout(a, &.{.{ .tag = ot.tag("liga"), .lookups = &.{0} }}, &.{.{ .kind = 4, .flag = 0x08, .subs = &.{lig} }});
    for (0..g.len) |n| _ = try shapeWith(a, g[0..n], null, null, "office", .ltr);
    // Real fonts: random bytes of GSUB/GPOS/GDEF overwritten.
    const io = testing.io;
    const fonts = [_]struct { path: []const u8, script: shape.Script, dir: shape.Direction, texts: []const []const u8 }{
        .{ .path = "/usr/share/fonts/noto/NotoSans-Regular.ttf", .script = .latin, .dir = .ltr, .texts = &.{ "office affine", "Ṏ̈ ệ", "AVATAR" } },
        .{ .path = "/usr/share/fonts/noto/NotoSansArabic-Regular.ttf", .script = .arabic, .dir = .rtl, .texts = &.{ "السلام عليكم", "لا إله", "مُحَمَّدٌ" } },
        .{ .path = "/usr/share/fonts/noto/NotoSansDevanagari-Regular.ttf", .script = .devanagari, .dir = .ltr, .texts = &.{ "क्षत्रिय", "र्कि", "हिन्दी" } },
        .{ .path = "/usr/share/fonts/noto/NotoSansMyanmar-Regular.ttf", .script = .myanmar, .dir = .ltr, .texts = &.{ "မြန်မာ", "ကင်္ဂ" } },
    };
    var prng = std.Random.DefaultPrng.init(0x5ba9e);
    const rnd = prng.random();
    var ran: usize = 0;
    for (fonts) |fd| {
        const orig = std.Io.Dir.cwd().readFileAlloc(io, fd.path, a, .limited(16 << 20)) catch {
            std.debug.print("shape: fuzz: {s} not installed; skipped\n", .{fd.path});
            continue;
        };
        const f = try shape.font.Font.parse(orig);
        const buf = try a.dupe(u8, orig);
        for ([_][]const u8{ "GSUB", "GPOS", "GDEF" }) |tname| {
            const t = f.table(std.mem.readInt(u32, tname[0..4], .big));
            if (t.len == 0) continue;
            const start = @intFromPtr(t.ptr) - @intFromPtr(orig.ptr);
            for (0..40) |_| {
                @memcpy(buf, orig);
                // A burst of corrupted bytes, biased to the headers and offsets.
                const n = 1 + rnd.uintLessThan(usize, 24);
                for (0..n) |_| {
                    const at = start + if (rnd.boolean()) rnd.uintLessThan(usize, @min(t.len, 512)) else rnd.uintLessThan(usize, t.len);
                    buf[at] = rnd.int(u8);
                }
                survive(a, buf, fd.script, fd.dir, fd.texts);
                ran += 1;
            }
        }
        // Each table's directory length cut short (to a random fraction).
        const nt = std.mem.readInt(u16, orig[4..6], .big);
        for (0..nt) |i| {
            const rec = 12 + i * 16;
            const tg = orig[rec .. rec + 4];
            if (!std.mem.eql(u8, tg, "GSUB") and !std.mem.eql(u8, tg, "GPOS") and !std.mem.eql(u8, tg, "GDEF")) continue;
            const len = std.mem.readInt(u32, orig[rec + 12 ..][0..4], .big);
            for (0..8) |_| {
                @memcpy(buf, orig);
                std.mem.writeInt(u32, buf[rec + 12 ..][0..4], rnd.uintLessThan(u32, len), .big);
                survive(a, buf, fd.script, fd.dir, fd.texts);
                ran += 1;
            }
        }
    }
    std.debug.print("shape: fuzz: {d} corrupted fonts shaped\n", .{ran});
}
