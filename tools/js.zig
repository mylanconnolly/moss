//! The host `js` runner: `zig build js -- file.js [more.js...]` runs
//! each file as a script in one realm, with `print` on the global. An
//! uncaught exception prints and exits 1. `JS_DUMP=1` prints the
//! bytecode of each file before running it. `JS_MEM=1` compiles each
//! file and runs nothing: what the compile took of the bookkeeping
//! allocator at its peak, what it kept, the cells it made and the time
//! (`JS_EAGER=1` too: every function compiled with its script;
//! `JS_MEM_STATS=1` adds the compiler's and parser's counters and the
//! scratch's peak by phase; `JS_MEM_TRACE=1` prints every allocation,
//! resize and free of 32 KB or more). `JS_NATIVE_PROFILE=1` samples
//! where the native code spends its time (`tools/nativeprof.zig`, read
//! with `tools/nativeprof.py`; build with `-Dframe-pointers`).
const std = @import("std");
const mosslib = @import("mosslib");
const js = mosslib.js;
const nativeprof = @import("nativeprof.zig");
const Vm = js.vm.Vm;
const Value = js.vm.Value;

var io: std.Io = undefined;

fn print(vm: *Vm, _: Value, args: []const Value, _: Value) js.vm.Error!Value {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(vm.meta);
    for (args, 0..) |a, i| {
        if (i > 0) try out.append(vm.meta, ' ');
        const s = try vm.toString(a);
        const u = try vm.utf8(s, vm.meta);
        defer vm.meta.free(u);
        try out.appendSlice(vm.meta, u);
    }
    std.debug.print("{s}\n", .{out.items});
    return Value.undefined_;
}

fn exceptionText(vm: *Vm, gpa: std.mem.Allocator) []const u8 {
    const s = vm.toString(vm.exception) catch return "?";
    return vm.utf8(s, gpa) catch "?";
}

/// Modules relative to the referrer's directory, or the working
/// directory; the name is the normalized path (one record per file).
fn hostLoad(vm: *Vm, referrer: ?[]const u8, specifier: []const u8) js.vm.Error!?js.module.Loaded {
    const gpa = vm.meta;
    var path: std.ArrayList(u8) = .empty;
    defer path.deinit(gpa);
    const relative = std.mem.startsWith(u8, specifier, "./") or std.mem.startsWith(u8, specifier, "../");
    if (relative and referrer != null) {
        const ref = referrer.?;
        if (std.mem.lastIndexOfScalar(u8, ref, '/')) |i| try path.appendSlice(gpa, ref[0..i]);
    }
    // Resolve the specifier's segments onto the directory.
    var it = std.mem.splitScalar(u8, specifier, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (std.mem.lastIndexOfScalar(u8, path.items, '/')) |i| path.shrinkRetainingCapacity(i) else path.clearRetainingCapacity();
            continue;
        }
        if (path.items.len > 0 or specifier[0] == '/') try path.append(gpa, '/');
        try path.appendSlice(gpa, seg);
    }
    const src = std.Io.Dir.cwd().readFileAlloc(io, path.items, gpa, .limited(64 << 20)) catch return null;
    return .{ .name = try gpa.dupe(u8, path.items), .source = src };
}

/// The bookkeeping allocator, counted: bytes live now and at the peak.
const Counting = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    biggest: usize = 0,
    fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grew(c: *Counting, n: usize) void {
        c.live += n;
        c.peak = @max(c.peak, c.live);
    }
    fn alloc(ctx: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const r = c.child.rawAlloc(n, al, ra) orelse return null;
        c.grew(n);
        if (n > c.biggest) {
            c.biggest = n;
        }
        if (std.c.getenv("JS_MEM_TRACE") != null and n >= 32 << 10) std.debug.print("alloc {d} KB live {d} KB\n", .{ n / 1024, c.live / 1024 });
        return r;
    }
    fn resize(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.child.rawResize(m, al, n, ra)) return false;
        if (std.c.getenv("JS_MEM_TRACE") != null and n >= 32 << 10) std.debug.print("resize {d}->{d} KB\n", .{ m.len / 1024, n / 1024 });
        c.live -= m.len;
        c.grew(n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const r = c.child.rawRemap(m, al, n, ra) orelse return null;
        c.live -= m.len;
        c.grew(n);
        return r;
    }
    fn free(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.child.rawFree(m, al, ra);
        if (std.c.getenv("JS_MEM_TRACE") != null and m.len >= 32 << 10) std.debug.print("free {d} KB\n", .{m.len / 1024});
        c.live -= m.len;
    }
};

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    // JS_NATIVE_PROFILE=1: the native sampling profiler over the whole
    // run (tools/nativeprof.zig; JS_NATIVE_PROFILE_HZ, _OUT).
    const native = nativeprof.startFromEnv("JS");
    defer if (native) nativeprof.stopFromEnv("JS", init.gpa, io);
    if (std.c.getenv("JS_MEM") != null) return memMain(init);
    const gpa = init.gpa;
    var args: std.ArrayList([]const u8) = .empty;
    var ait = std.process.Args.Iterator.init(init.minimal.args);
    while (ait.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));
    if (args.items.len < 2) {
        std.debug.print("usage: js file.js [more.js...]\n", .{});
        return 2;
    }
    // JS_REGION_MB: the cell heap's size (256 by default; a page's is 16).
    const region_mb: usize = if (std.c.getenv("JS_REGION_MB")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 256;
    const region = try gpa.alloc(u8, region_mb << 20);
    defer gpa.free(region);
    const vm = try gpa.create(Vm);
    defer gpa.destroy(vm);
    try vm.init(region, gpa);
    defer vm.deinit();
    _ = try vm.defineNative(vm.global, "print", 1, print);
    vm.host_load = hostLoad;
    vm.host_now = hostNow;
    const dump = std.c.getenv("JS_DUMP") != null;
    js.interp.trace_enabled = std.c.getenv("JS_TRACE") != null;
    js.interp.slow_dispatch = js.interp.trace_enabled;
    vm.heap.stress = std.c.getenv("JS_GC_STRESS") != null;
    // JS_NOSCAN=1: no native-stack scan (unsafe; to see what it keeps).
    if (std.c.getenv("JS_NOSCAN") != null) vm.heap.stack_hi = 0;
    // JS_STATS=1: the heap's collections and live bytes at the end.
    defer if (std.c.getenv("JS_STATS") != null) std.debug.print("js: {d} collections, {d} KB live of {d}, top {d} KB\n", .{ vm.heap.collections, vm.heap.live_bytes / 1024, region.len / 1024, vm.heap.top / 1024 });
    // `performance.now()` and `console.log`, as a page and the script
    // domain have them (the benchmarks under bench/js use both).
    const perf = try vm.newObject();
    _ = try vm.defineNative(perf, "now", 0, perfNow);
    try vm.defineValue(vm.global, "performance", perf.asValue(), .hidden);
    const console = try vm.newObject();
    _ = try vm.defineNative(console, "log", 1, print);
    try vm.defineValue(vm.global, "console", console.asValue(), .hidden);
    // JS_PROFILE=1: the engine's sampling profiler over the whole run,
    // its report at the end (JS_PROFILE_US: the period, 100 by default;
    // JS_PROFILE_TOP: rows per table, 25).
    var prof: ?js.profile.Profiler = null;
    if (std.c.getenv("JS_PROFILE") != null) {
        const us: u64 = if (std.c.getenv("JS_PROFILE_US")) |v| try std.fmt.parseInt(u64, std.mem.span(v), 10) else 100;
        prof = js.profile.Profiler.init(gpa, monoNs, us * 1000);
        prof.?.count_ics = std.c.getenv("JS_PROFILE_ICS") != null;
        js.interp.count_ics = prof.?.count_ics;
        js.interp.slow_dispatch = js.interp.trace_enabled or js.interp.count_ics;
        prof.?.attach(vm);
    }
    defer if (prof) |*p| {
        const ntop: usize = if (std.c.getenv("JS_PROFILE_TOP")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 25 else 25;
        var aw: std.Io.Writer.Allocating = .init(gpa);
        p.report(vm, &aw.writer, .all, ntop) catch {};
        std.debug.print("{s}", .{aw.written()});
        aw.deinit();
        js.profile.Profiler.detach(vm);
        p.deinit();
    };
    for (args.items[1..]) |path| {
        const src = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |e| {
            std.debug.print("js: cannot read {s}: {s}\n", .{ path, @errorName(e) });
            return 1;
        };
        defer gpa.free(src);
        if (std.mem.endsWith(u8, path, ".mjs")) {
            const p = js.module.runEntry(vm, path, src) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Exception => {
                    std.debug.print("{s}: {s}\n", .{ path, exceptionText(vm, gpa) });
                    return 1;
                },
            };
            vm.runJobs() catch {};
            const pd = Vm.asObject(p).internal(js.vm.PromiseData);
            if (pd.state == 2) {
                vm.exception = pd.result;
                std.debug.print("{s}: uncaught {s}\n", .{ path, exceptionText(vm, gpa) });
                return 1;
            }
            continue;
        }
        const code = js.compiler.compile(gpa, &vm.heap, &vm.strings, src, .{ .name = path, .lazy = std.c.getenv("JS_EAGER") == null }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                std.debug.print("{s}: SyntaxError: {s} (at {d})\n", .{ path, js.compiler.last_error, js.compiler.last_error_at });
                return 1;
            },
        };
        if (dump) {
            var buf: [1 << 16]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            js.bytecode.dump(&w, code, &vm.strings, gpa) catch {};
            std.debug.print("{s}\n", .{w.buffered()});
        }
        _ = js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch |e| switch (e) {
            error.OutOfMemory => {
                std.debug.print("{s}: out of memory\n", .{path});
                return 1;
            },
            error.Exception => {
                const s = vm.toString(vm.exception) catch null;
                const u = if (s) |ss| vm.utf8(ss, gpa) catch "?" else "?";
                std.debug.print("{s}: uncaught {s}\n", .{ path, u });
                return 1;
            },
        };
        vm.runJobs() catch {};
    }
    return 0;
}

fn hostNow() f64 {
    return @floatFromInt(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

fn monoNs() u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn perfNow(_: *Vm, _: Value, _: []const Value, _: Value) js.vm.Error!Value {
    return Value.fromF64(@as(f64, @floatFromInt(monoNs())) / 1e6);
}

/// `JS_MEM=1`: each file compiled in a fresh realm, nothing run.
fn memMain(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    var args: std.ArrayList([]const u8) = .empty;
    var ait = std.process.Args.Iterator.init(init.minimal.args);
    while (ait.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));
    const lazy = std.c.getenv("JS_EAGER") == null;
    std.debug.print("file bytes | peak KB | kept KB | cells KB | scratch KB | ms | peak/B | kept/B ({s})\n", .{if (lazy) "lazy" else "eager"});
    for (args.items[1..]) |path| {
        const src = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |e| {
            std.debug.print("js: cannot read {s}: {s}\n", .{ path, @errorName(e) });
            return 1;
        };
        defer gpa.free(src);
        var counting: Counting = .{ .child = gpa };
        const meta = counting.allocator();
        const region = try gpa.alloc(u8, 256 << 20);
        defer gpa.free(region);
        const vm = try gpa.create(Vm);
        defer gpa.destroy(vm);
        try vm.init(region, meta);
        defer vm.deinit();
        const base_live = counting.live;
        const base_cells = vm.heap.top;
        counting.peak = counting.live;
        counting.biggest = 0;
        const t0 = std.Io.Clock.awake.now(io).nanoseconds;
        js.compiler.stats = .{};
        js.parser.stats = .{};
        const code = js.compiler.compile(meta, &vm.heap, &vm.strings, src, .{ .name = path, .lazy = lazy }) catch
            js.compiler.compile(meta, &vm.heap, &vm.strings, src, .{ .name = path, .lazy = lazy, .module = true }) catch |e| {
                std.debug.print("{s}: {s} {s}\n", .{ path, @errorName(e), js.compiler.last_error });
                continue;
            };
        const t1 = std.Io.Clock.awake.now(io).nanoseconds;
        const peak = counting.peak - base_live;
        const kept = counting.live - base_live;
        const cells = vm.heap.top - base_cells;
        const n = @max(src.len, 1);
        std.debug.print("{d} | {d} | {d} | {d} | {d} | {d} | {d:.1} | {d:.1}  {s}\n", .{ src.len, peak / 1024, kept / 1024, cells / 1024, js.compiler.stats.last_scratch / 1024, @divTrunc(t1 - t0, std.time.ns_per_ms), @as(f64, @floatFromInt(peak)) / @as(f64, @floatFromInt(n)), @as(f64, @floatFromInt(kept)) / @as(f64, @floatFromInt(n)), std.fs.path.basename(path) });
        if (std.c.getenv("JS_MEM_RUN") != null) {
            _ = js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch {};
            vm.heap.collect();
            std.debug.print("  after running and a collection: {d} KB of bookkeeping live\n", .{(counting.live - base_live) / 1024});
        }
        if (std.c.getenv("JS_MEM_STATS") != null) std.debug.print("  biggest {d} KB {any} {any}\n", .{ counting.biggest / 1024, js.compiler.stats, js.parser.stats });
    }
    return 0;
}
