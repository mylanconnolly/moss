//! The thermal service: the one program that reads the SoC's
//! temperature and sets the cooling fan (the Raspberry Pi 5's sensor in
//! the SoC's AVS monitor block, and the fan on the fourth channel of
//! RP1's second PWM block).
//!
//! It owns both devices, and one pin (the fan's PWM line, handed to it
//! by the pin driver). Once a second it reads the temperature and steps
//! the fan as the board's devicetree prescribes; anyone given this
//! service may ask what the temperature and the fan are (`ThermReq`),
//! and nobody may tell it what to do.
//!
//! The numbers below are the devicetree's (bcm2712-rpi-5-b: the
//! cpu-thermal zone and the cooling_fan node), written here as
//! constants: a driver is handed a device, not the tree's properties.
//!
//! Not here yet: anything done about a critical temperature beyond
//! saying so and running the fan flat out, and slowing the processor
//! down (see ROADMAP).
//!
//! On a machine with no such sensor it stays up and answers `none`.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("thermal"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// The sensor: one register, a ten-bit reading that falls as the
// temperature rises (thousandths of a degree = offset + slope * reading).
const temp_status = 0x200;
const temp_valid: u32 = (1 << 16) | (1 << 10);
const temp_data: u32 = 0x3ff;
const temp_slope: i64 = -550;
const temp_offset: i64 = 450_000;

// The fan's steps: at or above each temperature the fan is at the step
// after it, and it steps back down once the temperature is `hysteresis`
// below. Duties are out of 255.
const trips = [_]i64{ 50_000, 60_000, 67_500, 75_000 };
const hysteresis: i64 = 5_000;
const duties = [_]u32{ 0, 75, 125, 175, 250 };
const critical: i64 = 110_000;

// RP1's PWM block (the vendor kernel's pwm-rp1 names). The fan is
// channel 3, inverted; the block also holds the fan's measured speed.
const pwm_global = 0x00;
const pwm_fan_rpm = 0x3c;
const fan_channel = 3;
const pwm_ctrl = 0x14 + fan_channel * 16;
const pwm_range = 0x18 + fan_channel * 16;
const pwm_duty = 0x20 + fan_channel * 16;
const ctrl_trailing_edge: u32 = (1 << 8) | (1 << 0);
const ctrl_inverted: u32 = 1 << 3;
const global_update: u32 = 1 << 31;
/// The rate the tree assigns the block's clock.
const pwm_clock_hz: u64 = 50_000_000;
/// The period when the bootloader left none: the tree's 41566 ns in
/// ticks of that clock.
const default_range: u32 = 2078;
/// The fan's line is pin 45; PWM1 is its alternate function 0.
const fan_pin_function = 0;

const bit_tick: u64 = 1;

var glog: u64 = 0;
var sensor: u64 = 0;
var pwm: u64 = 0;
var range: u32 = 0;
var step: usize = 0;
var milli_c: i64 = 0;
var warned_critical_s: u64 = 0;
var ticker: u64 = 0;

fn logf(comptime fmt: []const u8, args: anytype) void {
    var line: [160]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, fmt, args) catch "thermal: (a line too long to log)");
}

fn sreg(off: u64) *volatile u32 {
    return @ptrFromInt(sensor + off);
}

fn preg(off: u64) *volatile u32 {
    return @ptrFromInt(pwm + off);
}

/// The temperature in thousandths of a degree, or null when the sensor
/// has no reading ready.
fn readTemp() ?i64 {
    const v = sreg(temp_status).*;
    if (v & temp_valid == 0) return null;
    return temp_offset + temp_slope * @as(i64, v & temp_data);
}

/// The step the fan belongs at for temperature `t`, coming from `from`.
fn stepFor(t: i64, from: usize) usize {
    var s = from;
    while (s < trips.len and t >= trips[s]) s += 1;
    while (s > 0 and t < trips[s - 1] - hysteresis) s -= 1;
    return s;
}

fn setFan(s: usize) void {
    step = s;
    if (pwm == 0) return;
    preg(pwm_duty).* = range * duties[s] / 255;
    preg(pwm_range).* = range;
    preg(pwm_ctrl).* = ctrl_trailing_edge | ctrl_inverted;
    preg(pwm_global).* = preg(pwm_global).* | (1 << fan_channel);
    preg(pwm_global).* = preg(pwm_global).* | global_update;
}

fn rpm() u64 {
    return if (pwm == 0) 0 else preg(pwm_fan_rpm).*;
}

/// Take the fan: the PWM block behind the bus driver's link, and its
/// pin. False (and nothing driven) when any of the four is missing.
fn takeFan(setup: *const boot.Setup) bool {
    const dev = setup.device(.rp1_pwm);
    const bus = setup.cap(.bus);
    const pin = setup.cap(.pin);
    const clock = setup.cap(.devclock);
    if (dev == 0 or bus == 0 or pin == 0 or clock == 0) return false;
    // RP1 is behind the PCIe link: nothing answers until its driver
    // has the link's addressing in place.
    switch (usys.callTyped(shared.BusReq, shared.BusResp, bus, .ready, 0)) {
        .ok => |r| if (r != .up) return false,
        .err => return false,
    }
    // The block counts nothing until its clock runs, and the bootloader
    // leaves that clock stopped (read on the board, 2026-12-01: every
    // register took its value and the fan's line never moved).
    switch (usys.callTyped(shared.ClockReq, shared.ClockResp, clock, .{ .run = .{ .hz = pwm_clock_hz } }, 0)) {
        .ok => |r| switch (r) {
            .running => |c| if (c.hz != pwm_clock_hz) return false,
            else => return false,
        },
        .err => return false,
    }
    const m = usys.mmioMap(dev);
    if (m.err != .ok) return false;
    pwm = m.data[0];
    logf("thermal: the fan as the bootloader left it: global {x:0>8}, control {x:0>8}, period {d}, duty {d}, {d} rpm", .{ preg(pwm_global).*, preg(pwm_ctrl).*, preg(pwm_range).*, preg(pwm_duty).*, rpm() });
    range = preg(pwm_range).*;
    if (range == 0) range = default_range;
    switch (usys.callTyped(shared.PinReq, shared.PinResp, pin, .{ .function = .{ .alt = fan_pin_function } }, 0)) {
        .ok => |r| if (r != .ok) {
            pwm = 0;
            return false;
        },
        .err => {
            pwm = 0;
            return false;
        },
    }
    return true;
}

fn tick(uptime_s: u64) void {
    const t = readTemp() orelse return;
    milli_c = t;
    const want = if (t >= critical) duties.len - 1 else stepFor(t, step);
    if (want != step) {
        setFan(want);
        logf("thermal: {d}.{d} C, fan to step {d} of 4 ({d}%), {d} rpm before the change", .{ @divTrunc(t, 1000), @divTrunc(@mod(t, 1000), 100), want, duties[want] * 100 / 255, rpm() });
    }
    if (t >= critical and (warned_critical_s == 0 or uptime_s - warned_critical_s >= 60)) {
        warned_critical_s = @max(uptime_s, 1);
        logf("thermal: CRITICAL: {d} C, at or above the board's limit of {d} C; nothing here can slow the processor or power off", .{ @divTrunc(t, 1000), @divTrunc(critical, 1000) });
    }
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    const dev = setup.device(.thermal);
    if (dev != 0) {
        const m = usys.mmioMap(dev);
        if (m.err != .ok) usys.exit(161);
        sensor = m.data[0];
    }
    if (sensor == 0) {
        logf("thermal: no temperature sensor on this machine; answering that there is none", .{});
    } else {
        const fan = takeFan(&setup);
        if (readTemp()) |t| milli_c = t;
        if (fan) {
            // Start from the step the temperature calls for, not from off.
            setFan(stepFor(milli_c, 0));
            logf("thermal: {d}.{d} C; fan at step {d} of 4 ({d}%), set once a second from here", .{ @divTrunc(milli_c, 1000), @divTrunc(@mod(milli_c, 1000), 100), step, duties[step] * 100 / 255 });
            // What the block holds after the first setting, and what is
            // on the fan's line: sixteen readings of the pin.
            var high: u32 = 0;
            for (0..16) |_| {
                switch (usys.callTyped(shared.PinReq, shared.PinResp, setup.cap(.pin), .read, 0)) {
                    .ok => |r| switch (r) {
                        .level => |l| high += @intFromBool(l.high != 0),
                        else => {},
                    },
                    .err => {},
                }
            }
            logf("thermal: after setting: global {x:0>8}, control {x:0>8}, period {d}, duty {d}; the line read high {d} times of 16", .{ preg(pwm_global).*, preg(pwm_ctrl).*, preg(pwm_range).*, preg(pwm_duty).*, high });
        } else {
            logf("thermal: {d}.{d} C; no fan to drive (its PWM block, the bus driver, its pin or its clock was not given), so the temperature is only reported", .{ @divTrunc(milli_c, 1000), @divTrunc(@mod(milli_c, 1000), 100) });
        }
        const n = usys.notifyCreate();
        if (n.err != .ok) usys.exit(162);
        ticker = n.data[0];
        if (usys.timerArm(ticker, usys.msToTicks(1000), bit_tick) != .ok) usys.exit(163);
        if (usys.notifyBind(ticker) != .ok) usys.exit(164);
    }

    var seconds: u64 = 0;
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(ticker);
            seconds += 1;
            tick(seconds);
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) continue;
        if (r.err != .ok) usys.exit(165);
        _ = shared.decodeMsg(shared.ThermReq, r.data) orelse {
            _ = usys.replyTyped(shared.ThermResp, chan_h, .none, 0);
            continue;
        };
        const resp: shared.ThermResp = if (sensor == 0) .none else .{ .status = .{
            .milli_c = @intCast(@max(milli_c, 0)),
            .fan = if (pwm == 0) shared.ThermResp.no_fan else step | (@as(u64, duties[step] * 100 / 255) << 8),
            .rpm = rpm(),
        } };
        _ = usys.replyTyped(shared.ThermResp, chan_h, resp, 0);
    }
}
