//! Help: the documentation that ships with the system, for a window.
//!
//! The pages are the ones `help` shows at a shell and the site is
//! built from (`docs/*.md`, in the boot archive, reached through the
//! read-only `docs` view a session is handed). Here they are drawn by
//! the web engine: this program is the page's broker, and for one
//! made-up host it answers a page's requests itself (`webhost.local`),
//! rendering the Markdown as the site's builder does. So a page in
//! Help is a sandboxed page domain like any tab of the browser, and
//! what it can reach is these pages: the program is given no network,
//! and a link that leaves the documentation fails to load and is said
//! to.
//!
//! `help-pages` lists the pages for the window's sidebar and
//! `help-search` finds the ones that say a phrase.
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const markdown = mosslib.markdown;
const Value = mshl.Value;
const fs = @import("fsclient.zig");
const usys = @import("usys.zig");

pub const command_names = [_][]const u8{ "help-pages", "help-search", "help-page-of" };

/// Where the pages are, to a page: a name nothing on a network has.
pub const origin = "http://docs.moss.internal/";

var chan: u64 = 0;
var buf: [*]u8 = undefined;

pub fn setup(docs_view: u64) void {
    if (docs_view == 0) return;
    const attached = fs.attachBuf(docs_view);
    if (attached.va == 0) return;
    // Room for a page's source and for the page made of it, taken now
    // and only by a program that was given the documentation. As two
    // arrays of this file they were 1.3 MB in every script the runner
    // runs, and the scripts whose budgets are sized to the megabyte
    // (a `run` from a shell, Files) no longer started.
    const made = usys.shmCreate((max_source + max_html) / 4096);
    if (made.err != .ok) return;
    const mapped = usys.shmMap(made.data[0]);
    _ = usys.capDrop(made.data[0]);
    if (mapped.err != .ok) return;
    const room: [*]u8 = @ptrFromInt(mapped.data[0]);
    source = room[0..max_source];
    html = room[max_source .. max_source + max_html];
    chan = docs_view;
    buf = @ptrFromInt(attached.va);
}

pub fn available() bool {
    return chan != 0;
}

const max_source = 256 << 10;
const max_html = 1 << 20;
var source: []u8 = &.{};
var html: []u8 = &.{};

/// A page's path as a file's: letters, digits, `-` and `_`, with at
/// most one folder (`commands/ls`). Nothing else is looked for.
fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 80) return false;
    var slashes: usize = 0;
    for (path, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        '/' => {
            slashes += 1;
            if (i == 0 or i + 1 == path.len or slashes > 1) return false;
        },
        else => return false,
    };
    return true;
}

fn readPage(path: []const u8) ?[]const u8 {
    if (chan == 0 or !validPath(path)) return null;
    var name_buf: [96]u8 = undefined;
    const name = std.fmt.bufPrint(&name_buf, "{s}.md", .{path}) catch return null;
    const fd = switch (fs.fsOpen(chan, buf, name, 0)) {
        .fd => |v| v,
        .err => return null,
    };
    defer fs.fsClose(chan, fd);
    var got: usize = 0;
    while (got < source.len) {
        const want = @min(shared.fs_max_io, source.len - got);
        const n = fs.fsReadAt(chan, fd, got, want) orelse return null;
        if (n == 0 or n > want) break;
        @memcpy(source[got .. got + n], buf[0..n]);
        got += n;
    }
    return source[0..got];
}

const style =
    \\body{font:16px/1.55 sans-serif;margin:22px 30px 40px;max-width:880px;color:#1c1f24;background:#ffffff}
    \\h1{font-size:28px;margin:6px 0 14px}h2{font-size:21px;margin:30px 0 8px}h3{font-size:17px;margin:22px 0 6px}
    \\a{color:#1a5fd0}code{font-family:monospace;font-size:14px;background:#eef0f3;padding:1px 4px;border-radius:3px}
    \\pre{background:#eef0f3;padding:12px 14px;overflow:auto;border-radius:6px}pre code{padding:0;background:none}
    \\table{border-collapse:collapse;margin:10px 0}th,td{border:1px solid #cfd4dc;padding:5px 10px;text-align:left;vertical-align:top}
    \\blockquote{border-left:3px solid #cfd4dc;margin-left:0;padding-left:14px}hr{border:0;border-top:1px solid #cfd4dc}
    \\@media (prefers-color-scheme: dark){body{color:#e4e7ec;background:#17191d}a{color:#82b1ff}
    \\code,pre{background:#24272e}th,td{border-color:#3a3f48}blockquote{border-color:#3a3f48}hr{border-color:#3a3f48}}
;

fn document(title_text: []const u8, body: []const u8, body_is_markdown: bool, depth: usize) ?[]const u8 {
    var fba = std.heap.FixedBufferAllocator.init(html);
    const a = fba.allocator();
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "<!doctype html><html><head><meta charset=\"utf-8\"><title>") catch return null;
    escape(a, &out, title_text) catch return null;
    out.appendSlice(a, "</title><style>" ++ style ++ "</style></head><body>") catch return null;
    if (body_is_markdown) {
        markdown.toHtml(a, &out, body, .{ .page_ext = "", .depth = depth }) catch return null;
    } else {
        out.appendSlice(a, body) catch return null;
    }
    out.appendSlice(a, "</body></html>") catch return null;
    return out.items;
}

fn escape(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| switch (c) {
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '&' => try out.appendSlice(a, "&amp;"),
        else => try out.append(a, c),
    };
}

/// The page's path in a URL of ours: what follows the origin, less a
/// fragment and a query; the index for none.
pub fn pathOf(url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, origin)) return null;
    var path = url[origin.len..];
    if (std.mem.indexOfAny(u8, path, "#?")) |cut| path = path[0..cut];
    return if (path.len == 0) "README" else path;
}

/// `webhost.local`: a page asked for `url`. Ours are answered here;
/// anything else is not this program's to answer.
pub const Served = struct { bytes: []const u8, ct: []const u8, status: u64 = 200 };
pub fn serve(url: []const u8) ?Served {
    const path = pathOf(url) orelse return null;
    const ct = "text/html; charset=utf-8";
    if (readPage(path)) |text| {
        const depth: usize = if (std.mem.indexOfScalar(u8, path, '/') != null) 1 else 0;
        const page = document(markdown.title(text), text, true, depth) orelse return .{ .bytes = "<p>This page is too large to show.</p>", .ct = ct, .status = 500 };
        return .{ .bytes = page, .ct = ct };
    }
    // A link out of the pages into the source tree (`../DESIGN.md`),
    // or a page that is not there.
    const gone = if (std.mem.endsWith(u8, path, ".md"))
        "<h1>Not in this system</h1><p>That file is part of the source of moss (its design notes and roadmap), which is not installed with it. It is in the repository the system is built from.</p>"
    else
        "<h1>No such page</h1><p>The documentation has no page of that name.</p>";
    const page = document("Not found", gone, false, 0) orelse gone;
    return .{ .bytes = page, .ct = ct, .status = 404 };
}

// ------------------------------------------------------------ commands

const rows_shape: mshl.Shape = .list;
const pages_shape = blk: {
    const fields = [_]mshl.Shape.Field{ .{ .key = "guides", .shape = .list }, .{ .key = "commands", .shape = .list } };
    break :blk mshl.Shape{ .record_of = &fields };
};

pub fn signature(name: []const u8) ?mshl.Signature {
    if (std.mem.eql(u8, name, "help-pages")) return .{ .ret = pages_shape };
    if (std.mem.eql(u8, name, "help-search")) return .{ .params = &.{.{ .name = "phrase", .shape = .string }}, .ret = rows_shape };
    if (std.mem.eql(u8, name, "help-page-of")) return .{ .params = &.{.{ .name = "url", .shape = .string }}, .ret = .string };
    return null;
}

/// A row for the `list` widget: the page's path as its id, and what
/// to call it.
fn row(it: *mshl.Interp, id: []const u8, title_text: []const u8) mshl.Error!Value {
    const cells = try it.arena.alloc(Value, 1);
    cells[0] = .{ .str = try it.arena.dupe(u8, title_text) };
    const keys = try it.arena.dupe([]const u8, &.{ "id", "cells" });
    const vals = try it.arena.dupe(Value, &.{ .{ .str = try it.arena.dupe(u8, id) }, .{ .list = cells } });
    return .{ .record = .{ .keys = keys, .vals = vals } };
}

/// The names of the `.md` files in a folder of the pages, without the
/// ending, in order. `prefix` is put before each (`commands/`).
fn names(it: *mshl.Interp, dir: []const u8, prefix: []const u8) mshl.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const n = fs.fsList(chan, buf, dir) orelse return list.items;
    var listing = std.mem.tokenizeScalar(u8, try it.arena.dupe(u8, buf[0..@intCast(n)]), '\n');
    while (listing.next()) |name| {
        if (!std.mem.endsWith(u8, name, ".md")) continue;
        const stem = name[0 .. name.len - 3];
        if (std.mem.eql(u8, stem, "README")) continue;
        try list.append(it.arena, try std.mem.concat(it.arena, u8, &.{ prefix, stem }));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn before(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.before);
    return list.items;
}

fn containsFolded(text: []const u8, phrase: []const u8) bool {
    if (phrase.len == 0 or phrase.len > text.len) return false;
    var i: usize = 0;
    while (i + phrase.len <= text.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(text[i .. i + phrase.len], phrase)) return true;
    }
    return false;
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    _ = input;
    if (std.mem.eql(u8, name, "help-page-of")) {
        // The page a URL of ours names, or "" for one that is not ours.
        const path = pathOf(args[0].str) orelse "";
        return .{ .str = try it.arena.dupe(u8, path) };
    }
    const listing = std.mem.eql(u8, name, "help-pages");
    if (!listing and !std.mem.eql(u8, name, "help-search")) return null;
    var guides: std.ArrayList(Value) = .empty;
    var commands: std.ArrayList(Value) = .empty;
    if (chan == 0) {
        if (!listing) return .{ .list = guides.items };
        return try mshl.toValue(it.arena, .{ .guides = guides.items, .commands = commands.items });
    }
    const phrase: []const u8 = if (listing) "" else args[0].str;
    if (!listing and phrase.len == 0) return .{ .list = guides.items };
    // A guide is called by its first heading; a command's page by the
    // command, which is its file's name.
    for (try names(it, "", "")) |path| {
        const text = readPage(path) orelse continue;
        if (!listing and !containsFolded(text, phrase)) continue;
        const t = markdown.title(text);
        try guides.append(it.arena, try row(it, path, if (t.len > 0) t else path));
    }
    for (try names(it, "commands", "commands/")) |path| {
        if (!listing) {
            const text = readPage(path) orelse continue;
            if (!containsFolded(text, phrase)) continue;
        }
        try commands.append(it.arena, try row(it, path, path["commands/".len..]));
    }
    if (listing) return try mshl.toValue(it.arena, .{ .guides = guides.items, .commands = commands.items });
    // Found pages in one list, the guides first.
    try guides.appendSlice(it.arena, commands.items);
    return .{ .list = guides.items };
}
