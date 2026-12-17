//! A key event word (`lib/keymap.zig`'s `Event`, what the seat's
//! keyboard service makes and the compositor hands the focused window)
//! as a web page's `KeyboardEvent` sees it: `key`, `code`, the legacy
//! `keyCode` and `charCode`, the modifiers, `repeat`, `location`, and
//! what `getModifierState` answers.
//!
//! The names are the W3C's: "UI Events KeyboardEvent key Values" for
//! `key` (a character as itself; "Enter", "ArrowLeft", "Shift", "Dead"
//! for a dead key that has typed nothing yet), "UI Events KeyboardEvent
//! code Values" for `code` (where the key sits on a US keyboard:
//! "KeyA", "Digit1", "ShiftLeft", "Numpad7"), and the UI Events
//! specification's legacy key codes (its "Legacy key models" note).
//! The physical keys are the evdev numbers the keyboards' drivers give
//! (the same numbers `lib/keymap.zig` uses); the table below is the
//! standard one, written from the specification's list of codes.
//!
//! Pure: no page, no syscall. `user/webpage.zig` makes a `KeyInfo` from
//! each word with `fromWord`, and `lib/web/script.zig` fires it.

const std = @import("std");

/// The word's fields this file reads: the layout of `lib/keymap.zig`'s
/// `Event` (DESIGN, "The keyboard: a seat service"), decoded here
/// because the web library is not built with the seat's module;
/// `user/webpage.zig` checks at compile time that the two agree.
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
pub const Phase = enum(u2) { press = 0, repeat = 1, release = 2 };
pub const Event = struct {
    cp: u21 = 0,
    action: u8 = 0,
    code: u9 = 0,
    mods: Mods = .{},
    phase: Phase = .press,
    dead_pending: bool = false,
    composed: bool = false,

    pub fn pack(e: Event) u64 {
        return @as(u64, e.cp) | @as(u64, e.action) << 21 | @as(u64, e.code) << 29 |
            @as(u64, @as(u8, @bitCast(e.mods))) << 38 | @as(u64, @intFromEnum(e.phase)) << 46 |
            @as(u64, @intFromBool(e.dead_pending)) << 48 | @as(u64, @intFromBool(e.composed)) << 49;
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
        };
    }
    /// The character it types into a field (the seat's rule): printable,
    /// no action, no Control, Alt or Meta, not a release.
    pub fn text(e: Event) ?u21 {
        if (e.phase == .release or e.action != 0) return null;
        if (e.mods.ctrl or e.mods.alt or e.mods.meta) return null;
        if (e.cp < 32 or e.cp == 127 or (e.cp >= 0x80 and e.cp < 0xa0)) return null;
        return e.cp;
    }
};

/// The seat's actions this file names (`lib/keymap.zig`'s registry).
pub const action = struct {
    pub const back_tab = 129;
    pub const home = 130;
    pub const end = 131;
    pub const delete = 132;
    pub const up = 143;
    pub const down = 144;
    pub const left = 145;
    pub const right = 146;
    pub const doc_home = 158;
    pub const doc_end = 159;
    pub const page_up = 220;
    pub const page_down = 221;
};

/// Evdev numbers of the keys named by kind here (the standard ones).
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

/// The physical keys a word can name (its 9-bit evdev code).
pub const max_code = 512;

/// `getModifierState`'s bits (and the four held modifiers the event's
/// `shiftKey` … `metaKey` say).
pub const lock_shift: u8 = 1;
pub const lock_ctrl: u8 = 2;
pub const lock_alt: u8 = 4;
pub const lock_meta: u8 = 8;
pub const lock_altgraph: u8 = 16;
pub const lock_caps: u8 = 32;
pub const lock_num: u8 = 64;

/// What a key press is to the DOM. `key` points into `KeyText` when it
/// is a character (the caller's), else at a static name.
pub const KeyInfo = struct {
    key: []const u8,
    code: []const u8,
    key_code: i32,
    char_code: i32 = 0,
    /// It types a character: `keypress` is fired for it.
    printable: bool = false,
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    meta: bool = false,
    repeat: bool = false,
    /// 0 standard, 1 left, 2 right, 3 numpad.
    location: i32 = 0,
    /// `getModifierState`'s answers (`lock_*`).
    mods: u8 = 0,
};

/// Room for a `key` that is a character (UTF-8, at most four bytes).
pub const KeyText = [4]u8;

/// The word as the DOM sees it: `key` from the code point it typed (or
/// the named key, or the action the seat made of it), `code` from the
/// physical key. `held` is the modifiers to report (a release's own, so
/// a keyup says what is held after it); `buf` holds a character's text.
pub fn fromWord(w: u64, buf: *KeyText) KeyInfo {
    const e = Event.unpack(w);
    const at: u16 = e.code;
    var k: KeyInfo = .{
        .key = keyName(e, buf),
        .code = codeName(at),
        .key_code = legacyCode(e),
        .shift = e.mods.shift,
        .ctrl = e.mods.ctrl,
        .alt = e.mods.alt,
        .meta = e.mods.meta,
        .repeat = e.phase == .repeat,
        .location = location(at),
    };
    if (e.mods.shift) k.mods |= lock_shift;
    if (e.mods.ctrl) k.mods |= lock_ctrl;
    if (e.mods.alt) k.mods |= lock_alt;
    if (e.mods.meta) k.mods |= lock_meta;
    if (e.mods.level3) k.mods |= lock_altgraph;
    if (e.mods.caps) k.mods |= lock_caps;
    if (e.mods.num) k.mods |= lock_num;
    // keypress: for a key that types a character (Enter too, as every
    // browser does), never for a modifier, an arrow or a dead key.
    if (e.text()) |cp| {
        k.printable = true;
        k.char_code = @intCast(cp);
    } else if (e.action == 0 and (e.cp == '\n' or e.cp == '\r') and !e.mods.alt and !e.mods.meta) {
        k.printable = true;
        k.char_code = 13;
    }
    return k;
}

/// The `key` for the same physical key's release, as its press said it
/// (a key's keyup names what its keydown named), with the modifiers the
/// release reports.
pub fn releaseOf(press: u64, release: u64, buf: *KeyText) KeyInfo {
    var k = fromWord(press, buf);
    var scratch: KeyText = undefined;
    const r = fromWord(release, &scratch);
    k.shift = r.shift;
    k.ctrl = r.ctrl;
    k.alt = r.alt;
    k.meta = r.meta;
    k.mods = r.mods;
    k.repeat = false;
    k.printable = false;
    k.char_code = 0;
    return k;
}

fn keyName(e: Event, buf: *KeyText) []const u8 {
    if (e.dead_pending and e.cp == 0) return "Dead";
    switch (e.action) {
        0 => {},
        action.up => return "ArrowUp",
        action.down => return "ArrowDown",
        action.left => return "ArrowLeft",
        action.right => return "ArrowRight",
        action.home, action.doc_home => return "Home",
        action.end, action.doc_end => return "End",
        action.delete => return "Delete",
        action.page_up => return "PageUp",
        action.page_down => return "PageDown",
        action.back_tab => return "Tab",
        // Any other action is a chord (Cmd-C, Shift-arrow): the key
        // is what the key would have typed, else its own name.
        else => {},
    }
    // A Control chord's control code (Ctrl-C is 3): the letter its key
    // has where it sits.
    if (e.cp > 0 and e.cp < 32 and e.cp != 8 and e.cp != 9 and e.cp != 10 and e.cp != 13 and e.cp != 27) {
        const name = codeName(e.code);
        if (std.mem.startsWith(u8, name, "Key") and name.len == 4) {
            buf[0] = if (e.mods.shift) name[3] else std.ascii.toLower(name[3]);
            return buf[0..1];
        }
    }
    switch (e.cp) {
        0 => {},
        '\n', '\r' => return "Enter",
        '\t' => return "Tab",
        8 => return "Backspace",
        27 => return "Escape",
        127 => return "Delete",
        else => if (e.cp >= 32 and !(e.cp >= 0x80 and e.cp < 0xa0)) {
            const n = std.unicode.utf8Encode(e.cp, buf) catch return "Unidentified";
            return buf[0..n];
        },
    }
    return namedKey(e);
}

/// A key that types nothing (a modifier, a function key), or a chord's
/// key with no character: its name by where it is.
fn namedKey(e: Event) []const u8 {
    const c: u16 = e.code;
    return switch (c) {
        code.lshift, code.rshift => "Shift",
        code.lctrl, code.rctrl => "Control",
        code.lalt => "Alt",
        // Right Alt is AltGraph on a layout that has a third level (the
        // seat says Level 3 is held), else Alt.
        code.ralt => if (e.mods.level3) "AltGraph" else "Alt",
        code.lmeta, code.rmeta => "Meta",
        code.caps => "CapsLock",
        code.num => "NumLock",
        code.scroll => "ScrollLock",
        code.menu => "ContextMenu",
        code.esc => "Escape",
        code.backspace => "Backspace",
        code.tab => "Tab",
        code.enter, code.kp_enter => "Enter",
        59...68 => fkeys[c - 59],
        87 => "F11",
        88 => "F12",
        102 => "Home",
        103 => "ArrowUp",
        104 => "PageUp",
        105 => "ArrowLeft",
        106 => "ArrowRight",
        107 => "End",
        108 => "ArrowDown",
        109 => "PageDown",
        110 => "Insert",
        111 => "Delete",
        99 => "PrintScreen",
        119 => "Pause",
        92 => "Convert",
        94 => "NonConvert",
        122 => "HangulMode",
        123 => "HanjaMode",
        else => "Unidentified",
    };
}

const fkeys = [_][]const u8{ "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10" };

/// UI Events `code` values by evdev number: where the key is on a US
/// keyboard, whatever the layout types with it.
pub fn codeName(c: u16) []const u8 {
    if (c < code_names.len) {
        const n = code_names[c];
        if (n.len > 0) return n;
    }
    return "Unidentified";
}

const code_names: [128][]const u8 = blk: {
    var t: [128][]const u8 = @splat("");
    const rows = .{
        .{ 1, "Escape" },        .{ 2, "Digit1" },        .{ 3, "Digit2" },          .{ 4, "Digit3" },
        .{ 5, "Digit4" },        .{ 6, "Digit5" },        .{ 7, "Digit6" },          .{ 8, "Digit7" },
        .{ 9, "Digit8" },        .{ 10, "Digit9" },       .{ 11, "Digit0" },         .{ 12, "Minus" },
        .{ 13, "Equal" },        .{ 14, "Backspace" },    .{ 15, "Tab" },            .{ 16, "KeyQ" },
        .{ 17, "KeyW" },         .{ 18, "KeyE" },         .{ 19, "KeyR" },           .{ 20, "KeyT" },
        .{ 21, "KeyY" },         .{ 22, "KeyU" },         .{ 23, "KeyI" },           .{ 24, "KeyO" },
        .{ 25, "KeyP" },         .{ 26, "BracketLeft" },  .{ 27, "BracketRight" },   .{ 28, "Enter" },
        .{ 29, "ControlLeft" },  .{ 30, "KeyA" },         .{ 31, "KeyS" },           .{ 32, "KeyD" },
        .{ 33, "KeyF" },         .{ 34, "KeyG" },         .{ 35, "KeyH" },           .{ 36, "KeyJ" },
        .{ 37, "KeyK" },         .{ 38, "KeyL" },         .{ 39, "Semicolon" },      .{ 40, "Quote" },
        .{ 41, "Backquote" },    .{ 42, "ShiftLeft" },    .{ 43, "Backslash" },      .{ 44, "KeyZ" },
        .{ 45, "KeyX" },         .{ 46, "KeyC" },         .{ 47, "KeyV" },           .{ 48, "KeyB" },
        .{ 49, "KeyN" },         .{ 50, "KeyM" },         .{ 51, "Comma" },          .{ 52, "Period" },
        .{ 53, "Slash" },        .{ 54, "ShiftRight" },   .{ 55, "NumpadMultiply" }, .{ 56, "AltLeft" },
        .{ 57, "Space" },        .{ 58, "CapsLock" },     .{ 59, "F1" },             .{ 60, "F2" },
        .{ 61, "F3" },           .{ 62, "F4" },           .{ 63, "F5" },             .{ 64, "F6" },
        .{ 65, "F7" },           .{ 66, "F8" },           .{ 67, "F9" },             .{ 68, "F10" },
        .{ 69, "NumLock" },      .{ 70, "ScrollLock" },   .{ 71, "Numpad7" },        .{ 72, "Numpad8" },
        .{ 73, "Numpad9" },      .{ 74, "NumpadSubtract" }, .{ 75, "Numpad4" },      .{ 76, "Numpad5" },
        .{ 77, "Numpad6" },      .{ 78, "NumpadAdd" },    .{ 79, "Numpad1" },        .{ 80, "Numpad2" },
        .{ 81, "Numpad3" },      .{ 82, "Numpad0" },      .{ 83, "NumpadDecimal" },  .{ 86, "IntlBackslash" },
        .{ 87, "F11" },          .{ 88, "F12" },          .{ 89, "IntlRo" },         .{ 92, "Convert" },
        .{ 94, "NonConvert" },   .{ 96, "NumpadEnter" },  .{ 97, "ControlRight" },   .{ 98, "NumpadDivide" },
        .{ 99, "PrintScreen" },  .{ 100, "AltRight" },    .{ 102, "Home" },          .{ 103, "ArrowUp" },
        .{ 104, "PageUp" },      .{ 105, "ArrowLeft" },   .{ 106, "ArrowRight" },    .{ 107, "End" },
        .{ 108, "ArrowDown" },   .{ 109, "PageDown" },    .{ 110, "Insert" },        .{ 111, "Delete" },
        .{ 117, "NumpadEqual" }, .{ 119, "Pause" },       .{ 122, "Lang1" },         .{ 123, "Lang2" },
        .{ 124, "IntlYen" },     .{ 125, "MetaLeft" },    .{ 126, "MetaRight" },     .{ 127, "ContextMenu" },
    };
    for (rows) |r| t[r[0]] = r[1];
    break :blk t;
};

/// 1 left, 2 right, 3 the numeric keypad, else 0 (UI Events'
/// `DOM_KEY_LOCATION_*`).
fn location(c: u16) i32 {
    return switch (c) {
        code.lshift, code.lctrl, code.lalt, code.lmeta => 1,
        code.rshift, code.rctrl, code.ralt, code.rmeta => 2,
        55, 71...83, 96, 98, 117 => 3,
        else => 0,
    };
}

/// The legacy `keyCode`: the key's upper-case letter or digit where it
/// sits on a US keyboard, the named keys' numbers, the punctuation's
/// (the UI Events note's fixed virtual key codes).
fn legacyCode(e: Event) i32 {
    const c: u16 = e.code;
    const name = codeName(c);
    if (std.mem.startsWith(u8, name, "Key") and name.len == 4) return name[3];
    if (std.mem.startsWith(u8, name, "Digit") and name.len == 6) return name[5];
    if (c >= 59 and c <= 68) return @as(i32, 112) + (c - 59);
    if (c >= 71 and c <= 83) return switch (c) {
        71 => 103, 72 => 104, 73 => 105, 75 => 100, 76 => 101, 77 => 102,
        79 => 97, 80 => 98, 81 => 99, 82 => 96, 83 => 110, 74 => 109, 78 => 107,
        else => 0,
    };
    return switch (c) {
        code.backspace => 8,
        code.tab => 9,
        code.enter, code.kp_enter => 13,
        code.lshift, code.rshift => 16,
        code.lctrl, code.rctrl => 17,
        code.lalt, code.ralt => 18,
        119 => 19,
        code.caps => 20,
        code.esc => 27,
        code.space => 32,
        104 => 33,
        109 => 34,
        107 => 35,
        102 => 36,
        105 => 37,
        103 => 38,
        106 => 39,
        108 => 40,
        110 => 45,
        111 => 46,
        code.lmeta => 91,
        code.rmeta => 92,
        code.menu => 93,
        55 => 106,
        98 => 111,
        87 => 122,
        88 => 123,
        code.num => 144,
        code.scroll => 145,
        39 => 186,
        13 => 187,
        51 => 188,
        12 => 189,
        52 => 190,
        53 => 191,
        41 => 192,
        26 => 219,
        43 => 220,
        27 => 221,
        40 => 222,
        else => 0,
    };
}

test "keys: a word as the DOM's key, code and modifiers" {
    var b: KeyText = undefined;
    // `a` on US: KeyA, 65, a character.
    var k = fromWord((Event{ .cp = 'a', .code = 30 }).pack(), &b);
    try std.testing.expectEqualStrings("a", k.key);
    try std.testing.expectEqualStrings("KeyA", k.code);
    try std.testing.expectEqual(@as(i32, 65), k.key_code);
    try std.testing.expect(k.printable and !k.shift);
    // Shift held: A, shiftKey.
    k = fromWord((Event{ .cp = 'A', .code = 30, .mods = .{ .shift = true } }).pack(), &b);
    try std.testing.expectEqualStrings("A", k.key);
    try std.testing.expect(k.shift and k.mods & lock_shift != 0);
    // On German the key at US Y types z: key "z", code still KeyY.
    k = fromWord((Event{ .cp = 'z', .code = 21 }).pack(), &b);
    try std.testing.expectEqualStrings("z", k.key);
    try std.testing.expectEqualStrings("KeyY", k.code);
    // A dead key pending: "Dead", no keypress; the next key's é.
    k = fromWord((Event{ .code = 13, .dead_pending = true }).pack(), &b);
    try std.testing.expectEqualStrings("Dead", k.key);
    try std.testing.expect(!k.printable);
    k = fromWord((Event{ .cp = 0xe9, .code = 18, .composed = true }).pack(), &b);
    try std.testing.expectEqualStrings("é", k.key);
    try std.testing.expectEqual(@as(i32, 0xe9), k.char_code);
    // An arrow: the seat's action, no keypress.
    k = fromWord((Event{ .action = action.left, .code = 105 }).pack(), &b);
    try std.testing.expectEqualStrings("ArrowLeft", k.key);
    try std.testing.expectEqualStrings("ArrowLeft", k.code);
    try std.testing.expectEqual(@as(i32, 37), k.key_code);
    try std.testing.expect(!k.printable);
    // A lone modifier, on the right; a held key's repeat.
    k = fromWord((Event{ .code = code.rshift, .mods = .{ .shift = true } }).pack(), &b);
    try std.testing.expectEqualStrings("Shift", k.key);
    try std.testing.expectEqualStrings("ShiftRight", k.code);
    try std.testing.expectEqual(@as(i32, 2), k.location);
    k = fromWord((Event{ .cp = 'x', .code = 45, .phase = .repeat }).pack(), &b);
    try std.testing.expect(k.repeat and k.printable);
    // Caps Lock on, AltGr held: getModifierState's bits.
    k = fromWord((Event{ .cp = '@', .code = 16, .mods = .{ .level3 = true, .caps = true } }).pack(), &b);
    try std.testing.expect(k.mods & lock_altgraph != 0 and k.mods & lock_caps != 0 and k.mods & lock_num == 0);
    // A Control chord types nothing: no keypress, key still the letter.
    k = fromWord((Event{ .cp = 'c', .code = 46, .mods = .{ .ctrl = true } }).pack(), &b);
    try std.testing.expectEqualStrings("c", k.key);
    try std.testing.expect(!k.printable and k.ctrl);
    // A release names what its press did.
    var b2: KeyText = undefined;
    k = releaseOf((Event{ .cp = 0xe9, .code = 18, .composed = true }).pack(), (Event{ .code = 18, .phase = .release }).pack(), &b2);
    try std.testing.expectEqualStrings("é", k.key);
    try std.testing.expect(!k.printable and !k.repeat);
}
