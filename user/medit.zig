//! Moss-native medit. The editing model is pure Zig; the picker alone holds a filesystem view.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const ml = @import("mosslib");
const core = ml.editor;
const usys = @import("usys.zig");
const wf = @import("windowframe.zig");
const ui = @import("widgets.zig");
const boot = @import("boot.zig");
const clip = @import("clipboard.zig");
const checker = @import("checker.zig");
const document = @import("document.zig");
const Document = document.Client;
const strip = @import("tabstrip.zig");
const k = shared.keyboard;
const mono: u64 = @intFromEnum(shared.FontRole.mono);
comptime {
    if (!builtin.is_test) asm (usys.imageHeader("medit"));
}
pub const panic = std.debug.FullPanic(uPanic);
fn uPanic(msg: []const u8, _: ?usize) noreturn {
    _ = usys.warn(log_h, msg);
    usys.exit(255);
}
var log_h: u64 = 0;
var authority: u64 = 0;
var receiver: u64 = 0;
var test_mode = false;
/// The editor's heap: 8 MB of 64-byte chunks, reserved (`usys.reserved`;
/// DESIGN, "Committed memory") and committed as the documents grow into
/// it, so an editor with a short file open holds what that needs, not
/// the 8 MB it was charged at spawn until 2026-12-21. A refused commit
/// is an allocation's out of memory, which every edit already handles
/// ("Not enough memory").
const EditPool = ml.pool.Grown(64, 131072);
var pool_mem: [EditPool.bytes]u8 align(4096) linksection(usys.reserved) = undefined;
var pool_bits: [ml.commit.Region.bitsFor(EditPool.bytes)]u64 = undefined;
var pool_reg: ml.commit.Region = undefined;
var pool: EditPool = .{};
fn palloc() std.mem.Allocator {
    if (pool.region == null) {
        pool_reg = ml.commit.Region.init(&pool_mem, &pool_bits, if (builtin.is_test) &ml.commit.host.ops else &usys.commit_ops);
        pool_reg.step = 64 << 10;
        pool.region = &pool_reg;
    }
    return pool.allocator();
}
/// One undo/redo budget for every tab: a dozen documents share the
/// history a single one used to have, and the oldest step anywhere
/// goes first, not the active tab's.
var history_budget: core.Budget = .{};
const Tab = struct {
    ed: core.Editor,
    doc: ?Document = null,
    top: usize = 0,
    left: usize = 0,
    needs_reveal: bool = true,
    finding: bool = false,
    query: ml.ui.text.Editor = .{},
    /// The replace field under the find field, and which of the two has
    /// the keyboard.
    replacing: bool = false,
    with: ml.ui.text.Editor = .{},
    in_with: bool = false,
    message: [180]u8 = undefined,
    message_len: usize = 0,
    untitled: [32]u8 = undefined,
    untitled_len: usize = 0,
    initial_placeholder: bool = false,
    /// Syntax colouring's line starts, kept from the buffer's change log
    /// (lib/syntax.zig): paint only, never the text.
    lines: ml.syntax.Lines = .{},
    /// What the last check of an msh document found (lib/diag.zig),
    /// moved by the same change log until the next check replaces it.
    marks: ml.diag.Marks = .{},
    /// `lines.edits` when the text was last checked (null: never), the
    /// last value seen, and when it was seen to move: a check waits for
    /// a pause in typing (`pause_ms`), never a keystroke.
    checked_edits: ?u64 = null,
    seen_edits: u64 = 0,
    edits_at: u64 = 0,
    fn title(self: *const Tab) []const u8 {
        if (self.doc) |*d| {
            const path = d.title();
            if (path.len > 0) return if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        }
        return self.untitled[0..self.untitled_len];
    }
};
var tabs: std.ArrayList(*Tab) = .empty;
var tab_items: std.ArrayList(strip.Item) = .empty;
var active: *Tab = undefined;
var active_index: usize = 0;
var next_untitled: usize = 1;
var tab_state: strip.State = .{};
var tab_rect: ui.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var close_cursor: usize = 0;
var tab_close_pressed: ?usize = null;
var running = true;
var hidden = false;
var cell: usize = 10;
var line_h: usize = 24;
var area: ui.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var gutter: usize = 50;
var find_rect: ui.Rect = undefined;
var with_rect: ui.Rect = undefined;
/// Clicks at one place inside the double-click window: two select the
/// word, three the line.
var click_run: usize = 0;
const Pending = enum { none, close_tab, close_window };
const Action = enum { new, open, close_tab, close_window };
var pending: Pending = .none;
var confirm_focus: usize = 2;
var confirm_buttons: [3]ui.Rect = undefined;
var drag_select = false;
var confirm_pressed: ?usize = null;
var last_click: u64 = 0; // ms; the toolkit's double-click window
var click_pos: core.Pos = .{ .line = 0, .col = 0 };
fn log(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    if (builtin.is_test) return;
    var b: [400]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&b, fmt, args) catch return);
}

/// The same line, said whatever the level: something failed or was refused.
fn warn(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) return;
    var b: [400]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&b, fmt, args) catch return);
}
fn status(text: []const u8) void {
    active.message_len = @min(text.len, active.message.len);
    @memcpy(active.message[0..active.message_len], text[0..active.message_len]);
}
fn failed(err: anyerror) void {
    status(switch (err) {
        error.OutOfMemory => "Not enough memory. If an edit was left half done, Undo takes it back.",
        error.FileNotFound => "The selected file was not found. Your document is unchanged.",
        error.InvalidPath => "Choose a valid file name within the selected folder.",
        error.NotFile => "Choose a regular text file.",
        error.DocumentBusy => "The document picker is busy. Please try again.",
        error.ReadOnly => "This document is read-only. Use Save As to make a copy.",
        error.FileTooLarge, error.TooManyLines => "Document limit: 256 KiB or 8192 lines.",
        error.InvalidUtf8, error.BinaryFile, error.NotText => "This file is not supported UTF-8 text.",
        error.DiskFull => "The disk is full. Your edits are still here.",
        error.SaveUncertain => "Save could not be confirmed. Your edits remain unsaved.",
        else => "The document service is unavailable. Your edits are still here.",
    });
    warn("editor: error {s}", .{@errorName(err)});
}
fn rows() usize {
    return @max(1, area.h / line_h);
}
fn cols() usize {
    return @max(1, (area.w -| gutter -| 12) / cell);
}
// Display columns are the editing model's (lib/editor.zig): one arithmetic
// for the caret, the footer, the click-to-position and the renderer.
const visualCol = core.Editor.visualCol;
const byteCol = core.Editor.byteCol;
fn reveal() void {
    const r = rows();
    if (active.ed.cursor.line < active.top) active.top = active.ed.cursor.line;
    if (active.ed.cursor.line >= active.top + r) active.top = active.ed.cursor.line - r + 1;
    const c = visualCol(active.ed.buffer.lineSlice(active.ed.cursor.line), active.ed.cursor.col);
    if (c < active.left) active.left = c;
    if (c >= active.left + cols()) active.left = c - cols() + 1;
}
/// The text inks one frame drew, outside the selection: the drill's
/// proof that a `.msh` document is coloured and a `.txt` is not.
var frame_inks: [12]u32 = undefined;
var frame_ink_count: usize = 0;
var logged_inks: struct { tab: ?*Tab, syntax: ml.syntax.Syntax, count: usize } = .{ .tab = null, .syntax = .plain, .count = 0 };
fn noteInk(ink: u32) void {
    for (frame_inks[0..frame_ink_count]) |seen| if (seen == ink) return;
    if (frame_ink_count < frame_inks.len) {
        frame_inks[frame_ink_count] = ink;
        frame_ink_count += 1;
    }
}
/// A selected run is primary_ink on primary whatever its syntax: the
/// selection reads the same over any colour.
fn drawRun(x: usize, y: usize, text: []const u8, selected: bool, width: usize, ink: u32) void {
    const bg = if (selected) wf.pal.primary else wf.pal.bg;
    if (selected) wf.fillRect(x, y, width, line_h, bg) else noteInk(ink);
    wf.drawStr(x, y, mono, text, if (selected) wf.pal.primary_ink else ink, bg);
}
/// One cluster in its cells (`cellStep`'s width), fitted there by the
/// frame (`drawStrFit`). A malformed byte the file holds is shown as
/// U+FFFD and a control as its Control Pictures sign; both stay in the
/// text as they were, and are saved so.
fn drawCluster(x: usize, y: usize, text: []const u8, selected: bool, width: usize, ink: u32) void {
    const bg = if (selected) wf.pal.primary else wf.pal.bg;
    if (selected) wf.fillRect(x, y, width, line_h, bg);
    var sign: [4]u8 = undefined;
    const d = ml.grapheme.decode(text, 0);
    const glyph: []const u8 = if (d.cp == 0xfffd and d.len == 1)
        "\u{fffd}"
    else if (text.len == 1 and text[0] < 0x20)
        sign[0 .. std.unicode.utf8Encode(0x2400 + @as(u21, text[0]), &sign) catch 0]
    else
        text;
    wf.drawStrFit(x, y, width, mono, glyph, if (selected) wf.pal.primary_ink else ink, bg);
}
fn drawLine(index: usize, y: usize) void {
    const s = active.ed.buffer.lineSlice(index);
    var b: [4096]u8 = undefined;
    var n: usize = 0;
    var run_start: usize = 0;
    var col: usize = 0;
    var selected = false;
    var ink: u32 = wf.pal.text;
    var started = false;
    const selection = active.ed.selection();
    // The line's tokens, walked alongside its bytes: the span that
    // covers byte `i`, if any, gives its colour.
    const coloured = active.lines.syntax != .plain;
    var tokens = ml.syntax.tokens(s, if (coloured) active.lines.ensure(&active.ed.buffer, index) else .code);
    var span: ?ml.syntax.Span = if (coloured) tokens.next() else null;
    var i: usize = 0;
    while (i < s.len) {
        const step = core.Editor.cellStep(s, i, col);
        const end = step.next;
        const nc = step.col;
        if (col >= active.left + cols()) break;
        while (span) |sp| {
            if (sp.end > i) break;
            span = tokens.next();
        }
        if (col >= active.left and nc <= active.left + cols()) {
            const yes = if (selection) |r| !core.Pos.lessThan(.{ .line = index, .col = i }, r.start) and core.Pos.lessThan(.{ .line = index, .col = i }, r.end) else false;
            const class: ml.syntax.Class = if (span) |sp| (if (sp.start <= i) sp.class else .plain) else .plain;
            const want = ml.syntax.ink(&wf.pal, class);
            // A cluster beyond ASCII is drawn alone, fitted to its own
            // cells: its glyph may come from a fallback face whose advance
            // is not the mono cell's, and the caret, the selection and
            // the next character are placed by cells.
            if (end - i > 1 or s[i] >= 0x80 or (s[i] < 0x20 and s[i] != '\t')) {
                if (started) {
                    drawRun(area.x + gutter + (run_start - active.left) * cell, y, b[0..n], selected, (col - run_start) * cell, ink);
                    n = 0;
                    started = false;
                }
                if (!yes) noteInk(want);
                drawCluster(area.x + gutter + (col - active.left) * cell, y, s[i..end], yes, (nc - col) * cell, want);
                col = nc;
                i = end;
                continue;
            }
            if (started and (yes != selected or (!yes and want != ink))) {
                drawRun(area.x + gutter + (run_start - active.left) * cell, y, b[0..n], selected, (col - run_start) * cell, ink);
                n = 0;
                started = false;
            }
            if (!started) {
                run_start = col;
                selected = yes;
                ink = want;
                started = true;
            }
            if (s[i] == '\t') {
                const spaces = nc - col;
                if (n + spaces > b.len) break;
                @memset(b[n..][0..spaces], ' ');
                n += spaces;
            } else {
                if (n + end - i > b.len) break;
                @memcpy(b[n..][0 .. end - i], s[i..end]);
                n += end - i;
            }
        }
        col = nc;
        i = end;
    }
    if (started) drawRun(area.x + gutter + (run_start - active.left) * cell, y, b[0..n], selected, (col - run_start) * cell, ink);
    if (selection) |r| if (index >= r.start.line and index < r.end.line and col >= active.left and col < active.left + cols()) {
        wf.fillRect(area.x + gutter + (col - active.left) * cell, y, cell, line_h, wf.pal.primary);
    };
}

// ------------------------------------------------------------ diagnostics

/// How long the text must stand still before it is checked: a pause in
/// typing, one or two of the window's 250 ms ticks.
const pause_ms = 400;
/// The gutter's room for a problem's mark, left of the line numbers.
fn markRoom() usize {
    return if (diagnosing()) line_h / 2 + 10 else 0;
}
/// Problems are looked for in an msh document (by its name, as the
/// colouring goes); without a checker the Editor says so once (`runCheck`).
fn diagnosing() bool {
    return active.lines.syntax == .msh;
}
/// What the checker is to read the tab's text as: a unit file when the
/// document's path (as the broker reports it, relative to the home) is in
/// a unit folder (`conf/units/`, `conf/sessiongui/` ...), the rule the
/// lint goes by; msh otherwise. The checker is told, never left to guess.
fn languageOf(tab: *const Tab) shared.check.Language {
    const d = tab.doc orelse return .msh;
    const path = d.title();
    if (!shared.units.isUnitPath(path)) return .msh;
    return if (shared.units.isSessionPath(path)) .session_unit else .unit;
}
fn diagInk(sev: ml.diag.Severity) u32 {
    return if (sev == .err) wf.pal.diag_err else wf.pal.diag_warn;
}
/// A problem's mark in the gutter: filled for an error, a ring for a
/// warning, so the shape says which as well as the colour.
fn drawMark(y: usize, sev: ml.diag.Severity) void {
    const d = @max(6, line_h * 2 / 5);
    const x = area.x + 6;
    const top = y + (line_h -| d) / 2;
    wf.fillRoundRect(x, top, d, d, d / 2, diagInk(sev));
    if (sev == .warn) {
        const t = @max(2, d / 4);
        wf.fillRoundRect(x + t, top + t, d - 2 * t, d - 2 * t, (d - 2 * t) / 2, wf.pal.surface);
    }
}
/// Underlines drawn in the last frame, for the drill's log line.
var frame_underlines: usize = 0;
var logged_underlines: struct { tab: ?*Tab, count: usize } = .{ .tab = null, .count = 0 };
/// The underline under a problem's bytes on line `index`: solid for an
/// error, dashed for a warning. A problem at a line's end (or the
/// text's) is one cell wide there.
fn drawUnderlines(index: usize, y: usize) void {
    const s = active.ed.buffer.lineSlice(index);
    const thick: usize = wf.pal.border_w + 1;
    for (active.marks.slice()) |*m| {
        if (m.line != index) continue;
        const b0 = @min(m.col, s.len);
        const b1 = @min(@max(m.end, m.col), s.len);
        const c0 = visualCol(s, b0);
        const c1 = @max(c0 + 1, visualCol(s, b1));
        if (c1 <= active.left or c0 >= active.left + cols()) continue;
        const v0 = @max(c0, active.left) - active.left;
        const v1 = @min(c1, active.left + cols()) - active.left;
        const x = area.x + gutter + v0 * cell;
        const w = (v1 - v0) * cell;
        const yy = y + line_h -| thick;
        if (m.severity == .err) {
            wf.fillRect(x, yy, w, thick, diagInk(m.severity));
        } else {
            const dash = @max(2, cell / 2);
            var at: usize = 0;
            while (at < w) : (at += dash * 2) wf.fillRect(x + at, yy, @min(dash, w - at), thick, diagInk(m.severity));
        }
        frame_underlines += 1;
    }
}
/// Said once when checking cannot happen, so a missing diagnostic is
/// never taken for a sound document.
var told_unavailable = false;
fn checkDue() bool {
    if (!diagnosing() or active.checked_edits == active.seen_edits) return false;
    return usys.nowMs() -| active.edits_at >= pause_ms;
}
/// The check that is out: which tab, at which edit. An answer for any
/// other is dropped (the text moved on; the next pause checks again).
var check_req: ?struct { seq: u64, tab: *Tab, edits: u64 } = null;
/// The checker's domain ended and has not answered since: said once.
var checker_down = false;
/// The checker has been slow to answer: said once per request.
var told_slow = false;
fn tabAlive(tab: *Tab) bool {
    for (tabs.items) |t| if (t == tab) return true;
    return false;
}
/// Hand a copy of the text to the checker. The text never leaves this
/// domain any other way, and nothing is parsed here: whatever the
/// parser meets, a fault ends the checker's domain, not this one, which
/// holds the unsaved edits. The call is the checker worker's; this
/// returns at once, and the answer is picked up by `serviceChecker`.
fn runCheck() void {
    const tab = active;
    tab.marks.follow(tab.lines.sync(&tab.ed.buffer, ml.syntax.forName(tab.title())));
    tab.seen_edits = tab.lines.edits;
    if (!checker.available()) {
        tab.checked_edits = tab.lines.edits;
        tab.marks.clear();
        if (!told_unavailable) {
            told_unavailable = true;
            status("This Editor has no msh checker: problems are not shown.");
            warn("editor: no msh checker; diagnostics off", .{});
        }
        return;
    }
    if (!checker.ready()) return; // one request at a time: asked again on a later turn
    const text = tab.ed.contentAlloc(palloc()) catch return;
    defer palloc().free(text);
    tab.checked_edits = tab.lines.edits;
    const seq = checker.submit(.check, languageOf(tab), text, 0) orelse {
        tab.marks.clear();
        status("This document is too large to check.");
        return;
    };
    check_req = .{ .seq = seq, .tab = tab, .edits = tab.lines.edits };
}
/// Said when the checker's domain ended: the edits are the Editor's and
/// are safe; a fresh checker is asked for at the next request.
fn checkerLost(what: []const u8) void {
    if (!checker_down) {
        var b: [180]u8 = undefined;
        status(std.fmt.bufPrint(&b, "{s} stopped: the msh checker ended. Your edits are safe; it is started again at the next request.", .{what}) catch "");
        warn("editor: the msh checker is gone; it is asked for again at the next request", .{});
    }
    checker_down = true;
}
fn checkerBack() void {
    if (!checker_down) return;
    checker_down = false;
    status("The msh checker is back: checking and completion again.");
    log("editor: the msh checker was started again", .{});
}
/// A check's answer: pin what it found to the lines.
fn checkAnswered(ans: *const checker.Answer) bool {
    const req = check_req orelse return false;
    if (ans.seq != req.seq) return false;
    check_req = null;
    if (!tabAlive(req.tab)) return false;
    const tab = req.tab;
    switch (ans.status) {
        .ok => {},
        .lost => {
            tab.marks.clear();
            checkerLost("Checking");
            return true;
        },
        .too_large, .out_of_memory => {
            tab.marks.clear();
            status("This document is too large to check.");
            return true;
        },
        .unavailable, .refused => {
            warn("editor: check refused: {s}", .{@tagName(ans.status)});
            return false;
        },
    }
    checkerBack();
    // The text moved on while the checker read it: its marks would land
    // on other bytes. The pause after the edit checks again.
    if (tab.lines.edits != req.edits) return false;
    tab.marks.clear();
    var loc: ml.diag.Locator = .{ .text = ans.text };
    // The checker is trusted with nothing: what it wrote is clamped to
    // the record, and a message that is not UTF-8 is not shown as text.
    for (ans.records) |*r| {
        const msg = r.msg[0..@min(r.len, r.msg.len)];
        _ = tab.marks.add(&loc, r.start, r.end, if (r.severity == 1) .warn else .err, if (std.unicode.utf8ValidateSlice(msg)) msg else "(the checker's message was not text)");
    }
    if (test_mode) {
        if (tab.marks.count == 0) {
            log("editor: problems 0 {s}", .{tab.title()});
        } else {
            const m = &tab.marks.slice()[0];
            log("editor: problems {d} first={d}:{d} {s}", .{ tab.marks.count, m.line + 1, m.col + 1, m.text() });
            const c = markCounts(&tab.marks);
            log("editor: marks errors={d} warnings={d} {s}", .{ c.errors, c.warnings, tab.title() });
            // Each of the first few, where it is (line:col-endcol, by byte).
            for (tab.marks.slice()[0..@min(tab.marks.count, 8)]) |*mk| {
                log("editor: mark {d}:{d}-{d} {s} {s}", .{ mk.line + 1, mk.col + 1, if (mk.end == std.math.maxInt(usize)) 0 else mk.end + 1, if (mk.severity == .err) "error" else "warning", mk.text() });
            }
        }
    }
    return true;
}

// ------------------------------------------------------------- completion

/// How long typing must stand still before completion is offered
/// unasked: long enough that a word typed straight through never sees
/// it, short enough to come while one is still deciding.
const still_ms = 300;
/// Rows of the popup shown at once.
const pop_rows = 8;
const Item = struct {
    label: [shared.check.label_bytes]u8 = undefined,
    label_len: u8 = 0,
    doc: [shared.check.doc_bytes]u8 = undefined,
    doc_len: u8 = 0,
    kind: ml.complete.Kind = .keyword,
    family: u8 = ml.complete.no_family,
};
/// The candidates of the last answer, copied out of the checker's
/// buffer (so the next request may have it), and the ones the word as
/// typed now still matches, in order (`complete.narrow`: bytes compared,
/// nothing parsed).
var items: [shared.check.max_candidates]Item = undefined;
var item_count: usize = 0;
var shown: [shared.check.max_candidates]ml.complete.Candidate = undefined;
var shown_count: usize = 0;
const Pop = struct {
    open: bool = false,
    tab: ?*Tab = null,
    /// Where the word starts: its line, and its byte column there.
    line: usize = 0,
    col: usize = 0,
    selected: usize = 0,
    top: usize = 0,
    explicit: bool = false,
    rect: ui.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    row_h: usize = 0,
    list_y: usize = 0,
};
var pop: Pop = .{};
/// The completion that is out (one at a time, the newest wanted).
var comp_req: ?struct { seq: u64, tab: *Tab, explicit: bool } = null;
/// When a completion request is to go (null: none wanted), and whether
/// it was asked for by key.
var complete_due: ?u64 = null;
var complete_explicit = false;
/// The drill's text scale (test mode only; `k.complete` while the popup
/// is open switches it between 1.0 and 1.5).
var test_scaled = false;

/// The byte offset of `p` in the text as `contentAlloc` makes it.
fn offsetOf(tab: *const Tab, p: core.Pos) usize {
    var off: usize = 0;
    for (0..p.line) |i| off += tab.ed.buffer.lineSlice(i).len + tab.ed.buffer.eolAt(i).bytes().len;
    return off + p.col;
}
fn completing() bool {
    return diagnosing() and checker.available();
}
fn closePop() void {
    if (pop.open) log("editor: completion closed", .{});
    pop.open = false;
    pop.tab = null;
}
/// What of the word is typed now, before the caret; null when the
/// caret has left it.
fn popPrefix() ?[]const u8 {
    if (pop.tab != active or active.ed.cursor.line != pop.line or active.ed.cursor.col < pop.col) return null;
    const s = active.ed.buffer.lineSlice(pop.line);
    if (pop.col > s.len or active.ed.cursor.col > s.len) return null;
    const p = s[pop.col..active.ed.cursor.col];
    for (p) |ch| if (!ml.complete.isWordByte(ch)) return null;
    return p;
}
/// Narrow the list to the word as typed now; close it when nothing is
/// left, or when what is left is only the word itself (unasked).
fn refilter() void {
    if (!pop.open) return;
    const prefix = popPrefix() orelse return closePop();
    for (items[0..item_count], 0..) |*it, i| shown[i] = .{ .label = it.label[0..it.label_len], .kind = it.kind, .family = it.family, .doc = it.doc[0..it.doc_len] };
    shown_count = ml.complete.narrow(shown[0..item_count], prefix).len;
    if (shown_count == 0) return closePop();
    if (!pop.explicit and shown_count == 1 and std.mem.eql(u8, shown[0].label, prefix)) return closePop();
    pop.selected = @min(pop.selected, shown_count - 1);
}
fn moveSelection(by: isize) void {
    if (shown_count == 0) return;
    const n: isize = @intCast(shown_count);
    pop.selected = @intCast(@mod(@as(isize, @intCast(pop.selected)) + by, n));
}
/// Would taking the selected candidate change anything? When it is the
/// word already typed, Enter and Tab are the document's again.
fn popWorth() bool {
    if (!pop.open or shown_count == 0) return false;
    const prefix = popPrefix() orelse return false;
    return !std.mem.eql(u8, shown[pop.selected].label, prefix);
}
/// Put the selected candidate in place of the word at the caret, as one
/// undo step.
fn acceptPop() void {
    if (!pop.open or shown_count == 0) return;
    const c = shown[pop.selected];
    const s = active.ed.buffer.lineSlice(pop.line);
    var end = active.ed.cursor.col;
    while (end < s.len and ml.complete.isWordByte(s[end])) end += 1;
    active.ed.breakGroup();
    active.ed.setCursor(.{ .line = pop.line, .col = pop.col }, false);
    if (end > pop.col) active.ed.setCursor(.{ .line = pop.line, .col = end }, true);
    if (!edit(active.ed.insert(c.label))) return closePop();
    active.ed.breakGroup();
    log("editor: completion accepted {s} {s}", .{ c.label, c.kind.word() });
    pop.open = false;
    pop.tab = null;
    complete_due = null;
    reveal();
}
/// Ask for completion: at once (`explicit`, by key) or once typing has
/// stood still.
fn wantCompletion(explicit: bool) void {
    if (!completing()) return;
    complete_explicit = explicit or complete_explicit;
    complete_due = usys.nowMs() + @as(u64, if (explicit) 0 else still_ms);
}
fn sendCompletion() void {
    const due = complete_due orelse return;
    if (usys.nowMs() < due or !checker.ready()) return;
    complete_due = null;
    if (!completing()) return;
    const text = active.ed.contentAlloc(palloc()) catch return;
    defer palloc().free(text);
    const seq = checker.submit(.complete, languageOf(active), text, offsetOf(active, active.ed.cursor)) orelse return;
    comp_req = .{ .seq = seq, .tab = active, .explicit = complete_explicit };
    complete_explicit = false;
}
/// The line and byte column of offset `at` in `text`, splitting lines
/// the way the buffer does (LF, CRLF, a lone CR).
fn posIn(text: []const u8, at: usize) core.Pos {
    var line: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < at and i < text.len) : (i += 1) {
        if (text[i] == '\n' or text[i] == '\r') {
            if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
            line += 1;
            start = i + 1;
        }
    }
    return .{ .line = line, .col = @min(at, text.len) -| start };
}
/// A label goes into the document if taken: it must be text, one line.
fn printable(s: []const u8) bool {
    if (s.len == 0 or !std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |ch| if (ch < 0x20 or ch == 0x7f) return false;
    return true;
}
fn completionAnswered(ans: *const checker.Answer) bool {
    const req = comp_req orelse return false;
    if (ans.seq != req.seq) return false;
    comp_req = null;
    if (req.tab != active) return false;
    switch (ans.status) {
        .ok => {},
        .lost => {
            closePop();
            checkerLost("Completion");
            return true;
        },
        else => return false,
    }
    checkerBack();
    // Where the word starts, in the text as it was sent; still the word
    // at the caret now, or the answer is for a place the caret has left.
    const at = posIn(ans.text, ans.start);
    const cur = active.ed.cursor;
    const line_ok = at.line == cur.line and at.line < active.ed.buffer.lineCount() and at.col <= cur.col;
    if (!line_ok) return false;
    item_count = 0;
    for (ans.candidates) |*c| {
        const label = c.label[0..@min(c.label_len, c.label.len)];
        const doc = c.doc[0..@min(c.doc_len, c.doc.len)];
        if (!printable(label)) continue;
        var it: Item = .{ .kind = std.enums.fromInt(ml.complete.Kind, c.kind) orelse continue, .family = c.family };
        @memcpy(it.label[0..label.len], label);
        it.label_len = @intCast(label.len);
        const d = if (std.unicode.utf8ValidateSlice(doc)) doc else "";
        @memcpy(it.doc[0..d.len], d);
        it.doc_len = @intCast(d.len);
        items[item_count] = it;
        item_count += 1;
    }
    const was_open = pop.open;
    pop = .{ .open = item_count > 0, .tab = active, .line = at.line, .col = at.col, .explicit = req.explicit };
    refilter();
    if (!pop.open) {
        if (req.explicit) status("Nothing to complete here.");
        if (was_open) log("editor: completion closed", .{});
        if (test_mode) log("editor: completion none context={d}", .{ans.context});
        return true;
    }
    if (test_mode) log("editor: completion open {d} first={s}:{s} prefix={s}", .{ shown_count, shown[0].label, shown[0].kind.word(), popPrefix() orelse "" });
    return true;
}
/// Each turn of the window's loop: take the checker's answer if it has
/// come, send what is due, and say when it is slow. True when something
/// on the screen changed.
fn serviceChecker() bool {
    var changed = false;
    if (checker.take()) |ans| {
        changed = switch (ans.kind) {
            .check => checkAnswered(ans),
            .complete => completionAnswered(ans),
        };
        checker.release();
        told_slow = false;
    }
    if (pending == .none and checker.ready()) {
        sendCompletion();
        if (checker.ready() and checkDue()) runCheck();
    }
    if (!told_slow and checker.outFor() > 4000) {
        told_slow = true;
        status("The msh checker is not answering. Checking and completion wait for it; your edits are safe.");
        warn("editor: the msh checker has not answered for 4 s", .{});
        changed = true;
    }
    // Answers and due requests are looked for on the window's tick: a
    // short one while something is out or due, the usual one otherwise.
    wf.tick_ms = if (checker.outFor() > 0 or complete_due != null) 40 else 250;
    return changed;
}
/// The keys the popup takes while it is open; every other key goes to
/// the document as ever. True when the key was the popup's.
fn popKey(ch: u8) bool {
    if (!pop.open) return false;
    switch (ch) {
        k.up, 16 => moveSelection(-1),
        k.down, 14 => moveSelection(1),
        0x1e => moveSelection(-pop_rows),
        0x1f => moveSelection(pop_rows),
        27 => {
            closePop();
            log("editor: completion dismissed", .{});
        },
        '\n', '\t' => {
            if (!popWorth()) {
                closePop();
                return false;
            }
            acceptPop();
        },
        k.complete => if (test_mode) {
            // The drill's way to see the popup at both text scales.
            test_scaled = !test_scaled;
            wf.applyUserLayer(if (test_scaled) "{ scale: 1.5 }" else "");
            log("editor: test scale {s}", .{if (test_scaled) "1.5" else "1.0"});
        },
        else => return false,
    }
    return true;
}
/// After a key reached the document: a name typed asks for completion
/// once typing stands still (or narrows the open list), a deletion
/// narrows it the other way (and asks again, for what it had dropped),
/// anything else closes it.
fn afterKey(ch: u8) void {
    if (pending != .none or active.finding or !completing()) return closePop();
    const naming = (ch < 128 and ml.complete.isWordByte(ch)) or ch == '$';
    if (naming) {
        if (pop.open) {
            refilter();
            if (!pop.open) wantCompletion(false);
        } else wantCompletion(false);
        return;
    }
    if (ch == 8 or ch == 127) {
        if (pop.open) {
            refilter();
            // The shorter word matches more than the list was cut to.
            if (pop.open) complete_due = usys.nowMs();
        }
        return;
    }
    if (ch == k.complete or ch == 0) return;
    closePop();
    complete_due = null;
}
/// The popup, at the caret: the matching names, the selected one's
/// line beneath them. In the window's own palette, sized by its fonts,
/// so it is the same at any text scale.
fn drawPop() void {
    if (!pop.open or pop.tab != active or shown_count == 0) return;
    const pad: usize = @max(6, line_h / 4);
    const row_h = wf.lineOf(wf.R_UI) + pad;
    const rows_shown = @min(shown_count, pop_rows);
    if (pop.selected < pop.top) pop.top = pop.selected;
    if (pop.selected >= pop.top + rows_shown) pop.top = pop.selected + 1 - rows_shown;
    pop.top = @min(pop.top, shown_count - rows_shown);
    // Widths: the longest name shown and its tag, and room for a line.
    var name_w: usize = 0;
    var tag_w: usize = 0;
    for (shown[pop.top .. pop.top + rows_shown]) |c| {
        name_w = @max(name_w, wf.strW(mono, c.label));
        tag_w = @max(tag_w, wf.strW(wf.R_UI, tagOf(c)));
    }
    const doc_h = wf.lineOf(wf.R_UI) + pad * 2;
    const min_w = cell * 40;
    const max_w = wf.win_w -| 16;
    const w = @min(max_w, @max(min_w, name_w + tag_w + pad * 6));
    const h = rows_shown * row_h + doc_h + pad * 2;
    const s = active.ed.buffer.lineSlice(pop.line);
    const col = visualCol(s, @min(pop.col, s.len));
    const caret_y = area.y + (pop.line -| active.top) * line_h;
    var x = area.x + gutter + (col -| active.left) * cell -| pad;
    if (x + w > wf.win_w -| 8) x = (wf.win_w -| 8) -| w;
    // Below the caret's line, or above it when there is no room.
    var y = caret_y + line_h + 2;
    if (y + h > area.y + area.h and caret_y > area.y + h) y = caret_y -| (h + 2);
    pop.rect = .{ .x = x, .y = y, .w = w, .h = h };
    pop.row_h = row_h;
    pop.list_y = y + pad;
    wf.panel(x, y, w, h, @max(6, pad), wf.pal.surface, wf.pal.border, wf.pal.border_w);
    for (shown[pop.top .. pop.top + rows_shown], 0..) |c, i| {
        const ry = y + pad + i * row_h;
        const selected = pop.top + i == pop.selected;
        const bg = if (selected) wf.pal.primary else wf.pal.surface;
        if (selected) wf.fillRoundRect(x + pad / 2, ry, w -| pad, row_h, @max(4, pad / 2), bg);
        const ty = ry + (row_h -| wf.lineOf(mono)) / 2;
        wf.drawStrTrunc(x + pad * 2, ty, mono, c.label, w -| (tag_w + pad * 6), if (selected) wf.pal.primary_ink else wf.pal.text, bg);
        const tag = tagOf(c);
        const uy = ry + (row_h -| wf.lineOf(wf.R_UI)) / 2;
        wf.drawStr(x + w -| (pad * 2 + wf.strW(wf.R_UI, tag)), uy, wf.R_UI, tag, if (selected) wf.pal.primary_ink else wf.pal.text_muted, bg);
    }
    if (test_mode and logged_pop_line != row_h) {
        logged_pop_line = row_h;
        pop_drawn = true;
    }
    // The selected candidate's line, under a rule.
    const dy = y + pad + rows_shown * row_h;
    wf.fillRect(x + pad, dy + pad / 2, w -| pad * 2, wf.pal.border_w, wf.pal.border);
    const doc = shown[pop.selected].doc;
    wf.drawStrTrunc(x + pad * 2, dy + pad, wf.R_UI, if (doc.len > 0) doc else shown[pop.selected].kind.word(), w -| pad * 4, wf.pal.text_muted, wf.pal.surface);
}
/// The drill's proof the popup was drawn at a text size: said once the
/// frame that drew it is committed, each time its row height changes.
var logged_pop_line: usize = 0;
var pop_drawn = false;
/// A candidate's tag: its kind, and for a command its family.
fn tagOf(c: ml.complete.Candidate) []const u8 {
    if (c.kind == .command and c.family < ml.complete.index.families.len) return ml.complete.index.families[c.family];
    return c.kind.word();
}
/// A press while the popup is open: on a row it takes that candidate;
/// anywhere else it closes the popup (and goes on to do what it does).
fn popPointer(x: usize, y: usize) bool {
    if (!pop.open) return false;
    if (!ui.contains(pop.rect, x, y)) {
        closePop();
        return false;
    }
    if (pop.row_h > 0 and y >= pop.list_y) {
        const row = (y - pop.list_y) / pop.row_h;
        if (pop.top + row < @min(shown_count, pop.top + pop_rows)) {
            pop.selected = pop.top + row;
            acceptPop();
        }
    }
    return true;
}
/// How many errors and warnings a tab's marks hold.
fn markCounts(marks: *const ml.diag.Marks) struct { errors: usize, warnings: usize } {
    var e: usize = 0;
    for (marks.slice()) |*m| {
        if (m.severity == .err) e += 1;
    }
    return .{ .errors = e, .warnings = marks.count - e };
}
/// F8 / Shift F8: the caret to the next or previous problem, error or
/// warning, said in the status line.
fn gotoProblem(forward: bool) void {
    if (!diagnosing()) return status("Problems are shown for msh documents.");
    if (!checker.available()) return status("This Editor has no msh checker: problems are not shown.");
    const marks = &active.marks;
    const i = marks.step(active.ed.cursor.line, active.ed.cursor.col, forward) orelse return status("No problems found.");
    const m = &marks.slice()[i];
    const line = @min(m.line, active.ed.buffer.lineCount() - 1);
    const s = active.ed.buffer.lineSlice(line);
    var col = @min(m.col, s.len);
    while (col > 0 and col < s.len and s[col] & 0xc0 == 0x80) col -= 1;
    active.ed.setCursor(.{ .line = line, .col = col }, false);
    reveal();
    var b: [200]u8 = undefined;
    const kind = if (m.severity == .err) "error" else "warning";
    status(std.fmt.bufPrint(&b, "Problem {d} of {d}, line {d} ({s}): {s}", .{ marks.ordinal(i), marks.count, line + 1, kind, m.text() }) catch "");
    log("editor: problem {d}/{d} line {d} {s}", .{ marks.ordinal(i), marks.count, line + 1, kind });
}
fn publishMenu() void {
    const menu = shared.menus;
    var enabled = menu.offered(.editor);
    if (pending != .none) {
        // The confirmation owns document state until explicitly resolved.
        enabled = 0;
    } else {
        const field = focusedField();
        const selected = if (field) |f| f.low() != f.high() else active.ed.selection() != null;
        const can_undo = if (field) |f| f.undo_len != 0 else active.ed.canUndo();
        const can_redo = if (field) |f| f.redo_len != 0 else active.ed.canRedo();
        if (!can_undo) enabled &= ~menu.bit(k.undo);
        if (!can_redo) enabled &= ~menu.bit(k.redo);
        // The line commands act on the document, not on a search field.
        if (field != null) enabled &= ~(menu.bit(k.toggle_comment) | menu.bit(k.move_line_up) | menu.bit(k.move_line_down) | menu.bit(k.duplicate_line) | menu.bit(k.delete_line));
        if (commentStyle() == null) enabled &= ~menu.bit(k.toggle_comment);
        if (!selected or clip.authority == 0) enabled &= ~(menu.bit(k.cut) | menu.bit(k.copy));
        if (clip.authority == 0) enabled &= ~menu.bit(k.paste);
        if (active.doc) |d| if (d.read_only) {
            enabled &= ~menu.bit(k.save_document);
        };
    }
    if (tabs.items.len < 2) enabled &= ~(menu.bit(k.next_tab) | menu.bit(k.previous_tab));
    wf.setMenuProfile(.editor, enabled);
}
/// The search field that has the keyboard, when the find bar is open.
fn focusedField() ?*ml.ui.text.Editor {
    if (!active.finding) return null;
    return if (active.replacing and active.in_with) &active.with else &active.query;
}
/// Comment syntax goes by the document's name; an unsaved one has none.
fn commentStyle() ?core.Comment {
    return core.commentFor(active.title());
}
fn logFrame() void {
    // `grab=` is a spot of the title row no tab takes (scanout): where a
    // host drags the window from or double-clicks it.
    const grab = wf.grabPoint();
    log("editor: frame x={d} y={d} w={d} h={d} title={d} maximized={} grab={d},{d}", .{ wf.win_x, wf.win_y, wf.win_w, wf.win_h, wf.title_h, wf.maximized, wf.win_x + grab[0], wf.win_y + grab[1] });
}
fn render() void {
    publishMenu();
    wf.clipReset();
    wf.fillAll(wf.pal.bg);
    // The documents' tabs sit in the window's header, beside the dots:
    // the title row is the tab row, so the window spends no row on
    // either. The window is still named "Editor" (its surface title, what
    // the top bar and the dock show); the selected tab names the document.
    const header = wf.drawChromeHeader("Editor") orelse unreachable; // never trusted
    cell = @max(1, wf.strW(mono, "M"));
    line_h = wf.lineOf(mono);
    const pad: usize = 16;
    const h = ui.height();
    var y = wf.title_h;
    const strip_h = @min(strip.height(), header.h);
    tab_rect = .{ .x = header.x, .y = (header.h - strip_h) / 2, .w = header.w, .h = strip_h };
    for (tabs.items, tab_items.items) |tab, *item| item.* = .{ .label = tab.title(), .dirty = tab.ed.dirty() };
    {
        // Not in front: the tabs wear the muted look the title did.
        const look = wf.beginHeaderLook();
        defer wf.endHeaderLook(look);
        strip.drawInHeader(tab_rect, tab_items.items, active_index, &tab_state);
    }
    const selected_document: ?*Document = if (active.doc) |*d| (if (d.name_len > 0) d else null) else null;
    // The tab already names the document. Only a parent path adds context.
    if (selected_document) |d| {
        if (std.mem.indexOfScalar(u8, d.title(), '/') != null) {
            wf.drawStrTrunc(pad, y, wf.R_UI, d.title(), wf.win_w -| pad * 2, wf.pal.text_muted, wf.pal.bg);
            y += wf.lineOf(wf.R_UI) + 12;
        }
    }
    if (active.finding) {
        find_rect = .{ .x = pad, .y = y, .w = wf.win_w -| pad * 2, .h = h };
        ui.input(find_rect, &active.query, !(active.replacing and active.in_with));
        if (active.query.len == 0) wf.drawStrTrunc(find_rect.x + 10, find_rect.y + (find_rect.h -| wf.lineOf(wf.R_UI)) / 2, wf.R_UI, "Find in document · Enter next · Shift Tab previous · Esc close", find_rect.w -| 20, wf.pal.text_muted, wf.pal.field_bg);
        y += h + 10;
        if (active.replacing) {
            with_rect = .{ .x = pad, .y = y, .w = wf.win_w -| pad * 2, .h = h };
            ui.input(with_rect, &active.with, active.in_with);
            if (active.with.len == 0) wf.drawStrTrunc(with_rect.x + 10, with_rect.y + (with_rect.h -| wf.lineOf(wf.R_UI)) / 2, wf.R_UI, "Replace with · Enter replaces and moves on · Cmd Enter all · Tab switches", with_rect.w -| 20, wf.pal.text_muted, wf.pal.field_bg);
            y += h + 10;
        }
    }
    const status_h = wf.lineOf(wf.R_UI) + 20;
    area = .{ .x = 0, .y = y, .w = wf.win_w, .h = wf.win_h -| status_h -| y };
    // Colour by the document's name, as the comment syntax goes: a
    // document saved under a `.msh` name is coloured from then on. The
    // same change log moves the problems' marks, and says when the text
    // last changed (a check waits for it to stand still).
    active.marks.follow(active.lines.sync(&active.ed.buffer, ml.syntax.forName(active.title())));
    if (active.lines.edits != active.seen_edits) {
        active.seen_edits = active.lines.edits;
        active.edits_at = usys.nowMs();
    }
    var number: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&number, "{d}", .{active.ed.buffer.lineCount()}) catch "1";
    gutter = wf.strW(mono, digits) + 24 + markRoom();
    if (active.needs_reveal) {
        reveal();
        active.needs_reveal = false;
    }
    active.top = @min(active.top, active.ed.buffer.lineCount() - 1);
    frame_ink_count = 0;
    frame_underlines = 0;
    wf.fillRect(area.x, area.y, gutter - 8, area.h, wf.pal.surface);
    wf.clip_x0 = area.x;
    wf.clip_y0 = area.y;
    wf.clip_x1 = area.x + area.w - 8;
    wf.clip_y1 = area.y + area.h;
    for (0..@min(rows(), active.ed.buffer.lineCount() - active.top)) |r| {
        const idx = active.top + r;
        const yy = area.y + r * line_h;
        const ns = std.fmt.bufPrint(&number, "{d}", .{idx + 1}) catch "";
        wf.drawStr(area.x + gutter - 16 - wf.strW(mono, ns), yy, mono, ns, wf.pal.text_muted, wf.pal.surface);
        drawLine(idx, yy);
        if (diagnosing()) {
            if (active.marks.onLine(idx)) |m| drawMark(yy, m.severity);
            drawUnderlines(idx, yy);
        }
    }
    if (wf.win_focused and !active.finding and pending == .none and active.ed.cursor.line >= active.top and active.ed.cursor.line < active.top + rows()) {
        const col = visualCol(active.ed.buffer.lineSlice(active.ed.cursor.line), active.ed.cursor.col);
        if (col >= active.left and col < active.left + cols()) wf.fillRect(area.x + gutter + (col - active.left) * cell, area.y + (active.ed.cursor.line - active.top) * line_h, 2, line_h, wf.pal.focus);
    }
    wf.clipReset();
    if (test_mode and (logged_inks.tab != active or logged_inks.syntax != active.lines.syntax or logged_inks.count != frame_ink_count)) {
        logged_inks = .{ .tab = active, .syntax = active.lines.syntax, .count = frame_ink_count };
        log("editor: ink syntax={s} colours={d} {s}", .{ @tagName(active.lines.syntax), frame_ink_count, active.title() });
    }
    if (test_mode and (logged_underlines.tab != active or logged_underlines.count != frame_underlines)) {
        logged_underlines = .{ .tab = active, .count = frame_underlines };
        log("editor: underlines {d} {s}", .{ frame_underlines, active.title() });
    }
    if (active.ed.buffer.lineCount() > rows() and area.h > 0) {
        const thumb = @max(16, area.h * rows() / active.ed.buffer.lineCount());
        const off = (area.h -| thumb) * active.top / @max(1, active.ed.buffer.lineCount() - 1);
        wf.fillRoundRect(area.x + area.w - 5, area.y + off, 4, thumb, 2, wf.pal.text_muted);
    }
    wf.fillRect(0, wf.win_h - status_h, wf.win_w, 1, wf.pal.border);
    var foot: [400]u8 = undefined;
    const read_only = if (selected_document) |d| d.read_only else false;
    // The caret line's problem comes first: what is wrong where you are.
    var said: [160]u8 = undefined;
    const here: []const u8 = if (!diagnosing()) "" else if (active.marks.onLine(active.ed.cursor.line)) |m|
        (std.fmt.bufPrint(&said, "{s}: {s}   ·   ", .{ if (m.severity == .err) "Error" else "Warning", m.text() }) catch "")
    else
        "";
    // Then how many of each the document has: F8 visits both.
    var with_counts: [240]u8 = undefined;
    const problem: []const u8 = if (!diagnosing() or active.marks.count == 0) here else blk: {
        const c = markCounts(&active.marks);
        var w: std.Io.Writer = .fixed(&with_counts);
        w.writeAll(here) catch {};
        if (c.errors > 0) w.print("{d} error{s}", .{ c.errors, if (c.errors == 1) "" else "s" }) catch {};
        if (c.errors > 0 and c.warnings > 0) w.writeAll(", ") catch {};
        if (c.warnings > 0) w.print("{d} warning{s}", .{ c.warnings, if (c.warnings == 1) "" else "s" }) catch {};
        w.writeAll("   ·   ") catch {};
        break :blk w.buffered();
    };
    // The cursor line's terminator is named when it is not LF: a file
    // that mixes them (HL7: CR between segments) shows which is which.
    const eol: []const u8 = switch (active.ed.buffer.eolAt(active.ed.cursor.line)) {
        .cr => "   ·   CR",
        .crlf => "   ·   CRLF",
        .lf, .none => "",
    };
    const text = if (active.message_len > 0) active.message[0..active.message_len] else std.fmt.bufPrint(&foot, "{s}{s}Ln {d}, Col {d}   ·   UTF-8{s}   ·   {d} lines", .{ problem, if (read_only) "Read-only · " else "", active.ed.cursor.line + 1, visualCol(active.ed.buffer.lineSlice(active.ed.cursor.line), active.ed.cursor.col) + 1, eol, active.ed.buffer.lineCount() }) catch "UTF-8";
    wf.drawStrTrunc(pad, wf.win_h - status_h + 10, wf.R_UI, text, wf.win_w -| pad * 2, wf.pal.text_muted, wf.pal.bg);
    if (pending == .none and !active.finding) drawPop();
    if (pending != .none) {
        const mw = @min(wf.win_w -| 32, @as(usize, 620));
        const mh = wf.lineOf(wf.R_UI) * 3 + h + 64;
        const mx = (wf.win_w - mw) / 2;
        const my = (wf.win_h -| mh) / 2;
        wf.panel(mx, my, mw, mh, 10, wf.pal.surface, wf.pal.border, 2);
        wf.drawStrTrunc(mx + 20, my + 20, wf.R_TITLE, "Save your changes?", mw - 40, wf.pal.title, wf.pal.surface);
        wf.drawStrTrunc(mx + 20, my + 24 + wf.lineOf(wf.R_TITLE), wf.R_UI, active.title(), mw - 40, wf.pal.text_muted, wf.pal.surface);
        const bw = (mw - 56) / 3;
        for ([_][]const u8{ "Save", "Discard", "Cancel" }, 0..) |label, i| {
            confirm_buttons[i] = .{ .x = mx + 20 + i * (bw + 8), .y = my + mh - h - 20, .w = bw, .h = h };
            ui.Button.draw(confirm_buttons[i], label, "", confirm_focus == i, i == 0, false);
        }
    }
    _ = wf.commitSurface();
    if (pop_drawn) {
        pop_drawn = false;
        log("editor: popup drawn row={d} line={d} at {d},{d} {d}x{d}", .{ pop.row_h, line_h, pop.rect.x, pop.rect.y, pop.rect.w, pop.rect.h });
    }
}
fn digest(bytes: []const u8) void {
    if (!test_mode) return;
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
    const hex = std.fmt.bytesToHex(sum, .lower);
    log("editor: digest {s}", .{hex});
}
fn save(as: bool) bool {
    const text = active.ed.contentAlloc(palloc()) catch |e| {
        failed(e);
        return false;
    };
    defer palloc().free(text);
    if (active.doc == null) active.doc = Document.init(authority) catch |e| {
        failed(e);
        return false;
    };
    if (!(active.doc.?.save(text, as) catch |e| {
        failed(e);
        return false;
    })) return false;
    active.ed.markSaved();
    status("Saved");
    log("editor: saved {s} bytes={d}", .{ active.doc.?.title(), text.len });
    return true;
}
fn activate(index: usize) void {
    if (index >= tabs.items.len) return;
    if (tabs.items.len > 0) active.ed.breakGroup();
    active_index = index;
    active = tabs.items[index];
    tab_state.reveal(index);
    drag_select = false;
    confirm_pressed = null;
    last_click = 0;
    click_run = 0;
    tab_close_pressed = null;
    pop.open = false;
    pop.tab = null;
    complete_due = null;
    log("editor: tab {d}/{d} {s}", .{ index + 1, tabs.items.len, active.title() });
}

/// Reserve a tab and its list capacity before requesting another document.
fn prepareTab() !*Tab {
    const gpa = palloc();
    const tab = try gpa.create(Tab);
    errdefer gpa.destroy(tab);
    tab.* = .{ .ed = try core.Editor.init(gpa) };
    errdefer tab.ed.deinit();
    tab.ed.attach(&history_budget);
    const name = try std.fmt.bufPrint(&tab.untitled, "Untitled {d}", .{next_untitled});
    tab.untitled_len = name.len;
    try tabs.ensureUnusedCapacity(gpa, 1);
    try tab_items.ensureUnusedCapacity(gpa, 1);
    return tab;
}
fn discardPrepared(tab: *Tab) void {
    tab.ed.deinit();
    palloc().destroy(tab);
}
fn publishTab(tab: *Tab, selected: ?Document) void {
    tab.doc = selected;
    const first = tabs.items.len == 0;
    tabs.appendAssumeCapacity(tab);
    tab_items.appendAssumeCapacity(.{ .label = tab.title(), .dirty = tab.ed.dirty() });
    next_untitled += 1;
    if (first) active = tab;
    activate(tabs.items.len - 1);
}
/// All allocations and text validation finish before a new tab is published.
/// `selected` transfers ownership only on success.
fn addTab(text: ?[]const u8, selected: ?Document) !void {
    const tab = try prepareTab();
    errdefer discardPrepared(tab);
    if (text) |bytes| try tab.ed.load(bytes);
    publishTab(tab, selected);
}

fn canReplaceInitial() bool {
    if (tabs.items.len != 1) return false;
    const tab = tabs.items[0];
    return tab.initial_placeholder and tab.doc == null and !tab.ed.dirty() and
        !tab.ed.canUndo() and !tab.ed.canRedo() and
        tab.ed.buffer.lineCount() == 1 and tab.ed.buffer.lineSlice(0).len == 0;
}

/// Consume both the reserved tab and offered authority on every outcome.
fn adoptSelected(tab: *Tab, selected: Document) void {
    var candidate = selected;
    var retained = false;
    defer if (!retained) {
        candidate.deinit();
        discardPrepared(tab);
    };
    const text = (candidate.load() catch |err| {
        failed(err);
        return;
    }) orelse return;
    tab.ed.load(text) catch |err| {
        failed(err);
        return;
    };
    if (canReplaceInitial()) {
        const old = tabs.items[0];
        tab.doc = candidate;
        tabs.items[0] = tab;
        tab_items.items[0] = .{ .label = tab.title(), .dirty = tab.ed.dirty() };
        if (old.doc) |*d| d.deinit();
        discardPrepared(old);
        active = tab;
        next_untitled += 1;
        activate(0);
    } else publishTab(tab, candidate);
    retained = true;
    log("editor: loaded {s} bytes={d}", .{ candidate.title(), text.len });
    digest(text);
    hidden = false;
    wf.setSurfaceVisible(true);
}
fn pollHandoff() bool {
    // Reserve UI/model capacity before removing anything from the broker queue.
    const tab = prepareTab() catch |err| {
        failed(err);
        return true;
    };
    const candidate = (Document.take(receiver) catch |err| {
        discardPrepared(tab);
        failed(err);
        return true;
    }) orelse {
        discardPrepared(tab);
        return false;
    };
    adoptSelected(tab, candidate);
    return true;
}

fn removeActive() void {
    const old = active;
    logged_inks.tab = null; // its address may come back as another tab's
    logged_underlines.tab = null;
    // An answer for it is never applied to a tab that reuses its memory.
    if (check_req) |r| if (r.tab == old) {
        check_req = null;
    };
    if (comp_req) |r| if (r.tab == old) {
        comp_req = null;
    };
    _ = tabs.orderedRemove(active_index);
    _ = tab_items.orderedRemove(active_index);
    if (old.doc) |*d| d.deinit();
    old.ed.deinit();
    palloc().destroy(old);
    if (tabs.items.len == 0) {
        running = false;
        return;
    }
    // The previous active pointer was freed; establish its replacement before
    // activate breaks the current typing group.
    active = tabs.items[@min(active_index, tabs.items.len - 1)];
    activate(@min(active_index, tabs.items.len - 1));
}

fn continueWindowClose() void {
    while (close_cursor < tabs.items.len) : (close_cursor += 1) {
        if (tabs.items[close_cursor].ed.dirty()) {
            activate(close_cursor);
            pending = .close_window;
            confirm_focus = 2;
            return;
        }
    }
    // All tabs remain alive until the entire close sequence is accepted. A
    // Cancel at any earlier prompt preserves even previously discarded tabs.
    pending = .none;
    running = false;
}

fn request(action: Action) void {
    active.initial_placeholder = false;
    active.ed.breakGroup();
    switch (action) {
        .new => addTab(null, null) catch |err| failed(err),
        .open => {
            var candidate = Document.init(authority) catch |err| {
                failed(err);
                return;
            };
            var retained = false;
            defer if (!retained) candidate.deinit();
            const text = (candidate.open() catch |err| {
                failed(err);
                return;
            }) orelse return;
            addTab(text, candidate) catch |err| {
                failed(err);
                return;
            };
            retained = true;
            log("editor: loaded {s} bytes={d}", .{ candidate.title(), text.len });
            digest(text);
        },
        .close_tab => {
            if (active.ed.dirty()) {
                pending = .close_tab;
                confirm_focus = 2;
            } else removeActive();
        },
        .close_window => {
            close_cursor = 0;
            continueWindowClose();
        },
    }
}
fn confirm(which: usize) void {
    if (which == 2) {
        pending = .none;
        close_cursor = 0;
        log("editor: close cancelled", .{});
        return;
    }
    if (which == 0 and !save(false)) return;
    const action = pending;
    pending = .none;
    if (which == 1) log("editor: discarded", .{});
    if (action == .close_window) {
        close_cursor += 1;
        continueWindowClose();
    } else if (action == .close_tab) removeActive();
}
fn findNext(back: bool) void {
    if (active.query.len == 0) return;
    const query = active.query.buf[0..active.query.len];
    if (active.ed.find(query, back) catch |e| {
        failed(e);
        return;
    }) {
        matchStatus(query);
        reveal();
    } else status("No matches");
}
fn matchStatus(query: []const u8) void {
    var b: [48]u8 = undefined;
    const n = active.ed.countMatches(query);
    status(std.fmt.bufPrint(&b, "{d} match{s}", .{ n, if (n == 1) "" else "es" }) catch "");
}
/// Enter in the replace field: replace the selected match and select the
/// next (the first press only selects one, so what will change is seen).
fn replaceOne() void {
    const query = active.query.buf[0..active.query.len];
    if (query.len == 0) return;
    const did = active.ed.replaceNext(query, active.with.buf[0..active.with.len]) catch |e| {
        failed(e);
        return;
    };
    if (active.ed.selection() == null) status(if (did) "Replaced the last match" else "No matches") else matchStatus(query);
    reveal();
}
fn replaceEvery() void {
    const query = active.query.buf[0..active.query.len];
    if (query.len == 0) return;
    const n = active.ed.replaceAll(query, active.with.buf[0..active.with.len]) catch |e| {
        failed(e);
        return;
    };
    var b: [48]u8 = undefined;
    status(std.fmt.bufPrint(&b, "Replaced {d} occurrence{s}", .{ n, if (n == 1) "" else "s" }) catch "");
    log("editor: replaced {d}", .{n});
    reveal();
}
/// Open the find bar, seeded with a selection that sits on one line.
fn openFind(replacing: bool) void {
    if (!active.finding) {
        active.query = .{};
        if (active.ed.selection()) |r| if (r.start.line == r.end.line and r.end.col - r.start.col <= 128) {
            active.query.paste(active.ed.buffer.lineSlice(r.start.line)[r.start.col..r.end.col]);
        };
    }
    active.finding = true;
    active.replacing = active.replacing or replacing;
    active.in_with = false;
}
/// One of the editing model's commands, with the footer told of a refusal.
fn edit(result: anyerror!void) bool {
    result catch |e| {
        failed(e);
        return false;
    };
    return true;
}
/// A key: the completion popup's if it is open and the key is one of
/// its own, else the document's (and then the popup follows the word).
/// The character the key being handled types (0 for none): `ch` is its
/// legacy byte, 0 for a character beyond ASCII.
var key_cp: u21 = 0;
fn key(ch: u8) void {
    if (pending == .none and !active.finding and ch != shared.menus.minimize) {
        if (popKey(ch)) return;
        if (ch == k.complete) {
            if (!diagnosing()) {
                status("Completion is offered in msh documents.");
            } else if (!checker.available()) {
                status("This Editor has no msh checker: completion is not offered.");
            } else wantCompletion(true);
            return;
        }
    }
    documentKey(ch);
    afterKey(ch);
}
fn documentKey(ch: u8) void {
    if (ch != 0) active.initial_placeholder = false;
    if (ch == shared.menus.minimize) {
        if (pending == .none) {
            wf.setSurfaceVisible(false);
            hidden = true;
        }
        return;
    }
    if (pending != .none) {
        if (ch == 27) confirm(2) else if (ch == '\t') {
            confirm_focus = (confirm_focus + 1) % 3;
        } else if (ch == k.back_tab) {
            confirm_focus = (confirm_focus + 2) % 3;
        } else if (ch == '\n') confirm(confirm_focus);
        return;
    }
    if (ch == k.next_tab or ch == k.previous_tab) {
        const count = tabs.items.len;
        activate(if (ch == k.next_tab) (active_index + 1) % count else (active_index + count - 1) % count);
        return;
    }
    if (ch == k.close_all) {
        request(.close_window);
        return;
    }
    if (ch == k.close_document) {
        request(.close_tab);
        return;
    }
    if (ch == k.new_document) {
        request(.new);
        return;
    }
    if (ch == k.open_document) {
        request(.open);
        return;
    }
    if (ch == k.save_document) {
        _ = save(false);
        return;
    }
    if (ch == k.save_as) {
        _ = save(true);
        return;
    }
    if (ch == k.find or ch == k.replace) {
        openFind(ch == k.replace);
        return;
    }
    if (ch == k.next_problem or ch == k.previous_problem) {
        active.finding = false;
        active.replacing = false;
        gotoProblem(ch == k.next_problem);
        return;
    }
    if (active.finding) {
        if (ch == 27) {
            active.finding = false;
            active.replacing = false;
        } else if (ch == k.replace_all) {
            if (active.replacing) replaceEvery();
        } else if (ch == '\n') {
            if (active.replacing and active.in_with) replaceOne() else findNext(false);
        } else if (ch == k.back_tab) findNext(true) else if (ch == '\t') {
            // Tab from the find field reveals the replace field, then
            // switches between the two.
            active.in_with = !(active.replacing and active.in_with);
            active.replacing = true;
        } else if (focusedField()) |f| {
            _ = ui.fieldKey(f, ch, key_cp);
        }
        return;
    }
    active.message_len = 0;
    const movement: ?core.Movement = switch (ch) {
        k.left, k.select_left, 2 => .left,
        k.right, k.select_right, 6 => .right,
        k.up, k.select_up, 16 => .up,
        k.down, k.select_down, 14 => .down,
        // Home is smart (first character, then column 0); Ctrl-A is not.
        k.home, k.select_home => .line_home,
        1 => .line_start,
        k.end, k.select_end, 5 => .line_end,
        k.word_left, k.select_word_left => .word_left,
        k.word_right, k.select_word_right => .word_right,
        k.doc_home, k.select_doc_home => .document_start,
        k.doc_end, k.select_doc_end => .document_end,
        else => null,
    };
    if (movement) |m| {
        const extend = ch == k.select_left or ch == k.select_right or ch == k.select_up or ch == k.select_down or ch == k.select_home or ch == k.select_end or ch == k.select_word_left or ch == k.select_word_right or ch == k.select_doc_home or ch == k.select_doc_end;
        active.ed.move(m, extend);
        reveal();
        return;
    }
    switch (ch) {
        k.select_all => active.ed.selectAll(),
        k.copy, k.cut, 3, 24 => {
            active.ed.breakGroup();
            const text = active.ed.selectionAlloc(palloc()) catch |e| {
                failed(e);
                return;
            };
            defer palloc().free(text);
            if (text.len > 0) {
                if (clip.set(text)) {
                    if (ch == k.cut or ch == 24) active.ed.backspace() catch |e| {
                        failed(e);
                        return;
                    };
                } else status("Clipboard unavailable or selection exceeds 4 KiB.");
            }
        },
        k.paste, 22 => {
            active.ed.breakGroup();
            if (clip.get()) |text| active.ed.insert(text) catch |e| {
                failed(e);
                return;
            } else status("Clipboard unavailable.");
            active.ed.breakGroup();
        },
        k.undo, 26 => {
            _ = active.ed.undo() catch |e| {
                failed(e);
                return;
            };
        },
        k.redo => {
            _ = active.ed.redo() catch |e| {
                failed(e);
                return;
            };
        },
        8, 127 => active.ed.backspace() catch |e| {
            failed(e);
            return;
        },
        k.delete, 4 => active.ed.deleteForward() catch |e| {
            failed(e);
            return;
        },
        k.delete_word, 23 => {
            if (active.ed.selection() == null) active.ed.move(.word_left, true);
            active.ed.backspace() catch |e| {
                failed(e);
                return;
            };
        },
        11 => {
            if (active.ed.selection() == null) {
                active.ed.move(.line_end, true);
                if (active.ed.selection() == null) active.ed.move(.right, true);
            }
            const text = active.ed.selectionAlloc(palloc()) catch |e| {
                failed(e);
                return;
            };
            defer palloc().free(text);
            if (clip.set(text)) active.ed.backspace() catch |e| {
                failed(e);
                return;
            };
        },
        25 => {
            if (clip.get()) |text| active.ed.insert(text) catch |e| {
                failed(e);
                return;
            };
        },
        0x1e, 0x1f => {
            for (0..rows()) |_| active.ed.move(if (ch == 0x1e) .up else .down, false);
        },
        '\n' => if (!edit(active.ed.newline())) return,
        '\t' => if (!edit(active.ed.tab())) return,
        k.back_tab => if (!edit(active.ed.dedentLines())) return,
        k.duplicate_line => if (!edit(active.ed.duplicateLines())) return,
        k.delete_line => if (!edit(active.ed.deleteLines())) return,
        k.move_line_up, k.move_line_down => {
            _ = active.ed.moveLines(ch == k.move_line_up) catch |e| {
                failed(e);
                return;
            };
        },
        k.toggle_comment => {
            const style = commentStyle() orelse {
                status("No comment syntax for this document.");
                return;
            };
            _ = active.ed.toggleComment(style) catch |e| {
                failed(e);
                return;
            };
        },
        27 => active.ed.setCursor(active.ed.cursor, false),
        else => if (ch >= 32 and ch < 127) {
            if (!edit(active.ed.typed(&.{ch}))) return;
        } else if (ch == 0 and key_cp >= 0xa0) {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(key_cp, &b) catch return;
            if (!edit(active.ed.typed(b[0..n]))) return;
        },
    }
    reveal();
}
fn hitPos(x: usize, y: usize) core.Pos {
    const line = @min(active.ed.buffer.lineCount() - 1, active.top + (y -| area.y) / line_h);
    return .{ .line = line, .col = byteCol(active.ed.buffer.lineSlice(line), active.left + (x -| area.x -| gutter) / cell) };
}
fn pointer(ev: wf.Event) void {
    const down = ev.btn & 1 != 0;
    const press = down and !wf.ptr_down;
    const release = !down and wf.ptr_down;
    const wheel = shared.ptrWheel(ev.btn);
    if (press or wheel != 0) active.initial_placeholder = false;
    if (wheel != 0) {
        active.top = @intCast(std.math.clamp(@as(isize, @intCast(active.top)) - @as(isize, wheel) * 3, 0, @as(isize, @intCast(active.ed.buffer.lineCount() -| rows()))));
        return;
    }
    if (drag_select) {
        if (down) {
            active.ed.dragTo(hitPos(ev.x, ev.y));
            reveal();
        } else drag_select = false;
    }
    const event = wf.onPointer(ev, "Editor");
    switch (event) {
        .close => {
            if (pending != .none) confirm(2) else request(.close_window);
        },
        .minimized => hidden = true,
        .resize_failed => {
            // The frame put the geometry back itself; only the word is ours.
            status("Not enough display memory to resize. Your edits are safe.");
        },
        .resized => {
            logFrame();
            for (tabs.items) |tab| tab.needs_reveal = true;
        },
        else => {},
    }
    if (press and pending == .none and popPointer(ev.x, ev.y)) return;
    if (pending != .none) {
        if (press) for (confirm_buttons, 0..) |r, i| {
            if (ui.contains(r, ev.x, ev.y)) {
                confirm_focus = i;
                confirm_pressed = i;
            }
        };
        if (release) {
            if (confirm_pressed) |i| {
                if (i < 3 and ui.contains(confirm_buttons[i], ev.x, ev.y)) confirm(i);
            }
            confirm_pressed = null;
        }
        return;
    }
    if (release) {
        if (tab_close_pressed) |index| {
            tab_close_pressed = null;
            const hit = strip.hit(tab_rect, tab_items.items, tab_state, ev.x, ev.y);
            if (hit == .close and hit.close == index) {
                activate(index);
                request(.close_tab);
            }
            return;
        }
    }
    if (press and ui.contains(tab_rect, ev.x, ev.y)) {
        switch (strip.hit(tab_rect, tab_items.items, tab_state, ev.x, ev.y)) {
            .select => |index| activate(index),
            .close => |index| tab_close_pressed = index,
            .previous => {
                tab_state.previous();
            },
            .next => {
                tab_state.next(tabs.items.len);
            },
            .none => {},
        }
        return;
    }
    if (press and active.finding) {
        if (ui.contains(find_rect, ev.x, ev.y)) {
            active.in_with = false;
            return;
        }
        if (active.replacing and ui.contains(with_rect, ev.x, ev.y)) {
            active.in_with = true;
            return;
        }
    }
    if (press) {
        if (ui.contains(area, ev.x, ev.y)) {
            active.finding = false;
            active.replacing = false;
            const pos = hitPos(ev.x, ev.y);
            const now = usys.nowMs();
            // Two clicks in one place take the word, three the line; a
            // drag that follows extends by the same unit.
            click_run = if (pos.eql(click_pos) and now - last_click < ml.ui.pointer.double_click_ms) click_run + 1 else 1;
            last_click = now;
            click_pos = pos;
            switch (click_run) {
                1 => active.ed.setCursor(pos, false),
                2 => active.ed.selectWordAt(pos),
                else => {
                    active.ed.selectLineAt(pos);
                    click_run = 0;
                },
            }
            drag_select = true;
        }
    }
}
export fn umain(log_cap: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    log_h = log_cap;
    test_mode = arg == 1;
    const setup = boot.take(chan_h);
    authority = setup.cap(.picker);
    receiver = setup.cap(.documents);
    clip.authority = setup.cap(.clip);
    checker.authority = setup.cap(.check);
    checker.again = setup.cap(.again);
    if (checker.authority == 0) {
        log("editor: no msh checker given; msh documents are not checked", .{});
    } else if (!checker.start()) {
        warn("editor: the checker's worker would not start; msh documents are not checked", .{});
    }
    if (test_mode) {
        document.probeQueueAuthority(authority) catch {
            warn("editor: handoff authority FAILED", .{});
            usys.exit(1);
        };
        log("editor: handoff authority verified", .{});
        document.probeHandoff(authority, receiver, setup.cap(.view)) catch |err| {
            warn("editor: handoff lifecycle FAILED: {s}", .{@errorName(err)});
            usys.exit(1);
        };
        log("editor: handoff lifecycle and readonly scope verified", .{});
        document.probeSelfCall(chan_h) catch |err| {
            warn("editor: self-call guard FAILED: {s}", .{@errorName(err)});
            usys.exit(1);
        };
        log("editor: self-call refused by the kernel", .{});
        // Exercise real registered-client teardown beyond the old small pool
        // sizes, and prove a client cannot save before a user chooses a file.
        for (0..128) |_| {
            var probe = Document.init(authority) catch {
                usys.exit(1);
            };
            const rep = usys.callTyped(shared.picker.Req, shared.picker.Resp, probe.chan, .{ .save = .{ .len = 0 } }, 0);
            const denied = switch (rep) {
                .ok => |r| r == .failed and r.failed.code == @intFromEnum(shared.picker.Error.bad_path),
                .err => false,
            };
            probe.deinit();
            if (!denied) {
                warn("editor: selection boundary FAILED", .{});
                usys.exit(1);
            }
        }
        log("editor: document clients reclaimed; unselected save denied", .{});
    }
    addTab(null, null) catch {
        usys.exit(1);
    };
    active.initial_placeholder = true;
    wf.setup(setup.cap(.display), log_h, setup.secret(), setup.cap(.font));
    wf.fontReady();
    _ = wf.refreshAppearance();
    wf.useOrdinaryChannel();
    _ = wf.refreshOutput();
    const work = wf.workArea();
    wf.win_w = @min(960, work.w);
    wf.win_h = @min(760, work.h);
    wf.win_x = work.x + (work.w - wf.win_w) / 2;
    wf.win_y = work.y + (work.h - wf.win_h) / 2;
    wf.pointer_tracking = true;
    wf.tick_ms = 250;
    if (!wf.openSurface(true)) usys.exit(1);
    wf.setSurfaceTitle("Editor");
    render();
    logFrame();
    log("editor: ready", .{});
    while (running) {
        const ev = wf.nextInput() orelse break;
        var repaint = true;
        if (ev.kind == 7) {
            if (!wf.outputChanged(ev, "Editor", hidden)) status("Display resize failed. Your document is still open.");
            for (tabs.items) |tab| tab.needs_reveal = true;
        } else if (ev.kind == 4 and !wf.focusIsOurs(ev.surface)) {
            repaint = false;
        } else if (ev.kind == 4) {
            wf.win_focused = ev.ch != 0;
            if (!wf.win_focused) {
                drag_select = false;
                confirm_pressed = null;
                tab_close_pressed = null;
            }
        } else if (ev.kind == 3) {
            hidden = false;
        } else if (ev.kind == 5) {
            hidden = true; // the dock hid us; a restore brings us back
        } else if (ev.kind == 2) {
            if (wf.refreshFontMetrics()) {
                _ = wf.refreshAppearance();
                for (tabs.items) |tab| tab.needs_reveal = true;
            } else repaint = false;
        } else if (ev.kind == 1) pointer(ev) else {
            key_cp = ev.cp;
            key(ev.ch);
        }
        // The checker's answers, and what is due to it: an msh document
        // whose text has stood still for a pause is checked (never per
        // keystroke), and completion asked for. Nothing here waits for
        // the checker: a request goes to its worker thread, and an
        // answer is taken on a later turn.
        if (running and serviceChecker()) repaint = true;
        // Finish the event on its original tab before adopting a handoff. A
        // queued keystroke must never be applied to the newly arrived file.
        // Polling reserves a tab's model first, so it is done on the tick
        // and on window events, not for every keystroke and pointer move.
        const poll_due = ev.kind != 0 and ev.kind != 1 and ev.kind != 6;
        if (running and poll_due and pending == .none and receiver != 0 and pollHandoff()) repaint = true;
        if (running and !hidden and repaint) render();
    }
    freeTabs();
    wf.closeSurface();
    log("editor: exit", .{});
    usys.exit(0);
}

fn freeTabs() void {
    for (tabs.items) |tab| {
        if (tab.doc) |*d| d.deinit();
        tab.ed.deinit();
        palloc().destroy(tab);
    }
    tabs.deinit(palloc());
    tab_items.deinit(palloc());
    tabs = .empty;
    tab_items = .empty;
    pending = .none;
    close_cursor = 0;
    active_index = 0;
    running = true;
}

test "document tabs isolate text history caret scroll and find state" {
    defer freeTabs();
    try addTab(null, null);
    const first = active;
    try active.ed.insert("first");
    active.top = 7;
    active.left = 3;
    active.finding = true;
    active.query.paste("needle");
    try addTab(null, null);
    const second = active;
    try active.ed.insert("second");
    try std.testing.expectEqual(@as(usize, 2), tabs.items.len);
    activate(0);
    try std.testing.expect(active == first);
    try std.testing.expectEqualStrings("first", active.ed.buffer.lineSlice(0));
    try std.testing.expectEqual(@as(usize, 5), active.ed.cursor.col);
    try std.testing.expectEqual(@as(usize, 7), active.top);
    try std.testing.expectEqual(@as(usize, 3), active.left);
    try std.testing.expectEqualStrings("needle", active.query.buf[0..active.query.len]);
    try std.testing.expect(active.finding);
    try std.testing.expect(try active.ed.undo());
    try std.testing.expectEqualStrings("", active.ed.buffer.lineSlice(0));
    try std.testing.expectEqualStrings("second", second.ed.buffer.lineSlice(0));
    request(.close_tab);
    try std.testing.expectEqual(@as(usize, 1), tabs.items.len);
    try std.testing.expect(active == second);
}

test "cancelling window close preserves every tab including prior discard choices" {
    defer freeTabs();
    try addTab(null, null);
    const first = active;
    try active.ed.insert("first dirty");
    try addTab(null, null);
    const second = active;
    try active.ed.insert("second dirty");
    request(.close_window);
    try std.testing.expectEqual(Pending.close_window, pending);
    try std.testing.expect(active == first);
    confirm(1);
    try std.testing.expect(active == second);
    try std.testing.expectEqual(@as(usize, 2), tabs.items.len);
    try std.testing.expect(first.ed.dirty());
    confirm(2);
    try std.testing.expectEqual(Pending.none, pending);
    try std.testing.expect(running);
    try std.testing.expectEqual(@as(usize, 2), tabs.items.len);
    try std.testing.expectEqualStrings("first dirty", first.ed.buffer.lineSlice(0));
    try std.testing.expectEqualStrings("second dirty", second.ed.buffer.lineSlice(0));
    request(.close_window);
    confirm(1);
    confirm(1);
    try std.testing.expect(!running);
    try std.testing.expectEqual(@as(usize, 2), tabs.items.len);
}

test "tab allocation failure does not replace or mutate the current document" {
    defer freeTabs();
    try addTab(null, null);
    const original = active;
    try active.ed.insert("keep my edits");
    var reservations: std.ArrayList([]u8) = .empty;
    defer {
        for (reservations.items) |bytes| palloc().free(bytes);
        reservations.deinit(std.testing.allocator);
    }
    for ([_]usize{ 64 * 1024, 1024 }) |size| {
        while (palloc().alloc(u8, size)) |bytes| {
            try reservations.append(std.testing.allocator, bytes);
        } else |_| {}
    }
    try std.testing.expectError(error.OutOfMemory, addTab(null, null));
    try std.testing.expect(active == original);
    try std.testing.expectEqual(@as(usize, 1), tabs.items.len);
    try std.testing.expectEqualStrings("keep my edits", active.ed.buffer.lineSlice(0));
}

test "only the untouched initial blank is replaceable by a Files handoff" {
    defer freeTabs();
    try addTab(null, null);
    active.initial_placeholder = true;
    try std.testing.expect(canReplaceInitial());
    try active.ed.insert("x");
    try std.testing.expect(!canReplaceInitial());
    try std.testing.expect(try active.ed.undo());
    try std.testing.expect(!canReplaceInitial()); // redo history is still meaningful
    try active.ed.load("");
    active.initial_placeholder = false;
    try std.testing.expect(!canReplaceInitial());
    active.initial_placeholder = true;
    try addTab(null, null);
    try std.testing.expect(!canReplaceInitial());
}
