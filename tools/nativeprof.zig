//! A sampling profiler for the host tools (`js`, `webshot`, `jsbench`):
//! where the native code spends its time, when `perf` is not there
//! (`perf_event_paranoid` 2 on the development host) — the engine's own
//! profiler (`lib/js/profile.zig`) times categories and samples
//! JavaScript, and says nothing about which Zig function inside a
//! category is slow.
//!
//! `ITIMER_PROF` sends the process `SIGPROF` once per period of CPU time
//! (1,000 Hz by default, `*_NATIVE_PROFILE_HZ` — but the kernel charges
//! CPU time at its tick, so a rate above `CONFIG_HZ` gets the tick's:
//! the report says the rate it got); the handler records the
//! interrupted PC and, when the build keeps frame pointers (`zig build
//! -Dframe-pointers`), the return addresses of up to 31 callers found by
//! walking the frame chain — bounded by the interrupted stack pointer
//! and the top of the stack `start` was called on, so a frame pointer a
//! libc function left as data ends the walk instead of faulting. Samples
//! go into a buffer mapped at `start` (an atomic index, nothing else:
//! the handler is async-signal-safe); `stop` writes them aggregated by
//! stack, as hexadecimal addresses with counts, and `tools/nativeprof.py`
//! symbolises them with `llvm-addr2line -f -i` (inlined frames named)
//! into self and total time by function and the hottest stacks.
//!
//! Host tools only: it is imported from `tools/`, never from `lib/`, so
//! nothing that runs on moss can contain it.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;

pub const max_depth = 32;
const Sample = struct { n: u32, pcs: [max_depth]usize };

var samples: []Sample = &.{};
var next = std.atomic.Value(usize).init(0);
var lost = std.atomic.Value(usize).init(0);
var stack_hi: usize = 0;
var hz: u32 = 1000;
var running = false;

const itimerval = extern struct {
    interval: linux.timeval,
    value: linux.timeval,
};

/// Start sampling the process at `rate` Hz of CPU time, room for
/// `capacity` samples (when full, the rest are counted as lost).
pub fn start(rate: u32, capacity: usize) !void {
    if (builtin.os.tag != .linux) return error.Unsupported;
    samples = try std.heap.page_allocator.alloc(Sample, capacity);
    // The top of the walkable stack: this frame's caller's, with room
    // for main's own frames above (a frame chain never reaches above
    // the thread's stack, whose top is a few KB over main).
    stack_hi = @frameAddress() + (64 << 10);
    hz = @max(1, rate);
    const act: posix.Sigaction = .{
        .handler = .{ .sigaction = handler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.SIGINFO | posix.SA.RESTART,
    };
    posix.sigaction(.PROF, &act, null);
    const us: isize = @intCast(@max(1, 1_000_000 / hz));
    const it: itimerval = .{ .interval = .{ .sec = 0, .usec = us }, .value = .{ .sec = 0, .usec = us } };
    _ = linux.syscall3(.setitimer, @intFromEnum(linux.ITIMER.PROF), @intFromPtr(&it), 0);
    running = true;
}

/// From the environment: `PREFIX_NATIVE_PROFILE` set starts it
/// (`PREFIX_NATIVE_PROFILE_HZ` the rate); whether it started.
pub fn startFromEnv(comptime prefix: []const u8) bool {
    if (std.c.getenv(prefix ++ "_NATIVE_PROFILE") == null) return false;
    const rate: u32 = if (std.c.getenv(prefix ++ "_NATIVE_PROFILE_HZ")) |v| std.fmt.parseInt(u32, std.mem.span(v), 10) catch 1000 else 1000;
    start(rate, 1 << 18) catch |e| {
        std.debug.print("nativeprof: cannot start: {s}\n", .{@errorName(e)});
        return false;
    };
    return true;
}

fn handler(_: posix.SIG, _: *const posix.siginfo_t, ctx_ptr: ?*anyopaque) callconv(.c) void {
    const ctx = std.debug.cpu_context.fromPosixSignalContext(ctx_ptr) orelse return;
    const i = next.fetchAdd(1, .monotonic);
    if (i >= samples.len) {
        _ = lost.fetchAdd(1, .monotonic);
        return;
    }
    const s = &samples[i];
    s.pcs[0] = @intCast(ctx.getPc());
    var n: u32 = 1;
    const sp: usize = @intCast(spOf(ctx));
    var fp: usize = @intCast(ctx.getFp());
    // Only frames between the interrupted stack pointer and the stack's
    // top, rising, aligned: anything else is not a frame of this stack
    // (another thread's samples keep their PC alone).
    while (n < max_depth and fp >= sp and fp < stack_hi - 16 and fp % @alignOf(usize) == 0) {
        const words: [*]const usize = @ptrFromInt(fp);
        const ret = words[1];
        if (ret == 0) break;
        s.pcs[n] = ret;
        n += 1;
        const up = words[0];
        if (up <= fp) break;
        fp = up;
    }
    s.n = n;
}

fn spOf(ctx: std.debug.cpu_context.Native) u64 {
    return switch (builtin.cpu.arch) {
        .x86_64 => ctx.gprs.get(.rsp),
        .aarch64 => ctx.sp,
        else => 0,
    };
}

/// Stop sampling and write the samples, aggregated by stack, to `path`:
/// a header line, the executable's mapping, then `count addr addr …`
/// per distinct stack (innermost first; callers are return addresses).
pub fn stop(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    if (!running) return;
    running = false;
    const off: itimerval = .{ .interval = .{ .sec = 0, .usec = 0 }, .value = .{ .sec = 0, .usec = 0 } };
    _ = linux.syscall3(.setitimer, @intFromEnum(linux.ITIMER.PROF), @intFromPtr(&off), 0);
    const taken = @min(next.load(.monotonic), samples.len);
    // The rate the samples came at: per second of the process's CPU time.
    const ru = std.posix.getrusage(0);
    const cpu_s = @as(f64, @floatFromInt(ru.utime.sec + ru.stime.sec)) + @as(f64, @floatFromInt(ru.utime.usec + ru.stime.usec)) / 1e6;
    const got_hz: u64 = if (cpu_s > 0) @intFromFloat(@as(f64, @floatFromInt(taken)) / cpu_s) else 0;
    const Ctx = struct {
        pub fn hash(_: @This(), k: []const usize) u64 {
            return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(k));
        }
        pub fn eql(_: @This(), a: []const usize, b: []const usize) bool {
            return std.mem.eql(usize, a, b);
        }
    };
    var stacks: std.HashMapUnmanaged([]const usize, u32, Ctx, 80) = .empty;
    defer stacks.deinit(gpa);
    for (samples[0..taken]) |*s| {
        const gop = try stacks.getOrPut(gpa, s.pcs[0..s.n]);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    const ww = &w.writer;
    try ww.print("# nativeprof hz={d} (got {d} per CPU second) samples={d} lost={d} stacks={d}\n", .{ hz, got_hz, taken, lost.load(.monotonic), stacks.count() });
    // The executable's own mapping, so a position-independent build is
    // symbolised by offset.
    if (std.Io.Dir.cwd().readFileAlloc(io, "/proc/self/maps", gpa, .limited(1 << 20))) |maps| {
        defer gpa.free(maps);
        var self_buf: [std.fs.max_path_bytes]u8 = undefined;
        const self = self_buf[0 .. std.process.executablePath(io, &self_buf) catch 0];
        var lines = std.mem.splitScalar(u8, maps, '\n');
        while (lines.next()) |line| {
            if (self.len > 0 and std.mem.endsWith(u8, line, self)) try ww.print("map {s}\n", .{line});
        }
        try ww.print("exe {s}\n", .{self});
    } else |_| {}
    var it = stacks.iterator();
    while (it.next()) |e| {
        try ww.print("{d}", .{e.value_ptr.*});
        for (e.key_ptr.*) |pc| try ww.print(" {x}", .{pc});
        try ww.writeByte('\n');
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = w.written() });
    std.debug.print("nativeprof: {d} samples ({d} lost) at {d} Hz asked, {d} got, in {s}; tools/nativeprof.py {s}\n", .{ taken, lost.load(.monotonic), hz, got_hz, path, path });
    std.heap.page_allocator.free(samples);
    samples = &.{};
}

/// `stop` to the path `PREFIX_NATIVE_PROFILE_OUT` names, or
/// `native-profile.txt`.
pub fn stopFromEnv(comptime prefix: []const u8, gpa: std.mem.Allocator, io: std.Io) void {
    const path: []const u8 = if (std.c.getenv(prefix ++ "_NATIVE_PROFILE_OUT")) |v| std.mem.span(v) else "native-profile.txt";
    stop(gpa, io, path) catch |e| std.debug.print("nativeprof: cannot write {s}: {s}\n", .{ path, @errorName(e) });
}
