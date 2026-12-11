//! The wire's key bytes as the toolkit's text commands: the private
//! seat keys (shared/keyboard.zig), the Emacs control codes, printable
//! ASCII. One table for every field a user types into — the chrome's
//! (user/widgets.zig) and a web page's form fields (user/webpage.zig,
//! which carries no chrome), so Ctrl-W kills a word in both.
const shared = @import("shared");
const ui = @import("mosslib").ui;

/// Null for a byte a text field does not act on.
pub fn textCommand(ch: u8) ?ui.text.Command {
    const k = shared.keyboard;
    return switch (ch) {
        1, k.home => .home,
        5, k.end => .end,
        2, k.left => .left,
        6, k.right => .right,
        k.word_left => .word_left,
        k.word_right => .word_right,
        k.select_left => .select_left,
        k.select_right => .select_right,
        k.select_home => .select_home,
        k.select_end => .select_end,
        k.select_word_left => .select_word_left,
        k.select_word_right => .select_word_right,
        k.select_all => .select_all,
        8, 127 => .backspace,
        4, k.delete => .delete,
        11 => .kill_to_end,
        21 => .kill_to_start,
        23, k.delete_word => .kill_word,
        k.delete_word_right => .kill_word_right,
        25 => .yank,
        26, k.undo => .undo,
        k.redo => .redo,
        else => if (ch >= 32 and ch < 127) .{ .insert = ch } else null,
    };
}

/// The clipboard keys: copy, cut and paste by chord or by control code.
/// A field's owner handles these itself (they need the session's
/// clipboard, which the toolkit never sees).
pub fn isClipboardKey(ch: u8) bool {
    const k = shared.keyboard;
    return ch == k.copy or ch == k.cut or ch == k.paste or ch == 3 or ch == 24 or ch == 22;
}
pub fn isPasteKey(ch: u8) bool {
    return ch == shared.keyboard.paste or ch == 22;
}
pub fn isCutKey(ch: u8) bool {
    return ch == shared.keyboard.cut or ch == 24;
}
