//! Native-UI-independent single-document editor over medit's buffer core:
//! the cursor and selection, a bounded undo history of the buffer's
//! splices, and medit's editing commands (auto-pairs, line operations,
//! comment toggling, search and replace). No drawing and no I/O.
const std = @import("std");
const buffer_mod = @import("medit/buffer.zig");
pub const Buffer = buffer_mod.Buffer;
pub const Pos = buffer_mod.Pos;
pub const Range = buffer_mod.Range;
pub const Eol = buffer_mod.Eol;
pub const Change = buffer_mod.Change;
pub const uwidth = @import("medit/uwidth.zig");
const grapheme = @import("grapheme.zig");
pub const max_bytes = 256 * 1024;
pub const max_lines = 8192;
pub const history_bytes = 2 * 1024 * 1024;
pub const tab_stop = 4;
/// What one recorded splice costs a history beside its text, so a
/// million one-byte edits are bounded like one million-byte edit.
pub const op_cost = @sizeOf(Op);
/// Typing merges into one undo step up to this many bytes.
const coalesce_bytes = 64;
pub const Movement = enum { left, right, up, down, word_left, word_right, line_start, line_home, line_end, document_start, document_end };

/// A language's comment syntax, for `toggleComment`.
pub const Comment = struct {
    line: ?[]const u8 = null,
    block: ?[2][]const u8 = null,
};

/// Comment syntax by file name: medit's language table, less everything
/// but the comment markers, plus Moss's own shell language.
pub fn commentFor(name: []const u8) ?Comment {
    const base = if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| name[slash + 1 ..] else name;
    const Row = struct { exts: []const []const u8, c: Comment };
    const slashes: Comment = .{ .line = "//" };
    const hash: Comment = .{ .line = "#" };
    const dashes: Comment = .{ .line = "--" };
    const markup: Comment = .{ .block = .{ "<!--", "-->" } };
    const table = [_]Row{
        .{ .exts = &.{ ".zig", ".zon", ".c", ".h", ".go", ".rs", ".js", ".jsx", ".mjs", ".cjs", ".ts", ".mts", ".cts", ".tsx", ".java", ".cs", ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".hxx", ".ipp", ".php", ".kt", ".kts" }, .c = slashes },
        .{ .exts = &.{ ".msh", ".ex", ".exs", ".py", ".pyi", ".rb", ".rake", ".gemspec", ".sh", ".bash", ".zsh", ".env", ".yaml", ".yml", ".toml", ".tf", ".tfvars", ".hcl", ".mk", ".nix", ".gitignore", ".caddyfile", ".dockerfile" }, .c = hash },
        .{ .exts = &.{ ".lua", ".sql" }, .c = dashes },
        .{ .exts = &.{ ".erl", ".hrl" }, .c = .{ .line = "%" } },
        .{ .exts = &.{ ".md", ".markdown", ".html", ".htm", ".xml", ".svg", ".xsl", ".plist" }, .c = markup },
        .{ .exts = &.{".css"}, .c = .{ .block = .{ "/*", "*/" } } },
        .{ .exts = &.{".heex"}, .c = .{ .block = .{ "<%!--", "--%>" } } },
    };
    for ([_][]const u8{ "Makefile", "makefile", "GNUmakefile", "Dockerfile", "Containerfile", "Rakefile", "Gemfile", "Caddyfile" }) |exact| {
        if (std.mem.eql(u8, base, exact)) return hash;
    }
    for (table) |row| for (row.exts) |ext| {
        if (std.mem.endsWith(u8, base, ext)) return row.c;
    };
    return null;
}

/// The cursor and selection, as an undo step restores them.
const Sel = struct { cursor: Pos, anchor: ?Pos };

/// One recorded splice. The same record serves both directions: undoing
/// an insert removes exactly `text`, undoing a delete puts it back, so
/// an op moves between the stacks without its text being copied.
const Op = struct {
    kind: enum { insert, delete },
    at: Pos,
    /// Exact bytes, line breaks written as the terminators they are.
    text: []u8,
    /// Ops sharing a group undo and redo as one step.
    group: u64,
    /// Plain typing may be merged into this op.
    coalescible: bool = false,
    /// Recording order across the editors of one budget.
    seq: u64 = 0,
    before: Sel,
    after: Sel,
};

/// A history budget several editors share. An editor on its own bounds
/// its histories at `history_bytes`; editors attached to one Budget are
/// bounded together, and when the sum exceeds the limit the oldest
/// step in the whole set goes, whichever editor holds it — a tab left
/// open long ago gives way to the one being edited now, and a dozen tabs
/// cannot hold a dozen budgets against one heap.
pub const Budget = struct {
    limit: usize = history_bytes,
    bytes: usize = 0,
    seq: u64 = 0,
    editors: ?*Editor = null,

    /// Drop the oldest step of any attached editor. False when there is
    /// nothing left to drop, or the oldest is the step just recorded.
    fn evictOldest(self: *Budget, keep_ed: *const Editor, keep_group: u64) bool {
        var oldest: ?*History = null;
        var oldest_ed: *Editor = undefined;
        var e = self.editors;
        while (e) |ed| : (e = ed.budget_next) {
            for ([_]*History{ &ed.undo_history, &ed.redo_history }) |h| {
                if (h.len() == 0) continue;
                if (oldest == null or h.ops.items[0].seq < oldest.?.ops.items[0].seq) {
                    oldest = h;
                    oldest_ed = ed;
                }
            }
        }
        const h = oldest orelse return false;
        if (oldest_ed == keep_ed and h.ops.items[0].group == keep_group) return false;
        oldest_ed.evictFront(h);
        return true;
    }
};

const History = struct {
    ops: std.ArrayList(Op) = .empty,
    bytes: usize = 0,
    pub fn len(self: *const History) usize {
        return self.ops.items.len;
    }
    /// Steps, not splices: what a user counts.
    fn top(self: *History) *Op {
        return &self.ops.items[self.ops.items.len - 1];
    }
};

pub const Editor = struct {
    gpa: std.mem.Allocator,
    buffer: Buffer,
    cursor: Pos = .{ .line = 0, .col = 0 },
    anchor: ?Pos = null,
    undo_history: History = .{},
    redo_history: History = .{},
    /// Undo depth at which the content is what was last loaded or saved;
    /// null once undo and redo can no longer reach that state.
    saved_depth: ?usize = 0,
    typing: bool = false,
    preferred_col: ?usize = null,
    /// Brackets and quotes typed one character at a time bring their pair.
    auto_pairs: bool = true,
    /// The word or line a double or triple click selected: a drag that
    /// follows extends from it by the same unit.
    pivot: ?Range = null,
    pivot_lines: bool = false,
    next_group: u64 = 1,
    /// The command being recorded: its group, where it began on the undo
    /// stack, and the selection it began with.
    depth: usize = 0,
    group: u64 = 0,
    group_before: Sel = .{ .cursor = .{ .line = 0, .col = 0 }, .anchor = null },
    coalesced: bool = false,
    recorded: bool = false,
    /// Op ordering when the editor bounds its own histories.
    seq: u64 = 0,
    budget: ?*Budget = null,
    budget_next: ?*Editor = null,

    pub fn init(gpa: std.mem.Allocator) !Editor {
        return .{ .gpa = gpa, .buffer = try Buffer.init(gpa) };
    }
    /// Share a history budget. Call once the editor has its final address
    /// (the budget keeps a pointer) and before its first edit; `deinit`
    /// detaches. The editor's existing history is charged as it is.
    pub fn attach(self: *Editor, budget: *Budget) void {
        std.debug.assert(self.budget == null);
        self.budget = budget;
        self.budget_next = budget.editors;
        budget.editors = self;
        budget.bytes += self.undo_history.bytes + self.redo_history.bytes;
    }
    fn detach(self: *Editor) void {
        const b = self.budget orelse return;
        b.bytes -= self.undo_history.bytes + self.redo_history.bytes;
        var link = &b.editors;
        while (link.*) |ed| : (link = &ed.budget_next) {
            if (ed == self) {
                link.* = self.budget_next;
                break;
            }
        }
        self.budget = null;
        self.budget_next = null;
    }
    pub fn deinit(self: *Editor) void {
        self.detach();
        self.buffer.deinit();
        for ([_]*History{ &self.undo_history, &self.redo_history }) |h| {
            for (h.ops.items) |op| self.gpa.free(op.text);
            h.ops.deinit(self.gpa);
            h.* = .{};
        }
    }

    // --- history bookkeeping ---

    fn charge(self: *Editor, h: *History, n: usize) void {
        h.bytes += n;
        if (self.budget) |b| b.bytes += n;
    }
    fn refund(self: *Editor, h: *History, n: usize) void {
        h.bytes -= n;
        if (self.budget) |b| b.bytes -= n;
    }
    fn nextSeq(self: *Editor) u64 {
        const counter = if (self.budget) |b| &b.seq else &self.seq;
        defer counter.* += 1;
        return counter.*;
    }
    fn clearHistory(self: *Editor, h: *History) void {
        for (h.ops.items) |op| self.gpa.free(op.text);
        h.ops.clearRetainingCapacity();
        self.refund(h, h.bytes);
    }
    /// Drop the step at the front of a history: the oldest undo, or the
    /// redo furthest from the present.
    fn evictFront(self: *Editor, h: *History) void {
        const group = h.ops.items[0].group;
        var n: usize = 0;
        var bytes: usize = 0;
        while (n < h.ops.items.len and h.ops.items[n].group == group) : (n += 1) {
            bytes += h.ops.items[n].text.len + op_cost;
            self.gpa.free(h.ops.items[n].text);
        }
        h.ops.replaceRangeAssumeCapacity(0, n, &.{});
        self.refund(h, bytes);
        if (self.saved_depth) |d| {
            if (h == &self.undo_history) {
                self.saved_depth = if (d >= n) d - n else null;
            } else if (d > self.undo_history.len() + self.redo_history.len()) self.saved_depth = null;
        }
    }
    fn trim(self: *Editor) void {
        if (self.budget) |b| {
            while (b.bytes > b.limit and b.evictOldest(self, self.group)) {}
            return;
        }
        while (self.undo_history.bytes + self.redo_history.bytes > history_bytes) {
            const undo_first = self.redo_history.len() == 0 or (self.undo_history.len() > 0 and self.undo_history.ops.items[0].seq < self.redo_history.ops.items[0].seq);
            const h = if (undo_first) &self.undo_history else &self.redo_history;
            if (h.len() == 0 or (h == &self.undo_history and h.ops.items[0].group == self.group)) break;
            self.evictFront(h);
        }
    }
    /// A new edit is about to be recorded: what was undone can no longer
    /// be redone, and a saved state that lay that way is out of reach.
    fn fork(self: *Editor) void {
        if (self.saved_depth) |d| {
            if (d > self.undo_history.len()) self.saved_depth = null;
        }
        self.clearHistory(&self.redo_history);
    }
    /// Capacity for `n` more ops was reserved by the caller: this cannot fail.
    fn record(self: *Editor, kind: @FieldType(Op, "kind"), at: Pos, text: []u8, coalescible: bool) void {
        self.fork();
        self.undo_history.ops.appendAssumeCapacity(.{
            .kind = kind,
            .at = at,
            .text = text,
            .group = self.group,
            .coalescible = coalescible,
            .seq = self.nextSeq(),
            .before = self.group_before,
            .after = self.group_before,
        });
        self.charge(&self.undo_history, text.len + op_cost);
        self.recorded = true;
    }
    /// Every editing command runs between `begin` and `finish`: its
    /// splices are one undo step, which remembers the selection on both
    /// sides of it.
    fn begin(self: *Editor) void {
        if (self.depth == 0) {
            self.group = self.next_group;
            self.next_group += 1;
            self.group_before = .{ .cursor = self.cursor, .anchor = self.anchor };
            self.coalesced = false;
            self.recorded = false;
        }
        self.depth += 1;
    }
    fn finish(self: *Editor) void {
        self.depth -= 1;
        if (self.depth != 0) return;
        if (self.recorded or self.coalesced) {
            self.undo_history.top().after = .{ .cursor = self.cursor, .anchor = self.anchor };
            if (self.coalesced) self.group = self.undo_history.top().group;
            self.trim();
        }
    }

    // --- loading, saving ---

    fn validate(text: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.BinaryFile;
    }
    fn breaks(text: []const u8) usize {
        var n: usize = 0;
        var it: buffer_mod.LineSplitter = .{ .text = text };
        while (it.next()) |_| n += @intFromBool(it.eol != .none);
        return n;
    }
    /// Load a document. What it holds is kept byte for byte, a byte that
    /// is not UTF-8 included (a Latin-1 letter in an old file): it is one
    /// U+FFFD cell on screen and the same byte when saved. What is typed
    /// or pasted in is UTF-8 (`splice` refuses anything else). Whether a
    /// file is text at all is the document broker's call
    /// (`user/editorfile.zig`); a NUL is refused here too.
    pub fn load(self: *Editor, text: []const u8) !void {
        if (text.len > max_bytes) return error.FileTooLarge;
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.BinaryFile;
        if (breaks(text) >= max_lines) return error.TooManyLines;
        try self.buffer.loadBytes(text);
        self.clearHistory(&self.undo_history);
        self.clearHistory(&self.redo_history);
        self.saved_depth = 0;
        self.cursor = .{ .line = 0, .col = 0 };
        self.anchor = null;
        self.pivot = null;
        self.breakGroup();
    }
    /// The document as it is written to a file: every line with its own
    /// terminator.
    pub fn contentAlloc(self: *const Editor, gpa: std.mem.Allocator) ![]u8 {
        return self.buffer.diskContentAlloc(gpa);
    }
    /// The content is now what is on disk. Typing after a save starts a
    /// new undo step: merging into the last one would change the content
    /// without changing the depth.
    pub fn markSaved(self: *Editor) void {
        self.saved_depth = self.undo_history.len();
        if (self.undo_history.len() > 0) self.undo_history.top().coalescible = false;
        self.breakGroup();
    }
    pub fn dirty(self: *const Editor) bool {
        return self.saved_depth == null or self.saved_depth.? != self.undo_history.len();
    }
    pub fn canUndo(self: *const Editor) bool {
        return self.undo_history.len() > 0;
    }
    pub fn canRedo(self: *const Editor) bool {
        return self.redo_history.len() > 0;
    }

    // --- cursor and selection ---

    pub fn selection(self: *const Editor) ?Range {
        const a = self.anchor orelse return null;
        const r = Range{ .start = a, .end = self.cursor };
        return if (r.isEmpty()) null else r.normalized();
    }
    /// The selection with every line break as '\n'.
    pub fn selectionAlloc(self: *const Editor, gpa: std.mem.Allocator) ![]u8 {
        return if (self.selection()) |r| self.buffer.rangeTextAlloc(gpa, r) else gpa.dupe(u8, "");
    }
    pub fn breakGroup(self: *Editor) void {
        self.typing = false;
        self.preferred_col = null;
    }
    pub fn setCursor(self: *Editor, p: Pos, extend: bool) void {
        self.breakGroup();
        self.pivot = null;
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else self.anchor = null;
        self.cursor = self.buffer.clampPos(p);
    }
    fn select(self: *Editor, r: Range) void {
        self.breakGroup();
        self.anchor = self.buffer.clampPos(r.start);
        self.cursor = self.buffer.clampPos(r.end);
    }
    pub fn selectAll(self: *Editor) void {
        self.setCursor(.{ .line = 0, .col = 0 }, false);
        self.setCursor(self.buffer.endPos(), true);
    }
    /// One cluster's step across a monospace line: the byte after it and
    /// the display column after it. A tab goes to the next four-cell
    /// stop; anything else is an extended grapheme cluster as wide as
    /// the Terminal draws it (`lib/grapheme.zig`: 1 or 2 cells — a base
    /// and its marks is one, a wide character or an emoji two); a
    /// control the line holds takes one cell, to be seen and selected; a
    /// malformed byte is one U+FFFD cell. The one place that arithmetic
    /// lives; the renderer walks cells with it too.
    pub fn cellStep(line: []const u8, i: usize, col: usize) struct { next: usize, col: usize } {
        if (line[i] == '\t') return .{ .next = i + 1, .col = col + tab_stop - col % tab_stop };
        if (line[i] >= 0x20 and line[i] < 0x7f and (i + 1 == line.len or line[i + 1] < 0x80)) return .{ .next = i + 1, .col = col + 1 };
        const c = grapheme.next(line, i);
        return .{ .next = i + c.len, .col = col + @max(c.width, 1) };
    }
    /// Monospace display column of byte offset `end`.
    pub fn visualCol(line: []const u8, end: usize) usize {
        var col: usize = 0;
        var i: usize = 0;
        while (i < @min(end, line.len)) {
            const step = cellStep(line, i, col);
            col = step.col;
            i = step.next;
        }
        return col;
    }
    /// Byte boundary at or before a display column, absorbing zero-width marks.
    pub fn byteCol(line: []const u8, target: usize) usize {
        var col: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            const step = cellStep(line, i, col);
            if (step.col > target) break;
            col = step.col;
            i = step.next;
        }
        return i;
    }
    fn wordRange(self: *const Editor, at: Pos) Range {
        const p = self.buffer.clampPos(at);
        const line = self.buffer.lineSlice(p.line);
        if (line.len == 0) return .{ .start = p, .end = p };
        var start = if (p.col == line.len) self.buffer.prevPos(p) else p;
        var end = self.buffer.nextPos(start);
        const class = Buffer.classOf(line[start.col]);
        while (start.col > 0) {
            const prev = self.buffer.prevPos(start);
            if (Buffer.classOf(line[prev.col]) != class) break;
            start = prev;
        }
        while (end.col < line.len and Buffer.classOf(line[end.col]) == class) end = self.buffer.nextPos(end);
        return .{ .start = start, .end = end };
    }
    /// The whole line with its line break (to the end of the last line).
    fn lineRange(self: *const Editor, line: usize) Range {
        const l = @min(line, self.buffer.lineCount() - 1);
        return .{ .start = .{ .line = l, .col = 0 }, .end = if (l + 1 < self.buffer.lineCount()) .{ .line = l + 1, .col = 0 } else .{ .line = l, .col = self.buffer.lineSlice(l).len } };
    }
    /// Select the run under a double click, including its first character.
    pub fn selectWordAt(self: *Editor, at: Pos) void {
        const r = self.wordRange(at);
        self.select(r);
        if (r.isEmpty()) self.anchor = null;
        self.pivot = if (r.isEmpty()) null else r;
        self.pivot_lines = false;
    }
    /// Select the line under a triple click.
    pub fn selectLineAt(self: *Editor, at: Pos) void {
        const r = self.lineRange(self.buffer.clampPos(at).line);
        self.select(r);
        self.pivot = r;
        self.pivot_lines = true;
    }
    /// A drag with the button held: by character after a plain click, by
    /// word or line after a double or triple click, always keeping the
    /// word or line first selected.
    pub fn dragTo(self: *Editor, at: Pos) void {
        const origin = self.pivot orelse return self.setCursor(at, true);
        const p = self.buffer.clampPos(at);
        const unit = if (self.pivot_lines) self.lineRange(p.line) else self.wordRange(p);
        self.breakGroup();
        if (p.lessThan(origin.start)) {
            self.anchor = origin.end;
            self.cursor = unit.start;
        } else {
            self.anchor = origin.start;
            self.cursor = if (unit.end.lessThan(origin.end)) origin.end else unit.end;
        }
    }
    pub fn move(self: *Editor, direction: Movement, extend: bool) void {
        if (!extend and (direction == .left or direction == .right)) {
            if (self.selection()) |r| {
                self.setCursor(if (direction == .left) r.start else r.end, false);
                return;
            }
        }
        const p = self.cursor;
        const line = self.buffer.lineSlice(p.line);
        const preferred = self.preferred_col orelse visualCol(line, p.col);
        const last = self.buffer.lineCount() - 1;
        const next = switch (direction) {
            .left => self.buffer.prevPos(p),
            .right => self.buffer.nextPos(p),
            .word_left => self.buffer.wordLeft(p),
            .word_right => self.buffer.wordRight(p),
            .up => Pos{ .line = p.line -| 1, .col = byteCol(self.buffer.lineSlice(p.line -| 1), preferred) },
            .down => Pos{ .line = @min(p.line + 1, last), .col = byteCol(self.buffer.lineSlice(@min(p.line + 1, last)), preferred) },
            .line_start => Pos{ .line = p.line, .col = 0 },
            // Smart home: the first character, then column 0, and back.
            .line_home => Pos{ .line = p.line, .col = if (p.col == leadingWs(line)) 0 else leadingWs(line) },
            .line_end => Pos{ .line = p.line, .col = line.len },
            .document_start => Pos{ .line = 0, .col = 0 },
            .document_end => self.buffer.endPos(),
        };
        self.setCursor(next, extend);
        if (direction == .up or direction == .down) self.preferred_col = preferred;
    }

    // --- the recorded splice ---

    /// Bytes the range occupies on disk.
    fn rangeBytes(self: *const Editor, r: Range) usize {
        if (r.start.line == r.end.line) return r.end.col - r.start.col;
        var n = self.buffer.lineSlice(r.start.line).len - r.start.col + r.end.col;
        for (r.start.line..r.end.line) |i| n += self.buffer.eolAt(i).bytes().len;
        for (r.start.line + 1..r.end.line) |i| n += self.buffer.lineSlice(i).len;
        return n;
    }
    fn canCoalesce(self: *const Editor, at: Pos, text: []const u8) bool {
        if (!self.typing or self.depth != 1 or self.recorded or self.undo_history.len() == 0) return false;
        const top = self.undo_history.ops.items[self.undo_history.len() - 1];
        return top.coalescible and top.kind == .insert and !buffer_mod.hasBreak(top.text) and !buffer_mod.hasBreak(text) and
            top.text.len + text.len <= coalesce_bytes and Buffer.advance(top.at, top.text).eql(at);
    }
    /// Replace a range with text and record it; returns the position
    /// after the text. All or nothing: everything that can be refused is
    /// done before the document or the history changes. Line breaks in
    /// `raw`, however written, become the terminator in use where they
    /// land.
    fn splice(self: *Editor, range: Range, raw: []const u8, coalesce: bool) !Pos {
        std.debug.assert(self.depth > 0);
        const r = range.normalized();
        if (r.isEmpty() and raw.len == 0) return r.start;
        try validate(raw);
        const local = try self.buffer.localizedAlloc(self.gpa, r.start.line, raw);
        defer if (local) |l| self.gpa.free(l);
        const text = local orelse raw;
        if (text.len > max_bytes or self.buffer.disk_bytes - self.rangeBytes(r) > max_bytes - text.len) return error.FileTooLarge;
        if (self.buffer.lineCount() - (r.end.line - r.start.line) + breaks(text) > max_lines) return error.TooManyLines;
        const ops = &self.undo_history.ops;
        if (text.len == 0) {
            try ops.ensureUnusedCapacity(self.gpa, 1);
            const removed = try self.buffer.deleteRaw(r);
            self.record(.delete, r.start, removed, false);
            return r.start;
        }
        if (r.isEmpty() and coalesce and self.canCoalesce(r.start, text)) {
            const top = self.undo_history.top();
            const joined = try std.mem.concat(self.gpa, u8, &.{ top.text, text });
            const end = self.buffer.insertRaw(r.start, text) catch |err| {
                self.gpa.free(joined);
                return err;
            };
            self.gpa.free(top.text);
            top.text = joined;
            self.charge(&self.undo_history, text.len);
            self.coalesced = true;
            return end;
        }
        const copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(copy);
        try ops.ensureUnusedCapacity(self.gpa, 2);
        const end = try self.buffer.insertRaw(r.start, text);
        if (r.isEmpty()) {
            self.record(.insert, r.start, copy, coalesce);
            return end;
        }
        // The text goes in first and the old range, pushed along by it,
        // comes out after: if that is refused, taking the text back out
        // needs no memory (the line it split still has room for its tail).
        const old: Range = .{ .start = end, .end = if (r.end.line == r.start.line)
            .{ .line = end.line, .col = end.col + (r.end.col - r.start.col) }
        else
            .{ .line = r.end.line + (end.line - r.start.line), .col = r.end.col } };
        const removed = self.buffer.deleteRaw(old) catch |err| {
            self.buffer.deleteDiscard(.{ .start = r.start, .end = end }) catch unreachable;
            return err;
        };
        self.record(.insert, r.start, copy, false);
        self.record(.delete, end, removed, false);
        return end;
    }
    /// Replace the selection (or insert at the cursor) and leave the
    /// cursor after the text.
    fn put(self: *Editor, text: []const u8, coalesce: bool) !void {
        const r = self.selection() orelse Range{ .start = self.cursor, .end = self.cursor };
        const end = try self.splice(r, text, coalesce);
        self.cursor = end;
        self.anchor = null;
        self.pivot = null;
        self.preferred_col = null;
        self.typing = coalesce;
    }

    // --- editing commands ---

    /// Insert text as given (a paste, a programmatic insert): no pairing.
    pub fn insert(self: *Editor, text: []const u8) !void {
        self.begin();
        defer self.finish();
        const coalesce = self.selection() == null and text.len <= 4 and !buffer_mod.hasBreak(text) and !std.mem.eql(u8, text, "\t");
        try self.put(text, coalesce);
    }
    fn pairCloser(ch: u8) ?u8 {
        return switch (ch) {
            '(' => ')',
            '[' => ']',
            '{' => '}',
            '"', '\'', '`' => ch,
            else => null,
        };
    }
    fn isCloser(ch: u8) bool {
        return ch == ')' or ch == ']' or ch == '}' or isQuote(ch);
    }
    fn isQuote(ch: u8) bool {
        return ch == '"' or ch == '\'' or ch == '`';
    }
    fn isWordByte(b: u8) bool {
        return b == '_' or std.ascii.isAlphanumeric(b) or b >= 0x80;
    }
    fn leadingWs(line: []const u8) usize {
        var n: usize = 0;
        while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
        return n;
    }
    /// A character from the keyboard. An opener brings its closer with the
    /// cursor between them, or wraps the selection; typing a closer that
    /// is already there steps over it. Pairs close only before whitespace,
    /// a closer or the line's end, and a quote never pairs against a word
    /// character or another quote, so `don't` types as written.
    pub fn typed(self: *Editor, text: []const u8) !void {
        if (!self.auto_pairs or text.len != 1) return self.insert(text);
        const ch = text[0];
        self.begin();
        defer self.finish();
        if (self.selection()) |r| {
            const closer = pairCloser(ch) orelse return self.put(text, false);
            _ = try self.splice(.{ .start = r.end, .end = r.end }, &.{closer}, false);
            _ = try self.splice(.{ .start = r.start, .end = r.start }, &.{ch}, false);
            const forward = self.cursor.eql(r.end);
            const start: Pos = .{ .line = r.start.line, .col = r.start.col + 1 };
            const end: Pos = .{ .line = r.end.line, .col = r.end.col + @intFromBool(r.end.line == r.start.line) };
            self.anchor = if (forward) start else end;
            self.cursor = if (forward) end else start;
            self.breakGroup();
            return;
        }
        const line = self.buffer.lineSlice(self.cursor.line);
        const col = self.cursor.col;
        if (isCloser(ch) and col < line.len and line[col] == ch) {
            self.cursor.col += 1;
            self.preferred_col = null;
            return;
        }
        if (pairCloser(ch)) |closer| {
            const room = col == line.len or line[col] == ' ' or line[col] == '\t' or isCloser(line[col]);
            const beside_word = (col > 0 and (isWordByte(line[col - 1]) or isQuote(line[col - 1]))) or (col < line.len and (isWordByte(line[col]) or isQuote(line[col])));
            if (room and !(isQuote(ch) and beside_word)) {
                try self.put(&.{ ch, closer }, false);
                self.cursor.col -= 1;
                return;
            }
        }
        try self.put(text, true);
    }
    /// Continue the line's terminator and indentation. Between a bracket
    /// and its closer, open an indented block with the closer on its own
    /// line.
    pub fn newline(self: *Editor) !void {
        self.begin();
        defer self.finish();
        if (self.selection() != null) try self.put("", false);
        const at = self.cursor;
        const line = self.buffer.lineSlice(at.line);
        const ws = line[0..@min(leadingWs(line), at.col)];
        const open_block = at.col > 0 and at.col < line.len and switch (line[at.col - 1]) {
            '{', '(', '[' => pairCloser(line[at.col - 1]).? == line[at.col],
            else => false,
        };
        const text = try std.mem.concat(self.gpa, u8, if (open_block) &.{ "\n", ws, " " ** tab_stop, "\n", ws } else &.{ "\n", ws });
        defer self.gpa.free(text);
        const indent = ws.len;
        try self.put(text, false);
        if (open_block) self.cursor = .{ .line = at.line + 1, .col = indent + tab_stop };
    }
    /// Delete the selection or the character before the cursor; inside an
    /// empty pair, both halves.
    pub fn backspace(self: *Editor) !void {
        self.begin();
        defer self.finish();
        var r = self.selection() orelse Range{ .start = self.buffer.prevPos(self.cursor), .end = self.cursor };
        if (self.selection() == null and self.auto_pairs and self.cursor.col > 0) {
            const line = self.buffer.lineSlice(self.cursor.line);
            const col = self.cursor.col;
            if (col < line.len) if (pairCloser(line[col - 1])) |closer| {
                if (line[col] == closer) r = .{ .start = .{ .line = self.cursor.line, .col = col - 1 }, .end = .{ .line = self.cursor.line, .col = col + 1 } };
            };
        }
        self.anchor = r.start;
        self.cursor = r.end;
        try self.put("", false);
    }
    pub fn deleteForward(self: *Editor) !void {
        self.begin();
        defer self.finish();
        const r = self.selection() orelse Range{ .start = self.cursor, .end = self.buffer.nextPos(self.cursor) };
        self.anchor = r.start;
        self.cursor = r.end;
        try self.put("", false);
    }

    // --- line operations (medit's; all selection-aware, one undo step) ---

    /// Lines covered by the selection (or the cursor line). A selection
    /// ending at column 0 of a later line does not include that line.
    fn selectedLines(self: *const Editor) struct { a: usize, b: usize } {
        if (self.selection()) |sel| {
            var b = sel.end.line;
            if (b > sel.start.line and sel.end.col == 0) b -= 1;
            return .{ .a = sel.start.line, .b = b };
        }
        return .{ .a = self.cursor.line, .b = self.cursor.line };
    }
    pub fn selectionSpansLines(self: *const Editor) bool {
        const r = self.selection() orelse return false;
        return r.start.line != r.end.line;
    }
    /// Remove lines a..b entirely, with one bounding line break.
    fn removeLines(self: *Editor, a: usize, b: usize) !void {
        const buf = &self.buffer;
        const r: Range = if (b + 1 < buf.lineCount())
            .{ .start = .{ .line = a, .col = 0 }, .end = .{ .line = b + 1, .col = 0 } }
        else if (a > 0)
            .{ .start = .{ .line = a - 1, .col = buf.lineSlice(a - 1).len }, .end = .{ .line = b, .col = buf.lineSlice(b).len } }
        else
            .{ .start = .{ .line = 0, .col = 0 }, .end = .{ .line = b, .col = buf.lineSlice(b).len } };
        _ = try self.splice(r, "", false);
    }
    fn shiftSelection(self: *Editor, lines: isize) void {
        // Past the last line clamps to the document's end, so a selection
        // that ended at column 0 below the block still covers the block.
        self.cursor.line = @intCast(@max(0, @as(isize, @intCast(self.cursor.line)) + lines));
        self.cursor = self.buffer.clampPos(self.cursor);
        if (self.anchor) |*a| {
            a.line = @intCast(@max(0, @as(isize, @intCast(a.line)) + lines));
            a.* = self.buffer.clampPos(a.*);
        }
    }
    fn linesTextAlloc(self: *const Editor, a: usize, b: usize) ![]u8 {
        return self.buffer.rangeTextAlloc(self.gpa, .{ .start = .{ .line = a, .col = 0 }, .end = .{ .line = b, .col = self.buffer.lineSlice(b).len } });
    }
    /// Move the selected lines one line up or down. False at the edge.
    pub fn moveLines(self: *Editor, up: bool) !bool {
        const r = self.selectedLines();
        if (up and r.a == 0) return false;
        if (!up and r.b + 1 >= self.buffer.lineCount()) return false;
        const text = try self.linesTextAlloc(r.a, r.b);
        defer self.gpa.free(text);
        self.begin();
        defer self.finish();
        self.breakGroup();
        try self.removeLines(r.a, r.b);
        const buf = &self.buffer;
        if (up or r.a + 1 < buf.lineCount()) {
            const joined = try std.mem.concat(self.gpa, u8, &.{ text, "\n" });
            defer self.gpa.free(joined);
            const at: Pos = .{ .line = if (up) r.a - 1 else r.a + 1, .col = 0 };
            _ = try self.splice(.{ .start = at, .end = at }, joined, false);
        } else {
            const joined = try std.mem.concat(self.gpa, u8, &.{ "\n", text });
            defer self.gpa.free(joined);
            const at: Pos = .{ .line = r.a, .col = buf.lineSlice(r.a).len };
            _ = try self.splice(.{ .start = at, .end = at }, joined, false);
        }
        self.shiftSelection(if (up) -1 else 1);
        return true;
    }
    /// Duplicate the selected lines below themselves; the selection moves
    /// to the copy.
    pub fn duplicateLines(self: *Editor) !void {
        const r = self.selectedLines();
        const text = try self.linesTextAlloc(r.a, r.b);
        defer self.gpa.free(text);
        self.begin();
        defer self.finish();
        self.breakGroup();
        const buf = &self.buffer;
        const below = r.b + 1 < buf.lineCount();
        const joined = try std.mem.concat(self.gpa, u8, if (below) &.{ text, "\n" } else &.{ "\n", text });
        defer self.gpa.free(joined);
        const at: Pos = if (below) .{ .line = r.b + 1, .col = 0 } else .{ .line = r.b, .col = buf.lineSlice(r.b).len };
        _ = try self.splice(.{ .start = at, .end = at }, joined, false);
        self.shiftSelection(@intCast(r.b - r.a + 1));
    }
    pub fn deleteLines(self: *Editor) !void {
        const r = self.selectedLines();
        self.begin();
        defer self.finish();
        self.breakGroup();
        try self.removeLines(r.a, r.b);
        self.cursor = self.buffer.clampPos(.{ .line = r.a, .col = 0 });
        self.anchor = null;
    }
    /// Indent the selected lines one stop. Blank lines are skipped.
    pub fn indentLines(self: *Editor) !void {
        const r = self.selectedLines();
        self.begin();
        defer self.finish();
        self.breakGroup();
        for (r.a..r.b + 1) |i| {
            if (self.buffer.lineSlice(i).len == 0) continue;
            const at: Pos = .{ .line = i, .col = 0 };
            _ = try self.splice(.{ .start = at, .end = at }, " " ** tab_stop, false);
            if (i == self.cursor.line and self.cursor.col > 0) self.cursor.col += tab_stop;
            if (self.anchor) |*a| if (i == a.line and a.col > 0) {
                a.col += tab_stop;
            };
        }
    }
    /// Remove up to one stop of leading spaces (or one tab) from each
    /// selected line.
    pub fn dedentLines(self: *Editor) !void {
        const r = self.selectedLines();
        self.begin();
        defer self.finish();
        self.breakGroup();
        for (r.a..r.b + 1) |i| {
            const line = self.buffer.lineSlice(i);
            var n: usize = 0;
            while (n < tab_stop and n < line.len and line[n] == ' ') n += 1;
            if (n == 0 and line.len > 0 and line[0] == '\t') n = 1;
            if (n == 0) continue;
            _ = try self.splice(.{ .start = .{ .line = i, .col = 0 }, .end = .{ .line = i, .col = n } }, "", false);
            if (i == self.cursor.line) self.cursor.col -|= n;
            if (self.anchor) |*a| if (i == a.line) {
                a.col -|= n;
            };
        }
    }
    /// Tab: indent a selection that spans lines, otherwise spaces to the
    /// next stop.
    pub fn tab(self: *Editor) !void {
        if (self.selectionSpansLines()) return self.indentLines();
        self.begin();
        defer self.finish();
        const n = tab_stop - visualCol(self.buffer.lineSlice(self.cursor.line), if (self.selection()) |r| r.start.col else self.cursor.col) % tab_stop;
        try self.put((" " ** tab_stop)[0..n], false);
    }
    /// Comment the selected lines at their common indent, or uncomment
    /// them when every one already is. False when there is nothing to do.
    pub fn toggleComment(self: *Editor, style: Comment) !bool {
        const prefix: []const u8 = style.line orelse (style.block orelse return false)[0];
        const suffix: ?[]const u8 = if (style.line == null) style.block.?[1] else null;
        const r = self.selectedLines();
        var all_commented = true;
        var any_content = false;
        var min_indent: usize = std.math.maxInt(usize);
        for (r.a..r.b + 1) |i| {
            const line = self.buffer.lineSlice(i);
            const ws = leadingWs(line);
            if (ws == line.len) continue;
            any_content = true;
            min_indent = @min(min_indent, ws);
            if (!std.mem.startsWith(u8, line[ws..], prefix)) all_commented = false;
        }
        if (!any_content) return false;
        self.begin();
        defer self.finish();
        self.breakGroup();
        var buf: [16]u8 = undefined;
        for (r.a..r.b + 1) |i| {
            const line = self.buffer.lineSlice(i);
            const ws = leadingWs(line);
            if (ws == line.len) continue;
            if (all_commented) {
                // Strip a trailing " suffix" first so prefix columns stay valid.
                if (suffix) |sfx| {
                    const trimmed = std.mem.trimEnd(u8, line, " \t");
                    if (std.mem.endsWith(u8, trimmed, sfx)) {
                        var s = trimmed.len - sfx.len;
                        if (s > 0 and line[s - 1] == ' ') s -= 1;
                        _ = try self.splice(.{ .start = .{ .line = i, .col = s }, .end = .{ .line = i, .col = line.len } }, "", false);
                    }
                }
                const cur = self.buffer.lineSlice(i);
                var strip = prefix.len;
                if (ws + strip < cur.len and cur[ws + strip] == ' ') strip += 1;
                _ = try self.splice(.{ .start = .{ .line = i, .col = ws }, .end = .{ .line = i, .col = ws + strip } }, "", false);
                // Selection endpoints on this line move left with the text.
                for ([_]?*Pos{ &self.cursor, if (self.anchor) |*a| a else null }) |maybe| {
                    const p = maybe orelse continue;
                    if (p.line == i and p.col > ws) p.col = if (p.col >= ws + strip) p.col - strip else ws;
                }
            } else {
                const lead = std.fmt.bufPrint(&buf, "{s} ", .{prefix}) catch unreachable;
                const at: Pos = .{ .line = i, .col = min_indent };
                _ = try self.splice(.{ .start = at, .end = at }, lead, false);
                for ([_]?*Pos{ &self.cursor, if (self.anchor) |*a| a else null }) |maybe| {
                    const p = maybe orelse continue;
                    if (p.line == i and p.col >= min_indent) p.col += lead.len;
                }
                if (suffix) |sfx| {
                    const tail = std.fmt.bufPrint(&buf, " {s}", .{sfx}) catch unreachable;
                    const end: Pos = .{ .line = i, .col = self.buffer.lineSlice(i).len };
                    _ = try self.splice(.{ .start = end, .end = end }, tail, false);
                }
            }
        }
        self.cursor = self.buffer.clampPos(self.cursor);
        if (self.anchor) |*a| a.* = self.buffer.clampPos(a.*);
        return true;
    }

    // --- undo, redo ---

    fn travel(self: *Editor, from: *History, to: *History, undoing: bool) !bool {
        if (from.len() == 0) return false;
        self.breakGroup();
        self.pivot = null;
        const group = from.top().group;
        var n: usize = 0;
        while (n < from.len() and from.ops.items[from.len() - 1 - n].group == group) n += 1;
        try to.ops.ensureUnusedCapacity(self.gpa, n);
        // Refused partway, the group is split across the two stacks and
        // the document matches them: the next step picks it up.
        for (0..n) |_| {
            var op = from.top().*;
            if ((op.kind == .insert) == undoing) {
                try self.buffer.deleteDiscard(.{ .start = op.at, .end = Buffer.advance(op.at, op.text) });
            } else _ = try self.buffer.insertRaw(op.at, op.text);
            _ = from.ops.pop();
            from.bytes -= op.text.len + op_cost;
            to.bytes += op.text.len + op_cost;
            op.seq = self.nextSeq();
            op.coalescible = false;
            to.ops.appendAssumeCapacity(op);
            const sel = if (undoing) op.before else op.after;
            self.cursor = self.buffer.clampPos(sel.cursor);
            self.anchor = if (sel.anchor) |a| self.buffer.clampPos(a) else null;
        }
        return true;
    }
    pub fn undo(self: *Editor) !bool {
        return self.travel(&self.undo_history, &self.redo_history, true);
    }
    pub fn redo(self: *Editor) !bool {
        return self.travel(&self.redo_history, &self.undo_history, false);
    }

    // --- search and replace (smart-case, within a line) ---

    fn hasUpper(q: []const u8) bool {
        for (q) |c| if (std.ascii.isUpper(c)) return true;
        return false;
    }
    fn matchAt(line: []const u8, at: usize, q: []const u8, sensitive: bool) bool {
        if (at + q.len > line.len) return false;
        return if (sensitive) std.mem.eql(u8, line[at..][0..q.len], q) else std.ascii.eqlIgnoreCase(line[at..][0..q.len], q);
    }
    fn firstFrom(line: []const u8, from: usize, q: []const u8, sensitive: bool) ?usize {
        var i = from;
        while (i + q.len <= line.len) : (i += 1) if (matchAt(line, i, q, sensitive)) return i;
        return null;
    }
    /// The last match that ends at or before `limit`.
    fn lastBefore(line: []const u8, limit: usize, q: []const u8, sensitive: bool) ?usize {
        if (q.len > @min(limit, line.len)) return null;
        var i = @min(limit, line.len) - q.len + 1;
        while (i > 0) {
            i -= 1;
            if (matchAt(line, i, q, sensitive)) return i;
        }
        return null;
    }
    fn checkQuery(query: []const u8) !void {
        try validate(query);
        if (buffer_mod.hasBreak(query)) return error.InvalidUtf8;
    }
    /// Select the next match from the selection's edge, wrapping once.
    /// Case matters only when the query has an uppercase letter.
    pub fn find(self: *Editor, query: []const u8, backwards: bool) !bool {
        if (query.len == 0) return false;
        try checkQuery(query);
        const sensitive = hasUpper(query);
        const r = self.selection();
        const from = if (r) |s| (if (backwards) s.start else s.end) else self.cursor;
        const count = self.buffer.lineCount();
        // The wrap comes back through the starting line whole: a match
        // that straddles the caret starts before it and ends after it.
        for (0..count + 1) |k| {
            const line_i = if (backwards) (from.line + count - k % count) % count else (from.line + k) % count;
            const line = self.buffer.lineSlice(line_i);
            const at = if (backwards)
                lastBefore(line, if (k == 0) from.col else line.len, query, sensitive)
            else
                firstFrom(line, if (k == 0) from.col else 0, query, sensitive);
            if (at) |col| {
                self.setCursor(.{ .line = line_i, .col = col }, false);
                self.setCursor(.{ .line = line_i, .col = col + query.len }, true);
                return true;
            }
        }
        return false;
    }
    pub fn countMatches(self: *const Editor, query: []const u8) usize {
        if (query.len == 0) return 0;
        const sensitive = hasUpper(query);
        var n: usize = 0;
        for (0..self.buffer.lineCount()) |i| {
            const line = self.buffer.lineSlice(i);
            var from: usize = 0;
            while (firstFrom(line, from, query, sensitive)) |at| : (from = at + 1) n += 1;
        }
        return n;
    }
    fn selectionIsMatch(self: *const Editor, query: []const u8) bool {
        const r = self.selection() orelse return false;
        return r.start.line == r.end.line and r.end.col - r.start.col == query.len and matchAt(self.buffer.lineSlice(r.start.line), r.start.col, query, hasUpper(query));
    }
    /// Replace the selected match and select the next; when no match is
    /// selected, only select one, so the user sees what will change.
    /// True when a replacement was made.
    pub fn replaceNext(self: *Editor, query: []const u8, with: []const u8) !bool {
        if (query.len == 0) return false;
        try checkQuery(query);
        try checkQuery(with);
        if (!self.selectionIsMatch(query)) {
            _ = try self.find(query, false);
            return false;
        }
        {
            self.begin();
            defer self.finish();
            try self.put(with, false);
        }
        _ = try self.find(query, false);
        return true;
    }
    /// Replace every match as one undo step; returns how many.
    pub fn replaceAll(self: *Editor, query: []const u8, with: []const u8) !usize {
        if (query.len == 0) return 0;
        try checkQuery(query);
        try checkQuery(with); // single-line fields on both sides
        const sensitive = hasUpper(query);
        self.begin();
        defer self.finish();
        self.breakGroup();
        var n: usize = 0;
        var i = self.buffer.lineCount();
        // Last line first, and each line's matches right to left (found
        // left to right, without overlaps), so positions stay valid.
        while (i > 0) {
            i -= 1;
            var cols: [64]usize = undefined;
            var from: usize = 0;
            while (true) {
                var found: usize = 0;
                var scan = from;
                while (found < cols.len) {
                    const at = firstFrom(self.buffer.lineSlice(i), scan, query, sensitive) orelse break;
                    cols[found] = at;
                    found += 1;
                    scan = at + query.len;
                }
                if (found == 0) break;
                // More than a batch on one line: the rest are found again
                // after these, further right, once these are replaced.
                var shift: isize = 0;
                var last_end: usize = 0;
                for (cols[0..found]) |c| {
                    const at: Pos = .{ .line = i, .col = @intCast(@as(isize, @intCast(c)) + shift) };
                    const end = try self.splice(.{ .start = at, .end = .{ .line = i, .col = at.col + query.len } }, with, false);
                    shift += @as(isize, @intCast(end.col - at.col)) - @as(isize, @intCast(query.len));
                    last_end = end.col;
                    n += 1;
                }
                if (found < cols.len) break;
                from = last_end;
            }
        }
        self.anchor = null;
        self.cursor = self.buffer.clampPos(self.cursor);
        return n;
    }
};

const testing = std.testing;
fn expectContent(e: *const Editor, want: []const u8) !void {
    const got = try e.contentAlloc(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}
fn pt(line: usize, col: usize) Pos {
    return .{ .line = line, .col = col };
}

test "exact bytes, selection replacement, history and save point" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    for ([_][]const u8{ "", "a", "a\n", "a\n\n", "a\r\nb", "x\ry\r\nz\n" }) |text| {
        try e.load(text);
        try expectContent(&e, text);
        try testing.expect(!e.dirty());
    }
    try e.load("abc\ndef\n");
    e.setCursor(pt(0, 1), false);
    e.setCursor(pt(1, 2), true);
    try e.insert("X");
    try testing.expectEqualStrings("aXf", e.buffer.lineSlice(0));
    try testing.expect(e.dirty());
    try testing.expect(try e.undo());
    try expectContent(&e, "abc\ndef\n");
    try testing.expect(!e.dirty());
    // Undo puts the selection back as well as the text.
    try testing.expectEqual(Range{ .start = pt(0, 1), .end = pt(1, 2) }, e.selection().?);
    try testing.expect(try e.redo());
    try testing.expectEqual(pt(0, 2), e.cursor);
    e.markSaved();
    try testing.expect(!e.dirty());
    try testing.expect(try e.undo());
    try testing.expect(e.dirty());
    try testing.expect(try e.redo());
    try testing.expect(!e.dirty());
    // A new edit after undoing past the save point puts it out of reach.
    try testing.expect(try e.undo());
    try e.insert("Y");
    try testing.expect(try e.undo());
    try testing.expect(e.dirty());
}
test "unicode movement, typing group and wrapped smart-case search" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try e.insert("é");
    try e.insert("x");
    try testing.expect(try e.undo());
    try testing.expectEqualStrings("", e.buffer.lineSlice(0));
    try testing.expect(try e.redo());
    e.move(.left, false);
    try testing.expectEqual(@as(usize, 2), e.cursor.col);
    e.move(.left, false);
    try testing.expectEqual(@as(usize, 0), e.cursor.col);
    // Typing after a save is its own step, and so is typing after a move.
    try e.load("");
    try e.insert("a");
    e.markSaved();
    try e.insert("b");
    try testing.expect(try e.undo());
    try testing.expectEqualStrings("a", e.buffer.lineSlice(0));
    try testing.expect(!e.dirty());
    try e.load("aé a\naé");
    try testing.expect(try e.find("aé", false));
    try testing.expectEqual(@as(usize, 0), e.cursor.line);
    try testing.expect(try e.find("aé", false));
    try testing.expectEqual(@as(usize, 1), e.cursor.line);
    try testing.expect(try e.find("aé", false));
    try testing.expectEqual(@as(usize, 0), e.cursor.line);
    try testing.expectError(error.InvalidUtf8, e.insert("\xff"));
    try testing.expectEqualStrings("aé a", e.buffer.lineSlice(0));
    // A malformed byte in a loaded file is kept and moved over whole.
    try e.load("a\xe9b");
    e.move(.document_end, false);
    e.move(.left, false);
    try testing.expectEqual(@as(usize, 2), e.cursor.col);
    e.move(.left, false);
    try testing.expectEqual(@as(usize, 1), e.cursor.col);
    try testing.expectEqual(@as(usize, 2), Editor.visualCol("a\xe9b", 2));
    const all = try e.buffer.rangeTextAlloc(testing.allocator, .{ .start = .{ .line = 0, .col = 0 }, .end = e.buffer.endPos() });
    defer testing.allocator.free(all);
    try testing.expectEqualStrings("a\xe9b", all);
    // A match straddling the caret is found in both directions when the
    // search wraps: the only "aa" starts before column 2 and ends after it.
    try e.load("xaay");
    e.setCursor(pt(0, 2), false);
    try testing.expect(try e.find("aa", false));
    try testing.expectEqual(@as(usize, 1), e.selection().?.start.col);
    e.setCursor(pt(0, 2), false);
    try testing.expect(try e.find("aa", true));
    try testing.expectEqual(@as(usize, 1), e.selection().?.start.col);
    // Lowercase finds any case; an uppercase letter makes it exact.
    try e.load("Moss moss MOSS");
    try testing.expectEqual(@as(usize, 3), e.countMatches("moss"));
    try testing.expectEqual(@as(usize, 1), e.countMatches("Moss"));
    try testing.expect(try e.find("MOSS", false));
    try testing.expectEqual(@as(usize, 10), e.selection().?.start.col);
    try testing.expect(try e.find("moss", true));
    try testing.expectEqual(@as(usize, 5), e.selection().?.start.col);
    try testing.expect(!try e.find("absent", false));
}
fn allocationSequence(gpa: std.mem.Allocator) !void {
    var e = try Editor.init(gpa);
    defer e.deinit();
    try e.load("one\ntwo\n");
    e.selectAll();
    e.insert("new\ntext") catch |err| {
        try testing.expectEqualStrings("one", e.buffer.lineSlice(0));
        try testing.expectEqual(@as(usize, 2), e.buffer.lineCount());
        try testing.expect(!e.dirty());
        try testing.expect(!e.canUndo());
        return err;
    };
    _ = try e.undo();
    _ = try e.redo();
    try e.newline();
    try e.typed("(");
    try e.backspace();
    _ = try e.moveLines(true);
    try e.duplicateLines();
    _ = try e.toggleComment(.{ .line = "//" });
    _ = try e.replaceAll("e", "EE");
    while (try e.undo()) {}
    // However far it got, every step it recorded came back out.
    try testing.expectEqualStrings("one", e.buffer.lineSlice(0));
    e.markSaved();
}
test "every allocation failure leaves storage owned and edits atomic" {
    try testing.checkAllAllocationFailures(testing.allocator, allocationSequence, .{});
}

test "word movement stays in the current word and vertical movement remembers column" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try e.load("first word\nx\nlonger line");
    e.setCursor(pt(0, 7), false);
    e.move(.word_left, false);
    try testing.expectEqual(@as(usize, 6), e.cursor.col);
    e.move(.word_left, false);
    try testing.expectEqual(@as(usize, 0), e.cursor.col);
    e.setCursor(pt(0, 8), false);
    e.move(.down, false);
    try testing.expectEqual(@as(usize, 1), e.cursor.col);
    e.move(.down, false);
    try testing.expectEqual(@as(usize, 8), e.cursor.col);
    // Smart home: first character, then column 0, then back.
    try e.load("    indented");
    e.setCursor(pt(0, 8), false);
    e.move(.line_home, false);
    try testing.expectEqual(@as(usize, 4), e.cursor.col);
    e.move(.line_home, true);
    try testing.expectEqual(@as(usize, 0), e.cursor.col);
    try testing.expectEqual(@as(usize, 4), e.selection().?.end.col);
    e.move(.line_home, false);
    try testing.expectEqual(@as(usize, 4), e.cursor.col);
}

test "sustained edits reclaim pool allocations and keep every step" {
    const P = @import("pool.zig").Pool(64, 131072);
    const p = try testing.allocator.create(P);
    defer testing.allocator.destroy(p);
    p.* = .{};
    {
        var e = try Editor.init(p.allocator());
        defer e.deinit();
        for (0..512) |_| {
            e.breakGroup();
            try e.insert("line\n");
        }
        // A step costs its text and a record, not a copy of the document:
        // all 512 fit where 64 snapshots used to.
        try testing.expectEqual(@as(usize, 512), e.undo_history.len());
        try testing.expectEqual(512 * (5 + op_cost), e.undo_history.bytes);
        for (0..512) |_| try testing.expect(try e.undo());
        try testing.expect(!try e.undo());
        for (0..512) |_| try testing.expect(try e.redo());
        try testing.expectEqual(@as(usize, 513), e.buffer.lineCount());
        e.markSaved();
        try testing.expect(!e.dirty());
        try testing.expect(try e.undo());
        try testing.expect(e.dirty());
        try testing.expect(try e.redo());
        try testing.expect(!e.dirty());
        for (0..32) |_| {
            try e.load("loaded\r\n\ttext\n");
            e.move(.document_end, false);
            try e.insert("more");
            e.markSaved();
            try testing.expect(try e.undo());
            try testing.expect(e.dirty());
            try testing.expect(try e.redo());
            try testing.expect(!e.dirty());
        }
    }
    for (p.used) |used| try testing.expect(!used);
}

test "vertical cursor keeps display column across tabs wide characters and combining marks" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try e.load("12345x\n\téx\n你你 x\na\ne\u{301}2345x");
    e.setCursor(pt(0, 5), false);
    e.move(.down, false);
    try testing.expectEqual(@as(usize, 3), e.cursor.col);
    e.move(.down, true);
    try testing.expectEqual(@as(usize, 7), e.cursor.col);
    e.move(.down, true);
    try testing.expectEqual(@as(usize, 1), e.cursor.col);
    e.move(.down, true);
    try testing.expectEqual(@as(usize, 7), e.cursor.col);
    try testing.expectEqual(@as(usize, 5), Editor.visualCol(e.buffer.lineSlice(4), e.cursor.col));
    try testing.expectEqual(@as(usize, 0), Editor.byteCol("\tx", 2));
    try testing.expectEqual(@as(usize, 3), Editor.byteCol("e\u{301}x", 1));
}
test "columns are the Terminal's: a cluster's cells, the same table" {
    // One width model with the Terminal and the prompt (lib/grapheme.zig).
    const line = "a\u{d55c}e\u{301}\u{1f468}\u{200d}\u{1f469}\u{200d}\u{1f467}\u{1f1f0}\u{1f1f7}\u{915}\u{94d}\u{937}\u{2764}\u{fe0f}|";
    // a 1, 한 2, é 1, family 2, flag 2, क्ष 1, ❤️ 2, | 1.
    try testing.expectEqual(@as(usize, 12), Editor.visualCol(line, line.len));
    try testing.expectEqual(grapheme.width(line), Editor.visualCol(line, line.len));
    // A column inside a wide cluster lands before it; a move steps it whole.
    try testing.expectEqual(@as(usize, 1), Editor.byteCol(line, 2));
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try e.load(line);
    e.move(.document_end, false);
    var cols: [9]usize = undefined;
    for (&cols) |*c| {
        c.* = Editor.visualCol(line, e.cursor.col);
        e.move(.left, false);
    }
    try testing.expectEqualSlices(usize, &.{ 12, 11, 9, 8, 6, 4, 3, 1, 0 }, &cols);
}
test "double click selects a word, triple a line, and a drag extends by the same unit" {
    const a = testing.allocator;
    var e = try Editor.init(a);
    defer e.deinit();
    try e.load("first word!\nsecond line\nthird");
    for ([_]usize{ 6, 7, 9 }) |col| {
        e.selectWordAt(pt(0, col));
        const text = try e.selectionAlloc(a);
        defer a.free(text);
        try testing.expectEqualStrings("word", text);
    }
    e.selectWordAt(pt(0, 10));
    try testing.expectEqual(@as(usize, 10), e.selection().?.start.col);
    try testing.expectEqual(@as(usize, 11), e.selection().?.end.col);
    // Dragging on from a double click takes whole words, either way.
    e.selectWordAt(pt(0, 7));
    e.dragTo(pt(1, 2));
    try testing.expectEqual(Range{ .start = pt(0, 6), .end = pt(1, 6) }, e.selection().?);
    e.dragTo(pt(0, 2));
    try testing.expectEqual(Range{ .start = pt(0, 0), .end = pt(0, 10) }, e.selection().?);
    try testing.expectEqual(pt(0, 0), e.cursor);
    // A triple click takes the line and its break; the drag takes lines.
    e.selectLineAt(pt(1, 3));
    try testing.expectEqual(Range{ .start = pt(1, 0), .end = pt(2, 0) }, e.selection().?);
    e.dragTo(pt(2, 1));
    try testing.expectEqual(Range{ .start = pt(1, 0), .end = pt(2, 5) }, e.selection().?);
    e.dragTo(pt(0, 4));
    try testing.expectEqual(Range{ .start = pt(0, 0), .end = pt(2, 0) }, e.selection().?);
    // A plain click ends it: the next drag is by character.
    e.setCursor(pt(0, 1), false);
    e.dragTo(pt(0, 3));
    try testing.expectEqual(Range{ .start = pt(0, 1), .end = pt(0, 3) }, e.selection().?);
}

test "a line break typed on a line takes that line's terminator" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try e.load("  one\r\n  two\r\n");
    e.move(.line_end, false);
    try testing.expectEqual(@as(usize, 5), e.cursor.col);
    try e.insert("!");
    try e.newline();
    try testing.expectEqual(pt(1, 2), e.cursor);
    try expectContent(&e, "  one!\r\n  \r\n  two\r\n");
    e.move(.line_start, false);
    try e.backspace();
    try expectContent(&e, "  one!  \r\n  two\r\n");
    e.markSaved();
    e.move(.line_end, false);
    e.move(.right, false);
    try testing.expectEqual(pt(1, 0), e.cursor);
    e.move(.left, false);
    try testing.expectEqual(pt(0, 8), e.cursor);
    try e.deleteForward();
    try testing.expectEqualStrings("  one!    two", e.buffer.lineSlice(0));
    try testing.expect(try e.undo());
    try testing.expect(!e.dirty());
    try expectContent(&e, "  one!  \r\n  two\r\n");
    // HL7: segments end in a bare CR, and a new one does too.
    try e.load("MSH|1\rPID|2\r");
    e.move(.line_end, false);
    try e.newline();
    try e.insert("EVN|3");
    try expectContent(&e, "MSH|1\rEVN|3\rPID|2\r");
    // A paste's breaks, however written, become the local kind.
    try e.load("a\r\nb");
    try e.insert("x\ny\rz\r\n");
    try expectContent(&e, "x\r\ny\r\nz\r\na\r\nb");
    // A new document is LF, and saves exactly what was typed.
    try e.load("");
    try e.insert("one");
    try e.newline();
    try e.insert("two");
    try expectContent(&e, "one\ntwo");
}

test "auto-pairs: close, step over, wrap, delete both, open a block" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    for ("f(") |c| try e.typed(&.{c});
    try expectContent(&e, "f()");
    try testing.expectEqual(@as(usize, 2), e.cursor.col);
    try e.typed("x");
    try e.typed(")"); // steps over the closer it brought
    try expectContent(&e, "f(x)");
    try testing.expectEqual(@as(usize, 4), e.cursor.col);
    // Backspace inside an empty pair removes both halves.
    try e.load("");
    try e.typed("[");
    try e.backspace();
    try expectContent(&e, "");
    // One undo takes a pair back out whole.
    try e.typed("{");
    try testing.expect(try e.undo());
    try expectContent(&e, "");
    // An apostrophe in a word is an apostrophe; a quote on its own pairs.
    for ("don't") |c| try e.typed(&.{c});
    try expectContent(&e, "don't");
    try e.typed(" ");
    try e.typed("\"");
    try expectContent(&e, "don't \"\"");
    // No pair in front of a word.
    try e.load("word");
    try e.typed("(");
    try expectContent(&e, "(word");
    // An opener with a selection wraps it and keeps it selected.
    try e.load("a word b");
    e.setCursor(pt(0, 2), false);
    e.setCursor(pt(0, 6), true);
    try e.typed("(");
    try expectContent(&e, "a (word) b");
    try testing.expectEqual(Range{ .start = pt(0, 3), .end = pt(0, 7) }, e.selection().?);
    try testing.expect(try e.undo());
    try expectContent(&e, "a word b");
    // Enter between a bracket and its closer opens an indented block.
    try e.load("  fn main() ");
    e.move(.line_end, false);
    try e.typed("{");
    try e.newline();
    try expectContent(&e, "  fn main() {\n      \n  }");
    try testing.expectEqual(pt(1, 6), e.cursor);
    // Pasted text is never paired.
    try e.load("");
    try e.insert("(");
    try expectContent(&e, "(");
    e.auto_pairs = false;
    try e.typed("[");
    try expectContent(&e, "([");
}

test "line operations: move, duplicate, delete, indent, dedent" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try e.load("one\ntwo\nthree\n");
    e.setCursor(pt(1, 1), false);
    try testing.expect(try e.moveLines(true));
    try expectContent(&e, "two\none\nthree\n");
    try testing.expectEqual(pt(0, 1), e.cursor);
    try testing.expect(!try e.moveLines(true));
    try testing.expect(try e.moveLines(false));
    try testing.expect(try e.moveLines(false));
    try expectContent(&e, "one\nthree\ntwo\n");
    try testing.expect(!try e.moveLines(false));
    try testing.expect(try e.undo());
    try testing.expect(try e.undo());
    try testing.expect(try e.undo());
    try expectContent(&e, "one\ntwo\nthree\n");
    try testing.expectEqual(pt(1, 1), e.cursor);
    // A selection moves as a block and stays selected; one ending at
    // column 0 does not take the line it ends on.
    e.setCursor(pt(0, 0), false);
    e.setCursor(pt(2, 0), true);
    try testing.expect(try e.moveLines(false));
    try expectContent(&e, "three\none\ntwo\n");
    try testing.expectEqual(Range{ .start = pt(1, 0), .end = pt(2, 3) }, e.selection().?);
    // The last line of a file with no final newline moves too.
    try e.load("a\nb");
    e.setCursor(pt(1, 0), false);
    try testing.expect(try e.moveLines(true));
    try expectContent(&e, "b\na");
    try testing.expect(try e.moveLines(false));
    try expectContent(&e, "a\nb");
    try e.duplicateLines();
    try expectContent(&e, "a\nb\nb");
    try testing.expectEqual(@as(usize, 2), e.cursor.line);
    try testing.expect(try e.undo());
    e.setCursor(pt(0, 0), false);
    try e.duplicateLines();
    try expectContent(&e, "a\na\nb");
    try e.deleteLines();
    try expectContent(&e, "a\nb");
    e.setCursor(pt(1, 1), false);
    try e.deleteLines();
    try expectContent(&e, "a");
    try e.deleteLines();
    try expectContent(&e, "");
    // Tab indents a selection that spans lines, skipping blank ones;
    // Shift+Tab takes a stop (or a tab) back off.
    try e.load("a\n\n  b\n\tc\n");
    e.setCursor(pt(0, 1), false);
    e.setCursor(pt(3, 1), true);
    try e.tab();
    try expectContent(&e, "    a\n\n      b\n    \tc\n");
    try testing.expectEqual(Range{ .start = pt(0, 5), .end = pt(3, 5) }, e.selection().?);
    try testing.expect(try e.undo());
    try e.dedentLines();
    try expectContent(&e, "a\n\nb\nc\n");
    // On its own, Tab is spaces to the next stop.
    try e.load("ab");
    e.move(.line_end, false);
    try e.tab();
    try expectContent(&e, "ab  ");
}

test "toggle comment: line and block styles, common indent, selection follows" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try testing.expectEqualStrings("//", commentFor("src/main.zig").?.line.?);
    try testing.expectEqualStrings("#", commentFor("boot/conf/units/gui.msh").?.line.?);
    try testing.expectEqualStrings("#", commentFor("Makefile").?.line.?);
    try testing.expectEqualStrings("-->", commentFor("README.md").?.block.?[1]);
    try testing.expect(commentFor("data.json") == null);
    try testing.expect(commentFor("notes.txt") == null);
    try e.load("    if (x) {\n\n        y();\n    }\n");
    e.setCursor(pt(0, 6), false);
    e.setCursor(pt(2, 10), true);
    const slashes: Comment = .{ .line = "//" };
    try testing.expect(try e.toggleComment(slashes));
    try expectContent(&e, "    // if (x) {\n\n    //     y();\n    }\n");
    try testing.expectEqual(Range{ .start = pt(0, 9), .end = pt(2, 13) }, e.selection().?);
    try testing.expect(try e.toggleComment(slashes));
    try expectContent(&e, "    if (x) {\n\n        y();\n    }\n");
    try testing.expectEqual(Range{ .start = pt(0, 6), .end = pt(2, 10) }, e.selection().?);
    // One uncommented line among commented ones comments them all again.
    try e.load("# a\nb\n");
    e.selectAll();
    try testing.expect(try e.toggleComment(.{ .line = "#" }));
    try expectContent(&e, "# # a\n# b\n");
    try testing.expect(try e.undo());
    try expectContent(&e, "# a\nb\n");
    try e.load("<p>hi</p>");
    const markup = commentFor("page.html").?;
    try testing.expect(try e.toggleComment(markup));
    try expectContent(&e, "<!-- <p>hi</p> -->");
    try testing.expect(try e.toggleComment(markup));
    try expectContent(&e, "<p>hi</p>");
    try e.load("\n\n");
    try testing.expect(!try e.toggleComment(slashes));
    try testing.expect(!try e.toggleComment(.{}));
}

test "replace: the selected match then the next, and all as one step" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    try e.load("cat hat cat\nCat catalog\n");
    // Nothing selected: the first call only shows what would change.
    try testing.expect(!try e.replaceNext("cat", "dog"));
    try testing.expectEqual(Range{ .start = pt(0, 0), .end = pt(0, 3) }, e.selection().?);
    try testing.expect(try e.replaceNext("cat", "dog"));
    try expectContent(&e, "dog hat cat\nCat catalog\n");
    try testing.expectEqual(Range{ .start = pt(0, 8), .end = pt(0, 11) }, e.selection().?);
    try testing.expect(try e.undo());
    try expectContent(&e, "cat hat cat\nCat catalog\n");
    // Lowercase matches any case; every match goes in one undo step.
    try testing.expectEqual(@as(usize, 4), try e.replaceAll("cat", "lynx"));
    try expectContent(&e, "lynx hat lynx\nlynx lynxalog\n");
    try testing.expect(try e.undo());
    try expectContent(&e, "cat hat cat\nCat catalog\n");
    try testing.expect(!e.dirty());
    try testing.expectEqual(@as(usize, 1), try e.replaceAll("Cat", ""));
    try expectContent(&e, "cat hat cat\n catalog\n");
    // A replacement that contains the query is not replaced again, and a
    // line with more matches than one batch is finished.
    try e.load("a" ** 150);
    try testing.expectEqual(@as(usize, 150), try e.replaceAll("a", "aa"));
    try testing.expectEqual(@as(usize, 300), e.buffer.lineSlice(0).len);
    try testing.expectEqual(@as(usize, 0), try e.replaceAll("zebra", "x"));
    try testing.expectEqual(@as(usize, 0), try e.replaceAll("", "x"));
}

test "limits are checked before the document changes" {
    var e = try Editor.init(testing.allocator);
    defer e.deinit();
    const big = try testing.allocator.alloc(u8, max_bytes);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try e.load(big);
    try testing.expectError(error.FileTooLarge, e.insert("y"));
    e.selectAll();
    try e.insert("y"); // replacing makes room
    try expectContent(&e, "y");
    try testing.expectError(error.FileTooLarge, e.load(big[0..1] ** (max_bytes + 1)));
    const many = try testing.allocator.alloc(u8, max_lines - 1);
    defer testing.allocator.free(many);
    @memset(many, '\n');
    try e.load(many);
    try testing.expectEqual(@as(usize, max_lines - 1), e.buffer.lineCount());
    e.move(.document_end, false);
    try e.newline();
    try testing.expectError(error.TooManyLines, e.newline());
    try testing.expectError(error.BinaryFile, e.insert("\x00"));
}

test "a shared budget evicts the oldest step across editors" {
    const a = testing.allocator;
    const step_bytes = 20 + op_cost;
    var budget: Budget = .{ .limit = 4 * step_bytes };
    var first = try Editor.init(a);
    defer first.deinit();
    first.attach(&budget);
    var second = try Editor.init(a);
    defer second.deinit();
    second.attach(&budget);
    for (0..10) |_| {
        first.breakGroup();
        try first.insert("0123456789abcdefghi\n");
    }
    try testing.expectEqual(@as(usize, 4), first.undo_history.len());
    try testing.expectEqual(4 * step_bytes, budget.bytes);
    // The second editor's edits push the first's oldest steps out.
    for (0..3) |_| {
        second.breakGroup();
        try second.insert("0123456789abcdefghi\n");
    }
    try testing.expectEqual(@as(usize, 1), first.undo_history.len());
    try testing.expectEqual(@as(usize, 3), second.undo_history.len());
    try testing.expectEqual(first.undo_history.bytes + second.undo_history.bytes, budget.bytes);
    try testing.expect(try first.undo());
    try testing.expectEqual(@as(usize, 10), first.buffer.lineCount());
    try testing.expect(!try first.undo());
    // The step moved to redo: the budget holds what it held.
    try testing.expectEqual(4 * step_bytes, budget.bytes);
    // The save point went with the steps that led back to it.
    try testing.expect(first.dirty());
    // A closed editor hands its share back and leaves the list.
    second.deinit();
    second = try Editor.init(a);
    try testing.expectEqual(step_bytes, budget.bytes);
    try testing.expect(budget.editors == &first);
    try testing.expect(first.budget_next == null);
    // A step larger than the whole budget still lands: the newest is
    // never the one evicted; everything older goes to make room.
    var big = try Editor.init(a);
    defer big.deinit();
    big.attach(&budget);
    try big.insert("x" ** 450);
    try testing.expectEqual(@as(usize, 1), big.undo_history.len());
    try testing.expectEqual(@as(usize, 0), first.redo_history.len());
    try testing.expectEqual(450 + op_cost, budget.bytes);
    // On its own an editor bounds itself the same way.
    var alone = try Editor.init(a);
    defer alone.deinit();
    const chunk = "y" ** (64 * 1024);
    for (0..40) |_| {
        alone.selectAll();
        try alone.insert(chunk);
    }
    try testing.expect(alone.undo_history.bytes <= history_bytes);
    try testing.expect(alone.canUndo());
}
