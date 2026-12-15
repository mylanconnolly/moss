//! The shaping corpus comparison: every run of testdata/runs.txt shaped
//! with this library and compared with the hb-shape output checked in
//! under testdata/expect/ (tools/shape-expect.sh). Used by the unit test
//! (which holds each run to its recorded agreement, testdata/baseline.txt)
//! and by `zig build shapediff` (which prints what differs).

const std = @import("std");
const shape = @import("../shape.zig");

pub const dir = "lib/shape/testdata";

pub const RunResult = struct {
    name: []const u8,
    total: usize = 0,
    exact: usize = 0, // glyphs, clusters and positions all agree
    glyphs: usize = 0, // glyph ids and clusters agree
    skipped: bool = false,
    font_path: []const u8 = "",
};

/// Format a run the way `hb-shape --no-glyph-names --utf8-clusters` does.
pub fn format(a: std.mem.Allocator, run: []const shape.Glyph, with_pos: bool) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '[');
    for (run, 0..) |g, i| {
        if (i > 0) try o.append(a, '|');
        try o.print(a, "{d}={d}", .{ g.glyph_id, g.cluster });
        if (!with_pos) continue;
        if (g.x_offset != 0 or g.y_offset != 0) try o.print(a, "@{d},{d}", .{ g.x_offset, g.y_offset });
        try o.print(a, "+{d}", .{g.x_advance});
        if (g.y_advance != 0) try o.print(a, ",{d}", .{g.y_advance});
    }
    try o.append(a, ']');
    return o.toOwnedSlice(a);
}

/// The hb-shape output with positions removed.
pub fn stripPositions(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    var skipping = false;
    for (s) |c| {
        if (c == '@' or c == '+') skipping = true;
        if (c == '|' or c == ']') skipping = false;
        if (!skipping) try o.append(a, c);
    }
    return o.toOwnedSlice(a);
}

fn fontPath(fonts: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, fonts, '\n');
    while (lines.next()) |l| {
        if (l.len == 0 or l[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, l, " \t");
        const k = it.next() orelse continue;
        const p = it.next() orelse continue;
        if (std.mem.eql(u8, k, key)) return p;
    }
    return null;
}

pub const Verbose = struct {
    /// Print each differing line for runs whose name contains this.
    filter: ?[]const u8 = null,
    max_lines: usize = 1000,
};

/// Shape every run; `results` gets one entry per run.
pub fn runAll(a: std.mem.Allocator, io: std.Io, results: *std.ArrayList(RunResult), verbose: Verbose) !void {
    const cwd = std.Io.Dir.cwd();
    const runs = cwd.readFileAlloc(io, dir ++ "/runs.txt", a, .limited(1 << 20)) catch return error.SkipZigTest;
    const fonts = try cwd.readFileAlloc(io, dir ++ "/fonts.txt", a, .limited(1 << 20));
    var lines = std.mem.splitScalar(u8, runs, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const name = it.next() orelse continue;
        const key = it.next() orelse continue;
        const script = it.next() orelse continue;
        const dirn = it.next() orelse continue;
        _ = it.next() orelse continue; // corpus (the expect file has the text)
        const lang = it.next();
        var r = RunResult{ .name = name };
        const path = fontPath(fonts, key) orelse {
            r.skipped = true;
            try results.append(a, r);
            continue;
        };
        r.font_path = path;
        const data = cwd.readFileAlloc(io, path, a, .limited(64 << 20)) catch {
            r.skipped = true;
            try results.append(a, r);
            continue;
        };
        const expect_path = try std.fmt.allocPrint(a, "{s}/expect/{s}.txt", .{ dir, name });
        const expect = cwd.readFileAlloc(io, expect_path, a, .limited(16 << 20)) catch {
            r.skipped = true;
            try results.append(a, r);
            continue;
        };
        const f = try shape.font.Font.parse(data);
        var opts = shape.Options{
            .script = shape.Script.fromIso(script),
            .direction = if (std.mem.eql(u8, dirn, "rtl")) .rtl else .ltr,
        };
        if (lang) |l| {
            if (l.len >= 4) {
                var t: [4]u8 = l[0..4].*;
                for (&t) |*c| if (c.* == '_') {
                    c.* = ' ';
                };
                opts.language = std.mem.readInt(u32, &t, .big);
            }
        }
        const show = if (verbose.filter) |flt| std.mem.indexOf(u8, name, flt) != null else false;
        var printed: usize = 0;
        var el = std.mem.splitScalar(u8, expect, '\n');
        while (el.next()) |e| {
            if (e.len == 0 or e[0] == '#') continue;
            const tab = std.mem.indexOfScalar(u8, e, '\t') orelse continue;
            const text = e[0..tab];
            const want = std.mem.trimEnd(u8, e[tab + 1 ..], "\r");
            r.total += 1;
            const got = try shape.shape(a, &f, opts, text);
            defer a.free(got);
            const got_s = try format(a, got, true);
            if (std.mem.eql(u8, got_s, want)) {
                r.exact += 1;
                r.glyphs += 1;
                continue;
            }
            const got_g = try format(a, got, false);
            const want_g = try stripPositions(a, want);
            if (std.mem.eql(u8, got_g, want_g)) r.glyphs += 1;
            if (show and printed < verbose.max_lines) {
                printed += 1;
                std.debug.print("--- {s}: {s}\n    hb:  {s}\n    got: {s}\n", .{ name, text, want, got_s });
            }
        }
        try results.append(a, r);
    }
}

/// The recorded agreement per run (exact count), from testdata/baseline.txt.
pub fn baseline(a: std.mem.Allocator, io: std.Io, name: []const u8) !?usize {
    const b = std.Io.Dir.cwd().readFileAlloc(io, dir ++ "/baseline.txt", a, .limited(1 << 20)) catch return null;
    var lines = std.mem.splitScalar(u8, b, '\n');
    while (lines.next()) |l| {
        if (l.len == 0 or l[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, l, " \t");
        const n = it.next() orelse continue;
        const v = it.next() orelse continue;
        if (std.mem.eql(u8, n, name)) return std.fmt.parseInt(usize, v, 10) catch null;
    }
    return null;
}
