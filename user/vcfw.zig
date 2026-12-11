//! The Raspberry Pi's firmware, as moss reaches it: the one holder of
//! the mailbox (`brcm,bcm2835-mbox`) to the VideoCore, which on this
//! board keeps the processor's clock and voltage for itself.
//!
//! The mailbox is a register that takes the address of a message in
//! memory; the firmware reads the request there and writes its answer
//! over it. The firmware is behind no IOMMU and reaches all of memory,
//! so whoever holds this register can have any address written to, and
//! the messages themselves reach every power domain, pin and voltage on
//! the board. That is the kernel's level of trust, and on this board
//! this program has it (ROADMAP, "DMA trust": the Pi 5's firmware
//! driver, by name). It is handed to this program and no other, and
//! what it offers everyone else is `FwReq`: questions with numbers for
//! answers. No message and no tag crosses that channel, and no address
//! is taken from a caller (one is given out, as a number: where the
//! firmware's frame buffer is).
//!
//! It is also one of this board's sensors: the power chip's readings
//! (its rails and its own temperature) come through the firmware as
//! text, and this program gives them out as `SensorReq` readings, the
//! protocol any machine's measuring driver answers.
//!
//! To read: the processor's clock (now, least, most, and as the
//! firmware measures it), the core voltage, and the firmware's record
//! of under-voltage and throttling. To set: the processor's clock, and
//! only on the control endpoint this program exports to init, which a
//! unit file must ask for (`control: true`); the firmware moves the
//! voltage with it.
//!
//! The registers are bcm2835-mailbox.c's, the messages the firmware's
//! property interface (raspberrypi-firmware.h), both the vendor
//! kernel's.

const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("vcfw"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// The mailbox within its page (the tree's `mailbox@7c013880`).
const in_page = 0x880;
// Mailbox 0 is the firmware's to us, mailbox 1 ours to it.
const mail0_read = 0x00;
const mail0_status = 0x18;
const mail1_write = 0x20;
const mail1_status = 0x38;
const status_full: u32 = 1 << 31;
const status_empty: u32 = 1 << 30;
/// The channel of the property interface, in an address's low bits.
const channel_property: u32 = 8;

const tag_firmware_revision = 0x0000_0001;
const tag_clock_state = 0x0003_0001;
const tag_set_clock_state = 0x0003_8001;
/// raspberrypi-firmware.h's RPI_FIRMWARE_NOTIFY_DISPLAY_DONE, sent by
/// vc4_drv.c with no data ("Couldn't stop firmware display driver" is
/// its warning when refused).
const tag_notify_display_done = 0x0003_0066;
const tag_clock_rate = 0x0003_0002;
const tag_voltage = 0x0003_0003;
const tag_max_clock_rate = 0x0003_0004;
const tag_min_clock_rate = 0x0003_0007;
const tag_throttled = 0x0003_0046;
const tag_clock_measured = 0x0003_0047;
const tag_set_clock_rate = 0x0003_8002;
/// The badge of the endpoint that may set what the others only read.
const control_badge: u64 = 1;
const clock_arm = 3;
const voltage_core = 1;
const code_request: u32 = 0;
const code_done: u32 = 0x8000_0000;

var glog: u64 = 0;
var base: u64 = 0;
/// The firmware's text commands ("gencmd") answer in up to this many
/// bytes, after a word of status.
const gencmd_text = 4096;
const tag_gencmd = 0x0003_0080;
/// The message's pages: the longest is a text command's, seven words
/// around its text.
const msg_bytes = 2 * 4096;

/// The message, and the address the firmware knows it by.
var msg: [*]volatile u32 = undefined;
var msg_addr: u32 = 0;

fn reg(off: u64) *volatile u32 {
    return @ptrFromInt(base + in_page + off);
}

fn logf(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var line: [200]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, fmt, args) catch "vcfw: (a line too long to log)");
}

/// The same line, said whatever the level: something failed or was refused.
fn warnf(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&line, fmt, args) catch "vcfw: (a line too long to log)");
}

/// Write the message out to memory and drop it from the cache: the
/// firmware reads and writes behind the CPU's caches.
fn flush() void {
    if (builtin.cpu.arch != .aarch64) return;
    var a = @intFromPtr(msg);
    const end = a + msg_bytes;
    while (a < end) : (a += 64) {
        asm volatile ("dc civac, %[a]"
            :
            : [a] "r" (a),
        );
    }
    asm volatile ("dsb ish");
}

/// Wait for `status` to lose `bit`; false after about a second.
fn waitClear(status: u64, bit: u32) bool {
    var spins: u32 = 0;
    while (reg(status).* & bit != 0) : (spins += 1) {
        if (spins < 1000) continue;
        if (spins > 1100) return false;
        usys.sleep(1);
    }
    return true;
}

/// Hand the message to the firmware and wait for it back.
fn exchange() bool {
    flush();
    if (!waitClear(mail1_status, status_full)) return false;
    reg(mail1_write).* = msg_addr | channel_property;
    while (true) {
        if (!waitClear(mail0_status, status_empty)) return false;
        const got = reg(mail0_read).*;
        if (got & 0xf == channel_property) break;
    }
    flush();
    return true;
}

/// One tag with `values` as its request; the answer's words are left
/// in `values`. False when the firmware does not answer or refuses.
fn ask(tag: u32, values: []u32) bool {
    const n = values.len;
    msg[0] = @intCast((6 + n) * 4);
    msg[1] = code_request;
    msg[2] = tag;
    msg[3] = @intCast(n * 4);
    msg[4] = 0;
    for (values, 0..) |v, i| msg[5 + i] = v;
    msg[5 + n] = 0;
    if (!exchange()) return false;
    if (msg[1] != code_done or msg[4] & code_done == 0) return false;
    for (values, 0..) |*v, i| v.* = msg[5 + i];
    return true;
}

/// A text command; its answer, which stands until the next message, or
/// null. The firmware's own tool sends exactly this (vcgencmd.c).
fn gencmd(command: []const u8) ?[]const u8 {
    msg[1] = code_request;
    msg[2] = tag_gencmd;
    msg[3] = gencmd_text + 4;
    msg[4] = 0;
    msg[5] = 0;
    const text: [*]volatile u8 = @ptrCast(msg + 6);
    for (command, 0..) |c, i| text[i] = c;
    text[command.len] = 0;
    const end = 6 + gencmd_text / 4;
    msg[end] = 0;
    msg[0] = (end + 1) * 4;
    if (!exchange()) return null;
    if (msg[1] != code_done or msg[5] != 0) return null;
    var n: usize = 0;
    while (n < gencmd_text and text[n] != 0) n += 1;
    return @as([*]const u8, @ptrCast(@volatileCast(text)))[0..n];
}

// The power chip's readings, as `SensorReq` gives them out. The firmware
// lists each rail's current and then each rail's voltage, a line each:
//    VDD_CORE_A current(7)=0.51794000A
//    VDD_CORE_V volt(15)=0.75186740V
// A rail with both gets its watts, and the watts are summed.
const Reading = struct { name: [24]u8 = @splat(0), len: u8 = 0, kind: shared.SensorKind = .volts, micro: u64 = 0 };
var readings: [96]Reading = undefined;
var nreadings: usize = 0;

fn addReading(name: []const u8, kind: shared.SensorKind, micro: u64) void {
    if (nreadings == readings.len) return;
    var r: Reading = .{ .kind = kind, .micro = micro, .len = @intCast(@min(name.len, 24)) };
    @memcpy(r.name[0..r.len], name[0..r.len]);
    readings[nreadings] = r;
    nreadings += 1;
}

/// "0.51794000" as millionths; null for anything else.
fn micros(s: []const u8) ?u64 {
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse s.len;
    if (dot == 0) return null;
    var v: u64 = 0;
    for (s[0..dot]) |c| {
        if (c < '0' or c > '9' or v > 1_000_000) return null;
        v = v * 10 + (c - '0');
    }
    var frac: u64 = 0;
    var digits: usize = 0;
    if (dot < s.len) for (s[dot + 1 ..]) |c| {
        if (c < '0' or c > '9') return null;
        if (digits < 6) {
            frac = frac * 10 + (c - '0');
            digits += 1;
        }
    };
    while (digits < 6) : (digits += 1) frac *= 10;
    return v * 1_000_000 + frac;
}

/// Measure: ask the firmware and fill `readings`. Nothing on a board
/// whose firmware has no such command.
fn sampleSensors() void {
    nreadings = 0;
    const text = gencmd("pmic_read_adc") orelse return;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const name = words.next() orelse continue;
        const rest = words.next() orelse continue;
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse continue;
        if (name.len < 3 or rest.len < eq + 3) continue;
        const kind: shared.SensorKind = if (std.mem.endsWith(u8, name, "_A")) .amps else if (std.mem.endsWith(u8, name, "_V")) .volts else continue;
        const v = micros(rest[eq + 1 .. rest.len - 1]) orelse continue;
        addReading(name[0 .. name.len - 2], kind, v);
    }
    // Watts for each rail read both ways, and their sum.
    const measured = nreadings;
    var total: u64 = 0;
    for (readings[0..measured]) |a| {
        if (a.kind != .amps) continue;
        for (readings[0..measured]) |v| {
            if (v.kind != .volts or !std.mem.eql(u8, v.name[0..v.len], a.name[0..a.len])) continue;
            const w = a.micro * v.micro / 1_000_000;
            total += w;
            addReading(a.name[0..a.len], .watts, w);
        }
    }
    if (total != 0) addReading("total", .watts, total);
    // The power chip's own temperature: "temp=44.0'C".
    if (gencmd("measure_temp pmic")) |t| {
        if (std.mem.indexOfScalar(u8, t, '=')) |eq| {
            const end = std.mem.indexOfScalarPos(u8, t, eq, '\'') orelse t.len;
            if (micros(t[eq + 1 .. end])) |v| addReading("pmic", .celsius, v);
        }
    }
}

fn answerSensors(req: shared.SensorReq) shared.SensorResp {
    switch (req) {
        .sample => {
            sampleSensors();
            return .{ .sample = .{ .n = nreadings } };
        },
        .name => |q| {
            if (q.index >= nreadings) return .none;
            const r = &readings[q.index];
            const w = shared.strToWords(r.name[0..r.len]);
            return .{ .name = .{ .a = w[0], .b = w[1], .c = w[2] } };
        },
        .read => |q| {
            if (q.index >= nreadings) return .none;
            return .{ .reading = .{ .kind = @intFromEnum(readings[q.index].kind), .micro = readings[q.index].micro } };
        },
        .source => {
            const w = shared.strToWords("firmware");
            return .{ .name = .{ .a = w[0], .b = w[1], .c = w[2] } };
        },
    }
}

/// A clock question: `tag` of the processor's clock, in Hz; 0 when the
/// firmware does not say.
fn clock(tag: u32) u64 {
    var v = [_]u32{ clock_arm, 0 };
    return if (ask(tag, &v)) v[1] else 0;
}

// The frame buffer's tags (the firmware's property interface; the
// order and the grouping are Circle's lib/bcmframebuffer.cpp, which
// runs on this board).
const tag_fb_allocate = 0x0004_0001;
const tag_fb_get_physical = 0x0004_0003;
const tag_fb_get_pitch = 0x0004_0008;
const tag_fb_set_physical = 0x0004_8003;
const tag_fb_set_virtual = 0x0004_8004;
const tag_fb_set_depth = 0x0004_8005;
const tag_fb_set_offset = 0x0004_8009;

const Screen = struct { w: u32 = 0, h: u32 = 0, pitch: u32 = 0, depth: u32 = 0, addr: u32 = 0, bytes: u32 = 0 };

/// Ask the firmware for its frame buffer at the size it shows now.
/// On this board the firmware's picture is a fixed one (its size and
/// its pixels are set before the kernel starts, by config.txt): the
/// "set" tags are sent because the firmware wants them before it will
/// allocate, and what it answers is what there is.
fn screen() ?Screen {
    var size = [_]u32{ 0, 0 };
    if (!ask(tag_fb_get_physical, &size) or size[0] == 0 or size[1] == 0) return null;
    // One message, six tags: each is tag, room, code, values.
    const Tag = struct { tag: u32, values: []const u32 };
    const tags = [_]Tag{
        .{ .tag = tag_fb_set_physical, .values = &.{ size[0], size[1] } },
        .{ .tag = tag_fb_set_virtual, .values = &.{ size[0], size[1] } },
        .{ .tag = tag_fb_set_depth, .values = &.{32} },
        .{ .tag = tag_fb_set_offset, .values = &.{ 0, 0 } },
        .{ .tag = tag_fb_allocate, .values = &.{ 4096, 0 } },
        .{ .tag = tag_fb_get_pitch, .values = &.{0} },
    };
    var at: usize = 2;
    var value_at: [tags.len]usize = undefined;
    for (tags, 0..) |t, i| {
        msg[at] = t.tag;
        msg[at + 1] = @intCast(t.values.len * 4);
        msg[at + 2] = 0;
        value_at[i] = at + 3;
        for (t.values, 0..) |v, j| msg[at + 3 + j] = v;
        at += 3 + t.values.len;
    }
    msg[at] = 0;
    msg[0] = @intCast((at + 1) * 4);
    msg[1] = code_request;
    if (!exchange() or msg[1] != code_done) return null;
    const s: Screen = .{
        .w = msg[value_at[0]],
        .h = msg[value_at[0] + 1],
        .depth = msg[value_at[2]],
        // The firmware's addresses carry its own view of memory in
        // their top two bits on the older boards; the rest is where
        // the processor finds it.
        .addr = msg[value_at[4]] & 0x3fff_ffff,
        .bytes = msg[value_at[4] + 1],
        .pitch = msg[value_at[5]],
    };
    if (s.addr == 0 or s.bytes == 0 or s.pitch == 0) return null;
    return s;
}

/// Any of the firmware's clocks, by its number: asked by the display
/// probe (the compositor's, the pixel valves', the encoders'), which
/// holds no mailbox. Questions only; nothing here sets a display clock.
fn anyClock(id: u64) shared.FwResp {
    if (id == 0 or id > 64) return .failed;
    const i: u32 = @intCast(id);
    var st = [_]u32{ i, 0 };
    var hz = [_]u32{ i, 0 };
    var max = [_]u32{ i, 0 };
    const a = ask(tag_clock_state, &st);
    const b = ask(tag_clock_rate, &hz);
    const c = ask(tag_max_clock_rate, &max);
    if (!a and !b and !c) return .failed;
    return .{ .clock = .{ .hz = if (b) hz[1] else 0, .max_hz = if (c) max[1] else 0, .state = if (a) st[1] else 0 } };
}

// The monitor's EDID as the firmware read it at boot (raspberrypi-
// firmware.h's GET_EDID_BLOCK): block number in; block number, status
// (0 = read) and the block's 128 bytes out. Whether the Pi 5's firmware
// answers it is what the display probe finds out.
const tag_edid_block = 0x0003_0020;
var edid_buf: [128]u8 = @splat(0);
var edid_block: u64 = ~@as(u64, 0);
var edid_ok = false;

fn edidBytes(block: u64, at: u64) shared.FwResp {
    if (block > 255 or at >= 128) return .failed;
    if (at == 0 or block != edid_block) {
        edid_ok = false;
        edid_block = block;
        var v: [2 + 32]u32 = @splat(0);
        v[0] = @intCast(block);
        if (!ask(tag_edid_block, &v) or v[1] != 0) return .failed;
        for (0..32) |w| std.mem.writeInt(u32, edid_buf[w * 4 ..][0..4], v[2 + w], .little);
        edid_ok = true;
    }
    if (!edid_ok) return .failed;
    var out: [24]u8 = @splat(0);
    const n = @min(24, 128 - at);
    @memcpy(out[0..n], edid_buf[at..][0..n]);
    return .{ .bytes = .{
        .a = std.mem.readInt(u64, out[0..8], .little),
        .b = std.mem.readInt(u64, out[8..16], .little),
        .c = std.mem.readInt(u64, out[16..24], .little),
    } };
}

/// The clocks the display pipeline runs on, by the firmware's numbers:
/// core (the HVS's "core" in the tree), pixel, m2mc (the HDMI
/// encoders' "hdmi"), pixel-bvb (their "bvb"), disp (the HVS's "disp").
fn displayClock(id: u64) bool {
    return id == 4 or id == 9 or id == 13 or id == 14 or id == 16;
}

/// SET_CLOCK_STATE on for a display clock, its state read before and
/// after. Linux's raspberrypi_fw_prepare sends exactly this (state =
/// RPI_FIRMWARE_STATE_ENABLE_BIT); its unprepare notes that the
/// firmware does not actually stop a clock set off, so this is the
/// firmware's record of who holds the clock more than a switch.
fn displayClockOn(id: u64) shared.FwResp {
    const i: u32 = @intCast(id);
    var before = [_]u32{ i, 0 };
    const b = ask(tag_clock_state, &before);
    warnf("vcfw: the display hand-over: clock {d} on (SET_CLOCK_STATE), for the display driver; its state before: {s}{x}", .{ id, if (b) "" else "not answered ", before[1] });
    // Clock, state, and the third word Linux's raspberrypi_firmware_prop
    // carries for every clock tag (disable_turbo, 0).
    var set = [_]u32{ i, 1, 0 };
    const s = ask(tag_set_clock_state, &set);
    var after = [_]u32{ i, 0 };
    const a = ask(tag_clock_state, &after);
    if (!s) return .failed;
    return .{ .switched = .{ .before = if (b) before[1] else 0xff, .after = if (a) after[1] else 0xff, .answer = set[1] } };
}

/// NOTIFY_DISPLAY_DONE: a tag with no data. The answer is taken from
/// the message's status word; the tag's own response word is passed
/// back as written (vc4 looks only at the call's result).
fn displayDone() shared.FwResp {
    warnf("vcfw: the display hand-over: NOTIFY_DISPLAY_DONE (the firmware's display driver is to stop), for the display driver", .{});
    msg[0] = 6 * 4;
    msg[1] = code_request;
    msg[2] = tag_notify_display_done;
    msg[3] = 0;
    msg[4] = 0;
    msg[5] = 0;
    if (!exchange()) return .failed;
    const status = msg[1];
    const tag = msg[4];
    warnf("vcfw: NOTIFY_DISPLAY_DONE answered: status {x:0>8}, tag {x:0>8}", .{ status, tag });
    if (status != code_done) return .failed;
    return .{ .done = .{ .status = status, .tag = tag } };
}

fn coreMicrovolts() u64 {
    var v = [_]u32{ voltage_core, 0 };
    return if (ask(tag_voltage, &v)) v[1] else 0;
}

/// The firmware's record: bit 0 under-voltage now, 1 frequency capped,
/// 2 throttled, 3 soft temperature limit; 16..19 the same, since boot.
fn throttled() u64 {
    var v = [_]u32{0};
    return if (ask(tag_throttled, &v)) v[0] else 0;
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const control = usys.chanMint(chan_h, control_badge);
    if (control.err != .ok) usys.exit(160);
    const setup = boot.takeExport(chan_h, control.data[1]);
    _ = usys.capDrop(control.data[1]);
    const dev_h = setup.device(.vc_mailbox);
    if (dev_h == 0) usys.exit(169);
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    const d = usys.dmaAlloc(msg_bytes / 4096);
    if (d.err != .ok) usys.exit(162);
    // The register holds 28 bits of address above the channel's four:
    // the message must sit below 4 GB, sixteen-byte aligned.
    if (d.data[1] >= (1 << 32) or d.data[1] & 0xf != 0) {
        warnf("vcfw: the message page is at {x}, out of the mailbox's reach; not serving", .{d.data[1]});
        usys.exit(163);
    }
    msg = @ptrFromInt(d.data[0]);
    msg_addr = @intCast(d.data[1]);

    var rev = [_]u32{0};
    const answers = ask(tag_firmware_revision, &rev);
    if (!answers) {
        warnf("vcfw: the firmware does not answer its mailbox; every question will fail", .{});
    } else {
        sampleSensors();
        logf("vcfw: the power chip gives {d} readings", .{nreadings});
        logf("vcfw: firmware {x}; processor clock {d} Hz now ({d} measured), {d} to {d}; core {d} uV; throttle record {x}", .{ rev[0], clock(tag_clock_rate), clock(tag_clock_measured), clock(tag_min_clock_rate), clock(tag_max_clock_rate), coreMicrovolts(), throttled() });
    }

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) continue;
        if (r.err != .ok) usys.exit(165);
        // The power readings, for whoever was given this driver as the
        // machine's meter.
        if (shared.decodeMsg(shared.SensorReq, r.data)) |preq| {
            _ = usys.replyTyped(shared.SensorResp, chan_h, answerSensors(preq), 0);
            continue;
        }
        const req = shared.decodeMsg(shared.FwReq, r.data) orelse {
            _ = usys.replyTyped(shared.FwResp, chan_h, .failed, 0);
            continue;
        };
        const resp: shared.FwResp = switch (req) {
            .cpu => blk: {
                const hz = clock(tag_clock_rate);
                if (hz == 0) break :blk .failed;
                break :blk .{ .cpu = .{ .hz = hz, .min_hz = clock(tag_min_clock_rate), .max_hz = clock(tag_max_clock_rate) } };
            },
            .power => blk: {
                const uv = coreMicrovolts();
                if (uv == 0) break :blk .failed;
                break :blk .{ .power = .{ .core_uv = uv, .measured_hz = clock(tag_clock_measured), .throttled = throttled() } };
            },
            .screen => blk: {
                const s = screen() orelse break :blk .{ .screen = .{ .size = 0, .format = 0, .where = 0 } };
                break :blk .{ .screen = .{ .size = s.w | @as(u64, s.h) << 32, .format = s.pitch | @as(u64, s.depth) << 32, .where = s.addr | @as(u64, s.bytes) << 32 } };
            },
            .clock => |q| anyClock(q.id),
            // The display hand-over: the control endpoint's, as setting
            // the processor's clock is (a unit file's `control: true`:
            // the `hvsown` trial and the thermal service hold it).
            .display_clock_on => |q| if (r.badge != control_badge or !displayClock(q.id)) .failed else displayClockOn(q.id),
            .display_done => if (r.badge != control_badge) .failed else displayDone(),
            .edid => |q| edidBytes(q.block, q.at),
            .set_cpu => |q| blk: {
                if (r.badge != control_badge) break :blk .failed;
                const lo = clock(tag_min_clock_rate);
                const hi = clock(tag_max_clock_rate);
                if (lo == 0 or hi < lo) break :blk .failed;
                // Clock, rate, and "leave turbo as it is" = 0.
                var v = [_]u32{ clock_arm, @intCast(std.math.clamp(q.hz, lo, hi)), 0 };
                if (!ask(tag_set_clock_rate, &v)) break :blk .failed;
                break :blk .{ .cpu = .{ .hz = v[1], .min_hz = lo, .max_hz = hi } };
            },
        };
        _ = usys.replyTyped(shared.FwResp, chan_h, resp, 0);
    }
}
