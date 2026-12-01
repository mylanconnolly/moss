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
    return null;
}

pub const command_names = [_][]const u8{ "sleep", "now", "date", "log", "temp" };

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
    if (std.mem.eql(u8, name, "date")) return .{ .ret = date_result };
    if (std.mem.eql(u8, name, "temp")) return .{ .ret = temp_result };
    return null;
}
