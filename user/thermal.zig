//! The thermal service: the one program that reads the SoC's
//! temperature and sets the cooling fan (the Raspberry Pi 5's sensor in
//! the SoC's AVS monitor block, and the fan on the fourth channel of
//! RP1's second PWM block).
//!
//! It owns both devices, and one pin (the fan's PWM line, handed to it
//! by the pin driver). Once a second it reads the temperature and steps
//! the fan as the board's devicetree prescribes; anyone given this
//! service may ask what the temperature and the fan are (`SensorReq`),
//! and nobody may tell it what to do.
//!
//! It also sets the processor's clock, because the temperature is one
//! of the two things that decide it: twenty times a second it reads the
//! kernel's per-core load (the introspect grant) and asks the firmware
//! driver's control endpoint for the least or the most clock. The
//! kernel gives figures and the firmware driver takes a number; the
//! policy is here and nowhere else.
//!
//! The policy is for interactive work, which is one thread busy in
//! bursts (a page's layout, a paint, a script): the most clock as soon
//! as any one core is busy a quarter of a twentieth of a second, held
//! until every core has been nearly idle for three seconds. Until
//! 2026-12-18 it read the load four times a second, wanted a core busy
//! half of that to raise the clock and dropped it after two quiet
//! seconds, and said only its first six changes: a page load's bursts
//! could each start at 1500 MHz, and nothing on the board said whether
//! they did. Every change is said now, with the clock the firmware
//! measures and its throttle record.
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
const mosslib = @import("mosslib");
const hubclient = @import("hubclient.zig");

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
/// The tick: the processor's load is read every one, the temperature
/// once a second.
const tick_ms = 50;
const ticks_per_s = 1000 / tick_ms;

// The processor's clock. Two speeds, the firmware's least and most:
// the most as soon as any core is busy a quarter of a tick, the least
// after three seconds with every core under a tenth, and the least
// whatever the load while the SoC is at or above `hot` (until
// `hot_clear`).
const busy_up_pm = 250;
const busy_down_pm = 100;
const quiet_ticks = 3 * ticks_per_s;
const hot: i64 = 85_000;
const hot_clear: i64 = 80_000;
const max_cores = 16;
/// The introspect grant, where a unit's `grant: [log, introspect]`
/// puts it.
const introspect_h: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });

var firmware: u64 = 0;
var cpu_min: u64 = 0;
var cpu_max: u64 = 0;
var cpu_fast = true;
var cpu_hot = false;
var quiet: u32 = 0;
var changes: u32 = 0;
var prev_now: u64 = 0;
var prev_busy: [max_cores]u64 = @splat(0);

/// The busiest core's load since the last call, in thousandths; null
/// on the first call or when the kernel does not say.
fn busiest() ?u64 {
    const S = shared.SysStats;
    var words: [S.head_words + max_cores]u64 = undefined;
    const r = usys.sysStats(introspect_h, &words);
    if (r.err != .ok or r.data[0] < S.head_words) return null;
    const cores: usize = @intCast(@min(words[S.cores], @min(max_cores, r.data[0] - S.head_words)));
    const now = words[S.now_cycles];
    var most: ?u64 = null;
    for (0..cores) |i| {
        const busy = words[S.head_words + i];
        if (prev_now != 0 and now > prev_now and busy >= prev_busy[i]) {
            most = @max(most orelse 0, @min((busy - prev_busy[i]) * 1000 / (now - prev_now), 1000));
        }
        prev_busy[i] = busy;
    }
    prev_now = now;
    return most;
}

/// The busiest core's load at the last reading, for a change's line.
var last_load: u64 = 0;

fn setCpu(fast: bool, why: []const u8) void {
    const want = if (fast) cpu_max else cpu_min;
    switch (usys.callTyped(shared.FwReq, shared.FwResp, firmware, .{ .set_cpu = .{ .hz = want } }, 0)) {
        .ok => |r| switch (r) {
            .cpu => |c| {
                cpu_fast = fast;
                changes += 1;
                // What the firmware measures the clock at, and its
                // throttle record (under-voltage, a capped clock):
                // what was asked for is not always what runs.
                var measured: u64 = 0;
                var throttle: u64 = 0;
                switch (usys.callTyped(shared.FwReq, shared.FwResp, firmware, .power, 0)) {
                    .ok => |p| switch (p) {
                        .power => |pw| {
                            measured = pw.measured_hz;
                            throttle = pw.throttled;
                        },
                        else => {},
                    },
                    .err => {},
                }
                // Every change for the first two hundred, then one in
                // fifty: at most one every three seconds either way.
                if (changes <= 200 or changes % 50 == 0) logf("thermal: processor clock to {d} MHz ({s}, busiest core {d}%), change {d}; firmware says {d} MHz, measures {d}, throttle {x}", .{ want / 1_000_000, why, last_load / 10, changes, c.hz / 1_000_000, measured / 1_000_000, throttle });
            },
            else => if (changes == 0) {
                changes = 1;
                warnf("thermal: the firmware refused to set the processor clock; it stays as found", .{});
            },
        },
        .err => {},
    }
}

/// Take the processor's clock: the firmware driver's control endpoint
/// and the kernel's load figures. False when either is missing.
fn takeCpu(setup: *const boot.Setup) bool {
    firmware = setup.cap(.firmware);
    if (firmware == 0) return false;
    switch (usys.callTyped(shared.FwReq, shared.FwResp, firmware, .cpu, 0)) {
        .ok => |r| switch (r) {
            .cpu => |c| {
                cpu_min = c.min_hz;
                cpu_max = c.max_hz;
            },
            else => return false,
        },
        .err => return false,
    }
    if (cpu_min == 0 or cpu_max <= cpu_min) return false;
    _ = busiest();
    if (prev_now == 0) return false;
    // Start from the most, asked for and not assumed: the firmware
    // hands over at its most with its own record saying the least
    // (read on the board, 2026-12-02), and asking it for the least
    // then changed nothing.
    setCpu(true, "start");
    return true;
}

fn govern() void {
    const load = busiest() orelse return;
    last_load = load;
    if (milli_c >= hot) cpu_hot = true else if (milli_c < hot_clear) cpu_hot = false;
    if (cpu_hot) {
        if (cpu_fast) setCpu(false, "the SoC is hot");
        return;
    }
    if (load >= busy_up_pm) {
        quiet = 0;
        if (!cpu_fast) setCpu(true, "a core is busy");
    } else if (load < busy_down_pm) {
        quiet += 1;
        if (cpu_fast and quiet >= quiet_ticks) setCpu(false, "idle");
    } else quiet = 0;
}

var glog: u64 = 0;
var sensor: u64 = 0;
var pwm: u64 = 0;
var range: u32 = 0;
var step: usize = 0;
var milli_c: i64 = 0;
var warned_critical_s: u64 = 0;
var ticker: u64 = 0;
var governing = false;

fn logf(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var line: [160]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, fmt, args) catch "thermal: (a line too long to log)");
}

/// The same line, said whatever the level: something failed or was refused.
fn warnf(comptime fmt: []const u8, args: anytype) void {
    var line: [160]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&line, fmt, args) catch "thermal: (a line too long to log)");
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

// The heat is this service's to know, so it says so on the machine's
// notice hub (the `hubpost` end its unit file gives it, optional):
// "warm" at the fan's last step, and critical where it holds the
// processor at its least clock, re-armed with the same hysteresis as the
// clock; withdrawn when the SoC has cooled (lib/hub.zig `heatGauge`).
var hub_end: hubclient.End = .{ .pages = 1 };
var heat = mosslib.hub.heatGauge();

fn tellHeat(t: i64) void {
    if (hub_end.chan == 0) return;
    const level = heat.update(t) orelse return;
    var body_b: [160]u8 = undefined;
    const c = @divTrunc(t, 1000);
    const outcome: hubclient.Posted = switch (level) {
        .none => {
            _ = hubclient.withdraw(&hub_end, "heat");
            logf("thermal: told the notice hub the SoC has cooled ({d} C)", .{c});
            return;
        },
        .warn => hubclient.post(&hub_end, .{ .title = "The processor is warm", .body = std.fmt.bufPrint(&body_b, "{d} C. The fan is at its highest step.", .{c}) catch "", .icon = "activity", .key = "heat" }, .everyone),
        .crit => hubclient.post(&hub_end, .{
            .title = "The processor is hot",
            .body = if (t >= critical)
                std.fmt.bufPrint(&body_b, "{d} C, at or above the board's limit of {d} C. It is held at its least clock; let it cool.", .{ c, @divTrunc(critical, 1000) }) catch ""
            else
                std.fmt.bufPrint(&body_b, "{d} C. It is held at its least clock until it cools below {d} C.", .{ c, @divTrunc(hot_clear, 1000) }) catch "",
            .icon = "activity",
            .key = "heat",
            .urgency = .critical,
        }, .everyone),
    };
    switch (outcome) {
        .seq => logf("thermal: told the notice hub the SoC is {s} ({d} C)", .{ @tagName(level), c }),
        .refused => |why| warnf("thermal: the notice hub refused the heat's notice: {s}", .{why.text()}),
        .gone => {
            warnf("thermal: the notice hub has gone; the heat is not posted until this service is started again", .{});
            hub_end.reset();
        },
    }
}

fn tick(uptime_s: u64) void {
    const t = readTemp() orelse return;
    milli_c = t;
    tellHeat(t);
    const want = if (t >= critical) duties.len - 1 else stepFor(t, step);
    if (want != step) {
        setFan(want);
        logf("thermal: {d}.{d} C, fan to step {d} of 4 ({d}%), {d} rpm before the change", .{ @divTrunc(t, 1000), @divTrunc(@mod(t, 1000), 100), want, duties[want] * 100 / 255, rpm() });
    }
    if (t >= critical and (warned_critical_s == 0 or uptime_s - warned_critical_s >= 60)) {
        warned_critical_s = @max(uptime_s, 1);
        warnf("thermal: CRITICAL: {d} C, at or above the board's limit of {d} C; the processor is held at its least clock where this service sets it; nothing here can power off", .{ @divTrunc(t, 1000), @divTrunc(critical, 1000) });
    }
}

// What this service measures, as any machine's sensors are read
// (`SensorReq`): the SoC's temperature, and the fan's speed and duty
// where it drives one. A sample is taken when asked for and stands
// until the next.
const Reading = struct { name: []const u8, kind: shared.SensorKind, micro: i64 };
var sample: [3]Reading = undefined;
var nsample: usize = 0;

fn answer(req: shared.SensorReq) shared.SensorResp {
    switch (req) {
        .sample => {
            nsample = 0;
            if (sensor != 0) {
                sample[0] = .{ .name = "soc", .kind = .celsius, .micro = milli_c * 1000 };
                nsample = 1;
                if (pwm != 0) {
                    sample[1] = .{ .name = "fan", .kind = .rpm, .micro = @intCast(rpm() * 1_000_000) };
                    sample[2] = .{ .name = "fan", .kind = .percent, .micro = @intCast(@as(u64, duties[step]) * 100_000_000 / 255) };
                    nsample = 3;
                }
            }
            return .{ .sample = .{ .n = nsample } };
        },
        .name => |q| {
            if (q.index >= nsample) return .none;
            const w = shared.strToWords(sample[q.index].name);
            return .{ .name = .{ .a = w[0], .b = w[1], .c = w[2] } };
        },
        .read => |q| {
            if (q.index >= nsample) return .none;
            return .{ .reading = .{ .kind = @intFromEnum(sample[q.index].kind), .micro = @bitCast(sample[q.index].micro) } };
        },
        .source => {
            const w = shared.strToWords("thermal");
            return .{ .name = .{ .a = w[0], .b = w[1], .c = w[2] } };
        },
    }
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    hub_end.chan = setup.cap(.hubpost);
    const dev = setup.device(.thermal);
    if (dev != 0) {
        const m = usys.mmioMap(dev);
        if (m.err != .ok) usys.exit(161);
        sensor = m.data[0];
    }
    if (sensor == 0) {
        logf("thermal: no temperature sensor on this machine; answering that it measures nothing", .{});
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
        governing = takeCpu(&setup);
        if (governing) {
            logf("thermal: setting the processor clock by load, {d} or {d} MHz", .{ cpu_min / 1_000_000, cpu_max / 1_000_000 });
        } else {
            logf("thermal: not setting the processor clock (the firmware driver's control endpoint or the load figures were not given)", .{});
        }
        if (usys.timerArm(ticker, usys.msToTicks(tick_ms), bit_tick) != .ok) usys.exit(163);
        if (usys.notifyBind(ticker) != .ok) usys.exit(164);
    }

    var ticks: u64 = 0;
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(ticker);
            ticks += 1;
            if (ticks % ticks_per_s == 0) tick(ticks / ticks_per_s);
            if (governing) govern();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) continue;
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.SensorReq, r.data) orelse {
            _ = usys.replyTyped(shared.SensorResp, chan_h, .none, 0);
            continue;
        };
        _ = usys.replyTyped(shared.SensorResp, chan_h, answer(req), 0);
    }
}
