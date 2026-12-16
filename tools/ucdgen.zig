//! ucdgen: distill the Unicode Character Database (tools/testdata/ucd,
//! fetched by tools/fetch-ucd.sh) into lib/js/unicode.bin — the code
//! point tables the JavaScript engine reads: general categories,
//! scripts and script extensions, the binary properties ECMA-262
//! §22.2.2.9.7 names, ID_Start/ID_Continue, simple and full case
//! mappings and simple case folding. Every table is a sorted, merged
//! list of ranges; names include every alias PropertyValueAliases.txt
//! and PropertyAliases.txt give. `lib/js/unicode.zig` reads the blob.
//!
//! Blob layout (little endian): "UCD1", a u32 entry count, then the
//! directory of entries sorted by name — 32 bytes of name (NUL padded),
//! u32 offset from the blob's start, u32 count — then the tables: a
//! range table is count × (u32 lo, u32 hi); a pair table ("fold",
//! "upper", "lower") is count × (u32 from, u32 to); a full-mapping
//! table ("upper_full", "lower_full") is count × (u32 from, u32 n,
//! 3 × u32 to); a string table ("<property>/s": the sequences of a
//! property of strings, beside "<property>/r" for its single code
//! points) is count u32 words of (u32 n, n × u32 code point) records.
const std = @import("std");

var io: std.Io = undefined;

const Range = struct { lo: u32, hi: u32 };

const Table = struct {
    name: []const u8,
    kind: enum { ranges, pairs, full, strings },
    ranges: std.ArrayList(Range) = .empty,
    full: std.ArrayList([5]u32) = .empty,
    strings: std.ArrayList([]const u32) = .empty,
};

const Gen = struct {
    gpa: std.mem.Allocator,
    dir: []const u8,
    tables: std.StringArrayHashMapUnmanaged(*Table) = .empty,

    fn table(g: *Gen, name: []const u8, kind: @TypeOf(@as(Table, undefined).kind)) !*Table {
        if (g.tables.get(name)) |t| return t;
        const t = try g.gpa.create(Table);
        t.* = .{ .name = try g.gpa.dupe(u8, name), .kind = kind };
        try g.tables.put(g.gpa, t.name, t);
        return t;
    }

    fn add(g: *Gen, name: []const u8, lo: u32, hi: u32) !void {
        const t = try g.table(name, .ranges);
        try t.ranges.append(g.gpa, .{ .lo = lo, .hi = hi });
    }

    fn read(g: *Gen, sub: []const u8) ![]u8 {
        const path = try std.fmt.allocPrint(g.gpa, "{s}/{s}", .{ g.dir, sub });
        return std.Io.Dir.cwd().readFileAlloc(io, path, g.gpa, .limited(64 << 20));
    }

    /// The `XXXX` or `XXXX..YYYY` at the start of a field.
    fn parseRange(field: []const u8) ?Range {
        const f = std.mem.trim(u8, field, " \t");
        if (std.mem.indexOf(u8, f, "..")) |i| {
            const lo = std.fmt.parseInt(u32, f[0..i], 16) catch return null;
            const hi = std.fmt.parseInt(u32, f[i + 2 ..], 16) catch return null;
            return .{ .lo = lo, .hi = hi };
        }
        const v = std.fmt.parseInt(u32, f, 16) catch return null;
        return .{ .lo = v, .hi = v };
    }

    /// An emoji sequence file ("code points ; property ; ..."): a single
    /// code point or range joins the property's "/r" table, a sequence
    /// its "/s" table; RGI_Emoji unites them all (UTS #51).
    fn eachSequence(g: *Gen, sub: []const u8) !void {
        const text = try g.read(sub);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var it = std.mem.splitScalar(u8, line, ';');
            const cps_field = std.mem.trim(u8, it.next() orelse continue, " \t\r");
            const prop = std.mem.trim(u8, it.next() orelse continue, " \t\r");
            if (cps_field.len == 0 or prop.len == 0) continue;
            const targets = [_][]const u8{ prop, "RGI_Emoji" };
            if (parseRange(cps_field)) |r| {
                for (targets) |t| try g.add(try std.fmt.allocPrint(g.gpa, "{s}/r", .{t}), r.lo, r.hi);
                continue;
            }
            var cps: std.ArrayList(u32) = .empty;
            var words = std.mem.tokenizeAny(u8, cps_field, " \t");
            while (words.next()) |w| try cps.append(g.gpa, try std.fmt.parseInt(u32, w, 16));
            for (targets) |t| {
                const tab = try g.table(try std.fmt.allocPrint(g.gpa, "{s}/s", .{t}), .strings);
                try tab.strings.append(g.gpa, cps.items);
            }
        }
    }

    /// Lines of "range ; value [; ...] # comment" → callback(range, fields).
    fn eachLine(g: *Gen, sub: []const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), Range, []const []const u8) anyerror!void) !void {
        const text = try g.read(sub);
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
            var fields: [8][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, line, ';');
            while (it.next()) |fld| : (n += 1) {
                if (n == fields.len) break;
                fields[n] = std.mem.trim(u8, fld, " \t\r");
            }
            if (n < 2) continue;
            const r = parseRange(fields[0]) orelse continue;
            try f(ctx, r, fields[1..n]);
        }
    }
};

fn addProp(g: *Gen, r: Range, fields: []const []const u8) !void {
    // Only the plain "range ; Property" lines; valued ones (InCB=...) are skipped.
    if (fields.len != 1) return;
    try g.add(fields[0], r.lo, r.hi);
}

fn addGc(g: *Gen, r: Range, fields: []const []const u8) !void {
    const name = try std.fmt.allocPrint(g.gpa, "gc={s}", .{fields[0]});
    try g.add(name, r.lo, r.hi);
}

fn addScript(g: *Gen, r: Range, fields: []const []const u8) !void {
    const name = try std.fmt.allocPrint(g.gpa, "sc={s}", .{fields[0]});
    try g.add(name, r.lo, r.hi);
}

const Scx = struct { g: *Gen, explicit: std.ArrayList(Range) = .empty };

fn addScx(s: *Scx, r: Range, fields: []const []const u8) !void {
    var it = std.mem.splitScalar(u8, fields[0], ' ');
    while (it.next()) |short| {
        if (short.len == 0) continue;
        const name = try std.fmt.allocPrint(s.g.gpa, "scx={s}", .{short});
        try s.g.add(name, r.lo, r.hi);
    }
    try s.explicit.append(s.g.gpa, r);
}

fn lessRange(_: void, a: Range, b: Range) bool {
    return a.lo < b.lo;
}

fn mergeInto(gpa: std.mem.Allocator, list: *std.ArrayList(Range)) !void {
    std.mem.sort(Range, list.items, {}, lessRange);
    var w: usize = 0;
    for (list.items) |r| {
        if (w > 0 and r.lo <= list.items[w - 1].hi + 1) {
            if (r.hi > list.items[w - 1].hi) list.items[w - 1].hi = r.hi;
        } else {
            list.items[w] = r;
            w += 1;
        }
    }
    list.shrinkRetainingCapacity(w);
    _ = gpa;
}

/// The properties of strings (§22.2.2.9.7, table 68): the emoji
/// sequence sets of UTS #51, and their union.
const string_props = [_][]const u8{ "Basic_Emoji", "Emoji_Keycap_Sequence", "RGI_Emoji_Modifier_Sequence", "RGI_Emoji_Flag_Sequence", "RGI_Emoji_Tag_Sequence", "RGI_Emoji_ZWJ_Sequence", "RGI_Emoji" };

/// The binary properties ECMA-262 lets `\p{}` name (table 67), by their
/// canonical names as the UCD files spell them.
const binary_props = [_][]const u8{
    "ASCII_Hex_Digit",         "Alphabetic",                   "Bidi_Control",            "Bidi_Mirrored",                "Case_Ignorable",          "Cased",
    "Changes_When_Casefolded", "Changes_When_Casemapped",      "Changes_When_Lowercased", "Changes_When_NFKC_Casefolded", "Changes_When_Titlecased", "Changes_When_Uppercased",
    "Dash",                    "Default_Ignorable_Code_Point", "Deprecated",              "Diacritic",                    "Emoji",                   "Emoji_Component",
    "Emoji_Modifier",          "Emoji_Modifier_Base",          "Emoji_Presentation",      "Extended_Pictographic",        "Extender",                "Grapheme_Base",
    "Grapheme_Extend",         "Hex_Digit",                    "IDS_Binary_Operator",     "IDS_Trinary_Operator",         "IDS_Unary_Operator",      "ID_Continue",
    "ID_Start",                "Ideographic",                  "Join_Control",            "Logical_Order_Exception",      "Lowercase",               "Math",
    "Noncharacter_Code_Point", "Pattern_Syntax",               "Pattern_White_Space",     "Quotation_Mark",               "Radical",                 "Regional_Indicator",
    "Sentence_Terminal",       "Soft_Dotted",                  "Terminal_Punctuation",    "Unified_Ideograph",            "Uppercase",               "Variation_Selector",
    "White_Space",             "XID_Continue",                 "XID_Start",
};

/// The Bidi_Class values in the order lib/bidi.zig's `Class` declares
/// them (short name, long name): a table entry stores the index.
const bidi_classes = [_][2][]const u8{
    .{ "L", "Left_To_Right" },            .{ "R", "Right_To_Left" },             .{ "AL", "Arabic_Letter" },
    .{ "EN", "European_Number" },         .{ "ES", "European_Separator" },       .{ "ET", "European_Terminator" },
    .{ "AN", "Arabic_Number" },           .{ "CS", "Common_Separator" },         .{ "NSM", "Nonspacing_Mark" },
    .{ "BN", "Boundary_Neutral" },        .{ "B", "Paragraph_Separator" },       .{ "S", "Segment_Separator" },
    .{ "WS", "White_Space" },             .{ "ON", "Other_Neutral" },            .{ "LRE", "Left_To_Right_Embedding" },
    .{ "LRO", "Left_To_Right_Override" }, .{ "RLE", "Right_To_Left_Embedding" }, .{ "RLO", "Right_To_Left_Override" },
    .{ "PDF", "Pop_Directional_Format" }, .{ "LRI", "Left_To_Right_Isolate" },   .{ "RLI", "Right_To_Left_Isolate" },
    .{ "FSI", "First_Strong_Isolate" },   .{ "PDI", "Pop_Directional_Isolate" },
};

fn bidiClassIndex(name: []const u8) ?u5 {
    for (bidi_classes, 0..) |c, i| if (std.mem.eql(u8, c[0], name) or std.mem.eql(u8, c[1], name)) return @intCast(i);
    return null;
}

fn hexField(f: []const u8) !u21 {
    return std.fmt.parseInt(u21, std.mem.trim(u8, f, " \t\r"), 16);
}

/// `ucdgen bidi [dir] [out]`: the Unicode Bidirectional Algorithm's
/// tables (lib/bidi.zig) from a UCD directory — by default the system's
/// /usr/share/unicode-data, whose BidiTest.txt and BidiCharacterTest.txt
/// the library's conformance test reads, so the tables and the suite
/// agree on the version. Reads extracted/DerivedBidiClass.txt (its
/// `@missing` lines give unassigned code points their block defaults),
/// BidiBrackets.txt, BidiMirroring.txt and UnicodeData.txt (for the
/// brackets' canonical singletons, U+2329/U+232A ≡ U+3008/U+3009), and
/// writes Zig source: a merged range table of Bidi_Class, the
/// boundaries of the "needs the algorithm" set (R, AL, AN and the
/// explicit formatting characters) that the fast path tests, the paired
/// brackets and the mirroring pairs.
fn genBidi(gpa: std.mem.Allocator, dir: []const u8, out_path: []const u8) !u8 {
    var g = Gen{ .gpa = gpa, .dir = dir };
    const cls = try gpa.alloc(u5, 0x110000);
    @memset(cls, 0);
    var version: []const u8 = "?";
    {
        const text = try g.read("extracted/DerivedBidiClass.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "# DerivedBidiClass-")) {
                version = line["# DerivedBidiClass-".len .. line.len - ".txt".len];
                continue;
            }
            const missing = "# @missing:";
            const body = if (std.mem.startsWith(u8, line, missing)) line[missing.len..] else if (std.mem.indexOfScalar(u8, line, '#')) |i| line[0..i] else line;
            var it = std.mem.splitScalar(u8, body, ';');
            const r = Gen.parseRange(it.next() orelse continue) orelse continue;
            const v = std.mem.trim(u8, it.next() orelse continue, " \t\r");
            const c = bidiClassIndex(v) orelse return error.UnknownBidiClass;
            // The file lists its @missing lines first, broadest first, then
            // the explicit values: applying both in order is the property.
            @memset(cls[r.lo .. r.hi + 1], c);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    const w = struct {
        fn print(o: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
            const s = try std.fmt.allocPrint(a, fmt, args);
            try o.appendSlice(a, s);
        }
    }.print;
    try w(&out, gpa,
        \\//! Generated by `zig build ucdgen -- bidi` (tools/ucdgen.zig) from the
        \\//! Unicode {s} character database in {s}. Do not edit.
        \\//! lib/bidi.zig reads these; the class indices are its `Class` order.
        \\
        \\pub const unicode_version = "{s}";
        \\pub const class_names = [_][]const u8{{
    , .{ version, dir, version });
    for (bidi_classes, 0..) |c, i| try w(&out, gpa, "{s}\"{s}\"", .{ if (i == 0) " " else ", ", c[0] });
    try w(&out, gpa, " }};\n\n", .{});
    // Bidi_Class: (start << 5 | class), one entry per maximal run.
    var nranges: usize = 0;
    try w(&out, gpa, "/// Bidi_Class as maximal runs: `start << 5 | class`, sorted; a run\n/// lasts until the next entry's start.\npub const class_runs = [_]u32{{", .{});
    {
        var cp: u32 = 0;
        while (cp < 0x110000) : (cp += 1) {
            if (cp > 0 and cls[cp] == cls[cp - 1]) continue;
            if (nranges % 8 == 0) try w(&out, gpa, "\n   ", .{});
            try w(&out, gpa, " 0x{x:0>7},", .{(cp << 5) | cls[cp]});
            nranges += 1;
        }
    }
    try w(&out, gpa, "\n}};\n\n", .{});
    // The fast path's set.
    const needs = struct {
        fn f(c: u5) bool {
            return switch (c) {
                1, 2, 6, 14...22 => true, // R AL AN, LRE..PDI
                else => false,
            };
        }
    }.f;
    var nbounds: usize = 0;
    try w(&out, gpa, "/// Where membership in {{R, AL, AN, LRE..PDI}} flips, starting outside:\n/// a code point is in the set when an odd number of entries are <= it.\npub const rtl_bounds = [_]u32{{", .{});
    {
        var inside = false;
        var cp: u32 = 0;
        while (cp < 0x110000) : (cp += 1) {
            if (needs(cls[cp]) == inside) continue;
            inside = !inside;
            if (nbounds % 8 == 0) try w(&out, gpa, "\n   ", .{});
            try w(&out, gpa, " 0x{x:0>5},", .{cp});
            nbounds += 1;
        }
    }
    try w(&out, gpa, "\n}};\n\n", .{});
    // Canonical singletons (UnicodeData field 5 with no <tag>), for N0's
    // bracket matching.
    const canon = try gpa.alloc(u21, 0x110000);
    for (canon, 0..) |*c, i| c.* = @intCast(i);
    {
        const text = try g.read("UnicodeData.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var it = std.mem.splitScalar(u8, line, ';');
            const cpf = it.next() orelse continue;
            if (cpf.len == 0) continue;
            const cp = try hexField(cpf);
            var k: usize = 0;
            while (k < 4) : (k += 1) _ = it.next();
            const d = it.next() orelse continue;
            if (d.len == 0 or d[0] == '<' or std.mem.indexOfScalar(u8, d, ' ') != null) continue;
            canon[cp] = try hexField(d);
        }
    }
    var nbrackets: usize = 0;
    var ncanon: usize = 0;
    var canon_list: std.ArrayList([2]u21) = .empty;
    try w(&out, gpa, "/// Bidi_Paired_Bracket and its type, sorted by code point.\npub const Bracket = packed struct(u64) {{ cp: u21, pair: u21, open: bool, _: u21 = 0 }};\npub const brackets = [_]Bracket{{\n", .{});
    {
        const text = try g.read("BidiBrackets.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var it = std.mem.splitScalar(u8, line, ';');
            const a = it.next() orelse continue;
            if (std.mem.trim(u8, a, " \t\r").len == 0) continue;
            const cp = try hexField(a);
            const pair = try hexField(it.next() orelse return error.BadBrackets);
            const kind = std.mem.trim(u8, it.next() orelse return error.BadBrackets, " \t\r");
            try w(&out, gpa, "    .{{ .cp = 0x{x:0>4}, .pair = 0x{x:0>4}, .open = {} }},\n", .{ cp, pair, std.mem.eql(u8, kind, "o") });
            nbrackets += 1;
            if (canon[cp] != cp) try canon_list.append(gpa, .{ cp, canon[cp] });
        }
    }
    try w(&out, gpa, "}};\n\n/// Brackets with a canonical singleton decomposition, and its target:\n/// N0 matches a pair by canonical equivalence (BD16).\npub const bracket_canon = [_][2]u21{{\n", .{});
    for (canon_list.items) |e| {
        try w(&out, gpa, "    .{{ 0x{x:0>4}, 0x{x:0>4} }},\n", .{ e[0], e[1] });
        ncanon += 1;
    }
    var nmirror: usize = 0;
    try w(&out, gpa, "}};\n\n/// Bidi_Mirroring_Glyph, sorted by code point.\npub const Mirror = packed struct(u64) {{ cp: u21, glyph: u21, _: u22 = 0 }};\npub const mirrors = [_]Mirror{{", .{});
    {
        const text = try g.read("BidiMirroring.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var it = std.mem.splitScalar(u8, line, ';');
            const a = it.next() orelse continue;
            if (std.mem.trim(u8, a, " \t\r").len == 0) continue;
            const cp = try hexField(a);
            const glyph = try hexField(it.next() orelse return error.BadMirroring);
            if (nmirror % 3 == 0) try w(&out, gpa, "\n   ", .{});
            try w(&out, gpa, " .{{ .cp = 0x{x:0>5}, .glyph = 0x{x:0>5} }},", .{ cp, glyph });
            nmirror += 1;
        }
    }
    try w(&out, gpa, "\n}};\n", .{});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out.items });
    const bytes = nranges * 4 + nbounds * 4 + nbrackets * 8 + ncanon * 6 + nmirror * 8;
    std.debug.print("ucdgen bidi: Unicode {s}: {d} class runs, {d} fast-path bounds, {d} brackets ({d} canonical), {d} mirrors; {d} bytes of tables → {s}\n", .{ version, nranges, nbounds, nbrackets, ncanon, nmirror, bytes, out_path });
    return 0;
}

/// The Grapheme_Cluster_Break values in the order lib/grapheme.zig's
/// `Gcb` declares them.
const gcb_names = [_][]const u8{ "Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator", "Prepend", "SpacingMark", "L", "V", "T", "LV", "LVT" };

/// `ucdgen grapheme [dir] [out]`: the text-segmentation and cell-width
/// tables lib/grapheme.zig reads (extended grapheme clusters, UAX #29;
/// East Asian Width, UAX #11, with emoji presentation), from a UCD
/// directory — by default the system's /usr/share/unicode-data, whose
/// auxiliary/GraphemeBreakTest.txt the library's conformance test reads.
/// Reads auxiliary/GraphemeBreakProperty.txt, emoji/emoji-data.txt
/// (Extended_Pictographic, Emoji_Presentation), DerivedCoreProperties.txt
/// (InCB, Default_Ignorable_Code_Point) and EastAsianWidth.txt, and
/// writes Zig source: every maximal run of one property set as
/// `start << 11 | props` (props: bits 0-3 the break property, bit 4
/// Extended_Pictographic, bits 5-6 InCB — 1 Linker, 2 Consonant, 3
/// Extend — bits 7-8 the code point's cells, 0, 1 or 2).
fn genGrapheme(gpa: std.mem.Allocator, dir: []const u8, out_path: []const u8) !u8 {
    var g = Gen{ .gpa = gpa, .dir = dir };
    const n_cp = 0x110000;
    const gcb = try gpa.alloc(u4, n_cp);
    @memset(gcb, 0);
    const pict = try gpa.alloc(bool, n_cp);
    @memset(pict, false);
    const pres = try gpa.alloc(bool, n_cp);
    @memset(pres, false);
    const incb = try gpa.alloc(u2, n_cp);
    @memset(incb, 0);
    const wide = try gpa.alloc(bool, n_cp);
    @memset(wide, false);
    const ignorable = try gpa.alloc(bool, n_cp);
    @memset(ignorable, false);
    var version: []const u8 = "?";
    // "range ; value [; value]" lines, @missing lines applied first.
    const Walk = struct {
        fn each(gen: *Gen, sub: []const u8, ver: ?*[]const u8, ctx: anytype, comptime f: fn (@TypeOf(ctx), Range, []const u8, []const u8) anyerror!void) !void {
            const text = try gen.read(sub);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |raw| {
                const line = std.mem.trim(u8, raw, " \t\r");
                if (ver) |v| if (std.mem.startsWith(u8, line, "# GraphemeBreakProperty-")) {
                    v.* = line["# GraphemeBreakProperty-".len .. line.len - ".txt".len];
                };
                const missing = "# @missing:";
                const body = if (std.mem.startsWith(u8, line, missing)) line[missing.len..] else if (std.mem.indexOfScalar(u8, line, '#')) |i| line[0..i] else line;
                var it = std.mem.splitScalar(u8, body, ';');
                const r = Gen.parseRange(it.next() orelse continue) orelse continue;
                const a = std.mem.trim(u8, it.next() orelse continue, " \t\r");
                const b2 = std.mem.trim(u8, it.next() orelse "", " \t\r");
                try f(ctx, r, a, b2);
            }
        }
    };
    const Ctx = struct { gcb: []u4, pict: []bool, pres: []bool, incb: []u2, wide: []bool, ign: []bool };
    const c = Ctx{ .gcb = gcb, .pict = pict, .pres = pres, .incb = incb, .wide = wide, .ign = ignorable };
    try Walk.each(&g, "auxiliary/GraphemeBreakProperty.txt", &version, c, struct {
        fn f(x: Ctx, r: Range, v: []const u8, _: []const u8) !void {
            for (gcb_names, 0..) |nm, i| if (std.mem.eql(u8, nm, v)) {
                @memset(x.gcb[r.lo .. r.hi + 1], @intCast(i));
                return;
            };
            return error.UnknownGcb;
        }
    }.f);
    try Walk.each(&g, "emoji/emoji-data.txt", null, c, struct {
        fn f(x: Ctx, r: Range, v: []const u8, _: []const u8) !void {
            if (std.mem.eql(u8, v, "Extended_Pictographic")) @memset(x.pict[r.lo .. r.hi + 1], true);
            if (std.mem.eql(u8, v, "Emoji_Presentation")) @memset(x.pres[r.lo .. r.hi + 1], true);
        }
    }.f);
    try Walk.each(&g, "DerivedCoreProperties.txt", null, c, struct {
        fn f(x: Ctx, r: Range, v: []const u8, val: []const u8) !void {
            if (std.mem.eql(u8, v, "Default_Ignorable_Code_Point")) @memset(x.ign[r.lo .. r.hi + 1], true);
            if (!std.mem.eql(u8, v, "InCB")) return;
            const k: u2 = if (std.mem.eql(u8, val, "Linker")) 1 else if (std.mem.eql(u8, val, "Consonant")) 2 else if (std.mem.eql(u8, val, "Extend")) 3 else 0;
            @memset(x.incb[r.lo .. r.hi + 1], k);
        }
    }.f);
    try Walk.each(&g, "EastAsianWidth.txt", null, c, struct {
        fn f(x: Ctx, r: Range, v: []const u8, _: []const u8) !void {
            @memset(x.wide[r.lo .. r.hi + 1], std.mem.eql(u8, v, "W") or std.mem.eql(u8, v, "F"));
        }
    }.f);
    var out: std.ArrayList(u8) = .empty;
    const w = struct {
        fn print(o: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
            const s = try std.fmt.allocPrint(a, fmt, args);
            try o.appendSlice(a, s);
        }
    }.print;
    try w(&out, gpa,
        \\//! Generated by `zig build ucdgen -- grapheme` (tools/ucdgen.zig) from
        \\//! the Unicode {s} character database in {s}. Do not edit.
        \\//! lib/grapheme.zig reads these; the break-property indices are its
        \\//! `Gcb` order.
        \\
        \\pub const unicode_version = "{s}";
        \\
        \\/// Every maximal run of one property set, sorted: `start << 11 |
        \\/// props`, props bits 0-3 Grapheme_Cluster_Break, bit 4
        \\/// Extended_Pictographic, bits 5-6 InCB (1 Linker, 2 Consonant,
        \\/// 3 Extend), bits 7-8 the code point's cells (0, 1 or 2). A run
        \\/// lasts until the next entry's start.
        \\pub const runs = [_]u32{{
    , .{ version, dir, version });
    var nruns: usize = 0;
    var prev: u32 = 0xffff_ffff;
    var cp: u32 = 0;
    while (cp < n_cp) : (cp += 1) {
        const b = gcb[cp];
        // Cells: wide (East Asian Wide/Fullwidth, or emoji presentation)
        // 2; what joins a cluster or is never drawn 0; the rest 1.
        const cells: u32 = if (wide[cp] or pres[cp]) 2 else if (b == 3 or b == 1 or b == 2 or b == 4 or b == 5 or b == 10 or b == 11 or ignorable[cp]) 0 else 1;
        const props: u32 = @as(u32, b) | (@as(u32, @intFromBool(pict[cp])) << 4) | (@as(u32, incb[cp]) << 5) | (cells << 7);
        if (props == prev) continue;
        prev = props;
        if (nruns % 8 == 0) try w(&out, gpa, "\n   ", .{});
        try w(&out, gpa, " 0x{x:0>8},", .{(cp << 11) | props});
        nruns += 1;
    }
    try w(&out, gpa, "\n}};\n", .{});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out.items });
    std.debug.print("ucdgen grapheme: Unicode {s}: {d} runs, {d} bytes of table → {s}\n", .{ version, nruns, nruns * 4, out_path });
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    const gpa = init.gpa;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const first = args.next();
    if (first != null and std.mem.eql(u8, first.?, "bidi")) {
        const bdir = args.next() orelse "/usr/share/unicode-data";
        // A one-shot run: the arena is freed wholesale at exit.
        return genBidi(init.arena.allocator(), bdir, args.next() orelse "lib/bidi_tables.zig");
    }
    if (first != null and std.mem.eql(u8, first.?, "grapheme")) {
        const gdir = args.next() orelse "/usr/share/unicode-data";
        return genGrapheme(init.arena.allocator(), gdir, args.next() orelse "lib/grapheme_tables.zig");
    }
    if (first != null and std.mem.eql(u8, first.?, "shape")) {
        const sdir = args.next() orelse "/usr/share/unicode-data";
        const sout = args.next() orelse "lib/shape/ucd.zig";
        return shapeMain(gpa, sdir, sout);
    }
    const dir = first orelse "tools/testdata/ucd";
    const out_path = args.next() orelse "lib/js/unicode.bin";
    var g = Gen{ .gpa = gpa, .dir = dir };

    // General categories, scripts, script extensions.
    try g.eachLine("extracted/DerivedGeneralCategory.txt", &g, addGc);
    try g.eachLine("Scripts.txt", &g, addScript);
    var scx = Scx{ .g = &g };
    try g.eachLine("ScriptExtensions.txt", &scx, addScx);
    // Script_Extensions defaults to Script where no explicit set exists.
    try mergeInto(gpa, &scx.explicit);
    // (A snapshot: adding scx tables while walking the map would move it.)
    var sc_tables: std.ArrayList(*Table) = .empty;
    for (g.tables.values()) |t| if (std.mem.startsWith(u8, t.name, "sc=")) try sc_tables.append(gpa, t);
    for (sc_tables.items) |t| {
        const scx_name = try std.fmt.allocPrint(gpa, "scx={s}", .{t.name[3..]});
        for (t.ranges.items) |r| {
            // Add the parts of r not covered by an explicit scx entry.
            var lo = r.lo;
            for (scx.explicit.items) |e| {
                if (e.hi < lo) continue;
                if (e.lo > r.hi) break;
                if (e.lo > lo) try g.add(scx_name, lo, e.lo - 1);
                lo = @max(lo, e.hi + 1);
                if (lo > r.hi) break;
            }
            if (lo <= r.hi) try g.add(scx_name, lo, r.hi);
        }
    }
    // Script=Unknown (Zzzz): every code point no script claims — the
    // complement of the scripts' union (Scripts.txt lists none of them);
    // Script_Extensions=Unknown is the same set.
    {
        var all: std.ArrayList(Range) = .empty;
        for (sc_tables.items) |t| try all.appendSlice(gpa, t.ranges.items);
        try mergeInto(gpa, &all);
        var lo: u32 = 0;
        for (all.items) |r| {
            if (r.lo > lo) {
                try g.add("sc=Unknown", lo, r.lo - 1);
                try g.add("scx=Unknown", lo, r.lo - 1);
            }
            lo = r.hi + 1;
        }
        if (lo <= 0x10FFFF) {
            try g.add("sc=Unknown", lo, 0x10FFFF);
            try g.add("scx=Unknown", lo, 0x10FFFF);
        }
    }
    // Binary properties.
    try g.eachLine("PropList.txt", &g, addProp);
    try g.eachLine("DerivedCoreProperties.txt", &g, addProp);
    try g.eachLine("emoji/emoji-data.txt", &g, addProp);
    try g.eachLine("extracted/DerivedBinaryProperties.txt", &g, addProp);
    try g.eachLine("DerivedNormalizationProps.txt", &g, addProp);
    // Properties of strings (`\p{RGI_Emoji}` and the six it unites, v
    // mode): both tables of each exist even when empty, so the engine
    // can tell a property of strings from an unknown name.
    for (string_props) |sp| {
        _ = try g.table(try std.fmt.allocPrint(gpa, "{s}/r", .{sp}), .ranges);
        _ = try g.table(try std.fmt.allocPrint(gpa, "{s}/s", .{sp}), .strings);
    }
    try g.eachSequence("emoji/emoji-sequences.txt");
    try g.eachSequence("emoji/emoji-zwj-sequences.txt");
    // Case mappings (UnicodeData fields 12/13), folding, full mappings.
    {
        const upper = try g.table("upper", .pairs);
        const lower = try g.table("lower", .pairs);
        const text = try g.read("UnicodeData.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var fields: [16][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, line, ';');
            while (it.next()) |f| : (n += 1) {
                if (n == fields.len) break;
                fields[n] = f;
            }
            if (n < 14) continue;
            const cp = std.fmt.parseInt(u32, fields[0], 16) catch continue;
            if (fields[12].len > 0) try upper.ranges.append(gpa, .{ .lo = cp, .hi = std.fmt.parseInt(u32, fields[12], 16) catch continue });
            if (fields[13].len > 0) try lower.ranges.append(gpa, .{ .lo = cp, .hi = std.fmt.parseInt(u32, fields[13], 16) catch continue });
        }
        const fold = try g.table("fold", .pairs);
        const ftext = try g.read("CaseFolding.txt");
        var flines = std.mem.splitScalar(u8, ftext, '\n');
        while (flines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var fields: [4][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, line, ';');
            while (it.next()) |f| : (n += 1) {
                if (n == fields.len) break;
                fields[n] = std.mem.trim(u8, f, " \t\r");
            }
            if (n < 3) continue;
            if (!std.mem.eql(u8, fields[1], "C") and !std.mem.eql(u8, fields[1], "S")) continue;
            const cp = std.fmt.parseInt(u32, fields[0], 16) catch continue;
            const to = std.fmt.parseInt(u32, fields[2], 16) catch continue;
            try fold.ranges.append(gpa, .{ .lo = cp, .hi = to });
        }
        const upper_full = try g.table("upper_full", .full);
        const lower_full = try g.table("lower_full", .full);
        const stext = try g.read("SpecialCasing.txt");
        var slines = std.mem.splitScalar(u8, stext, '\n');
        while (slines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var fields: [6][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, line, ';');
            while (it.next()) |f| : (n += 1) {
                if (n == fields.len) break;
                fields[n] = std.mem.trim(u8, f, " \t\r");
            }
            if (n < 4) continue;
            // A fifth non-empty field is a condition: language- or
            // context-sensitive, handled in code (final sigma) or skipped.
            if (n >= 5 and fields[4].len > 0) continue;
            const cp = std.fmt.parseInt(u32, fields[0], 16) catch continue;
            inline for (.{ .{ 1, lower_full }, .{ 3, upper_full } }) |e| {
                var entry: [5]u32 = .{ cp, 0, 0, 0, 0 };
                var parts = std.mem.splitScalar(u8, fields[e[0]], ' ');
                while (parts.next()) |ps| {
                    if (ps.len == 0) continue;
                    if (entry[1] >= 3) break;
                    entry[2 + entry[1]] = std.fmt.parseInt(u32, ps, 16) catch continue;
                    entry[1] += 1;
                }
                try e[1].full.append(gpa, entry);
            }
        }
    }
    // Aliases: gc and sc values (short and long), grouped categories, and
    // property aliases for the binary set.
    {
        const text = try g.read("PropertyValueAliases.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var fields: [8][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, line, ';');
            while (it.next()) |f| : (n += 1) {
                if (n == fields.len) break;
                fields[n] = std.mem.trim(u8, f, " \t\r");
            }
            if (n < 3) continue;
            const prop = fields[0];
            if (!std.mem.eql(u8, prop, "gc") and !std.mem.eql(u8, prop, "sc")) continue;
            const short = fields[1];
            // Grouped categories (L, LC, M, N, P, S, Z, C): unions.
            if (std.mem.eql(u8, prop, "gc")) {
                const key = try std.fmt.allocPrint(gpa, "gc={s}", .{short});
                if (g.tables.get(key) == null) {
                    var members: std.ArrayList(*Table) = .empty;
                    for (g.tables.values()) |other| if (std.mem.startsWith(u8, other.name, "gc=")) try members.append(gpa, other);
                    const nt = try g.table(key, .ranges);
                    for (members.items) |other| {
                        const v = other.name[3..];
                        const member = if (std.mem.eql(u8, short, "LC")) (std.mem.eql(u8, v, "Ll") or std.mem.eql(u8, v, "Lt") or std.mem.eql(u8, v, "Lu")) else (v.len == 2 and v[0] == short[0] and short.len == 1);
                        if (member) try nt.ranges.appendSlice(gpa, other.ranges.items);
                    }
                }
            }
            // Every alias names the same table; the UCD files spell a
            // script by its long name in Scripts.txt and its short name in
            // ScriptExtensions.txt, so tables found under any alias merge.
            const prefixes: []const []const u8 = if (std.mem.eql(u8, prop, "sc")) &.{ "sc=", "scx=" } else &.{"gc="};
            for (prefixes) |prefix| {
                var target: ?*Table = null;
                var i: usize = 1;
                while (i < n) : (i += 1) {
                    if (fields[i].len == 0) continue;
                    const key = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, fields[i] });
                    if (g.tables.get(key)) |t| {
                        if (target) |tg| {
                            if (t != tg) try tg.ranges.appendSlice(gpa, t.ranges.items);
                        } else target = t;
                    }
                }
                const tg = target orelse continue;
                i = 1;
                while (i < n) : (i += 1) {
                    if (fields[i].len == 0) continue;
                    const key = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, fields[i] });
                    try g.tables.put(gpa, key, tg);
                }
            }
        }
        const ptext = try g.read("PropertyAliases.txt");
        var plines = std.mem.splitScalar(u8, ptext, '\n');
        while (plines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var fields: [8][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, line, ';');
            while (it.next()) |f| : (n += 1) {
                if (n == fields.len) break;
                fields[n] = std.mem.trim(u8, f, " \t\r");
            }
            if (n < 2) continue;
            const long = fields[1];
            var known = false;
            for (binary_props) |bp| if (std.mem.eql(u8, bp, long)) {
                known = true;
            };
            if (!known) continue;
            const t = g.tables.get(long) orelse continue;
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (i == 1 or fields[i].len == 0) continue;
                if (g.tables.get(fields[i]) == null) try g.tables.put(gpa, try gpa.dupe(u8, fields[i]), t);
            }
        }
    }
    // Any, ASCII, Assigned.
    try g.add("Any", 0, 0x10FFFF);
    try g.add("ASCII", 0, 0x7F);
    {
        const cn = g.tables.get("gc=Cn").?;
        try mergeInto(gpa, &cn.ranges);
        var lo: u32 = 0;
        for (cn.ranges.items) |r| {
            if (r.lo > lo) try g.add("Assigned", lo, r.lo - 1);
            lo = r.hi + 1;
        }
        if (lo <= 0x10FFFF) try g.add("Assigned", lo, 0x10FFFF);
    }
    // Only the tables the engine may name go into the blob: gc, sc, scx,
    // the binary set, and the case tables.
    var names: std.ArrayList([]const u8) = .empty;
    var it = g.tables.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        const t = e.value_ptr.*;
        var keep = std.mem.startsWith(u8, name, "gc=") or std.mem.startsWith(u8, name, "sc=") or std.mem.startsWith(u8, name, "scx=") or t.kind != .ranges or std.mem.eql(u8, name, "Any") or std.mem.eql(u8, name, "ASCII") or std.mem.eql(u8, name, "Assigned") or std.mem.endsWith(u8, name, "/r");
        if (!keep) {
            for (binary_props) |bp| if (std.mem.eql(u8, bp, t.name)) {
                keep = true;
            };
        }
        if (keep) try names.append(gpa, name);
    }
    for (g.tables.values()) |t| switch (t.kind) {
        .ranges => try mergeInto(gpa, &t.ranges),
        // Pair and full-mapping tables are binary-searched by their first
        // code point: sorted, SpecialCasing.txt being grouped by topic.
        .pairs => std.mem.sort(Range, t.ranges.items, {}, lessRange),
        .full => std.mem.sort([5]u32, t.full.items, {}, struct {
            fn less(_: void, a: [5]u32, b: [5]u32) bool {
                return a[0] < b[0];
            }
        }.less),
        .strings => {},
    };
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    // Assemble the blob: tables are emitted once, shared by aliases.
    var blob: std.ArrayList(u8) = .empty;
    try blob.appendSlice(gpa, "UCD1");
    try blob.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, @intCast(names.items.len))));
    const dir_start = blob.items.len;
    try blob.appendNTimes(gpa, 0, names.items.len * 40);
    var offsets: std.AutoHashMapUnmanaged(*Table, u32) = .empty;
    for (names.items, 0..) |name, i| {
        const t = g.tables.get(name).?;
        if (!offsets.contains(t)) {
            try offsets.put(gpa, t, @intCast(blob.items.len));
            switch (t.kind) {
                .ranges, .pairs => for (t.ranges.items) |r| {
                    try blob.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, r.lo)));
                    try blob.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, r.hi)));
                },
                .full => for (t.full.items) |e| for (e) |v| try blob.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, v))),
                .strings => for (t.strings.items) |s| {
                    try blob.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, @intCast(s.len))));
                    for (s) |cp| try blob.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, cp)));
                },
            }
        }
        const entry = blob.items[dir_start + i * 40 ..][0..40];
        @memset(entry, 0);
        if (name.len > 32) return error.NameTooLong;
        @memcpy(entry[0..name.len], name);
        const count: u32 = switch (t.kind) {
            .full => @intCast(t.full.items.len),
            .strings => blk: {
                var words: u32 = 0;
                for (t.strings.items) |s| words += 1 + @as(u32, @intCast(s.len));
                break :blk words;
            },
            else => @intCast(t.ranges.items.len),
        };
        std.mem.writeInt(u32, entry[32..36], offsets.get(t).?, .little);
        std.mem.writeInt(u32, entry[36..40], count, .little);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = blob.items });
    std.debug.print("ucdgen: {d} names, {d} bytes → {s}\n", .{ names.items.len, blob.items.len, out_path });
    return 0;
}

// ------------------------------------------------------------ shape mode
//
// `zig build ucdgen -- shape <ucd dir> <out.zig>` distills what the text
// shaper (lib/shape.zig) reads into a Zig source file: one packed
// property word per code point range (a coarse general category, the
// canonical combining class, the joining type, the Indic syllabic and
// positional categories, Default_Ignorable_Code_Point), the canonical
// two-code-point decompositions (with their composition exclusion) and
// the Bidi_Mirroring_Glyph pairs. Code points whose word would be zero
// (an ordinary letter, digit or symbol of no shaping interest) are not
// stored: the table is a sorted list of runs of equal non-zero words.

const shape_gc_names = [_][]const u8{ "Other", "Mn", "Mc", "Me", "Zs", "Cf", "Nd" };

fn fieldsOf(line: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, line, ';');
    while (it.next()) |f| : (n += 1) {
        if (n == out.len) break;
        out[n] = std.mem.trim(u8, f, " \t\r");
    }
    return n;
}

const ValueNames = struct {
    names: std.ArrayList([]const u8) = .empty,
    fn index(v: *ValueNames, gpa: std.mem.Allocator, name: []const u8) !u32 {
        for (v.names.items, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
        try v.names.append(gpa, try gpa.dupe(u8, name));
        return @intCast(v.names.items.len - 1);
    }
};

/// Read "range ; Value # ..." lines of `sub` into field `shift`/`bits`
/// of `props`, value names numbered in `names` (index 0 the default).
fn shapeEnumFile(g: *Gen, sub: []const u8, props: []u32, names: *ValueNames, shift: u5, bits: u5) !void {
    const text = try g.read(sub);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
        var f: [4][]const u8 = undefined;
        if (fieldsOf(line, &f) < 2) continue;
        const r = Gen.parseRange(f[0]) orelse continue;
        const v = try names.index(g.gpa, f[1]);
        if (v >= (@as(u32, 1) << bits)) return error.TooManyValues;
        const mask = ((@as(u32, 1) << bits) - 1) << shift;
        var cp = r.lo;
        while (cp <= r.hi) : (cp += 1) props[cp] = (props[cp] & ~mask) | (v << shift);
    }
}

fn emit(l: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    try l.appendSlice(a, try std.fmt.allocPrint(a, fmt, args));
}

fn shapeMain(gpa: std.mem.Allocator, dir: []const u8, out_path: []const u8) !u8 {
    var g = Gen{ .gpa = gpa, .dir = dir };
    const props = try gpa.alloc(u32, 0x110000);
    @memset(props, 0);
    // Bits: gc 0..2, ccc 3..10, jt 11..13, isc 14..19, ipc 20..24, di 25.
    var version: []const u8 = "?";
    {
        const text = try g.read("UnicodeData.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        var range_lo: ?u32 = null;
        while (lines.next()) |line| {
            var f: [16][]const u8 = undefined;
            if (fieldsOf(line, &f) < 6) continue;
            const cp = std.fmt.parseInt(u32, f[0], 16) catch continue;
            var gc: u32 = 0;
            for (shape_gc_names, 0..) |n, i| if (std.mem.eql(u8, n, f[2])) {
                gc = @intCast(i);
            };
            const ccc = std.fmt.parseInt(u32, f[3], 10) catch 0;
            const word = gc | (ccc << 3);
            if (std.mem.endsWith(u8, f[1], "First>")) {
                range_lo = cp;
                continue;
            }
            const lo = if (std.mem.endsWith(u8, f[1], "Last>")) range_lo orelse cp else cp;
            range_lo = null;
            var c = lo;
            while (c <= cp) : (c += 1) props[c] |= word;
        }
    }
    {
        const head = try g.read("ArabicShaping.txt");
        if (std.mem.indexOf(u8, head, "ArabicShaping-")) |i| {
            const rest = head[i + 14 ..];
            version = rest[0 .. std.mem.indexOf(u8, rest, ".txt") orelse 0];
        }
    }
    // Joining type: the derived file carries the T default of Mn/Me/Cf.
    var jt = ValueNames{};
    for ([_][]const u8{ "U", "R", "D", "C", "L", "T" }) |n| _ = try jt.index(gpa, n);
    try shapeEnumFile(&g, "extracted/DerivedJoiningType.txt", props, &jt, 11, 3);
    var isc = ValueNames{};
    _ = try isc.index(gpa, "Other");
    try shapeEnumFile(&g, "IndicSyllabicCategory.txt", props, &isc, 14, 6);
    var ipc = ValueNames{};
    _ = try ipc.index(gpa, "NA");
    try shapeEnumFile(&g, "IndicPositionalCategory.txt", props, &ipc, 20, 5);
    {
        const text = try g.read("DerivedCoreProperties.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var f: [4][]const u8 = undefined;
            if (fieldsOf(line, &f) < 2) continue;
            if (!std.mem.eql(u8, f[1], "Default_Ignorable_Code_Point")) continue;
            const r = Gen.parseRange(f[0]) orelse continue;
            var cp = r.lo;
            while (cp <= r.hi) : (cp += 1) props[cp] |= 1 << 25;
        }
    }
    // Runs of equal non-zero words. A run is (lo: 21 bits, len-1: 11 bits).
    var keys: std.ArrayList(u32) = .empty;
    var words: std.ArrayList(u32) = .empty;
    {
        var cp: u32 = 0;
        while (cp < 0x110000) {
            const word = props[cp];
            if (word == 0) {
                cp += 1;
                continue;
            }
            var end = cp;
            while (end + 1 < 0x110000 and props[end + 1] == word and end + 1 - cp < 2047) end += 1;
            try keys.append(gpa, cp | ((end - cp) << 21));
            try words.append(gpa, word);
            cp = end + 1;
        }
    }
    // Word dictionary: runs index into the distinct words.
    var dict: std.ArrayList(u32) = .empty;
    var run_word: std.ArrayList(u16) = .empty;
    for (words.items) |word| {
        var idx: ?usize = null;
        for (dict.items, 0..) |d, i| if (d == word) {
            idx = i;
        };
        if (idx == null) {
            try dict.append(gpa, word);
            idx = dict.items.len - 1;
        }
        try run_word.append(gpa, @intCast(idx.?));
    }
    // Canonical decompositions into exactly two code points.
    var excluded: std.AutoHashMapUnmanaged(u32, void) = .empty;
    {
        const text = try g.read("DerivedNormalizationProps.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var f: [4][]const u8 = undefined;
            if (fieldsOf(line, &f) < 2) continue;
            if (!std.mem.eql(u8, f[1], "Full_Composition_Exclusion")) continue;
            const r = Gen.parseRange(f[0]) orelse continue;
            var cp = r.lo;
            while (cp <= r.hi) : (cp += 1) try excluded.put(gpa, cp, {});
        }
    }
    var decomp: std.ArrayList(u64) = .empty;
    {
        const text = try g.read("UnicodeData.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var f: [16][]const u8 = undefined;
            if (fieldsOf(line, &f) < 6) continue;
            const cp = std.fmt.parseInt(u32, f[0], 16) catch continue;
            const d = f[5];
            if (d.len == 0 or d[0] == '<') continue; // compatibility: not canonical
            var parts: [4]u32 = undefined;
            var n: usize = 0;
            var it = std.mem.tokenizeScalar(u8, d, ' ');
            while (it.next()) |p| : (n += 1) {
                if (n == 4) break;
                parts[n] = try std.fmt.parseInt(u32, p, 16);
            }
            if (n != 2) continue; // singletons only map one letter to another
            const ex: u64 = if (excluded.contains(cp)) 1 else 0;
            try decomp.append(gpa, @as(u64, cp) | (@as(u64, parts[0]) << 21) | (@as(u64, parts[1]) << 42) | (ex << 63));
        }
    }
    var mirror: std.ArrayList(u32) = .empty;
    {
        const text = try g.read("BidiMirroring.txt");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const line = if (std.mem.indexOfScalar(u8, raw, '#')) |i| raw[0..i] else raw;
            var f: [4][]const u8 = undefined;
            if (fieldsOf(line, &f) < 2) continue;
            const a = std.fmt.parseInt(u32, f[0], 16) catch continue;
            const b = std.fmt.parseInt(u32, f[1], 16) catch continue;
            if (a > 0xffff or b > 0xffff) continue;
            try mirror.append(gpa, a << 16 | b);
        }
    }
    if (dict.items.len > 256) return error.TooManyWords;
    var o: std.ArrayList(u8) = .empty;
    try emit(&o, gpa, "//! Generated by `zig build ucdgen -- shape {s}` (tools/ucdgen.zig)\n", .{dir});
    try emit(&o, gpa, "//! from Unicode {s}: do not edit. The shaper's view of the UCD.\n\n", .{version});
    try emit(&o, gpa, "pub const unicode_version = \"{s}\";\n\n", .{version});
    try emit(&o, gpa, "/// The coarse general category the shaper distinguishes.\npub const Gc = enum(u3) {{", .{});
    for (shape_gc_names) |n| try emit(&o, gpa, " {s},", .{n});
    try emit(&o, gpa, " _ }};\n/// Joining type (DerivedJoiningType.txt).\npub const Jt = enum(u3) {{", .{});
    for (jt.names.items) |n| try emit(&o, gpa, " {s},", .{n});
    try emit(&o, gpa, " _ }};\n/// Indic_Syllabic_Category.\npub const Isc = enum(u6) {{", .{});
    for (isc.names.items) |n| try emit(&o, gpa, " {s},", .{n});
    try emit(&o, gpa, " _ }};\n/// Indic_Positional_Category.\npub const Ipc = enum(u5) {{", .{});
    for (ipc.names.items) |n| try emit(&o, gpa, " {s},", .{n});
    try emit(&o, gpa, " _ }};\n\n", .{});
    try emit(&o, gpa, "/// Runs of code points sharing a property word: lo in bits 0..20, the\n/// run's length minus one in bits 21..31. Sorted by lo; absent = word 0.\npub const run_keys = [_]u32{{", .{});
    for (keys.items, 0..) |k, i| try emit(&o, gpa, "{s}0x{x},", .{ if (i % 8 == 0) "\n    " else " ", k });
    try emit(&o, gpa, "\n}};\n/// Each run's index into `words`.\npub const run_word = [_]u8{{", .{});
    for (run_word.items, 0..) |k, i| try emit(&o, gpa, "{s}{d},", .{ if (i % 20 == 0) "\n    " else " ", k });
    try emit(&o, gpa, "\n}};\n/// Property words: gc bits 0..2, ccc 3..10, jt 11..13, isc 14..19,\n/// ipc 20..24, Default_Ignorable_Code_Point bit 25.\npub const words = [_]u32{{", .{});
    for (dict.items, 0..) |k, i| try emit(&o, gpa, "{s}0x{x},", .{ if (i % 8 == 0) "\n    " else " ", k });
    try emit(&o, gpa, "\n}};\n\n/// Canonical decompositions into two code points, sorted by the\n/// composed one: composed bits 0..20, first 21..41, second 42..62, bit 63\n/// set when the composed one is excluded from composition.\npub const decomp = [_]u64{{", .{});
    for (decomp.items, 0..) |k, i| try emit(&o, gpa, "{s}0x{x},", .{ if (i % 4 == 0) "\n    " else " ", k });
    try emit(&o, gpa, "\n}};\n\n/// Bidi_Mirroring_Glyph pairs inside the BMP, (from << 16 | to), sorted.\npub const mirror = [_]u32{{", .{});
    for (mirror.items, 0..) |k, i| try emit(&o, gpa, "{s}0x{x},", .{ if (i % 8 == 0) "\n    " else " ", k });
    try emit(&o, gpa, "\n}};\n", .{});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = o.items });
    const bytes = keys.items.len * 4 + run_word.items.len + dict.items.len * 4 + decomp.items.len * 8 + mirror.items.len * 4;
    std.debug.print("ucdgen shape: {d} runs, {d} words, {d} decompositions, {d} mirror pairs: {d} bytes of rodata -> {s}\n", .{ keys.items.len, dict.items.len, decomp.items.len, mirror.items.len, bytes, out_path });
    return 0;
}
