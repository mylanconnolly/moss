//! The few commands every mshl host has that belong to no service:
//! `sleep MS` (the kernel's ticks, rounded up to a tenth of a second), `now`
//! (milliseconds since boot, from the cycle counter — a clock for
//! measuring) and `date` (the wall clock the kernel keeps, as a record:
//! Unix seconds, ISO text, the calendar fields; an err until the system
//! knows the time), and `temp` (the temperature and the fan, asked of the
//! thermal service when the host was given it).

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const mosslib = @import("mosslib");
const mshl = mosslib.mshl;
const civil = shared.civil;
const Value = mshl.Value;

/// What `date` answers.
pub const Date = struct {
    unix: i64,
    ms: i64,
    iso: []const u8,
    year: i64,
    month: i64,
    day: i64,
    hour: i64,
    minute: i64,
    second: i64,
    weekday: i64,
    source: enum { rtc, set },
};

pub fn nowMs() i64 {
    return @intCast(usys.nowMs());
}

/// null = not one of these.
pub fn call(it: *mshl.Interp, name: []const u8, args: []const Value) mshl.Error!?Value {
    if (std.mem.eql(u8, name, "log")) {
        if (args.len < 1 or args[0] != .str) return it.fail("log: a string is needed", .{});
        var line: [200]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&line, "{s}", .{args[0].str[0..@min(args[0].str.len, line.len)]}) catch "");
        return .nothing;
    }
    if (std.mem.eql(u8, name, "sleep")) {
        if (args[0].int < 0) return it.fail("sleep: milliseconds expected", .{});
        usys.sleepMs(@intCast(args[0].int));
        return .nothing;
    }
    if (std.mem.eql(u8, name, "burn")) {
        const secs = args[0].int;
        const cores = args[1].int;
        if (secs < 1 or secs > 3600) return it.fail("burn: 1 to 3600 seconds expected", .{});
        if (cores < 1 or cores > max_burners) return it.fail("burn: 1 to {d} cores expected", .{max_burners});
        if (burners.load(.acquire) != 0) return it.fail("burn: the last one has not finished", .{});
        const until = usys.cycles() +% @as(u64, @intCast(secs)) * usys.cycleHz();
        var started: i64 = 1;
        while (started < cores) : (started += 1) {
            // The stack is the line's memory: every burner is gone
            // before this command answers.
            const stack = it.arena.alignedAlloc(u8, .@"16", burner_stack) catch break;
            _ = burners.fetchAdd(1, .acq_rel);
            if (usys.threadCreate(burnUntil, until, stack) != .ok) {
                _ = burners.fetchSub(1, .acq_rel);
                break;
            }
        }
        spinUntil(until);
        while (burners.load(.acquire) != 0) usys.sleep(1);
        return .{ .int = started };
    }
    if (std.mem.eql(u8, name, "now")) {
        if (args.len != 0) return it.fail("now: takes no arguments", .{});
        return .{ .int = nowMs() };
    }
    if (std.mem.eql(u8, name, "date")) {
        const ms = usys.wallMs() orelse return try it.mkResult(false, .{ .str = "no_clock" });
        const secs: i64 = @intCast(ms / 1000);
        const c = civil.fromUnix(secs);
        var buf: [32]u8 = undefined;
        const iso = try it.arena.dupe(u8, civil.isoText(&buf, secs));
        return try it.mkResult(true, try mshl.toValue(it.arena, Date{
            .unix = secs,
            .ms = @intCast(ms),
            .iso = iso,
            .year = c.year,
            .month = c.month,
            .day = c.day,
            .hour = c.hour,
            .minute = c.minute,
            .second = c.second,
            .weekday = c.weekday,
            .source = if (usys.clockGet().source == .rtc) .rtc else .set,
        }));
    }
    if (std.mem.eql(u8, name, "temp")) {
        if (thermal == 0) return try it.mkResult(false, .{ .str = "no_sensor" });
        const st = switch (usys.callTyped(shared.ThermReq, shared.ThermResp, thermal, .status, 0)) {
            .ok => |rep| switch (rep) {
                .status => |s| s,
                .none => return try it.mkResult(false, .{ .str = "no_sensor" }),
            },
            .err => return try it.mkResult(false, .{ .str = "no_sensor" }),
        };
        const fan = st.fan != shared.ThermResp.no_fan;
        return try it.mkResult(true, try mshl.toValue(it.arena, Temp{
            .celsius = @intCast((st.milli_c + 500) / 1000),
            .millicelsius = @intCast(st.milli_c),
            .fan = fan,
            .fan_step = if (fan) @intCast(st.fan & 0xff) else 0,
            .fan_percent = if (fan) @intCast((st.fan >> 8) & 0xff) else 0,
            .rpm = @intCast(st.rpm),
        }));
    }
    if (std.mem.eql(u8, name, "power-stats")) return try powerRows(it);
    if (std.mem.eql(u8, name, "cpu")) {
        if (firmware == 0) return try it.mkResult(false, .{ .str = "no_firmware" });
        const c = switch (usys.callTyped(shared.FwReq, shared.FwResp, firmware, .cpu, 0)) {
            .ok => |rep| switch (rep) {
                .cpu => |x| x,
                else => return try it.mkResult(false, .{ .str = "no_firmware" }),
            },
            .err => return try it.mkResult(false, .{ .str = "no_firmware" }),
        };
        const p = switch (usys.callTyped(shared.FwReq, shared.FwResp, firmware, .power, 0)) {
            .ok => |rep| switch (rep) {
                .power => |x| x,
                else => return try it.mkResult(false, .{ .str = "no_firmware" }),
            },
            .err => return try it.mkResult(false, .{ .str = "no_firmware" }),
        };
        return try it.mkResult(true, try mshl.toValue(it.arena, Cpu{
            .mhz = @intCast(c.hz / 1_000_000),
            .min_mhz = @intCast(c.min_hz / 1_000_000),
            .max_mhz = @intCast(c.max_hz / 1_000_000),
            .measured_mhz = @intCast(p.measured_hz / 1_000_000),
            .spin_mhz = @intCast(spinMhz()),
            .core_mv = @intCast(p.core_uv / 1000),
            .under_voltage = p.throttled & 0x1_0001 != 0,
            .throttled = p.throttled & 0xe_000e != 0,
        }));
    }
    return null;
}

pub const command_names = [_][]const u8{ "sleep", "now", "date", "log", "temp", "cpu", "power-stats", "burn" };

// `burn SECONDS CORES`: keep that many cores busy for that long, this
// thread and CORES - 1 more, and answer how many ran. For watching what
// the machine does under load (its clock, its fan, its power); it does
// no work and spends only this program's own processor time.
const max_burners = 8;
const burner_stack = 8 << 10;
var burners: std.atomic.Value(u32) = .init(0);

fn spinUntil(until: u64) void {
    // The counter can wrap; the difference cannot be more than an hour.
    while (@as(i64, @bitCast(until -% usys.cycles())) > 0) std.atomic.spinLoopHint();
}

fn burnUntil(until: u64) callconv(.c) void {
    spinUntil(until);
    _ = burners.fetchSub(1, .acq_rel);
}

/// Millions of turns a second of a two-instruction loop that these
/// cores run at one cycle a turn: the processor's clock, near enough,
/// from nothing the firmware says. The best of three, as an interrupt
/// can only make a run slower. 0 where there is no such loop.
fn spinMhz() u64 {
    if (@import("builtin").cpu.arch != .aarch64) return 0;
    const turns: u64 = 4_000_000;
    var best: u64 = 0;
    for (0..3) |_| {
        const t0 = usys.cycles();
        asm volatile (
            \\   mov x9, %[n]
            \\1: subs x9, x9, #1
            \\   b.ne 1b
            :
            : [n] "r" (turns),
            : .{ .x9 = true, .nzcv = true });
        const dt = usys.cycles() -% t0;
        if (dt == 0) continue;
        best = @max(best, turns * usys.cycleHz() / dt / 1_000_000);
    }
    return best;
}

/// The machine's power meter, when this host was given one (`power-stats`).
pub var power: u64 = 0;

/// One row of `power-stats`: something measured, in thousandths of a volt,
/// an amp and a watt; a column the meter does not give for it is 0.
pub const Rail = struct { name: []const u8, mv: i64, ma: i64, mw: i64 };
const power_result = mshl.resultShape(mshl.shapeOf([]const Rail), .{ .word = "no_meter" });

fn powerRows(it: *mshl.Interp) mshl.Error!Value {
    const none = Value{ .str = "no_meter" };
    if (power == 0) return try it.mkResult(false, none);
    const n = switch (usys.callTyped(shared.PowerReq, shared.PowerResp, power, .sample, 0)) {
        .ok => |rep| switch (rep) {
            .sample => |s| s.n,
            else => return try it.mkResult(false, none),
        },
        .err => return try it.mkResult(false, none),
    };
    if (n == 0) return try it.mkResult(false, none);
    var rows: std.ArrayList(Rail) = .empty;
    for (0..n) |i| {
        const w = switch (usys.callTyped(shared.PowerReq, shared.PowerResp, power, .{ .name = .{ .index = i } }, 0)) {
            .ok => |rep| switch (rep) {
                .name => |x| x,
                else => continue,
            },
            .err => continue,
        };
        const r = switch (usys.callTyped(shared.PowerReq, shared.PowerResp, power, .{ .read = .{ .index = i } }, 0)) {
            .ok => |rep| switch (rep) {
                .reading => |x| x,
                else => continue,
            },
            .err => continue,
        };
        var buf: [24]u8 = undefined;
        const name = shared.wordsToStr(&buf, .{ w.a, w.b, w.c });
        // One row for each name, in the order first seen.
        const row = for (rows.items) |*x| {
            if (std.mem.eql(u8, x.name, name)) break x;
        } else blk: {
            try rows.append(it.arena, .{ .name = try it.arena.dupe(u8, name), .mv = 0, .ma = 0, .mw = 0 });
            break :blk &rows.items[rows.items.len - 1];
        };
        const milli: i64 = @intCast((r.micro + 500) / 1000);
        switch (std.enums.fromInt(shared.PowerKind, r.kind) orelse continue) {
            .volts => row.mv = milli,
            .amps => row.ma = milli,
            .watts => row.mw = milli,
        }
    }
    return try it.mkResult(true, try mshl.toValue(it.arena, @as([]const Rail, rows.items)));
}

/// The board's firmware driver, when this host was given it (`cpu`).
pub var firmware: u64 = 0;

/// What `cpu` answers: the processor's clock as set, its limits, and as
/// the firmware measures it; the core voltage; and whether the firmware
/// has seen under-voltage, or capped or throttled the clock, since boot.
pub const Cpu = struct {
    mhz: i64,
    min_mhz: i64,
    max_mhz: i64,
    measured_mhz: i64,
    /// The clock as this program finds it: a loop of one cycle a turn,
    /// timed against the counter. Not the firmware's word.
    spin_mhz: i64,
    core_mv: i64,
    under_voltage: bool,
    throttled: bool,
};
const cpu_result = mshl.resultShape(mshl.shapeOf(Cpu), .{ .word = "no_firmware" });

/// The thermal service, when this host was given it (`temp`).
pub var thermal: u64 = 0;

/// What `temp` answers: the SoC's temperature, and the fan — its step
/// (0 = off .. 4), duty in percent and measured speed; `fan` is false
/// (and the three zero) on a machine whose fan the service does not drive.
pub const Temp = struct {
    celsius: i64,
    millicelsius: i64,
    fan: bool,
    fan_step: i64,
    fan_percent: i64,
    rpm: i64,
};
const temp_result = mshl.resultShape(mshl.shapeOf(Temp), .{ .word = "no_sensor" });

/// The host's log for `log TEXT`: a line a script writes as it runs —
/// what an app says from inside a GUI's `update`, where `echo` would
/// wait for the window to close.
pub var log_h: u64 = 0;

const date_result = mshl.resultShape(mshl.shapeOf(Date), .{ .word = "no_clock" });

pub fn signature(name: []const u8) ?mshl.Signature {
    if (std.mem.eql(u8, name, "log")) return .{ .params = &.{.{ .name = "text", .shape = .string }}, .ret = .nothing };
    if (std.mem.eql(u8, name, "sleep")) return .{ .params = &.{.{ .name = "ms", .shape = .int }}, .ret = .nothing };
    if (std.mem.eql(u8, name, "now")) return .{ .ret = .int };
    if (std.mem.eql(u8, name, "burn")) return .{ .params = &.{ .{ .name = "seconds", .shape = .int }, .{ .name = "cores", .shape = .int } }, .ret = .int };
    if (std.mem.eql(u8, name, "date")) return .{ .ret = date_result };
    if (std.mem.eql(u8, name, "temp")) return .{ .ret = temp_result };
    if (std.mem.eql(u8, name, "cpu")) return .{ .ret = cpu_result };
    if (std.mem.eql(u8, name, "power-stats")) return .{ .ret = power_result };
    return null;
}
