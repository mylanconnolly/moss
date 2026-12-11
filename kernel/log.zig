//! Boot/panic logger over the port's console (arch.console). Formats into a fixed stack buffer so it
//! works with no allocator and inside the panic path. A spinlock keeps lines
//! from different cores whole; never call while holding the scheduler lock.
//!
//! Who writes the console. Until a driver exists, and again in a panic,
//! the kernel does, polled — there is nobody else. Once a userspace
//! driver claims the console's UART (`claim`: the serial console driver
//! on a machine whose console is a platform UART), the device is that
//! driver's alone: the kernel stops touching it, a log line is only
//! appended to the ring, and the driver reads the ring (`consoleRead`)
//! and transmits it between whatever its client writes. One writer per
//! device, and it is the driver — two writers each polling "the FIFO
//! has room" lost and interleaved bytes on the Raspberry Pi 5.
//!
//! The kernel takes the console back when the driver dies (`release`)
//! or the machine is past helping (`takeover`: a panic, a hang dump),
//! and first prints whatever the driver had not yet confirmed — the
//! `from` of each read acknowledges all before it — so a line can be
//! shown twice across a handover and is never lost.

const std = @import("std");
const lock = @import("lock.zig");
const arch = @import("arch.zig");
const clock = @import("clock.zig");
const shared = @import("shared");
const mem = @import("mem.zig");

var lk: lock.SpinLock = .{};

pub const Level = enum {
    debug,
    info,
    warn,
    err,

    fn tag(self: Level) []const u8 {
        return switch (self) {
            .debug => "debug",
            .info => "info ",
            .warn => "warn ",
            .err => "error",
        };
    }
};

/// A line's stamp: the wall clock (`03:14:22.123`) once it is known,
/// the counter's seconds since boot (`+12.345`) before that.
/// Set by the panic handler before its first line: the other cores'
/// ticks stop while a panic reports, and the cross-core watchdog must
/// not panic over that (`timer.watchCores`).
pub var panicking: bool = false;

pub fn stamp(buf: []u8) []const u8 {
    const hz = arch.cpu.cycleHz();
    const up_ms: u64 = if (hz == 0) 0 else arch.cpu.cycles() / (hz / 1000);
    const c = clock.get();
    if (c.source != .none) return shared.civil.clockText(buf, c.boot_epoch_ms + up_ms);
    return std.fmt.bufPrint(buf, "+{d}.{d:0>3}", .{ up_ms / 1000, up_ms % 1000 }) catch buf[0..0];
}

pub fn log(level: Level, comptime fmt: []const u8, args: anytype) void {
    var st: [16]u8 = undefined;
    print("{s} [{s}] " ++ fmt ++ "\n", .{ stamp(&st), level.tag() } ++ args);
}

pub fn debug(comptime fmt: []const u8, args: anytype) void {
    log(.debug, fmt, args);
}

pub fn info(comptime fmt: []const u8, args: anytype) void {
    log(.info, fmt, args);
}

pub fn warn(comptime fmt: []const u8, args: anytype) void {
    log(.warn, fmt, args);
}

pub fn err(comptime fmt: []const u8, args: anytype) void {
    log(.err, fmt, args);
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        break :blk "<log line too long>\n";
    };
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (owner == null) arch.console.write(line);
    for (line) |c| {
        ring[ring_head % ring_size] = c;
        ring_head += 1;
        keptByte(c);
    }
}

// ------------------------------------------------- the console's owner

/// The domain whose driver holds the console (an opaque token), or null
/// while the kernel writes it.
var owner: ?*anyopaque = null;
/// The interrupt line whose notification wakes the owner: its device's.
var owner_intid: u32 = 0;
/// Everything in the ring before this offset has reached the console.
var acked: u64 = 0;
/// The ring head the owner was last woken for.
var woken_for: u64 = 0;

/// Hand the console to a driver: from here on, log lines only enter the
/// ring. Returns the offset the driver reads from (everything before it
/// the kernel has already printed). False when another driver holds it.
pub fn claim(who: *anyopaque, intid: u32) ?u64 {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (owner != null and owner != who) return null;
    owner = who;
    owner_intid = intid;
    acked = ring_head;
    woken_for = ring_head;
    return ring_head;
}

/// The owner's read: `from` acknowledges everything before it as
/// printed. Null for anyone but the owner.
pub fn consoleRead(who: *anyopaque, from: u64, buf: []u8) ?Read {
    {
        const irqs = lk.lockIrqSave();
        defer lk.unlockRestore(irqs);
        if (owner != who) return null;
        acked = @max(acked, @min(from, ring_head));
    }
    return read(from, buf);
}

/// The owner is gone (its domain destroyed): the kernel writes the
/// console again, starting with what was never confirmed.
pub fn release(who: *anyopaque) void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (owner != who) return;
    reclaimLocked();
}

/// The machine is past helping (a panic, a hang dump): whoever owned
/// the console, the kernel writes it from now on.
pub fn takeover() void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (owner != null) reclaimLocked();
}

fn reclaimLocked() void {
    owner = null;
    // The terminal may be mid-line (a prompt): start clean. The driver
    // may have been writing the times in the system's zone; the kernel
    // knows no zone, so it says what its own are before it writes them.
    arch.console.write("\n[the kernel writes this console again; its times are UTC]\n");
    const oldest = if (ring_head > ring_size) ring_head - ring_size else 0;
    var at = @max(acked, oldest);
    while (at < ring_head) : (at += 1) arch.console.write(&.{ring[at % ring_size]});
    acked = ring_head;
}

/// From the timekeeper's tick: the interrupt line to poke when the ring
/// holds lines the owner has not been woken for — at most one wakeup a
/// tick however much is logged. (Signalling from `print` itself would
/// take scheduler locks under any caller's.)
pub fn wakeLine() ?u32 {
    if (owner == null) return null;
    const head = @atomicLoad(u64, &ring_head, .monotonic);
    if (head == woken_for) return null;
    woken_for = head;
    return owner_intid;
}

// The recent log as bytes: every line printed, kernel's and domains',
// in a ring the `log_read` syscall copies out by offset — a log viewer's
// window onto the machine, without a second logging path. The offset is
// the count of bytes ever written, so a reader resumes where it left off
// and can tell when the ring has dropped what it had not read.
const ring_size = 128 << 10;
var ring: [ring_size]u8 = undefined;
var ring_head: u64 = 0;

pub const Read = struct { n: usize, start: u64, head: u64 };

/// Copy the log from offset `from` into `buf`: whole lines when more
/// remains after the buffer (the last partial line is left for the next
/// call), so a reader never splits one. `from` older than the ring holds
/// resumes at the first whole line kept.
pub fn read(from: u64, buf: []u8) Read {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    const oldest = if (ring_head > ring_size) ring_head - ring_size else 0;
    var start = @min(@max(from, oldest), ring_head);
    if (from < oldest) {
        while (start < ring_head and ring[start % ring_size] != '\n') start += 1;
        if (start < ring_head) start += 1;
    }
    var n: usize = 0;
    while (start + n < ring_head and n < buf.len) : (n += 1) buf[n] = ring[(start + n) % ring_size];
    if (n == buf.len and start + n < ring_head) {
        if (std.mem.lastIndexOfScalar(u8, buf[0..n], '\n')) |nl| n = nl + 1;
    }
    return .{ .n = n, .start = start, .head = ring_head };
}

// ------------------------------------------------------- the kept ring
// Every line, also framed into memory a warm reset leaves alone (the
// port's `kept_ring` range), so the next boot can recover the end of
// this one: a panic's own lines, the second before a hang. The kernel
// only appends here; the log keeper reads the previous boot's records
// (`log_read`'s selectors, under introspect) and keeps the ones it had
// not. shared/keptring.zig has the format and the hostile-input walker.

const keptring = shared.keptring;

/// The half this boot writes, once the range is adopted.
var kept: ?keptring.Half = null;
/// The previous boot's half, until it is released.
var prev_half: ?[]u8 = null;
var kept_info: keptring.Info = std.mem.zeroes(keptring.Info);
var kept_region: []u8 = &.{};
var kept_base: u64 = 0;
/// The line being assembled (a line may come in several prints), and
/// where it begins in the live log.
var line_buf: [keptring.max_text]u8 = undefined;
var line_len: usize = 0;
var line_pos: u64 = 0;
/// False when the previous boot panicked soon after it began: a panic
/// now halts rather than resets (`panic=reset`'s loop guard).
pub var reset_allowed = true;
/// `panic=reset` on the command line.
pub var panic_reset = false;
var prev_walk: keptring.Walk = undefined;

fn keptByte(c: u8) void {
    if (c == '\n') {
        if (kept) |k| k.append(line_pos, line_buf[0..line_len]);
        line_len = 0;
        line_pos = ring_head;
        return;
    }
    if (line_len < line_buf.len) {
        line_buf[line_len] = c;
        line_len += 1;
    }
}

fn mix(x0: u64) u64 {
    var x = x0 +% 0x9e37_79b9_7f4a_7c15;
    x = (x ^ (x >> 30)) *% 0xbf58_476d_1ce4_e5b9;
    x = (x ^ (x >> 27)) *% 0x94d0_49bb_1331_11eb;
    return x ^ (x >> 31);
}

/// Take the port's range for the kept ring (before the allocator runs:
/// the port has reserved it): find the previous boot's half, begin this
/// boot's in the other, and copy into it the lines logged so far. Then
/// say, in one line, what was found.
pub fn adoptKept(kr: arch.platform.KeptRing) void {
    var why_none: []const u8 = "";
    {
        const irqs = lk.lockIrqSave();
        defer lk.unlockRestore(irqs);
        switch (kr) {
            .none => |w| {
                kept_info.state = 2;
                why_none = w;
            },
            .range => |r| {
                const region = mem.physToPtr([*]u8, r.base)[0..keptring.region_size];
                kept_region = region;
                kept_base = r.base;
                // What was there seeds the nonce too: after a power cycle
                // RAM holds noise, and the counter starts from zero.
                var seed: u64 = arch.cpu.cycles() ^ r.base;
                for (0..8) |i| seed = mix(seed ^ std.mem.readInt(u64, region[i * 8 ..][0..8], .little) ^ std.mem.readInt(u64, region[keptring.half_size + i * 8 ..][0..8], .little));
                const p = keptring.pick(region);
                var cur: usize = 0;
                var gen: u64 = 1;
                if (p.found) |f| {
                    const ph = region[@as(usize, f.half) * keptring.half_size ..][0..keptring.half_size];
                    prev_half = ph;
                    cur = 1 - @as(usize, f.half);
                    gen = f.gen +% 1;
                    seed = mix(seed ^ f.nonce);
                    prev_walk = keptring.Walk.init(ph);
                    while (prev_walk.next()) |_| {}
                    kept_info.state = 1;
                    kept_info.prev_nonce = f.nonce;
                    kept_info.prev_gen = f.gen;
                    kept_info.prev_flags = f.flags;
                    kept_info.prev_panic_s = f.panic_s;
                    kept_info.prev_records = prev_walk.records;
                    kept_info.prev_bytes = prev_walk.bytes;
                    kept_info.prev_torn_at = prev_walk.torn_at orelse std.math.maxInt(u64);
                    reset_allowed = keptring.resetAllowed(f);
                } else {
                    kept_info.state = 0;
                    kept_info.why = @intFromEnum(p.why);
                }
                const half = keptring.Half.of(region[cur * keptring.half_size ..][0..keptring.half_size]);
                half.begin(mix(seed), gen);
                kept_info.nonce = half.h.nonce;
                kept_info.gen = gen;
                // The lines logged before now, oldest first.
                const oldest = if (ring_head > ring_size) ring_head - ring_size else 0;
                var at = oldest;
                if (oldest > 0) {
                    while (at < line_pos and ring[at % ring_size] != '\n') at += 1;
                    at += 1;
                }
                var start = at;
                var buf: [keptring.max_text]u8 = undefined;
                var n: usize = 0;
                while (at < line_pos) : (at += 1) {
                    const c = ring[at % ring_size];
                    if (c == '\n') {
                        half.append(start, buf[0..n]);
                        n = 0;
                        start = at + 1;
                    } else if (n < buf.len) {
                        buf[n] = c;
                        n += 1;
                    }
                }
                kept = half;
            },
        }
    }
    switch (kept_info.state) {
        2 => info("previous ring: not kept on this machine ({s})", .{why_none}),
        1 => {
            var tb: [64]u8 = undefined;
            const torn = if (kept_info.prev_torn_at != std.math.maxInt(u64)) (std.fmt.bufPrint(&tb, "; records torn at offset {d}, the ones before kept", .{kept_info.prev_torn_at}) catch "") else "";
            const how: []const u8 = if (kept_info.prev_flags & keptring.Flags.panicked != 0) "ended by a panic" else if (kept_info.prev_flags & keptring.Flags.clean_stop != 0) "stopped cleanly" else "stopped without a word (a hang, a reset or the power)";
            info("previous ring: found {d} bytes, {d} records of boot {x:0>16} at 0x{x}, {s}{s}", .{ kept_info.prev_bytes, kept_info.prev_records, kept_info.prev_nonce, kept_base, how, torn });
            if (kept_info.prev_flags & keptring.Flags.panicked != 0)
                info("previous ring: that boot panicked {d} s after it began{s}", .{ kept_info.prev_panic_s, if (!reset_allowed) "; a panic in this boot halts rather than resets (panic=reset's loop guard)" else "" });
        },
        else => info("previous ring: none at 0x{x} ({s})", .{ kept_base, switch (@as(keptring.Absent, @enumFromInt(kept_info.why))) {
            .magic => "header magic absent",
            .checksum => "header checksum bad",
            .version => "header version mismatch",
            .bounds => "header bounds bad",
        } }),
    }
}

/// The boot is ending: how. A panic records when; a stop asked for
/// (reset, power off) says it was clean. Then what is in the caches is
/// put in memory, so a reset that does not write them back keeps it.
pub fn keptStop(panicked: bool) void {
    const k = kept orelse return;
    if (panicked) {
        const hz = arch.cpu.cycleHz();
        k.h.panic_s = if (hz == 0) 0 else @intCast(@min(arch.cpu.cycles() / hz, std.math.maxInt(u32)));
        k.h.flags = k.h.flags | keptring.Flags.panicked;
    } else k.h.flags = k.h.flags | keptring.Flags.clean_stop;
    if (@hasDecl(arch.cpu, "cleanToMemory")) arch.cpu.cleanToMemory(kept_region.ptr, kept_region.len);
}

/// `log_read`'s info selector.
pub fn keptInfo() keptring.Info {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    return kept_info;
}

/// `log_read`'s previous-ring selector: the previous boot's records from
/// position `from` on, each as `pos text\n`, whole records only. `start`
/// is the first one's position, `head` one past the last's.
pub fn readPrev(from: u64, buf: []u8) Read {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    const ph = prev_half orelse return .{ .n = 0, .start = from, .head = from };
    prev_walk = keptring.Walk.init(ph);
    var n: usize = 0;
    var first: ?u64 = null;
    var next_pos: u64 = from;
    while (prev_walk.next()) |rec| {
        if (rec.pos < from) continue;
        var pb: [24]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{d} ", .{rec.pos}) catch break;
        if (n + p.len + rec.text.len + 1 > buf.len) break;
        @memcpy(buf[n .. n + p.len], p);
        n += p.len;
        @memcpy(buf[n .. n + rec.text.len], rec.text);
        n += rec.text.len;
        buf[n] = '\n';
        n += 1;
        if (first == null) first = rec.pos;
        next_pos = rec.pos + 1;
    }
    return .{ .n = n, .start = first orelse from, .head = next_pos };
}

/// `log_read`'s release selector: the previous ring is zeroed. Its half
/// stays the port's (this boot's successor writes it), and holds nothing.
pub fn releasePrev() void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    const ph = prev_half orelse return;
    @memset(ph, 0);
    prev_half = null;
    if (kept_info.state == 1) kept_info.state = 3;
}
