//! Syntax colouring for a document being edited: which language a
//! document is, the state each of its lines starts in, and the colour of
//! each class of token. Paint only — nothing here changes, saves or
//! prints the text — and done in the editing application's own domain:
//! the tokens come from the language's own lexer (`mshl.LineTokens`), and
//! the cache follows the buffer's change log (`Buffer.takeChanges`), so a
//! keystroke re-reads the lines it touched and the ones on screen, not
//! the document.
//!
//! The cache keeps, per line, the state the line starts in (for msh: in
//! code or inside a string a line above opened, and the brackets open
//! there, so a list's lines read as items). Lines `0..clean` have
//! a known start; an edit pulls `clean` back to the edited line, and
//! `ensure` walks it forward again only as far as a caller asks. Walking
//! stops early once it is past the last changed line and a recomputed
//! state equals the one stored from before the edit: from there on the
//! old states are the right ones (an edit that does not open or close a
//! string costs one line). Starts past `clean` are always one consistent
//! old set, which is what makes that comparison sound.
const std = @import("std");
const mshl = @import("mshl.zig");
const editor = @import("editor.zig");
const palette = @import("ui/palette.zig");

pub const Class = mshl.TokenClass;
pub const Span = mshl.TokenSpan;
pub const LineState = mshl.LineState;

/// The languages a document can be coloured as. `plain` colours nothing.
pub const Syntax = enum {
    plain,
    msh,

    /// By a syntax's name, as a setting or a key would give it. An
    /// unknown name is an error, never quietly plain.
    pub fn parse(name: []const u8) error{UnknownSyntax}!Syntax {
        return std.meta.stringToEnum(Syntax, name) orelse error.UnknownSyntax;
    }
};

/// A document's syntax by its name: msh for `.msh` (every unit, config
/// and script file of the system's is one), plain otherwise and for an
/// unsaved document.
pub fn forName(name: []const u8) Syntax {
    const base = if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash| name[slash + 1 ..] else name;
    if (base.len > ".msh".len and std.mem.endsWith(u8, base, ".msh")) return .msh;
    return .plain;
}

/// The ink for a class of token in a palette.
pub fn ink(p: *const palette.Palette, class: Class) u32 {
    return switch (class) {
        .plain => p.text,
        .comment => p.syn_comment,
        .string => p.syn_string,
        .interp, .operator, .punct => p.syn_operator,
        .number => p.syn_number,
        .keyword => p.syn_keyword,
        .variable => p.syn_variable,
        .command, .key => p.syn_name,
    };
}

/// The spans of one line, from the state it starts in.
pub fn tokens(line: []const u8, start: LineState) mshl.LineTokens {
    return mshl.LineTokens.init(line, start);
}

/// What one `sync` found: the buffer's splices since the last (valid
/// until the next sync), or that the log did not cover what happened (a
/// load) and everything kept by line is to be thrown away. Whoever keeps
/// more by line (the diagnostics' marks) follows the same log through
/// this, since the cache is its one reader.
pub const Synced = struct { changes: []const editor.Change, reset: bool };

/// Per-line start states of one buffer, kept current from its change
/// log. Fixed storage, four bytes a line, so following an edit never
/// allocates and never fails. The cache is the buffer's single
/// `takeChanges` consumer.
pub const Lines = struct {
    syntax: Syntax = .plain,
    starts: [editor.max_lines]LineState = undefined,
    count: usize = 0,
    /// `starts[0..clean]` are known.
    clean: usize = 0,
    /// The last line whose text changed since every start was known: no
    /// early stop at or before it. Null when nothing is pending.
    changed_to: ?usize = null,
    /// The buffer's `changes_epoch` this cache follows; a move means the
    /// log does not cover what happened (a load) and the cache restarts.
    epoch: ?u64 = null,
    /// Bytes lexed to find line starts, ever: the cost a test measures.
    lexed: u64 = 0,
    /// Edits seen, ever (a splice or a restart each): moves whenever the
    /// text may have changed, so a reader can tell typing from a pause.
    edits: u64 = 0,

    /// Bring the cache up to the buffer's edits since the last call, and
    /// to `syntax` (a change of it starts afresh).
    pub fn sync(self: *Lines, buffer: *editor.Buffer, syntax: Syntax) Synced {
        const changes = buffer.takeChanges();
        const n = buffer.lineCount();
        if (syntax != self.syntax or self.epoch != buffer.changes_epoch or n > self.starts.len) {
            self.reset(buffer, syntax);
            return .{ .changes = &.{}, .reset = true };
        }
        for (changes) |c| self.apply(c);
        self.edits += changes.len;
        // The log describes every splice; if the arithmetic disagrees
        // with the buffer, start again rather than colour from a guess.
        if (self.count != n) {
            self.reset(buffer, syntax);
            return .{ .changes = &.{}, .reset = true };
        }
        return .{ .changes = changes, .reset = false };
    }

    fn reset(self: *Lines, buffer: *const editor.Buffer, syntax: Syntax) void {
        self.edits += 1;
        self.syntax = syntax;
        self.epoch = buffer.changes_epoch;
        self.count = @min(buffer.lineCount(), self.starts.len);
        self.starts[0] = .code;
        self.clean = 1;
        self.changed_to = self.count - 1;
    }

    /// One splice: `old_count` lines at `line` became `new_count`. The
    /// first line's start is untouched (it depends only on what is
    /// above); the starts after it shift, and those of new lines are
    /// unknown.
    fn apply(self: *Lines, c: editor.Change) void {
        if (self.count > self.starts.len) return; // already given up
        if (c.old_count == 0 or c.new_count == 0 or c.line + c.old_count > self.count or
            self.count - c.old_count + c.new_count > self.starts.len)
        {
            self.count = std.math.maxInt(usize); // sync resets
            return;
        }
        const after = self.count - c.old_count + c.new_count;
        const tail = self.count - (c.line + c.old_count);
        const from = c.line + c.old_count;
        const to = c.line + c.new_count;
        if (to < from) {
            std.mem.copyForwards(LineState, self.starts[to..][0..tail], self.starts[from..][0..tail]);
        } else if (to > from) {
            std.mem.copyBackwards(LineState, self.starts[to..][0..tail], self.starts[from..][0..tail]);
        }
        // The new lines' starts are unknown until walked; give them a
        // value so nothing reads undefined.
        @memset(self.starts[c.line + 1 .. to], .code);
        self.count = after;
        self.clean = @min(self.clean, c.line + 1);
        const last_new = c.line + c.new_count - 1;
        // A pending change below the splice moves with the lines; one
        // above it or inside it is covered by the splice's own lines.
        self.changed_to = if (self.changed_to) |ct|
            (if (ct >= from) @max(last_new, ct - c.old_count + c.new_count) else last_new)
        else
            last_new;
    }

    /// Make the start of `line` known, walking down from the last known
    /// one; and return it.
    pub fn ensure(self: *Lines, buffer: *const editor.Buffer, line: usize) LineState {
        if (self.syntax == .plain) return .code;
        const want = @min(line, self.count - 1);
        while (self.clean <= want) {
            const i = self.clean - 1;
            const text = buffer.lineSlice(i);
            self.lexed += text.len;
            var t = tokens(text, self.starts[i]);
            while (t.next()) |_| {}
            const end = t.endState();
            if (self.changed_to) |ct| if (i + 1 > ct and self.starts[i + 1] == end) {
                self.clean = self.count;
                break;
            };
            self.starts[i + 1] = end;
            self.clean += 1;
        }
        if (self.clean == self.count) self.changed_to = null;
        return self.starts[want];
    }
};

// ------------------------------------------------------------------ tests

const testing = std.testing;

fn fixture(e: *editor.Editor, lines: *Lines, text: []const u8) !void {
    try e.load(text);
    _ = lines.sync(&e.buffer, .msh);
}

/// What a fresh walk from the top says, for comparing with the cache.
fn truth(buffer: *const editor.Buffer, out: []LineState) void {
    var state: LineState = .code;
    for (0..buffer.lineCount()) |i| {
        out[i] = state;
        var t = tokens(buffer.lineSlice(i), state);
        while (t.next()) |_| {}
        state = t.endState();
    }
}

fn expectAgrees(e: *editor.Editor, lines: *Lines) !void {
    _ = lines.sync(&e.buffer, .msh);
    var want: [64]LineState = undefined;
    truth(&e.buffer, &want);
    for (0..e.buffer.lineCount()) |i| try testing.expectEqual(want[i], lines.ensure(&e.buffer, i));
}

test "names choose the syntax; an unknown syntax name is an error" {
    try testing.expectEqual(Syntax.msh, forName("boot/conf/units/gui-medit.msh"));
    try testing.expectEqual(Syntax.msh, forName("hello.msh"));
    try testing.expectEqual(Syntax.plain, forName(".msh"));
    try testing.expectEqual(Syntax.plain, forName("notes.txt"));
    try testing.expectEqual(Syntax.plain, forName("msh"));
    try testing.expectEqual(Syntax.plain, forName(""));
    try testing.expectEqual(Syntax.msh, try Syntax.parse("msh"));
    try testing.expectError(error.UnknownSyntax, Syntax.parse("zig"));
}

test "every class has an ink, and plain text is the body ink" {
    const p = palette.resolve(.dark, .normal, .default);
    try testing.expectEqual(p.text, ink(&p, .plain));
    try testing.expect(ink(&p, .comment) != p.text and ink(&p, .string) != p.text);
    for (std.enums.values(Class)) |c| _ = ink(&p, c);
}

test "the cache follows edits: opening, closing and moving a string" {
    var e = try editor.Editor.init(testing.allocator);
    defer e.deinit();
    var lines: Lines = .{};
    try fixture(&e, &lines, "echo a\necho b\necho c\necho d\necho e");
    try expectAgrees(&e, &lines);
    // A quote on line 1 puts every line after it inside a string...
    e.setCursor(.{ .line = 1, .col = 5 }, false);
    e.auto_pairs = false;
    try e.typed("\"");
    try expectAgrees(&e, &lines);
    try testing.expectEqual(LineState.string, lines.ensure(&e.buffer, 4));
    // ...and its closing quote two lines down takes the rest back out.
    e.setCursor(.{ .line = 3, .col = 0 }, false);
    try e.typed("\"");
    try expectAgrees(&e, &lines);
    try testing.expectEqual(LineState.string, lines.ensure(&e.buffer, 3));
    try testing.expectEqual(LineState.code, lines.ensure(&e.buffer, 4));
    // Lines inserted and deleted across the open string shift the starts.
    e.setCursor(.{ .line = 2, .col = 0 }, false);
    try e.insert("x\ny\nz\n");
    try expectAgrees(&e, &lines);
    try e.deleteLines();
    try expectAgrees(&e, &lines);
    e.selectAll();
    try e.backspace();
    try expectAgrees(&e, &lines);
    try testing.expectEqual(@as(usize, 1), lines.count);
    // Undo replays the splices through the same log.
    _ = try e.undo();
    try expectAgrees(&e, &lines);
    _ = try e.undo();
    _ = try e.undo();
    try expectAgrees(&e, &lines);
    // A load moves the epoch and the cache starts over.
    try e.load("\"\na\n\"\nb");
    try expectAgrees(&e, &lines);
    try testing.expectEqual(LineState.string, lines.ensure(&e.buffer, 1));
}

test "the cache walks only as far as it is asked, and an edit inside one line stops at once" {
    var e = try editor.Editor.init(testing.allocator);
    defer e.deinit();
    var lines: Lines = .{};
    try fixture(&e, &lines, "a\nb\nc\nd\ne\nf\ng\nh");
    _ = lines.ensure(&e.buffer, 2);
    try testing.expectEqual(@as(usize, 3), lines.clean);
    try testing.expectEqual(@as(u64, 2), lines.lexed);
    _ = lines.ensure(&e.buffer, 7);
    try testing.expectEqual(@as(u64, 7), lines.lexed);
    try testing.expectEqual(@as(?usize, null), lines.changed_to);
    // A word typed on line 3 re-reads line 3 only: line 4's start is
    // what it was, so the rest stands.
    e.setCursor(.{ .line = 3, .col = 1 }, false);
    try e.typed("x");
    _ = lines.sync(&e.buffer, .msh);
    try testing.expectEqual(@as(usize, 4), lines.clean);
    _ = lines.ensure(&e.buffer, 7);
    try testing.expectEqual(@as(u64, 7 + 2), lines.lexed);
    try testing.expectEqual(@as(usize, 8), lines.clean);
    try expectAgrees(&e, &lines);
    // A syntax change starts over, and plain needs no walking at all.
    _ = lines.sync(&e.buffer, .plain);
    try testing.expectEqual(LineState.code, lines.ensure(&e.buffer, 7));
    try testing.expectEqual(Syntax.plain, lines.syntax);
}

test "typing in a few-thousand-line file costs lines, not the document" {
    const gpa = testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    const line_count = 5000;
    for (0..line_count) |i| try src.print(gpa, "let v{d} = $x + {d} | where size > 4kb # {d}\n", .{ i, i, i });
    var e = try editor.Editor.init(gpa);
    defer e.deinit();
    var lines: Lines = .{};
    try fixture(&e, &lines, src.items);
    const rows = 40;
    const bottom = 3000 + rows - 1; // the view: lines 3000..3039
    const view_bytes = 31 * 64; // lines 3009..3039, each under 64 bytes
    // The first look at line 3000 walks down to the view once.
    _ = lines.ensure(&e.buffer, bottom);
    try testing.expect(lines.lexed < src.items.len * 2 / 3);
    // Until the walk has reached the end once, the starts below the view
    // are unknown, so a keystroke re-reads from its line to the view's
    // bottom: bounded by the view, not the document.
    e.setCursor(.{ .line = 3010, .col = 4 }, false);
    const keystroke = struct {
        fn cost(ed: *editor.Editor, ls: *Lines, text: []const u8, last: usize) !u64 {
            const before = ls.lexed;
            if (text.len == 0) try ed.backspace() else try ed.typed(text);
            _ = ls.sync(&ed.buffer, .msh);
            _ = ls.ensure(&ed.buffer, last);
            return ls.lexed - before;
        }
    }.cost;
    try testing.expect(try keystroke(&e, &lines, "a", bottom) <= view_bytes);
    // Once the end has been seen (scrolled to, or walked), an ordinary
    // keystroke re-reads its own line and nothing else.
    _ = lines.ensure(&e.buffer, e.buffer.lineCount() - 1);
    var worst: u64 = 0;
    for ("bcdefghij") |ch| worst = @max(worst, try keystroke(&e, &lines, &.{ch}, bottom));
    try testing.expect(worst <= e.buffer.lineSlice(3010).len);
    // A quote that turns the rest of the document into a string costs
    // the lines down to the bottom of the view, not to the end of the
    // file; taking it back out costs the same.
    e.auto_pairs = false;
    try testing.expect(try keystroke(&e, &lines, "\"", bottom) <= view_bytes);
    try testing.expectEqual(LineState.string, lines.ensure(&e.buffer, bottom));
    try testing.expect(try keystroke(&e, &lines, "", bottom) <= view_bytes);
    try testing.expectEqual(LineState.code, lines.ensure(&e.buffer, bottom));
    // And the whole file is still right afterwards.
    var want: [line_count + 1]LineState = undefined;
    truth(&e.buffer, &want);
    for (0..e.buffer.lineCount()) |i| try testing.expectEqual(want[i], lines.ensure(&e.buffer, i));
}

test "a list's lines after the first start inside it, and draw as items" {
    var e = try editor.Editor.init(testing.allocator);
    defer e.deinit();
    var lines: Lines = .{};
    try fixture(&e, &lines, "let xs = [\n  one\n  two\n]\necho x");
    try expectAgrees(&e, &lines);
    try testing.expect(lines.ensure(&e.buffer, 1).inList());
    var t = tokens(e.buffer.lineSlice(1), lines.ensure(&e.buffer, 1));
    try testing.expectEqual(Class.plain, t.next().?.class);
    try testing.expect(lines.ensure(&e.buffer, 4).top());
    // Closing the list early takes the lines after it back out, and the
    // cache's early stop compares depths as well as strings.
    e.setCursor(.{ .line = 1, .col = 5 }, false);
    e.auto_pairs = false;
    try e.typed("]");
    try expectAgrees(&e, &lines);
    try testing.expect(lines.ensure(&e.buffer, 2).top());
    const before = lines.edits;
    _ = lines.sync(&e.buffer, .msh);
    try testing.expectEqual(before, lines.edits); // nothing typed, nothing moved
}
