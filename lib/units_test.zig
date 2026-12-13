//! The unit file table's tests (shared/units.zig): its reading, checks
//! and completion need the interpreter, which shared/ does not import,
//! so they are made here with lib/mshl.zig, in a test of their own
//! (`zig build test`).

const std = @import("std");
const shared = @import("shared");
const units = shared.units;
const mshl = @import("mshl.zig");
const complete = @import("complete.zig");
const R = units.Reader(mshl);
const C = complete.For(mshl);

fn problems(a: std.mem.Allocator, src: []const u8) ![]const mshl.Problem {
    return R.check(a, src, .{});
}

fn expectOne(src: []const u8, sev: mshl.Severity, msg: []const u8, at: []const u8) !void {
    return expectAmong(src, 1, sev, msg, at);
}

/// `src` has `n` problems, one of them `msg` at the bytes `at`.
fn expectAmong(src: []const u8, n: usize, sev: mshl.Severity, msg: []const u8, at: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ps = try problems(arena.allocator(), src);
    for (ps) |p| if (std.mem.eql(u8, p.msg, msg)) {
        try std.testing.expectEqual(sev, p.severity);
        try std.testing.expectEqualStrings(at, src[p.start..p.end]);
        if (ps.len == n) return;
    };
    for (ps) |p| std.debug.print("problem: {s}\n", .{p.msg});
    return error.TestExpectedProblem;
}

test "the table: every key has a summary, kinds fit their words, and the names are enums" {
    inline for (.{ &units.unit, &units.give, &units.app, &units.budget, &units.restart, &units.certify }) |shape| {
        for (shape.keys, 0..) |k, i| {
            try std.testing.expect(k.summary.len > 0 and k.summary.len <= 90);
            if (k.words != null) try std.testing.expect(k.kind.item() == .string or k.kind == .boolean_or_string);
            if (k.fields != null) try std.testing.expect(k.kind == .record or k.kind == .records);
            for (shape.keys[0..i]) |e| try std.testing.expect(!std.mem.eql(u8, e.name, k.name));
        }
    }
    try std.testing.expectEqualStrings("image", @tagName(units.Unit.image));
    try std.testing.expectEqualStrings("not_with", @tagName(units.Unit.not_with));
    try std.testing.expect(units.wordIn(&units.tags, "check"));
    try std.testing.expect(units.wordIn(&units.tags, "programs"));
    try std.testing.expect(units.wordIn(&units.images, "shell"));
    try std.testing.expect(units.wordIn(&units.profiles, "editor"));
    try std.testing.expect(units.wordIn(&units.devices, "entropy"));
    try std.testing.expect(!units.wordIn(&units.devices, "none"));
}

test "unread: a key the table has and the source never reads is named" {
    const src =
        \\fn unitKey(r: mshl.Record, comptime k: units.Restart) ?Value { return r.get(@tagName(k)); }
        \\if (unitKey(rs.record, .max)) |m| use(m);
    ;
    try std.testing.expectEqualStrings("period", units.unread(units.Restart, src, "unitKey").?);
    try std.testing.expect(units.unread(units.Restart, src ++ "\nunitKey(r, .period)", "unitKey") == null);
    // Another name that ends in the accessor's is not a read.
    try std.testing.expectEqualStrings("period", units.unread(units.Restart, src ++ "\nmyunitKey(r, .period)", "unitKey").?);
}

test "paths: unit files by their folder" {
    try std.testing.expect(units.isUnitPath("boot/conf/units/gui.msh"));
    try std.testing.expect(units.isUnitPath("conf/sessiongui/medit.msh"));
    try std.testing.expect(units.isUnitPath("notes/conf/units/probe.msh"));
    try std.testing.expect(units.isUnitPath("conf/session/msh.msh"));
    try std.testing.expect(!units.isUnitPath("myconf/units/x.msh"));
    try std.testing.expect(!units.isUnitPath("conf/font.msh"));
    try std.testing.expect(!units.isUnitPath("editor-complete.msh"));
    try std.testing.expect(units.isSessionPath("boot/conf/sessiongui/medit.msh"));
    try std.testing.expect(!units.isSessionPath("boot/conf/units/gui.msh"));
    try std.testing.expectEqualStrings("medit", units.nameOf("boot/conf/sessiongui/medit.msh"));
}

test "suggestions: the nearest key, and none when nothing is near" {
    try std.testing.expectEqualStrings("essential", units.nearest("esential", units.unit.keys).?);
    try std.testing.expectEqualStrings("arg", units.nearest("args", units.unit.keys).?);
    try std.testing.expectEqualStrings("oneshot", units.nearest("onesoht", units.unit.keys).?);
    try std.testing.expect(units.nearest("frobnicate", units.unit.keys) == null);
    try std.testing.expectEqual(@as(usize, 1), units.distance("ab", "ba"));
}

test "check: a sound unit file has no problems" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\# a unit
        \\{
        \\  image:  shell
        \\  budget: { user: 16mb, cpu: "50%" }
        \\  grant:  [log, clock]
        \\  give: [
        \\    { tag: console, unit: cons, optional: true }
        \\    { tag: view, fs: "", ro: false, profiles: [gui, editor] }
        \\    { tag: net, netview: net, allow: 10.0.2.2, port: 80 }
        \\    { secret: conf/fs.key }
        \\    { tag: programs, session: store, names: true, index: 1 }
        \\  ]
        \\  restart: { max: 3, period: 60 }
        \\  not_with: [screen, probe]
        \\  drill: 2
        \\  app: { name: "Shell", description: "A shell", icon: terminal, window: "Shell" }
        \\}
    ;
    const ps = try R.check(arena.allocator(), src, .{ .name = "shell" });
    for (ps) |p| std.debug.print("unexpected: {s}\n", .{p.msg});
    try std.testing.expectEqual(@as(usize, 0), ps.len);
}

test "check: an unknown key, with the key meant" {
    try expectOne("{ image: shell\n  esential: true }\n", .warn, "`esential` is not a key of a unit file (init ignores it); did you mean `essential`?", "esential");
    try expectOne("{ image: shell, frobnicate: 1 }\n", .warn, "`frobnicate` is not a key of a unit file (init ignores it)", "frobnicate");
}

test "check: a wrong kind, and a value outside its set" {
    try expectOne("{ image: shell, essential: yes }\n", .warn, "`essential` takes `true` or `false`; init ignores it", "yes");
    try expectOne("{ image: shel }\n", .err, "`shel` is not an image in the boot archive (init refuses the unit file); did you mean `shell`?", "shel");
    try expectOne("{ image: shell, grant: [log, clok] }\n", .warn, "`clok` is not a grant (init ignores it); did you mean `clock`?", "clok");
    try expectOne("{ image: shell, display: flp }\n", .warn, "`flp` is not a display a boot may choose (no boot can choose it); did you mean `flip`?", "flp");
    try expectOne("{ image: shell, arg: \"one\" }\n", .warn, "`arg` takes a number; init ignores it", "\"one\"");
    try expectOne("{ grant: [log] }\n", .err, "a unit file needs `image` (init refuses the unit file without it)", "{");
}

test "check: a give, nested" {
    try expectOne("{ image: shell, give: [ { tag: consol, unit: cons } ] }\n", .warn, "`consol` is not a capability tag (init does not make this give); did you mean `console`?", "consol");
    // The give is left with no source, which is said too.
    try expectAmong("{ image: shell, give: [ { tag: console, unti: cons } ] }\n", 2, .warn, "`unti` is not a key of a give (init ignores it); did you mean `unit`?", "unti");
    try expectOne("{ image: shell, give: [ { tag: console } ] }\n", .warn, "a give needs what it gives: `unit:`, `fs:`, `session:` ...; init does not make this give", "{");
    {
        // `{ tag: store }` alone is the shell's `run` asking for the store.
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectEqual(@as(usize, 0), (try problems(arena.allocator(), "{ image: shell, give: [ { tag: store } ] }\n")).len);
    }
    try expectOne("{ image: shell, give: [ { unit: cons } ] }\n", .warn, "a give needs `tag:` (or `secret:`, `file:`); init does not make this give", "{");
    try expectOne("{ image: shell, give: [ { tag: view, fs: \"\", pin: 3 } ] }\n", .warn, "`pin` is not read beside `fs`; init ignores it", "pin");
    try expectOne("{ image: shell, give: [ { tag: console, unit: cons, fs: x } ] }\n", .warn, "`fs` is not read: this give's source is `unit`; init ignores it", "fs");
    try expectOne("{ image: shell, give: [ { tag: net, netview: net, allow: example } ] }\n", .warn, "`allow` takes an IPv4 address (10.0.2.2); init does not make this give", "example");
    try expectOne("{ image: shell, give: [ { tag: device, device: gpus } ] }\n", .err, "`gpus` is not a kind of device (the give fails when the unit starts); did you mean `gpu`?", "gpus");
}

test "check: what init refuses of `app`, and a session's grants" {
    try expectAmong("{ image: shell, app: { name: \"A\", description: \"B\", icon: x, windo: \"C\" } }\n", 2, .err, "`windo` is not a key of `app` (init refuses the unit file); did you mean `window`?", "windo");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ps = try R.check(arena.allocator(), "{ image: shell, grant: [introspect, hypervisor], give: [{ tag: store, session: true }] }\n", .{ .session = true });
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expectEqualStrings("a session's init refuses the `hypervisor` grant", ps[0].msg);
    try std.testing.expectEqual(@as(usize, 0), (try R.check(arena.allocator(), "{ image: shell, grant: [introspect, hypervisor] }\n", .{})).len);
}

test "check: a session's shell is handed the system store (moved here from mshlint)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = "{ image: shell, give: [{ tag: console, unit: sterm }, { tag: view, fs: \"\" }] }\n";
    const ps = try R.check(a, bad, .{ .session = true });
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expect(ps[0].severity == .warn);
    try std.testing.expectEqualStrings("shell", bad[ps[0].start..ps[0].end]);
    try std.testing.expect(std.mem.indexOf(u8, ps[0].msg, "without the system store") != null);
    try std.testing.expectEqual(@as(usize, 0), (try R.check(a, "{ image: shell, give: [{ tag: view, fs: \"\" }, { tag: store, session: true }] }\n", .{ .session = true })).len);
    // A system shell holds the volume, whose img/ is the system's store.
    try std.testing.expectEqual(@as(usize, 0), (try R.check(a, "{ image: shell, give: [{ tag: view, fs: \"\" }] }\n", .{})).len);
}

test "check: what is not one record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ps = try problems(arena.allocator(), "[1, 2]\n");
    try std.testing.expectEqual(@as(usize, 1), ps.len);
    try std.testing.expect(ps[0].severity == .err);
}

test "every unit file in the tree checks clean" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var checked: usize = 0;
    for ([_][]const u8{ "boot/conf/units", "boot/conf/session", "boot/conf/sessiongui" }) |dir_path| {
        var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return error.SkipZigTest;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (!std.mem.endsWith(u8, e.name, ".msh")) continue;
            const path = try std.fmt.allocPrint(arena.allocator(), "{s}/{s}", .{ dir_path, e.name });
            const src = try std.Io.Dir.cwd().readFileAlloc(io, path, arena.allocator(), .limited(1 << 20));
            // The token walk matches the parse: every problem has a place.
            var it2 = mshl.Interp.init(arena.allocator(), arena.allocator(), .{ .ctx = &ctx, .call = noHost });
            const v = try it2.parseData(src);
            if (try R.spans(arena.allocator(), src, v) == null) {
                std.debug.print("no positions for {s}\n", .{path});
                return error.TestUnplaced;
            }
            const ps = try R.check(arena.allocator(), src, .{ .session = units.isSessionPath(path), .name = units.nameOf(path) });
            for (ps) |p| std.debug.print("{s}: {s}\n", .{ path, p.msg });
            try std.testing.expectEqual(@as(usize, 0), ps.len);
            checked += 1;
        }
    }
    try std.testing.expect(checked > 200);
}

var ctx: u8 = 0;
fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

fn labelsAt(a: std.mem.Allocator, src_with_caret: []const u8) !complete.Result {
    const at = std.mem.indexOfScalar(u8, src_with_caret, '|').?;
    const src = try std.mem.concat(a, u8, &.{ src_with_caret[0..at], src_with_caret[at + 1 ..] });
    return C.unit(a, src, at, units, .{});
}

fn has(r: complete.Result, label: []const u8) bool {
    for (r.items) |c| if (std.mem.eql(u8, c.label, label)) return true;
    return false;
}

test "completion: top-level keys, a give's keys, tags, words and booleans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try labelsAt(a, "{\n  image: shell\n  ess|\n}\n");
    try std.testing.expectEqual(complete.Context.key, r.context);
    try std.testing.expectEqualStrings("essential", r.items[0].label);
    try std.testing.expectEqual(complete.Kind.key, r.items[0].kind);
    try std.testing.expect(r.items[0].doc.len > 0);
    try std.testing.expectEqualStrings("ess", r.prefix);
    // A key the record has is not offered again.
    r = try labelsAt(a, "{ image: shell\n  |\n}\n");
    try std.testing.expect(!has(r, "image") and has(r, "give") and has(r, "essential"));
    // Inside a give.
    r = try labelsAt(a, "{ image: shell, give: [ { tag: console, un| } ] }\n");
    try std.testing.expect(has(r, "unit") and has(r, "unattended") and !has(r, "image") and !has(r, "tag"));
    // Values: a tag, an image, a grant, a boolean, a display.
    r = try labelsAt(a, "{ image: shell, give: [ { tag: che| } ] }\n");
    try std.testing.expectEqual(complete.Context.value, r.context);
    try std.testing.expectEqualStrings("check", r.items[0].label);
    try std.testing.expectEqual(complete.Kind.value, r.items[0].kind);
    r = try labelsAt(a, "{ image: she|\n}\n");
    try std.testing.expectEqualStrings("shell", r.items[0].label);
    r = try labelsAt(a, "{ image: shell, grant: [log, cl|] }\n");
    try std.testing.expectEqualStrings("clock", r.items[0].label);
    r = try labelsAt(a, "{ image: shell\n  essential: t|\n}\n");
    try std.testing.expectEqualStrings("true", r.items[0].label);
    r = try labelsAt(a, "{ image: shell, display: |}\n");
    try std.testing.expect(has(r, "flip") and has(r, "firmware"));
    // Nothing in a comment, a string, or after a value on its line.
    r = try labelsAt(a, "{ image: shell # ess|\n}\n");
    try std.testing.expectEqual(@as(usize, 0), r.items.len);
    r = try labelsAt(a, "{ image: shell, script: \"ess|\" }\n");
    try std.testing.expectEqual(@as(usize, 0), r.items.len);
    r = try labelsAt(a, "{ image: shell, after: |\n}\n");
    try std.testing.expectEqual(@as(usize, 0), r.items.len);
}
