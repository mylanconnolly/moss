//! `bench` on the development host (`zig build bench-host`): the
//! `machine` and `pixels` groups of lib/perfloops.zig over the host's
//! own memory, printed in the format moss's `bench` prints, so the
//! host's table lines up with QEMU's and the Raspberry Pi's. Linux only
//! (mmap for fresh pages, the monotonic clock, getpid for the system
//! call); built ReleaseSafe, as moss's programs are.
//!
//! `zig build benchcmp -- A B` reads two result files (a board's serial
//! log is one: only `bench:` lines are read) and prints, case by case,
//! how many times faster B is.

const std = @import("std");
const linux = std.os.linux;
const builtin = @import("builtin");
const perf = @import("mosslib").perfloops;

fn now() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn out(s: []const u8) void {
    _ = linux.write(1, s.ptr, s.len);
    _ = linux.write(1, "\n", 1);
}

var count: u64 = 0;

fn sink(line: []const u8, _: perf.Result) void {
    count += 1;
    out(line);
}

fn getpid() void {
    std.mem.doNotOptimizeAway(linux.getpid());
}

fn map(len: usize) []align(4096) u8 {
    const r = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(r) != .SUCCESS) {
        out("bench: the host would not map memory");
        linux.exit(1);
    }
    return @as([*]align(4096) u8, @ptrFromInt(r))[0..len];
}

fn readFile(path: [*:0]const u8, buf: []u8) []const u8 {
    const fd = linux.open(path, .{}, 0);
    if (linux.errno(fd) != .SUCCESS) return "";
    defer _ = linux.close(@intCast(fd));
    var n: usize = 0;
    while (n < buf.len) {
        const r = linux.read(@intCast(fd), buf[n..].ptr, buf.len - n);
        if (linux.errno(r) != .SUCCESS or r == 0) break;
        n += r;
    }
    return buf[0..n];
}

var file_a: [8 << 20]u8 = undefined;
var file_b: [8 << 20]u8 = undefined;
var scratch: [perf.scratch_min]u8 align(4) = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |first| {
        if (std.mem.eql(u8, first, "compare")) {
            const a = args.next() orelse return out("benchcmp: A B (two result files)");
            const b = args.next() orelse return out("benchcmp: A B (two result files)");
            var buf: [64 << 10]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            perf.compare(readFile(a, &file_a), readFile(b, &file_b), &w) catch {};
            _ = linux.write(1, w.buffered().ptr, w.buffered().len);
            return;
        }
    }
    const own = map(16 << 20);
    const shared = map(8 << 20);
    const big = map(64 << 20);
    const fresh = map(4096 * 4096);
    @memset(own, 1);
    @memset(shared, 2);
    @memset(big, 3);
    var pieces: [8][]align(4096) u8 = undefined;
    for (&pieces, 0..) |*pc, i| pc.* = @alignCast(big[i * (8 << 20) ..][0 .. 8 << 20]);
    const e: perf.Env = .{
        .now = now,
        .hz = 1_000_000_000,
        .sink = sink,
        .scratch = &scratch,
        .own = own[0 .. 8 << 20],
        .second = own[8 << 20 ..],
        .shared = shared,
        .big = &pieces,
        .fresh = fresh,
        .syscall = getpid,
    };
    var b: [perf.line_max]u8 = undefined;
    var info: linux.Sysinfo = undefined;
    _ = linux.sysinfo(&info);
    const ram_mb = @as(u64, info.totalram) * info.mem_unit >> 20;
    const cores = std.Thread.getCpuCount() catch 0;
    out(perf.startLine(&b, &e, "host", "host-" ++ @tagName(builtin.cpu.arch), cores, ram_mb));
    const t0 = now();
    perf.machine(&e);
    perf.pixels(&e);
    out(perf.doneLine(&b, &e, count, now() - t0));
}
