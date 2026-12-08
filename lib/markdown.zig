//! Markdown, as moss's own documentation is written (docs/*.md), into
//! HTML and into plain text. One reader for three uses: the site built
//! from those pages, the same pages shown inside the system by its web
//! engine, and `help` at a shell, where a page is text on a terminal.
//! One file is the source of all three, so none of them can say
//! something the others do not.
//!
//! This is the part of Markdown those pages use, not all of it:
//! headings (`#`), paragraphs, fenced code with its language, lists
//! (bulleted and numbered, nested by indentation, a fenced block inside
//! an item), tables with a delimiter row, block quotes, rules, and in a
//! line: code spans, `**strong**`, `*emphasis*`, links, `<http://…>`
//! and backslash escapes. Raw HTML is not passed through: a `<` in a
//! page is a `<` on the screen. Not read: reference links, images,
//! setext headings, indented code, footnotes, HTML blocks.
//!
//! A fenced block marked `mermaid` becomes `<pre class="mermaid">`: a
//! site that loads the diagram script draws it, and anything else (this
//! system's own engine, a reader with scripts off) shows the diagram's
//! source, which is written to be read.
//!
//! Pure: text in, text appended to a list, an allocator for that list
//! and nothing else.

const std = @import("std");

pub const Error = std.mem.Allocator.Error;

pub const Options = struct {
    /// What a relative link's `.md` becomes: a page links to another by
    /// its source's name, and each use has its own name for the result
    /// (`.html` on the site; left alone where pages are found by name).
    page_ext: []const u8 = ".html",
    /// What a link that climbs out of the pages (`../DESIGN.md`) is
    /// under: those files are not pages, and the site points at the
    /// repository for them. Empty leaves the link as written.
    up: []const u8 = "",
    /// How many `../` a link may climb and still be among the pages:
    /// 0 for a page at the top, 1 for one in a folder of them. A link
    /// that climbs further is to the repository (`up`).
    depth: usize = 0,
    /// Text only: the width lines are wrapped to.
    width: usize = 78,
};

const Mode = enum { html, text };

/// `src` as an HTML fragment (no `<html>`, no `<body>`: the caller's
/// page goes around it).
pub fn toHtml(a: std.mem.Allocator, out: *std.ArrayList(u8), src: []const u8, opts: Options) Error!void {
    var r: Renderer = .{ .a = a, .out = out, .opts = opts, .mode = .html };
    try r.run(src);
}

/// `src` as plain text for a terminal: headings underlined, paragraphs
/// wrapped, code indented, a table's columns lined up.
pub fn toText(a: std.mem.Allocator, out: *std.ArrayList(u8), src: []const u8, opts: Options) Error!void {
    var r: Renderer = .{ .a = a, .out = out, .opts = opts, .mode = .text };
    try r.run(src);
}

/// The page's title: its first heading's text, as written. Empty when
/// it has none.
pub fn title(src: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, src, '\n');
    var fenced = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (fenceOf(line) != null) {
            fenced = !fenced;
            continue;
        }
        if (fenced) continue;
        if (headingOf(line)) |h| return h.text;
    }
    return "";
}

/// A heading's anchor: lower case, letters and digits kept, spaces and
/// hyphens as hyphens, the rest dropped. What GitHub makes of the same
/// heading, so a link written for one works on the other.
pub fn slug(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
    for (text) |c| switch (c) {
        'A'...'Z' => try out.append(a, c + 32),
        'a'...'z', '0'...'9', '_' => try out.append(a, c),
        ' ', '-' => try out.append(a, '-'),
        else => if (c >= 0x80) try out.append(a, c),
    };
}

// ------------------------------------------------------------ lines

const Heading = struct { level: u8, text: []const u8 };

fn headingOf(line: []const u8) ?Heading {
    const t = std.mem.trimStart(u8, line, " ");
    if (line.len - t.len > 3) return null;
    var n: usize = 0;
    while (n < t.len and t[n] == '#') n += 1;
    if (n == 0 or n > 6) return null;
    if (n < t.len and t[n] != ' ') return null;
    return .{ .level = @intCast(n), .text = std.mem.trim(u8, std.mem.trimEnd(u8, std.mem.trim(u8, t[n..], " "), "#"), " ") };
}

/// A fence line's info string (possibly empty); null when the line is
/// not a fence.
fn fenceOf(line: []const u8) ?[]const u8 {
    const t = std.mem.trimStart(u8, line, " ");
    if (!std.mem.startsWith(u8, t, "```")) return null;
    return std.mem.trim(u8, std.mem.trimStart(u8, t, "`"), " ");
}

fn indentOf(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t").len == 0;
}

fn isRule(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    if (t.len < 3) return false;
    const c = t[0];
    if (c != '-' and c != '*' and c != '_') return false;
    for (t) |x| if (x != c) return false;
    return true;
}

const Item = struct { indent: usize, ordered: bool, text: []const u8 };

fn itemOf(line: []const u8) ?Item {
    const indent = indentOf(line);
    const t = line[indent..];
    if (t.len >= 2 and (t[0] == '-' or t[0] == '*' or t[0] == '+') and t[1] == ' ')
        return .{ .indent = indent, .ordered = false, .text = std.mem.trimStart(u8, t[2..], " ") };
    var n: usize = 0;
    while (n < t.len and t[n] >= '0' and t[n] <= '9') n += 1;
    if (n > 0 and n < 10 and n + 1 < t.len and (t[n] == '.' or t[n] == ')') and t[n + 1] == ' ')
        return .{ .indent = indent, .ordered = true, .text = std.mem.trimStart(u8, t[n + 2 ..], " ") };
    return null;
}

/// A table's delimiter row: cells of hyphens, with colons for a side.
fn isDelimiter(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " ");
    if (t.len < 3 or std.mem.indexOfScalar(u8, t, '-') == null or std.mem.indexOfScalar(u8, t, '|') == null) return false;
    for (t) |c| if (c != '|' and c != '-' and c != ':' and c != ' ') return false;
    return true;
}

/// The cells of a table row, without the outer pipes. A pipe inside a
/// code span or after a backslash is not a cell's end.
const Cells = struct {
    row: []const u8,
    at: usize = 0,
    done: bool = false,

    fn init(line: []const u8) Cells {
        var t = std.mem.trim(u8, line, " ");
        if (t.len > 0 and t[0] == '|') t = t[1..];
        if (t.len > 0 and t[t.len - 1] == '|' and (t.len < 2 or t[t.len - 2] != '\\')) t = t[0 .. t.len - 1];
        return .{ .row = t };
    }

    fn next(c: *Cells) ?[]const u8 {
        if (c.done) return null;
        const from = c.at;
        var code = false;
        while (c.at < c.row.len) : (c.at += 1) {
            const ch = c.row[c.at];
            if (ch == '\\' and c.at + 1 < c.row.len) {
                c.at += 1;
            } else if (ch == '`') {
                code = !code;
            } else if (ch == '|' and !code) {
                const cell = c.row[from..c.at];
                c.at += 1;
                return std.mem.trim(u8, cell, " ");
            }
        }
        c.done = true;
        return std.mem.trim(u8, c.row[from..], " ");
    }
};

// --------------------------------------------------------- rendering

const max_depth = 8;
const max_cols = 12;

const Renderer = struct {
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    opts: Options,
    mode: Mode,
    /// Inside a table, where a `|` in code is written `\|` so the row is
    /// not cut there: the backslash is the table's, not the code's.
    in_table: bool = false,
    /// Open lists, outermost first: each one's indentation and kind,
    /// and how many items it has had (a numbered list's numbers, in
    /// text).
    lists: [max_depth]struct { indent: usize, ordered: bool, n: usize } = undefined,
    depth: usize = 0,
    /// Text: whether anything has been written, so blocks are parted
    /// by one blank line and the page does not start with one.
    started: bool = false,

    fn put(r: *Renderer, s: []const u8) Error!void {
        try r.out.appendSlice(r.a, s);
    }

    fn escaped(r: *Renderer, s: []const u8) Error!void {
        for (s) |c| switch (c) {
            '&' => try r.put("&amp;"),
            '<' => try r.put("&lt;"),
            '>' => try r.put("&gt;"),
            '"' => try r.put("&quot;"),
            else => try r.out.append(r.a, c),
        };
    }

    /// Text: the gap before a block.
    fn gap(r: *Renderer) Error!void {
        if (r.started) try r.put("\n");
        r.started = true;
    }

    fn run(r: *Renderer, src: []const u8) Error!void {
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(r.a);
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw| try lines.append(r.a, std.mem.trimEnd(u8, raw, "\r"));
        const ls = lines.items;

        var para: std.ArrayList(u8) = .empty;
        defer para.deinit(r.a);
        var i: usize = 0;
        while (i < ls.len) {
            const line = ls[i];
            if (isBlank(line)) {
                // A list goes on over a blank line when what follows
                // is another of its items or is indented under one.
                if (r.depth > 0) {
                    var j = i + 1;
                    while (j < ls.len and isBlank(ls[j])) j += 1;
                    const goes_on = j < ls.len and (itemOf(ls[j]) != null or indentOf(ls[j]) > r.lists[0].indent);
                    if (!goes_on) try r.closeLists(0);
                }
                i += 1;
                continue;
            }
            if (fenceOf(line)) |info| {
                var j = i + 1;
                while (j < ls.len and fenceOf(ls[j]) == null) j += 1;
                // In a list the block is its item's; outside, lists end.
                if (r.depth > 0 and indentOf(line) <= r.lists[0].indent) try r.closeLists(0);
                try r.code(info, ls[i + 1 .. j], indentOf(line));
                i = @min(j + 1, ls.len);
                continue;
            }
            if (itemOf(line)) |found| {
                para.clearRetainingCapacity();
                try para.appendSlice(r.a, found.text);
                var j = i + 1;
                while (j < ls.len and continues(ls[j])) : (j += 1) {
                    try para.append(r.a, ' ');
                    try para.appendSlice(r.a, std.mem.trim(u8, ls[j], " "));
                }
                try r.listItem(found, para.items);
                i = j;
                continue;
            }
            // Anything else at the margin ends the lists; indented, it
            // is more of the item it is under.
            if (r.depth > 0 and indentOf(line) <= r.lists[0].indent) try r.closeLists(0);
            if (headingOf(line)) |h| {
                try r.heading(h);
                i += 1;
                continue;
            }
            if (isRule(line)) {
                if (r.mode == .html) try r.put("<hr>\n") else {
                    try r.gap();
                    try r.out.appendNTimes(r.a, '-', @min(r.opts.width, 40));
                    try r.put("\n");
                }
                i += 1;
                continue;
            }
            if (std.mem.indexOfScalar(u8, line, '|') != null and i + 1 < ls.len and isDelimiter(ls[i + 1])) {
                var j = i + 2;
                while (j < ls.len and !isBlank(ls[j]) and std.mem.indexOfScalar(u8, ls[j], '|') != null) j += 1;
                try r.table(ls[i], ls[i + 2 .. j]);
                i = j;
                continue;
            }
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), ">")) {
                para.clearRetainingCapacity();
                var j = i;
                while (j < ls.len and std.mem.startsWith(u8, std.mem.trimStart(u8, ls[j], " "), ">")) : (j += 1) {
                    if (para.items.len != 0) try para.append(r.a, ' ');
                    try para.appendSlice(r.a, std.mem.trim(u8, std.mem.trimStart(u8, ls[j], " ")[1..], " "));
                }
                try r.quote(para.items);
                i = j;
                continue;
            }
            para.clearRetainingCapacity();
            try para.appendSlice(r.a, std.mem.trim(u8, line, " "));
            var j = i + 1;
            while (j < ls.len and continues(ls[j])) : (j += 1) {
                try para.append(r.a, ' ');
                try para.appendSlice(r.a, std.mem.trim(u8, ls[j], " "));
            }
            try r.paragraph(para.items);
            i = j;
        }
        try r.closeLists(0);
    }

    /// Whether a line is more of the paragraph (or item) above it.
    fn continues(line: []const u8) bool {
        return !isBlank(line) and fenceOf(line) == null and itemOf(line) == null and headingOf(line) == null and
            !isRule(line) and !isDelimiter(line) and !std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), ">");
    }

    fn closeLists(r: *Renderer, to: usize) Error!void {
        while (r.depth > to) {
            r.depth -= 1;
            if (r.mode == .html) try r.put(if (r.lists[r.depth].ordered) "</li>\n</ol>\n" else "</li>\n</ul>\n");
        }
    }

    fn listItem(r: *Renderer, it: Item, text: []const u8) Error!void {
        // Out of lists indented further than this item.
        var keep = r.depth;
        while (keep > 0 and r.lists[keep - 1].indent > it.indent) keep -= 1;
        try r.closeLists(keep);
        if (r.depth > 0 and r.lists[r.depth - 1].indent == it.indent and r.lists[r.depth - 1].ordered == it.ordered) {
            if (r.mode == .html) try r.put("</li>\n");
        } else {
            // Another kind of list at the same place replaces the one there.
            if (r.depth > 0 and r.lists[r.depth - 1].indent == it.indent) try r.closeLists(r.depth - 1);
            if (r.depth == max_depth) return;
            if (r.depth == 0 and r.mode == .text) try r.gap();
            r.lists[r.depth] = .{ .indent = it.indent, .ordered = it.ordered, .n = 0 };
            r.depth += 1;
            if (r.mode == .html) try r.put(if (it.ordered) "<ol>\n" else "<ul>\n");
        }
        const l = &r.lists[r.depth - 1];
        l.n += 1;
        if (r.mode == .html) {
            try r.put("<li>");
            try r.inlines(text);
            return;
        }
        var lead_buf: [48]u8 = undefined;
        const pad = (r.depth - 1) * 2 + 2;
        const mark = if (l.ordered) std.fmt.bufPrint(lead_buf[pad..], "{d}. ", .{l.n}) catch "- " else "- ";
        @memset(lead_buf[0..pad], ' ');
        if (!l.ordered) @memcpy(lead_buf[pad..][0..2], "- ");
        try r.wrapped(text, lead_buf[0 .. pad + mark.len], pad + mark.len);
    }

    fn heading(r: *Renderer, h: Heading) Error!void {
        if (r.mode == .html) {
            var tag: [16]u8 = undefined;
            try r.put(std.fmt.bufPrint(&tag, "<h{d} id=\"", .{h.level}) catch unreachable);
            try slug(r.a, r.out, h.text);
            try r.put("\">");
            try r.inlines(h.text);
            try r.put(std.fmt.bufPrint(&tag, "</h{d}>\n", .{h.level}) catch unreachable);
            return;
        }
        try r.gap();
        const from = r.out.items.len;
        try r.inlines(h.text);
        const n = std.unicode.utf8CountCodepoints(r.out.items[from..]) catch r.out.items.len - from;
        try r.put("\n");
        // The first two levels are underlined; the rest stand alone.
        if (h.level <= 2) {
            try r.out.appendNTimes(r.a, if (h.level == 1) '=' else '-', n);
            try r.put("\n");
        }
    }

    fn paragraph(r: *Renderer, text: []const u8) Error!void {
        if (r.mode == .html) {
            // Under a list item a paragraph is more of the item.
            try r.put(if (r.depth > 0) "\n<p>" else "<p>");
            try r.inlines(text);
            try r.put("</p>\n");
            return;
        }
        if (r.depth > 0) {
            const pad = r.depth * 2 + 2;
            var lead: [40]u8 = @splat(' ');
            return r.wrapped(text, lead[0..@min(pad, lead.len)], @min(pad, lead.len));
        }
        try r.gap();
        try r.wrapped(text, "", 0);
    }

    fn quote(r: *Renderer, text: []const u8) Error!void {
        if (r.mode == .html) {
            try r.put("<blockquote><p>");
            try r.inlines(text);
            try r.put("</p></blockquote>\n");
            return;
        }
        try r.gap();
        try r.wrapped(text, "  | ", 4);
    }

    fn code(r: *Renderer, info: []const u8, body: []const []const u8, fence_indent: usize) Error!void {
        const lang = std.mem.sliceTo(info, ' ');
        if (r.mode == .html) {
            if (std.mem.eql(u8, lang, "mermaid")) {
                try r.put("<pre class=\"mermaid\">");
            } else if (lang.len != 0) {
                try r.put("<pre><code class=\"language-");
                try r.escaped(lang);
                try r.put("\">");
            } else try r.put("<pre><code>");
            for (body) |line| {
                try r.escaped(line[@min(fence_indent, indentOf(line))..]);
                try r.put("\n");
            }
            try r.put(if (std.mem.eql(u8, lang, "mermaid")) "</pre>\n" else "</code></pre>\n");
            return;
        }
        try r.gap();
        for (body) |line| {
            try r.put("    ");
            try r.put(line[@min(fence_indent, indentOf(line))..]);
            try r.put("\n");
        }
    }

    fn table(r: *Renderer, head: []const u8, rows: []const []const u8) Error!void {
        r.in_table = true;
        defer r.in_table = false;
        if (r.mode == .html) {
            try r.put("<table>\n<thead><tr>");
            var hc = Cells.init(head);
            while (hc.next()) |c| {
                try r.put("<th>");
                try r.inlines(c);
                try r.put("</th>");
            }
            try r.put("</tr></thead>\n<tbody>\n");
            for (rows) |row| {
                try r.put("<tr>");
                var rc = Cells.init(row);
                while (rc.next()) |c| {
                    try r.put("<td>");
                    try r.inlines(c);
                    try r.put("</td>");
                }
                try r.put("</tr>\n");
            }
            try r.put("</tbody>\n</table>\n");
            return;
        }
        // Text: each cell rendered once to measure it, then each row
        // laid out to its columns' widths. A table wider than the
        // terminal is wider than the terminal: cut, it would say
        // something else.
        var widths: [max_cols]usize = @splat(0);
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(r.a);
        var measure: Renderer = .{ .a = r.a, .out = &scratch, .opts = r.opts, .mode = .text };
        for (0..rows.len + 1) |k| {
            var c = Cells.init(if (k == 0) head else rows[k - 1]);
            var col: usize = 0;
            while (c.next()) |cell| : (col += 1) {
                if (col == max_cols) break;
                scratch.clearRetainingCapacity();
                try measure.inlines(cell);
                widths[col] = @max(widths[col], std.unicode.utf8CountCodepoints(scratch.items) catch scratch.items.len);
            }
        }
        var across: usize = 0;
        for (widths) |w| across += if (w == 0) 0 else w + 2;
        if (across > r.opts.width + 2) {
            // Too wide to line up: a row is its first cell, and the
            // rest under it, wrapped.
            for (rows) |row| {
                var c = Cells.init(row);
                try r.gap();
                try r.wrapped(c.next() orelse "", "", 0);
                while (c.next()) |cell| if (cell.len != 0) try r.wrapped(cell, "    ", 4);
            }
            return;
        }
        try r.gap();
        for (0..rows.len + 1) |k| {
            var c = Cells.init(if (k == 0) head else rows[k - 1]);
            var col: usize = 0;
            const line_from = r.out.items.len;
            while (c.next()) |cell| : (col += 1) {
                if (col == max_cols) break;
                if (col != 0) try r.put("  ");
                const from = r.out.items.len;
                try r.inlines(cell);
                const n = std.unicode.utf8CountCodepoints(r.out.items[from..]) catch r.out.items.len - from;
                try r.out.appendNTimes(r.a, ' ', widths[col] -| n);
            }
            // No spaces left hanging at a line's end.
            while (r.out.items.len > line_from and r.out.items[r.out.items.len - 1] == ' ') _ = r.out.pop();
            try r.put("\n");
            if (k == 0) {
                var total: usize = 0;
                for (widths[0..@min(col, max_cols)], 0..) |w, n| total += w + @as(usize, if (n == 0) 0 else 2);
                try r.out.appendNTimes(r.a, '-', total);
                try r.put("\n");
            }
        }
    }

    /// Text: `text`'s inlines, wrapped to the width, the first line
    /// after `lead` and the rest indented `hang`.
    fn wrapped(r: *Renderer, text: []const u8, lead: []const u8, hang: usize) Error!void {
        var flat: std.ArrayList(u8) = .empty;
        defer flat.deinit(r.a);
        var inner: Renderer = .{ .a = r.a, .out = &flat, .opts = r.opts, .mode = .text };
        try inner.inlines(text);
        try r.put(lead);
        var col: usize = lead.len;
        var first = true;
        var words = std.mem.tokenizeScalar(u8, flat.items, ' ');
        while (words.next()) |w| {
            const n = std.unicode.utf8CountCodepoints(w) catch w.len;
            if (!first and col + 1 + n > r.opts.width) {
                try r.put("\n");
                try r.out.appendNTimes(r.a, ' ', hang);
                col = hang;
            } else if (!first) {
                try r.put(" ");
                col += 1;
            }
            try r.put(w);
            col += n;
            first = false;
        }
        try r.put("\n");
    }

    // ------------------------------------------------------- in a line

    fn inlines(r: *Renderer, s: []const u8) Error!void {
        var strong = false;
        var em = false;
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == '\\' and i + 1 < s.len and std.mem.indexOfScalar(u8, "\\`*_{}[]()#+-.!|<>", s[i + 1]) != null) {
                try r.char(s[i + 1]);
                i += 2;
                continue;
            }
            if (c == '`') {
                // A span opened by n backticks is closed by n.
                var n: usize = 1;
                while (i + n < s.len and s[i + n] == '`') n += 1;
                if (std.mem.indexOfPos(u8, s, i + n, s[i .. i + n])) |end| {
                    const body = std.mem.trim(u8, s[i + n .. end], " ");
                    if (r.mode == .html) try r.put("<code>");
                    // Piece by piece, so nothing is allocated: all of
                    // it, or in a table what lies between each `\|`.
                    var rest = body;
                    while (r.in_table) {
                        const bar = std.mem.indexOf(u8, rest, "\\|") orelse break;
                        if (r.mode == .html) try r.escaped(rest[0..bar]) else try r.put(rest[0..bar]);
                        rest = rest[bar + 1 ..];
                    }
                    if (r.mode == .html) try r.escaped(rest) else try r.put(rest);
                    if (r.mode == .html) try r.put("</code>");
                    i = end + n;
                    continue;
                }
                // Never closed: the backticks are themselves.
                try r.put(s[i .. i + n]);
                i += n;
                continue;
            }
            if (c == '*' and i + 1 < s.len and s[i + 1] == '*') {
                if (strong or std.mem.indexOfPos(u8, s, i + 2, "**") != null) {
                    if (r.mode == .html) try r.put(if (strong) "</strong>" else "<strong>");
                    strong = !strong;
                    i += 2;
                    continue;
                }
            }
            if (c == '*' or c == '_') {
                // An underscore inside a word is a letter (`fs_buf_pages`).
                const before_word = i > 0 and isWord(s[i - 1]);
                const after_word = i + 1 < s.len and isWord(s[i + 1]);
                const opens = !em and after_word and (c == '*' or !before_word) and std.mem.indexOfScalarPos(u8, s, i + 1, c) != null;
                const closes = em and before_word and (c == '*' or !after_word);
                if (opens or closes) {
                    if (r.mode == .html) try r.put(if (em) "</em>" else "<em>");
                    em = !em;
                    i += 1;
                    continue;
                }
            }
            if (c == '[') if (linkAt(s, i)) |l| {
                if (r.mode == .html) {
                    try r.put("<a href=\"");
                    try r.href(l.url);
                    try r.put("\">");
                    try r.inlines(l.text);
                    try r.put("</a>");
                } else {
                    try r.inlines(l.text);
                    // An address is worth printing; another page's
                    // name is not, when its text already names it.
                    if (std.mem.indexOf(u8, l.url, "://") != null and !std.mem.eql(u8, l.url, l.text)) {
                        try r.put(" <");
                        try r.put(l.url);
                        try r.put(">");
                    }
                }
                i = l.end;
                continue;
            };
            if (c == '<') if (std.mem.indexOfScalarPos(u8, s, i, '>')) |end| {
                const url = s[i + 1 .. end];
                if ((std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://")) and std.mem.indexOfScalar(u8, url, ' ') == null) {
                    if (r.mode == .html) {
                        try r.put("<a href=\"");
                        try r.escaped(url);
                        try r.put("\">");
                        try r.escaped(url);
                        try r.put("</a>");
                    } else try r.put(url);
                    i = end + 1;
                    continue;
                }
            };
            try r.char(c);
            i += 1;
        }
        if (r.mode == .html) {
            if (em) try r.put("</em>");
            if (strong) try r.put("</strong>");
        }
    }

    fn char(r: *Renderer, c: u8) Error!void {
        if (r.mode == .html) try r.escaped(&.{c}) else try r.out.append(r.a, c);
    }

    /// A link's address as this use writes it.
    fn href(r: *Renderer, url: []const u8) Error!void {
        const external = std.mem.indexOf(u8, url, "://") != null or std.mem.startsWith(u8, url, "#") or std.mem.startsWith(u8, url, "mailto:");
        if (external) return r.escaped(url);
        var climbs: usize = 0;
        var rest = url;
        while (std.mem.startsWith(u8, rest, "../")) : (rest = rest[3..]) climbs += 1;
        if (climbs > r.opts.depth) {
            if (r.opts.up.len == 0) return r.escaped(url);
            try r.escaped(r.opts.up);
            return r.escaped(rest);
        }
        const hash = std.mem.indexOfScalar(u8, url, '#') orelse url.len;
        if (std.mem.endsWith(u8, url[0..hash], ".md")) {
            try r.escaped(url[0 .. hash - 3]);
            try r.escaped(r.opts.page_ext);
            return r.escaped(url[hash..]);
        }
        try r.escaped(url);
    }
};

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80 or c == '`' or c == '.' or c == ',' or c == ')' or c == '(' or c == '"' or c == '\'' or c == '!' or c == '?' or c == ':' or c == ';';
}

const Link = struct { text: []const u8, url: []const u8, end: usize };

/// `[text](url)` at `at`, brackets in the text balanced.
fn linkAt(s: []const u8, at: usize) ?Link {
    var depth: usize = 0;
    var i = at;
    const close = while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
        } else if (s[i] == '[') {
            depth += 1;
        } else if (s[i] == ']') {
            depth -= 1;
            if (depth == 0) break i;
        }
    } else return null;
    if (close + 1 >= s.len or s[close + 1] != '(') return null;
    const end = std.mem.indexOfScalarPos(u8, s, close + 2, ')') orelse return null;
    const url = std.mem.trim(u8, s[close + 2 .. end], " ");
    if (url.len == 0 or std.mem.indexOfScalar(u8, url, ' ') != null) return null;
    return .{ .text = s[at + 1 .. close], .url = url, .end = end + 1 };
}

// --------------------------------------------------------------- tests

fn asHtml(src: []const u8, opts: Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    try toHtml(std.testing.allocator, &out, src, opts);
    return out.toOwnedSlice(std.testing.allocator);
}

fn asText(src: []const u8, opts: Options) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    try toText(std.testing.allocator, &out, src, opts);
    return out.toOwnedSlice(std.testing.allocator);
}

fn expectHtml(want: []const u8, src: []const u8) !void {
    const got = try asHtml(src, .{});
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

fn expectText(want: []const u8, src: []const u8) !void {
    const got = try asText(src, .{ .width = 40 });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "headings carry the anchor a link to them names" {
    try expectHtml("<h1 id=\"the-kernel\">The kernel</h1>\n", "# The kernel\n");
    try expectHtml("<h3 id=\"in-one-breath\">In one breath.</h3>\n", "### In one breath.");
    try expectHtml("<p>#not a heading</p>\n", "#not a heading");
}

test "a paragraph's lines are one paragraph, and what looks like HTML is text" {
    try expectHtml("<p>one two three</p>\n<p>a &lt;b&gt; &amp; c</p>\n", "one\ntwo\nthree\n\na <b> & c\n");
}

test "in a line: code, strong, emphasis, and an underscore inside a word" {
    try expectHtml("<p>a <code>x &lt; y</code> b</p>\n", "a `x < y` b");
    try expectHtml("<p><strong>Grounded in truth:</strong> a page</p>\n", "**Grounded in truth:** a page");
    try expectHtml("<p>an <em>owner</em> of it</p>\n", "an *owner* of it");
    try expectHtml("<p>fs_buf_pages and max_units</p>\n", "fs_buf_pages and max_units");
    try expectHtml("<p>2 * 3 * 4</p>\n", "2 * 3 * 4");
    try expectHtml("<p>a ``b` c</p>\n", "a ``b` c");
    try expectHtml("<p>*not*</p>\n", "\\*not\\*");
}

test "links: a page by its source's name, the repository's files, an address" {
    try expectHtml("<p><a href=\"ipc.html#channels\">IPC</a></p>\n", "[IPC](ipc.md#channels)");
    try expectHtml("<p><a href=\"https://example.org/a.md\">x</a></p>\n", "[x](https://example.org/a.md)");
    try expectHtml("<p><a href=\"https://example.org/\">https://example.org/</a></p>\n", "<https://example.org/>");
    const got = try asHtml("[DESIGN.md](../DESIGN.md)", .{ .up = "https://repo/blob/main/" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("<p><a href=\"https://repo/blob/main/DESIGN.md\">DESIGN.md</a></p>\n", got);
    try expectHtml("<p>a [b] c</p>\n", "a [b] c");
    // From a page in a folder of pages, one `../` is still a page.
    const sub = try asHtml("[msh](../msh.md#shapes) and [D](../../DESIGN.md)", .{ .up = "https://repo/blob/main/", .depth = 1 });
    defer std.testing.allocator.free(sub);
    try std.testing.expectEqualStrings("<p><a href=\"../msh.html#shapes\">msh</a> and <a href=\"https://repo/blob/main/DESIGN.md\">D</a></p>\n", sub);
}

test "fenced code keeps its text and says its language; a diagram is marked" {
    try expectHtml("<pre><code class=\"language-zig\">const a = 1 &lt; 2;\n\n# not a heading\n</code></pre>\n", "```zig\nconst a = 1 < 2;\n\n# not a heading\n```\n");
    try expectHtml("<table>\n<thead><tr><th>a</th></tr></thead>\n<tbody>\n<tr><td><code>x | y</code></td></tr>\n</tbody>\n</table>\n", "| a |\n|---|\n| `x \\| y` |\n");
    try expectHtml("<pre><code>plain\n</code></pre>\n", "```\nplain\n```");
    try expectHtml("<pre class=\"mermaid\">flowchart TD\n  A --&gt; B\n</pre>\n", "```mermaid\nflowchart TD\n  A --> B\n```");
}

test "lists: nested by indentation, numbered, a continued item" {
    try expectHtml(
        "<ul>\n<li>one<ul>\n<li>inner</li>\n</ul>\n</li>\n<li>two more</li>\n</ul>\n",
        "- one\n  - inner\n- two\n  more\n",
    );
    try expectHtml("<ol>\n<li>a</li>\n<li>b</li>\n</ol>\n<p>after</p>\n", "1. a\n2. b\n\nafter");
    try expectHtml("<ul>\n<li>a</li>\n<li>b</li>\n</ul>\n", "- a\n\n- b\n");
    try expectHtml("<ul>\n<li>a<pre><code>x\n</code></pre>\n</li>\n</ul>\n", "- a\n  ```\n  x\n  ```\n");
}

test "a table, with a pipe inside a code span" {
    try expectHtml(
        "<table>\n<thead><tr><th>Name</th><th>What</th></tr></thead>\n<tbody>\n<tr><td><code>a|b</code></td><td>x</td></tr>\n</tbody>\n</table>\n",
        "| Name | What |\n|---|---|\n| `a|b` | x |\n",
    );
}

test "a quote and a rule" {
    try expectHtml("<blockquote><p>said twice</p></blockquote>\n<hr>\n", "> said\n> twice\n\n---\n");
}

test "the title is the first heading, not one inside a code block" {
    try std.testing.expectEqualStrings("The kernel", title("```\n# no\n```\n\n# The kernel\n\ntext"));
    try std.testing.expectEqualStrings("", title("no heading here"));
}

test "text: headings underlined, a paragraph wrapped to the width" {
    try expectText(
        "The kernel\n==========\n\nIn one breath\n-------------\n\nA capability is a key to one thing, and\nnothing is reachable without one.\n",
        "# The kernel\n\n## In one breath\n\nA **capability** is a key to one thing, and nothing is `reachable` without one.\n",
    );
}

test "text: lists hang under their mark, code is indented, a link's address is said" {
    try expectText(
        "  - the first item, which is long enough\n    to wrap onto a second line\n    - inner\n  - two\n\n    zig build check\n\nSee the site <https://example.org/>.\n",
        "- the first item, which is long enough to wrap onto a second line\n  - inner\n- two\n\n```\nzig build check\n```\n\nSee [the site](https://example.org/).\n",
    );
    try expectText("  1. a\n  2. b\n", "1. a\n2. b\n");
    try expectText("See IPC.\n", "See [IPC](ipc.md).\n");
}

test "text: a table's columns line up" {
    try expectText(
        "Name  What\n--------------------\nfs    the filesystem\nnet   the network\n",
        "| Name | What |\n|---|---|\n| `fs` | the filesystem |\n| `net` | the network |\n",
    );
}

test "text: a table too wide to line up is a row at a time" {
    try expectText(
        "The kernel\n    What the kernel provides and refuses\n    to; domains and capabilities.\n\nIPC\n    Channels and notifications.\n",
        "| Page | What it covers |\n|---|---|\n| [The kernel](kernel.md) | What the kernel provides and refuses to; domains and capabilities. |\n| [IPC](ipc.md) | Channels and notifications. |\n",
    );
}

test "every page of the documentation renders, both ways, and balances its tags" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var pages: usize = 0;
    for ([_][]const u8{ "docs", "docs/commands" }) |folder| {
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (!std.mem.endsWith(u8, e.name, ".md")) continue;
            const src = try dir.readFileAlloc(io, e.name, a, .limited(4 << 20));
            defer a.free(src);
            const h = try asHtml(src, .{});
            defer a.free(h);
            const t = try asText(src, .{});
            defer a.free(t);
            try std.testing.expect(title(src).len != 0);
            // In a sequence diagram a semicolon ends a statement, so one in
            // a message's words is a syntax error where the diagram is
            // drawn and nowhere else (three pages had one, 2026-12-08).
            var blocks = std.mem.splitSequence(u8, src, "```mermaid\n");
            _ = blocks.next();
            while (blocks.next()) |rest| {
                const block = rest[0 .. std.mem.indexOf(u8, rest, "```") orelse rest.len];
                if (std.mem.indexOf(u8, block, "sequenceDiagram") != null and std.mem.indexOfScalar(u8, block, ';') != null) {
                    std.debug.print("{s}: a semicolon in a sequence diagram\n", .{e.name});
                    return error.TestUnexpectedResult;
                }
            }
            for ([_][]const u8{ "ul", "ol", "li", "p", "pre", "table", "strong", "em", "code", "a" }) |tag| {
                var open_buf: [16]u8 = undefined;
                var close_buf: [16]u8 = undefined;
                const opens = std.mem.count(u8, h, try std.fmt.bufPrint(&open_buf, "<{s}>", .{tag})) + std.mem.count(u8, h, try std.fmt.bufPrint(&open_buf, "<{s} ", .{tag}));
                const closes = std.mem.count(u8, h, try std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}));
                if (opens != closes) {
                    std.debug.print("{s}: <{s}> opened {d}, closed {d}\n", .{ e.name, tag, opens, closes });
                    return error.TestUnexpectedResult;
                }
            }
            pages += 1;
        }
    }
    try std.testing.expect(pages > 5);
}
