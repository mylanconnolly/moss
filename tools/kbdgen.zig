//! kbdgen — the keyboard layouts and the Compose table, from the vendored
//! X keyboard data, into
//! the compact `assets/keyboard/layouts.db` that only keysvc maps
//! (`keymap.Db` reads it; `keymap.Db.Writer` is this tool's writer, so the
//! two cannot drift).
//!
//! Not moss's own data, and credited where it is kept (each directory
//! holds its project's licence verbatim and a README saying what was
//! taken): third_party/xkeyboard-config/ (the layouts' symbol files,
//! release 2.49), third_party/xorgproto/ (keysymdef.h: keysym names to
//! code points, release 2026.1), third_party/libX11/ (the Compose
//! tables, release 1.8.14). The notices ship beside the database, in
//! assets/licenses/.
//!
//! Run offline of the hermetic build, then commit the blob:
//!   zig build kbdgen
//!
//! What it takes from a layout: levels 1 to 4 of each key on the main
//! block (group 1), how Caps Lock acts on it (its xkb type, or for a key
//! with none the rule xkb applies: a lower and upper case pair is a
//! letter), its dead keys, and whether Right Alt is Level 3 (an include of
//! `level3(...)`). Modifier, group, keypad and Level 5 includes are the
//! seat's own (keysvc) and are not read. From the Compose tables: every
//! sequence of up to four keys that makes one character.

const std = @import("std");
const keymap = @import("keymap");

/// The layouts shipped, in the order the Keyboard settings list them:
/// the xkb name (file and variant), the indicator's label, and whether
/// its letters are Latin (shortcuts match its own letters; otherwise its
/// US companion's).
const Spec = struct { name: []const u8, label: []const u8, latin: bool = true };
const specs = [_]Spec{
    .{ .name = "us", .label = "EN" },
    .{ .name = "us(intl)", .label = "INTL" },
    .{ .name = "gb", .label = "UK" },
    .{ .name = "de", .label = "DE" },
    .{ .name = "fr", .label = "FR" },
    .{ .name = "es", .label = "ES" },
    .{ .name = "it", .label = "IT" },
    .{ .name = "pt", .label = "PT" },
    .{ .name = "se", .label = "SV" },
    .{ .name = "no", .label = "NO" },
    .{ .name = "dk", .label = "DA" },
    .{ .name = "fi", .label = "FI" },
    .{ .name = "pl", .label = "PL" },
    .{ .name = "cz", .label = "CS" },
    .{ .name = "tr", .label = "TR" },
    .{ .name = "us(dvorak)", .label = "DV" },
    .{ .name = "us(colemak)", .label = "CO" },
    .{ .name = "gr", .label = "ΕΛ", .latin = false },
    .{ .name = "ru", .label = "РУ", .latin = false },
    .{ .name = "il", .label = "עב", .latin = false },
    .{ .name = "ara", .label = "عر", .latin = false },
    .{ .name = "ir", .label = "فا", .latin = false },
    .{ .name = "pk", .label = "اُر", .latin = false },
    .{ .name = "am", .label = "ՀԱ", .latin = false },
    .{ .name = "ge", .label = "ქა", .latin = false },
    .{ .name = "th", .label = "ไท", .latin = false },
    .{ .name = "in(deva)", .label = "हि", .latin = false },
    .{ .name = "in(ben_inscript)", .label = "বা", .latin = false },
    .{ .name = "in(guj)", .label = "ગુ", .latin = false },
    .{ .name = "in(guru)", .label = "ਪੰ", .latin = false },
    .{ .name = "in(kan)", .label = "ಕ", .latin = false },
    .{ .name = "in(mal)", .label = "മ", .latin = false },
    .{ .name = "in(ori)", .label = "ଓ", .latin = false },
    .{ .name = "in(tam)", .label = "த", .latin = false },
    .{ .name = "in(tel)", .label = "తె", .latin = false },
    .{ .name = "et", .label = "አማ", .latin = false },
};

/// Includes that are the seat's business, not a layout's symbols.
const skipped_files = [_][]const u8{ "level5", "group", "shift", "keypad", "kpdl", "capslock", "ctrl", "compose", "altwin", "srvr_ctrl", "inet", "pc", "lv3", "terminate", "eurosign_lv5", "level2" };

/// xkb key names to evdev codes, for the keys a layout defines.
fn keyCode(name: []const u8) ?u16 {
    const fixed = [_]struct { []const u8, u16 }{
        .{ "TLDE", 41 }, .{ "BKSL", 43 }, .{ "AC12", 43 }, .{ "LSGT", 86 }, .{ "SPCE", 57 },
        .{ "AB11", 89 }, .{ "AE13", 124 }, .{ "KPDL", 83 },
    };
    for (fixed) |f| if (std.mem.eql(u8, f[0], name)) return f[1];
    if (name.len != 4) return null;
    const row = name[0..2];
    const n = std.fmt.parseInt(u16, name[2..4], 10) catch return null;
    if (n == 0) return null;
    if (std.mem.eql(u8, row, "AE") and n <= 12) return 1 + n;
    if (std.mem.eql(u8, row, "AD") and n <= 12) return 15 + n;
    if (std.mem.eql(u8, row, "AC") and n <= 11) return 29 + n;
    if (std.mem.eql(u8, row, "AB") and n <= 10) return 43 + n;
    return null;
}

// ------------------------------------------------------------- keysyms

var keysyms: std.StringHashMapUnmanaged(keymap.Sym) = .empty;
var gpa: std.mem.Allocator = undefined;

/// keysymdef.h: `#define XK_name 0xvalue /* U+XXXX NAME */`.
fn loadKeysyms(text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "#define XK_")) continue;
        var it = std.mem.tokenizeAny(u8, line[11..], " \t");
        const name = it.next() orelse continue;
        const val_s = it.next() orelse continue;
        const val = std.fmt.parseInt(u32, val_s, 0) catch continue;
        var sym: keymap.Sym = 0;
        if (std.mem.indexOf(u8, line, "/* U+") orelse std.mem.indexOf(u8, line, "/*<U+")) |at| {
            const start = std.mem.indexOfPos(u8, line, at, "U+").? + 2;
            var end = start;
            while (end < line.len and std.ascii.isHex(line[end])) end += 1;
            sym = std.fmt.parseInt(u32, line[start..end], 16) catch 0;
        } else if (val >= 0x1000000) {
            sym = val - 0x1000000;
        } else if ((val >= 0x20 and val < 0x7f) or (val >= 0xa0 and val < 0x100)) {
            sym = val;
        } else if (val >= 0xfe50 and val <= 0xfe9f) {
            sym = deadSym(val);
        }
        if (sym == 0) continue;
        const gop = try keysyms.getOrPut(gpa, try gpa.dupe(u8, name));
        if (!gop.found_existing) gop.value_ptr.* = sym;
    }
}

/// A dead keysym (0xfe50..): its combining mark where it has one (so the
/// seat can type its spacing form), else its own number above Unicode.
fn deadSym(val: u32) keymap.Sym {
    const marks = [_]struct { u32, u32 }{
        .{ 0xfe50, 0x300 }, .{ 0xfe51, 0x301 }, .{ 0xfe52, 0x302 }, .{ 0xfe53, 0x303 },
        .{ 0xfe54, 0x304 }, .{ 0xfe55, 0x306 }, .{ 0xfe56, 0x307 }, .{ 0xfe57, 0x308 },
        .{ 0xfe58, 0x30a }, .{ 0xfe59, 0x30b }, .{ 0xfe5a, 0x30c }, .{ 0xfe5b, 0x327 },
        .{ 0xfe5c, 0x328 }, .{ 0xfe5d, 0x345 }, .{ 0xfe60, 0x323 }, .{ 0xfe61, 0x309 },
        .{ 0xfe62, 0x31b }, .{ 0xfe63, 0x335 }, .{ 0xfe64, 0x313 }, .{ 0xfe65, 0x314 },
        .{ 0xfe66, 0x30f }, .{ 0xfe67, 0x325 }, .{ 0xfe68, 0x331 }, .{ 0xfe69, 0x32d },
        .{ 0xfe6a, 0x330 }, .{ 0xfe6b, 0x32e }, .{ 0xfe6c, 0x324 }, .{ 0xfe6d, 0x311 },
        .{ 0xfe6e, 0x326 },
    };
    for (marks) |m| if (m[0] == val) return keymap.dead | m[1];
    return keymap.dead | (0x110000 + (val & 0xffff));
}

fn symOf(name: []const u8) ?keymap.Sym {
    if (std.mem.eql(u8, name, "none") or std.mem.eql(u8, name, "NoSymbol") or std.mem.eql(u8, name, "VoidSymbol")) return 0;
    if (std.mem.eql(u8, name, "Multi_key")) return keymap.multi;
    if (name.len >= 5 and name[0] == 'U') {
        if (std.fmt.parseInt(u32, name[1..], 16)) |v| return v else |_| {}
    }
    if (std.mem.startsWith(u8, name, "0x")) {
        const v = std.fmt.parseInt(u32, name[2..], 16) catch return null;
        return if (v >= 0x1000000) v - 0x1000000 else null;
    }
    return keysyms.get(name);
}

// ------------------------------------------------------- symbol files

const Tok = struct { kind: enum { word, str, key, punct }, text: []const u8 };

fn tokenize(text: []const u8, out: *std.ArrayList(Tok)) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
        } else if (c == '/' and i + 1 < text.len and text[i + 1] == '/') {
            while (i < text.len and text[i] != '\n') i += 1;
        } else if (c == '#') {
            while (i < text.len and text[i] != '\n') i += 1;
        } else if (c == '/' and i + 1 < text.len and text[i + 1] == '*') {
            i = (std.mem.indexOfPos(u8, text, i + 2, "*/") orelse text.len - 2) + 2;
        } else if (c == '"') {
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, '"') orelse text.len;
            try out.append(gpa, .{ .kind = .str, .text = text[i + 1 .. end] });
            i = end + 1;
        } else if (c == '<') {
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, '>') orelse text.len;
            try out.append(gpa, .{ .kind = .key, .text = text[i + 1 .. end] });
            i = end + 1;
        } else if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.') {
            var end = i;
            while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '.')) end += 1;
            try out.append(gpa, .{ .kind = .word, .text = text[i..end] });
            i = end;
        } else {
            try out.append(gpa, .{ .kind = .punct, .text = text[i .. i + 1] });
            i += 1;
        }
    }
}

const KeyDef = struct { syms: [4]?keymap.Sym = .{ null, null, null, null }, type_name: ?[]const u8 = null };
const Built = struct {
    keys: [keymap.max_code]KeyDef = @splat(.{}),
    level3: bool = false,
    name: ?[]const u8 = null,
};

var symbols_dir: std.Io.Dir = undefined;
var io: std.Io = undefined;
var files_read: std.StringArrayHashMapUnmanaged(void) = .empty;

fn readSymbols(file: []const u8) ![]const u8 {
    try files_read.put(gpa, try gpa.dupe(u8, file), {});
    return symbols_dir.readFileAlloc(io, file, gpa, .limited(1 << 20));
}

/// Apply `file(variant)` (its default variant when none is named) to `b`.
fn apply(b: *Built, ref: []const u8, depth: u32) anyerror!void {
    if (depth > 12) return error.IncludeLoop;
    var file = ref;
    var variant: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, ref, '(')) |p| {
        file = ref[0..p];
        variant = ref[p + 1 .. std.mem.indexOfScalarPos(u8, ref, p, ')') orelse ref.len];
    }
    if (std.mem.eql(u8, file, "level3")) {
        // Which key is Level 3 is the seat's (Right Alt); that there is
        // one is the layout's.
        b.level3 = true;
        return;
    }
    for (skipped_files) |s| if (std.mem.eql(u8, s, file)) return;
    const text = readSymbols(file) catch |e| {
        std.log.warn("kbdgen: {s}: {s} (included as {s})", .{ file, @errorName(e), ref });
        return;
    };
    var toks: std.ArrayList(Tok) = .empty;
    try tokenize(text, &toks);
    const t = toks.items;
    // Find the block: `xkb_symbols "variant" {`, or the one marked
    // `default` when no variant is named.
    var i: usize = 0;
    var start: ?usize = null;
    var first: ?usize = null;
    while (i < t.len) : (i += 1) {
        if (t[i].kind != .word or !std.mem.eql(u8, t[i].text, "xkb_symbols")) continue;
        if (i + 2 >= t.len or t[i + 1].kind != .str) continue;
        if (first == null) first = i + 3;
        var is_default = false;
        var k = i;
        while (k > 0 and t[k - 1].kind == .word and !std.mem.eql(u8, t[k - 1].text, "xkb_symbols")) : (k -= 1) {
            if (std.mem.eql(u8, t[k - 1].text, "default")) is_default = true;
            if (k > 1 and t[k - 2].kind == .punct) break;
        }
        if ((variant != null and std.mem.eql(u8, t[i + 1].text, variant.?)) or (variant == null and is_default)) {
            start = i + 3;
            break;
        }
    }
    const at = start orelse (if (variant == null) first else null) orelse {
        std.log.warn("kbdgen: no variant {s} in {s}", .{ variant orelse "(default)", file });
        return error.NoVariant;
    };
    try block(b, t, at, depth);
}

fn block(b: *Built, t: []const Tok, from: usize, depth: u32) !void {
    var i = from;
    var default_type: ?[]const u8 = null;
    while (i < t.len) {
        const tok = t[i];
        if (tok.kind == .punct and tok.text[0] == '}') return;
        if (tok.kind == .word and (std.mem.eql(u8, tok.text, "include") or std.mem.eql(u8, tok.text, "augment") or std.mem.eql(u8, tok.text, "override") or std.mem.eql(u8, tok.text, "replace")) and i + 1 < t.len and t[i + 1].kind == .str) {
            var parts = std.mem.tokenizeAny(u8, t[i + 1].text, "+|");
            while (parts.next()) |p| try apply(b, p, depth + 1);
            i += 2;
            continue;
        }
        if (tok.kind == .word and std.mem.eql(u8, tok.text, "name")) {
            // name[Group1] = "...";
            var k = i;
            while (k < t.len and t[k].kind != .str) k += 1;
            if (k < t.len and b.name == null) b.name = t[k].text;
            i = skipStatement(t, i);
            continue;
        }
        if (tok.kind == .word and std.mem.eql(u8, tok.text, "key.type")) {
            var k = i;
            while (k < t.len and t[k].kind != .str) k += 1;
            if (k < t.len) default_type = t[k].text;
            i = skipStatement(t, i);
            continue;
        }
        if (tok.kind == .word and std.mem.eql(u8, tok.text, "key") and i + 1 < t.len and t[i + 1].kind == .key) {
            i = try keyStatement(b, t, i + 1, default_type);
            continue;
        }
        if (tok.kind == .word and std.mem.eql(u8, tok.text, "modifier_map")) {
            i = skipStatement(t, i);
            continue;
        }
        i += 1;
    }
}

fn skipStatement(t: []const Tok, from: usize) usize {
    var i = from;
    var nest: i32 = 0;
    while (i < t.len) : (i += 1) {
        if (t[i].kind != .punct) continue;
        switch (t[i].text[0]) {
            '{' => nest += 1,
            '}' => nest -= 1,
            ';' => if (nest <= 0) return i + 1,
            else => {},
        }
    }
    return i;
}

/// `<NAME> { [ a, b, c, d ], type[Group1] = "X" ... };`
fn keyStatement(b: *Built, t: []const Tok, at: usize, default_type: ?[]const u8) !usize {
    const end = skipStatement(t, at);
    const code = keyCode(t[at].text) orelse return end;
    var def: KeyDef = .{ .type_name = default_type };
    var i = at + 1;
    var got_group = false;
    while (i < end) : (i += 1) {
        const tok = t[i];
        if (tok.kind == .word and std.mem.startsWith(u8, tok.text, "type")) {
            var k = i;
            while (k < end and t[k].kind != .str) k += 1;
            if (k < end) def.type_name = t[k].text;
            i = k;
            continue;
        }
        if (tok.kind == .word and (std.mem.startsWith(u8, tok.text, "actions") or std.mem.startsWith(u8, tok.text, "virtualMods") or std.mem.startsWith(u8, tok.text, "vmods"))) {
            // Skip its bracketed list.
            var k = i;
            while (k < end and !(t[k].kind == .punct and t[k].text[0] == '[')) k += 1;
            var nest: i32 = 0;
            while (k < end) : (k += 1) {
                if (t[k].kind != .punct) continue;
                if (t[k].text[0] == '[') nest += 1;
                if (t[k].text[0] == ']') {
                    nest -= 1;
                    if (nest == 0) break;
                }
            }
            i = k;
            continue;
        }
        if (tok.kind == .punct and tok.text[0] == '[' and !got_group) {
            got_group = true;
            var level: usize = 0;
            var k = i + 1;
            while (k < end and !(t[k].kind == .punct and t[k].text[0] == ']')) : (k += 1) {
                if (t[k].kind == .punct and t[k].text[0] == ',') {
                    level += 1;
                    continue;
                }
                if (t[k].kind != .word) continue;
                if (level < 4) def.syms[level] = symOf(t[k].text) orelse 0;
            }
            i = k;
            continue;
        }
        if (tok.kind == .punct and tok.text[0] == '[' and got_group) {
            // A second group: not ours.
            while (i < end and !(t[i].kind == .punct and t[i].text[0] == ']')) i += 1;
        }
    }
    const into = &b.keys[code];
    for (def.syms, 0..) |s, l| if (s) |v| {
        into.syms[l] = v;
    };
    if (got_group) {
        // A key redefined with fewer levels than before loses the rest
        // only when it names a type that has fewer.
        into.type_name = def.type_name;
    }
    return end;
}

// --------------------------------------------------------------- caps

/// A lower and upper case pair, as Caps Lock pairs them: the scripts
/// with case, by their fixed offsets.
fn casePair(lo: u32, up: u32) bool {
    if (lo == up or lo == 0 or up == 0 or keymap.isDead(lo) or keymap.isDead(up)) return false;
    if (lo >= 'a' and lo <= 'z') return up == lo - 32;
    if (lo >= 0xe0 and lo <= 0xfe and lo != 0xf7) return up == lo - 32;
    if (lo == 0xff) return up == 0x178;
    if (lo == 0x131) return up == 'I'; // dotless i
    if (lo == 'i' and up == 0x130) return true;
    if (lo >= 0x100 and lo <= 0x24f) return up + 1 == lo or up + 2 == lo;
    if (lo >= 0x3b1 and lo <= 0x3c9) return up == lo - 32 or (lo == 0x3c2 and up == 0x3a3);
    if (lo >= 0x3ac and lo <= 0x3ce) return up == lo - 38 or up == lo - 37 or up == lo - 63 or up == lo - 64;
    if (lo >= 0x430 and lo <= 0x44f) return up == lo - 32;
    if (lo >= 0x450 and lo <= 0x45f) return up == lo - 80;
    if (lo >= 0x460 and lo <= 0x52f) return up + 1 == lo;
    if (lo >= 0x561 and lo <= 0x586) return up == lo - 48;
    if (lo >= 0x10d0 and lo <= 0x10ff) return up == lo + 0x1c90 - 0x10d0;
    return false;
}

fn capsOf(d: KeyDef) keymap.Caps {
    const s = [4]u32{ d.syms[0] orelse 0, d.syms[1] orelse 0, d.syms[2] orelse 0, d.syms[3] orelse 0 };
    if (d.type_name) |ty| {
        if (std.mem.indexOf(u8, ty, "SEMIALPHABETIC") != null) return .two;
        if (std.mem.startsWith(u8, ty, "FOUR_LEVEL_ALPHABETIC") or std.mem.startsWith(u8, ty, "EIGHT_LEVEL_ALPHABETIC")) return .four;
        if (std.mem.eql(u8, ty, "ALPHABETIC")) return .two;
        if (std.mem.indexOf(u8, ty, "ALPHABETIC") == null and std.mem.indexOf(u8, ty, "LOCK") == null) return .none;
    }
    const first = casePair(s[0], s[1]);
    const second = casePair(s[2], s[3]);
    if (first and second) return .four;
    if (first) return .two;
    return .none;
}

// ------------------------------------------------------------ Compose

fn loadCompose(text: []const u8, out: *std.ArrayList(keymap.Seq)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var skipped: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] != '<') continue;
        const colon = std.mem.indexOf(u8, line, ":") orelse continue;
        var seq: keymap.Seq = .{};
        var n: usize = 0;
        var ok = true;
        var it = std.mem.tokenizeAny(u8, line[0..colon], " \t");
        while (it.next()) |k| {
            if (k.len < 3 or k[0] != '<' or k[k.len - 1] != '>') {
                ok = false;
                break;
            }
            const s = symOf(k[1 .. k.len - 1]) orelse {
                ok = false;
                break;
            };
            if (s == 0 or n == keymap.max_seq) {
                ok = false;
                break;
            }
            seq.keys[n] = s;
            n += 1;
        }
        // The result: one character in quotes.
        const q0 = std.mem.indexOfScalarPos(u8, line, colon, '"') orelse continue;
        var q1 = q0 + 1;
        while (q1 < line.len and !(line[q1] == '"' and line[q1 - 1] != '\\')) q1 += 1;
        var str = line[q0 + 1 .. @min(q1, line.len)];
        if (str.len == 2 and str[0] == '\\') str = str[1..];
        const view = std.unicode.Utf8View.init(str) catch {
            skipped += 1;
            continue;
        };
        var cps = view.iterator();
        const cp = cps.nextCodepoint() orelse continue;
        if (cps.nextCodepoint() != null or !ok or n < 2) {
            skipped += 1;
            continue;
        }
        seq.out = cp;
        try out.append(gpa, seq);
    }
}

fn seqLess(_: void, a: keymap.Seq, b: keymap.Seq) bool {
    for (a.keys, b.keys) |x, y| {
        if (x != y) return x < y;
    }
    return false;
}

// --------------------------------------------------------------- main

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    gpa = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const out_path = args.next() orelse return usage();
    const symbols_path = args.next() orelse return usage();
    const keysymdef_path = args.next() orelse return usage();
    const compose_dir = args.next() orelse return usage();
    const golden_path = args.next();

    const keysymdef = try cwd.readFileAlloc(io, keysymdef_path, gpa, .limited(1 << 20));
    try loadKeysyms(keysymdef);
    symbols_dir = try cwd.openDir(io, symbols_path, .{});

    var w: keymap.Db.Writer = .{ .gpa = gpa };
    var golden: std.ArrayList(u8) = .empty;
    for (specs) |spec| {
        var b: Built = .{};
        // pc's keys first, as xkb's rules put them under every layout:
        // the ISO key's four levels and the space bar.
        b.keys[86].syms = .{ '<', '>', '|', 0xa6 };
        b.keys[57].syms = .{ ' ', null, null, null };
        try apply(&b, spec.name, 0);
        var l: keymap.Layout = .{ .level3 = b.level3, .latin = spec.latin };
        keymap.Layout.set(&l.name, &l.name_len, spec.name);
        keymap.Layout.set(&l.label, &l.label_len, spec.label);
        var nkeys: usize = 0;
        for (b.keys, 0..) |d, code| {
            const syms = [4]u32{ d.syms[0] orelse 0, d.syms[1] orelse 0, d.syms[2] orelse 0, d.syms[3] orelse 0 };
            if (syms[0] == 0 and syms[1] == 0 and syms[2] == 0 and syms[3] == 0) continue;
            l.keys[code] = .{ .syms = syms, .caps = capsOf(d) };
            nkeys += 1;
        }
        try w.layout(&l);
        std.log.info("kbdgen: {s} \"{s}\": {d} keys{s}", .{ spec.name, b.name orelse "?", nkeys, if (b.level3) ", Level 3" else "" });
        // The golden values: every key's four levels and its Caps, as
        // text, so a test can read what the database must say.
        for (l.keys, 0..) |k, code| {
            if (k.syms[0] == 0 and k.syms[1] == 0 and k.syms[2] == 0 and k.syms[3] == 0) continue;
            try golden.print(gpa, "{s} {d} {x} {x} {x} {x} {d}\n", .{ spec.name, code, k.syms[0], k.syms[1], k.syms[2], k.syms[3], @intFromEnum(k.caps) });
        }
    }

    var seqs: std.ArrayList(keymap.Seq) = .empty;
    for ([_][]const u8{ "Compose.en_US.UTF-8", "Compose.am_ET.UTF-8" }) |f| {
        const text = try cwd.readFileAlloc(io, try std.fmt.allocPrint(gpa, "{s}/{s}", .{ compose_dir, f }), gpa, .limited(4 << 20));
        try loadCompose(text, &seqs);
    }
    std.mem.sort(keymap.Seq, seqs.items, {}, seqLess);
    // A sequence the later table repeats keeps its first result.
    var uniq: std.ArrayList(keymap.Seq) = .empty;
    for (seqs.items) |s| {
        if (uniq.items.len > 0 and std.mem.eql(u32, &uniq.items[uniq.items.len - 1].keys, &s.keys)) continue;
        try uniq.append(gpa, s);
    }
    w.compose = uniq.items;
    const bytes = try w.finish();
    try cwd.writeFile(io, .{ .sub_path = out_path, .data = bytes });
    std.log.info("kbdgen: {d} layouts, {d} Compose sequences, {d} bytes -> {s}", .{ specs.len, uniq.items.len, bytes.len, out_path });
    if (golden_path) |g| try cwd.writeFile(io, .{ .sub_path = g, .data = golden.items });
    var fit = files_read.iterator();
    var names: std.ArrayList(u8) = .empty;
    while (fit.next()) |e| try names.print(gpa, " {s}", .{e.key_ptr.*});
    std.log.info("kbdgen: symbol files read:{s}", .{names.items});
    return 0;
}

fn usage() u8 {
    std.log.err("usage: kbdgen OUT.db SYMBOLS_DIR KEYSYMDEF.h COMPOSE_DIR [GOLDEN.txt]", .{});
    return 2;
}
