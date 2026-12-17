//! The seat's keyboard, as pure state: physical keys (Linux evdev codes,
//! which every driver here speaks) in, key events out. A layout turns a
//! key into a character by level (Shift, Level 3, Caps Lock); dead keys
//! and the Compose key build one character from several presses; the
//! shortcut table turns chords into the seat's private actions (matched
//! on the character a key is printed with, not where it sits); a held
//! key repeats; the accessibility filters (sticky, slow and bounce keys)
//! stand in front of it all. Time is the caller's: every entry point
//! takes `now` in milliseconds and `nextDue` says when to call `tick`.
//!
//! No syscalls: keysvc (user/keysvc.zig) wraps it, and the host tests
//! drive it with a clock of their own. It imports only `std`, so the
//! shared module (the wire) can carry its action registry and its event
//! word to every program (`shared.keyboard`), and the toolkit never
//! sees it.
const std = @import("std");

// ------------------------------------------------------------ the word

/// One key event, as it travels from keysvc to the compositor and from
/// the compositor to a window that asked for rich keys: one 64-bit word.
///
///   bits  0..20  code point produced (NFC, precomposed; 0 for none)
///   bits 21..28  action (the seat's private keys, 128..255; 0 for none)
///   bits 29..37  physical key (evdev code)
///   bits 38..45  modifiers (`Mods`)
///   bits 46..47  phase (`Phase`)
///   bit  48      a dead key or Compose sequence is pending after this
///   bit  49      the code point came from a dead key or Compose
///   bits 50..55  the active layout's input method (0: none; stage 2)
///   bits 56..63  zero (reserved)
pub const Event = struct {
    cp: u21 = 0,
    action: u8 = 0,
    code: u9 = 0,
    mods: Mods = .{},
    phase: Phase = .press,
    dead_pending: bool = false,
    composed: bool = false,
    im: u6 = 0,

    pub fn pack(e: Event) u64 {
        return @as(u64, e.cp) |
            @as(u64, e.action) << 21 |
            @as(u64, e.code) << 29 |
            @as(u64, @as(u8, @bitCast(e.mods))) << 38 |
            @as(u64, @intFromEnum(e.phase)) << 46 |
            @as(u64, @intFromBool(e.dead_pending)) << 48 |
            @as(u64, @intFromBool(e.composed)) << 49 |
            @as(u64, e.im) << 50;
    }
    pub fn unpack(w: u64) Event {
        return .{
            .cp = @truncate(w),
            .action = @truncate(w >> 21),
            .code = @truncate(w >> 29),
            .mods = @bitCast(@as(u8, @truncate(w >> 38))),
            .phase = @enumFromInt(@as(u2, @truncate(w >> 46))),
            .dead_pending = (w >> 48) & 1 != 0,
            .composed = (w >> 49) & 1 != 0,
            .im = @truncate(w >> 50),
        };
    }

    /// Text this event types into a field: a printable code point, no
    /// action, and no Control, Alt or Meta held (Level 3 and Shift are
    /// part of the character). Null when it types nothing.
    pub fn text(e: Event) ?u21 {
        if (e.phase == .release or e.action != 0) return null;
        if (e.mods.ctrl or e.mods.alt or e.mods.meta) return null;
        if (e.cp < 32 or e.cp == 127 or (e.cp >= 0x80 and e.cp < 0xa0)) return null;
        return e.cp;
    }

    /// The byte a window that never asked for rich keys gets (the wire's
    /// `kind` 0, unchanged since before keysvc): an action, a control
    /// code, printable ASCII, or nothing (0) — a release, a modifier, a
    /// character beyond ASCII, an Alt or Meta chord with no action.
    /// Page Up and Page Down are still 0x1e and 0x1f there.
    pub fn legacy(e: Event) u8 {
        if (e.phase == .release) return 0;
        switch (e.action) {
            0 => {},
            action.page_up => return 0x1e,
            action.page_down => return 0x1f,
            else => return e.action,
        }
        if (e.cp == 0 or e.cp >= 128) return 0;
        if (e.mods.ctrl and e.cp < 32 and e.cp != 8 and e.cp != 9 and e.cp != 10 and e.cp != 27) return @intCast(e.cp);
        if (e.mods.alt or e.mods.meta) return 0;
        return @intCast(e.cp);
    }
};

pub const Phase = enum(u2) { press = 0, repeat = 1, release = 2 };

/// The modifier byte: what is held (Shift, Control, Alt, Meta, Level 3)
/// and the lock states (Caps, Num).
pub const Mods = packed struct(u8) {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,
    level3: bool = false,
    caps: bool = false,
    num: bool = false,
    _: u1 = 0,
};

// ------------------------------------------------- the action registry

/// The seat's private keys: what a chord means to a window rather than
/// a character. 128..255 so they never collide with ASCII; 180..211 are
/// a custom menu's application keys (`shared.menus.app_item_base` +
/// item index), which no chord produces. The one registry: the wire
/// (`shared.keyboard`) re-exports it.
pub const action = struct {
    pub const switch_window = 128;
    pub const back_tab = 129;
    pub const home = 130;
    pub const end = 131;
    pub const delete = 132;
    pub const word_left = 133;
    pub const word_right = 134;
    pub const select_all = 135;
    pub const select_left = 136;
    pub const select_right = 137;
    pub const select_home = 138;
    pub const select_end = 139;
    pub const select_word_left = 140;
    pub const select_word_right = 141;
    pub const delete_word = 142;
    pub const up = 143;
    pub const down = 144;
    pub const left = 145;
    pub const right = 146;

    pub const copy = 147;
    pub const cut = 148;
    pub const paste = 149;
    pub const undo = 150;
    pub const redo = 151;

    // Window-level document actions, never forwarded as literal terminal bytes.
    pub const new_document = 152;
    pub const open_document = 153;
    pub const save_document = 154;
    pub const save_as = 155;
    pub const find = 156;
    pub const close_window = 157;
    pub const doc_home = 158;
    pub const doc_end = 159;
    pub const select_up = 160;
    pub const select_down = 161;
    pub const select_doc_home = 162;
    pub const select_doc_end = 163;
    // Actions only a menu sends: no chord produces them, but they travel the
    // same key channel as the chords beside them (a window sees "Minimize" the
    // way it sees Cmd-W), so they live in this registry to keep the codes apart.
    pub const minimize = 164;
    pub const enclosing_folder = 165;
    pub const refresh = 166;
    pub const home_folder = 167;
    pub const menu_focus = 168;
    pub const next_tab = 169;
    pub const previous_tab = 170;
    pub const close_all = 171;
    pub const launcher = 172;
    // The editor's line commands and replace (medit's chords): Cmd-/,
    // Shift-Cmd-D, Shift-Cmd-K, Alt-Up/Down, Alt-Cmd-F, Cmd-Enter.
    pub const toggle_comment = 173;
    pub const duplicate_line = 174;
    pub const delete_line = 175;
    pub const move_line_up = 178;
    pub const move_line_down = 179;
    pub const replace = 212;
    pub const replace_all = 213;
    /// Alt-D: the word after the caret (Emacs M-d).
    pub const delete_word_right = 214;
    /// Shift Cmd N: a new folder (a file manager's; Cmd N stays New).
    pub const new_folder = 215;
    /// F2: rename the selection (a file manager's).
    pub const rename_item = 216;
    /// F8 and Shift F8: the next and the previous problem in a document (an
    /// editor's diagnostics).
    pub const next_problem = 217;
    pub const previous_problem = 218;
    /// Ctrl-Space: offer completion now (an editor's; it also opens by
    /// itself as a name is typed). Cmd-Space stays the launcher's.
    pub const complete = 219;
    pub const readonly_view = 176;
    pub const leave_view = 177;
    /// Page Up and Page Down, as actions of their own in a rich event
    /// (a legacy window still gets 0x1e and 0x1f, which Ctrl-^ and
    /// Ctrl-_ also are: the collision the rich event ends).
    pub const page_up = 220;
    pub const page_down = 221;
    /// The seat's layout changed (Control-Alt-Space, the top bar's
    /// menu, a session's list): keysvc to the compositor alone, which
    /// redraws the secure strip and tells no window.
    pub const layout_changed = 222;
};

// ---------------------------------------------------------- layouts

/// A key's symbol at one level: a code point, or (with `dead`) a dead
/// key, named by its combining mark (dead acute is `dead | 0x301`), or
/// the Compose key's own `multi`. 0 is nothing.
pub const Sym = u32;
pub const dead: Sym = 1 << 31;
pub const multi: Sym = dead | 0x1f_ffff;
pub fn isDead(s: Sym) bool {
    return s & dead != 0;
}

/// How Caps Lock acts on a key: not at all, on its first two levels
/// (a letter; xkb's ALPHABETIC and FOUR_LEVEL_SEMIALPHABETIC), or on
/// both pairs (FOUR_LEVEL_ALPHABETIC).
pub const Caps = enum(u8) { none = 0, two = 1, four = 2 };

pub const Key = struct {
    syms: [4]Sym = .{ 0, 0, 0, 0 },
    caps: Caps = .none,
};

pub const max_code = 256;
pub const name_bytes = 16;
pub const label_bytes = 12;

pub const Layout = struct {
    /// The xkb name ("us", "de", "fr", "ru", "in(deva)").
    name: [name_bytes]u8 = @splat(0),
    name_len: u8 = 0,
    /// What the indicator shows: a short label in the layout's own
    /// script ("EN", "DE", "РУ", "עב", "हि").
    label: [label_bytes]u8 = @splat(0),
    label_len: u8 = 0,
    keys: [max_code]Key = @splat(.{}),
    /// Right Alt is Level 3 (AltGr) on this layout.
    level3: bool = false,
    /// Its letters are Latin: shortcuts match its own letters. Otherwise
    /// they match `companion`'s (US positions unless the layout says).
    latin: bool = true,
    companion: [name_bytes]u8 = @splat(0),
    companion_len: u8 = 0,
    /// The input method this layout wants (stage 2); 0 for none.
    im: u6 = 0,

    pub fn nameStr(l: *const Layout) []const u8 {
        return l.name[0..l.name_len];
    }
    pub fn labelStr(l: *const Layout) []const u8 {
        return l.label[0..l.label_len];
    }
    pub fn companionStr(l: *const Layout) []const u8 {
        return if (l.companion_len == 0) "us" else l.companion[0..l.companion_len];
    }
    pub fn set(buf: anytype, len: *u8, s: []const u8) void {
        const n = @min(s.len, buf.len);
        @memcpy(buf[0..n], s[0..n]);
        len.* = @intCast(n);
    }
};

/// US English (xkb `us(basic)` with `pc`'s ISO key), built in: what the
/// tests and the database's absence give. Generated layouts come from
/// `assets/keyboard/layouts.db` (tools/kbdgen.zig, `Db`).
pub const us: Layout = blk: {
    @setEvalBranchQuota(20_000);
    var l: Layout = .{};
    Layout.set(&l.name, &l.name_len, "us");
    Layout.set(&l.label, &l.label_len, "EN");
    const rows = [_]struct { code: u16, lo: []const u8, hi: []const u8 }{
        .{ .code = 2, .lo = "1234567890-=", .hi = "!@#$%^&*()_+" },
        .{ .code = 16, .lo = "qwertyuiop[]", .hi = "QWERTYUIOP{}" },
        .{ .code = 30, .lo = "asdfghjkl;'`", .hi = "ASDFGHJKL:\"~" },
        .{ .code = 43, .lo = "\\zxcvbnm,./", .hi = "|ZXCVBNM<>?" },
    };
    for (rows) |r| for (r.lo, r.hi, 0..) |a, b, i| {
        l.keys[r.code + i] = .{ .syms = .{ a, b, 0, 0 }, .caps = if (a >= 'a' and a <= 'z') .two else .none };
    };
    l.keys[57] = .{ .syms = .{ ' ', 0, 0, 0 } };
    l.keys[86] = .{ .syms = .{ '<', '>', '|', 0xa6 } };
    break :blk l;
};

// ---------------------------------------------------------- Compose

/// A Compose (and dead key) table: sequences of up to `max_seq` symbols
/// and the one code point each makes, sorted by sequence so a prefix
/// is a range (`Db` holds one; tests make their own).
pub const max_seq = 4;
pub const Seq = struct {
    keys: [max_seq]Sym = .{ 0, 0, 0, 0 },
    out: u21 = 0,
    fn len(s: Seq) usize {
        var n: usize = 0;
        while (n < max_seq and s.keys[n] != 0) n += 1;
        return n;
    }
};
pub const Compose = struct {
    /// Read from bytes laid out as `Db` keeps them: per entry four
    /// little-endian u32 symbols, then the u32 result.
    bytes: []const u8 = &.{},

    pub const entry_bytes = 20;
    pub fn count(c: Compose) usize {
        return c.bytes.len / entry_bytes;
    }
    pub fn at(c: Compose, i: usize) Seq {
        const b = c.bytes[i * entry_bytes ..][0..entry_bytes];
        var s: Seq = .{ .out = @truncate(std.mem.readInt(u32, b[16..20], .little)) };
        for (0..max_seq) |k| s.keys[k] = std.mem.readInt(u32, b[k * 4 ..][0..4], .little);
        return s;
    }
    pub const Match = union(enum) { none, prefix, done: u21 };
    /// What `seq` is: a whole sequence (its result), the start of one,
    /// or neither.
    pub fn match(c: Compose, seq: []const Sym) Match {
        var lo: usize = 0;
        var hi: usize = c.count();
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (orderPrefix(c.at(mid).keys, seq) == .lt) lo = mid + 1 else hi = mid;
        }
        if (lo >= c.count()) return .none;
        const e = c.at(lo);
        if (orderPrefix(e.keys, seq) != .eq) return .none;
        if (e.len() == seq.len) return .{ .done = e.out };
        return .prefix;
    }
    /// Order an entry's keys against `seq`, comparing only `seq`'s
    /// length: equal means the entry starts with `seq`.
    fn orderPrefix(keys: [max_seq]Sym, seq: []const Sym) std.math.Order {
        for (seq, 0..) |s, i| {
            if (keys[i] < s) return .lt;
            if (keys[i] > s) return .gt;
        }
        return .eq;
    }
};

// ---------------------------------------------------------- the database

/// `assets/keyboard/layouts.db` (tools/kbdgen.zig writes it with
/// `Writer`, from data credited in third_party/xkeyboard-config/,
/// third_party/xorgproto/ and third_party/libX11/). Little-endian
/// throughout:
///
///   0   "MKBD", u32 version (1), u32 layouts, u32 compose entries,
///       u32 offset of the Compose table
///   20  per layout, a u32 offset of its record
///   record: name (16 bytes), label (12, UTF-8), companion (16), u8
///       flags (bit 0 Level 3, bit 1 Latin), u8 input method, u16 keys,
///       then per key: u8 code, u8 Caps, four u32 symbols (18 bytes)
///   Compose: entries of `Compose.entry_bytes`, sorted by sequence
pub const Db = struct {
    bytes: []const u8,
    n: usize,
    compose: Compose,

    pub const magic = "MKBD";
    pub const version = 1;
    const head = 20;
    const fixed = name_bytes + label_bytes + name_bytes + 4;
    const key_bytes = 18;

    pub fn init(bytes: []const u8) error{BadDb}!Db {
        if (bytes.len < head or !std.mem.eql(u8, bytes[0..4], magic)) return error.BadDb;
        if (rd(bytes, 4) != version) return error.BadDb;
        const n = rd(bytes, 8);
        const nc = rd(bytes, 12);
        const co = rd(bytes, 16);
        if (n > 256 or head + n * 4 > bytes.len) return error.BadDb;
        if (co > bytes.len or nc * Compose.entry_bytes > bytes.len - co) return error.BadDb;
        for (0..n) |i| {
            const off = rd(bytes, head + i * 4);
            if (off + fixed > bytes.len) return error.BadDb;
            const nk = std.mem.readInt(u16, bytes[off + fixed - 2 ..][0..2], .little);
            if (off + fixed + nk * key_bytes > bytes.len) return error.BadDb;
        }
        return .{ .bytes = bytes, .n = n, .compose = .{ .bytes = bytes[co..][0 .. nc * Compose.entry_bytes] } };
    }
    fn rd(b: []const u8, at: usize) usize {
        return std.mem.readInt(u32, b[at..][0..4], .little);
    }
    fn record(db: Db, i: usize) []const u8 {
        return db.bytes[rd(db.bytes, head + i * 4)..];
    }
    fn str(b: []const u8) []const u8 {
        return b[0 .. std.mem.indexOfScalar(u8, b, 0) orelse b.len];
    }
    pub fn name(db: Db, i: usize) []const u8 {
        return str(db.record(i)[0..name_bytes]);
    }
    pub fn label(db: Db, i: usize) []const u8 {
        return str(db.record(i)[name_bytes..][0..label_bytes]);
    }
    pub fn find(db: Db, want: []const u8) ?usize {
        for (0..db.n) |i| if (std.mem.eql(u8, db.name(i), want)) return i;
        return null;
    }
    /// Layout `i`, whole, into `l`.
    pub fn load(db: Db, i: usize, l: *Layout) void {
        const r = db.record(i);
        l.* = .{};
        Layout.set(&l.name, &l.name_len, str(r[0..name_bytes]));
        Layout.set(&l.label, &l.label_len, str(r[name_bytes..][0..label_bytes]));
        Layout.set(&l.companion, &l.companion_len, str(r[name_bytes + label_bytes ..][0..name_bytes]));
        const flags = r[fixed - 4];
        l.level3 = flags & 1 != 0;
        l.latin = flags & 2 != 0;
        l.im = @truncate(r[fixed - 3]);
        const nk = std.mem.readInt(u16, r[fixed - 2 ..][0..2], .little);
        for (0..nk) |k| {
            const e = r[fixed + k * key_bytes ..][0..key_bytes];
            const c = e[0];
            var key: Key = .{ .caps = std.enums.fromInt(Caps, e[1]) orelse .none };
            for (0..4) |s| key.syms[s] = std.mem.readInt(u32, e[2 + s * 4 ..][0..4], .little);
            l.keys[c] = key;
        }
    }

    /// The tool's side (host only: it allocates).
    pub const Writer = struct {
        gpa: std.mem.Allocator,
        records: std.ArrayList(u8) = .empty,
        offsets: std.ArrayList(u32) = .empty,
        compose: []const Seq = &.{},

        pub fn layout(w: *Writer, l: *const Layout) !void {
            try w.offsets.append(w.gpa, @intCast(w.records.items.len));
            var fixedb: [fixed]u8 = @splat(0);
            @memcpy(fixedb[0..l.name_len], l.nameStr());
            @memcpy(fixedb[name_bytes..][0..l.label_len], l.labelStr());
            @memcpy(fixedb[name_bytes + label_bytes ..][0..l.companion_len], l.companion[0..l.companion_len]);
            fixedb[fixed - 4] = @as(u8, @intFromBool(l.level3)) | @as(u8, @intFromBool(l.latin)) << 1;
            fixedb[fixed - 3] = l.im;
            var nk: u16 = 0;
            for (l.keys) |k| {
                if (k.syms[0] | k.syms[1] | k.syms[2] | k.syms[3] != 0) nk += 1;
            }
            std.mem.writeInt(u16, fixedb[fixed - 2 ..][0..2], nk, .little);
            try w.records.appendSlice(w.gpa, &fixedb);
            for (l.keys, 0..) |k, c| {
                if (k.syms[0] | k.syms[1] | k.syms[2] | k.syms[3] == 0) continue;
                var e: [key_bytes]u8 = undefined;
                e[0] = @intCast(c);
                e[1] = @intFromEnum(k.caps);
                for (0..4) |s| std.mem.writeInt(u32, e[2 + s * 4 ..][0..4], k.syms[s], .little);
                try w.records.appendSlice(w.gpa, &e);
            }
        }

        pub fn finish(w: *Writer) ![]u8 {
            var out: std.ArrayList(u8) = .empty;
            const n: u32 = @intCast(w.offsets.items.len);
            const base: u32 = head + n * 4;
            const co: u32 = base + @as(u32, @intCast(w.records.items.len));
            try out.appendSlice(w.gpa, magic);
            for ([_]u32{ version, n, @intCast(w.compose.len), co }) |v| try out.appendSlice(w.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
            for (w.offsets.items) |o| try out.appendSlice(w.gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, base + o)));
            try out.appendSlice(w.gpa, w.records.items);
            for (w.compose) |s| {
                var e: [Compose.entry_bytes]u8 = undefined;
                for (0..max_seq) |k| std.mem.writeInt(u32, e[k * 4 ..][0..4], s.keys[k], .little);
                std.mem.writeInt(u32, e[16..20], s.out, .little);
                try out.appendSlice(w.gpa, &e);
            }
            return out.items;
        }
    };
};

/// The spacing character a dead key types when what follows it makes
/// nothing (dead acute then `q`: ´q), by its combining mark.
pub fn spacing(mark: u21) u21 {
    return switch (mark) {
        0x300 => '`',
        0x301 => 0xb4,
        0x302 => '^',
        0x303 => '~',
        0x304 => 0xaf,
        0x306 => 0x2d8,
        0x307 => 0x2d9,
        0x308 => 0xa8,
        0x30a => 0xb0,
        0x30b => 0x2dd,
        0x30c => 0x2c7,
        0x327 => 0xb8,
        0x328 => 0x2db,
        // A dead key with no mark (Amharic's vowels): nothing of its own.
        else => if (mark > 0x10ffff) 0 else mark,
    };
}

// -------------------------------------------------------------- the seat

/// Physical keys with a fixed meaning on every layout.
pub const code = struct {
    pub const esc = 1;
    pub const backspace = 14;
    pub const tab = 15;
    pub const enter = 28;
    pub const lctrl = 29;
    pub const lshift = 42;
    pub const rshift = 54;
    pub const lalt = 56;
    pub const space = 57;
    pub const caps = 58;
    pub const num = 69;
    pub const scroll = 70;
    pub const kp_enter = 96;
    pub const rctrl = 97;
    pub const ralt = 100;
    pub const lmeta = 125;
    pub const rmeta = 126;
    pub const menu = 127;
};

/// Which keys are modifiers, and which bit of `Seat.held` each holds.
fn modifierSlot(c: u16) ?u3 {
    return switch (c) {
        code.lshift => 0,
        code.rshift => 1,
        code.lctrl => 2,
        code.rctrl => 3,
        code.lalt => 4,
        code.ralt => 5,
        code.lmeta => 6,
        code.rmeta => 7,
        else => null,
    };
}

/// Where events go: a few per key at most (a dead key that makes
/// nothing types two characters).
pub const Out = struct {
    words: [8]u64 = undefined,
    n: usize = 0,
    pub fn push(o: *Out, e: Event) void {
        if (o.n == o.words.len) return;
        o.words[o.n] = e.pack();
        o.n += 1;
    }
    pub fn events(o: *const Out) []const u64 {
        return o.words[0..o.n];
    }
};

/// What a seat may have changed besides its events: its lights, its
/// layout (the indicator and the secure strip redraw).
pub const Changed = packed struct(u8) {
    leds: bool = false,
    layout: bool = false,
    /// A modifier latched, locked or let go by sticky keys (the top
    /// bar shows which).
    sticky: bool = false,
    _: u5 = 0,
};

/// The accessibility filters, all off by default: sticky keys; slow keys
/// (ms a key is held before it counts); bounce keys (ms within which a
/// key's second press is ignored).
pub const Filters = struct {
    sticky: bool = false,
    slow: u64 = 0,
    bounce: u64 = 0,
};

pub const max_layouts = 8;

pub const Seat = struct {
    /// The session's layouts in their order; `active` is the one typing.
    layouts: [max_layouts]?*const Layout = @splat(null),
    /// Each layout's companion for shortcuts (itself when it is Latin).
    companions: [max_layouts]?*const Layout = @splat(null),
    n_layouts: usize = 0,
    active: usize = 0,

    /// Keys down, by code: a second "down" from a device is its own
    /// repeat and is not ours to type (keysvc repeats).
    down: std.bit_set.IntegerBitSet(max_code) = .initEmpty(),
    /// The modifiers held, by `modifierSlot`.
    held: u8 = 0,
    caps: bool = false,
    num: bool = true,
    scroll: bool = false,
    /// The code point and action each key's press made, for its release.
    pressed: [max_code]u32 = @splat(0),

    /// The Compose key (0: none): Right Meta (126), Menu (127) or Caps
    /// Lock (58), which then locks nothing.
    compose_key: u16 = 0,
    /// The focus is on a trusted surface (the login, `passform`, the
    /// unlock screen): they get layout-applied text and never
    /// composition, so the Compose key is the key it is printed as
    /// (Right Meta, Menu, Caps Lock) while this is set. Dead keys are
    /// the layout's own and still apply.
    compose_off: bool = false,
    compose: Compose = .{},
    seq: [max_seq]Sym = .{ 0, 0, 0, 0 },
    seq_len: usize = 0,

    /// Repeat: after `delay` ms, every `interval` ms, while the last key
    /// that typed something is held. `repeat_on` false: never.
    repeat_on: bool = true,
    delay: u64 = 400,
    interval: u64 = 33,
    rep_code: u16 = 0,
    rep_due: u64 = 0,

    changed: Changed = .{},

    /// The accessibility filters (`setFilters`).
    filters: Filters = .{},
    /// Sticky keys: modifiers tapped once (they apply to the next key
    /// and are let go) and twice (they stay until tapped again), as
    /// `Mods` bits (Shift, Control, Alt, Meta, Level 3).
    latched: u8 = 0,
    locked: u8 = 0,
    /// A modifier is down and no other key has gone down since: its
    /// release is a tap.
    tap_ok: bool = false,
    /// Slow keys: the key held and not yet taken, and when it will be.
    slow_code: u16 = 0,
    slow_due: u64 = 0,
    /// Bounce keys: when each key last came up, and the keys whose press
    /// was a bounce (their release is dropped too).
    up_at: [max_code]u64 = @splat(0),
    bounced: std.bit_set.IntegerBitSet(max_code) = .initEmpty(),
    /// Keys down that the filters let through (slow keys holds some back).
    passed: std.bit_set.IntegerBitSet(max_code) = .initEmpty(),

    pub fn init(first: *const Layout) Seat {
        var s: Seat = .{};
        s.layouts[0] = first;
        s.companions[0] = if (first.latin) first else &us;
        s.n_layouts = 1;
        return s;
    }

    pub fn layout(s: *const Seat) *const Layout {
        return s.layouts[s.active] orelse &us;
    }
    fn companion(s: *const Seat) *const Layout {
        const l = s.layout();
        if (l.latin) return l;
        return s.companions[s.active] orelse &us;
    }

    /// A new list of layouts (the session's), each with its companion;
    /// the first is active unless `keep` names one in the list.
    pub fn setLayouts(s: *Seat, list: []const *const Layout, comps: []const *const Layout, keep: ?[]const u8) void {
        const n = @min(list.len, max_layouts);
        s.layouts = @splat(null);
        s.companions = @splat(null);
        for (0..n) |i| {
            s.layouts[i] = list[i];
            s.companions[i] = if (i < comps.len) comps[i] else &us;
        }
        s.n_layouts = n;
        s.active = 0;
        if (keep) |name| for (0..n) |i| {
            if (std.mem.eql(u8, list[i].nameStr(), name)) s.active = i;
        };
        s.cancel();
        s.changed.layout = true;
    }

    /// Make layout `i` of the list the active one.
    pub fn select(s: *Seat, i: usize) void {
        if (i >= s.n_layouts or i == s.active) return;
        s.active = i;
        s.cancel();
        s.changed.layout = true;
    }
    /// The next layout in the list (Ctrl-Alt-Space).
    pub fn cycle(s: *Seat) void {
        if (s.n_layouts < 2) return;
        s.select((s.active + 1) % s.n_layouts);
    }

    /// The lights a keyboard shows: bit 0 Num Lock, 1 Caps Lock, 2
    /// Scroll Lock (HID's order).
    pub fn leds(s: *const Seat) u8 {
        return @as(u8, @intFromBool(s.num)) | @as(u8, @intFromBool(s.caps)) << 1 | @as(u8, @intFromBool(s.scroll)) << 2;
    }

    pub fn mods(s: *const Seat) Mods {
        const l3 = s.layout().level3;
        const st: Mods = @bitCast(s.latched | s.locked);
        return .{
            .shift = s.held & 0b11 != 0 or st.shift,
            .ctrl = s.held & 0b1100 != 0 or st.ctrl,
            .alt = s.held & 0b1_0000 != 0 or (!l3 and s.held & 0b10_0000 != 0) or st.alt,
            .meta = s.held & 0b1100_0000 != 0 or st.meta,
            .level3 = (l3 and s.held & 0b10_0000 != 0) or (l3 and st.level3),
            .caps = s.caps,
            .num = s.num,
        };
    }

    /// The `Mods` bit a modifier key is, for sticky keys.
    fn modBit(s: *const Seat, c: u16) u8 {
        const m: Mods = switch (c) {
            code.lshift, code.rshift => .{ .shift = true },
            code.lctrl, code.rctrl => .{ .ctrl = true },
            code.lalt => .{ .alt = true },
            code.ralt => if (s.layout().level3) .{ .level3 = true } else .{ .alt = true },
            code.lmeta, code.rmeta => .{ .meta = true },
            else => .{},
        };
        return @bitCast(m);
    }

    /// New filters: what they held back or latched is let go.
    pub fn setFilters(s: *Seat, f: Filters) void {
        s.filters = f;
        s.latched = 0;
        s.locked = 0;
        s.slow_code = 0;
    }

    /// Focus moved: a half-typed dead key or Compose sequence is dropped,
    /// never finished in another window.
    pub fn cancel(s: *Seat) void {
        s.seq_len = 0;
    }

    /// Forget every key held (the last keyboard went away).
    pub fn releaseAll(s: *Seat, now: u64, out: *Out) void {
        var it = s.down.iterator(.{});
        while (it.next()) |c| s.feed(@intCast(c), false, now, out);
    }

    /// When `tick` next has something to do (a repeat, a slow key's
    /// acceptance), or null.
    pub fn nextDue(s: *const Seat) ?u64 {
        var due: ?u64 = null;
        if (s.rep_code != 0) due = s.rep_due;
        if (s.slow_code != 0) due = if (due) |d| @min(d, s.slow_due) else s.slow_due;
        return due;
    }

    pub fn tick(s: *Seat, now: u64, out: *Out) void {
        if (s.slow_code != 0 and now >= s.slow_due) {
            // Held long enough: the key goes down now.
            const c = s.slow_code;
            s.slow_code = 0;
            if (s.down.isSet(c)) {
                s.passed.set(c);
                s.sticky(c, true, now, out);
            }
        }
        if (s.rep_code == 0 or now < s.rep_due) return;
        const c = s.rep_code;
        if (!s.down.isSet(c)) {
            s.rep_code = 0;
            return;
        }
        // Behind by more than an interval (a slow wake): one repeat, not
        // a burst of the ones missed.
        s.rep_due = @max(s.rep_due + s.interval, now + 1);
        const t = s.translate(c);
        if (t.sym == 0 and t.action == 0) return;
        if (isDead(t.sym)) return;
        out.push(.{ .cp = if (isDead(t.sym)) 0 else @truncate(t.sym), .action = t.action, .code = @intCast(c), .mods = s.mods(), .phase = .repeat, .im = s.layout().im });
    }

    /// A key went down or came up on some keyboard of the seat.
    pub fn feed(s: *Seat, c: u16, is_down: bool, now: u64, out: *Out) void {
        if (c == 0 or c >= max_code) return;
        if (is_down) {
            if (s.down.isSet(c)) return; // the device's own repeat: ours to do
            s.down.set(c);
        } else {
            if (!s.down.isSet(c)) return;
            s.down.unset(c);
        }
        // Bounce keys: a press soon after the same key came up is the
        // key bouncing, not a second press (and its release goes too).
        if (is_down and s.filters.bounce != 0 and s.up_at[c] != 0 and now -| s.up_at[c] < s.filters.bounce) {
            s.bounced.set(c);
            return;
        }
        if (!is_down and s.bounced.isSet(c)) {
            s.bounced.unset(c);
            return;
        }
        if (!is_down) s.up_at[c] = now;
        // Slow keys: a press counts once the key has been held that
        // long; let go sooner, it never happened.
        if (is_down and s.filters.slow != 0) {
            s.slow_code = c;
            s.slow_due = now + s.filters.slow;
            return;
        }
        if (!is_down and !s.passed.isSet(c)) {
            if (s.slow_code == c) s.slow_code = 0;
            return;
        }
        if (is_down) s.passed.set(c) else s.passed.unset(c);
        s.sticky(c, is_down, now, out);
    }

    /// Sticky keys, then the key: a modifier tapped alone latches (the
    /// next key has it, then it is let go), tapped twice locks (until
    /// tapped again).
    /// The Compose key in force: none while a trusted surface has the
    /// keys (`compose_off`).
    fn composeKey(s: *const Seat) u16 {
        return if (s.compose_off) 0 else s.compose_key;
    }

    fn sticky(s: *Seat, c: u16, is_down: bool, now: u64, out: *Out) void {
        if (!s.filters.sticky or c == s.composeKey()) return s.process(c, is_down, now, out);
        const bit = s.modBit(c);
        if (bit != 0) {
            if (is_down) {
                s.tap_ok = true;
            } else if (s.tap_ok) {
                s.tap_ok = false;
                if (s.locked & bit != 0) {
                    s.locked &= ~bit;
                } else if (s.latched & bit != 0) {
                    s.latched &= ~bit;
                    s.locked |= bit;
                } else s.latched |= bit;
                s.changed.sticky = true;
            }
            return s.process(c, is_down, now, out);
        }
        if (is_down) s.tap_ok = false;
        s.process(c, is_down, now, out);
        if (is_down and s.latched != 0) {
            s.latched = 0;
            s.changed.sticky = true;
        }
    }

    fn process(s: *Seat, c: u16, is_down: bool, now: u64, out: *Out) void {
        const im = s.layout().im;
        if (c == s.composeKey() and s.composeKey() != 0) {
            // The Compose key: a sequence begins (or a second press
            // abandons one); its release is an ordinary release.
            if (is_down) {
                s.seq[0] = multi;
                s.seq_len = 1;
                s.pressed[c] = 0;
            }
            out.push(.{ .code = @intCast(c), .mods = s.mods(), .phase = if (is_down) .press else .release, .dead_pending = is_down, .im = im });
            return;
        }
        if (modifierSlot(c)) |slot| {
            const bit = @as(u8, 1) << slot;
            if (is_down) s.held |= bit else s.held &= ~bit;
            out.push(.{ .code = @intCast(c), .mods = s.mods(), .phase = if (is_down) .press else .release, .im = im });
            return;
        }
        if (!is_down) {
            const p = s.pressed[c];
            s.pressed[c] = 0;
            if (s.rep_code == c) s.rep_code = 0;
            out.push(.{ .cp = @truncate(p & 0x1f_ffff), .code = @intCast(c), .mods = s.mods(), .phase = .release, .im = im });
            return;
        }
        switch (c) {
            code.caps => s.caps = !s.caps,
            code.num => s.num = !s.num,
            code.scroll => s.scroll = !s.scroll,
            else => {},
        }
        if (c == code.caps or c == code.num or c == code.scroll) {
            s.changed.leds = true;
            out.push(.{ .code = @intCast(c), .mods = s.mods(), .im = im });
            return;
        }
        const m = s.mods();
        // The layout switch chord: Control-Alt-Space, the seat's own.
        if (c == code.space and m.ctrl and m.alt and !m.meta) {
            s.cycle();
            return;
        }
        const t = s.translate(c);
        if (s.seq_len > 0) {
            if (s.composeStep(c, t, m, out)) return;
        }
        if (isDead(t.sym) and t.action == 0 and !m.ctrl and !m.alt and !m.meta) {
            s.seq[0] = t.sym;
            s.seq_len = 1;
            out.push(.{ .code = @intCast(c), .mods = m, .dead_pending = true, .im = im });
            return;
        }
        const cp: u21 = if (isDead(t.sym)) 0 else @truncate(t.sym);
        s.pressed[c] = cp;
        out.push(.{ .cp = cp, .action = t.action, .code = @intCast(c), .mods = m, .im = im });
        if (s.repeat_on and (cp != 0 or t.action != 0)) {
            s.rep_code = c;
            s.rep_due = now + s.delay;
        }
    }

    /// A key while a dead key or Compose sequence is pending. True when
    /// it was taken by the sequence (and its events pushed).
    fn composeStep(s: *Seat, c: u16, t: Translated, m: Mods, out: *Out) bool {
        const im = s.layout().im;
        const typing = t.action == 0 and !m.ctrl and !m.alt and !m.meta and t.sym != 0 and (isDead(t.sym) or t.sym >= 32);
        if (!typing) {
            // A chord or a key that types nothing: the sequence goes and
            // the key does what it does.
            s.seq_len = 0;
            return false;
        }
        if (s.seq_len == max_seq) {
            s.seq_len = 0;
            return false;
        }
        s.seq[s.seq_len] = t.sym;
        s.seq_len += 1;
        switch (s.compose.match(s.seq[0..s.seq_len])) {
            .done => |r| {
                s.seq_len = 0;
                s.pressed[c] = r;
                out.push(.{ .cp = r, .code = @intCast(c), .mods = m, .composed = true, .im = im });
            },
            .prefix => out.push(.{ .code = @intCast(c), .mods = m, .dead_pending = true, .im = im }),
            .none => {
                const first = s.seq[0];
                const n = s.seq_len;
                s.seq_len = 0;
                if (first == multi) {
                    // A Compose sequence that makes nothing makes nothing
                    // (libX11's rule): the key is swallowed.
                    out.push(.{ .code = @intCast(c), .mods = m, .im = im });
                    return true;
                }
                // A dead key, then something it does not combine with:
                // the dead key's own character, then this key's (a dead
                // key twice, or then Space, is its character alone).
                const mark: u21 = @truncate(first & 0x1f_ffff);
                const last = s.seq[n - 1];
                const own = spacing(mark);
                if (n == 2 and (last == first or last == ' ')) {
                    s.pressed[c] = own;
                    out.push(.{ .cp = own, .code = @intCast(c), .mods = m, .composed = own != 0, .im = im });
                    return true;
                }
                if (own != 0) out.push(.{ .cp = own, .code = @intCast(c), .mods = m, .composed = true, .im = im });
                if (isDead(last)) {
                    s.seq[0] = last;
                    s.seq_len = 1;
                    out.push(.{ .code = @intCast(c), .mods = m, .dead_pending = true, .im = im });
                    return true;
                }
                const cp: u21 = @truncate(last);
                s.pressed[c] = cp;
                out.push(.{ .cp = cp, .code = @intCast(c), .mods = m, .im = im });
            },
        }
        return true;
    }

    const Translated = struct { sym: Sym, action: u8 };

    /// What key `c` makes now: its symbol on the active layout at the
    /// level the modifiers choose (Control turns a letter into its
    /// control code), and the action its chord is bound to.
    fn translate(s: *const Seat, c: u16) Translated {
        const m = s.mods();
        var phys = c;
        var sym: Sym = 0;
        if (keypad(c)) |kp| {
            if (s.num and kp.ch != 0) sym = kp.ch else if (kp.nav != 0) phys = kp.nav else sym = kp.ch;
            if (kp.always) sym = kp.ch;
        } else switch (c) {
            code.enter => sym = '\n',
            code.backspace => sym = 8,
            code.tab => sym = '\t',
            code.esc => sym = 27,
            else => sym = s.level(c, m),
        }
        const letter = s.shortcut(phys);
        const act = bound(phys, m, letter);
        if (act == 0 and m.ctrl and letter >= 'a' and letter <= 'z') sym = letter - 'a' + 1;
        return .{ .sym = sym, .action = act };
    }

    /// The symbol at the level Shift, Level 3 and Caps Lock choose.
    fn level(s: *const Seat, c: u16, m: Mods) Sym {
        const k = s.layout().keys[c];
        var shift = m.shift;
        const l3 = m.level3 and (k.syms[2] != 0 or k.syms[3] != 0);
        if (s.caps and s.composeKey() != code.caps) {
            if (k.caps == .four or (k.caps == .two and !l3)) shift = !shift;
        }
        const base: usize = if (l3) 2 else 0;
        const got = k.syms[base + @intFromBool(shift)];
        if (got != 0) return got;
        return k.syms[base];
    }

    /// The letter a key's shortcuts are matched on: its base-level
    /// letter on the active layout, or on the layout's Latin companion
    /// for one that is not Latin (AZERTY's Cmd-Z is the key printed Z;
    /// Russian's Cmd-C is the key that is C on US). A key with no letter
    /// there matches by where it sits (US positions: digits,
    /// punctuation); one whose US position is a letter that has moved
    /// elsewhere matches nothing as a letter.
    fn shortcut(s: *const Seat, c: u16) u8 {
        const l = s.companion();
        const base = l.keys[c].syms[0];
        if (base >= 'a' and base <= 'z') return @intCast(base);
        if (base >= 'A' and base <= 'Z') return @intCast(base - 'A' + 'a');
        const pos = us.keys[c].syms[0];
        if (pos >= 'a' and pos <= 'z') return 0;
        return if (pos < 128) @intCast(pos) else 0;
    }
};

const Keypad = struct { ch: Sym = 0, nav: u16 = 0, always: bool = false };
/// The number pad: digits with Num Lock, the navigation keys without;
/// its operators and Enter always.
fn keypad(c: u16) ?Keypad {
    return switch (c) {
        71 => .{ .ch = '7', .nav = 102 },
        72 => .{ .ch = '8', .nav = 103 },
        73 => .{ .ch = '9', .nav = 104 },
        75 => .{ .ch = '4', .nav = 105 },
        76 => .{ .ch = '5' },
        77 => .{ .ch = '6', .nav = 106 },
        79 => .{ .ch = '1', .nav = 107 },
        80 => .{ .ch = '2', .nav = 108 },
        81 => .{ .ch = '3', .nav = 109 },
        82 => .{ .ch = '0' },
        83 => .{ .ch = '.', .nav = 111 },
        55 => .{ .ch = '*', .always = true },
        74 => .{ .ch = '-', .always = true },
        78 => .{ .ch = '+', .always = true },
        98 => .{ .ch = '/', .always = true },
        96 => .{ .ch = '\n', .always = true },
        else => null,
    };
}

/// The shortcut table: a chord's action, from the physical key (for
/// keys that are where they are on every layout: Tab, arrows, F-keys,
/// Space, Enter, Backspace) and the letter its shortcuts match
/// (`Seat.shortcut`). 0 for none.
pub fn bound(c: u16, m: Mods, letter: u8) u8 {
    const a = action;
    const shift = m.shift;
    const ctrl = m.ctrl;
    const alt = m.alt;
    const meta = m.meta;
    if (!alt and !meta and ((c == 68 and !ctrl and !shift) or (c == 60 and ctrl and !shift))) return a.menu_focus;
    if (meta and c == code.space and !ctrl and !alt) return a.launcher;
    if (ctrl and c == code.space and !meta and !alt) return a.complete;
    if (c == code.tab) return if (alt) a.switch_window else if (ctrl) (if (shift) a.previous_tab else a.next_tab) else if (shift) a.back_tab else 0;
    if (meta and letter == 'l' and shift) return a.readonly_view;
    if (meta and letter == 'l' and alt) return a.leave_view;
    if (meta) {
        switch (letter) {
            'c' => return a.copy,
            'x' => return a.cut,
            'v' => return a.paste,
            'z' => return if (shift) a.redo else a.undo,
            'n' => return if (shift) a.new_folder else a.new_document,
            'o' => return a.open_document,
            's' => return if (shift) a.save_as else a.save_document,
            'f' => return if (alt) a.replace else a.find,
            '/' => return a.toggle_comment,
            'd' => if (shift) return a.duplicate_line,
            'k' => if (shift) return a.delete_line,
            'w' => return if (shift) a.close_all else a.close_window,
            'a' => return a.select_all,
            else => {},
        }
        if (c == code.enter) return a.replace_all;
    }
    if (c == 105 or c == 106 or c == 102 or c == 107) {
        const to_left = c == 105 or c == 102;
        if (meta or c == 102 or c == 107) return if (shift) (if (to_left) a.select_home else a.select_end) else (if (to_left) a.home else a.end);
        if (alt or ctrl) return if (shift) (if (to_left) a.select_word_left else a.select_word_right) else (if (to_left) a.word_left else a.word_right);
        return if (shift) (if (to_left) a.select_left else a.select_right) else (if (to_left) a.left else a.right);
    }
    if (c == 103 or c == 108) {
        const to_up = c == 103;
        if (meta) return if (shift) (if (to_up) a.select_doc_home else a.select_doc_end) else (if (to_up) a.doc_home else a.doc_end);
        if (alt and !shift) return if (to_up) a.move_line_up else a.move_line_down;
        if (shift) return if (to_up) a.select_up else a.select_down;
        if (!alt and !meta) return if (to_up) a.up else a.down;
    }
    if (c == 111) return a.delete;
    if (alt and c == code.backspace) return a.delete_word;
    // The Emacs word keys: Alt-B, Alt-F, Alt-D.
    if (alt and !ctrl and !meta and !shift) switch (letter) {
        'b' => return a.word_left,
        'f' => return a.word_right,
        'd' => return a.delete_word_right,
        else => {},
    };
    if (c == 60 and !ctrl and !alt and !meta and !shift) return a.rename_item;
    if (c == 66 and !ctrl and !alt and !meta) return if (shift) a.previous_problem else a.next_problem;
    if (c == 104 and !alt and !meta) return a.page_up;
    if (c == 109 and !alt and !meta) return a.page_down;
    return 0;
}

// --------------------------------------------------------------- tests

const testing = std.testing;

/// A test seat on `l` and a key pressed or released; the legacy byte
/// of the last event it made (what a window that never asked for rich
/// keys would see), 0 for none.
const Rig = struct {
    s: Seat,
    now: u64 = 0,
    fn init(l: *const Layout) Rig {
        return .{ .s = .init(l) };
    }
    fn ev(r: *Rig, c: u16, down: bool) ?Event {
        var o: Out = .{};
        r.s.feed(c, down, r.now, &o);
        if (o.n == 0) return null;
        return Event.unpack(o.words[o.n - 1]);
    }
    fn byte(r: *Rig, c: u16, down: bool) u8 {
        return (r.ev(c, down) orelse return 0).legacy();
    }
    /// Press and release; the legacy byte of the press.
    fn tap(r: *Rig, c: u16) u8 {
        const b = r.byte(c, true);
        _ = r.ev(c, false);
        return b;
    }
    fn text(r: *Rig, c: u16) ?u21 {
        const e = r.ev(c, true) orelse return null;
        _ = r.ev(c, false);
        return e.text();
    }
};

test "the word packs and unpacks every field" {
    const e: Event = .{ .cp = 0x10ffff, .action = 221, .code = 511, .mods = .{ .shift = true, .level3 = true, .num = true }, .phase = .release, .dead_pending = true, .composed = true, .im = 63 };
    try testing.expectEqual(e, Event.unpack(e.pack()));
    try testing.expectEqual(@as(u64, 0), e.pack() >> 56);
    try testing.expectEqual(@as(u64, 'a' | 30 << 29), (Event{ .cp = 'a', .code = 30 }).pack());
}

// The old decoder's tests (shared/keyboard.zig, before keysvc), on the
// legacy byte: the US layout types exactly what it did.
test "legacy: modifiers, releases, repeat, and window Tab are distinct" {
    var r = Rig.init(&us);
    try testing.expectEqual(@as(u8, 9), r.tap(15));
    _ = r.ev(56, true);
    try testing.expectEqual(@as(u8, action.switch_window), r.tap(15));
    _ = r.ev(56, false);
    _ = r.ev(42, true);
    try testing.expectEqual(@as(u8, 'A'), r.tap(30));
    try testing.expectEqual(@as(u8, action.select_left), r.tap(105));
    _ = r.ev(54, true);
    _ = r.ev(42, false);
    try testing.expectEqual(@as(u8, action.back_tab), r.tap(15));
    _ = r.ev(54, false);
    _ = r.ev(29, true);
    try testing.expectEqual(@as(u8, 1), r.byte(30, true));
    try testing.expectEqual(@as(u8, 0), r.byte(30, false));
}

test "legacy: Command clipboard and undo preserve Control Emacs actions" {
    var r = Rig.init(&us);
    _ = r.ev(125, true);
    try testing.expectEqual(@as(u8, action.copy), r.tap(46));
    try testing.expectEqual(@as(u8, action.cut), r.tap(45));
    try testing.expectEqual(@as(u8, action.paste), r.tap(47));
    try testing.expectEqual(@as(u8, action.undo), r.tap(44));
    _ = r.ev(42, true);
    try testing.expectEqual(@as(u8, action.redo), r.tap(44));
    _ = r.ev(125, false);
    _ = r.ev(42, false);
    _ = r.ev(29, true);
    try testing.expectEqual(@as(u8, 25), r.tap(21));
    try testing.expectEqual(@as(u8, 1), r.tap(30));
}

test "legacy: document shortcuts, file manager keys, completion, problems, menus" {
    var r = Rig.init(&us);
    _ = r.ev(125, true);
    try testing.expectEqual(@as(u8, action.save_document), r.tap(31));
    try testing.expectEqual(@as(u8, action.open_document), r.tap(24));
    try testing.expectEqual(@as(u8, action.new_document), r.tap(49));
    _ = r.ev(42, true);
    try testing.expectEqual(@as(u8, action.save_as), r.tap(31));
    try testing.expectEqual(@as(u8, action.new_folder), r.tap(49));
    try testing.expectEqual(@as(u8, action.select_doc_home), r.tap(103));
    _ = r.ev(125, false);
    try testing.expectEqual(@as(u8, action.select_down), r.tap(108));
    _ = r.ev(42, false);
    try testing.expectEqual(@as(u8, action.rename_item), r.tap(60));
    try testing.expectEqual(@as(u8, action.delete), r.tap(111));
    try testing.expectEqual(@as(u8, action.next_problem), r.tap(66));
    try testing.expectEqual(@as(u8, action.menu_focus), r.tap(68));
    try testing.expectEqual(@as(u8, ' '), r.tap(57));
    _ = r.ev(42, true);
    try testing.expectEqual(@as(u8, action.previous_problem), r.tap(66));
    _ = r.ev(42, false);
    _ = r.ev(29, true);
    try testing.expectEqual(@as(u8, action.menu_focus), r.tap(60));
    try testing.expectEqual(@as(u8, action.complete), r.tap(57));
    try testing.expectEqual(@as(u8, action.next_tab), r.tap(15));
    _ = r.ev(42, true);
    try testing.expectEqual(@as(u8, action.previous_tab), r.tap(15));
    _ = r.ev(29, false);
    _ = r.ev(125, true);
    try testing.expectEqual(@as(u8, action.close_all), r.tap(17));
    _ = r.ev(42, false);
    try testing.expectEqual(@as(u8, action.close_window), r.tap(17));
    try testing.expectEqual(@as(u8, action.launcher), r.tap(57));
}

test "legacy: the word keys and the editor's line chords" {
    var r = Rig.init(&us);
    _ = r.ev(56, true);
    try testing.expectEqual(@as(u8, action.word_left), r.tap(48));
    try testing.expectEqual(@as(u8, action.word_right), r.tap(33));
    try testing.expectEqual(@as(u8, action.delete_word_right), r.tap(32));
    try testing.expectEqual(@as(u8, action.delete_word), r.tap(14));
    try testing.expectEqual(@as(u8, action.move_line_up), r.tap(103));
    try testing.expectEqual(@as(u8, action.move_line_down), r.tap(108));
    try testing.expectEqual(@as(u8, 0), r.tap(45)); // Alt-X: no action, no text
    _ = r.ev(125, true);
    try testing.expectEqual(@as(u8, action.replace), r.tap(33));
    _ = r.ev(56, false);
    try testing.expectEqual(@as(u8, action.find), r.tap(33));
    try testing.expectEqual(@as(u8, action.toggle_comment), r.tap(53));
    try testing.expectEqual(@as(u8, action.replace_all), r.tap(28));
    try testing.expectEqual(@as(u8, 0), r.tap(32)); // Cmd-D alone is nothing
    _ = r.ev(42, true);
    try testing.expectEqual(@as(u8, action.duplicate_line), r.tap(32));
    try testing.expectEqual(@as(u8, action.delete_line), r.tap(37));
    _ = r.ev(125, false);
    _ = r.ev(42, false);
    try testing.expectEqual(@as(u8, action.up), r.tap(103));
    try testing.expectEqual(@as(u8, '/'), r.tap(53));
    _ = r.ev(29, true);
    try testing.expectEqual(@as(u8, action.word_left), r.tap(105));
    try testing.expectEqual(@as(u8, 23), r.tap(17)); // Ctrl-W
    try testing.expectEqual(@as(u8, '1'), r.tap(2)); // Ctrl-1 typed 1, as before
}

test "legacy: every printable US key, plain and shifted, and the control keys" {
    var r = Rig.init(&us);
    const plain = "1234567890-=qwertyuiop[]asdfghjkl;'`\\zxcvbnm,./";
    const shifted = "!@#$%^&*()_+QWERTYUIOP{}ASDFGHJKL:\"~|ZXCVBNM<>?";
    const codes = [_]u16{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 53 };
    for (codes, plain) |c, ch| try testing.expectEqual(ch, r.tap(c));
    _ = r.ev(42, true);
    for (codes, shifted) |c, ch| try testing.expectEqual(ch, r.tap(c));
    _ = r.ev(42, false);
    try testing.expectEqual(@as(u8, '\n'), r.tap(28));
    try testing.expectEqual(@as(u8, 8), r.tap(14));
    try testing.expectEqual(@as(u8, 27), r.tap(1));
    try testing.expectEqual(@as(u8, 0x1e), r.tap(104));
    try testing.expectEqual(@as(u8, 0x1f), r.tap(109));
    try testing.expectEqual(@as(u8, action.home), r.tap(102));
    try testing.expectEqual(@as(u8, action.end), r.tap(107));
    try testing.expectEqual(@as(u8, 0), r.tap(59)); // F1: nothing
}

test "Page Up is its own action in the rich event, not Ctrl-^" {
    var r = Rig.init(&us);
    const e = r.ev(104, true).?;
    try testing.expectEqual(@as(u8, action.page_up), e.action);
    try testing.expectEqual(@as(u21, 0), e.cp);
    try testing.expectEqual(@as(?u21, null), e.text());
}

test "releases, modifiers and the key's character on its release" {
    var r = Rig.init(&us);
    const sh = r.ev(42, true).?;
    try testing.expect(sh.mods.shift);
    try testing.expectEqual(@as(u21, 0), sh.cp);
    try testing.expectEqual(Phase.press, sh.phase);
    const a = r.ev(30, true).?;
    try testing.expectEqual(@as(u21, 'A'), a.cp);
    try testing.expectEqual(@as(?u21, 'A'), a.text());
    _ = r.ev(42, false);
    const up = r.ev(30, false).?;
    try testing.expectEqual(Phase.release, up.phase);
    try testing.expectEqual(@as(u21, 'A'), up.cp);
    try testing.expectEqual(@as(u9, 30), up.code);
    // A second "down" with no "up" is the device repeating: nothing.
    _ = r.ev(31, true);
    try testing.expectEqual(@as(?Event, null), r.ev(31, true));
}

test "Caps Lock: letters only, Shift inverts, the light follows" {
    var r = Rig.init(&us);
    try testing.expectEqual(@as(u8, 1), r.s.leds()); // Num Lock on
    _ = r.tap(58);
    try testing.expect(r.s.changed.leds);
    try testing.expectEqual(@as(u8, 3), r.s.leds());
    try testing.expectEqual(@as(?u21, 'A'), r.text(30));
    try testing.expectEqual(@as(?u21, '1'), r.text(2));
    _ = r.ev(42, true);
    try testing.expectEqual(@as(?u21, 'a'), r.text(30));
    try testing.expectEqual(@as(?u21, '!'), r.text(2));
}

test "repeat: after the delay, at the interval, the held key alone" {
    var r = Rig.init(&us);
    _ = r.ev(30, true);
    try testing.expectEqual(@as(?u64, 400), r.s.nextDue());
    var o: Out = .{};
    r.s.tick(399, &o);
    try testing.expectEqual(@as(usize, 0), o.n);
    r.s.tick(400, &o);
    try testing.expectEqual(@as(usize, 1), o.n);
    const e = Event.unpack(o.words[0]);
    try testing.expectEqual(Phase.repeat, e.phase);
    try testing.expectEqual(@as(?u21, 'a'), e.text());
    try testing.expectEqual(@as(?u64, 433), r.s.nextDue());
    // A modifier beside it changes what it types, not that it repeats.
    r.now = 410;
    _ = r.ev(42, true);
    o = .{};
    r.s.tick(433, &o);
    try testing.expectEqual(@as(u21, 'A'), Event.unpack(o.words[0]).cp);
    // Released: no more.
    _ = r.ev(30, false);
    try testing.expectEqual(@as(?u64, null), r.s.nextDue());
    // Modifiers alone never repeat.
    _ = r.ev(29, true);
    try testing.expectEqual(@as(?u64, null), r.s.nextDue());
    // Repeat off.
    r.s.repeat_on = false;
    _ = r.ev(31, true);
    try testing.expectEqual(@as(?u64, null), r.s.nextDue());
}

test "the number pad: digits with Num Lock, navigation without" {
    var r = Rig.init(&us);
    try testing.expectEqual(@as(?u21, '7'), r.text(71));
    try testing.expectEqual(@as(?u21, '+'), r.text(78));
    _ = r.tap(69);
    try testing.expectEqual(@as(u8, action.home), r.tap(71));
    try testing.expectEqual(@as(u8, action.left), r.tap(75));
    try testing.expectEqual(@as(?u21, '+'), r.text(78));
}

/// A small Latin layout with AltGr and a dead acute, for the tests.
fn testLayout() Layout {
    var l = us;
    Layout.set(&l.name, &l.name_len, "xx");
    l.level3 = true;
    l.keys[18].syms[2] = 0x20ac; // AltGr-E: €
    l.keys[40] = .{ .syms = .{ dead | 0x301, dead | 0x308, 0, 0 } };
    return l;
}
fn testCompose(buf: []u8) Compose {
    const seqs = [_]Seq{
        .{ .keys = .{ dead | 0x301, 'a', 0, 0 }, .out = 0xe1 },
        .{ .keys = .{ dead | 0x301, 'e', 0, 0 }, .out = 0xe9 },
        .{ .keys = .{ dead | 0x308, 'u', 0, 0 }, .out = 0xfc },
        .{ .keys = .{ multi, 'o', 'e', 0 }, .out = 0x153 },
        .{ .keys = .{ multi, 's', 's', 0 }, .out = 0xdf },
    };
    for (seqs, 0..) |s, i| {
        const b = buf[i * Compose.entry_bytes ..][0..Compose.entry_bytes];
        for (0..max_seq) |k| std.mem.writeInt(u32, b[k * 4 ..][0..4], s.keys[k], .little);
        std.mem.writeInt(u32, b[16..20], s.out, .little);
    }
    return .{ .bytes = buf[0 .. seqs.len * Compose.entry_bytes] };
}

test "AltGr is Level 3 on a layout that has one; Alt elsewhere" {
    const l = testLayout();
    var r = Rig.init(&l);
    _ = r.ev(100, true);
    const e = r.ev(18, true).?;
    try testing.expectEqual(@as(?u21, 0x20ac), e.text());
    try testing.expect(e.mods.level3 and !e.mods.alt);
    _ = r.ev(18, false);
    // A key with no third level types its first.
    try testing.expectEqual(@as(?u21, 'q'), r.text(16));
    _ = r.ev(100, false);
    var u = Rig.init(&us);
    _ = u.ev(100, true);
    const b = u.ev(48, true).?;
    try testing.expect(b.mods.alt);
    try testing.expectEqual(@as(u8, action.word_left), b.action);
}

test "dead keys: combine, fall through, twice, then space, cancelled by focus" {
    const l = testLayout();
    var buf: [200]u8 = undefined;
    var r = Rig.init(&l);
    r.s.compose = testCompose(&buf);
    const d = r.ev(40, true).?;
    try testing.expect(d.dead_pending);
    try testing.expectEqual(@as(u21, 0), d.cp);
    _ = r.ev(40, false);
    const a = r.ev(30, true).?;
    try testing.expectEqual(@as(?u21, 0xe1), a.text());
    try testing.expect(a.composed);
    _ = r.ev(30, false);
    // Shift + dead key: diaeresis, then u.
    _ = r.ev(42, true);
    _ = r.tap(40);
    _ = r.ev(42, false);
    try testing.expectEqual(@as(?u21, 0xfc), r.text(22));
    // Dead acute then q: the acute and the q, two events from one press.
    _ = r.tap(40);
    var o: Out = .{};
    r.s.feed(16, true, 0, &o);
    _ = r.ev(16, false);
    try testing.expectEqual(@as(usize, 2), o.n);
    try testing.expectEqual(@as(u21, 0xb4), Event.unpack(o.words[0]).cp);
    try testing.expectEqual(@as(u21, 'q'), Event.unpack(o.words[1]).cp);
    // Twice, and then Space: the acute alone.
    _ = r.tap(40);
    try testing.expectEqual(@as(?u21, 0xb4), r.text(40));
    _ = r.tap(40);
    try testing.expectEqual(@as(?u21, 0xb4), r.text(57));
    // Focus moved: a pending dead key is dropped.
    _ = r.tap(40);
    r.s.cancel();
    try testing.expectEqual(@as(?u21, 'a'), r.text(30));
    // A chord in the middle: dropped, and the chord is a chord.
    _ = r.tap(40);
    _ = r.ev(125, true);
    try testing.expectEqual(@as(u8, action.copy), r.tap(46));
    _ = r.ev(125, false);
    try testing.expectEqual(@as(?u21, 'a'), r.text(30));
    // Dead keys never repeat.
    _ = r.ev(40, true);
    try testing.expectEqual(@as(?u64, null), r.s.nextDue());
}

test "the Compose key: a sequence, a non-sequence swallowed, off by default" {
    var buf: [200]u8 = undefined;
    var r = Rig.init(&us);
    r.s.compose = testCompose(&buf);
    // Off: Right Meta is Meta.
    try testing.expect(r.ev(126, true).?.mods.meta);
    _ = r.ev(126, false);
    r.s.compose_key = code.rmeta;
    try testing.expect(r.ev(126, true).?.dead_pending);
    _ = r.ev(126, false);
    try testing.expect(r.ev(24, true).?.dead_pending);
    _ = r.ev(24, false);
    try testing.expectEqual(@as(?u21, 0x153), r.text(18));
    _ = r.tap(126);
    try testing.expectEqual(@as(u8, 0), r.tap(16)); // Compose q: nothing
    try testing.expectEqual(@as(?u21, 'q'), r.text(16));
    // Caps Lock as the Compose key locks nothing.
    r.s.compose_key = code.caps;
    _ = r.tap(58);
    try testing.expect(!r.s.caps);
    _ = r.tap(31);
    try testing.expectEqual(@as(?u21, 0xdf), r.text(31));
    // On a trusted surface there is no Compose: Caps Lock locks, and
    // o then e are o and e (upper case), never œ.
    r.s.compose_off = true;
    _ = r.tap(58);
    try testing.expect(r.s.caps);
    try testing.expectEqual(@as(?u21, 'O'), r.text(24));
    try testing.expectEqual(@as(?u21, 'E'), r.text(18));
    _ = r.tap(58);
    r.s.compose_off = false;
}

test "shortcuts by letter: a Latin layout's own, a non-Latin one's companion" {
    // AZERTY's top-left letter row: the key at US Q is printed A, at US W
    // is printed Z.
    var fr = us;
    fr.keys[16].syms = .{ 'a', 'A', 0, 0 };
    fr.keys[17].syms = .{ 'z', 'Z', 0, 0 };
    fr.keys[44].syms = .{ 'w', 'W', 0, 0 };
    var r = Rig.init(&fr);
    _ = r.ev(125, true);
    try testing.expectEqual(@as(u8, action.undo), r.tap(17)); // the key printed Z
    try testing.expectEqual(@as(u8, action.close_window), r.tap(44)); // the key printed W
    try testing.expectEqual(@as(u8, action.select_all), r.tap(16));
    _ = r.ev(125, false);
    _ = r.ev(29, true);
    try testing.expectEqual(@as(u8, 26), r.tap(17)); // Ctrl-Z
    _ = r.ev(29, false);
    // A Cyrillic layout: shortcuts on US positions, text in Cyrillic.
    var ru = us;
    ru.latin = false;
    ru.keys[46].syms = .{ 0x441, 0x421, 0, 0 }; // с С
    ru.keys[46].caps = .two;
    var c = Rig.init(&ru);
    try testing.expectEqual(@as(?u21, 0x441), c.text(46));
    _ = c.ev(125, true);
    try testing.expectEqual(@as(u8, action.copy), c.tap(46));
    _ = c.ev(125, false);
    _ = c.ev(29, true);
    try testing.expectEqual(@as(u8, 3), c.tap(46));
}

test "Control-Alt-Space cycles the layouts and types nothing" {
    var de = us;
    Layout.set(&de.name, &de.name_len, "de");
    de.keys[21].syms = .{ 'z', 'Z', 0, 0 };
    var r = Rig.init(&us);
    r.s.setLayouts(&.{ &us, &de }, &.{ &us, &de }, null);
    r.s.changed = .{};
    try testing.expectEqual(@as(?u21, 'y'), r.text(21));
    _ = r.ev(29, true);
    _ = r.ev(56, true);
    try testing.expectEqual(@as(?Event, null), r.ev(57, true));
    _ = r.ev(57, false);
    _ = r.ev(56, false);
    _ = r.ev(29, false);
    try testing.expect(r.s.changed.layout);
    try testing.expectEqualStrings("de", r.s.layout().nameStr());
    try testing.expectEqual(@as(?u21, 'z'), r.text(21));
    r.s.setLayouts(&.{ &us, &de }, &.{ &us, &de }, "de");
    try testing.expectEqualStrings("de", r.s.layout().nameStr());
}

test "sticky keys: Shift tapped then a letter is a capital, once; twice locks" {
    var r = Rig.init(&us);
    r.s.setFilters(.{ .sticky = true });
    _ = r.tap(42);
    try testing.expect(r.s.mods().shift);
    try testing.expectEqual(@as(?u21, 'A'), r.text(30));
    try testing.expectEqual(@as(?u21, 'b'), r.text(48));
    // Twice: locked until tapped again.
    _ = r.tap(42);
    _ = r.tap(42);
    try testing.expectEqual(@as(?u21, 'A'), r.text(30));
    try testing.expectEqual(@as(?u21, 'B'), r.text(48));
    _ = r.tap(42);
    try testing.expectEqual(@as(?u21, 'c'), r.text(46));
    // A modifier held as a chord is a chord, not a latch.
    _ = r.ev(29, true);
    try testing.expectEqual(@as(u8, 3), r.tap(46));
    _ = r.ev(29, false);
    try testing.expectEqual(@as(u8, 0), r.s.latched);
    try testing.expectEqual(@as(?u21, 'c'), r.text(46));
    // Command latched then C: Copy.
    _ = r.tap(125);
    try testing.expectEqual(@as(u8, action.copy), r.tap(46));
    // The Compose key is never a sticky modifier (Right Meta as Compose).
    var buf: [200]u8 = undefined;
    r.s.compose = testCompose(&buf);
    r.s.compose_key = code.rmeta;
    _ = r.tap(126);
    _ = r.tap(24);
    try testing.expectEqual(@as(?u21, 0x153), r.text(18));
}

test "slow keys: a key counts once held long enough; a brush is nothing" {
    var r = Rig.init(&us);
    r.s.setFilters(.{ .slow = 300 });
    var o: Out = .{};
    r.s.feed(30, true, 1000, &o);
    try testing.expectEqual(@as(usize, 0), o.n);
    try testing.expectEqual(@as(?u64, 1300), r.s.nextDue());
    r.s.tick(1299, &o);
    try testing.expectEqual(@as(usize, 0), o.n);
    r.s.tick(1300, &o);
    try testing.expectEqual(@as(usize, 1), o.n);
    try testing.expectEqual(@as(?u21, 'a'), Event.unpack(o.words[0]).text());
    // Repeat starts from the acceptance.
    try testing.expectEqual(@as(?u64, 1700), r.s.nextDue());
    o = .{};
    r.s.feed(30, false, 1400, &o);
    try testing.expectEqual(Phase.release, Event.unpack(o.words[0]).phase);
    // A brush: down and up within the time, nothing at all.
    o = .{};
    r.s.feed(31, true, 2000, &o);
    r.s.feed(31, false, 2100, &o);
    r.s.tick(2400, &o);
    try testing.expectEqual(@as(usize, 0), o.n);
}

test "bounce keys: a second press too soon after the first is dropped" {
    var r = Rig.init(&us);
    r.s.setFilters(.{ .bounce = 100 });
    var o: Out = .{};
    r.s.feed(30, true, 1000, &o);
    r.s.feed(30, false, 1050, &o);
    r.s.feed(30, true, 1080, &o); // bounce
    r.s.feed(30, false, 1090, &o);
    r.s.feed(30, true, 1300, &o); // a press
    var presses: usize = 0;
    for (o.events()) |w| {
        if (Event.unpack(w).phase == .press) presses += 1;
    }
    try testing.expectEqual(@as(usize, 2), presses);
    // Another key is never held back by it.
    o = .{};
    r.s.feed(31, true, 1301, &o);
    try testing.expectEqual(@as(usize, 1), o.n);
}

test "repeat delay, rate and off, as settings" {
    var r = Rig.init(&us);
    r.s.delay = 250;
    r.s.interval = 50;
    var o: Out = .{};
    r.s.feed(30, true, 0, &o);
    var n: usize = 0;
    var t: u64 = 0;
    while (t <= 1000) : (t += 5) {
        o = .{};
        r.s.tick(t, &o);
        n += o.n;
    }
    // At 250, 300, ... 1000: 16 repeats in the second held.
    try testing.expectEqual(@as(usize, 16), n);
}
