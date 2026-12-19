//! `zig build jsbench [-- NAME...]`: the engine's micro-benchmarks
//! (bench/js/manifest.txt) on the host, ReleaseSafe as the page domain
//! is built, each in a fresh engine: a script benchmark over the script
//! runner domain's heap sizes in a bare realm (`print`, `console.log`, `performance.now`,
//! as the script runner domain has them), a page benchmark in a page
//! with an empty document. Each file prints `bench: script NAME MS ms`;
//! this prints a table of the best of `JSBENCH_RUNS` runs (3).
//! `JSBENCH_SAVE=FILE` writes the results, `JSBENCH_BASE=FILE` compares
//! with ones written before (the ratio column: under 1 is faster), and
//! `JSBENCH_PROFILE=1` prints the engine's profile of each benchmark's
//! last run (DESIGN, "The engine's profiler"); `JSBENCH_NATIVE_PROFILE=1`
//! samples the native code (`tools/nativeprof.zig`).
const std = @import("std");
const mosslib = @import("mosslib");
const nativeprof = @import("nativeprof.zig");
const js = mosslib.js;
const web = mosslib.web;
const heapalloc = mosslib.heapalloc;
const Vm = js.vm.Vm;
const Value = js.vm.Value;
/// The profiler, or a stand-in where the engine has none (a tree from
/// before it, built for a baseline).
const Prof = if (@hasDecl(js, "profile")) js.profile.Profiler else struct {
    count_ics: bool = false,
    fn init(_: std.mem.Allocator, _: *const fn () u64, _: u64) @This() {
        return .{};
    }
    fn attach(_: *@This(), _: *Vm) void {}
    fn detach(_: *Vm) void {}
    fn deinit(_: *@This()) void {}
    fn reportTables(_: *@This(), _: *std.Io.Writer, _: anytype, _: usize) !void {}
};

var io: std.Io = undefined;
var gpa: std.mem.Allocator = undefined;

const Bench = struct { name: []const u8, file: []const u8, page: bool };

/// What a run printed: its `bench:` line's number, or why it had none.
var result_ms: ?f64 = null;
var failure: [256]u8 = undefined;
var failure_len: usize = 0;

fn noteLine(text: []const u8) void {
    if (std.mem.startsWith(u8, text, "bench: ")) {
        // `bench: script NAME NUMBER ms`
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        _ = it.next();
        _ = it.next();
        _ = it.next();
        if (it.next()) |num| result_ms = std.fmt.parseFloat(f64, num) catch null;
        return;
    }
    if (std.c.getenv("JSBENCH_VERBOSE") != null) std.debug.print("  | {s}\n", .{text});
}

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
    noteLine(out.items);
    return Value.undefined_;
}

fn monoNs() u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn perfNow(_: *Vm, _: Value, _: []const Value, _: Value) js.vm.Error!Value {
    return Value.fromF64(@as(f64, @floatFromInt(monoNs())) / 1e6);
}

fn hostNow() f64 {
    return @as(f64, @floatFromInt(monoNs())) / 1e6;
}

fn fail(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&failure, fmt, args) catch failure[0..0];
    failure_len = s.len;
}

fn exceptionText(vm: *Vm, buf: []u8) []const u8 {
    const s = vm.toString(vm.exception) catch return "?";
    return js.builtins.utf8Clip(vm, s, buf);
}

const Heaps = struct {
    region: []align(16) u8,
    meta_buf: []align(16) u8,
    meta: heapalloc.Allocator,
    doc_buf: []align(16) u8,
    doc: heapalloc.Allocator,
    /// A page's heaps for a page benchmark; the script runner domain's
    /// (`user/jsrun.zig`: 8 MB of cells, 12 of bookkeeping) for the rest,
    /// as the machine's `bench script` runs them.
    fn init(page: bool) !Heaps {
        var h: Heaps = undefined;
        h.region = try gpa.alignedAlloc(u8, .@"16", if (page) web.budget.script_cells else 8 << 20);
        h.meta_buf = try gpa.alignedAlloc(u8, .@"16", if (page) web.budget.script_bookkeeping else 12 << 20);
        h.meta = heapalloc.Allocator.init(h.meta_buf);
        h.doc_buf = try gpa.alignedAlloc(u8, .@"16", 32 << 20);
        h.doc = heapalloc.Allocator.init(h.doc_buf);
        return h;
    }
    fn deinit(h: *Heaps) void {
        gpa.free(h.region);
        gpa.free(h.meta_buf);
        gpa.free(h.doc_buf);
    }
};

const PageHost = struct {
    fn log(_: *anyopaque, level: web.script.Level, text: []const u8) void {
        if (level == .err and failure_len == 0) fail("{s}", .{text[0..@min(text.len, 200)]});
        noteLine(text);
    }
};

/// One run of `b` (source `src`) in a fresh engine.
fn runOnce(b: Bench, src: []const u8, prof: ?*Prof) !void {
    result_ms = null;
    failure_len = 0;
    var heaps = try Heaps.init(b.page);
    defer heaps.deinit();
    const vm = try gpa.create(Vm);
    defer gpa.destroy(vm);
    try vm.initWith(heaps.region, heaps.meta.allocator(), .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = heaps.meta_buf.len / 8 });
    defer vm.deinit();
    vm.heap.stack_hi = @frameAddress();
    vm.host_now = hostNow;
    if (prof) |p| p.attach(vm);
    defer if (prof != null) Prof.detach(vm);
    if (!b.page) {
        _ = try vm.defineNative(vm.global, "print", 1, print);
        const console = try vm.newObject();
        _ = try vm.defineNative(console, "log", 1, print);
        try vm.defineValue(vm.global, "console", console.asValue(), .hidden);
        const perf = try vm.newObject();
        _ = try vm.defineNative(perf, "now", 0, perfNow);
        try vm.defineValue(vm.global, "performance", perf.asValue(), .hidden);
        const code = js.compiler.compile(vm.meta, &vm.heap, &vm.strings, src, .{ .name = b.file }) catch |e| {
            fail("compile: {s} {s}", .{ @errorName(e), js.compiler.last_error });
            return;
        };
        _ = js.interp.runScript(vm, code, vm.global.asValue(), null, null, Value.undefined_) catch |e| switch (e) {
            error.OutOfMemory => fail("out of memory", .{}),
            error.Exception => {
                var buf: [200]u8 = undefined;
                fail("uncaught {s}", .{exceptionText(vm, &buf)});
            },
        };
        vm.runJobs() catch {};
        return;
    }
    const doc = try web.html.parse(heaps.doc.allocator(), "<!doctype html><html><head><title>bench</title></head><body></body></html>", .{ .scripting = true });
    var page: web.script.Page = undefined;
    var host_ctx: u8 = 0;
    try page.init(vm, doc, heaps.meta.allocator(), .{ .ctx = @ptrCast(&host_ctx), .log = PageHost.log, .clock = clockMs });
    defer page.deinit();
    page.setViewport(1024, 768);
    try page.setUrl("http://bench.test/index.html");
    page.runSource(src, b.file);
}

fn clockMs() u64 {
    return monoNs() / std.time.ns_per_ms;
}

fn readManifest(text: []const u8, out: *std.ArrayList(Bench)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, t, " \t");
        const name = it.next() orelse continue;
        const file = it.next() orelse continue;
        const page = it.next() orelse "no";
        try out.append(gpa, .{ .name = name, .file = file, .page = std.mem.eql(u8, page, "yes") });
    }
}

fn readBase(path: []const u8, map: *std.StringHashMapUnmanaged(f64)) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const name = it.next() orelse continue;
        const v = std.fmt.parseFloat(f64, it.next() orelse continue) catch continue;
        try map.put(gpa, name, v);
    }
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    // JSBENCH_NATIVE_PROFILE=1: the native sampling profiler over the whole
    // run (tools/nativeprof.zig; _HZ, _OUT; build with -Dframe-pointers
    // for callers).
    const native = nativeprof.startFromEnv("JSBENCH");
    defer if (native) nativeprof.stopFromEnv("JSBENCH", init.gpa, io);
    gpa = init.gpa;
    var names: std.ArrayList([]const u8) = .empty;
    var ait = std.process.Args.Iterator.init(init.minimal.args);
    _ = ait.next();
    while (ait.next()) |a| try names.append(gpa, try gpa.dupe(u8, a));
    const dir = "bench/js";
    const manifest = try std.Io.Dir.cwd().readFileAlloc(io, dir ++ "/manifest.txt", gpa, .limited(1 << 20));
    var benches: std.ArrayList(Bench) = .empty;
    try readManifest(manifest, &benches);
    const runs: usize = if (std.c.getenv("JSBENCH_RUNS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 3 else 3;
    var base: std.StringHashMapUnmanaged(f64) = .empty;
    if (std.c.getenv("JSBENCH_BASE")) |p| try readBase(std.mem.span(p), &base);
    var save: std.ArrayList(u8) = .empty;
    const profiling = std.c.getenv("JSBENCH_PROFILE") != null;
    var failed: u8 = 0;
    var geo_sum: f64 = 0;
    var geo_n: usize = 0;
    std.debug.print("{s:<16} {s:>10} {s:>10} {s:>8}  {s}\n", .{ "benchmark", "ms (best)", "base", "ratio", "runner" });
    for (benches.items) |b| {
        if (names.items.len > 0) {
            var want = false;
            for (names.items) |n| if (std.mem.eql(u8, n, b.name)) {
                want = true;
            };
            if (!want) continue;
        }
        var pbuf: [256]u8 = undefined;
        const path = try std.fmt.bufPrint(&pbuf, dir ++ "/{s}", .{b.file});
        const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20));
        defer gpa.free(src);
        var best: ?f64 = null;
        var k: usize = 0;
        while (k < runs) : (k += 1) {
            var prof: ?Prof = if (profiling and k + 1 == runs) Prof.init(gpa, monoNs, 100_000) else null;
            if (prof) |*p| p.count_ics = std.c.getenv("JSBENCH_PROFILE_ICS") != null;
            if (@hasDecl(js.interp, "count_ics")) {
                js.interp.count_ics = prof != null and prof.?.count_ics;
                js.interp.slow_dispatch = js.interp.count_ics;
            }
            try runOnce(b, src, if (prof) |*p| p else null);
            if (result_ms) |ms| {
                best = if (best) |x| @min(x, ms) else ms;
            } else {
                std.debug.print("{s:<16} failed: {s}\n", .{ b.name, if (failure_len > 0) failure[0..failure_len] else "no `bench:` line" });
                failed = 1;
                break;
            }
            if (prof) |*p| {
                var aw: std.Io.Writer.Allocating = .init(gpa);
                defer aw.deinit();
                // The VM is gone: the report reads only the profile's tables.
                p.reportTables(&aw.writer, .all, 15) catch {};
                std.debug.print("{s}", .{aw.written()});
                p.deinit();
            }
        }
        const ms = best orelse continue;
        try save.print(gpa, "{s} {d:.1}\n", .{ b.name, ms });
        if (base.get(b.name)) |was| {
            const ratio = ms / was;
            geo_sum += @log(ratio);
            geo_n += 1;
            std.debug.print("{s:<16} {d:>10.1} {d:>10.1} {d:>8.2}  {s}\n", .{ b.name, ms, was, ratio, if (b.page) "page" else "script" });
        } else std.debug.print("{s:<16} {d:>10.1} {s:>10} {s:>8}  {s}\n", .{ b.name, ms, "-", "-", if (b.page) "page" else "script" });
    }
    if (geo_n > 0) std.debug.print("geometric mean of the ratios: {d:.3} over {d} benchmarks\n", .{ @exp(geo_sum / @as(f64, @floatFromInt(geo_n))), geo_n });
    if (std.c.getenv("JSBENCH_SAVE")) |p| try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = std.mem.span(p), .data = save.items });
    return failed;
}
