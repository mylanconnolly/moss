//! Seat keys on the wire. The registry of the seat's private actions,
//! the rich key event (one 64-bit word) and the keymap that makes both
//! live in `lib/keymap.zig` (pure, host-tested; keysvc runs it); this is
//! where every program reaches them. Terminals translate actions to
//! console sequences before forwarding to apps (`ConsoleKeys`).
const std = @import("std");
pub const keymap = @import("keymap");
pub const Event = keymap.Event;
pub const Mods = keymap.Mods;
pub const Phase = keymap.Phase;

pub const switch_window = keymap.action.switch_window;
pub const back_tab = keymap.action.back_tab;
pub const home = keymap.action.home;
pub const end = keymap.action.end;
pub const delete = keymap.action.delete;
pub const word_left = keymap.action.word_left;
pub const word_right = keymap.action.word_right;
pub const select_all = keymap.action.select_all;
pub const select_left = keymap.action.select_left;
pub const select_right = keymap.action.select_right;
pub const select_home = keymap.action.select_home;
pub const select_end = keymap.action.select_end;
pub const select_word_left = keymap.action.select_word_left;
pub const select_word_right = keymap.action.select_word_right;
pub const delete_word = keymap.action.delete_word;
pub const up = keymap.action.up;
pub const down = keymap.action.down;
pub const left = keymap.action.left;
pub const right = keymap.action.right;
pub const copy = keymap.action.copy;
pub const cut = keymap.action.cut;
pub const paste = keymap.action.paste;
pub const undo = keymap.action.undo;
pub const redo = keymap.action.redo;
pub const new_document = keymap.action.new_document;
pub const open_document = keymap.action.open_document;
pub const save_document = keymap.action.save_document;
pub const save_as = keymap.action.save_as;
pub const find = keymap.action.find;
pub const close_window = keymap.action.close_window;
pub const doc_home = keymap.action.doc_home;
pub const doc_end = keymap.action.doc_end;
pub const select_up = keymap.action.select_up;
pub const select_down = keymap.action.select_down;
pub const select_doc_home = keymap.action.select_doc_home;
pub const select_doc_end = keymap.action.select_doc_end;
pub const minimize = keymap.action.minimize;
pub const enclosing_folder = keymap.action.enclosing_folder;
pub const refresh = keymap.action.refresh;
pub const home_folder = keymap.action.home_folder;
pub const menu_focus = keymap.action.menu_focus;
pub const next_tab = keymap.action.next_tab;
pub const previous_tab = keymap.action.previous_tab;
pub const close_all = keymap.action.close_all;
pub const launcher = keymap.action.launcher;
pub const toggle_comment = keymap.action.toggle_comment;
pub const duplicate_line = keymap.action.duplicate_line;
pub const delete_line = keymap.action.delete_line;
pub const move_line_up = keymap.action.move_line_up;
pub const move_line_down = keymap.action.move_line_down;
pub const replace = keymap.action.replace;
pub const replace_all = keymap.action.replace_all;
pub const delete_word_right = keymap.action.delete_word_right;
pub const new_folder = keymap.action.new_folder;
pub const rename_item = keymap.action.rename_item;
pub const next_problem = keymap.action.next_problem;
pub const previous_problem = keymap.action.previous_problem;
pub const complete = keymap.action.complete;
pub const readonly_view = keymap.action.readonly_view;
pub const leave_view = keymap.action.leave_view;
pub const page_up = keymap.action.page_up;
pub const page_down = keymap.action.page_down;
// 180..211 are the application keys of a custom menu (shared/menus.zig:
// `app_item_base` + item index); no chord produces them.
/// Cmd-W closes the active document in tabbed apps, otherwise its window.
pub const close_document = close_window;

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

