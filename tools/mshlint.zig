//! mshlint — what the interpreter would only tell you when the line
//! runs, told before. The rules are the lint library's (lib/lint.zig),
//! the same the Editor's checker and the language server run, on mshl's
//! own parser: no second grammar, no C runtime. This tool adds what only
//! a host can: reading files and the modules they `use` from disk, and
//! for a file under conf/units/, conf/session/ or conf/sessiongui/ the
//! unit table's checks (shared/units.zig, which init reads its keys
//! through), each said with `unit: ` before it.
//!
//! Usage: mshlint FILE...  |  mshlint --stdin [NAME]. Diagnostics are
//! `path:line:col: message`; the exit code is 1 if there were any.

const std = @import("std");
const mshl = @import("mshl");
const lintlib = @import("mshlintlib");
const shared = @import("shared");

pub const Lint = lintlib.For(mshl);
pub const Rule = lintlib.Rule;
pub const Severity = lintlib.Severity;

/// A unit file is read as init reads it, by the unit table
/// (shared/units.zig) the Editor's checker uses too.
const Units = shared.units.Reader(mshl);

pub const Diag = struct {
    line: u32,
    col: u32,
    /// The byte range the diagnostic covers.
    start: u32,
    end: u32,
    severity: Severity,
    /// The library's rule, or `unit` for the unit table's checks.
    rule: []const u8,
    msg: []const u8,
};

// ------------------------------------------------------------- modules

var loader_io: std.Io = undefined;
var disk_on = false;

/// Have modules read from disk (the command-line tool, and the language
/// server, whose files are named by `file://` addresses).
pub fn modulesFromDisk(io: std.Io) void {
    loader_io = io;
    disk_on = true;
}

/// The modules option for a file, when reading from disk is on.
pub fn modules() ?lintlib.Modules {
    return if (disk_on) .{ .load = loadFromDisk } else null;
}

/// A module's file. What is written after `use` is a path in the view a
/// program is given, or a bare name the store resolves; on disk the
/// view's top is some folder above the file (`boot/` for
/// `boot/scripts/x.msh`), and the store's modules are
/// `lib/msh/NAME.msh`. So: every folder from the file's own upward, the
/// first where the module is found.
fn loadFromDisk(_: ?*anyopaque, a: std.mem.Allocator, from_named: []const u8, module: []const u8) ?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const bare = std.mem.indexOfScalar(u8, module, '/') == null;
    const from = if (std.mem.startsWith(u8, from_named, "file://")) from_named["file://".len..] else from_named;
    var dir: []const u8 = std.fs.path.dirname(from) orelse "";
    while (true) {
        const candidate = (if (bare)
            std.fs.path.join(a, &.{ dir, "lib", "msh", std.fmt.allocPrint(a, "{s}.msh", .{module}) catch return null })
        else
            std.fs.path.join(a, &.{ dir, module })) catch return null;
        if (cwd.readFileAlloc(loader_io, candidate, a, .limited(4 << 20))) |text| return text else |_| {}
        // Above a path given from where the tool was run (`main.msh`,
        // run in its own folder) are that folder's parents.
        if (std.fs.path.isAbsolute(dir)) {
            dir = std.fs.path.dirname(dir) orelse return null;
        } else if (dir.len == 0 or std.mem.endsWith(u8, dir, "..")) {
            if (dir.len >= 8 * 3 - 1) return null; // eight folders up is far enough
            dir = (if (dir.len == 0) a.dupe(u8, "..") else std.fs.path.join(a, &.{ dir, ".." })) catch return null;
        } else dir = std.fs.path.dirname(dir) orelse "";
    }
}

// ---------------------------------------------------------------- lint

fn lineCol(src: []const u8, at: usize) struct { line: u32, col: u32 } {
    var line: u32 = 1;
    var col: u32 = 1;
    for (src[0..@min(at, src.len)]) |ch| {
        if (ch == '\n') {
            line += 1;
            col = 1;
        } else col += 1;
    }
    return .{ .line = line, .col = col };
}

/// Lint `src` (from `path`, which decides whether it is a unit file and
/// where its modules are looked for): every problem, in source order.
pub fn lint(a: std.mem.Allocator, path: []const u8, src: []const u8) ![]Diag {
    var out: std.ArrayList(Diag) = .empty;
    const an = try Lint.analyze(a, src, .{ .path = path, .modules = modules(), .max = std.math.maxInt(usize) });
    for (an.problems) |p| {
        const lc = lineCol(src, p.start);
        try out.append(a, .{ .line = lc.line, .col = lc.col, .start = @intCast(p.start), .end = @intCast(p.end), .severity = p.severity, .rule = p.rule.name(), .msg = p.msg });
    }
    // A unit file that parses is then read as init reads it.
    if (an.parsed and shared.units.isUnitPath(path)) {
        const problems = try Units.check(a, src, .{ .session = shared.units.isSessionPath(path), .name = shared.units.nameOf(path) });
        for (problems) |p| {
            const lc = lineCol(src, p.start);
            try out.append(a, .{
                .line = lc.line,
                .col = lc.col,
                .start = @intCast(p.start),
                .end = @intCast(p.end),
                .severity = if (p.severity == .err) .err else .warn,
                .rule = "unit",
                .msg = try std.fmt.allocPrint(a, "unit: {s}", .{p.msg}),
            });
        }
    }
    std.mem.sort(Diag, out.items, {}, struct {
        fn lt(_: void, x: Diag, y: Diag) bool {
            return x.line < y.line or (x.line == y.line and x.col < y.col);
        }
    }.lt);
    return out.items;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const a = init.arena.allocator();
    modulesFromDisk(io);
    var files: std.ArrayList([]const u8) = .empty;
    var stdin: ?[]const u8 = null;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--stdin")) {
            stdin = if (it.next()) |n| try a.dupe(u8, n) else "<stdin>";
        } else try files.append(a, try a.dupe(u8, arg));
    }
    if (stdin == null and files.items.len == 0) {
        std.debug.print("usage: mshlint FILE...  |  mshlint --stdin [NAME]\n", .{});
        return 2;
    }
    var wbuf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &wbuf);
    defer w.interface.flush() catch {};
    var count: usize = 0;
    const cwd = std.Io.Dir.cwd();
    if (stdin) |name| {
        var rbuf: [4096]u8 = undefined;
        var reader = std.Io.File.stdin().reader(io, &rbuf);
        const src = try reader.interface.allocRemaining(a, .unlimited);
        count += try emit(&w.interface, name, try lint(a, name, src));
    }
    for (files.items) |path| {
        const src = cwd.readFileAlloc(io, path, a, .limited(16 << 20)) catch {
            try w.interface.print("{s}: cannot read\n", .{path});
            count += 1;
            continue;
        };
        count += try emit(&w.interface, path, try lint(a, path, src));
    }
    return if (count > 0) 1 else 0;
}

fn emit(w: *std.Io.Writer, path: []const u8, diags: []const Diag) !usize {
    for (diags) |d| try w.print("{s}:{d}:{d}: {s}\n", .{ path, d.line, d.col, d.msg });
    return diags.len;
}

// ------------------------------------------------------------------ tests
//
// The rules themselves are tested where they are, lib/lint_test.zig
// (`zig build test`); these are the tool's: its output, unit files, and
// a module read from disk.

fn expectDiags(path: []const u8, src: []const u8, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diags = try lint(arena.allocator(), path, src);
    var got: std.Io.Writer.Allocating = .init(arena.allocator());
    try emitAll(&got.writer, path, diags);
    var want: std.Io.Writer.Allocating = .init(arena.allocator());
    for (expected) |e| try want.writer.print("{s}\n", .{e});
    try std.testing.expectEqualStrings(want.written(), got.written());
}

fn emitAll(w: *std.Io.Writer, path: []const u8, diags: []const Diag) !void {
    _ = try emit(w, path, diags);
}

test "clean code says nothing; a problem is path:line:col: message" {
    try expectDiags("test.msh",
        \\let n = 3
        \\def double [x: int] -> int { $x * 2 }
        \\double $n
        \\
    , &.{});
    try expectDiags("test.msh",
        \\echo $nope
        \\def f [a] { let spare = 1; $a }
        \\[1, 2] | first "two"
        \\
    , &.{
        "test.msh:1:6: $nope is not bound anywhere in scope",
        "test.msh:2:17: let spare is never used",
        "test.msh:3:16: first: count is two, not int",
    });
}

test "syntax errors are located, and the rules wait for a whole program" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diags = try lint(arena.allocator(), "t.msh", "echo $nope\nlet x = (1 + \n");
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqualStrings("syntax", diags[0].rule);
    try std.testing.expectEqual(@as(u32, 2), diags[0].line);
}

test "unit files: the loader's keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diags = try lint(arena.allocator(), "boot/conf/units/x.msh",
        \\# a unit
        \\{ image: fs, args: 1, give: [{ tag: view, fs: "" }] }
        \\
    );
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqualStrings("unit: `args` is not a key of a unit file (init ignores it); did you mean `arg`?", diags[0].msg);
    try std.testing.expectEqual(@as(u32, 2), diags[0].line);
    try std.testing.expectEqual(@as(u32, 14), diags[0].col);
    // The table's kinds and closed sets: a wrong kind, a word outside
    // its set, a give's key, each a warning or (a refusal) an error.
    const more = try lint(arena.allocator(), "boot/conf/units/x.msh", "{ image: fss, essential: 1, give: [{ tag: viwe, fs: \"\" }] }\n");
    try std.testing.expectEqual(@as(usize, 3), more.len);
    try std.testing.expectEqualStrings("unit: `fss` is not an image in the boot archive (init refuses the unit file); did you mean `fs`?", more[0].msg);
    try std.testing.expect(more[0].severity == .err);
    try std.testing.expectEqualStrings("unit: `essential` takes `true` or `false`; init ignores it", more[1].msg);
    try std.testing.expectEqualStrings("unit: `viwe` is not a capability tag (init does not make this give); did you mean `view`?", more[2].msg);
    const none = try lint(arena.allocator(), "boot/scripts/x.msh", "{ image: fs, args: 1 }\n");
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "a session's shell unit is handed the system store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const bad = try lint(arena.allocator(), "boot/conf/sessiongui/terminal.msh", "{ image: shell, give: [{ tag: console, unit: sterm }, { tag: view, fs: \"\" }] }\n");
    try std.testing.expectEqual(@as(usize, 1), bad.len);
    try std.testing.expect(std.mem.indexOf(u8, bad[0].msg, "without the system store") != null);
    try std.testing.expectEqual(@as(u32, 10), bad[0].col);
    const good = try lint(arena.allocator(), "boot/conf/session/msh.msh", "{ image: shell, give: [{ tag: view, fs: \"\" }, { tag: store, session: true }] }\n");
    try std.testing.expectEqual(@as(usize, 0), good.len);
    // A system shell holds the volume, whose img/ is the system's store.
    const system = try lint(arena.allocator(), "boot/conf/units/msh.msh", "{ image: shell, give: [{ tag: view, fs: \"\" }] }\n");
    try std.testing.expectEqual(@as(usize, 0), system.len);
}

test "application metadata unit keys are explicit and required" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const good = try lint(arena.allocator(), "boot/conf/sessiongui/editor.msh", "{ image: medit, app: { name: Editor, description: \"Edit text\", icon: file, window: Editor, dock: true, order: 50 } }\n");
    try std.testing.expectEqual(@as(usize, 0), good.len);
    const bad = try lint(arena.allocator(), "boot/conf/units/editor.msh", "{ image: medit, app: { name: Editor, description: \"Edit text\", icon: file, windo: Editor } }\n");
    try std.testing.expectEqual(@as(usize, 2), bad.len);
    try std.testing.expectEqualStrings("unit: `app` needs `window` (init refuses the unit file without it)", bad[0].msg);
    try std.testing.expectEqualStrings("unit: `windo` is not a key of `app` (init refuses the unit file); did you mean `window`?", bad[1].msg);
}

test "a module's function is read from disk: lib/msh/NAME.msh above the file" {
    modulesFromDisk(std.testing.io);
    defer disk_on = false;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // boot/scripts/x.msh: `use math` is found as lib/msh/math.msh from
    // the repository's top, and its `clamp` does nothing outside.
    const src = "let m = (use math)\nls | map { $m.clamp $it 0 9 } | first 3\n";
    try std.testing.expectEqual(@as(usize, 0), (try lint(arena.allocator(), "boot/scripts/x.msh", src)).len);
    // A module that is not there says nothing.
    try std.testing.expectEqual(@as(usize, 0), (try lint(arena.allocator(), "boot/scripts/x.msh", "let m = (use no-such)\nls | map { $m.tidy $it } | first 3\n")).len);
}
