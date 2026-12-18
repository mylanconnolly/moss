//! The measurements `bench` takes (user/bench.zig on moss, tools/benchhost.zig
//! on the development host): the same loops over buffers the caller
//! provides, timed by the caller's counter, reported one line per result
//! in one format, so the host's, QEMU's and the Raspberry Pi's tables line
//! up (`bench: machine memcpy-8M 5123 MB/s`).
//!
//! Pure: no system calls. What differs per machine — the counter, the
//! buffers and where they come from (a domain's own memory, a shared
//! buffer, fresh lazy pages), a system call and an IPC round trip — is
//! the caller's, handed in as an `Env`.
//!
//! Every case is time-bounded rather than count-bounded: a case runs its
//! loop until about `case_ms` have passed (at least once), so a slow
//! machine (QEMU's TCG, at a hundredth of the speed) takes as long as a
//! fast one and only the figure changes.
//!
//! The groups and what each line means are in docs/commands/bench.md;
//! DESIGN "Measuring the machine: bench" says what each was added to
//! find out.

const std = @import("std");
const builtin = @import("builtin");

/// The longest line `bench` prints: a 115200-baud console sends about
/// 11 KB a second, and a line is one result.
pub const line_max = 120;

pub const Env = struct {
    /// A monotonic counter and its rate.
    now: *const fn () u64,
    hz: u64,
    /// One result, already formatted (`bench: group case value unit`).
    sink: *const fn (line: []const u8, r: Result) void,
    /// Scratch the loops may use (the chase's order): at least
    /// `scratch_min` bytes, 64 KB-aligned not needed.
    scratch: []align(4) u8,
    /// 8 MB of the caller's own memory (a domain's statics), touched.
    own: []align(64) u8,
    /// A second 8 MB of cached memory, touched: the far side of a copy
    /// and the source of a blend (on moss a shared buffer, which is
    /// mapped exactly as a domain's own memory is).
    second: []align(64) u8,
    /// An 8 MB shared buffer (a `shm` on moss) a blend writes into,
    /// touched; not `second`.
    shared: ?[]align(64) u8 = null,
    /// A large buffer for the latency and bandwidth cases past the
    /// caches, in pieces of equal size (on moss, shared buffers of 8 MB:
    /// one is at most 2250 pages); 64 MB where it can be had, and the
    /// case names the size used.
    big: []const []align(4096) u8 = &.{},
    /// Pages never touched yet, for the fault case (4096 of them).
    fresh: ?[]align(4096) u8 = null,
    /// One cheap system call; one IPC round trip. Null: not measured.
    syscall: ?*const fn () void = null,
    ipc: ?*const fn () void = null,
    case_ms: u64 = 120,
};

pub const scratch_min = 16384 * 4;

pub const Result = struct {
    group: []const u8,
    case: []const u8,
    /// Thousandths of the unit.
    milli: u64,
    unit: []const u8,
};

fn nsOf(e: *const Env, ticks: u64) u64 {
    return @intCast(@as(u128, ticks) * 1_000_000_000 / @max(e.hz, 1));
}

fn ticksOf(e: *const Env, ms: u64) u64 {
    return @max(e.hz / 1000, 1) * ms;
}

/// `bench: machine memcpy-8M 5123 MB/s`: a value at or over 100 as a
/// whole number, from 10 with one decimal, under 10 with two (ns per
/// pixel is 1.95).
pub fn formatLine(buf: []u8, r: Result) []const u8 {
    const whole = r.milli / 1000;
    if (whole >= 100) return std.fmt.bufPrint(buf, "bench: {s} {s} {d} {s}", .{ r.group, r.case, whole, r.unit }) catch buf[0..0];
    if (whole >= 10) return std.fmt.bufPrint(buf, "bench: {s} {s} {d}.{d} {s}", .{ r.group, r.case, whole, (r.milli % 1000) / 100, r.unit }) catch buf[0..0];
    return std.fmt.bufPrint(buf, "bench: {s} {s} {d}.{d:0>2} {s}", .{ r.group, r.case, whole, (r.milli % 1000) / 10, r.unit }) catch buf[0..0];
}

fn emit(e: *const Env, group: []const u8, case: []const u8, milli: u64, unit: []const u8) void {
    var b: [line_max]u8 = undefined;
    const r: Result = .{ .group = group, .case = case, .milli = milli, .unit = unit };
    e.sink(formatLine(&b, r), r);
}

/// MB/s (10^6 bytes) as thousandths.
fn mbps(e: *const Env, bytes: u64, ticks: u64) u64 {
    const ns = @max(nsOf(e, ticks), 1);
    return @intCast(@as(u128, bytes) * 1_000_000 / ns);
}

/// ns per item as thousandths.
fn nsPer(e: *const Env, ticks: u64, items: u64) u64 {
    return @intCast(@as(u128, nsOf(e, ticks)) * 1000 / @max(items, 1));
}

// ----------------------------------------------------------- the clock

/// `n` iterations of eight dependent adds: a chain no core can run
/// faster than one add a cycle, and every core named here runs at that
/// (Cortex-A76 and the x86_64 cores: one-cycle integer add latency), so
/// adds per microsecond is the clock delivered in MHz.
pub fn chain(n: u64) u64 {
    var x: u64 = n;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        switch (builtin.cpu.arch) {
            .aarch64 => asm volatile (
                \\add %[x], %[x], #1
                \\add %[x], %[x], #1
                \\add %[x], %[x], #1
                \\add %[x], %[x], #1
                \\add %[x], %[x], #1
                \\add %[x], %[x], #1
                \\add %[x], %[x], #1
                \\add %[x], %[x], #1
                : [x] "+r" (x),
            ),
            .x86_64 => asm volatile (
                \\add $1, %[x]
                \\add $1, %[x]
                \\add $1, %[x]
                \\add $1, %[x]
                \\add $1, %[x]
                \\add $1, %[x]
                \\add $1, %[x]
                \\add $1, %[x]
                : [x] "+r" (x),
                :
                : .{ .cc = true }),
            else => x = x *% 3 +% 1,
        }
    }
    return x;
}

/// The clock the core delivers over `ms`, in MHz (thousandths).
pub fn clockMilliMhz(e: *const Env, ms: u64) u64 {
    const want = ticksOf(e, ms);
    var adds: u64 = 0;
    const t0 = e.now();
    var t = t0;
    while (t - t0 < want) {
        std.mem.doNotOptimizeAway(chain(4096));
        adds += 4096 * 8;
        t = e.now();
    }
    const ns = @max(nsOf(e, t - t0), 1);
    return @intCast(@as(u128, adds) * 1_000_000 / ns);
}

/// Busy for `ms`: what a page load is to the processor's governor.
pub fn spin(e: *const Env, ms: u64) void {
    const want = ticksOf(e, ms);
    const t0 = e.now();
    while (e.now() - t0 < want) std.mem.doNotOptimizeAway(chain(1024));
}

// ------------------------------------------------------- memory loops

fn copyRate(e: *const Env, dst: []u8, src: []const u8) u64 {
    const want = ticksOf(e, e.case_ms);
    var bytes: u64 = 0;
    const t0 = e.now();
    var t = t0;
    while (bytes == 0 or t - t0 < want) {
        @memcpy(dst, src);
        std.mem.doNotOptimizeAway(dst.ptr);
        bytes += dst.len;
        t = e.now();
    }
    return mbps(e, bytes, t - t0);
}

fn setRate(e: *const Env, dst: []u8) u64 {
    const want = ticksOf(e, e.case_ms);
    var bytes: u64 = 0;
    var v: u8 = 1;
    const t0 = e.now();
    var t = t0;
    while (bytes == 0 or t - t0 < want) {
        @memset(dst, v);
        std.mem.doNotOptimizeAway(dst.ptr);
        v +%= 1;
        bytes += dst.len;
        t = e.now();
    }
    return mbps(e, bytes, t - t0);
}

/// Read every word once a pass: what a scan of a buffer costs.
fn readRate(e: *const Env, src: []align(64) const u8) u64 {
    const words = std.mem.bytesAsSlice(u64, src);
    const want = ticksOf(e, e.case_ms);
    var bytes: u64 = 0;
    var sum: u64 = 0;
    const t0 = e.now();
    var t = t0;
    while (bytes == 0 or t - t0 < want) {
        for (words) |w| sum +%= w;
        std.mem.doNotOptimizeAway(sum);
        bytes += src.len;
        t = e.now();
    }
    return mbps(e, bytes, t - t0);
}

fn totalLen(chunks: []const []align(4096) u8) usize {
    var n: usize = 0;
    for (chunks) |c| n += c.len;
    return n;
}

/// The first half of the pieces copied over the second half.
fn copyChunks(e: *const Env, chunks: []const []align(4096) u8) u64 {
    const half = chunks.len / 2;
    const want = ticksOf(e, e.case_ms);
    var bytes: u64 = 0;
    const t0 = e.now();
    var t = t0;
    while (bytes == 0 or t - t0 < want) {
        for (0..half) |i| {
            @memcpy(chunks[half + i], chunks[i]);
            std.mem.doNotOptimizeAway(chunks[half + i].ptr);
            bytes += chunks[i].len;
        }
        t = e.now();
    }
    return mbps(e, bytes, t - t0);
}

fn setChunks(e: *const Env, chunks: []const []align(4096) u8) u64 {
    const want = ticksOf(e, e.case_ms);
    var bytes: u64 = 0;
    var v: u8 = 1;
    const t0 = e.now();
    var t = t0;
    while (bytes == 0 or t - t0 < want) {
        for (chunks) |c| {
            @memset(c, v);
            std.mem.doNotOptimizeAway(c.ptr);
            bytes += c.len;
        }
        v +%= 1;
        t = e.now();
    }
    return mbps(e, bytes, t - t0);
}

fn readChunks(e: *const Env, chunks: []const []align(4096) u8) u64 {
    const want = ticksOf(e, e.case_ms);
    var bytes: u64 = 0;
    var sum: u64 = 0;
    const t0 = e.now();
    var t = t0;
    while (bytes == 0 or t - t0 < want) {
        for (chunks) |c| {
            for (std.mem.bytesAsSlice(u64, c)) |w| sum +%= w;
            bytes += c.len;
        }
        std.mem.doNotOptimizeAway(sum);
        t = e.now();
    }
    return mbps(e, bytes, t - t0);
}

// --------------------------------------------------------------- pixels

/// One pixel of a source over a destination at `a`/256 (the shape of
/// every translucent paint: read the destination, mix, write it back).
pub inline fn blendPx(d: u32, s: u32, a: u32) u32 {
    const ia = 256 - a;
    const rb = (((s & 0xff00ff) * a + (d & 0xff00ff) * ia) >> 8) & 0xff00ff;
    const g = (((s & 0x00ff00) * a + (d & 0x00ff00) * ia) >> 8) & 0x00ff00;
    return 0xff00_0000 | rb | g;
}

pub fn blendRow(dst: []u32, src: []const u32, a: u32) void {
    for (dst, src) |*d, s| d.* = blendPx(d.*, s, a);
}

/// A colour over a destination at `a`/256 (a translucent fill).
pub fn blendFill(dst: []u32, c: u32, a: u32) void {
    for (dst) |*d| d.* = blendPx(d.*, c, a);
}

const Px = enum { fill, blend_fill, blend };

/// ns a pixel (thousandths) for one pass kind over `dst` (and `src`).
fn pixelRate(e: *const Env, kind: Px, dst: []u32, src: []const u32) u64 {
    const want = ticksOf(e, e.case_ms);
    var px: u64 = 0;
    var c: u32 = 0xff336699;
    const t0 = e.now();
    var t = t0;
    while (px == 0 or t - t0 < want) {
        switch (kind) {
            .fill => @memset(dst, c),
            .blend_fill => blendFill(dst, c, 128),
            .blend => blendRow(dst, src, 128),
        }
        std.mem.doNotOptimizeAway(dst.ptr);
        c +%= 0x010101;
        px += dst.len;
        t = e.now();
    }
    return nsPer(e, t - t0, px);
}

fn asPixels(b: []align(64) u8) []u32 {
    return std.mem.bytesAsSlice(u32, b);
}

// -------------------------------------------------------------- latency

/// A dependent walk over the first `pages` 4 KB pages of `chunks`, one
/// cache line in each (the line's place in its page varies, so the
/// lines spread over the cache's sets), in a random cycle (or in
/// address order): ns a step (thousandths). With few lines and many
/// pages the walk measures the TLB (the lines stay in cache, the
/// translations do not); with every page of a large buffer it measures
/// memory too.
pub fn chase(e: *const Env, chunks: []const []align(4096) u8, pages: usize, random: bool, seed: u64) u64 {
    const order: []u32 = @alignCast(std.mem.bytesAsSlice(u32, e.scratch[0 .. pages * 4]));
    for (order, 0..) |*o, i| o.* = @intCast(i);
    if (random) {
        // Sattolo's algorithm: one cycle through every page.
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        var i: usize = pages - 1;
        while (i > 0) : (i -= 1) {
            const j = r.uintLessThan(usize, i);
            std.mem.swap(u32, &order[i], &order[j]);
        }
    }
    const per = chunks[0].len / 4096;
    const at = struct {
        fn f(cs: []const []align(4096) u8, pp: usize, p: usize) *usize {
            const line = (p * 7) % (4096 / 64);
            return @ptrCast(@alignCast(&cs[p / pp][(p % pp) * 4096 + line * 64]));
        }
    }.f;
    // Each page's line holds the address of the next one in the cycle.
    for (0..pages) |k| {
        const from = if (random) k else order[k];
        const to = if (random) order[k] else order[(k + 1) % pages];
        at(chunks, per, from).* = @intFromPtr(at(chunks, per, to));
    }
    var p: usize = @intFromPtr(at(chunks, per, 0));
    // Once round to warm what fits.
    for (0..pages) |_| p = @as(*const volatile usize, @ptrFromInt(p)).*;
    const want = ticksOf(e, e.case_ms);
    var steps: u64 = 0;
    const t0 = e.now();
    var t = t0;
    while (steps == 0 or t - t0 < want) {
        for (0..4096) |_| p = @as(*const volatile usize, @ptrFromInt(p)).*;
        steps += 4096;
        t = e.now();
    }
    std.mem.doNotOptimizeAway(p);
    return nsPer(e, t - t0, steps);
}

/// ns a first touch of a fresh page (thousandths): the fault, the
/// frame, its zeroing and the mapping.
fn faultCost(e: *const Env, fresh: []align(4096) u8) u64 {
    const pages = fresh.len / 4096;
    const t0 = e.now();
    var i: usize = 0;
    while (i < pages) : (i += 1) @as(*volatile u8, @ptrCast(&fresh[i * 4096])).* = 1;
    return nsPer(e, e.now() - t0, pages);
}

fn opCost(e: *const Env, f: *const fn () void) u64 {
    const want = ticksOf(e, e.case_ms / 2);
    var n: u64 = 0;
    const t0 = e.now();
    var t = t0;
    while (n == 0 or t - t0 < want) {
        for (0..64) |_| f();
        n += 64;
        t = e.now();
    }
    return nsPer(e, t - t0, n);
}

/// The smallest step the counter shows, in ns (thousandths).
fn timerStep(e: *const Env) u64 {
    var best: u64 = std.math.maxInt(u64);
    var prev = e.now();
    var n: usize = 0;
    while (n < 100_000) : (n += 1) {
        const t = e.now();
        if (t != prev) {
            best = @min(best, t - prev);
            prev = t;
            if (best == 1) break;
        }
    }
    return @intCast(@as(u128, best) * 1_000_000_000_000 / @max(e.hz, 1));
}

fn sizeName(buf: []u8, prefix: []const u8, bytes: usize) []const u8 {
    return if (bytes >= 1 << 20)
        std.fmt.bufPrint(buf, "{s}-{d}M", .{ prefix, bytes >> 20 }) catch prefix
    else
        std.fmt.bufPrint(buf, "{s}-{d}K", .{ prefix, bytes >> 10 }) catch prefix;
}

// --------------------------------------------------------------- groups

pub const groups = [_][]const u8{ "machine", "pixels", "script", "web" };

/// The clock, the caches, memory, the TLB, faults, system calls.
pub fn machine(e: *const Env) void {
    var nb: [32]u8 = undefined;
    emit(e, "machine", "clock-cold", clockMilliMhz(e, 2), "MHz");
    spin(e, 200);
    emit(e, "machine", "clock-busy", clockMilliMhz(e, 20), "MHz");
    emit(e, "machine", "timer-hz", e.hz * 1000, "Hz");
    emit(e, "machine", "timer-step", timerStep(e), "ns");
    if (e.fresh) |f| emit(e, "machine", "fault-4K", faultCost(e, f), "ns");

    const small = 64 << 10;
    emit(e, "machine", "memcpy-64K", copyRate(e, e.second[0..small], e.own[0..small]), "MB/s");
    emit(e, "machine", "memset-64K", setRate(e, e.own[0..small]), "MB/s");
    emit(e, "machine", "memcpy-8M", copyRate(e, e.second, e.own), "MB/s");
    emit(e, "machine", "memset-8M", setRate(e, e.own), "MB/s");
    emit(e, "machine", "read-8M", readRate(e, e.own), "MB/s");
    if (e.big.len >= 2) {
        const total = totalLen(e.big);
        emit(e, "machine", sizeName(&nb, "memcpy", total / 2), copyChunks(e, e.big), "MB/s");
        emit(e, "machine", sizeName(&nb, "memset", total), setChunks(e, e.big), "MB/s");
        emit(e, "machine", sizeName(&nb, "read", total), readChunks(e, e.big), "MB/s");
        // The TLB: 256 pages fit every core's TLB here; 4096 do not, and
        // their 4096 lines (256 KB) still fit the cache; the big buffer's
        // every page misses both.
        if (total >= 4096 * 4096) {
            emit(e, "machine", "tlb-256p", chase(e, e.big, 256, true, 1), "ns");
            emit(e, "machine", "tlb-4096p", chase(e, e.big, 4096, true, 2), "ns");
        }
        const pages = @min(total / 4096, e.scratch.len / 4);
        emit(e, "machine", sizeName(&nb, "walk-seq", pages * 4096), chase(e, e.big, pages, false, 3), "ns");
        emit(e, "machine", sizeName(&nb, "walk-rand", pages * 4096), chase(e, e.big, pages, true, 4), "ns");
    }
    if (e.syscall) |f| emit(e, "machine", "syscall", opCost(e, f), "ns");
    if (e.ipc) |f| emit(e, "machine", "ipc-call", opCost(e, f), "ns");
}

/// The loops a paint is made of, over the kinds of buffer the pixel
/// path uses: a domain's own memory, and a shared buffer (the page's
/// viewport, the compositor's surfaces).
pub fn pixels(e: *const Env) void {
    const own = asPixels(e.own);
    const src = asPixels(e.second);
    for (src, 0..) |*p, i| p.* = @truncate(i *% 0x9e3779b1);
    emit(e, "pixels", "fill-8M-own", pixelRate(e, .fill, own, src), "ns/px");
    emit(e, "pixels", "fill50-8M-own", pixelRate(e, .blend_fill, own, src), "ns/px");
    emit(e, "pixels", "blend-8M-own", pixelRate(e, .blend, own, src), "ns/px");
    if (e.shared) |s| {
        const sh = asPixels(s);
        emit(e, "pixels", "fill-8M-shm", pixelRate(e, .fill, sh, src), "ns/px");
        emit(e, "pixels", "fill50-8M-shm", pixelRate(e, .blend_fill, sh, src), "ns/px");
        emit(e, "pixels", "blend-8M-shm", pixelRate(e, .blend, sh, src), "ns/px");
        // The page's band moved into the frame shown, the host's copy.
        emit(e, "pixels", "copy-8M-own-shm", copyRate(e, s, e.second), "MB/s");
    }
}

/// The first line of a run: what ran and where, and the clock as the
/// run began (`bench: start 2026.12.18.1200-c7469ba on rpi5, 4 cores,
/// 8064 MB, 2398 MHz`).
pub fn startLine(buf: []u8, e: *const Env, version: []const u8, board: []const u8, cores: u64, ram_mb: u64) []const u8 {
    const mhz = clockMilliMhz(e, 2) / 1000;
    const v = version[0..@min(version.len, 40)];
    const m = board[0..@min(board.len, 24)];
    return std.fmt.bufPrint(buf, "bench: start {s} on {s}, {d} cores, {d} MB, {d} MHz", .{ v, m, cores, ram_mb, mhz }) catch buf[0..0];
}

/// The last line: how many results, how long, and the clock at the end.
pub fn doneLine(buf: []u8, e: *const Env, results: u64, ticks: u64) []const u8 {
    const mhz = clockMilliMhz(e, 2) / 1000;
    const ms = nsOf(e, ticks) / 1_000_000;
    return std.fmt.bufPrint(buf, "bench: done {d} results in {d}.{d} s, {d} MHz", .{ results, ms / 1000, (ms % 1000) / 100, mhz }) catch buf[0..0];
}

// ------------------------------------------------------------ comparing

pub const Entry = struct { key: []const u8, milli: u64, unit: []const u8 };

/// A result line read back: `bench: group case value unit` (anything
/// else, header and done lines among them, is null). The key is
/// `group case`.
pub fn parseLine(line: []const u8) ?Entry {
    const body = if (std.mem.indexOf(u8, line, "bench: ")) |i| line[i + 7 ..] else return null;
    var it = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, body, "\r\n "), ' ');
    const group = it.next() orelse return null;
    const case = it.next() orelse return null;
    const value = it.next() orelse return null;
    const unit = it.next() orelse return null;
    if (it.next() != null) return null;
    const known = for (groups) |g| {
        if (std.mem.eql(u8, g, group)) break true;
    } else false;
    if (!known) return null;
    const dot = std.mem.indexOfScalar(u8, value, '.');
    const whole = std.fmt.parseInt(u64, if (dot) |d| value[0..d] else value, 10) catch return null;
    var frac: u64 = 0;
    if (dot) |d| {
        const f = value[d + 1 ..];
        if (f.len == 0 or f.len > 3) return null;
        frac = std.fmt.parseInt(u64, f, 10) catch return null;
        for (0..3 - f.len) |_| frac *= 10;
    }
    return .{ .key = body[0 .. group.len + 1 + case.len], .milli = whole * 1000 + frac, .unit = unit };
}

/// Whether a bigger figure is better for this unit (rates) or worse
/// (times).
pub fn higherIsBetter(unit: []const u8) bool {
    return std.mem.endsWith(u8, unit, "/s") or std.mem.eql(u8, unit, "MHz");
}

/// For every case in both texts, a line: the case, A's value, B's, and
/// how many times faster B is (over 1: B is faster, whatever the unit).
pub fn compare(a: []const u8, b: []const u8, out: *std.Io.Writer) !void {
    var ia = std.mem.splitScalar(u8, a, '\n');
    while (ia.next()) |la| {
        const ea = parseLine(la) orelse continue;
        var ib = std.mem.splitScalar(u8, b, '\n');
        const eb = while (ib.next()) |lb| {
            const x = parseLine(lb) orelse continue;
            if (std.mem.eql(u8, x.key, ea.key)) break x;
        } else continue;
        const fa: f64 = @floatFromInt(@max(ea.milli, 1));
        const fb: f64 = @floatFromInt(@max(eb.milli, 1));
        const speed = if (higherIsBetter(ea.unit)) fb / fa else fa / fb;
        try out.print("{s}: {d}.{d:0>3} vs {d}.{d:0>3} {s}: B is {d:.2}x\n", .{ ea.key, ea.milli / 1000, ea.milli % 1000, eb.milli / 1000, eb.milli % 1000, ea.unit, speed });
    }
}

test "a line is formatted and read back" {
    var b: [line_max]u8 = undefined;
    const l1 = formatLine(&b, .{ .group = "machine", .case = "memcpy-8M", .milli = 5_123_456, .unit = "MB/s" });
    try std.testing.expectEqualStrings("bench: machine memcpy-8M 5123 MB/s", l1);
    const e1 = parseLine(l1).?;
    try std.testing.expectEqualStrings("machine memcpy-8M", e1.key);
    try std.testing.expectEqual(@as(u64, 5_123_000), e1.milli);
    var c: [line_max]u8 = undefined;
    const l2 = formatLine(&c, .{ .group = "pixels", .case = "blend-8M-own", .milli = 1_950, .unit = "ns/px" });
    try std.testing.expectEqualStrings("bench: pixels blend-8M-own 1.95 ns/px", l2);
    try std.testing.expectEqual(@as(u64, 1_950), parseLine(l2).?.milli);
    // A system log's stamp and domain go before it; a header is not a result.
    try std.testing.expect(parseLine("12:00:01.000 [bench] bench: machine syscall 210 ns") != null);
    try std.testing.expect(parseLine("bench: start 2026.12.18 on rpi5, 4 cores, 8064 MB") == null);
    try std.testing.expect(parseLine("bench: done 20 results in 3 s") == null);
}

test "two runs compared: rates and times both read faster-is-more" {
    const a = "bench: machine memcpy-8M 1000 MB/s\nbench: pixels blend-8M-own 4.0 ns/px\nbench: machine syscall 300 ns\n";
    const b = "x [bench] bench: pixels blend-8M-own 2.0 ns/px\nbench: machine memcpy-8M 4000 MB/s\n";
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try compare(a, b, &w);
    const got = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, got, "machine memcpy-8M: 1000.000 vs 4000.000 MB/s: B is 4.00x") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "pixels blend-8M-own: 4.000 vs 2.000 ns/px: B is 2.00x") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "syscall") == null);
}

test "blend mixes channel by channel and keeps the pixel opaque" {
    try std.testing.expectEqual(@as(u32, 0xff7f7f7f), blendPx(0xff000000, 0xffffffff, 128));
    try std.testing.expectEqual(@as(u32, 0xff102030), blendPx(0xff102030, 0xff102030, 77));
    try std.testing.expectEqual(@as(u32, 0xffffffff), blendPx(0, 0xffffffff, 256));
}

test "the walks visit every page and the clock loop counts" {
    var page_mem: [64 * 4096]u8 align(4096) = undefined;
    var scratch: [scratch_min]u8 align(4) = undefined;
    const S = struct {
        var t: u64 = 0;
        fn now() u64 {
            t += 1000;
            return t;
        }
        fn sink(_: []const u8, _: Result) void {}
    };
    var a: [64]u8 align(64) = undefined;
    const e: Env = .{ .now = S.now, .hz = 1_000_000_000, .sink = S.sink, .scratch = &scratch, .own = &a, .second = &a, .case_ms = 1 };
    const pieces = [_][]align(4096) u8{ page_mem[0 .. 32 * 4096], page_mem[32 * 4096 ..] };
    _ = chase(&e, &pieces, 64, true, 9);
    // Every page's line is linked: following 64 steps returns to the start.
    const start: usize = @intFromPtr(&page_mem[0]);
    var p = start;
    for (0..64) |_| p = @as(*const usize, @ptrFromInt(p)).*;
    try std.testing.expectEqual(start, p);
    try std.testing.expectEqual(@as(u64, 18), chain(2));
}
