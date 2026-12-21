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

const commit = mosslib.commit;

const Heaps = struct {
    region: []align(4096) u8,
    meta_buf: []align(4096) u8,
    meta: heapalloc.Allocator,
    doc_buf: []align(4096) u8,
    doc: heapalloc.Allocator,
    /// A page's heaps are reserves committed as they grow, as in the page
    /// domain (DESIGN, "Committed memory"), through the host's stand-in
    /// (`commit.host`): what a run commits and gives back is counted.
    cells_reg: commit.Region = undefined,
    meta_reg: commit.Region = undefined,
    doc_reg: commit.Region = undefined,
    bits: [3][]u64 = .{ &.{}, &.{}, &.{} },
    /// A page's heaps for a page benchmark; the script runner domain's
    /// (`user/jsrun.zig`: 8 MB of cells, 12 of bookkeeping) for the rest,
    /// as the machine's `bench script` runs them.
    fn init(page: bool) !Heaps {
        var h: Heaps = undefined;
        // JSBENCH_CELLS_KB / JSBENCH_META_KB: other sizes for a page's
        // heaps (a memory case under a quarter of the page's).
        const cells: usize = if (page) envKb("JSBENCH_CELLS_KB") orelse web.budget.script_cells else 8 << 20;
        const meta: usize = if (page) envKb("JSBENCH_META_KB") orelse web.budget.script_bookkeeping else 12 << 20;
        h.region = try gpa.alignedAlloc(u8, .fromByteUnits(commit.page), cells);
        h.meta_buf = try gpa.alignedAlloc(u8, .fromByteUnits(commit.page), meta);
        h.meta = heapalloc.Allocator.init(h.meta_buf);
        h.doc_buf = try gpa.alignedAlloc(u8, .fromByteUnits(commit.page), web.budget.document);
        h.doc = heapalloc.Allocator.init(h.doc_buf);
        h.bits = .{ &.{}, &.{}, &.{} };
        return h;
    }
    /// The page's heaps over reserves (after `init`, in place: the
    /// allocators point at the regions).
    fn back(h: *Heaps) !void {
        for (&h.bits, [_]usize{ h.region.len, h.meta_buf.len, h.doc_buf.len }) |*b, n| b.* = try gpa.alloc(u64, (n / commit.page + 63) / 64);
        h.cells_reg = commit.Region.init(h.region, h.bits[0], &commit.host.ops);
        h.meta_reg = commit.Region.init(h.meta_buf, h.bits[1], &commit.host.ops);
        h.doc_reg = commit.Region.init(h.doc_buf, h.bits[2], &commit.host.ops);
        h.meta = heapalloc.Allocator.initBacked(&h.meta_reg);
        h.doc = heapalloc.Allocator.initBacked(&h.doc_reg);
    }
    fn deinit(h: *Heaps) void {
        gpa.free(h.region);
        gpa.free(h.meta_buf);
        gpa.free(h.doc_buf);
        for (h.bits) |b| gpa.free(b);
    }
};

fn envKb(name: [*:0]const u8) ?usize {
    const v = std.c.getenv(name) orelse return null;
    const kb = std.fmt.parseInt(usize, std.mem.span(v), 10) catch return null;
    return kb << 10;
}

/// The page's bookkeeping heap gives back after each collection, as in
/// the page domain (`user/webpage.zig`'s `metaAfterCollect`).
var bench_meta: ?*heapalloc.Allocator = null;
fn metaAfterCollect(_: *js.heap.Heap) void {
    if (bench_meta) |m| _ = m.trim(@max(4 << 20, m.live / 8));
}

/// The page being run, for the host's hooks.
var cur_vm: ?*Vm = null;
var cur_meta: ?*heapalloc.Allocator = null;
var cur_doc: ?*heapalloc.Allocator = null;

/// A memory case's levels: each `mem:` line the page logs collects and
/// notes the heaps (`JSBENCH_MEM=1` prints them).
/// A `mem+:` line is a level that grows by design (a thread loading
/// more): noted and said, not held to the level after round 2.
const Level = struct { live: usize, largest: usize, free: usize, meta_top: usize, meta_live: usize, ms: f64, grows: bool = false };
var levels: std.ArrayList(Level) = .empty;
var mem_t0: f64 = 0;
var mem_gcs: usize = 0;
var mem_gc_ns: u64 = 0;

fn noteLevel(text: []const u8) void {
    const vm = cur_vm orelse return;
    // The collections since the last line (before this line's own).
    const gcs = vm.heap.collections - mem_gcs;
    const gc_ms = @as(f64, @floatFromInt(vm.heap.gc_ns - mem_gc_ns)) / 1e6;
    if (vm.heap.hold == 0) vm.heap.collect();
    mem_gcs = vm.heap.collections;
    mem_gc_ns = vm.heap.gc_ns;
    const fs = vm.heap.freeStats();
    const m = cur_meta.?;
    const t = hostNow();
    const lv: Level = .{ .live = vm.heap.live_bytes, .largest = fs.largest, .free = fs.free, .meta_top = m.top, .meta_live = m.live, .ms = t - mem_t0, .grows = std.mem.startsWith(u8, text, "mem+: ") };
    mem_t0 = t;
    levels.append(gpa, lv) catch {};
    if (std.c.getenv("JSBENCH_MEM") != null) {
        var rb: [512]u8 = undefined;
        std.debug.print("  {s}: {d:.0} ms ({d} collections, {d:.0} ms); cells {d} KB live of {d}, {d} KB free in {d} runs, largest {d} KB; bookkeeping {s}\n", .{ text, lv.ms, gcs, gc_ms, lv.live / 1024, vm.heap.region.len / 1024, fs.free / 1024, fs.runs, fs.largest / 1024, m.report(&rb) });
    }
}

/// The page's requests (`Host.start`), answered by the pump in turn: a
/// head, the body in chunks the size a network hands over, the end.
const Req = struct { id: u32, url: []const u8, at: usize = 0, head: bool = false };
var reqs: std.ArrayList(Req) = .empty;
var next_req: u32 = 0;

/// The feed's reply: ~700 KB of posts (some text past Latin-1, as a
/// real feed's titles have), made once; its post count and length in
/// UTF-16 units are the page's `__feedPosts` and `__feedChars`.
var feed_body: []const u8 = "";
var feed_posts: usize = 0;
var feed_units: usize = 0;
fn feedBody() []const u8 {
    if (feed_body.len > 0) return feed_body;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    const want: usize = envKb("JSBENCH_FEED_KB") orelse 700 << 10;
    while (out.items.len < want) : (i += 1) {
        out.print(gpa, "<article class=\"post\" data-id=\"t3_{x}\" data-score=\"{d}\"><header><a class=\"author\" href=\"/user/u{d}\">u/someone{d}</a> <time datetime=\"2026-12-19T10:{d:0>2}:00Z\">{d} hours ago</time></header><h2><a href=\"/r/sub/comments/{x}/a_post_title/\">A post title number {d} \u{2014} with a caf\u{e9} and a quote \u{201c}like this\u{201d}</a></h2><div class=\"body\"><p>Lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor incididunt ut labore et dolore magna aliqua. Ut enim ad minim veniam, quis nostrud exercitation ullamco laboris nisi ut aliquip ex ea commodo consequat.</p><p>Duis aute irure dolor in reprehenderit in voluptate velit esse cillum dolore eu fugiat nulla pariatur.</p></div><footer><button type=\"button\" aria-label=\"upvote\">\u{2191}</button> <span>{d}</span> <a href=\"#c{d}\">{d} comments</a></footer></article>\n", .{ i * 7919, i * 13, i, i, i % 60, i % 24, i * 7919, i, i * 3, i, i % 97 }) catch break;
    }
    feed_posts = i;
    feed_body = out.items;
    feed_units = std.unicode.calcUtf16LeLen(feed_body) catch 0;
    return feed_body;
}

/// The chunk sizes a body arrives in, in turn (`JSBENCH_CHUNK` bytes,
/// fixed, instead): what the page domain takes is what has arrived.
const chunk_sizes = [_]usize{ 4096, 2920, 16384, 4096, 1460, 8192, 65536, 4096, 5840, 32768 };
var chunk_turn: usize = 0;

const PageHost = struct {
    fn log(_: *anyopaque, level: web.script.Level, text: []const u8) void {
        if (std.mem.startsWith(u8, text, "mem: ") or std.mem.startsWith(u8, text, "mem+: ")) return noteLevel(text);
        if (level == .err and failure_len == 0) {
            fail("{s}", .{text[0..@min(text.len, 200)]});
            if (std.c.getenv("JSBENCH_MEM") != null) if (cur_doc) |d| {
                var rb: [512]u8 = undefined;
                std.debug.print("  at the failure: document {s}\n", .{d.report(&rb)});
                if (cur_meta) |m| std.debug.print("  at the failure: bookkeeping {s}\n", .{m.report(&rb)});
            };
        }
        noteLine(text);
    }
    fn start(_: *anyopaque, abs_url: []const u8, _: bool, _: []const u8, _: []const u8, _: []const u8, _: bool, _: bool, _: web.script.Creds, _: bool) ?u32 {
        const id = next_req;
        next_req += 1;
        reqs.append(gpa, .{ .id = id, .url = gpa.dupe(u8, abs_url) catch return null }) catch return null;
        return id;
    }
    /// One delivery: the first request's next piece. False when none waits.
    fn pumpOne(page: *web.script.Page) bool {
        if (reqs.items.len == 0) return false;
        const r = &reqs.items[0];
        const body = feedBody();
        if (!r.head) {
            r.head = true;
            page.netDeliver(r.id, .{ .head = .{ .status = 200, .url = r.url, .ct = "text/html; charset=utf-8", .redirected = false } }, false);
            return true;
        }
        if (r.at < body.len) {
            const fixed: ?usize = if (std.c.getenv("JSBENCH_CHUNK")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch null else null;
            const n = @min(body.len - r.at, fixed orelse chunk_sizes[chunk_turn % chunk_sizes.len]);
            chunk_turn += 1;
            const at = r.at;
            r.at += n;
            page.netDeliver(r.id, .{ .chunk = body[at .. at + n] }, false);
            return true;
        }
        const done = reqs.orderedRemove(0);
        gpa.free(done.url);
        page.netDeliver(done.id, .{ .end = null }, false);
        return true;
    }
};

/// One run of `b` (source `src`) in a fresh engine.
fn runOnce(b: Bench, src: []const u8, prof: ?*Prof) !void {
    result_ms = null;
    failure_len = 0;
    var heaps = try Heaps.init(b.page);
    defer heaps.deinit();
    if (b.page) try heaps.back();
    const vm = try gpa.create(Vm);
    defer gpa.destroy(vm);
    try vm.initWith(heaps.region, heaps.meta.allocator(), .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = heaps.meta_buf.len / 8, .backing = if (b.page) &heaps.cells_reg else null });
    if (b.page) {
        bench_meta = &heaps.meta;
        vm.heap.after_collect = metaAfterCollect;
    }
    const c0 = commit.host.commit_calls;
    const d0 = commit.host.decommit_calls;
    const t0 = hostNow();
    defer if (b.page and std.c.getenv("JSBENCH_COMMITS") != null) {
        const secs = @max((hostNow() - t0) / 1000.0, 1e-6);
        const nc = commit.host.commit_calls - c0;
        const nd = commit.host.decommit_calls - d0;
        std.debug.print("  {s}: {d} commits, {d} decommits in {d:.2} s ({d:.0} and {d:.0} a second); cells hold {d} KB (peak {d}), bookkeeping {d} KB (peak {d}), document {d} KB\n", .{ b.name, nc, nd, secs, @as(f64, @floatFromInt(nc)) / secs, @as(f64, @floatFromInt(nd)) / secs, heaps.cells_reg.committed / 1024, heaps.cells_reg.peak / 1024, heaps.meta_reg.committed / 1024, heaps.meta_reg.peak / 1024, heaps.doc_reg.peak / 1024 });
    };
    defer vm.deinit();
    vm.heap.stack_hi = @frameAddress();
    vm.heap.gc_clock = monoNs;
    mem_gcs = 0;
    mem_gc_ns = 0;
    vm.host_now = hostNow;
    // JSBENCH_GC_STRESS=1: a collection at every safe point, freed cells poisoned.
    vm.heap.stress = std.c.getenv("JSBENCH_GC_STRESS") != null;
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
    try page.init(vm, doc, heaps.meta.allocator(), .{ .ctx = @ptrCast(&host_ctx), .log = PageHost.log, .clock = clockMs, .start = PageHost.start });
    defer page.deinit();
    cur_vm = vm;
    cur_meta = &heaps.meta;
    cur_doc = &heaps.doc;
    defer {
        cur_vm = null;
        cur_meta = null;
        for (reqs.items) |r| gpa.free(r.url);
        reqs.clearRetainingCapacity();
    }
    levels.clearRetainingCapacity();
    mem_t0 = hostNow();
    // (After the setup: a collection inside it finds the page half made.)
    vm.heap.stress_alloc = std.c.getenv("JSBENCH_GC_STRESS_ALLOC") != null;
    page.setViewport(1024, 768);
    try page.setUrl("http://bench.test/index.html");
    // A memory case's reply, and how many rounds (`JSBENCH_ROUNDS`).
    _ = feedBody();
    try vm.defineValue(vm.global, "__feedPosts", Value.fromInt(@intCast(feed_posts)), .hidden);
    try vm.defineValue(vm.global, "__feedChars", Value.fromInt(@intCast(feed_units)), .hidden);
    if (std.c.getenv("JSBENCH_ROUNDS")) |v| try vm.defineValue(vm.global, "FEED_ROUNDS", Value.fromInt(std.fmt.parseInt(i32, std.mem.span(v), 10) catch 20), .hidden);
    // JSBENCH_TASKS=N: a memory case's tasks after its rounds (a page
    // left running on a full heap: comments-mem's timers).
    if (std.c.getenv("JSBENCH_TASKS")) |v| try vm.defineValue(vm.global, "FULL_TASKS", Value.fromInt(std.fmt.parseInt(i32, std.mem.span(v), 10) catch 0), .hidden);
    if (std.c.getenv("JSBENCH_HOW")) |v| try vm.defineValue(vm.global, "FEED_HOW", Value.fromInt(std.fmt.parseInt(i32, std.mem.span(v), 10) catch 0), .hidden);
    page.runSource(src, b.file);
    // The page's requests answered and its timers run, to quiet.
    // The document's removed nodes reclaimed as the page domain does
    // after a task (`maybeReclaim`): at twice what was live after the last.
    var turns: usize = 0;
    var reclaim_at: usize = 8 << 20;
    while (turns < 1_000_000) : (turns += 1) {
        if (heaps.doc.live >= reclaim_at) {
            const before = heaps.doc.live;
            const freed = page.reclaim();
            reclaim_at = heaps.doc.live + (8 << 20);
            if (std.c.getenv("JSBENCH_MEM") != null) std.debug.print("  reclaimed {d} nodes: document {d} KB to {d} KB\n", .{ freed, before / 1024, heaps.doc.live / 1024 });
        }
        if (PageHost.pumpOne(&page)) continue;
        const due = page.nextDue() orelse break;
        _ = page.runDue(@max(due, page.now()));
    }
    if (std.c.getenv("JSBENCH_MEM") != null) std.debug.print("  at the end: {d} collections, {d:.0} ms collecting\n", .{ vm.heap.collections, @as(f64, @floatFromInt(vm.heap.gc_ns)) / 1e6 });
    // JSBENCH_CENSUS=1: what is live at the end, by kind, and per node
    // of the document in its tree.
    if (std.c.getenv("JSBENCH_CENSUS") != null) printCensus(vm, &page);
    // A memory case: the level after its last round within reach of the
    // level after its second (what a feed loading forever must keep).
    var grows = false;
    for (levels.items) |lv| grows = grows or lv.grows;
    if (levels.items.len >= 3 and failure_len == 0 and !grows) {
        const two = levels.items[1];
        const last = levels.items[levels.items.len - 1];
        if (last.live > two.live + @max(two.live / 8, 1 << 20)) fail("the cell heap grew: {d} KB live after round 2, {d} KB after round {d}", .{ two.live / 1024, last.live / 1024, levels.items.len });
    }
}

fn printCensus(vm: *Vm, page: *web.script.Page) void {
    const cs = gpa.create(js.heap.Census) catch return;
    defer gpa.destroy(cs);
    vm.census(cs);
    defer cs.deinit();
    const d = page.main_doc;
    var in_tree: usize = 0;
    var id: u32 = 0;
    while (id < d.nodes.len) : (id += 1) {
        if (d.get(id).flags.freed) continue;
        if (d.isConnected(id)) in_tree += 1;
    }
    std.debug.print("  census: {d} nodes in the tree ({d} made); {d} cells, {d} bytes a node in the tree\n", .{ in_tree, d.nodes.len, cs.total_cells / @max(in_tree, 1), cs.total_bytes / @max(in_tree, 1) });
    cs.lines(30, @as(u8, 0), struct {
        fn say(_: u8, text: []const u8) void {
            std.debug.print("  {s}\n", .{text});
        }
    }.say);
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
