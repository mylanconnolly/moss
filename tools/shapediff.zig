//! shapediff: shape lib/shape/testdata's corpus runs and compare with the
//! checked-in hb-shape output, printing per-run agreement and, for runs
//! whose name contains the argument, every line that differs.
//! `zig build shapediff -- [run-name-substring] [max-lines]`.
const std = @import("std");
const shape = @import("mosslib").shape;

pub fn main(init: std.process.Init) !u8 {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const filter = args.next();
    if (filter != null and std.mem.eql(u8, filter.?, "--text")) {
        // --text <font path> <ISO script> <ltr|rtl> <text>...: one run, printed.
        const path = args.next() orelse return 2;
        const script = args.next() orelse return 2;
        const dir = args.next() orelse return 2;
        const data = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(64 << 20));
        const f = try shape.font.Font.parse(data);
        while (args.next()) |text| {
            const run = try shape.shape(a, &f, .{ .script = shape.Script.fromIso(script), .direction = if (std.mem.eql(u8, dir, "rtl")) .rtl else .ltr }, text);
            std.debug.print("{s}: {s}\n", .{ text, try shape.corpus.format(a, run, true) });
        }
        return 0;
    }
    const max = if (args.next()) |m| std.fmt.parseInt(usize, m, 10) catch 1000 else 1000;
    var results: std.ArrayList(shape.corpus.RunResult) = .empty;
    try shape.corpus.runAll(a, init.io, &results, .{ .filter = filter, .max_lines = max });
    var tot: usize = 0;
    var ex: usize = 0;
    for (results.items) |r| {
        if (r.skipped) {
            std.debug.print("{s}: skipped\n", .{r.name});
            continue;
        }
        tot += r.total;
        ex += r.exact;
        std.debug.print("{s}: {d}/{d} exact, {d} glyphs+clusters\n", .{ r.name, r.exact, r.total, r.glyphs });
    }
    std.debug.print("total: {d}/{d}\n", .{ ex, tot });
    return 0;
}
