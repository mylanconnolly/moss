//! The named families a page may ask for by the names the common
//! desktop fonts go by: the ChromeOS core fonts (Arimo, Tinos, Cousine)
//! and the two "extra" families (Carlito, Caladea), metric-compatible
//! stand-ins for Arial, Times New Roman, Courier New, Calibri and
//! Cambria (assets/fonts/README). Each has four faces, one file each,
//! under `assets/families/` in the archive; the page domain attaches a
//! face the first time a style asks for it (`FaceFonts.family_loader`).
//!
//! The alias table is the one place a family name becomes a face. It is
//! what fontconfig does on Linux: the packages' own fontconfig files
//! (62-croscore-*.conf, 62-crosextra-*.conf: Arial and Liberation Sans
//! accept Arimo, and so on) and fontconfig's 30-metric-aliases.conf
//! (Helvetica is Arial's, Times is Times New Roman's, Courier is Courier
//! New's). Helvetica Neue is not metric-compatible with anything here;
//! Arimo is its nearest, as Chrome on Linux sets it. Generic families
//! are resolved here too (`generic`): `serif` is Tinos — moss has no
//! system serif — while `sans-serif`, `system-ui` and its vendor
//! spellings stay the system's UI face (IBM Plex Sans) and `monospace`
//! its mono face (IBM Plex Mono). `Segoe UI` and `Roboto` name nothing:
//! a page's list goes on past them, as in any browser without them.
//!
//! No imports beyond std: build.zig reads the file list to pack them.
const std = @import("std");

pub const Family = enum(u8) {
    arimo,
    tinos,
    cousine,
    carlito,
    caladea,

    pub const count = @typeInfo(Family).@"enum".fields.len;

    /// The family's own name, as its files' name tables give it.
    pub fn name(f: Family) []const u8 {
        return switch (f) {
            .arimo => "Arimo",
            .tinos => "Tinos",
            .cousine => "Cousine",
            .carlito => "Carlito",
            .caladea => "Caladea",
        };
    }
};

pub const Style = enum(u8) {
    regular,
    bold,
    italic,
    bold_italic,

    /// The style for a weight and slant: bold from 600, as CSS's
    /// font matching picks the bold face of a regular/bold family.
    pub fn of(weight: u16, italic: bool) Style {
        const bold = weight >= 600;
        return if (bold and italic) .bold_italic else if (bold) .bold else if (italic) .italic else .regular;
    }

    pub fn isBold(s: Style) bool {
        return s == .bold or s == .bold_italic;
    }

    fn suffix(s: Style) []const u8 {
        return switch (s) {
            .regular => "Regular",
            .bold => "Bold",
            .italic => "Italic",
            .bold_italic => "BoldItalic",
        };
    }
};

/// One face: a family in a style. Its number (`index`) is what the page
/// asks its host for (`PageReq.attach_family`).
pub const Face = struct {
    family: Family,
    style: Style,

    pub const count = Family.count * 4;

    pub fn index(f: Face) usize {
        return @as(usize, @intFromEnum(f.family)) * 4 + @intFromEnum(f.style);
    }

    pub fn at(i: usize) ?Face {
        if (i >= count) return null;
        return .{ .family = @enumFromInt(i / 4), .style = @enumFromInt(i % 4) };
    }

    /// The file's name (in `assets/fonts/` in the tree, `assets/families/`
    /// in the archive), as the packages install it: `Arimo-BoldItalic.ttf`.
    pub fn file(f: Face, buf: *[32]u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}-{s}.ttf", .{ f.family.name(), f.style.suffix() }) catch unreachable;
    }
};

/// The directory under `assets/` the faces are packed in: not `fonts/`,
/// where fontsvc registers the desktop's families (the desktop's UI font
/// stays its own), nor `scripts/`, the world scripts' faces.
pub const dir = "families";

/// Every name that sets text in a family: the family's own, the font it
/// is metric-compatible with, and that font's other names.
pub const aliases = [_]struct { name: []const u8, family: Family }{
    .{ .name = "Arimo", .family = .arimo },
    .{ .name = "Arial", .family = .arimo },
    .{ .name = "Helvetica", .family = .arimo },
    .{ .name = "Helvetica Neue", .family = .arimo },
    .{ .name = "Liberation Sans", .family = .arimo },
    .{ .name = "Tinos", .family = .tinos },
    .{ .name = "Times New Roman", .family = .tinos },
    .{ .name = "Times", .family = .tinos },
    .{ .name = "Liberation Serif", .family = .tinos },
    .{ .name = "Cousine", .family = .cousine },
    .{ .name = "Courier New", .family = .cousine },
    .{ .name = "Courier", .family = .cousine },
    .{ .name = "Liberation Mono", .family = .cousine },
    .{ .name = "Carlito", .family = .carlito },
    .{ .name = "Calibri", .family = .carlito },
    .{ .name = "Caladea", .family = .caladea },
    .{ .name = "Cambria", .family = .caladea },
};

/// The family a name sets text in, ignoring case (CSS family names are
/// matched case-insensitively), or null.
pub fn lookup(family_name: []const u8) ?Family {
    for (aliases) |a| if (std.ascii.eqlIgnoreCase(a.name, family_name)) return a.family;
    return null;
}

/// What a generic family (or a name for the system's own face) means.
pub const Generic = enum {
    /// The system's UI face: IBM Plex Sans.
    sans,
    /// The system's mono face: IBM Plex Mono.
    mono,
    /// Tinos: moss has no system serif face.
    serif,
};

pub fn generic(family_name: []const u8) ?Generic {
    const table = [_]struct { []const u8, Generic }{
        .{ "sans-serif", .sans },
        .{ "system-ui", .sans },
        // `-apple-system` and `BlinkMacSystemFont` are not here: they
        // name the system face only on Apple's systems, and a browser
        // anywhere else passes them over. A page that lists them and
        // then Arial (Reddit's does) is set in Arial's stand-in here as
        // it is in Chrome on Linux, with the line breaks it was made for.
        .{ "ui-sans-serif", .sans },
        .{ "monospace", .mono },
        .{ "ui-monospace", .mono },
        .{ "serif", .serif },
        .{ "ui-serif", .serif },
    };
    for (table) |t| if (std.ascii.eqlIgnoreCase(t[0], family_name)) return t[1];
    return null;
}

/// What a computed `font-family` list resolves to, before the faces are
/// asked for: the first entry that names something. `web` answers
/// whether the page declared a face by that name (`@font-face`, which
/// wins over every built-in name).
pub const Choice = union(enum) {
    web: usize,
    family: Family,
    generic: Generic,
    /// Nothing in the list named anything: the system's UI face (or
    /// its mono face for a list the layout thinks monospace).
    none,
};

/// The list's first entry that names something, `skip` saying which
/// families to pass over (their faces could not be had). `web(ctx, name)`
/// is the index of the page's face of that name.
pub fn resolve(list: []const []const u8, ctx: anytype, comptime web: fn (@TypeOf(ctx), []const u8) ?usize, skip: [Family.count]bool) Choice {
    for (list) |n| {
        if (web(ctx, n)) |i| return .{ .web = i };
        if (generic(n)) |g| {
            if (g == .serif and skip[@intFromEnum(Family.tinos)]) return .{ .generic = .sans };
            return .{ .generic = g };
        }
        if (lookup(n)) |f| if (!skip[@intFromEnum(f)]) return .{ .family = f };
    }
    return .none;
}

fn noWeb(_: void, _: []const u8) ?usize {
    return null;
}

const none_skipped: [Family.count]bool = @splat(false);

test "families: the alias table, case-insensitively" {
    try std.testing.expectEqual(Family.arimo, lookup("Arial").?);
    try std.testing.expectEqual(Family.arimo, lookup("arial").?);
    try std.testing.expectEqual(Family.arimo, lookup("HELVETICA").?);
    try std.testing.expectEqual(Family.arimo, lookup("Helvetica Neue").?);
    try std.testing.expectEqual(Family.arimo, lookup("liberation sans").?);
    try std.testing.expectEqual(Family.arimo, lookup("Arimo").?);
    try std.testing.expectEqual(Family.tinos, lookup("Times New Roman").?);
    try std.testing.expectEqual(Family.tinos, lookup("times").?);
    try std.testing.expectEqual(Family.tinos, lookup("Liberation Serif").?);
    try std.testing.expectEqual(Family.tinos, lookup("Tinos").?);
    try std.testing.expectEqual(Family.cousine, lookup("Courier New").?);
    try std.testing.expectEqual(Family.cousine, lookup("courier").?);
    try std.testing.expectEqual(Family.cousine, lookup("Liberation Mono").?);
    try std.testing.expectEqual(Family.cousine, lookup("Cousine").?);
    try std.testing.expectEqual(Family.carlito, lookup("Calibri").?);
    try std.testing.expectEqual(Family.carlito, lookup("carlito").?);
    try std.testing.expectEqual(Family.caladea, lookup("Cambria").?);
    try std.testing.expectEqual(Family.caladea, lookup("Caladea").?);
    // Not aliased: they fall through the list as in a browser without them.
    for ([_][]const u8{ "Segoe UI", "Roboto", "Georgia", "Verdana", "Arial Narrow", "Helvetica Neue Light", "" }) |n|
        try std.testing.expect(lookup(n) == null);
}

test "families: generic families and the system face's names" {
    try std.testing.expectEqual(Generic.sans, generic("sans-serif").?);
    try std.testing.expectEqual(Generic.sans, generic("system-ui").?);
    try std.testing.expect(generic("-apple-system") == null);
    try std.testing.expect(generic("blinkmacsystemfont") == null);
    try std.testing.expectEqual(Generic.serif, generic("Serif").?);
    try std.testing.expectEqual(Generic.mono, generic("monospace").?);
    try std.testing.expect(generic("Segoe UI") == null);
    try std.testing.expect(generic("Roboto") == null);
}

test "families: a list resolves to its first entry that names something" {
    // Reddit's stack: Apple's names for its system face, Segoe UI and
    // Roboto are passed over, and Helvetica Neue is reached.
    const reddit = [_][]const u8{ "-apple-system", "BlinkMacSystemFont", "Segoe UI", "Roboto", "Helvetica Neue", "Arial", "sans-serif" };
    try std.testing.expectEqual(Choice{ .family = .arimo }, resolve(&reddit, {}, noWeb, none_skipped));
    // system-ui is the system's own face, wherever it stands.
    try std.testing.expectEqual(Choice{ .generic = .sans }, resolve(&[_][]const u8{ "system-ui", "Arial" }, {}, noWeb, none_skipped));
    const georgia = [_][]const u8{ "Georgia", "Times New Roman", "serif" };
    try std.testing.expectEqual(Choice{ .family = .tinos }, resolve(&georgia, {}, noWeb, none_skipped));
    try std.testing.expectEqual(Choice{ .generic = .serif }, resolve(&[_][]const u8{"serif"}, {}, noWeb, none_skipped));
    try std.testing.expectEqual(Choice{ .generic = .mono }, resolve(&[_][]const u8{ "Menlo", "monospace", "Courier New" }, {}, noWeb, none_skipped));
    try std.testing.expectEqual(Choice.none, resolve(&[_][]const u8{ "Segoe UI", "Roboto" }, {}, noWeb, none_skipped));
    try std.testing.expectEqual(Choice.none, resolve(&[_][]const u8{}, {}, noWeb, none_skipped));
    // A family whose faces cannot be had is passed over: the next entry.
    var skip = none_skipped;
    skip[@intFromEnum(Family.arimo)] = true;
    try std.testing.expectEqual(Choice{ .family = .tinos }, resolve(&[_][]const u8{ "Arial", "Times" }, {}, noWeb, skip));
    skip[@intFromEnum(Family.tinos)] = true;
    try std.testing.expectEqual(Choice{ .generic = .sans }, resolve(&[_][]const u8{ "Arial", "serif" }, {}, noWeb, skip));
    // A page's own face by a built-in name wins over the built-in.
    const Pages = struct {
        fn web(_: void, n: []const u8) ?usize {
            return if (std.ascii.eqlIgnoreCase(n, "Arial")) 3 else null;
        }
    };
    try std.testing.expectEqual(Choice{ .web = 3 }, resolve(&[_][]const u8{ "Helvetica Neue2", "Arial" }, {}, Pages.web, none_skipped));
}

test "families: styles and files" {
    try std.testing.expectEqual(Style.regular, Style.of(400, false));
    try std.testing.expectEqual(Style.regular, Style.of(500, false));
    try std.testing.expectEqual(Style.bold, Style.of(600, false));
    try std.testing.expectEqual(Style.bold, Style.of(700, false));
    try std.testing.expectEqual(Style.italic, Style.of(400, true));
    try std.testing.expectEqual(Style.bold_italic, Style.of(900, true));
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("Arimo-BoldItalic.ttf", (Face{ .family = .arimo, .style = .bold_italic }).file(&buf));
    try std.testing.expectEqualStrings("Caladea-Regular.ttf", (Face{ .family = .caladea, .style = .regular }).file(&buf));
    for (0..Face.count) |i| try std.testing.expectEqual(i, Face.at(i).?.index());
    try std.testing.expect(Face.at(Face.count) == null);
}
