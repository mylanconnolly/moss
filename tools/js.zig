//! The host `js` runner: `zig build js -- file.js [more.js...]` runs
//! each file as a script in one realm, with `print` on the global. An
//! uncaught exception prints and exits 1. `JS_DUMP=1` prints the
//! bytecode of each file before running it. `JS_MEM=1` compiles each
//! file and runs nothing: what the compile took of the bookkeeping
//! allocator at its peak, what it kept, the cells it made and the time
//! (`JS_EAGER=1` too: every function compiled with its script;
//! `JS_MEM_STATS=1` adds the compiler's and parser's counters and the
//! scratch's peak by phase; `JS_MEM_TRACE=1` prints every allocation,
//! resize and free of 32 KB or more). `JS_FRONTEND=1` times the front
//! end's stages on each file (see `frontendMain`); `JS_NATIVE_PROFILE=1`
//! samples where the native code spends its time (`tools/nativeprof.zig`,
//! read with `tools/nativeprof.py`; build with `-Dframe-pointers`).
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
    if (std.c.getenv("JS_FRONTEND") != null) return frontendMain(init);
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

// ---------------------------------------------------------- JS_FRONTEND

/// `JS_FRONTEND=1`: the front end's stages timed one by one on each
/// file, the best of `JS_FRONTEND_REPS` (5) runs, as MB/s of source:
/// lexing alone, the compile's parse (bodies that compile on their
/// first call summarised and dropped: the pre-parse), a full parse
/// (every body kept), the scope analysis, packing the source, emitting
/// the bytecode, and the lazy path — every function compiled as on its
/// first call, outermost first (unpack, parse, analyse, emit), with
/// the bytes it lexed against the bytes of the functions themselves.
fn frontendMain(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    var args: std.ArrayList([]const u8) = .empty;
    var ait = std.process.Args.Iterator.init(init.minimal.args);
    while (ait.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));
    const reps: usize = if (std.c.getenv("JS_FRONTEND_REPS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 5 else 5;
    js.compiler.phase_clock = monoNs;
    defer js.compiler.phase_clock = null;
    for (args.items[1..]) |path| {
        const src = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |e| {
            std.debug.print("js: cannot read {s}: {s}\n", .{ path, @errorName(e) });
            return 1;
        };
        defer gpa.free(src);
        try frontendFile(gpa, std.fs.path.basename(path), src, reps);
    }
    return 0;
}

const Best = struct {
    ns: u64 = std.math.maxInt(u64),
    fn take(b: *Best, ns: u64) void {
        b.ns = @min(b.ns, ns);
    }
    fn mbs(b: Best, bytes: usize) f64 {
        if (b.ns == 0 or b.ns == std.math.maxInt(u64)) return 0;
        return @as(f64, @floatFromInt(bytes)) / 1e6 / (@as(f64, @floatFromInt(b.ns)) / 1e9);
    }
    fn ms(b: Best) f64 {
        return @as(f64, @floatFromInt(b.ns)) / 1e6;
    }
};

/// Words after which a `/` starts a regular expression.
const regexp_after = [_][]const u8{ "return", "typeof", "case", "in", "of", "void", "delete", "throw", "new", "else", "do", "instanceof", "yield", "await" };

/// Lexing alone: the tokens of the whole text, `/` read as a regular
/// expression where the previous token cannot end an expression (the
/// classic heuristic; the parser knows exactly) and a template's `}`
/// told from a block's by brace depth.
fn lexAll(a: std.mem.Allocator, src: []const u8) u64 {
    var l = js.lexer.Lexer.init(a, src);
    var n: u64 = 0;
    var prev: js.lexer.Kind = .semicolon;
    var prev_word: []const u8 = "";
    var depths: [256]u32 = undefined;
    var nd: usize = 0;
    var depth: u32 = 0;
    while (true) {
        var t = l.next() catch return n;
        if (t.kind == .eof) break;
        if (t.kind == .slash or t.kind == .slash_assign) {
            const ends_expr = switch (prev) {
                .number, .bigint, .string, .template, .template_tail, .regexp, .rparen, .rbracket, .rbrace, .private_name, .plus_plus, .minus_minus => true,
                .identifier => for (regexp_after) |w| {
                    if (std.mem.eql(u8, prev_word, w)) break false;
                } else true,
                else => false,
            };
            if (!ends_expr) t = l.rescanRegExp(t) catch return n;
        } else if (t.kind == .template_head) {
            if (nd < depths.len) {
                depths[nd] = depth;
                nd += 1;
            }
            depth = 0;
        } else if (t.kind == .lbrace) {
            depth += 1;
        } else if (t.kind == .rbrace) {
            if (depth == 0 and nd > 0) {
                t = l.rescanTemplateContinuation(t) catch return n;
                if (t.kind == .template_tail) {
                    nd -= 1;
                    depth = depths[nd];
                }
            } else depth -|= 1;
        }
        prev = t.kind;
        prev_word = if (t.kind == .identifier) t.text else "";
        n += 1;
    }
    return n;
}

fn frontendFile(gpa: std.mem.Allocator, name: []const u8, src: []const u8, reps: usize) !void {
    const Arena = js.scratch.ChunkArena;
    var lex: Best = .{};
    var pre: Best = .{};
    var full: Best = .{};
    var analyse: Best = .{};
    var pack: Best = .{};
    var emit: Best = .{};
    var whole: Best = .{};
    var eager: Best = .{};
    var copy: Best = .{};
    var unpack: Best = .{};
    var l_unpack: Best = .{};
    var l_parse: Best = .{};
    var l_analyse: Best = .{};
    var l_emit: Best = .{};
    var l_whole: Best = .{};
    var tokens: u64 = 0;
    var lazy_n: usize = 0;
    var lazy_bytes: usize = 0;
    var lazy_own: usize = 0;
    var lazy_failed: usize = 0;
    var lex_top: u64 = 0;
    var lex_lazy: u64 = 0;
    var toks_top: u64 = 0;
    var module = false;
    var dropped: usize = 0;
    for (0..reps) |_| {
        // Lexing alone.
        {
            var arena = Arena.init(gpa, 64 << 10);
            defer arena.deinit();
            const t0 = monoNs();
            tokens = lexAll(arena.allocator(), src);
            lex.take(monoNs() - t0);
        }
        // The full parse: every body kept.
        {
            var arena = Arena.init(gpa, 64 << 10);
            defer arena.deinit();
            var p = js.parser.Parser.init(arena.allocator(), src, .{ .module = module, .scratch_arena = &arena });
            const t0 = monoNs();
            _ = p.parseProgram() catch blk: {
                module = true;
                var p2 = js.parser.Parser.init(arena.allocator(), src, .{ .module = true, .scratch_arena = &arena });
                break :blk p2.parseProgram() catch |e| {
                    std.debug.print("{s}: {s} {s} at {d}\n", .{ name, @errorName(e), p2.err, p2.err_at });
                    return;
                };
            };
            full.take(monoNs() - t0);
        }
        // The compile, by phase, then every function as on its first call.
        const region = try gpa.alloc(u8, 256 << 20);
        defer gpa.free(region);
        const vm = try gpa.create(Vm);
        defer gpa.destroy(vm);
        try vm.init(region, gpa);
        defer vm.deinit();
        js.compiler.phase_ns = .{};
        js.parser.stats = .{};
        js.lexer.stats = .{};
        const t0 = monoNs();
        const code = try js.compiler.compile(vm.meta, &vm.heap, &vm.strings, src, .{ .name = name, .module = module });
        whole.take(monoNs() - t0);
        lex_top = js.lexer.stats.bytes;
        toks_top = js.lexer.stats.tokens;
        dropped = js.parser.stats.dropped;
        const ph = js.compiler.phase_ns;
        pre.take(ph.parse);
        analyse.take(ph.analyse);
        pack.take(ph.pack);
        emit.take(ph.emit);
        js.compiler.phase_ns = .{};
        js.lexer.stats = .{};
        var queue: std.ArrayList(*js.bytecode.Code) = .empty;
        defer queue.deinit(gpa);
        try queue.append(gpa, code);
        var qi: usize = 0;
        lazy_n = 0;
        lazy_bytes = 0;
        lazy_failed = 0;
        const t1 = monoNs();
        while (qi < queue.items.len) : (qi += 1) {
            const c = queue.items[qi];
            if (c.data.lazy) {
                lazy_n += 1;
                lazy_bytes += c.data.end - c.data.start;
                js.compiler.compileLazy(vm.meta, &vm.heap, &vm.strings, c, null, &.{}, null) catch {
                    lazy_failed += 1;
                    continue;
                };
            }
            for (c.data.functions) |f| try queue.append(gpa, f);
        }
        l_whole.take(monoNs() - t1);
        lex_lazy = js.lexer.stats.bytes;
        const lp = js.compiler.phase_ns;
        l_unpack.take(lp.lazy_unpack);
        l_parse.take(lp.lazy_parse);
        l_analyse.take(lp.lazy_analyse);
        l_emit.take(lp.lazy_emit);
        // The lazily compiled functions' own bytes: each one's span less
        // its inner functions' (what one parse of each would cost).
        lazy_own = 0;
        for (queue.items) |c| {
            if (c == code) continue;
            var own: usize = c.data.end - c.data.start;
            for (c.data.functions) |f| own -|= f.data.end - f.data.start;
            lazy_own += own;
        }
        // The whole packed text unpacked, block by block.
        if (code.data.source) |source| if (source.blocks != null) {
            const t2 = monoNs();
            const v = try source.view(0, source.len, gpa);
            unpack.take(monoNs() - t2);
            gpa.free(v.buf);
        };
        // The same text through the code cache: the first compile kept,
        // the second a copy of it (`compiler.CodeCache`).
        {
            _ = try js.compiler.compile(vm.meta, &vm.heap, &vm.strings, src, .{ .name = name, .module = module, .cache = &vm.code_cache });
            const t2 = monoNs();
            _ = try js.compiler.compile(vm.meta, &vm.heap, &vm.strings, src, .{ .name = name, .module = module, .cache = &vm.code_cache });
            if (vm.code_cache.hits > 0) copy.take(monoNs() - t2);
        }
        // An eager compile, for comparison.
        {
            const t2 = monoNs();
            _ = js.compiler.compile(vm.meta, &vm.heap, &vm.strings, src, .{ .name = name, .module = module, .lazy = false }) catch {};
            eager.take(monoNs() - t2);
        }
    }
    const n = src.len;
    std.debug.print("{s}: {d} bytes{s}, {d} tokens ({d:.1} B/token), {d} bodies dropped by the pre-parse; best of {d}\n", .{ name, n, if (module) " (module)" else "", tokens, @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(@max(tokens, 1))), dropped, reps });
    std.debug.print("  stage                            ms     MB/s\n", .{});
    const rows = [_]struct { []const u8, Best }{
        .{ "lex alone", lex },
        .{ "full parse (every body)", full },
        .{ "compile: pre-parse", pre },
        .{ "compile: scope analysis", analyse },
        .{ "compile: pack source", pack },
        .{ "unpack source (whole)", unpack },
        .{ "compile: emit", emit },
        .{ "compile (all)", whole },
        .{ "eager compile (all)", eager },
        .{ "compile again (cached)", copy },
    };
    for (rows) |r| std.debug.print("  {s:<28} {d:>7.2} {d:>8.1}\n", .{ r[0], r[1].ms(), r[1].mbs(n) });
    std.debug.print("  compile's lexer: {d} tokens, {d} bytes ({d:.2}x the source; peeks and rescans count again)\n", .{ toks_top, lex_top, @as(f64, @floatFromInt(lex_top)) / @as(f64, @floatFromInt(@max(n, 1))) });
    std.debug.print("  lazy: {d} functions compiled as on first call ({d} failed), spans {d} bytes, their own {d}; lexed {d} ({d:.2}x own)\n", .{ lazy_n, lazy_failed, lazy_bytes, lazy_own, lex_lazy, @as(f64, @floatFromInt(lex_lazy)) / @as(f64, @floatFromInt(@max(lazy_own, 1))) });
    const lrows = [_]struct { []const u8, Best }{
        .{ "lazy: unpack", l_unpack },
        .{ "lazy: parse", l_parse },
        .{ "lazy: analyse", l_analyse },
        .{ "lazy: emit", l_emit },
        .{ "lazy (all)", l_whole },
    };
    for (lrows) |r| std.debug.print("  {s:<28} {d:>7.2} {d:>8.1}  of own bytes; {d:.1} us a function\n", .{ r[0], r[1].ms(), r[1].mbs(lazy_own), @as(f64, @floatFromInt(r[1].ns)) / 1e3 / @as(f64, @floatFromInt(@max(lazy_n, 1))) });
}
