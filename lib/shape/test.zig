//! Shaper tests: the corpus comparison with hb-shape, hand-built
//! OpenType tables for each lookup type, and corrupted fonts.

const std = @import("std");
const shape = @import("../shape.zig");
const ot = shape.ot;
const corpus = @import("corpus.zig");
const testing = std.testing;

test "shape: corpus agrees with hb-shape (at least the recorded baseline)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var results: std.ArrayList(corpus.RunResult) = .empty;
    try corpus.runAll(a, testing.io, &results, .{});
    var failed = false;
    for (results.items) |r| {
        if (r.skipped) {
            std.debug.print("shape: {s}: font not installed; skipped\n", .{r.name});
            continue;
        }
        const want = try corpus.baseline(a, testing.io, r.name);
        std.debug.print("shape: {s} {d}/{d} runs agree ({d} glyphs+clusters)\n", .{ r.name, r.exact, r.total, r.glyphs });
        if (want) |w| if (r.exact < w) {
            std.debug.print("shape: {s} regressed: {d} < baseline {d}\n", .{ r.name, r.exact, w });
            failed = true;
        };
    }
    try testing.expect(!failed);
}

fn loadFont(a: std.mem.Allocator, path: []const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(32 << 20)) catch {
        std.debug.print("shape: {s} not installed; skipped\n", .{path});
        return null;
    };
}

test "shape: user features turn defaults off and ranges on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = loadFont(a, "/usr/share/fonts/noto/NotoSans-Regular.ttf") orelse return;
    const f = try shape.font.Font.parse(data);
    const on = try shape.shape(a, &f, .{ .script = .latin, .direction = .ltr }, "office");
    try testing.expectEqual(@as(usize, 4), on.len); // o, ffi, c, e
    const off = try shape.shape(a, &f, .{ .script = .latin, .direction = .ltr, .features = &.{.{ .tag = shape.tag("liga"), .value = 0 }} }, "office");
    try testing.expectEqual(@as(usize, 6), off.len);
    // Ligatures only in the second word, bytes [6, 12).
    const part = try shape.shape(a, &f, .{ .script = .latin, .direction = .ltr, .features = &.{
        .{ .tag = shape.tag("liga"), .value = 0 },
        .{ .tag = shape.tag("liga"), .value = 1, .start = 6, .end = 12 },
    } }, "officeoffice");
    try testing.expectEqual(@as(usize, 6 + 4), part.len);
}

test "shape: Hebrew points compose to presentation forms when the font has no GPOS" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = loadFont(a, "/usr/share/fonts/noto/NotoSansHebrew-Regular.ttf") orelse return;
    const orig = try shape.font.Font.parse(data);
    const shin_dot = orig.glyphIndex(0xFB2A);
    if (shin_dot == 0) return error.SkipZigTest;
    // With GPOS: shin and its dot stay apart (the dot is positioned).
    var run = try shape.shape(a, &orig, .{ .script = .hebrew, .direction = .rtl }, "שׁ");
    try testing.expectEqual(@as(usize, 2), run.len);
    // Hide GPOS (rename its directory entry): the composed form is used.
    const n = std.mem.readInt(u16, data[4..6], .big);
    for (0..n) |i| {
        const rec = 12 + i * 16;
        if (std.mem.eql(u8, data[rec .. rec + 4], "GPOS")) @memcpy(data[rec .. rec + 4], "XPOS");
    }
    const bare = try shape.font.Font.parse(data);
    run = try shape.shape(a, &bare, .{ .script = .hebrew, .direction = .rtl }, "שׁ");
    try testing.expectEqual(@as(usize, 1), run.len);
    try testing.expectEqual(shin_dot, run[0].glyph_id);
}

test "shape: a fixed buffer of scratchBound + resultBound is enough" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = loadFont(a, "/usr/share/fonts/noto/NotoNastaliqUrdu-Regular.ttf") orelse return;
    const f = try shape.font.Font.parse(data);
    for ([_][]const u8{ "پ", "پاکستان", "اردو " ** 40 }) |text| {
        const mem = try a.alloc(u8, shape.scratchBound(text.len) + shape.resultBound(text.len));
        var fba = std.heap.FixedBufferAllocator.init(mem);
        const run = try shape.shape(fba.allocator(), &f, .{ .script = .arabic, .direction = .rtl }, text);
        try testing.expect(run.len > 0);
    }
}

comptime {
    _ = @import("test_ot.zig");
}
