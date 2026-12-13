//! The completion library's tests (lib/complete.zig), apart from it so
//! that it imports no copy of the interpreter of its own: the host tools
//! build it beside their own module of lib/mshl.zig.

const std = @import("std");
const cmp = @import("complete.zig");
const For = cmp.For;
const Result = cmp.Result;
const Options = cmp.Options;
const Context = cmp.Context;
const Candidate = cmp.Candidate;
const Program = cmp.Program;
const index = cmp.index;
const narrow = cmp.narrow;
const matchScore = cmp.matchScore;
const command = cmp.command;
const form = cmp.form;
const T = For(@import("mshl.zig"));

fn labels(r: Result, buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (r.items, 0..) |c, i| {
        if (i > 0) w.writeAll(" ") catch break;
        w.print("{s}:{s}", .{ c.label, c.kind.word() }) catch break;
    }
    return w.buffered();
}

/// Complete where `^` is in `marked` (it is taken out).
fn completeAt(a: std.mem.Allocator, marked: []const u8, opts: Options) !Result {
    const mark = std.mem.indexOfScalar(u8, marked, '^') orelse unreachable;
    const src = try std.mem.concat(a, u8, &.{ marked[0..mark], marked[mark + 1 ..] });
    return T.complete(a, src, mark, opts);
}

test "complete: a command's position offers the language, the text's functions and commands, by family" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [2048]u8 = undefined;
    var r = try completeAt(a, "fil^", .{});
    try std.testing.expectEqual(Context.command, r.context);
    try std.testing.expectEqualStrings("filter:builtin edit-file:command view-file:command", labels(r, &buf));
    try std.testing.expectEqualStrings("Keep the items for which a function is true.", r.items[0].doc);
    try std.testing.expectEqual(@as(usize, 0), r.start);
    try std.testing.expectEqual(@as(usize, 3), r.end);
    // A keyword is a form, with its line from docs/msh.md.
    r = try completeAt(a, "mat^", .{});
    try std.testing.expectEqualStrings("match:keyword", labels(r, &buf));
    try std.testing.expectEqualStrings("Choose by pattern.", r.items[0].doc);
    // A command supplied by a program is tagged with its family.
    r = try completeAt(a, "wifi-sc^", .{});
    try std.testing.expectEqualStrings("wifi-scan:command", labels(r, &buf));
    try std.testing.expectEqualStrings("The network", index.families[r.items[0].family]);
    // After a pipe, a `(`, a `{`, `;`, `=>` or `else`: a stage again.
    for ([_][]const u8{ "ls | fil^", "x (fil^", "map { fil^", "a; fil^", "match 1 { 1 => fil^", "if true { a } else fil^", "ls |\nfil^" }) |m| {
        const rr = try completeAt(a, m, .{});
        try std.testing.expectEqual(Context.command, rr.context);
        try std.testing.expectEqualStrings("filter", rr.items[0].label);
    }
    // A function the text defines comes first; the cursor's own word is
    // replaced whole.
    r = try completeAt(a, "def filed [x] { $x }\nfil^ter", .{});
    try std.testing.expectEqualStrings("filed:function filter:builtin edit-file:command view-file:command", labels(r, &buf));
    try std.testing.expectEqualStrings("def filed [x]", r.items[0].doc);
    try std.testing.expectEqual(@as(usize, 27), r.end);
    // An empty word where a stage starts offers everything.
    r = try completeAt(a, "ls | ^", .{});
    try std.testing.expectEqual(Context.command, r.context);
    try std.testing.expect(r.total > 250);
}

test "complete: a session's own names, typed lines ago (the shell's)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [2048]u8 = undefined;
    const session = [_]cmp.Session{ .{ .name = "total" }, .{ .name = "tidy-up", .function = true }, .{ .name = "count" } };
    // After `$`: every name the session holds, once each (a name the
    // line binds too is the line's).
    var r = try completeAt(a, "echo $to^", .{ .session = &session });
    try std.testing.expectEqualStrings("total:variable", labels(r, &buf));
    try std.testing.expectEqualStrings("bound in this session", r.items[0].doc);
    r = try completeAt(a, "let total = 2; echo $to^", .{ .session = &session });
    try std.testing.expectEqualStrings("total:variable", labels(r, &buf));
    try std.testing.expect(std.mem.startsWith(u8, r.items[0].doc, "let total = 2"));
    // Where a command goes: the session's functions, before the builtins.
    r = try completeAt(a, "ti^", .{ .session = &session });
    try std.testing.expectEqualStrings("tidy-up:function", labels(r, &buf)[0.."tidy-up:function".len]);
    r = try completeAt(a, "cou^", .{ .session = &session });
    for (r.items) |c| try std.testing.expect(!std.mem.eql(u8, c.label, "count") or c.kind != .function);
}

test "complete: names in scope, where they are bound" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [2048]u8 = undefined;
    // A let is visible after its statement, not inside it.
    var r = try completeAt(a, "let total = 1\necho $to^", .{});
    try std.testing.expectEqual(Context.variable, r.context);
    try std.testing.expectEqualStrings("total:variable", labels(r, &buf));
    try std.testing.expectEqualStrings("let total = 1", r.items[0].doc);
    try std.testing.expectEqual(@as(usize, 20), r.start); // after the `$`
    r = try completeAt(a, "let total = $to^", .{});
    try std.testing.expectEqual(@as(usize, 0), r.items.len);
    r = try completeAt(a, "let total = 1; echo $to^", .{});
    try std.testing.expectEqualStrings("total:variable", labels(r, &buf));
    // Parameters inside their function only; `$in` in any function.
    r = try completeAt(a, "def shout [what, loud: bool] {\n  echo $^\n}\necho $", .{});
    try std.testing.expectEqualStrings("args:variable in:variable loud:variable what:variable", labels(r, &buf));
    r = try completeAt(a, "def shout [what, loud: bool] {\n  echo $\n}\necho $^", .{});
    try std.testing.expectEqualStrings("args:variable in:variable", labels(r, &buf));
    // A block given as an argument has `$it` and `$acc`; a control
    // block does not, and what it binds lands in the frame around it.
    r = try completeAt(a, "[1] | map { $i^ }", .{});
    try std.testing.expectEqualStrings("in:variable it:variable", labels(r, &buf));
    r = try completeAt(a, "if true { let inner = 2 }\necho $in^", .{});
    try std.testing.expectEqualStrings("in:variable inner:variable", labels(r, &buf));
    // for, fn parameters, match patterns.
    r = try completeAt(a, "for row in $rows { echo $r^ }", .{});
    try std.testing.expectEqualStrings("row:variable", labels(r, &buf));
    r = try completeAt(a, "let f = fn [step] { $st^ }", .{});
    try std.testing.expectEqualStrings("step:variable", labels(r, &buf));
    r = try completeAt(a, "match [1, 2] { [$head, ..$tail] => $h^ }", .{});
    try std.testing.expectEqualStrings("head:variable", labels(r, &buf));
    // A name inside `${...}` in a string.
    r = try completeAt(a, "let who = 1\necho \"hi ${^}\"", .{});
    try std.testing.expectEqualStrings("args:variable in:variable who:variable", labels(r, &buf));
    r = try completeAt(a, "let who = 1\necho \"hi ${wh^}\"", .{});
    try std.testing.expectEqualStrings("who:variable", labels(r, &buf));
    // An inner binding hides an outer one of the same name.
    r = try completeAt(a, "let x = 1\ndef f [x] { $x^ }", .{});
    try std.testing.expectEqualStrings("x:variable", labels(r, &buf));
    try std.testing.expectEqualStrings("a parameter", r.items[0].doc);
}

test "complete: programs after run and use, from what the caller lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [2048]u8 = undefined;
    const progs = [_]Program{ .{ .name = "hello", .own = true }, .{ .name = "hello" }, .{ .name = "help-tool" }, .{ .name = "mshrun" } };
    var r = try completeAt(a, "run hel^", .{ .programs = &progs });
    try std.testing.expectEqual(Context.program, r.context);
    try std.testing.expectEqualStrings("hello:program help-tool:program", labels(r, &buf));
    try std.testing.expectEqualStrings("a program in your store (img/)", r.items[0].doc);
    r = try completeAt(a, "let m = (use ^", .{ .programs = &progs });
    try std.testing.expectEqual(@as(usize, 3), r.items.len);
    // Not after another command.
    r = try completeAt(a, "echo hel^", .{ .programs = &progs });
    try std.testing.expectEqual(Context.argument, r.context);
    try std.testing.expectEqual(@as(usize, 0), r.items.len);
}

test "complete: nothing where nothing is written by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "# fil^", "echo \"fil^\"", "let fil^", "def fil^", "for fil^", "cat ./fil^", "echo 12^", "x(^y" }) |m| {
        const r = try completeAt(a, m, .{});
        try std.testing.expect(r.context == .none or r.context == .argument);
        try std.testing.expectEqual(@as(usize, 0), r.items.len);
    }
    // A record's field is a seam, not yet answered.
    const r = try completeAt(a, "let r = 1\necho $r.na^", .{});
    try std.testing.expectEqual(Context.field, r.context);
    // A string open on a line above: the next line is still in it.
    const s = try completeAt(a, "echo \"one\nfil^", .{});
    try std.testing.expectEqual(Context.none, s.context);
}

test "complete: filtering and order as the word grows" {
    var items = [_]Candidate{
        .{ .label = "sort", .kind = .builtin },
        .{ .label = "sort-by", .kind = .builtin },
        .{ .label = "sorted", .kind = .variable },
        .{ .label = "Sort", .kind = .command },
        .{ .label = "group-by", .kind = .builtin },
    };
    var buf: [256]u8 = undefined;
    const kept = narrow(&items, "sort");
    var w: std.Io.Writer = .fixed(&buf);
    for (kept) |c| try w.print("{s} ", .{c.label});
    // Exact case first, the word itself before longer ones, then kind.
    try std.testing.expectEqualStrings("sort sorted sort-by Sort ", w.buffered());
    // A `-` part matches after the starts.
    var more = [_]Candidate{ .{ .label = "group-by", .kind = .builtin }, .{ .label = "by-name", .kind = .command } };
    const k2 = narrow(&more, "by");
    try std.testing.expectEqualStrings("by-name", k2[0].label);
    try std.testing.expectEqualStrings("group-by", k2[1].label);
    try std.testing.expectEqual(@as(u8, 0), matchScore("map", "mapx"));
}

test "complete: a filter keeps the commands a host has" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Only = struct {
        fn has(_: *const anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "wifi-scan");
        }
    };
    const r = try completeAt(a, "wifi^", .{ .filter = .{ .ctx = undefined, .has = Only.has } });
    try std.testing.expectEqual(@as(usize, 1), r.items.len);
    try std.testing.expectEqual(@as(usize, 1), r.total);
}

test "complete: every command in the index has a summary and a family" {
    for (index.commands) |e| {
        try std.testing.expect(e.summary.len > 0);
        try std.testing.expect(e.family < index.families.len);
    }
    try std.testing.expect(command("map") != null);
    try std.testing.expect(form("let") != null);
}
