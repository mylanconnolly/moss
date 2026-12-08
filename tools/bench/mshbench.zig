const std = @import("std");
const mshl = @import("mshl");
fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}
var ctx: u8 = 0;
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = init.minimal.args.iterate();
    _ = args.next();
    const src = try std.Io.Dir.cwd().readFileAlloc(init.io, args.next().?, a, .limited(1 << 20));
    var line_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    var it = mshl.Interp.init(line_arena.allocator(), std.heap.page_allocator, .{ .ctx = @ptrCast(&ctx), .call = noHost });
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        _ = line_arena.reset(.free_all);
        const t0 = std.Io.Clock.awake.now(init.io);
        const ok = if (it.run(line)) |_| true else |_| false;
        const t1 = std.Io.Clock.awake.now(init.io);
        const ms = @divTrunc(t0.durationTo(t1).toNanoseconds(), 1_000_000);
        var res: []const u8 = if (ok) std.mem.trimEnd(u8, it.out.items, "\n") else it.err_msg;
        if (res.len > 40) res = res[0..40];
        std.debug.print("{d:>7} ms {d:>9} KB  {s}\n        => {s}{s}\n", .{ ms, line_arena.queryCapacity() / 1024, line[0..@min(line.len, 110)], if (ok) "" else "ERROR: ", res });
    }
}
