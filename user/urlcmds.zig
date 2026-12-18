//! The address bar's commands (lib/urlbar.zig): how a URL is shown,
//! whether typing is an address or a search, a search engine's query
//! URL and a custom engine's template checked, and the browser's
//! history read, written and searched. In every program that runs a
//! script: they ask nothing of anything, and nothing leaves the
//! program (the suggestions are made from what the script hands over).

const std = @import("std");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const urlbar = mosslib.urlbar;
const Value = mshl.Value;

pub const command_names = [_][]const u8{ "url-shown", "url-typed", "url-search", "search-engine-check", "history-read", "history-write", "history-line", "url-suggest", "web-agent" };

const shown_shape = mshl.shapeOf(urlbar.Shown);
const typed_shape = mshl.shapeOf(urlbar.Guess);
const check_result = mshl.resultShape(.string, mshl.shapeOf(urlbar.TemplateFault));
const Read = struct { entries: []const urlbar.Entry, lines: u32 };
const read_shape = mshl.shapeOf(Read);
const suggest_shape = mshl.shapeOf([]const urlbar.Suggestion);

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn signature(name: []const u8) ?mshl.Signature {
    if (is(name, "url-shown")) return .{ .params = &.{ .{ .name = "url", .shape = .string }, .{ .name = "options", .shape = .record, .optional = true } }, .ret = shown_shape };
    if (is(name, "url-typed")) return .{ .params = &.{.{ .name = "text", .shape = .string }}, .ret = typed_shape };
    if (is(name, "url-search")) return .{ .params = &.{ .{ .name = "template", .shape = .string }, .{ .name = "query", .shape = .string } }, .ret = .string };
    if (is(name, "search-engine-check")) return .{ .params = &.{.{ .name = "template", .shape = .string }}, .ret = check_result };
    if (is(name, "history-read")) return .{ .params = &.{.{ .name = "text", .shape = .string }}, .ret = read_shape };
    if (is(name, "history-write")) return .{ .params = &.{.{ .name = "entries", .shape = .any }}, .ret = .string };
    if (is(name, "history-line")) return .{ .params = &.{ .{ .name = "url", .shape = .string }, .{ .name = "title", .shape = .string }, .{ .name = "visits", .shape = .int } }, .ret = .string };
    if (is(name, "web-agent")) return .{ .ret = .string };
    if (is(name, "url-suggest")) return .{ .params = &.{ .{ .name = "text", .shape = .string }, .{ .name = "history", .shape = .any }, .{ .name = "bookmarks", .shape = .any }, .{ .name = "limit", .shape = .int, .optional = true } }, .ret = suggest_shape };
    return null;
}

/// The items of a list of records, or the rows of a table, as records.
fn records(a: std.mem.Allocator, v: Value) ![]mshl.Record {
    switch (v) {
        .list => |l| {
            var out: std.ArrayList(mshl.Record) = .empty;
            for (l) |x| if (x == .record) try out.append(a, x.record);
            return out.items;
        },
        .table => |tb| {
            const out = try a.alloc(mshl.Record, tb.rows.len);
            for (out, 0..) |*r, i| r.* = tb.row(i);
            return out;
        },
        else => return &.{},
    }
}

fn str(r: mshl.Record, key: []const u8) []const u8 {
    const v = r.get(key) orelse return "";
    return if (v == .str) v.str else "";
}

fn int(r: mshl.Record, key: []const u8) u32 {
    const v = r.get(key) orelse return 0;
    return if (v == .int and v.int >= 0) @intCast(@min(v.int, std.math.maxInt(u32))) else 0;
}

fn entries(a: std.mem.Allocator, v: Value) ![]urlbar.Entry {
    const rs = try records(a, v);
    const out = try a.alloc(urlbar.Entry, rs.len);
    for (rs, out) |r, *e| e.* = .{ .url = str(r, "url"), .title = str(r, "title"), .visits = int(r, "visits"), .last = int(r, "last") };
    return out;
}

/// The scripts a locale's reader is taken to read, by name
/// (`latin`, `cyrillic`, …); Latin when none is given.
fn scriptsOf(a: std.mem.Allocator, opts: ?Value) ![]const urlbar.Script {
    const default = &[_]urlbar.Script{.latin};
    const o = opts orelse return default;
    if (o != .record) return default;
    const list = o.record.get("scripts") orelse return default;
    if (list != .list) return default;
    var out: std.ArrayList(urlbar.Script) = .empty;
    for (list.list) |x| if (x == .str) if (std.meta.stringToEnum(urlbar.Script, x.str)) |s| try out.append(a, s);
    return if (out.items.len == 0) default else out.items;
}

pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value, input: ?Value) mshl.Error!?Value {
    _ = input;
    const a = it.arena;
    if (is(name, "url-shown")) {
        const opts: ?Value = if (args.len > 1) args[1] else null;
        const exception = if (opts) |o| (if (o == .record) (if (o.record.get("exception")) |e| e.asBool() else false) else false) else false;
        const s = try urlbar.show(a, args[0].str, try scriptsOf(a, opts), exception);
        return try mshl.toValue(a, s);
    }
    if (is(name, "url-typed")) return try mshl.toValue(a, try urlbar.guess(a, args[0].str));
    if (is(name, "url-search")) return .{ .str = try urlbar.searchUrl(a, args[0].str, args[1].str) };
    if (is(name, "search-engine-check")) {
        if (urlbar.checkTemplate(args[0].str)) |fault| return try it.mkResult(false, try mshl.toValue(a, fault));
        return try it.mkResult(true, .{ .str = args[0].str });
    }
    if (is(name, "history-read")) {
        // Folded in a scratch arena; only the answer is the script's.
        var scratch = std.heap.ArenaAllocator.init(it.heap);
        defer scratch.deinit();
        const r = urlbar.readHistory(scratch.allocator(), args[0].str) catch return error.OutOfMemory;
        return try mshl.toValue(a, Read{ .entries = r.entries, .lines = r.lines });
    }
    if (is(name, "history-write")) return .{ .str = try urlbar.writeHistory(a, try entries(a, args[0])) };
    if (is(name, "history-line")) {
        var out: std.ArrayList(u8) = .empty;
        try urlbar.writeLine(a, &out, args[0].str, args[1].str, @intCast(std.math.clamp(args[2].int, 0, 1 << 30)));
        return .{ .str = out.items };
    }
    // `web-agent`: who the browser says it is (lib/web/agent.zig), for
    // its About.
    if (is(name, "web-agent")) return .{ .str = mosslib.web.agent.user_agent };
    if (is(name, "url-suggest")) {
        var scratch = std.heap.ArenaAllocator.init(it.heap);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const hist = try entries(sa, args[1]);
        var now: u32 = 0;
        for (hist) |e| now = @max(now, e.last);
        const ms = try records(sa, args[2]);
        const marks = try sa.alloc(urlbar.Mark, ms.len);
        for (ms, marks) |r, *m| m.* = .{ .url = str(r, "url"), .title = str(r, "title") };
        const limit: usize = if (args.len > 3 and args[3] == .int) @intCast(std.math.clamp(args[3].int, 1, 20)) else 6;
        const s = urlbar.suggest(sa, args[0].str, hist, marks, now, limit) catch return error.OutOfMemory;
        return try mshl.toValue(a, s);
    }
    return null;
}
