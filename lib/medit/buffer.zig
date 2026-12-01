//! Adapted from medit; see README.md for provenance and Moss changes.
//!
//! Line storage with a terminator per line. A line never contains its
//! terminator; LF, CRLF and a bare CR each end one, and each line
//! remembers which, so a file that mixes them is written back byte for
//! byte. Edits are line splices whose cost is the lines they touch, not
//! the document. Undo is not here: `../editor.zig` records the splices.
const std = @import("std");
const uwidth = @import("uwidth.zig");

pub const Pos = struct {
    line: usize,
    /// Byte offset within the line.
    col: usize,

    pub fn eql(a: Pos, b: Pos) bool {
        return a.line == b.line and a.col == b.col;
    }

    pub fn lessThan(a: Pos, b: Pos) bool {
        if (a.line != b.line) return a.line < b.line;
        return a.col < b.col;
    }
};

pub const Range = struct {
    start: Pos,
    end: Pos,

    pub fn normalized(r: Range) Range {
        if (r.end.lessThan(r.start)) return .{ .start = r.end, .end = r.start };
        return r;
    }

    pub fn isEmpty(r: Range) bool {
        return r.start.eql(r.end);
    }
};

const Line = std.ArrayList(u8);

/// How a line ends on disk.
pub const Eol = enum(u8) {
    /// Only the last line: the file does not end with a terminator.
    none,
    lf,
    crlf,
    cr,

    pub fn bytes(e: Eol) []const u8 {
        return switch (e) {
            .none => "",
            .lf => "\n",
            .crlf => "\r\n",
            .cr => "\r",
        };
    }
};

pub fn hasBreak(text: []const u8) bool {
    return std.mem.indexOfAny(u8, text, "\r\n") != null;
}

/// Splits text into lines the way `Buffer.loadBytes` does: LF, CRLF and
/// a bare CR each end a line. Like `std.mem.split`, text ending in a
/// terminator yields a final empty segment.
pub const LineSplitter = struct {
    text: []const u8,
    pos: ?usize = 0,
    /// Terminator of the segment `next` just returned.
    eol: Eol = .none,
    /// Next LF at or after `pos`, found once and reused: in a file of
    /// bare CRs, looking for it afresh per line would rescan the rest of
    /// the file every time.
    lf: ?usize = null,
    lf_exhausted: bool = false,

    pub fn next(self: *LineSplitter) ?[]const u8 {
        const start = self.pos orelse return null;
        if (!self.lf_exhausted and (self.lf == null or self.lf.? < start)) {
            self.lf = std.mem.indexOfScalarPos(u8, self.text, start, '\n');
            self.lf_exhausted = self.lf == null;
        }
        const limit = if (self.lf_exhausted) self.text.len else self.lf.?;
        if (std.mem.indexOfScalarPos(u8, self.text[0..limit], start, '\r')) |cr| {
            const crlf = cr + 1 < self.text.len and self.text[cr + 1] == '\n';
            self.eol = if (crlf) .crlf else .cr;
            self.pos = cr + self.eol.bytes().len;
            return self.text[start..cr];
        }
        if (!self.lf_exhausted) {
            self.eol = .lf;
            self.pos = limit + 1;
            return self.text[start..limit];
        }
        self.eol = .none;
        self.pos = null;
        return self.text[start..];
    }
};

/// One edit, as a line splice: `old_count` lines starting at `line`
/// were replaced by `new_count` lines. (A single-line edit is 1 → 1.)
pub const Change = struct {
    line: usize,
    old_count: usize,
    new_count: usize,

    /// Folds `next` (which happened after `acc`) into one splice with the
    /// same net effect: the lines of the text before `acc` that it
    /// replaces, and how many lines stand there once both have applied.
    pub fn merge(acc: ?Change, next: Change) Change {
        const a = acc orelse return next;
        const start = @min(a.line, next.line);
        const end = @max(a.line + a.new_count, next.line + next.old_count);
        return .{
            .line = start,
            .old_count = a.old_count + (end - start) - a.new_count,
            .new_count = (end - start) - next.old_count + next.new_count,
        };
    }
};

pub const Buffer = struct {
    gpa: std.mem.Allocator,
    lines: std.ArrayList(Line),
    /// Terminator of each line, parallel to `lines`. Every line but the
    /// last has one; the last has `.none` when the file doesn't end with
    /// a terminator.
    eols: std.ArrayList(Eol),
    /// Terminator given to a new line break where the line being split
    /// has none of its own: the file's most common style.
    default_eol: Eol = .lf,
    /// The document's size as written to disk, kept current by every
    /// splice so a size limit is one comparison.
    disk_bytes: usize = 0,
    /// Line splices since the log was last taken, in order. Lets per-line
    /// caches update only what an edit touched. Single consumer: whoever
    /// calls `takeChanges`.
    changes: std.ArrayList(Change) = .empty,
    /// The log `takeChanges` last handed out.
    taken: std.ArrayList(Change) = .empty,
    /// Bumped whenever the log can't describe what happened (reload, log
    /// overflow, allocation failure): caches keyed on it rebuild fully.
    changes_epoch: u64 = 0,

    /// One empty line with no terminator: what is saved is what was typed.
    pub fn init(gpa: std.mem.Allocator) !Buffer {
        var lines: std.ArrayList(Line) = .empty;
        errdefer lines.deinit(gpa);
        try lines.append(gpa, .empty);
        var eols: std.ArrayList(Eol) = .empty;
        try eols.append(gpa, .none);
        return .{ .gpa = gpa, .lines = lines, .eols = eols };
    }

    pub fn deinit(self: *Buffer) void {
        for (self.lines.items) |*l| l.deinit(self.gpa);
        self.lines.deinit(self.gpa);
        self.eols.deinit(self.gpa);
        self.changes.deinit(self.gpa);
        self.taken.deinit(self.gpa);
    }

    /// An unread log is capped so a buffer nobody is drawing can't grow it
    /// without bound.
    const max_changes = 4096;

    fn noteChange(self: *Buffer, line: usize, old_count: usize, new_count: usize) void {
        if (self.changes.items.len >= max_changes) return self.resetChanges();
        self.changes.append(self.gpa, .{ .line = line, .old_count = old_count, .new_count = new_count }) catch
            self.resetChanges();
    }

    fn resetChanges(self: *Buffer) void {
        self.changes.clearRetainingCapacity();
        self.changes_epoch += 1;
    }

    /// The splices recorded since the last call; the log is emptied. The
    /// slice is valid until the next call (or a reload). Check
    /// `changes_epoch` first: if it moved, the log is not a complete
    /// history.
    pub fn takeChanges(self: *Buffer) []const Change {
        std.mem.swap(std.ArrayList(Change), &self.changes, &self.taken);
        self.changes.clearRetainingCapacity();
        return self.taken.items;
    }

    /// Copies `bytes` into lines, byte-exact: nothing is normalized and no
    /// terminator is synthesized. Allocation failure leaves the original
    /// buffer intact.
    pub fn loadBytes(self: *Buffer, bytes: []const u8) !void {
        var fresh: Buffer = .{ .gpa = self.gpa, .lines = .empty, .eols = .empty, .disk_bytes = bytes.len, .changes_epoch = self.changes_epoch + 1 };
        errdefer fresh.deinit();
        var counts = [_]usize{0} ** 4;
        var it: LineSplitter = .{ .text = bytes };
        while (it.next()) |seg| {
            // The segment after the final terminator is not a line: "a\n"
            // is one line that ends with a newline, not two lines.
            if (it.pos == null and seg.len == 0 and fresh.lines.items.len > 0) break;
            var line: Line = .empty;
            errdefer line.deinit(self.gpa);
            // Exact size: growth slack is pure waste across untouched lines.
            try line.ensureTotalCapacityPrecise(self.gpa, seg.len);
            line.appendSliceAssumeCapacity(seg);
            try fresh.eols.ensureUnusedCapacity(self.gpa, 1);
            try fresh.lines.append(self.gpa, line);
            fresh.eols.appendAssumeCapacity(it.eol);
            counts[@intFromEnum(it.eol)] += 1;
        }
        var best: usize = counts[@intFromEnum(Eol.lf)];
        for ([_]Eol{ .crlf, .cr }) |e| {
            if (counts[@intFromEnum(e)] > best) {
                best = counts[@intFromEnum(e)];
                fresh.default_eol = e;
            }
        }
        self.deinit();
        self.* = fresh;
    }

    /// Full content with every line break as '\n': the form searched and
    /// handed to anything that reads text. Caller owns the result.
    pub fn contentAlloc(self: *const Buffer, gpa: std.mem.Allocator) ![]u8 {
        return self.joinAlloc(gpa, false);
    }

    /// Content as it belongs on disk: each line followed by its own
    /// terminator. Use this for anything written to a file.
    pub fn diskContentAlloc(self: *const Buffer, gpa: std.mem.Allocator) ![]u8 {
        return self.joinAlloc(gpa, true);
    }

    fn joinAlloc(self: *const Buffer, gpa: std.mem.Allocator, disk: bool) ![]u8 {
        var total: usize = 0;
        for (self.lines.items, self.eols.items) |l, e| {
            total += l.items.len + if (disk) e.bytes().len else @intFromBool(e != .none);
        }
        const out = try gpa.alloc(u8, total);
        var w: usize = 0;
        for (self.lines.items, self.eols.items) |l, e| {
            @memcpy(out[w..][0..l.items.len], l.items);
            w += l.items.len;
            const term: []const u8 = if (disk) e.bytes() else if (e != .none) "\n" else "";
            @memcpy(out[w..][0..term.len], term);
            w += term.len;
        }
        return out;
    }

    pub fn eolAt(self: *const Buffer, line: usize) Eol {
        return self.eols.items[line];
    }

    /// The terminator a line break typed or pasted on `line` gets: the
    /// line's own, so new lines match their surroundings.
    pub fn localEol(self: *const Buffer, line: usize) Eol {
        const e = self.eols.items[line];
        return if (e == .none) self.default_eol else e;
    }

    /// `text` with every line break, however written, as the terminator in
    /// use on `line`; null when it has no break and can be used as it is.
    pub fn localizedAlloc(self: *const Buffer, gpa: std.mem.Allocator, line: usize, text: []const u8) !?[]u8 {
        if (!hasBreak(text)) return null;
        const eol = self.localEol(line).bytes();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, text.len);
        var it: LineSplitter = .{ .text = text };
        while (it.next()) |seg| {
            try out.appendSlice(gpa, seg);
            if (it.eol != .none) try out.appendSlice(gpa, eol);
        }
        return try out.toOwnedSlice(gpa);
    }

    pub fn lineCount(self: *const Buffer) usize {
        return self.lines.items.len;
    }

    pub fn lineSlice(self: *const Buffer, i: usize) []const u8 {
        return self.lines.items[i].items;
    }

    pub fn endPos(self: *const Buffer) Pos {
        const last = self.lines.items.len - 1;
        return .{ .line = last, .col = self.lines.items[last].items.len };
    }

    pub fn clampPos(self: *const Buffer, p: Pos) Pos {
        var out = p;
        if (out.line >= self.lines.items.len) return self.endPos();
        const l = self.lines.items[out.line].items;
        if (out.col > l.len) out.col = l.len;
        // Snap into a codepoint boundary.
        while (out.col > 0 and out.col < l.len and (l[out.col] & 0xC0) == 0x80) out.col -= 1;
        return out;
    }

    // --- splices ---
    //
    // Both are all-or-nothing: every allocation happens before the first
    // byte moves, so a refused one leaves the document as it was.

    /// Inserts `text` exactly: each line break in it keeps the terminator
    /// it is written with. Returns the position after it.
    pub fn insertRaw(self: *Buffer, at: Pos, text: []const u8) !Pos {
        if (!hasBreak(text)) {
            try self.lines.items[at.line].insertSlice(self.gpa, at.col, text);
            self.disk_bytes += text.len;
            self.noteChange(at.line, 1, 1);
            return .{ .line = at.line, .col = at.col + text.len };
        }
        // The split line keeps its head plus the first segment, every
        // later segment becomes a new line, and the old tail lands on the
        // last one. The new lines are built first and spliced in with one
        // shift of the line array.
        var n_new: usize = 0;
        {
            var count: LineSplitter = .{ .text = text };
            while (count.next()) |_| {
                if (count.eol != .none) n_new += 1;
            }
        }
        var it: LineSplitter = .{ .text = text };
        const first_seg = it.next().?;
        const first_eol = it.eol;
        const tail = self.lines.items[at.line].items[at.col..];
        const tail_eol = self.eols.items[at.line];
        const fresh = try self.gpa.alloc(Line, n_new);
        defer self.gpa.free(fresh);
        const fresh_eols = try self.gpa.alloc(Eol, n_new);
        defer self.gpa.free(fresh_eols);
        var built: usize = 0;
        errdefer for (fresh[0..built]) |*l| l.deinit(self.gpa);
        var last_len: usize = 0;
        while (it.next()) |seg| {
            const is_last = it.eol == .none;
            const extra = if (is_last) tail else "";
            var nl: Line = .empty;
            errdefer nl.deinit(self.gpa);
            try nl.ensureTotalCapacityPrecise(self.gpa, seg.len + extra.len);
            nl.appendSliceAssumeCapacity(seg);
            nl.appendSliceAssumeCapacity(extra);
            fresh[built] = nl;
            // The last new line inherits the split line's terminator.
            fresh_eols[built] = if (is_last) tail_eol else it.eol;
            built += 1;
            last_len = seg.len;
        }
        std.debug.assert(built == n_new);
        try self.lines.items[at.line].ensureTotalCapacity(self.gpa, at.col + first_seg.len);
        try self.eols.ensureUnusedCapacity(self.gpa, n_new);
        try self.lines.insertSlice(self.gpa, at.line + 1, fresh);
        // Nothing below can fail: the line array owns the new lines now.
        self.eols.insertSlice(self.gpa, at.line + 1, fresh_eols) catch unreachable;
        self.eols.items[at.line] = first_eol;
        const head = &self.lines.items[at.line];
        head.shrinkRetainingCapacity(at.col);
        head.appendSliceAssumeCapacity(first_seg);
        self.disk_bytes += text.len;
        self.noteChange(at.line, 1, n_new + 1);
        return .{ .line = at.line + n_new, .col = last_len };
    }

    /// Removes the range and returns the removed text (caller owns), with
    /// each removed line break written as its real terminator.
    pub fn deleteRaw(self: *Buffer, range: Range) ![]u8 {
        const r = range.normalized();
        const removed = try self.rangeDiskAlloc(self.gpa, r);
        errdefer self.gpa.free(removed);
        try self.deleteDiscard(r);
        return removed;
    }

    /// Removes the range without keeping its text. Allocates only when the
    /// first line must grow to take the last line's tail.
    pub fn deleteDiscard(self: *Buffer, range: Range) !void {
        const r = range.normalized();
        if (r.start.line == r.end.line) {
            const l = &self.lines.items[r.start.line];
            l.replaceRangeAssumeCapacity(r.start.col, r.end.col - r.start.col, &.{});
            self.disk_bytes -= r.end.col - r.start.col;
        } else {
            const start_line = &self.lines.items[r.start.line];
            const end_tail = self.lines.items[r.end.line].items[r.end.col..];
            try start_line.ensureTotalCapacity(self.gpa, r.start.col + end_tail.len);
            var gone: usize = start_line.items.len - r.start.col + r.end.col;
            for (r.start.line..r.end.line) |i| gone += self.eols.items[i].bytes().len;
            for (r.start.line + 1..r.end.line) |i| gone += self.lines.items[i].items.len;
            start_line.shrinkRetainingCapacity(r.start.col);
            start_line.appendSliceAssumeCapacity(end_tail);
            for (self.lines.items[r.start.line + 1 .. r.end.line + 1]) |*dead| dead.deinit(self.gpa);
            self.lines.replaceRangeAssumeCapacity(r.start.line + 1, r.end.line - r.start.line, &.{});
            // The merged line ends the way the last removed line did.
            self.eols.items[r.start.line] = self.eols.items[r.end.line];
            self.eols.replaceRangeAssumeCapacity(r.start.line + 1, r.end.line - r.start.line, &.{});
            self.disk_bytes -= gone;
        }
        self.noteChange(r.start.line, r.end.line - r.start.line + 1, 1);
    }

    /// Position after inserting `text` at `at`.
    pub fn advance(at: Pos, text: []const u8) Pos {
        var line = at.line;
        var last_len: usize = 0;
        var it: LineSplitter = .{ .text = text };
        while (it.next()) |seg| {
            last_len = seg.len;
            if (it.eol != .none) line += 1;
        }
        return .{ .line = line, .col = if (line == at.line) at.col + last_len else last_len };
    }

    /// Text of a range with every line break as '\n'. Caller owns.
    pub fn rangeTextAlloc(self: *const Buffer, gpa: std.mem.Allocator, range: Range) ![]u8 {
        return self.rangeAlloc(gpa, range, false);
    }

    /// Text of a range with each line break as its real terminator.
    pub fn rangeDiskAlloc(self: *const Buffer, gpa: std.mem.Allocator, range: Range) ![]u8 {
        return self.rangeAlloc(gpa, range, true);
    }

    fn rangeAlloc(self: *const Buffer, gpa: std.mem.Allocator, range: Range, disk: bool) ![]u8 {
        const r = range.normalized();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        if (r.start.line == r.end.line) {
            try out.appendSlice(gpa, self.lineSlice(r.start.line)[r.start.col..r.end.col]);
        } else {
            try out.appendSlice(gpa, self.lineSlice(r.start.line)[r.start.col..]);
            for (r.start.line..r.end.line) |i| {
                if (i != r.start.line) try out.appendSlice(gpa, self.lineSlice(i));
                try out.appendSlice(gpa, if (disk) self.eols.items[i].bytes() else "\n");
            }
            try out.appendSlice(gpa, self.lineSlice(r.end.line)[0..r.end.col]);
        }
        return out.toOwnedSlice(gpa);
    }

    // --- codepoint / word navigation ---

    /// Codepoint starting at byte `col` of `l` (replacement char on error).
    fn cpAt(l: []const u8, col: usize) u21 {
        const len = std.unicode.utf8ByteSequenceLength(l[col]) catch return 0xFFFD;
        const end = @min(col + len, l.len);
        return std.unicode.utf8Decode(l[col..end]) catch 0xFFFD;
    }

    pub fn prevPos(self: *const Buffer, p: Pos) Pos {
        if (p.col == 0) {
            if (p.line == 0) return p;
            return .{ .line = p.line - 1, .col = self.lineSlice(p.line - 1).len };
        }
        const l = self.lineSlice(p.line);
        var col = p.col - 1;
        while (col > 0 and (l[col] & 0xC0) == 0x80) col -= 1;
        // Keep stepping over zero-width marks so the cursor moves by
        // grapheme-ish clusters (base char + combining marks / VS / ZWJ).
        while (col > 0 and uwidth.isZeroWidth(cpAt(l, col))) {
            col -= 1;
            while (col > 0 and (l[col] & 0xC0) == 0x80) col -= 1;
        }
        return .{ .line = p.line, .col = col };
    }

    pub fn nextPos(self: *const Buffer, p: Pos) Pos {
        const l = self.lineSlice(p.line);
        if (p.col >= l.len) {
            if (p.line + 1 >= self.lineCount()) return p;
            return .{ .line = p.line + 1, .col = 0 };
        }
        var col = p.col;
        const len = std.unicode.utf8ByteSequenceLength(l[col]) catch 1;
        col = @min(col + len, l.len);
        // Absorb trailing zero-width marks into this step.
        while (col < l.len and uwidth.isZeroWidth(cpAt(l, col))) {
            const n = std.unicode.utf8ByteSequenceLength(l[col]) catch 1;
            col = @min(col + n, l.len);
        }
        return .{ .line = p.line, .col = col };
    }

    pub const CharClass = enum { space, word, symbol };

    pub fn classOf(b: u8) CharClass {
        if (b == ' ' or b == '\t') return .space;
        if (b == '_' or std.ascii.isAlphanumeric(b) or b >= 0x80) return .word;
        return .symbol;
    }

    pub fn wordLeft(self: *const Buffer, p: Pos) Pos {
        var cur = self.prevPos(p);
        if (cur.eql(p)) return p;
        // Classify the character under the cursor after stepping left, not
        // the preceding byte (which incorrectly skipped the current word).
        while (cur.col < self.lineSlice(cur.line).len and classOf(self.lineSlice(cur.line)[cur.col]) == .space) {
            const prev = self.prevPos(cur);
            if (prev.eql(cur)) return cur;
            cur = prev;
        }
        const l = self.lineSlice(cur.line);
        if (cur.col >= l.len) return cur;
        const cls = classOf(l[cur.col]);
        while (cur.col > 0) {
            const prev = self.prevPos(cur);
            if (classOf(l[prev.col]) != cls) break;
            cur = prev;
        }
        return cur;
    }

    pub fn wordRight(self: *const Buffer, p: Pos) Pos {
        var cur = p;
        const l = self.lineSlice(p.line);
        if (cur.col >= l.len) return self.nextPos(cur);
        const cls = classOf(l[cur.col]);
        while (cur.col < l.len and classOf(l[cur.col]) == cls) cur = self.nextPos(cur);
        while (cur.col < l.len and classOf(l[cur.col]) == .space) cur = self.nextPos(cur);
        return cur;
    }
};

fn expectDisk(b: *const Buffer, want: []const u8) !void {
    const got = try b.diskContentAlloc(std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(want.len, b.disk_bytes);
}

test "every terminator style loads as a line break and saves back byte for byte" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();
    for ([_][]const u8{ "", "a", "a\n", "a\n\n", "a\r\nb", "MSH|1\rPID|2\rOBX|3\r\nMSH|4\rEVN|5\n", "\r", "\n\r\n\r" }) |text| {
        try b.loadBytes(text);
        try expectDisk(&b, text);
    }
    try b.loadBytes("MSH|1\rPID|2\r\nEVN|3\nend");
    try std.testing.expectEqual(@as(usize, 4), b.lineCount());
    try std.testing.expectEqualStrings("PID|2", b.lineSlice(1));
    try std.testing.expectEqual(Eol.cr, b.eolAt(0));
    try std.testing.expectEqual(Eol.crlf, b.eolAt(1));
    try std.testing.expectEqual(Eol.lf, b.eolAt(2));
    try std.testing.expectEqual(Eol.none, b.eolAt(3));
    // "a\n" is one line that ends with a newline, not two.
    try b.loadBytes("a\n");
    try std.testing.expectEqual(@as(usize, 1), b.lineCount());
    try std.testing.expectEqual(Eol.lf, b.eolAt(0));
    const text = try b.contentAlloc(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("a\n", text);
}

test "splices keep terminators exact in both directions" {
    const a = std.testing.allocator;
    var b = try Buffer.init(a);
    defer b.deinit();
    try b.loadBytes("one\r\ntwo\rthree\n");
    const end = try b.insertRaw(.{ .line = 0, .col = 1 }, "X\nY\rZ");
    try std.testing.expectEqual(Pos{ .line = 2, .col = 1 }, end);
    try expectDisk(&b, "oX\nY\rZne\r\ntwo\rthree\n");
    const removed = try b.deleteRaw(.{ .start = .{ .line = 0, .col = 1 }, .end = end });
    defer a.free(removed);
    try std.testing.expectEqualStrings("X\nY\rZ", removed);
    try expectDisk(&b, "one\r\ntwo\rthree\n");
    // Joining lines takes the later line's terminator; the removed text
    // names the one that went.
    const joined = try b.deleteRaw(.{ .start = .{ .line = 0, .col = 3 }, .end = .{ .line = 2, .col = 2 } });
    defer a.free(joined);
    try std.testing.expectEqualStrings("\r\ntwo\rth", joined);
    try expectDisk(&b, "oneree\n");
    try b.deleteDiscard(.{ .start = .{ .line = 0, .col = 0 }, .end = .{ .line = 0, .col = 3 } });
    try expectDisk(&b, "ree\n");
    try std.testing.expectEqual(Pos{ .line = 2, .col = 1 }, Buffer.advance(.{ .line = 0, .col = 1 }, "X\nY\rZ"));
}

test "a break typed on a line takes that line's terminator" {
    const a = std.testing.allocator;
    var b = try Buffer.init(a);
    defer b.deinit();
    try b.loadBytes("one\r\ntwo\r\nlast");
    const crlf = (try b.localizedAlloc(a, 0, "x\ny\rz")).?;
    defer a.free(crlf);
    try std.testing.expectEqualStrings("x\r\ny\r\nz", crlf);
    // The last line has no terminator of its own: the file's commonest.
    const last = (try b.localizedAlloc(a, 2, "\n")).?;
    defer a.free(last);
    try std.testing.expectEqualStrings("\r\n", last);
    try std.testing.expect(try b.localizedAlloc(a, 0, "plain") == null);
}

test "the change log folds splices and gives up by moving its epoch" {
    var b = try Buffer.init(std.testing.allocator);
    defer b.deinit();
    try b.loadBytes("a\nb\nc\n");
    const epoch = b.changes_epoch;
    _ = try b.insertRaw(.{ .line = 1, .col = 0 }, "x\ny\n");
    try b.deleteDiscard(.{ .start = .{ .line = 0, .col = 1 }, .end = .{ .line = 1, .col = 0 } });
    var acc: ?Change = null;
    for (b.takeChanges()) |c| acc = Change.merge(acc, c);
    try std.testing.expectEqual(Change{ .line = 0, .old_count = 2, .new_count = 3 }, acc.?);
    try std.testing.expectEqual(epoch, b.changes_epoch);
    try std.testing.expectEqual(@as(usize, 0), b.takeChanges().len);
    try b.loadBytes("fresh");
    try std.testing.expect(b.changes_epoch != epoch);
}

fn spliceSequence(gpa: std.mem.Allocator) !void {
    var b = try Buffer.init(gpa);
    defer b.deinit();
    try b.loadBytes("one\ntwo\nthree");
    const before = try b.diskContentAlloc(std.testing.allocator);
    defer std.testing.allocator.free(before);
    errdefer expectDisk(&b, before) catch @panic("a refused splice changed the document");
    const end = try b.insertRaw(.{ .line = 1, .col = 1 }, "a long enough run to grow the line\nand another\n");
    const removed = b.deleteRaw(.{ .start = .{ .line = 1, .col = 1 }, .end = end }) catch |err| {
        // Roll the insert back the way the editor does: no allocation.
        b.deleteDiscard(.{ .start = .{ .line = 1, .col = 1 }, .end = end }) catch unreachable;
        return err;
    };
    gpa.free(removed);
}
test "a refused allocation leaves a splice undone, and an insert rolls back without allocating" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, spliceSequence, .{});
}
