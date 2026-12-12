//! Diagnostics as an editor keeps them: the problems a check found, each
//! pinned to a line and a byte range on it, kept in fixed storage beside
//! the document and moved by the same change log the syntax colouring
//! follows (`syntax.Synced`), so a mark stays on its line while lines are
//! typed above it, until the next check replaces the lot. Paint only:
//! nothing here reads or changes the text it is about.
const std = @import("std");
const editor = @import("editor.zig");
const mshl = @import("mshl.zig");

pub const Severity = mshl.Severity;

/// As many as a check reports (`mshl.max_problems`).
pub const max_marks = mshl.max_problems;
/// A message is kept to this many bytes (cut on a character's edge).
pub const msg_bytes = 118;

pub const Mark = struct {
    line: usize,
    /// Byte columns on the line; `end` may equal `col` (a problem at the
    /// end of the text) or pass the line's end (the problem runs on to
    /// the lines below): a reader clamps.
    col: usize,
    end: usize,
    severity: Severity,
    msg_len: u8 = 0,
    msg: [msg_bytes]u8 = undefined,

    pub fn text(m: *const Mark) []const u8 {
        return m.msg[0..m.msg_len];
    }

    pub fn before(m: *const Mark, line: usize, col: usize) bool {
        return m.line < line or (m.line == line and m.col < col);
    }
};

/// Turns byte offsets of a text into lines and columns the way the
/// editor's buffer splits it (LF, CRLF and a lone CR each end a line).
/// Offsets are asked for in increasing order (a check reports them so);
/// one asked for out of order starts the walk again.
pub const Locator = struct {
    text: []const u8,
    at: usize = 0,
    line: usize = 0,
    line_start: usize = 0,

    pub fn pos(l: *Locator, offset: usize) struct { line: usize, col: usize } {
        const off = @min(offset, l.text.len);
        if (off < l.at) l.* = .{ .text = l.text };
        while (l.at < off) : (l.at += 1) {
            const c = l.text[l.at];
            const breaks = c == '\n' or (c == '\r' and !(l.at + 1 < l.text.len and l.text[l.at + 1] == '\n'));
            if (breaks) {
                l.line += 1;
                l.line_start = l.at + 1;
            }
        }
        return .{ .line = l.line, .col = off - l.line_start };
    }
};

pub const Marks = struct {
    items: [max_marks]Mark = undefined,
    count: usize = 0,

    pub fn clear(self: *Marks) void {
        self.count = 0;
    }

    pub fn slice(self: *const Marks) []const Mark {
        return self.items[0..self.count];
    }

    /// Add a problem found at bytes `start..end` of the text `loc` reads.
    /// False when the marks are full.
    pub fn add(self: *Marks, loc: *Locator, start: usize, end: usize, severity: Severity, msg: []const u8) bool {
        if (self.count == self.items.len) return false;
        const a = loc.pos(start);
        var past = loc.*;
        const b = past.pos(@max(start, end));
        var m: Mark = .{ .line = a.line, .col = a.col, .end = if (b.line == a.line) b.col else std.math.maxInt(usize), .severity = severity };
        var n = @min(msg.len, msg_bytes);
        while (n < msg.len and n > 0 and msg[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(m.msg[0..n], msg[0..n]);
        m.msg_len = @intCast(n);
        self.items[self.count] = m;
        self.count += 1;
        return true;
    }

    /// Follow one sync of the buffer's change log: a load throws the
    /// marks away; each splice moves the marks below it by the lines it
    /// added or took, and a mark on a line the splice replaced stays on
    /// the last line that is left of it.
    pub fn follow(self: *Marks, synced: anytype) void {
        if (synced.reset) return self.clear();
        for (synced.changes) |c| self.apply(c);
    }

    pub fn apply(self: *Marks, c: editor.Change) void {
        for (self.items[0..self.count]) |*m| {
            if (m.line >= c.line + c.old_count) {
                m.line = m.line + c.new_count - c.old_count;
            } else if (m.line >= c.line and m.line >= c.line + c.new_count) {
                m.line = c.line + c.new_count -| 1;
            }
        }
    }

    /// The mark on `line` to speak of first: an error before a warning,
    /// then the leftmost.
    pub fn onLine(self: *const Marks, line: usize) ?*const Mark {
        var best: ?*const Mark = null;
        for (self.items[0..self.count]) |*m| {
            if (m.line != line) continue;
            if (best) |b| {
                const better = (m.severity == .err and b.severity != .err) or (m.severity == b.severity and m.col < b.col);
                if (!better) continue;
            }
            best = m;
        }
        return best;
    }

    /// The next mark after (`forward`) or before the place `line:col`,
    /// going round the document's end; its index into `slice()`.
    pub fn step(self: *const Marks, line: usize, col: usize, forward: bool) ?usize {
        if (self.count == 0) return null;
        var pick: ?usize = null;
        var wrap: usize = 0;
        for (self.items[0..self.count], 0..) |*m, i| {
            const w = &self.items[wrap];
            if (forward) {
                if (m.before(w.line, w.col)) wrap = i; // the first in the document
                if (!m.before(line, col + 1)) {
                    if (pick == null or m.before(self.items[pick.?].line, self.items[pick.?].col)) pick = i;
                }
            } else {
                if (w.before(m.line, m.col)) wrap = i; // the last in the document
                if (m.before(line, col)) {
                    if (pick == null or self.items[pick.?].before(m.line, m.col)) pick = i;
                }
            }
        }
        return pick orelse wrap;
    }

    /// The marks in document order (a check reports them so; a mark moved
    /// onto the line of another may break it, which `step` does not mind).
    pub fn ordinal(self: *const Marks, index: usize) usize {
        var n: usize = 1;
        const m = &self.items[index];
        for (self.items[0..self.count], 0..) |*o, i| {
            if (i != index and (o.before(m.line, m.col) or (o.line == m.line and o.col == m.col and i < index))) n += 1;
        }
        return n;
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;
const syntax = @import("syntax.zig");

test "offsets become the buffer's lines and columns, whatever ends a line" {
    const text = "ab\r\ncd\ref\ngh";
    var loc: Locator = .{ .text = text };
    try testing.expectEqual(@as(usize, 0), loc.pos(1).line);
    const c = loc.pos(5); // 'd'
    try testing.expectEqual(@as(usize, 1), c.line);
    try testing.expectEqual(@as(usize, 1), c.col);
    const f = loc.pos(8); // 'f', after a lone CR
    try testing.expectEqual(@as(usize, 2), f.line);
    try testing.expectEqual(@as(usize, 1), f.col);
    const end = loc.pos(text.len);
    try testing.expectEqual(@as(usize, 3), end.line);
    try testing.expectEqual(@as(usize, 2), end.col);
    // Asked out of order, it walks again from the top.
    try testing.expectEqual(@as(usize, 0), loc.pos(0).line);
}

test "marks: messages are cut on a character, a span past its line runs to the end" {
    var marks: Marks = .{};
    var loc: Locator = .{ .text = "one\ntwo" };
    const long = "é" ** 80;
    try testing.expect(marks.add(&loc, 1, 6, .err, long));
    const m = marks.slice()[0];
    try testing.expectEqual(@as(usize, 0), m.line);
    try testing.expectEqual(@as(usize, 1), m.col);
    try testing.expectEqual(std.math.maxInt(usize), m.end);
    try testing.expect(std.unicode.utf8ValidateSlice(m.text()));
    try testing.expect(m.text().len <= msg_bytes);
    for (1..max_marks) |_| try testing.expect(marks.add(&loc, 5, 5, .warn, "x"));
    try testing.expect(!marks.add(&loc, 5, 5, .warn, "full"));
}

test "marks follow edits until the next check: lines typed above, a line taken, a load" {
    var e = try editor.Editor.init(testing.allocator);
    defer e.deinit();
    var lines: syntax.Lines = .{};
    const text = "let a = $b*2\necho ok\nlet c = $d*3\necho end";
    try e.load(text);
    _ = lines.sync(&e.buffer, .msh);
    // Two problems, two marks, from the checker's own answer.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var marks: Marks = .{};
    var loc: Locator = .{ .text = text };
    for (try mshl.check(arena.allocator(), text)) |p| try testing.expect(marks.add(&loc, p.start, p.end, p.severity, p.msg));
    try testing.expectEqual(@as(usize, 2), marks.count);
    try testing.expectEqual(@as(usize, 0), marks.slice()[0].line);
    try testing.expectEqual(@as(usize, 10), marks.slice()[0].col);
    try testing.expectEqual(@as(usize, 2), marks.slice()[1].line);
    // Two lines typed between them push the second down and leave the
    // first. (A mark on a line that a splice replaced stays on the
    // splice's first line: the log does not say where in it the text
    // went, and the next check, a pause later, says.)
    e.setCursor(.{ .line = 1, .col = 7 }, false);
    try e.insert("\n# x\n# y");
    marks.follow(lines.sync(&e.buffer, .msh));
    try testing.expectEqual(@as(usize, 0), marks.slice()[0].line);
    try testing.expectEqual(@as(usize, 4), marks.slice()[1].line);
    // Typing on a marked line leaves its mark there.
    e.setCursor(.{ .line = 4, .col = 0 }, false);
    try e.typed("z");
    marks.follow(lines.sync(&e.buffer, .msh));
    try testing.expectEqual(@as(usize, 4), marks.slice()[1].line);
    // Taking the line between them pulls the second up one.
    e.setCursor(.{ .line = 3, .col = 0 }, false);
    try e.deleteLines();
    marks.follow(lines.sync(&e.buffer, .msh));
    try testing.expectEqual(@as(usize, 0), marks.slice()[0].line);
    try testing.expectEqual(@as(usize, 3), marks.slice()[1].line);
    // Taking a marked line leaves its mark on what took its place.
    e.setCursor(.{ .line = 3, .col = 0 }, false);
    try e.deleteLines();
    marks.follow(lines.sync(&e.buffer, .msh));
    try testing.expect(marks.slice()[1].line < e.buffer.lineCount());
    // Undo brings the line and the mark back down with it.
    _ = try e.undo();
    marks.follow(lines.sync(&e.buffer, .msh));
    try testing.expectEqual(@as(usize, 3), marks.slice()[1].line);
    // A load is a new text: the marks go.
    try e.load("echo fresh");
    marks.follow(lines.sync(&e.buffer, .msh));
    try testing.expectEqual(@as(usize, 0), marks.count);
}

test "marks: next and previous go round, the line's first is the error" {
    var marks: Marks = .{};
    var loc: Locator = .{ .text = "a\nbbbb\nc\nd" };
    _ = marks.add(&loc, 2, 3, .warn, "w");
    _ = marks.add(&loc, 4, 5, .err, "e");
    _ = marks.add(&loc, 9, 10, .err, "last");
    try testing.expectEqualStrings("e", marks.onLine(1).?.text());
    try testing.expect(marks.onLine(0) == null);
    try testing.expectEqual(@as(?usize, 0), marks.step(0, 0, true));
    try testing.expectEqual(@as(?usize, 1), marks.step(1, 0, true));
    try testing.expectEqual(@as(?usize, 2), marks.step(1, 2, true));
    try testing.expectEqual(@as(?usize, 0), marks.step(3, 0, true)); // round to the first
    try testing.expectEqual(@as(?usize, 2), marks.step(0, 0, false)); // round to the last
    try testing.expectEqual(@as(?usize, 1), marks.step(3, 0, false));
    try testing.expectEqual(@as(usize, 3), marks.ordinal(2));
    try testing.expectEqual(@as(usize, 1), marks.ordinal(0));
}
