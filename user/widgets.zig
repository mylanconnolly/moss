//! Native controls shared by document windows and dialogs: the user-side
//! binding of the UI toolkit (lib/ui). The toolkit owns the models and the
//! arithmetic; this file owns what only a program can — the frame's pixels
//! and glyph metrics, the clipboard, and the wire's key bytes, which it
//! maps to the toolkit's semantic text commands.
const wf = @import("windowframe.zig");
const shared = @import("shared");
const ui = @import("mosslib").ui;
const clip = @import("clipboard.zig");
const textkeys = @import("textkeys.zig");
pub const Rect = ui.Rect;
pub const contains = ui.contains;
pub fn height() usize {
    return ui.paint.controlHeight(wf.brush());
}
pub const Button = struct {
    pub fn draw(r: Rect, label: []const u8, icon: []const u8, focused: bool, primary: bool, disabled: bool) void {
        ui.paint.button(wf.brush(), r, label, ui.icons.parse(icon), .{ .focused = focused, .primary = primary, .disabled = disabled });
    }
};
pub fn input(r: Rect, ed: *ui.text.Editor, focused: bool) void {
    ui.paint.field(wf.brush(), r, ed, .{ .focused = focused });
}

/// The wire's key byte as a text command (user/textkeys.zig: the one
/// table the chrome's fields and a web page's share).
pub const textCommand = textkeys.textCommand;

/// A key for a focused field (its byte and the character it types,
/// `textkeys`): clipboard shortcuts here (they need the
/// session clipboard), everything else through `textCommand`. True when
/// the field consumed the key.
pub fn fieldKey(ed: anytype, ch: u8, cp: u21) bool {
    return fieldKeyOpts(ed, ch, cp, .{});
}
pub const FieldOptions = struct {
    /// A password field: paste yes, copy and cut never.
    secret: bool = false,
};
pub fn fieldKeyOpts(ed: anytype, ch: u8, cp: u21, opts: FieldOptions) bool {
    if (textkeys.isClipboardKey(ch)) {
        ed.typing = false;
        if (textkeys.isPasteKey(ch)) {
            if (clip.get()) |text| ed.paste(text);
        } else if (!opts.secret and ed.low() != ed.high()) {
            if (clip.set(ed.buf[ed.low()..ed.high()]) and textkeys.isCutKey(ch)) ed.apply(.backspace);
        }
        return true;
    }
    const cmd = textCommand(ch, cp) orelse return false;
    ed.apply(cmd);
    return true;
}
