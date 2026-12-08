//! The few commands every mshl host has that belong to no service:
//! `sleep MS` (the kernel's ticks, rounded up to a tenth of a second), `now`
//! (milliseconds since boot, from the cycle counter — a clock for
//! measuring) and `date` (the wall clock the kernel keeps, as a record:
//! Unix seconds, ISO text, the calendar fields; an err until the system
//! knows the time), and `temp` (the temperature and the fan, asked of the
//! machine's sensors when the host was given any).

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
    if (std.mem.eql(u8, name, "sensors")) return try sensorRows(it, if (args.len > 0) args[0].str else "all");
    if (std.mem.eql(u8, name, "usb")) return try usbRows(it);
    if (std.mem.eql(u8, name, "usb-ports")) return try usbPortRows(it);
    if (std.mem.eql(u8, name, "usb-tally")) return try usbTallyRows(it);
    if (std.mem.eql(u8, name, "screen")) {
        if (firmware == 0) return try it.mkResult(false, .{ .str = "no_firmware" });
        const s = switch (usys.callTyped(shared.FwReq, shared.FwResp, firmware, .screen, 0)) {
            .ok => |rep| switch (rep) {
                .screen => |x| x,
                else => return try it.mkResult(false, .{ .str = "no_firmware" }),
            },
            .err => return try it.mkResult(false, .{ .str = "no_firmware" }),
        };
        if (s.where >> 32 == 0) return try it.mkResult(false, .{ .str = "no_screen" });
        const w: i64 = @intCast(s.size & 0xffff_ffff);
        const row: i64 = @intCast(s.format & 0xffff_ffff);
        return try it.mkResult(true, try mshl.toValue(it.arena, Screen{
            .width = w,
            .height = @intCast(s.size >> 32),
            .row_bytes = row,
            .pixel_bits = if (w != 0) @divTrunc(row * 8, w) else 0,
            .said_bits = @intCast(s.format >> 32),
            .address = try std.fmt.allocPrint(it.arena, "{x:0>8}", .{s.where & 0xffff_ffff}),
            .bytes = @intCast(s.where >> 32),
        }));
    }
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

pub const command_names = [_][]const u8{ "sleep", "now", "date", "log", "cpu", "sensors", "usb", "usb-ports", "usb-tally", "screen", "burn" };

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

/// The drivers that measure something, when this host was given any
/// (`sensors`); 0 where there is none.
pub var sensor_caps: [4]u64 = @splat(0);

/// One row of `sensors`: what is measured, how, the amount in `unit`,
/// and which driver said so.
pub const Sensor = struct { name: []const u8, kind: []const u8, value: f64, unit: []const u8, from: []const u8 };
const sensors_result = mshl.resultShape(mshl.shapeOf([]const Sensor), .{ .word = "no_sensors" });

const SensorWord = struct { kind: shared.SensorKind, word: []const u8, unit: []const u8 };
const sensor_words = [_]SensorWord{
    .{ .kind = .celsius, .word = "temp", .unit = "C" },
    .{ .kind = .rpm, .word = "fan", .unit = "rpm" },
    .{ .kind = .percent, .word = "duty", .unit = "%" },
    .{ .kind = .volts, .word = "voltage", .unit = "V" },
    .{ .kind = .amps, .word = "current", .unit = "A" },
    .{ .kind = .watts, .word = "power", .unit = "W" },
};

fn sensorAsk(cap: u64, req: shared.SensorReq) ?shared.SensorResp {
    return switch (usys.callTyped(shared.SensorReq, shared.SensorResp, cap, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

/// The USB host controllers' drivers this host was given (`usb`); 0
/// where there is none.
pub var usb_caps: [2]u64 = @splat(0);

/// One row of `usb`: a device plugged into the machine. `controller`
/// and `port` say where; `id` is its maker's and product's numbers;
/// `interface` is its first interface's class, subclass and protocol;
/// `driven` is how many of its interfaces a class's driver has started.
const UsbDevice = struct { controller: i64, port: i64, product: []const u8, maker: []const u8, id: []const u8, kind: []const u8, interface: []const u8, driven: i64, speed: []const u8 };
const usb_result = mshl.resultShape(mshl.shapeOf([]const UsbDevice), .{ .word = "no_usb" });

fn usbAsk(cap: u64, req: shared.UsbReq) ?shared.UsbResp {
    return switch (usys.callTyped(shared.UsbReq, shared.UsbResp, cap, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

/// `usb`: what is plugged into the machine's USB sockets, a row a
/// device. `no_usb` where no controller came up (none on this machine,
/// or the log says what failed).
fn usbRows(it: *mshl.Interp) mshl.Error!Value {
    const usb = @import("mosslib").usb;
    var rows: std.ArrayList(UsbDevice) = .empty;
    var up: usize = 0;
    for (usb_caps, 0..) |cap, controller| {
        if (cap == 0) continue;
        const n = switch (usbAsk(cap, .count) orelse continue) {
            .count => |c| if (c.up != 0) c.n else continue,
            else => continue,
        };
        up += 1;
        for (0..n) |i| {
            const d = switch (usbAsk(cap, .{ .device = .{ .index = i } }) orelse continue) {
                .device => |x| x,
                else => continue,
            };
            var names: [2][]const u8 = .{ "", "" };
            for (&names, 0..) |*name, which| {
                var buf: [24]u8 = undefined;
                name.* = switch (usbAsk(cap, .{ .name = .{ .index = i, .which = which } }) orelse continue) {
                    .name => |w| try it.arena.dupe(u8, shared.wordsToStr(&buf, .{ w.a, w.b, w.c })),
                    else => "",
                };
            }
            const speed: usb.Speed = std.enums.fromInt(usb.Speed, d.where >> 8 & 0xff) orelse .unknown;
            try rows.append(it.arena, .{
                .controller = @intCast(controller),
                .port = @intCast(d.where & 0xff),
                .product = names[0],
                .maker = names[1],
                .id = try std.fmt.allocPrint(it.arena, "{x:0>4}:{x:0>4}", .{ d.ids >> 16 & 0xffff, d.ids & 0xffff }),
                .kind = usb.className(@truncate(d.class >> 16)),
                .interface = try std.fmt.allocPrint(it.arena, "{x:0>2}/{x:0>2}/{x:0>2}", .{ d.class >> 16 & 0xff, d.class >> 8 & 0xff, d.class & 0xff }),
                .driven = @intCast(d.class >> 32 & 0xff),
                .speed = speed.text(),
            });
        }
    }
    if (up == 0) return try it.mkResult(false, .{ .str = "no_usb" });
    if (rows.items.len == 0) return try it.mkResult(true, .{ .table = .{ .cols = &.{ "controller", "port", "product", "maker", "id", "kind", "interface", "driven", "speed" }, .rows = &.{} } });
    return try it.mkResult(true, try mshl.toValue(it.arena, @as([]const UsbDevice, rows.items)));
}

/// One row of `usb-ports`: a port of a controller as its register
/// reads. `status` is the register itself; `link` is the state of the
/// wire (xHCI's: 0 working, 4 off, 5 nothing there, 7 training);
/// `speed` is the controller's number for it (0: nothing).
const UsbPort = struct { controller: i64, port: i64, status: []const u8, power: bool, connected: bool, enabled: bool, over_current: bool, link: i64, speed: i64, slot: i64 };
const usb_ports_result = mshl.resultShape(mshl.shapeOf([]const UsbPort), .{ .word = "no_usb" });

/// `usb-ports`: every port of every controller that came up, whether
/// or not anything is in it: what to read when `usb` shows less than
/// is plugged in.
fn usbPortRows(it: *mshl.Interp) mshl.Error!Value {
    var rows: std.ArrayList(UsbPort) = .empty;
    for (usb_caps, 0..) |cap, controller| {
        if (cap == 0) continue;
        const ports = switch (usbAsk(cap, .count) orelse continue) {
            .count => |c| if (c.up != 0) c.ports else continue,
            else => continue,
        };
        for (1..ports + 1) |port| {
            const p = switch (usbAsk(cap, .{ .port = .{ .port = port } }) orelse continue) {
                .port => |x| x,
                else => continue,
            };
            try rows.append(it.arena, .{
                .controller = @intCast(controller),
                .port = @intCast(port),
                .status = try std.fmt.allocPrint(it.arena, "{x:0>8}", .{p.status & 0xffff_ffff}),
                .power = p.status & (1 << 9) != 0,
                .connected = p.status & 1 != 0,
                .enabled = p.status & 2 != 0,
                .over_current = p.status & (1 << 3) != 0,
                .link = @intCast(p.status >> 5 & 0xf),
                .speed = @intCast(p.status >> 10 & 0xf),
                .slot = @intCast(p.slot),
            });
        }
    }
    if (rows.items.len == 0) return try it.mkResult(false, .{ .str = "no_usb" });
    return try it.mkResult(true, try mshl.toValue(it.arena, @as([]const UsbPort, rows.items)));
}

/// One row of `usb-tally`: how a controller's driver has been woken.
/// `finds` counts the times a question found a port changed that no
/// interrupt had told of: more than a few says the interrupt is not
/// arriving. `reports` counts what started keyboards and mice have
/// sent (a key down, a key up, a movement: one each), and `holders`
/// how many class drivers hold a channel to the controller. `status` and `command` are the controller's registers;
/// `wrapper` is what the registers around it say they are, where
/// there are any, and `control`, `usb2`, `usb3` and `user` are four
/// of them (Synopsys's control, its two PHY registers, its user
/// control 1).
const UsbTally = struct { controller: i64, interrupt: bool, interrupts: i64, port_events: i64, finds: i64, reports: i64, holders: i64, status: []const u8, command: []const u8, wrapper: []const u8, control: []const u8, usb2: []const u8, usb3: []const u8, user: []const u8 };
const usb_tally_result = mshl.resultShape(mshl.shapeOf([]const UsbTally), .{ .word = "no_usb" });

fn usbTallyRows(it: *mshl.Interp) mshl.Error!Value {
    var rows: std.ArrayList(UsbTally) = .empty;
    for (usb_caps, 0..) |cap, controller| {
        if (cap == 0) continue;
        const t = switch (usbAsk(cap, .tally) orelse continue) {
            .tally => |x| x,
            else => continue,
        };
        var w: [5][]const u8 = @splat("");
        switch (usbAsk(cap, .wrapper) orelse .none) {
            .wrapper => |x| for (&w, [_]u64{ x.id, x.a & 0xffff_ffff, x.a >> 32, x.b & 0xffff_ffff, x.b >> 32 }) |*text, word| {
                text.* = try std.fmt.allocPrint(it.arena, "{x:0>8}", .{word});
            },
            else => {},
        }
        try rows.append(it.arena, .{
            .controller = @intCast(controller),
            .interrupt = t.events >> 32 & 1 != 0,
            .reports = @intCast(t.events >> 33 & 0x7f_ffff),
            .holders = @intCast(t.events >> 56),
            .interrupts = @intCast(t.woken & 0xffff_ffff),
            .port_events = @intCast(t.events & 0xffff_ffff),
            .finds = @intCast(t.woken >> 32),
            .status = try std.fmt.allocPrint(it.arena, "{x:0>8}", .{t.state & 0xffff_ffff}),
            .command = try std.fmt.allocPrint(it.arena, "{x:0>8}", .{t.state >> 32}),
            .wrapper = w[0],
            .control = w[1],
            .usb2 = w[2],
            .usb3 = w[3],
            .user = w[4],
        });
    }
    if (rows.items.len == 0) return try it.mkResult(false, .{ .str = "no_usb" });
    return try it.mkResult(true, try mshl.toValue(it.arena, @as([]const UsbTally, rows.items)));
}

/// `sensors [KIND]`: every reading of every driver this host was given,
/// or those of one kind (`temp`, `fan`, `duty`, `voltage`, `current`,
/// `power`; `all` is the same as none).
fn sensorRows(it: *mshl.Interp, want: []const u8) mshl.Error!Value {
    const all = std.mem.eql(u8, want, "all");
    if (!all) {
        for (sensor_words) |w| {
            if (std.mem.eql(u8, w.word, want)) break;
        } else return it.fail("sensors: kind expected: all, temp, fan, duty, voltage, current or power", .{});
    }
    var rows: std.ArrayList(Sensor) = .empty;
    var asked: usize = 0;
    for (sensor_caps) |cap| {
        if (cap == 0) continue;
        asked += 1;
        const n = switch (sensorAsk(cap, .sample) orelse continue) {
            .sample => |x| x.n,
            else => continue,
        };
        var buf: [24]u8 = undefined;
        const from = switch (sensorAsk(cap, .source) orelse continue) {
            .name => |w| try it.arena.dupe(u8, shared.wordsToStr(&buf, .{ w.a, w.b, w.c })),
            else => "",
        };
        for (0..n) |i| {
            const w = switch (sensorAsk(cap, .{ .name = .{ .index = i } }) orelse continue) {
                .name => |x| x,
                else => continue,
            };
            const r = switch (sensorAsk(cap, .{ .read = .{ .index = i } }) orelse continue) {
                .reading => |x| x,
                else => continue,
            };
            const kind = std.enums.fromInt(shared.SensorKind, r.kind) orelse continue;
            const word = for (sensor_words) |sw| {
                if (sw.kind == kind) break sw;
            } else continue;
            if (!all and !std.mem.eql(u8, word.word, want)) continue;
            const micro: i64 = @bitCast(r.micro);
            try rows.append(it.arena, .{
                .name = try it.arena.dupe(u8, shared.wordsToStr(&buf, .{ w.a, w.b, w.c })),
                .kind = word.word,
                // To the thousandth: what the hardware is good for.
                .value = @as(f64, @floatFromInt(@divTrunc(micro + (if (micro < 0) @as(i64, -500) else 500), 1000))) / 1000.0,
                .unit = word.unit,
                .from = from,
            });
        }
    }
    if (asked == 0) return try it.mkResult(false, .{ .str = "no_sensors" });
    // A table keeps its columns when it has no rows.
    if (rows.items.len == 0) return try it.mkResult(true, .{ .table = .{ .cols = &.{ "name", "kind", "value", "unit", "from" }, .rows = &.{} } });
    return try it.mkResult(true, try mshl.toValue(it.arena, @as([]const Sensor, rows.items)));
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

/// What `screen` says: the firmware's frame buffer. `pixel_bits` is
/// worked out from the bytes in a row, which is what the firmware
/// really gives; `said_bits` is what it says, and on the Pi 5 the two
/// can differ.
pub const Screen = struct { width: i64, height: i64, row_bytes: i64, pixel_bits: i64, said_bits: i64, address: []const u8, bytes: i64 };
const screen_result = mshl.resultShape(mshl.shapeOf(Screen), .{ .one_of = &.{ .{ .word = "no_firmware" }, .{ .word = "no_screen" } } });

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
    if (std.mem.eql(u8, name, "cpu")) return .{ .ret = cpu_result };
    if (std.mem.eql(u8, name, "screen")) return .{ .ret = screen_result };
    if (std.mem.eql(u8, name, "usb")) return .{ .ret = usb_result };
    if (std.mem.eql(u8, name, "usb-ports")) return .{ .ret = usb_ports_result };
    if (std.mem.eql(u8, name, "usb-tally")) return .{ .ret = usb_tally_result };
    if (std.mem.eql(u8, name, "sensors")) return .{ .params = &.{.{ .name = "kind", .shape = .string, .optional = true }}, .ret = sensors_result };
    return null;
}
