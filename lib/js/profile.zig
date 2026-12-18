//! The engine's profiler: where a script's time goes, by JavaScript
//! function and by what the engine was doing natively.
//!
//! *Two instruments.* What the engine does natively is timed exactly:
//! a category — the engine's own (an inline-cache miss, a string
//! concatenation, the collector's mark, a lazy compile, ...) or a native
//! function by its name (`querySelector`, `get innerHTML`, `map`, as the
//! function's `name` says) — is entered and left by an RAII-style guard
//! that reads the embedder's clock at both edges; its self time is its
//! time less what it called (nested categories, and the JavaScript a
//! native called back into, which pushes a marker). JavaScript functions
//! are *sampled*: there is no timer to interrupt the engine in a page
//! domain (no signals, and no new kernel feature for one), so the
//! interpreter polls at its backward jumps and calls, a countdown that
//! reads the clock about sixteen times a period (it doubles when a read
//! came under a sixteenth of a period after the last, halves over an
//! eighth); once a period has passed, a sample weighted by the time
//! since the last records the JavaScript stack — every frame for the
//! total time, the innermost eight as a stack row — and splits its
//! weight: the categories' self time that ended since the last sample
//! is the top function's *native* time, the rest its *self* time.
//!
//! *Why both.* The first version sampled at category edges too, and the
//! edges are not chosen by the clock: a category entered or left often
//! (a string's UTF-8 conversion, 381,000 times on a heavy load) caught a
//! share of the samples by count, not by time, and a forced check at a
//! long category's entry credited the wait before it to the native
//! around it. Timing the edges costs two clock reads a category (a
//! counter read, no system call, on both ports) and has no such bias.
//!
//! *Bias that remains.* A sample's weight goes to the stack at its end: a
//! function that returned inside the interval passes up to a period of
//! time to its caller, a newly called one takes it. Polls are dense (a
//! loop's every iteration, every call), so this is a sampling error, not
//! a skew.
//!
//! *Cost.* Off: one load and a predictable branch at each poll point and
//! guard (`Heap.prof` is null). On: a clock read at each category edge,
//! a hash probe per native call, and per sample a walk of the frames
//! (DESIGN, "The engine's profiler", has the measured overhead).
const std = @import("std");
const builtin = @import("builtin");
const vmod = @import("vm.zig");
const bytecode = @import("bytecode.zig");
const string = @import("string.zig");

const Vm = vmod.Vm;

/// A category's identity: a static per name (one per comptime string),
/// registered with a profiler on first entry.
pub const Site = struct {
    name: []const u8,
    id: u16 = 0,
    gen: u32 = 0,
};

/// The static site for `name` (Zig makes one per distinct string).
/// `long` is the caller's note that the category can run long (the
/// collector, a compile, a match); every category is timed exactly, so
/// it changes nothing but says what to expect.
pub fn site(comptime name: []const u8, comptime long: bool) *Site {
    _ = long;
    const S = struct {
        var s: Site = .{ .name = name };
    };
    return &S.s;
}

/// What `enter` hands back; `leave` pops to where it entered (so an
/// error that skipped an inner guard's leave cannot unbalance it).
pub const Guard = struct {
    p: ?*Profiler,
    depth: u8 = 0,
    pub inline fn leave(g: Guard) void {
        if (g.p) |p| p.leave(g.depth);
    }
};

/// Enter a named category: `const g = profile.enter(vm.heap.prof,
/// "regexp exec", true); defer g.leave();`. Off, one branch.
pub inline fn enter(p: ?*Profiler, comptime name: []const u8, comptime long: bool) Guard {
    const pr = p orelse return .{ .p = null };
    return pr.enterSite(site(name, long));
}

/// A JavaScript run entered (the interpreter's `run`): categories below
/// are not the callee's.
pub inline fn enterJs(p: ?*Profiler) Guard {
    const pr = p orelse return .{ .p = null };
    return pr.push(js_marker);
}

/// The interpreter's poll: a backward jump, a call.
pub inline fn poll(p: ?*Profiler, vm: *Vm) void {
    const pr = p orelse return;
    pr.countdown -%= 1;
    if (pr.countdown == 0) pr.check(vm);
}

const js_marker: u16 = 0;
const Entry = struct { id: u16, t0: u64, child: u64 = 0 };
const max_depth = 48;
const stack_frames = 8;

/// The interpreter's inline caches: misses counted in the slow paths
/// whenever the profiler runs, the runs of each instruction kind by a
/// host build's slow dispatch (`interp.count_ics`, `count_ics` here).
pub const IcKind = enum(u8) { get_prop, set_prop, get_elem, set_elem, global, call };
pub const ic_kinds = @typeInfo(IcKind).@"enum".fields.len;

/// Why a property read missed its cache (`getPropSlow`): what the
/// cache cannot hold yet is what to teach it next.
pub const GetMiss = enum(u8) {
    /// A data property, now cached (a cold site, or a third shape).
    filled,
    /// On a dictionary-mode object or holder (no shape to key on).
    dictionary,
    /// An accessor: the getter was called.
    accessor,
    /// An array's `length`.
    array_length,
    /// A string, number or boolean receiver.
    primitive,
    /// Not found on the chain.
    absent,
    /// A proxy, typed array, namespace or arguments object.
    exotic,
    /// Answered by the VM's megamorphic cache (a site past four shapes).
    megamorphic,
};
pub const get_miss_kinds = @typeInfo(GetMiss).@"enum".fields.len;

/// An inline cache missed (off: one branch).
pub inline fn icMiss(p: ?*Profiler, k: IcKind) void {
    const pr = p orelse return;
    pr.ic_misses[@intFromEnum(k)] += 1;
    pr.w_ic_misses[@intFromEnum(k)] += 1;
}

/// A property read missed, and why (off: one branch).
pub inline fn getMiss(p: ?*Profiler, k: GetMiss) void {
    const pr = p orelse return;
    pr.get_misses[@intFromEnum(k)] += 1;
    pr.w_get_misses[@intFromEnum(k)] += 1;
}

pub const Cat = struct {
    name: []const u8,
    owned: bool = false,
    count: u64 = 0,
    self_ns: u64 = 0,
    incl_ns: u64 = 0,
    w_count: u64 = 0,
    w_self_ns: u64 = 0,
    w_incl_ns: u64 = 0,
};

/// A function by its source and span (a script's own code starts at 0
/// like its first function, and is told apart by its end).
const FuncKey = struct { src: usize, start: u32, end: u32 };

pub const Func = struct {
    name: [40]u8 = undefined,
    name_len: u8 = 0,
    /// The script's name (its last path segment), owned by the profile.
    source: ?[]const u8 = null,
    start: u32 = 0,
    self_ns: u64 = 0,
    native_ns: u64 = 0,
    total_ns: u64 = 0,
    w_self_ns: u64 = 0,
    w_native_ns: u64 = 0,
    w_total_ns: u64 = 0,
    seen: u32 = 0,
    pub fn nameOf(f: *const Func) []const u8 {
        return if (f.name_len == 0) "(anonymous)" else f.name[0..f.name_len];
    }
};

const StackKey = [stack_frames]u32;
const StackStat = struct { ns: u64 = 0, w_ns: u64 = 0 };

/// What asked for a collection: the cells allocated since the last
/// (the threshold), the bookkeeping allocated (its stride), the region
/// nearly full, or something else (a rescue, stress, an embedder).
pub const GcWhy = enum(u8) { cells, bookkeeping, room, other };

pub const Gc = struct {
    why: [4]u32 = @splat(0),
    collections: u64 = 0,
    pause_ns: u64 = 0,
    max_pause_ns: u64 = 0,
    mark_ns: u64 = 0,
    sweep_ns: u64 = 0,
    /// Bytes allocated between collections, summed; and live after.
    allocated: u64 = 0,
    live_last: u64 = 0,
};

pub const Profiler = struct {
    a: std.mem.Allocator,
    clock: *const fn () u64,
    period_ns: u64,
    last: u64 = 0,
    last_check: u64 = 0,
    start: u64 = 0,
    countdown: u32 = 64,
    reload: u32 = 64,
    gen: u32,
    /// Count the inline caches' hits (a host build's interpreter only).
    count_ics: bool = false,

    stack: [max_depth]Entry = undefined,
    depth: u8 = 0,
    cats: std.ArrayList(Cat) = .empty,
    natives: std.AutoHashMapUnmanaged(usize, u16) = .empty,
    /// A direct-mapped front for `natives` (a native call is hot).
    native_cache: [256]struct { f: usize = 0, id: u16 = 0 } = @splat(.{}),
    funcs: std.ArrayList(Func) = .empty,
    func_index: std.AutoHashMapUnmanaged(FuncKey, u32) = .empty,
    stacks: std.AutoHashMapUnmanaged(StackKey, StackStat) = .empty,
    sources: std.ArrayList(struct { ptr: usize, name: []u8 }) = .empty,

    samples: u64 = 0,
    sampled_ns: u64 = 0,
    interp_ns: u64 = 0,
    w_samples: u64 = 0,
    w_sampled_ns: u64 = 0,
    w_interp_ns: u64 = 0,
    w_start: u64 = 0,
    checks: u64 = 0,
    /// Categories' self time ended since the last sample.
    native_since: u64 = 0,
    ic_runs: [ic_kinds]u64 = @splat(0),
    ic_misses: [ic_kinds]u64 = @splat(0),
    w_ic_runs: [ic_kinds]u64 = @splat(0),
    w_ic_misses: [ic_kinds]u64 = @splat(0),
    get_misses: [get_miss_kinds]u64 = @splat(0),
    w_get_misses: [get_miss_kinds]u64 = @splat(0),
    gc: Gc = .{},
    w_gc: Gc = .{},
    /// The VM whose frames a sample at a category's edge reads.
    vm_of: ?*Vm = null,
    /// Tables are capped so a profile never grows without bound.
    pub const max_funcs = 16384;
    pub const max_cats = 2048;
    pub const max_stacks = 4096;

    var next_gen: u32 = 1;

    pub fn init(a: std.mem.Allocator, clock: *const fn () u64, period_ns: u64) Profiler {
        const g = next_gen;
        next_gen +%= 1;
        var p: Profiler = .{ .a = a, .clock = clock, .period_ns = @max(period_ns, 1000), .gen = g };
        p.cats.append(a, .{ .name = "(js)" }) catch {};
        p.start = clock();
        p.last = p.start;
        p.w_start = p.start;
        return p;
    }

    pub fn deinit(p: *Profiler) void {
        for (p.cats.items) |c| if (c.owned) p.a.free(c.name);
        p.cats.deinit(p.a);
        p.natives.deinit(p.a);
        p.funcs.deinit(p.a);
        p.func_index.deinit(p.a);
        p.stacks.deinit(p.a);
        for (p.sources.items) |s| p.a.free(s.name);
        p.sources.deinit(p.a);
    }

    /// Start profiling `vm`.
    pub fn attach(p: *Profiler, vm: *Vm) void {
        vm.heap.prof = p;
        p.vm_of = vm;
        p.last = p.clock();
    }

    pub fn detach(vm: *Vm) void {
        vm.heap.prof = null;
    }

    fn register(p: *Profiler, name: []const u8, owned: bool) u16 {
        if (p.cats.items.len >= max_cats) return js_marker;
        p.cats.append(p.a, .{ .name = name, .owned = owned }) catch return js_marker;
        return @intCast(p.cats.items.len - 1);
    }

    pub fn enterSite(p: *Profiler, s: *Site) Guard {
        if (s.gen != p.gen) {
            s.id = p.register(s.name, false);
            s.gen = p.gen;
        }
        return p.push(s.id);
    }

    /// A category entered: its entry time, and the time its callees
    /// take (`child`), kept on the profiler's stack.
    pub fn push(p: *Profiler, id: u16) Guard {
        const d = p.depth;
        if (id != js_marker) {
            p.cats.items[id].count += 1;
            p.cats.items[id].w_count += 1;
        }
        if (d < max_depth) {
            p.stack[d] = .{ .id = id, .t0 = p.clock() };
            p.depth = d + 1;
        }
        return .{ .p = p, .depth = d };
    }

    /// Back to depth `d`: each category left is credited its time less
    /// its callees', and charged to its caller as a callee.
    pub fn leave(p: *Profiler, d: u8) void {
        if (p.depth <= d) return;
        const now = p.clock();
        while (p.depth > d) {
            p.depth -= 1;
            const e = p.stack[p.depth];
            const el = now -% e.t0;
            if (e.id != js_marker) {
                const own = el -| e.child;
                const c = &p.cats.items[e.id];
                c.self_ns += own;
                c.w_self_ns += own;
                // Inclusive once: not again inside itself (recursion).
                var nested = false;
                for (p.stack[0..p.depth]) |o| if (o.id == e.id) {
                    nested = true;
                };
                if (!nested) {
                    c.incl_ns += el;
                    c.w_incl_ns += el;
                }
                p.native_since += own;
            }
            if (p.depth > 0) p.stack[p.depth - 1].child += el;
        }
    }

    /// A native function called: its category by the function pointer,
    /// named the first time by the function object's `name`.
    pub fn enterNative(p: *Profiler, vm: *Vm, f: usize, fo: *vmod.Object) Guard {
        const slot = &p.native_cache[(f >> 4) & 255];
        const id: u16 = if (slot.f == f) slot.id else blk: {
            const got = p.natives.getOrPut(p.a, f) catch break :blk js_marker;
            if (!got.found_existing) {
                var buf: [64]u8 = undefined;
                const name = nativeName(vm, fo, &buf);
                const owned = p.a.dupe(u8, name) catch "";
                got.value_ptr.* = p.register(owned, owned.len > 0);
            }
            slot.* = .{ .f = f, .id = got.value_ptr.* };
            break :blk got.value_ptr.*;
        };
        return p.push(id);
    }

    fn nativeName(vm: *Vm, fo: *vmod.Object, buf: []u8) []const u8 {
        const own = (vm.objects.getOwn(fo, .{ .atom = vm.atoms.name }) catch null) orelse return "(native)";
        if (!own.val.isString()) return "(native)";
        const n = @import("builtins.zig").utf8Clip(vm, Vm.asString(own.val), buf);
        return if (n.len == 0) "(native)" else n;
    }

    pub fn check(p: *Profiler, vm: *Vm) void {
        p.checks += 1;
        const now = p.clock();
        const dt = now -% p.last;
        // The clock is read about sixteen times a period, so a sample
        // lands near its period's end and reads the stack of that moment.
        const since = now -% p.last_check;
        p.last_check = now;
        if (since < p.period_ns / 16 and p.reload < 1 << 14) {
            p.reload *= 2;
        } else if (since > p.period_ns / 8 and p.reload > 1) p.reload /= 2;
        p.countdown = p.reload;
        if (dt < p.period_ns) return;
        p.last = now;
        p.sample(vm, dt);
    }

    /// Close the current interval now (a report or a window begins).
    pub fn flush(p: *Profiler, vm: *Vm) void {
        const now = p.clock();
        const dt = now -% p.last;
        p.last = now;
        if (dt > 0) p.sample(vm, dt);
    }

    fn sample(p: *Profiler, vm: *Vm, w: u64) void {
        p.samples += 1;
        p.w_samples += 1;
        p.sampled_ns += w;
        p.w_sampled_ns += w;
        // The categories' self time that ended since the last sample is
        // the native share of this one; the rest is interpreting.
        const nat = @min(p.native_since, w);
        p.native_since = 0;
        const js_w = w - nat;
        p.interp_ns += js_w;
        p.w_interp_ns += js_w;
        // The JavaScript stack, innermost first.
        const frames = vm.frames.items;
        if (frames.len == 0) return;
        var key: StackKey = @splat(std.math.maxInt(u32));
        var seen: [64]u32 = undefined;
        var nseen: usize = 0;
        var k: usize = frames.len;
        var depth: usize = 0;
        while (k > 0 and depth < 64) : (depth += 1) {
            k -= 1;
            const fi = p.funcFor(frames[k].code) orelse continue;
            if (depth < stack_frames) key[depth] = fi;
            const f = &p.funcs.items[fi];
            if (depth == 0) {
                f.native_ns += nat;
                f.w_native_ns += nat;
                f.self_ns += js_w;
                f.w_self_ns += js_w;
            }
            if (std.mem.indexOfScalar(u32, seen[0..nseen], fi) == null) {
                seen[nseen] = fi;
                nseen += 1;
                f.total_ns += w;
                f.w_total_ns += w;
            }
        }
        if (p.stacks.count() < max_stacks or p.stacks.contains(key)) {
            if (p.stacks.getOrPut(p.a, key)) |got| {
                if (!got.found_existing) got.value_ptr.* = .{};
                got.value_ptr.ns += w;
                got.value_ptr.w_ns += w;
            } else |_| {}
        }
    }

    fn funcFor(p: *Profiler, code: *bytecode.Code) ?u32 {
        const d = code.data;
        const key: FuncKey = .{ .src = if (d.source) |s| @intFromPtr(s) else @intFromPtr(code), .start = d.start, .end = d.end };
        if (p.func_index.get(key)) |i| return i;
        if (p.funcs.items.len >= max_funcs) return null;
        var f: Func = .{ .start = d.start };
        if (d.name) |n| {
            var buf: [40]u8 = undefined;
            const t = asciiClip(n, &buf);
            @memcpy(f.name[0..t.len], t);
            f.name_len = @intCast(t.len);
        } else if (d.start == 0) {
            const t = "(top level)";
            @memcpy(f.name[0..t.len], t);
            f.name_len = t.len;
        }
        if (d.source) |s| {
            // The script's name, copied: a source may go with its last
            // code while the profile still names it (and it belongs to
            // the engine's allocator, not the profile's).
            const at = for (p.sources.items, 0..) |sn, k| {
                if (sn.ptr == @intFromPtr(s)) break k;
            } else blk: {
                const base = if (std.mem.lastIndexOfScalar(u8, s.name, '/')) |k| s.name[k + 1 ..] else s.name;
                const copy = p.a.dupe(u8, base[0..@min(base.len, 60)]) catch return null;
                p.sources.append(p.a, .{ .ptr = @intFromPtr(s), .name = copy }) catch {
                    p.a.free(copy);
                    return null;
                };
                break :blk p.sources.items.len - 1;
            };
            f.source = p.sources.items[at].name;
        }
        p.funcs.append(p.a, f) catch return null;
        const i: u32 = @intCast(p.funcs.items.len - 1);
        p.func_index.put(p.a, key, i) catch {};
        return i;
    }

    /// A collection ran: its pause and phases (from `Heap.collect`).
    pub fn collected(p: *Profiler, pause: u64, mark: u64, sweep: u64, allocated: u64, live: u64, why: GcWhy) void {
        inline for (.{ &p.gc, &p.w_gc }) |g| {
            g.why[@intFromEnum(why)] += 1;
            g.collections += 1;
            g.pause_ns += pause;
            g.max_pause_ns = @max(g.max_pause_ns, pause);
            g.mark_ns += mark;
            g.sweep_ns += sweep;
            g.allocated += allocated;
            g.live_last = live;
        }
    }

    pub inline fn icRun(p: *Profiler, k: IcKind) void {
        p.ic_runs[@intFromEnum(k)] += 1;
        p.w_ic_runs[@intFromEnum(k)] += 1;
    }

    /// A window begins (a script's run): the `w_` accounts restart.
    pub fn beginWindow(p: *Profiler, vm: *Vm) void {
        p.flush(vm);
        for (p.cats.items) |*c| {
            c.w_count = 0;
            c.w_self_ns = 0;
            c.w_incl_ns = 0;
        }
        for (p.funcs.items) |*f| {
            f.w_self_ns = 0;
            f.w_native_ns = 0;
            f.w_total_ns = 0;
        }
        var it = p.stacks.valueIterator();
        while (it.next()) |s| s.w_ns = 0;
        p.w_samples = 0;
        p.w_sampled_ns = 0;
        p.w_interp_ns = 0;
        p.w_ic_runs = @splat(0);
        p.w_ic_misses = @splat(0);
        p.w_get_misses = @splat(0);
        p.w_gc = .{};
        p.w_start = p.last;
    }

    // ------------------------------------------------------- reports

    pub const Which = enum { all, window };

    fn top(p: *Profiler, comptime T: type, items: []const T, comptime field: []const u8, comptime wfield: []const u8, which: Which, out: []u32) []u32 {
        var n: usize = 0;
        for (items, 0..) |*it, i| {
            const v = if (which == .all) @field(it, field) else @field(it, wfield);
            if (v == 0) continue;
            // Insertion into the sorted top-N.
            var at = n;
            while (at > 0) : (at -= 1) {
                const o = &items[out[at - 1]];
                const ov = if (which == .all) @field(o, field) else @field(o, wfield);
                if (ov >= v) break;
            }
            if (at >= out.len) continue;
            if (n < out.len) n += 1;
            var j = n - 1;
            while (j > at) : (j -= 1) out[j] = out[j - 1];
            out[at] = @intCast(i);
        }
        _ = p;
        return out[0..n];
    }

    fn ms(ns: u64) f64 {
        return @as(f64, @floatFromInt(ns)) / 1e6;
    }

    fn pct(part: u64, whole: u64) f64 {
        if (whole == 0) return 0;
        return @as(f64, @floatFromInt(part)) * 100 / @as(f64, @floatFromInt(whole));
    }

    /// "name @ script:offset" for a function (the script's last path
    /// segment, clipped).
    pub fn where(f: *const Func, buf: []u8) []const u8 {
        const sname: []const u8 = f.source orelse "?";
        const base = if (std.mem.lastIndexOfScalar(u8, sname, '/')) |i| sname[i + 1 ..] else sname;
        return std.fmt.bufPrint(buf, "{s} @ {s}+{d}", .{ f.nameOf(), base[0..@min(base.len, 40)], f.start }) catch buf[0..0];
    }

    /// The text report: top functions by self and by total time, the
    /// native categories, the stacks, inline caches and the collector.
    pub fn report(p: *Profiler, vm: *Vm, w: *std.Io.Writer, which: Which, ntop: usize) std.Io.Writer.Error!void {
        p.flush(vm);
        return p.reportTables(w, which, ntop);
    }

    /// The report from the tables alone (the VM may be gone).
    pub fn reportTables(p: *Profiler, w: *std.Io.Writer, which: Which, ntop: usize) std.Io.Writer.Error!void {
        const total = if (which == .all) p.sampled_ns else p.w_sampled_ns;
        const nsamples = if (which == .all) p.samples else p.w_samples;
        const interp = if (which == .all) p.interp_ns else p.w_interp_ns;
        try w.print("profile: {d:.1} ms sampled in {d} samples (period {d} us, {d} clock reads); interpreting {d:.1} ms ({d:.0}%), in natives and the engine {d:.1} ms\n", .{ ms(total), nsamples, p.period_ns / 1000, p.checks, ms(interp), pct(interp, total), ms(total -| interp) });
        var idx_buf: [64]u32 = undefined;
        const n = @min(ntop, idx_buf.len);
        var wb: [128]u8 = undefined;
        try w.print("profile: top functions by self time (self: interpreting it; native: in natives it called; total: on the stack)\n", .{});
        for (p.top(Func, p.funcs.items, "self_ns", "w_self_ns", which, idx_buf[0..n])) |i| {
            const f = &p.funcs.items[i];
            const s = if (which == .all) f.self_ns else f.w_self_ns;
            const nn = if (which == .all) f.native_ns else f.w_native_ns;
            const t = if (which == .all) f.total_ns else f.w_total_ns;
            try w.print("  {d:8.1} ms {d:5.1}%  native {d:7.1}  total {d:8.1}  {s}\n", .{ ms(s), pct(s, total), ms(nn), ms(t), where(f, &wb) });
        }
        try w.print("profile: top functions by total time\n", .{});
        for (p.top(Func, p.funcs.items, "total_ns", "w_total_ns", which, idx_buf[0..n])) |i| {
            const f = &p.funcs.items[i];
            const t = if (which == .all) f.total_ns else f.w_total_ns;
            try w.print("  {d:8.1} ms {d:5.1}%  {s}\n", .{ ms(t), pct(t, total), where(f, &wb) });
        }
        try w.print("profile: native categories by self time (count: entries; incl: with what they called that was not JS)\n", .{});
        for (p.top(Cat, p.cats.items, "self_ns", "w_self_ns", which, idx_buf[0..n])) |i| {
            const c = &p.cats.items[i];
            const s = if (which == .all) c.self_ns else c.w_self_ns;
            const inc = if (which == .all) c.incl_ns else c.w_incl_ns;
            const cnt = if (which == .all) c.count else c.w_count;
            try w.print("  {d:8.1} ms {d:5.1}%  incl {d:8.1}  {d:9} x  {s}\n", .{ ms(s), pct(s, total), ms(inc), cnt, c.name });
        }
        try w.print("profile: native categories by count\n", .{});
        for (p.top(Cat, p.cats.items, "count", "w_count", which, idx_buf[0..@min(n, 12)])) |i| {
            const c = &p.cats.items[i];
            const cnt = if (which == .all) c.count else c.w_count;
            const s = if (which == .all) c.self_ns else c.w_self_ns;
            try w.print("  {d:10} x  {d:8.1} ms  {s}\n", .{ cnt, ms(s), c.name });
        }
        try p.reportStacks(w, which, @min(n, 8));
        const runs = if (which == .all) &p.ic_runs else &p.w_ic_runs;
        const misses = if (which == .all) &p.ic_misses else &p.w_ic_misses;
        try w.print("profile: inline caches{s}:", .{if (p.count_ics) " (hits of runs)" else " (misses; the runs are counted with JS_PROFILE_ICS)"});
        inline for (@typeInfo(IcKind).@"enum".fields, 0..) |fld, k| {
            const r = runs[k];
            const m = misses[k];
            if (p.count_ics) {
                try w.print(" {s} {d:.1}% of {d};", .{ fld.name, pct(r -| m, r), r });
            } else try w.print(" {s} {d};", .{ fld.name, m });
        }
        try w.print("\n", .{});
        const gm = if (which == .all) &p.get_misses else &p.w_get_misses;
        try w.print("profile: property reads that missed, by why:", .{});
        inline for (@typeInfo(GetMiss).@"enum".fields, 0..) |fld, k| try w.print(" {s} {d};", .{ fld.name, gm[k] });
        try w.print("\n", .{});
        const g = if (which == .all) &p.gc else &p.w_gc;
        try w.print("profile: collector: {d} collections, {d:.1} ms paused ({d:.1}% of sampled; mark {d:.1}, sweep {d:.1}), longest {d:.2} ms, {d} KB allocated between them, {d} KB live after the last; asked for by cells {d}, bookkeeping {d}, room {d}, other {d}\n", .{ g.collections, ms(g.pause_ns), pct(g.pause_ns, total), ms(g.mark_ns), ms(g.sweep_ns), ms(g.max_pause_ns), g.allocated / 1024, g.live_last / 1024, g.why[0], g.why[1], g.why[2], g.why[3] });
    }

    fn reportStacks(p: *Profiler, w: *std.Io.Writer, which: Which, n: usize) std.Io.Writer.Error!void {
        var best: [8]StackKey = undefined;
        var best_ns: [8]u64 = @splat(0);
        var nb: usize = 0;
        var it = p.stacks.iterator();
        while (it.next()) |e| {
            const v = if (which == .all) e.value_ptr.ns else e.value_ptr.w_ns;
            if (v == 0) continue;
            var at = nb;
            while (at > 0 and best_ns[at - 1] < v) at -= 1;
            if (at >= n) continue;
            if (nb < n) nb += 1;
            var j = nb - 1;
            while (j > at) : (j -= 1) {
                best[j] = best[j - 1];
                best_ns[j] = best_ns[j - 1];
            }
            best[at] = e.key_ptr.*;
            best_ns[at] = v;
        }
        try w.print("profile: hottest stacks (innermost first, up to {d} frames)\n", .{stack_frames});
        var wb: [128]u8 = undefined;
        for (best[0..nb], best_ns[0..nb]) |k, v| {
            try w.print("  {d:8.1} ms ", .{ms(v)});
            for (k, 0..) |fi, d| {
                if (fi == std.math.maxInt(u32)) break;
                try w.print("{s}{s}", .{ if (d == 0) "" else " < ", where(&p.funcs.items[fi], &wb) });
            }
            try w.print("\n", .{});
        }
    }

    /// One or two short lines for a slow console: the top five
    /// functions by self time and the top five native categories, each
    /// with its share of the window's sampled time.
    pub const Part = enum { functions, natives };

    /// A short line for a slow console, in two parts: the top five
    /// functions by self time (`name@script+offset`), or the top five
    /// native categories and the collections; each with its share of the
    /// window, in whole percents (`profile: …`, about 150 bytes).
    pub fn summary(p: *Profiler, vm: *Vm, buf: []u8, which: Which, part: Part) []const u8 {
        if (part == .functions) p.flush(vm);
        var w: std.Io.Writer = .fixed(buf);
        const total = @max(if (which == .all) p.sampled_ns else p.w_sampled_ns, 1);
        var idx: [5]u32 = undefined;
        if (part == .functions) {
            w.print("profile: {d} ms; js", .{total / 1_000_000}) catch {};
            for (p.top(Func, p.funcs.items, "self_ns", "w_self_ns", which, &idx), 0..) |i, k| {
                const f = &p.funcs.items[i];
                const s = if (which == .all) f.self_ns else f.w_self_ns;
                const nm = f.nameOf();
                const sn: []const u8 = f.source orelse "?";
                w.print("{s} {s}@{s}+{d} {d}%", .{ if (k == 0) "" else ",", nm[0..@min(nm.len, 14)], sn[0..@min(sn.len, 10)], f.start, s * 100 / total }) catch {};
            }
        } else {
            w.print("profile: native", .{}) catch {};
            for (p.top(Cat, p.cats.items, "self_ns", "w_self_ns", which, &idx), 0..) |i, k| {
                const c = &p.cats.items[i];
                const s = if (which == .all) c.self_ns else c.w_self_ns;
                w.print("{s} {s} {d}%", .{ if (k == 0) "" else ",", c.name[0..@min(c.name.len, 22)], s * 100 / total }) catch {};
            }
            const g = if (which == .all) &p.gc else &p.w_gc;
            w.print("; gc {d}x {d} ms", .{ g.collections, g.pause_ns / 1_000_000 }) catch {};
        }
        return w.buffered();
    }
};

/// A flat string's units as text, non-ASCII as `?` (a name for a
/// report; a rope is not flattened, which would allocate).
fn asciiClip(s: *string.String, buf: []u8) []const u8 {
    const n = @min(s.len, buf.len);
    if (s.latin1()) |l| {
        for (l[0..n], 0..) |c, i| buf[i] = if (c < 0x80 and c >= 0x20) c else '?';
    } else if (s.utf16()) |u| {
        for (u[0..n], 0..) |c, i| buf[i] = if (c < 0x80 and c >= 0x20) @intCast(c) else '?';
    } else return buf[0..0];
    return buf[0..n];
}

test "profile: a category's self time is its time less its callees'" {
    const T = struct {
        var now: u64 = 0;
        fn clock() u64 {
            return now;
        }
    };
    var p = Profiler.init(std.testing.allocator, T.clock, 1000);
    defer p.deinit();
    const outer = site("outer", false);
    const inner = site("inner", true);
    const g1 = p.enterSite(outer);
    T.now += 100;
    const g2 = p.enterSite(inner);
    T.now += 5000;
    // JavaScript a native called back into is not the native's time.
    const gj = p.push(js_marker);
    T.now += 700;
    gj.leave();
    g2.leave();
    T.now += 200;
    g1.leave();
    try std.testing.expectEqual(@as(u8, 0), p.depth);
    const o = p.cats.items[outer.id];
    const i = p.cats.items[inner.id];
    try std.testing.expectEqual(@as(u64, 1), o.count);
    try std.testing.expectEqual(@as(u64, 300), o.self_ns);
    try std.testing.expectEqual(@as(u64, 6000), o.incl_ns);
    try std.testing.expectEqual(@as(u64, 5000), i.self_ns);
    try std.testing.expectEqual(@as(u64, 5700), i.incl_ns);
    try std.testing.expectEqual(@as(u64, 5300), p.native_since);
    // A guard left out of order (an error skipped the inner one's leave)
    // still unwinds to its own depth.
    const h1 = p.enterSite(outer);
    _ = p.enterSite(inner);
    h1.leave();
    try std.testing.expectEqual(@as(u8, 0), p.depth);
}
