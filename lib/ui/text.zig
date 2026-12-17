//! Bounded single-line editor. Positions stay on UTF-8 code-point boundaries.
//!
//! Input is semantic: a `Command`, never a key byte. The binding that owns
//! the keyboard (user/widgets.zig) maps the wire's bytes — including the
//! Emacs control codes — to these; the editor and its tests know only what
//! the user meant.
const std = @import("std");
const textrun = @import("../textrun.zig");

pub const Command = union(enum) {
    /// One printable character, by code point (a key the layout made:
    /// `x`, `é`, `ж`, `क`). Control characters and surrogates insert
    /// nothing.
    insert: u21,
    home,
    end,
    left,
    right,
    word_left,
    word_right,
    select_left,
    select_right,
    select_home,
    select_end,
    select_word_left,
    select_word_right,
    select_all,
    /// Backspace: the selection, else the code point before the caret.
    backspace,
    /// Forward delete: the selection, else the code point after the caret.
    delete,
    /// Emacs C-k: to the end of the line, into the kill buffer.
    kill_to_end,
    /// Emacs C-u: to the start of the line, into the kill buffer.
    kill_to_start,
    /// Emacs C-w: the word before the caret, into the kill buffer.
    kill_word,
    /// Emacs M-d: the word after the caret (to its end), into the kill buffer.
    kill_word_right,
    /// Emacs C-y: insert the kill buffer.
    yank,
    undo,
    redo,
};

/// Where a caret may rest in a field's text: the cluster stops of the
/// text as its face shapes it (`textrun.Stop`), from whoever draws the
/// field (`Typeface.clusters`, the web engine's fonts). Without one an
/// editor steps a code point at a time.
pub const Clusters = struct {
    ctx: *anyopaque,
    stops: *const fn (ctx: *anyopaque, text: []const u8, out: []textrun.Stop) []const textrun.Stop,
};

/// The field's text as displayed — its clusters left to right, bidi
/// resolved (`textrun.Visual`) — from whoever draws it: the web engine's
/// fields (`paint.fieldVisual`), the toolkit's (`Typeface.visual`). With
/// it an editor's Left and Right move on screen, not in memory, across
/// right-to-left text; without it (or for text all left to right) the
/// arrows step clusters in logical order.
pub const Visuals = struct {
    ctx: *anyopaque,
    line: *const fn (ctx: *anyopaque, text: []const u8, out: []textrun.Cell) textrun.Visual,
};

/// The chrome's fields: a name, a search, a passphrase. 256 bytes: a
/// line in a script with three bytes a letter (Devanagari, Thai) is 85
/// letters. Eight undo steps (typing groups into one), so an editor
/// costs what the 64-byte one with 32 did.
pub const Editor = EditorSized(256, 8);

/// The fields of a script's window (the mshl `gui` runtime): any line an
/// app asks for, an address among them, so as long as a page's URL can
/// be (guipage's 2048). Until 2026-12-15 they were `Editor`s, and the
/// browser's address field cut a URL at 64 bytes: a form's result showed
/// as `…&agree=yes&colo`, and Enter there went to the cut one. Four
/// undo steps (a snapshot is the whole line), not thirty-two.
pub const LineEditor = EditorSized(2048, 4);

/// An editor holding at most `capacity` bytes. The chrome's fields are
/// `Editor`; a web page's form fields, which hold a query or a message,
/// are a larger one with the same rules (2026-10-09).
pub fn EditorOf(comptime capacity_: usize) type {
    return EditorSized(capacity_, 32);
}

/// An editor of `capacity` bytes that keeps `depth` undo (and redo)
/// snapshots.
pub fn EditorSized(comptime capacity_: usize, comptime depth: usize) type {
    return struct {
        const Self = @This();
        /// The most text the field holds.
        pub const capacity = capacity_;
        buf: [capacity]u8 = undefined,
        len: usize = 0,
        cursor: usize = 0,
        anchor: usize = 0,
        first: usize = 0,
        kill: [capacity]u8 = undefined,
        kill_len: usize = 0,
        /// A multi-line field (a page's textarea): a paste keeps its line
        /// breaks, and `paste("\n")` is how a newline is typed. A
        /// single-line field flattens them to spaces.
        multiline: bool = false,
        /// The face's cluster stops: arrows, Delete and word motion step
        /// a cluster (a Devanagari syllable, a letter and its marks);
        /// Backspace takes the last code point of the cluster before the
        /// caret (a vowel sign typed by mistake goes, the consonant
        /// stays: Blink's and most platforms' rule). Null: code points.
        clusters: ?Clusters = null,
        /// The displayed line, for visual movement (`Visuals`).
        visual: ?Visuals = null,
        /// Which side of a direction boundary the caret is on: where one
        /// offset is drawn in two places, the character it belongs to
        /// (`next`: the one after it; `prev`: the one before — where
        /// typing and every logical move leave it). Its default is `next`,
        /// the zero value: an editor at rest is all zeroes, so it stays in
        /// BSS (`prev` here moved every program's editors, 137 KB in the page
        /// domain, into its data).
        bias: textrun.Bias = .next,

        undo_items: [depth]Snapshot = undefined,
        redo_items: [depth]Snapshot = undefined,
        undo_len: usize = 0,
        redo_len: usize = 0,
        typing: bool = false,

        const Snapshot = struct { buf: [capacity]u8, len: usize, cursor: usize, anchor: usize };

        fn snapshot(self: *const Self) Snapshot {
            return .{ .buf = self.buf, .len = self.len, .cursor = self.cursor, .anchor = self.anchor };
        }
        fn push(items: *[depth]Snapshot, len: *usize, value: Snapshot) void {
            if (len.* == items.len) {
                std.mem.copyForwards(Snapshot, items[0 .. items.len - 1], items[1..]);
                len.* -= 1;
            }
            items[len.*] = value;
            len.* += 1;
        }
        fn restore(self: *Self, value: Snapshot) void {
            self.buf = value.buf;
            self.len = value.len;
            self.cursor = value.cursor;
            self.anchor = value.anchor;
            self.first = 0;
            self.typing = false;
        }
        pub fn undo(self: *Self, redo: bool) void {
            self.typing = false;
            const src = if (redo) &self.redo_items else &self.undo_items;
            const n = if (redo) &self.redo_len else &self.undo_len;
            if (n.* == 0) return;
            push(if (redo) &self.undo_items else &self.redo_items, if (redo) &self.undo_len else &self.redo_len, self.snapshot());
            n.* -= 1;
            self.restore(src[n.*]);
        }
        fn changed(self: *Self, before: Snapshot, group: bool, was_typing: bool) void {
            if (std.mem.eql(u8, before.buf[0..before.len], self.buf[0..self.len])) return;
            if (!group or !was_typing) push(&self.undo_items, &self.undo_len, before);
            self.redo_len = 0;
            self.typing = group;
        }
        /// Paste is one undo transaction. Reject invalid UTF-8; flatten line breaks
        /// and tabs for a single-line field, and truncate only at code-point edges.
        pub fn paste(self: *Self, text: []const u8) void {
            if (!std.unicode.utf8ValidateSlice(text)) return;
            const before = self.snapshot();
            var clean: [capacity]u8 = undefined;
            var n: usize = 0;
            var i: usize = 0;
            const room = self.buf.len - (self.len - (self.high() - self.low()));
            while (i < text.len) {
                const size = std.unicode.utf8ByteSequenceLength(text[i]) catch return;
                if (text[i] < 32 or text[i] == 127) {
                    if (text[i] == '\r' or text[i] == '\n' or text[i] == '\t') {
                        if (n == room) break;
                        clean[n] = if (self.multiline and text[i] != '\t') '\n' else ' ';
                        n += 1;
                        if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
                    }
                } else {
                    if (n + size > room) break;
                    @memcpy(clean[n..][0..size], text[i..][0..size]);
                    n += size;
                }
                i += size;
            }
            if (n == 0) return;
            self.insert(clean[0..n]);
            self.changed(before, false, false);
            self.typing = false;
        }
        pub fn seed(self: *Self, text: []const u8) void {
            self.undo_len = 0;
            self.redo_len = 0;
            var n = @min(text.len, self.buf.len);
            while (n < text.len and n > 0 and continuation(text[n])) n -= 1;
            @memcpy(self.buf[0..n], text[0..n]);
            self.len = n;
            self.move(n, false);
        }
        pub fn low(self: *const Self) usize {
            return @min(self.cursor, self.anchor);
        }
        pub fn high(self: *const Self) usize {
            return @max(self.cursor, self.anchor);
        }
        /// The caret stop before `pos`: the previous cluster's start.
        pub fn prev(self: *const Self, pos: usize) usize {
            return self.step(pos, false);
        }
        /// The caret stop after `pos`: the next cluster's start.
        pub fn next(self: *const Self, pos: usize) usize {
            return self.step(pos, true);
        }
        /// The code point before `pos` (Backspace's unit).
        pub fn prevCodePoint(self: *const Self, pos: usize) usize {
            var p = pos -| 1;
            while (p > 0 and continuation(self.buf[p])) p -= 1;
            return p;
        }
        pub fn nextCodePoint(self: *const Self, pos: usize) usize {
            var p = @min(pos + 1, self.len);
            while (p < self.len and continuation(self.buf[p])) p += 1;
            return p;
        }
        /// A cluster step: shape the word around `pos` (clusters never
        /// span a space; at most `window` bytes each side) and take the
        /// neighbouring stop. ASCII next to the caret is its own cluster
        /// (nothing joins it but a combining mark, U+0300 and up), so
        /// typing English asks the face for nothing.
        fn step(self: *const Self, pos: usize, forward: bool) usize {
            const b = self.buf[0..self.len];
            if (forward) {
                if (pos >= b.len) return b.len;
                if (b[pos] < 0x80 and (pos + 1 == b.len or b[pos + 1] < 0x80)) return pos + 1;
            } else {
                if (pos == 0) return 0;
                if (b[pos - 1] < 0x80) return pos - 1;
            }
            const c = self.clusters orelse return if (forward) self.nextCodePoint(pos) else self.prevCodePoint(pos);
            const window = 96;
            var lo = pos;
            while (lo > 0 and pos - lo < window and b[lo - 1] != ' ') lo -= 1;
            while (lo < pos and continuation(b[lo])) lo += 1;
            var hi = pos;
            while (hi < b.len and hi - pos < window and b[hi] != ' ') hi += 1;
            while (hi > pos and hi < b.len and continuation(b[hi])) hi -= 1;
            if (forward and hi == pos) return self.nextCodePoint(pos);
            if (!forward and lo == pos) return self.prevCodePoint(pos);
            var out: [2 * window + 2]textrun.Stop = undefined;
            const stops: textrun.Stops = .{ .list = c.stops(c.ctx, b[lo..hi], &out) };
            if (stops.list.len == 0) return if (forward) self.nextCodePoint(pos) else self.prevCodePoint(pos);
            return lo + if (forward) stops.next(pos - lo) else stops.prev(pos - lo);
        }
        pub fn move(self: *Self, pos: usize, select: bool) void {
            self.typing = false;
            self.cursor = @min(pos, self.len);
            if (!select) self.anchor = self.cursor;
            self.bias = .prev;
        }
        /// Move to a caret with its bias (a click on a direction
        /// boundary, a visual step).
        pub fn moveCaret(self: *Self, c: textrun.Caret, select: bool) void {
            self.move(c.offset, select);
            self.bias = c.bias;
        }
        const max_cells = @min(capacity, 1024) + 1;
        /// The displayed line, when it is not all left to right (else
        /// null: the logical rules hold, and cost nothing more).
        fn shown(self: *const Self, cells: *[max_cells]textrun.Cell) ?textrun.Visual {
            const vs = self.visual orelse return null;
            const v = vs.line(vs.ctx, self.buf[0..self.len], cells);
            return if (v.mixed()) v else null;
        }
        /// Left or Right on screen: one display edge (Shift: the selection
        /// grows by it); with a selection and no Shift, to its edge on
        /// that side.
        fn visualStep(self: *Self, v: textrun.Visual, side: textrun.Side, select: bool) void {
            if (!select and self.low() != self.high()) {
                const xa = v.x(.{ .offset = self.low(), .bias = .next });
                const xb = v.x(.{ .offset = self.high(), .bias = .prev });
                const want_lo = if (side == .left) xa <= xb else xa > xb;
                self.moveCaret(if (want_lo) .{ .offset = self.low(), .bias = .next } else .{ .offset = self.high(), .bias = .prev }, false);
                return;
            }
            self.moveCaret(v.move(.{ .offset = self.cursor, .bias = self.bias }, side), select);
        }
        /// A word character: letters, digits, underscore, and anything
        /// beyond ASCII; a double-click selects the run around `pos` of
        /// whichever class is there (the punctuation between words too).
        fn wordChar(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
        }
        /// Select the run of like characters around `pos` (a double-click).
        pub fn selectWordAt(self: *Self, pos: usize) void {
            if (self.len == 0) return;
            const at = @min(pos, self.len - 1);
            const class = wordChar(self.buf[at]);
            var lo = at;
            while (lo > 0 and wordChar(self.buf[lo - 1]) == class) lo -= 1;
            var hi = at + 1;
            while (hi < self.len and wordChar(self.buf[hi]) == class) hi += 1;
            self.move(lo, false);
            self.move(hi, true);
        }
        /// Select the line around the cursor: a field is one line, so
        /// everything (a triple-click); the quadruple click is the same.
        pub fn selectLine(self: *Self) void {
            self.move(0, false);
            self.move(self.len, true);
        }
        fn word(self: *const Self, left: bool) usize {
            var p = self.cursor;
            if (left) {
                while (p > 0 and self.buf[self.prev(p)] == ' ') p = self.prev(p);
                while (p > 0 and self.buf[self.prev(p)] != ' ') p = self.prev(p);
            } else {
                while (p < self.len and self.buf[p] != ' ') p = self.next(p);
                while (p < self.len and self.buf[p] == ' ') p = self.next(p);
            }
            return p;
        }
        /// The end of the next word, spaces before it skipped (M-d).
        fn wordEnd(self: *const Self) usize {
            var p = self.cursor;
            while (p < self.len and self.buf[p] == ' ') p = self.next(p);
            while (p < self.len and self.buf[p] != ' ') p = self.next(p);
            return p;
        }
        fn erase(self: *Self, lo: usize, hi: usize, save: bool) void {
            if (save and hi > lo) {
                self.kill_len = hi - lo;
                @memcpy(self.kill[0..self.kill_len], self.buf[lo..hi]);
            }
            std.mem.copyForwards(u8, self.buf[lo..], self.buf[hi..self.len]);
            self.len -= hi - lo;
            self.move(lo, false);
            self.first = @min(self.first, self.cursor);
        }
        fn insert(self: *Self, bytes: []const u8) void {
            if (self.len - (self.high() - self.low()) + bytes.len > self.buf.len) return;
            self.erase(self.low(), self.high(), false);
            std.mem.copyBackwards(u8, self.buf[self.cursor + bytes.len .. self.len + bytes.len], self.buf[self.cursor..self.len]);
            @memcpy(self.buf[self.cursor..][0..bytes.len], bytes);
            self.len += bytes.len;
            self.move(self.cursor + bytes.len, false);
        }
        /// Apply one command. Consecutive inserts without a selection group
        /// into one undo step; anything else ends the group.
        pub fn apply(self: *Self, cmd: Command) void {
            switch (cmd) {
                .undo => return self.undo(false),
                .redo => return self.undo(true),
                else => {},
            }
            const before = self.snapshot();
            const was_typing = self.typing;
            const group = cmd == .insert and self.low() == self.high();
            self.typing = false;
            defer self.changed(before, group, was_typing);
            const selected = self.low() != self.high();
            // The arrows on a line that is not all left to right move on
            // screen; word motion goes by the paragraph's direction (in a
            // right-to-left one, the word to the left is the next).
            switch (cmd) {
                .left, .right, .select_left, .select_right, .word_left, .word_right, .select_word_left, .select_word_right => {
                    var cells: [max_cells]textrun.Cell = undefined;
                    if (self.shown(&cells)) |v| switch (cmd) {
                        .left => return self.visualStep(v, .left, false),
                        .right => return self.visualStep(v, .right, false),
                        .select_left => return self.visualStep(v, .left, true),
                        .select_right => return self.visualStep(v, .right, true),
                        .word_left => if (v.rtl) return self.move(self.word(false), false),
                        .word_right => if (v.rtl) return self.move(self.word(true), false),
                        .select_word_left => if (v.rtl) return self.move(self.word(false), true),
                        .select_word_right => if (v.rtl) return self.move(self.word(true), true),
                        else => {},
                    };
                },
                else => {},
            }
            switch (cmd) {
                .insert => |cp| if (insertable(cp)) {
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &b) catch 0;
                    if (n != 0) self.insert(b[0..n]);
                },
                .home => self.move(0, false),
                .end => self.move(self.len, false),
                .left => self.move(if (selected) self.low() else self.prev(self.cursor), false),
                .right => self.move(if (selected) self.high() else self.next(self.cursor), false),
                .word_left => self.move(self.word(true), false),
                .word_right => self.move(self.word(false), false),
                .select_left => self.move(self.prev(self.cursor), true),
                .select_right => self.move(self.next(self.cursor), true),
                .select_home => self.move(0, true),
                .select_end => self.move(self.len, true),
                .select_word_left => self.move(self.word(true), true),
                .select_word_right => self.move(self.word(false), true),
                .select_all => {
                    self.anchor = 0;
                    self.cursor = self.len;
                },
                .backspace => self.erase(if (selected) self.low() else self.prevCodePoint(self.cursor), self.high(), false),
                .delete => self.erase(self.low(), if (selected) self.high() else self.next(self.cursor), false),
                .kill_to_end => self.erase(if (selected) self.low() else self.cursor, if (selected) self.high() else self.len, true),
                .kill_to_start => self.erase(if (selected) self.low() else 0, self.high(), true),
                .kill_word => self.erase(if (selected) self.low() else self.word(true), self.high(), true),
                .kill_word_right => self.erase(self.low(), if (selected) self.high() else self.wordEnd(), true),
                .yank => self.insert(self.kill[0..self.kill_len]),
                .undo, .redo => unreachable,
            }
        }
    };
}
/// A code point a key may type into a field: printable, not a C0 or C1
/// control, not a surrogate.
pub fn insertable(cp: u21) bool {
    if (cp < 32 or cp == 127 or (cp >= 0x80 and cp < 0xa0)) return false;
    if (cp >= 0xd800 and cp <= 0xdfff) return false;
    return cp <= 0x10ffff;
}

fn continuation(ch: u8) bool {
    return ch & 0xc0 == 0x80;
}

test "selection replacement, collapse, UTF-8 deletion and kill/yank" {
    var e: Editor = .{};
    e.seed("héllo world");
    e.apply(.home);
    e.apply(.right);
    e.apply(.select_right);
    e.apply(.{ .insert = 'a' });
    try std.testing.expectEqualStrings("hallo world", e.buf[0..e.len]);
    e.apply(.select_end);
    e.apply(.left);
    try std.testing.expectEqual(@as(usize, 2), e.cursor);
    e.apply(.kill_to_end);
    e.apply(.yank);
    try std.testing.expectEqualStrings("hallo world", e.buf[0..e.len]);
    e.apply(.select_all);
    e.apply(.backspace);
    try std.testing.expectEqual(@as(usize, 0), e.len);
    e.seed("é");
    e.apply(.backspace);
    try std.testing.expectEqual(@as(usize, 0), e.len);
}
test "a double-click selects the run of like characters under it" {
    var e: Editor = .{};
    e.seed("https://en.wikipedia.org");
    e.selectWordAt(12);
    try std.testing.expectEqualStrings("wikipedia", e.buf[e.low()..e.high()]);
    e.selectWordAt(5);
    try std.testing.expectEqualStrings("://", e.buf[e.low()..e.high()]);
    e.selectWordAt(99);
    try std.testing.expectEqualStrings("org", e.buf[e.low()..e.high()]);
    e.selectLine();
    try std.testing.expectEqualStrings("https://en.wikipedia.org", e.buf[e.low()..e.high()]);
    e.apply(.{ .insert = 'x' });
    try std.testing.expectEqualStrings("x", e.buf[0..e.len]);
}
test "full buffer replacement and word selection" {
    var e: EditorOf(64) = .{};
    e.seed(&(@as([64]u8, @splat('x'))));
    e.apply(.{ .insert = 'y' });
    try std.testing.expectEqual(@as(usize, 64), e.len);
    e.apply(.select_all);
    e.apply(.{ .insert = 'z' });
    try std.testing.expectEqualStrings("z", e.buf[0..e.len]);
    e.seed("one two");
    e.apply(.select_word_left);
    e.apply(.delete);
    try std.testing.expectEqualStrings("one ", e.buf[0..e.len]);
}

test "undo groups typing, restores selection, branches redo, and bounds history" {
    var e: Editor = .{};
    e.seed("old");
    e.apply(.select_all);
    e.paste("new\r\nvalue\t世界");
    try std.testing.expectEqualStrings("new value 世界", e.buf[0..e.len]);
    e.undo(false);
    try std.testing.expectEqualStrings("old", e.buf[0..e.len]);
    try std.testing.expectEqual(@as(usize, 0), e.low());
    try std.testing.expectEqual(@as(usize, 3), e.high());
    e.undo(true);
    e.apply(.end);
    e.apply(.{ .insert = 'a' });
    e.apply(.{ .insert = 'b' });
    e.apply(.{ .insert = 'c' });
    e.undo(false);
    try std.testing.expectEqualStrings("new value 世界", e.buf[0..e.len]);
    e.apply(.{ .insert = '!' });
    e.undo(true);
    try std.testing.expectEqualStrings("new value 世界!", e.buf[0..e.len]);
    for (0..80) |_| {
        e.apply(.backspace);
        e.apply(.{ .insert = 'x' });
    }
    try std.testing.expect(e.undo_len <= 32);
}
test "paste refuses malformed data and truncates on UTF-8 boundaries" {
    var e: EditorOf(64) = .{};
    e.seed("seed");
    e.paste(&.{0xff});
    try std.testing.expectEqualStrings("seed", e.buf[0..e.len]);
    e.seed(&(@as([63]u8, @splat('x'))));
    e.paste("é");
    try std.testing.expectEqual(@as(usize, 63), e.len);
    try std.testing.expectEqual(@as(usize, 0), e.undo_len);
    e.apply(.select_all);
    e.paste("é世界");
    e.undo(false);
    try std.testing.expectEqual(@as(usize, 63), e.len);
}

test "a key types a code point: UTF-8 in, controls and surrogates refused" {
    var e: Editor = .{};
    for ([_]u21{ 'n', 0xe9, 0x436, 0x915, 0x1f600 }) |cp| e.apply(.{ .insert = cp });
    try std.testing.expectEqualStrings("n\u{e9}\u{436}\u{915}\u{1f600}", e.buf[0..e.len]);
    for ([_]u21{ 0, 9, 27, 127, 0x85, 0xd800 }) |cp| e.apply(.{ .insert = cp });
    try std.testing.expectEqualStrings("n\u{e9}\u{436}\u{915}\u{1f600}", e.buf[0..e.len]);
    e.undo(false);
    try std.testing.expectEqual(@as(usize, 0), e.len);
}

test "a larger editor keeps the rules; a multi-line one keeps its line breaks" {
    var e: EditorOf(2048) = .{};
    e.seed(&(@as([1000]u8, @splat('q'))));
    try std.testing.expectEqual(@as(usize, 1000), e.len);
    e.apply(.{ .insert = '!' });
    try std.testing.expectEqual(@as(usize, 1001), e.len);
    e.apply(.kill_word);
    try std.testing.expectEqual(@as(usize, 0), e.len);
    e.apply(.yank);
    try std.testing.expectEqual(@as(usize, 1001), e.len);
    e.multiline = true;
    e.apply(.select_all);
    e.paste("one\r\ntwo\tthree");
    try std.testing.expectEqualStrings("one\ntwo three", e.buf[0..e.len]);
    e.paste("\n");
    try std.testing.expectEqualStrings("one\ntwo three\n", e.buf[0..e.len]);
}

test "Alt-D cuts the word after the caret, as the shell's prompt does" {
    var e: Editor = .{};
    e.seed("one two three");
    e.apply(.home);
    e.apply(.word_right);
    e.apply(.kill_word_right);
    try std.testing.expectEqualStrings("one  three", e.buf[0..e.len]);
    e.apply(.yank);
    try std.testing.expectEqualStrings("one two three", e.buf[0..e.len]);
}

/// A face whose clusters are two non-ASCII code points each (as a
/// consonant and its vowel sign are), every code point 10 px.
const PairClusters = struct {
    fn stops(_: *anyopaque, s: []const u8, out: []textrun.Stop) []textrun.Stop {
        var n: usize = 0;
        var at: usize = 0;
        var cps: usize = 0;
        var in_pair = false;
        while (true) {
            if (!in_pair and n < out.len) {
                out[n] = .{ .at = @intCast(at), .x = @floatFromInt(cps * 10) };
                n += 1;
            }
            if (at >= s.len) break;
            const len = std.unicode.utf8ByteSequenceLength(s[at]) catch 1;
            in_pair = !in_pair and s[at] >= 0x80;
            at += len;
            cps += 1;
        }
        return out[0..n];
    }
    var dummy: u8 = 0;
    const clusters: Clusters = .{ .ctx = @ptrCast(&dummy), .stops = stops };
};

test "a caret steps clusters; Backspace takes a code point, Delete a cluster" {
    var e: Editor = .{ .clusters = PairClusters.clusters };
    e.seed("aकिमीb"); // a | कि | मी | b
    e.apply(.home);
    e.apply(.right);
    try std.testing.expectEqual(@as(usize, 1), e.cursor);
    e.apply(.right);
    try std.testing.expectEqual(@as(usize, 7), e.cursor); // over कि whole
    e.apply(.right);
    try std.testing.expectEqual(@as(usize, 13), e.cursor);
    e.apply(.left);
    try std.testing.expectEqual(@as(usize, 7), e.cursor);
    e.apply(.select_right);
    try std.testing.expectEqual(@as(usize, 13), e.high());
    e.apply(.right);
    // Backspace after मी removes the vowel sign alone.
    e.apply(.backspace);
    try std.testing.expectEqualStrings("aकिमb", e.buf[0..e.len]);
    // Delete before कि removes the cluster.
    e.apply(.home);
    e.apply(.right);
    e.apply(.delete);
    try std.testing.expectEqualStrings("aमb", e.buf[0..e.len]);
    // Without clusters, code points as before.
    var p: Editor = .{};
    p.seed("कि");
    p.apply(.left);
    try std.testing.expectEqual(@as(usize, 3), p.cursor);
}

/// A display line for tests: bidi resolved, every code point 10 px.
const TestVisual = struct {
    const bidi = @import("../bidi.zig");
    var dummy: u8 = 0;
    fn stopsOf(_: void, t: []const u8, rtl: bool, buf: []textrun.Stop) []const textrun.Stop {
        var n: usize = 0;
        var at: usize = 0;
        var k: f32 = 0;
        var count: f32 = 0;
        var i: usize = 0;
        while (i < t.len) : (i += std.unicode.utf8ByteSequenceLength(t[i]) catch 1) count += 1;
        while (true) {
            buf[n] = .{ .at = @intCast(at), .x = if (rtl) (count - k) * 10 else k * 10 };
            n += 1;
            if (at >= t.len) break;
            at += std.unicode.utf8ByteSequenceLength(t[at]) catch 1;
            k += 1;
        }
        return buf[0..n];
    }
    fn line(_: *anyopaque, text: []const u8, out: []textrun.Cell) textrun.Visual {
        var mem: [16 << 10]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&mem);
        const a = fba.allocator();
        const levels = a.alloc(bidi.Level, text.len) catch unreachable;
        const para = bidi.resolve(a, text, .auto, levels) catch unreachable;
        const lv = a.alloc(bidi.Level, text.len) catch unreachable;
        const runs = a.alloc(bidi.Run, @max(1, text.len)) catch unreachable;
        const l = para.line(0, text.len, lv, runs);
        var stops: [256]textrun.Stop = undefined;
        return textrun.Visual.build(text, l.runs, para.base & 1 == 1, {}, stopsOf, &stops, out);
    }
    const visuals: Visuals = .{ .ctx = @ptrCast(&dummy), .line = line };
};

test "arrows move on screen across right-to-left text, every edge once" {
    // "abc אבג" reads on screen a b c ␠ ג ב א: seven cells, eight edges.
    var e: Editor = .{ .visual = TestVisual.visuals };
    e.seed("abc אבג");
    var cells: [64]textrun.Cell = undefined;
    const v = TestVisual.line(undefined, e.buf[0..e.len], &cells);
    // From the left edge to the right one, each edge once, x rising by
    // 10 a step.
    e.moveCaret(v.caretAt(0), false);
    var last_x: f32 = -1;
    var steps: usize = 0;
    while (true) : (steps += 1) {
        const x = v.x(.{ .offset = e.cursor, .bias = e.bias });
        try std.testing.expect(x > last_x);
        last_x = x;
        const before = e.cursor;
        const before_bias = e.bias;
        e.apply(.right);
        if (e.cursor == before and e.bias == before_bias) break;
    }
    try std.testing.expectEqual(@as(usize, 7), steps);
    try std.testing.expectEqual(@as(f32, 70), last_x);
    // The rightmost edge is the start of אבג (offset 4).
    try std.testing.expectEqual(@as(usize, 4), e.cursor);
    // Left goes back over the Hebrew letter by letter: after א (6) at 60.
    e.apply(.left);
    try std.testing.expectEqual(@as(usize, 6), e.cursor);
    try std.testing.expectEqual(@as(f32, 60), v.x(.{ .offset = e.cursor, .bias = e.bias }));
    // Shift-Left from the right edge selects א (bytes 4..6): one rectangle.
    e.moveCaret(v.caretAt(7), false);
    e.apply(.select_left);
    var rects: [4][2]f32 = undefined;
    const sel = v.selection(e.low(), e.high(), &rects);
    try std.testing.expectEqual(@as(usize, 1), sel.len);
    try std.testing.expectEqual(@as(f32, 60), sel[0][0]);
    // A selection across the boundary ("c אב", bytes 2..8) is two
    // rectangles: "c " at the left, אב at the right.
    const two = v.selection(2, 8, &rects);
    try std.testing.expectEqual(@as(usize, 2), two.len);
    // Click → caret → click: every edge's x hits back to its caret.
    for (0..v.cells.len + 1) |edge| {
        const c = v.caretAt(edge);
        try std.testing.expectEqual(edge, v.edgeOf(c));
        const h = v.hit(v.edgeX(edge));
        try std.testing.expectEqual(c.offset, h.offset);
    }
    // Backspace keeps the one-code-point rule.
    e.seed("abc אבג");
    e.apply(.backspace);
    try std.testing.expectEqualStrings("abc אב", e.buf[0..e.len]);
    // In a right-to-left line the word to the left is the next one.
    e.seed("אבג דהו");
    e.apply(.home);
    e.apply(.word_left);
    try std.testing.expectEqual(@as(usize, 7), e.cursor);
}
