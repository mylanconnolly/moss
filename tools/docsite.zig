//! The documentation's site (build-time host tool): `docsite OUT REPO
//! PAGE.md...` writes each page as OUT/<name>.html, README.md as
//! index.html, with the same reader the system's own `help` uses
//! (lib/markdown.zig), so the site cannot say something the system does
//! not. Around each page: its title, a list of every page in the
//! groups and order the index gives them (README.md's tables, each
//! under its heading; a page the index does not list comes last), and
//! a link to its source in the repository (REPO, the address `../` links go
//! under too). `zig build docs` runs it into zig-out/site.
//!
//! The pages' diagrams are Mermaid source. A reader with scripts on has
//! them drawn (one script, from a CDN, the only thing the site takes
//! from anywhere else); with scripts off the source is shown, as it is
//! inside the system.

const std = @import("std");
const markdown = @import("markdown");

/// `dir` is "" for a page at the top and "commands/" for one in the
/// command reference: where it is written, and how far its links to
/// the other pages must climb.
const Page = struct { name: []const u8, dir: []const u8, title: []const u8, src: []const u8 };

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |arg| try args.append(a, try a.dupe(u8, arg));
    if (args.items.len < 4) {
        std.debug.print("usage: docsite OUT REPO-URL page.md...\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const out_dir = args.items[1];
    const repo = std.mem.trimEnd(u8, args.items[2], "/");
    try cwd.createDirPath(io, out_dir);

    var pages: std.ArrayList(Page) = .empty;
    for (args.items[3..]) |path| {
        const src = try cwd.readFileAlloc(io, path, a, .limited(8 << 20));
        const base = std.fs.path.basename(path);
        const name = base[0 .. base.len - std.fs.path.extension(base).len];
        const t = markdown.title(src);
        if (t.len == 0) {
            std.debug.print("docsite: {s} has no heading to be its title\n", .{path});
            return 1;
        }
        const in_commands = std.mem.indexOf(u8, path, "/commands/") != null;
        try pages.append(a, .{ .name = name, .dir = if (in_commands) "commands/" else "", .title = t, .src = src });
    }
    // The list beside every page, from the index: a heading starts a
    // group, and a table row that begins with a link to a page puts
    // that page in it, under the link's words.
    var nav: std.ArrayList(u8) = .empty;
    var listed: std.StringHashMapUnmanaged(void) = .empty;
    for (pages.items) |page| {
        if (!std.mem.eql(u8, page.name, "README") or page.dir.len != 0) continue;
        var lines = std.mem.splitScalar(u8, page.src, '\n');
        var group: []const u8 = "";
        var group_said = false;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "## ")) {
                group = std.mem.trim(u8, line[3..], " ");
                group_said = false;
                continue;
            }
            if (!std.mem.startsWith(u8, line, "| [")) continue;
            const close = std.mem.indexOf(u8, line, "](") orelse continue;
            const end = std.mem.indexOfScalarPos(u8, line, close, ')') orelse continue;
            const target = line[close + 2 .. end];
            if (!std.mem.endsWith(u8, target, ".md")) continue;
            const name = target[0 .. target.len - 3];
            if (!group_said) {
                try nav.appendSlice(a, "<h2>");
                try escape(a, &nav, group);
                try nav.appendSlice(a, "</h2>\n");
                group_said = true;
            }
            try nav.appendSlice(a, "<a data-page=\"");
            try nav.appendSlice(a, name);
            try nav.appendSlice(a, "\" href=\"");
            try nav.appendSlice(a, name);
            try nav.appendSlice(a, ".html\">");
            try escape(a, &nav, line[3..close]);
            try nav.appendSlice(a, "</a>\n");
            try listed.put(a, name, {});
        }
    }
    var others = false;
    for (pages.items) |page| {
        if (page.dir.len != 0 or std.mem.eql(u8, page.name, "README") or listed.contains(page.name)) continue;
        if (!others) try nav.appendSlice(a, "<h2>Other pages</h2>\n");
        others = true;
        try nav.appendSlice(a, "<a data-page=\"");
        try nav.appendSlice(a, page.name);
        try nav.appendSlice(a, "\" href=\"");
        try nav.appendSlice(a, page.name);
        try nav.appendSlice(a, ".html\">");
        try escape(a, &nav, page.title);
        try nav.appendSlice(a, "</a>\n");
    }

    for (pages.items) |page| {
        var html: std.ArrayList(u8) = .empty;
        const index = std.mem.eql(u8, page.name, "README");
        try html.appendSlice(a, "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
        try escape(a, &html, page.title);
        if (!index) try html.appendSlice(a, " · moss");
        try html.appendSlice(a, "</title>\n<style>\n" ++ style ++ "</style>\n</head>\n<body>\n<nav>\n<a class=\"home\" href=\"index.html\">moss</a>\n");
        const sub = page.dir.len != 0;
        // The page being read is marked in the list; a command's page
        // marks the reference it is part of.
        const here = if (sub) "commands/README" else page.name;
        const mark = try std.fmt.allocPrint(a, "<a data-page=\"{s}\"", .{here});
        const marked = try std.fmt.allocPrint(a, "<a class=\"here\" data-page=\"{s}\"", .{here});
        try html.appendSlice(a, try std.mem.replaceOwned(u8, a, nav.items, mark, marked));
        try html.appendSlice(a, "</nav>\n<main>\n");
        if (sub and !index) try html.appendSlice(a, "<p class=\"crumb\"><a href=\"index.html\">Commands</a></p>\n");
        try markdown.toHtml(a, &html, page.src, .{ .page_ext = ".html", .up = try std.fmt.allocPrint(a, "{s}/blob/main/", .{repo}), .depth = if (sub) 1 else 0 });
        try html.appendSlice(a, "<footer>The source of this page is <a href=\"");
        try html.appendSlice(a, try std.fmt.allocPrint(a, "{s}/blob/main/docs/{s}{s}.md", .{ repo, page.dir, page.name }));
        try html.appendSlice(a, "\">docs/");
        try html.appendSlice(a, page.dir);
        try html.appendSlice(a, page.name);
        try html.appendSlice(a, ".md</a>; inside moss, <code>help ");
        try html.appendSlice(a, if (index and sub) "commands" else if (index) "docs" else page.name);
        try html.appendSlice(a, "</code> shows the same page.</footer>\n</main>\n");
        if (std.mem.indexOf(u8, html.items, "<pre class=\"mermaid\">") != null) try html.appendSlice(a, mermaid);
        try html.appendSlice(a, "</body>\n</html>\n");
        // A link to an index by its source's name is a link to index.html.
        var fixed = try std.mem.replaceOwned(u8, a, html.items, "README.html", "index.html");
        // A page in a folder reaches the list's pages, and the way
        // home, one folder up; its own crumb stays beside it.
        if (sub) {
            const nav_end = std.mem.indexOf(u8, fixed, "</nav>") orelse 0;
            const up_nav = try std.mem.replaceOwned(u8, a, fixed[0..nav_end], "href=\"", "href=\"../");
            fixed = try std.mem.concat(a, u8, &.{ up_nav, fixed[nav_end..] });
            try cwd.createDirPath(io, try std.fmt.allocPrint(a, "{s}/commands", .{out_dir}));
        }
        const file = try std.fmt.allocPrint(a, "{s}/{s}{s}.html", .{ out_dir, page.dir, if (index) "index" else page.name });
        try cwd.writeFile(io, .{ .sub_path = file, .data = fixed });
    }
    // No Jekyll pass on the host: the files are the site as written.
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/.nojekyll", .{out_dir}), .data = "" });
    std.debug.print("docsite: {d} pages in {s}\n", .{ pages.items.len, out_dir });
    return 0;
}

fn escape(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, c),
    };
}

const mermaid =
    \\<script type="module">
    \\import mermaid from "https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.esm.min.mjs";
    \\mermaid.initialize({ startOnLoad: true, theme: matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "neutral" });
    \\</script>
    \\
;

const style =
    \\:root { --bg: #fbfbf9; --fg: #1d2127; --muted: #5d6673; --line: #dcdfe4; --code: #f0f1ee; --link: #1f6f54; }
    \\@media (prefers-color-scheme: dark) {
    \\  :root { --bg: #16191d; --fg: #dfe3e8; --muted: #98a2b0; --line: #2c323a; --code: #1f242a; --link: #6fcf9f; }
    \\}
    \\* { box-sizing: border-box; }
    \\body { margin: 0; background: var(--bg); color: var(--fg); font: 16px/1.6 system-ui, sans-serif; display: flex; min-height: 100vh; }
    \\nav { flex: 0 0 15rem; padding: 1.5rem 1rem; border-right: 1px solid var(--line); position: sticky; top: 0; align-self: flex-start; max-height: 100vh; overflow-y: auto; }
    \\nav .home { font-weight: 700; font-size: 1.25rem; color: var(--fg); text-decoration: none; }
    \\nav h2 { font-size: .75rem; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); border: 0; margin: 1.5rem .5rem .4rem; padding: 0; }
    \\nav a[data-page] { display: block; padding: .2rem .5rem; border-radius: 6px; color: var(--muted); text-decoration: none; }
    \\nav a[data-page]:hover, nav a.here { color: var(--fg); background: var(--code); }
    \\main { flex: 1 1 auto; min-width: 0; max-width: 78rem; padding: 2rem 2.5rem 4rem; }
    \\main > p, main > ul, main > ol, main > blockquote, main > h1, main > h2, main > h3, main > footer { max-width: 50rem; }
    \\.crumb { margin: 0 0 .5rem; font-size: .9rem; }
    \\h1, h2, h3 { line-height: 1.25; margin: 2rem 0 .75rem; }
    \\h1 { font-size: 2rem; margin-top: 0; }
    \\h2 { font-size: 1.4rem; padding-bottom: .3rem; border-bottom: 1px solid var(--line); }
    \\h3 { font-size: 1.1rem; }
    \\a { color: var(--link); }
    \\code { font: .9em ui-monospace, "IBM Plex Mono", Menlo, monospace; background: var(--code); padding: .1em .3em; border-radius: 4px; }
    \\pre { background: var(--code); padding: 1rem; border-radius: 8px; overflow-x: auto; line-height: 1.45; }
    \\pre code { background: none; padding: 0; }
    \\pre.mermaid { background: none; text-align: center; }
    \\table { border-collapse: collapse; display: block; overflow-x: auto; margin: 1rem 0; }
    \\th, td { border: 1px solid var(--line); padding: .4rem .7rem; text-align: left; vertical-align: top; }
    \\th { background: var(--code); }
    \\blockquote { margin: 1rem 0; padding: .1rem 1rem; border-left: 3px solid var(--line); color: var(--muted); }
    \\li > p { margin: .4rem 0; }
    \\footer { margin-top: 4rem; padding-top: 1rem; border-top: 1px solid var(--line); color: var(--muted); font-size: .9rem; }
    \\@media (max-width: 48rem) {
    \\  body { display: block; }
    \\  nav { position: static; max-height: none; border-right: 0; border-bottom: 1px solid var(--line); }
    \\  nav a[data-page] { display: inline-block; }
    \\  main { padding: 1.5rem 1rem 3rem; }
    \\}
    \\
;
