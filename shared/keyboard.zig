//! Byte-oriented seat keys. Extended editing actions are private to the GUI;
//! terminals translate them to console sequences before forwarding to apps.
const std = @import("std");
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
// 180..211 are the application keys of a custom menu (shared/menus.zig:
// `app_item_base` + item index); no chord produces them either.
/// Cmd-W closes the active document in tabbed apps, otherwise its window.
pub const close_document = close_window;

pub const Decoder = struct {
    held: [8]bool = @splat(false),
    pub fn feed(self: *Decoder, code: u16, value: u32) u8 {
        const modifier: ?usize = switch (code) {
            42 => 0,
            54 => 1,
            29 => 2,
            97 => 3,
            56 => 4,
            100 => 5,
            125 => 6,
            126 => 7,
            else => null,
        };
        if (modifier) |i| {
            self.held[i] = value != 0;
            return 0;
        }
        if (value != 1 and value != 2) return 0;
        const shift = self.held[0] or self.held[1];
        const ctrl = self.held[2] or self.held[3];
        const alt = self.held[4] or self.held[5];
        const meta = self.held[6] or self.held[7];
        if (!alt and !meta and ((code == 68 and !ctrl and !shift) or (code == 60 and ctrl and !shift))) return menu_focus;
        if (meta and code == 57 and !ctrl and !alt) return launcher;
        if (ctrl and code == 57 and !meta and !alt) return complete;
        if (code == 15) return if (alt) switch_window else if (ctrl) (if (shift) previous_tab else next_tab) else if (shift) back_tab else '\t';
        if (meta and code == 38 and shift) return readonly_view;
        if (meta and code == 38 and alt) return leave_view;
        if (meta) switch (code) {
            46 => return copy,
            45 => return cut,
            47 => return paste,
            44 => return if (shift) redo else undo,
            49 => return if (shift) new_folder else new_document,
            24 => return open_document,
            31 => return if (shift) save_as else save_document,
            33 => return if (alt) replace else find,
            53 => return toggle_comment,
            32 => if (shift) return duplicate_line,
            37 => if (shift) return delete_line,
            28 => return replace_all,
            17 => return if (shift) close_all else close_window,
            else => {},
        };
        if (meta and code == 30) return select_all;
        if (code == 105 or code == 106 or code == 102 or code == 107) {
            const to_left = code == 105 or code == 102;
            if (meta or code == 102 or code == 107) return if (shift) (if (to_left) select_home else select_end) else (if (to_left) home else end);
            if (alt or ctrl) return if (shift) (if (to_left) select_word_left else select_word_right) else (if (to_left) word_left else word_right);
            return if (shift) (if (to_left) select_left else select_right) else (if (to_left) left else right);
        }
        if (code == 103 or code == 108) {
            const to_up = code == 103;
            if (meta) return if (shift) (if (to_up) select_doc_home else select_doc_end) else (if (to_up) doc_home else doc_end);
            if (alt and !shift) return if (to_up) move_line_up else move_line_down;
            if (shift) return if (to_up) select_up else select_down;
        }
        if (code == 111) return delete;
        if (alt and code == 14) return delete_word;
        // The Emacs word keys: Alt-B, Alt-F, Alt-D.
        if (alt and !ctrl and !meta and !shift) switch (code) {
            48 => return word_left,
            33 => return word_right,
            32 => return delete_word_right,
            else => {},
        };
        if (code == 60 and !ctrl and !alt and !meta and !shift) return rename_item;
        if (code == 66 and !ctrl and !alt and !meta) return if (shift) previous_problem else next_problem;
        var ch = base(code);
        if (ctrl and ch >= 'a' and ch <= 'z') return ch - 'a' + 1;
        if (alt or meta) return 0; // unsupported shortcuts must not insert text
        if (shift) {
            if (ch >= 'a' and ch <= 'z') return ch - 'a' + 'A';
            const plain = "1234567890-=[];'`,./\\";
            const shifted = "!@#$%^&*()_+{}:\"~<>?|";
            if (std.mem.indexOfScalar(u8, plain, ch)) |i| ch = shifted[i];
        }
        return ch;
    }
};

pub fn terminal(ch: u8) []const u8 {
    return switch (ch) {
        up => "\x1b[A",
        down => "\x1b[B",
        left => "\x1b[D",
        right => "\x1b[C",
        home => "\x1b[H",
        end => "\x1b[F",
        delete => "\x1b[3~",
        back_tab => "\x1b[Z",
        // The word keys as a terminal's Alt sends them: Esc, then the key.
        word_left => "\x1bb",
        word_right => "\x1bf",
        delete_word => "\x1b\x7f",
        delete_word_right => "\x1bd",
        else => "",
    };
}

/// Stateful conversion at the terminal boundary. Paste bytes are literal,
/// never seat actions, even when their UTF-8 values overlap private keys.
pub const ConsoleKeys = struct {
    pending: []const u8 = "",
    pub fn pop(self: *ConsoleKeys) ?u8 {
        if (self.pending.len == 0) return null;
        const ch = self.pending[0];
        self.pending = self.pending[1..];
        return ch;
    }
    pub fn feed(self: *ConsoleKeys, ch: u8, literal: bool) ?u8 {
        std.debug.assert(self.pending.len == 0);
        if (literal or ch < 128) return ch;
        self.pending = terminal(ch);
        return self.pop();
    }
};

test "terminal navigation is VT, pasted UTF-8 is literal, GUI actions are dropped" {
    var keys: ConsoleKeys = .{};
    try std.testing.expectEqual(@as(?u8, 27), keys.feed(left, false));
    try std.testing.expectEqual(@as(?u8, '['), keys.pop());
    try std.testing.expectEqual(@as(?u8, 'D'), keys.pop());
    try std.testing.expectEqual(@as(?u8, null), keys.pop());
    try std.testing.expectEqual(@as(?u8, null), keys.feed(select_all, false));
    for ("é世界") |byte| try std.testing.expectEqual(@as(?u8, byte), keys.feed(byte, true));
    for (128..256) |byte| try std.testing.expectEqual(@as(?u8, @intCast(byte)), keys.feed(@intCast(byte), true));
    try std.testing.expectEqual(@as(?u8, '\t'), keys.feed('\t', false));
}

fn base(code: u16) u8 {
    return switch (code) {
        2...11 => "1234567890"[code - 2],
        16 => 'q',
        17 => 'w',
        18 => 'e',
        19 => 'r',
        20 => 't',
        21 => 'y',
        22 => 'u',
        23 => 'i',
        24 => 'o',
        25 => 'p',
        30 => 'a',
        31 => 's',
        32 => 'd',
        33 => 'f',
        34 => 'g',
        35 => 'h',
        36 => 'j',
        37 => 'k',
        38 => 'l',
        44 => 'z',
        45 => 'x',
        46 => 'c',
        47 => 'v',
        48 => 'b',
        49 => 'n',
        50 => 'm',
        57 => ' ',
        28 => '\n', // enter
        15 => '\t', // Tab belongs to the focused window
        1 => 27, // escape (ASCII ESC — dismiss a popup, close the dock)
        13 => '=',
        26 => '[',
        27 => ']',
        39 => ';',
        40 => '\'',
        41 => '`',
        43 => '\\',
        51 => ',',
        52 => '.',
        53 => '/',
        12 => '-', // minus/hyphen
        14 => 8, // backspace (ASCII BS)
        // Arrow keys → private control bytes a GUI uses for navigation
        // (a scrollable list moves its selection); no ASCII of their own.
        103 => up,
        108 => down,
        105 => left,
        106 => right,
        // Page up/down → private control bytes a scrollback client
        // (the terminal) intercepts; no ASCII, ignored by everyone else.
        104 => 0x1e, // page up   (RS)
        109 => 0x1f, // page down (US)
        else => 0,
    };
}

test "modifiers, releases, repeat, and window Tab are distinct" {
    var d: Decoder = .{};
    try std.testing.expectEqual(@as(u8, 9), d.feed(15, 1));
    _ = d.feed(56, 1);
    try std.testing.expectEqual(@as(u8, switch_window), d.feed(15, 1));
    _ = d.feed(56, 0);
    _ = d.feed(42, 1);
    try std.testing.expectEqual(@as(u8, 'A'), d.feed(30, 2));
    try std.testing.expectEqual(@as(u8, select_left), d.feed(105, 1));
    _ = d.feed(54, 1);
    _ = d.feed(42, 0);
    try std.testing.expectEqual(@as(u8, back_tab), d.feed(15, 1));
    _ = d.feed(54, 0);
    _ = d.feed(29, 1);
    try std.testing.expectEqual(@as(u8, 1), d.feed(30, 1));
    try std.testing.expectEqual(@as(u8, 0), d.feed(30, 0));
}

test "Command clipboard and undo preserve Control Emacs actions" {
    var d: Decoder = .{};
    _ = d.feed(125, 1);
    try std.testing.expectEqual(@as(u8, copy), d.feed(46, 1));
    try std.testing.expectEqual(@as(u8, cut), d.feed(45, 1));
    try std.testing.expectEqual(@as(u8, paste), d.feed(47, 1));
    try std.testing.expectEqual(@as(u8, undo), d.feed(44, 1));
    _ = d.feed(42, 1);
    try std.testing.expectEqual(@as(u8, redo), d.feed(44, 1));
    _ = d.feed(125, 0);
    _ = d.feed(42, 0);
    _ = d.feed(29, 1);
    try std.testing.expectEqual(@as(u8, 25), d.feed(21, 1));
    try std.testing.expectEqual(@as(u8, 1), d.feed(30, 1));
}

test "document shortcuts and vertical selection remain window actions" {
    var d: Decoder = .{};
    _ = d.feed(125, 1);
    try std.testing.expectEqual(@as(u8, save_document), d.feed(31, 1));
    try std.testing.expectEqual(@as(u8, open_document), d.feed(24, 1));
    _ = d.feed(42, 1);
    try std.testing.expectEqual(@as(u8, save_as), d.feed(31, 1));
    try std.testing.expectEqual(@as(u8, select_doc_home), d.feed(103, 1));
    _ = d.feed(125, 0);
    try std.testing.expectEqual(@as(u8, select_down), d.feed(108, 1));
    try std.testing.expectEqualStrings("", terminal(save_document));
}

test "a file manager's keys: Shift Cmd N, F2 and Delete" {
    var d: Decoder = .{};
    _ = d.feed(125, 1);
    try std.testing.expectEqual(@as(u8, new_document), d.feed(49, 1));
    _ = d.feed(42, 1);
    try std.testing.expectEqual(@as(u8, new_folder), d.feed(49, 1));
    _ = d.feed(42, 0);
    _ = d.feed(125, 0);
    try std.testing.expectEqual(@as(u8, rename_item), d.feed(60, 1));
    try std.testing.expectEqual(@as(u8, delete), d.feed(111, 1));
    // Ctrl F2 is still the menus' keyboard entry.
    _ = d.feed(29, 1);
    try std.testing.expectEqual(@as(u8, menu_focus), d.feed(60, 1));
    try std.testing.expectEqualStrings("", terminal(new_folder));
}

test "an editor's completion key: Ctrl-Space, not the launcher's Cmd-Space" {
    var d: Decoder = .{};
    _ = d.feed(29, 1);
    try std.testing.expectEqual(@as(u8, complete), d.feed(57, 1));
    _ = d.feed(29, 0);
    try std.testing.expectEqual(@as(u8, ' '), d.feed(57, 1));
    _ = d.feed(125, 1);
    try std.testing.expectEqual(@as(u8, launcher), d.feed(57, 1));
    try std.testing.expectEqualStrings("", terminal(complete));
}

test "an editor's problem keys: F8 and Shift F8" {
    var d: Decoder = .{};
    try std.testing.expectEqual(@as(u8, next_problem), d.feed(66, 1));
    _ = d.feed(42, 1);
    try std.testing.expectEqual(@as(u8, previous_problem), d.feed(66, 1));
    _ = d.feed(42, 0);
    try std.testing.expectEqualStrings("", terminal(next_problem));
}

test "global menu keyboard entry is reserved and ignores release" {
    var d: Decoder = .{};
    try std.testing.expectEqual(@as(u8, menu_focus), d.feed(68, 1));
    try std.testing.expectEqual(@as(u8, 0), d.feed(68, 0));
    _ = d.feed(29, 1);
    try std.testing.expectEqual(@as(u8, menu_focus), d.feed(60, 1));
}

test "tab navigation and close all remain distinct from widget and window traversal" {
    var d: Decoder = .{};
    _ = d.feed(29, 1);
    try std.testing.expectEqual(@as(u8, next_tab), d.feed(15, 1));
    _ = d.feed(42, 1);
    try std.testing.expectEqual(@as(u8, previous_tab), d.feed(15, 1));
    _ = d.feed(29, 0);
    _ = d.feed(125, 1);
    try std.testing.expectEqual(@as(u8, close_all), d.feed(17, 1));
    _ = d.feed(42, 0);
    try std.testing.expectEqual(@as(u8, close_document), d.feed(17, 1));
}

test "application launcher is a seat shortcut and not text" {
    var d: Decoder = .{};
    _ = d.feed(125, 1);
    try std.testing.expectEqual(@as(u8, launcher), d.feed(57, 1));
    try std.testing.expectEqual(@as(u8, 0), d.feed(57, 0));
    var console: ConsoleKeys = .{};
    try std.testing.expectEqual(@as(?u8, null), console.feed(launcher, false));
}

test "the word keys reach a terminal as Alt sequences" {
    var d: Decoder = .{};
    _ = d.feed(56, 1); // Alt
    try std.testing.expectEqual(@as(u8, word_left), d.feed(48, 1));
    try std.testing.expectEqual(@as(u8, word_right), d.feed(33, 1));
    try std.testing.expectEqual(@as(u8, delete_word_right), d.feed(32, 1));
    try std.testing.expectEqual(@as(u8, delete_word), d.feed(14, 1));
    _ = d.feed(56, 0);
    _ = d.feed(29, 1); // Ctrl
    try std.testing.expectEqual(@as(u8, word_left), d.feed(105, 1));
    try std.testing.expectEqual(@as(u8, word_right), d.feed(106, 1));
    try std.testing.expectEqual(@as(u8, 23), d.feed(17, 1)); // Ctrl-W
    try std.testing.expectEqualStrings("\x1bb", terminal(word_left));
    try std.testing.expectEqualStrings("\x1bf", terminal(word_right));
    try std.testing.expectEqualStrings("\x1b\x7f", terminal(delete_word));
    try std.testing.expectEqualStrings("\x1bd", terminal(delete_word_right));
}

test "the editor's line chords" {
    var d: Decoder = .{};
    _ = d.feed(56, 1); // Alt
    try std.testing.expectEqual(@as(u8, move_line_up), d.feed(103, 1));
    try std.testing.expectEqual(@as(u8, move_line_down), d.feed(108, 1));
    _ = d.feed(125, 1); // Alt-Cmd
    try std.testing.expectEqual(@as(u8, replace), d.feed(33, 1));
    _ = d.feed(56, 0);
    try std.testing.expectEqual(@as(u8, find), d.feed(33, 1));
    try std.testing.expectEqual(@as(u8, toggle_comment), d.feed(53, 1));
    try std.testing.expectEqual(@as(u8, replace_all), d.feed(28, 1));
    try std.testing.expectEqual(@as(u8, 0), d.feed(32, 1)); // Cmd-D alone is nothing
    _ = d.feed(42, 1); // Shift-Cmd
    try std.testing.expectEqual(@as(u8, duplicate_line), d.feed(32, 1));
    try std.testing.expectEqual(@as(u8, delete_line), d.feed(37, 1));
    _ = d.feed(125, 0);
    _ = d.feed(42, 0);
    try std.testing.expectEqual(@as(u8, up), d.feed(103, 1));
    try std.testing.expectEqual(@as(u8, '/'), d.feed(53, 1));
}
