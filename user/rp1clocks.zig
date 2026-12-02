//! RP1's clocks (`raspberrypi,rp1-clocks`) on the Raspberry Pi 5: the
//! one owner of the clock block, handing out single clocks.
//!
//! Each of RP1's peripherals counts on a clock this block gates and
//! divides. The bootloader leaves running the ones it used (the
//! Ethernet controller's) and the rest stopped: the PWM block the
//! cooling fan is on took every register write and drove nothing until
//! its clock ran (read on the board, 2026-12-01). A driver that needs a
//! clock is not given the block: it is given a channel to this program
//! that names its one clock, and can run that clock at a rate or stop
//! it, and nothing else.
//!
//!   - The supervisor (the unbadged channel) asks `derive { clock }`
//!     and gets a channel badged for that clock, which it gives to the
//!     unit whose file asked (`{ tag: devclock, unit: rp1-clocks,
//!     clock: 18 }`). The number is the devicetree binding's.
//!   - A clock has one holder at a time, and only the clocks in the
//!     table below are handed out.
//!   - When the holder's last cap dies the clock is stopped, as the
//!     bootloader left it.
//!
//! Every clock here is taken from the 50 MHz crystal, whole: the tree
//! assigns no rate that needs one of RP1's PLLs yet, and this program
//! does not touch them. Register layout from the vendor kernel's
//! drivers/clk/clk-rp1.c.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("rp1clocks"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// The crystal's rate (the tree's `clk_xosc`).
const xosc_hz: u64 = 50_000_000;

// A clock's four registers, from its control register: control, the
// divider's whole part, its fraction (sixteen bits, in the word's top
// half), and which source is selected.
const reg_ctrl = 0x0;
const reg_div_int = 0x4;
const reg_div_frac = 0x8;
const ctrl_enable: u32 = 1 << 11;
const ctrl_source: u32 = 0x3e0; // the auxiliary source, bits 9:5
const ctrl_source_shift = 5;
const div_max: u64 = 0xffff << 16;

const Clock = struct {
    /// The devicetree binding's number.
    id: u64,
    name: []const u8,
    /// Its control register.
    at: u64,
    /// The crystal's place among its sources.
    xosc: u32,
    /// The fastest it may run.
    max_hz: u64,
    held: bool = false,
};

var clocks = [_]Clock{
    .{ .id = 18, .name = "pwm1", .at = 0x84, .xosc = 2, .max_hz = 76_800_000 },
};

/// Every clock the block has, by its control register: for the note
/// of what the bootloader left running, and nothing else.
const all_clocks = [_]struct { name: []const u8, at: u64 }{
    .{ .name = "sys", .at = 0x14 },           .{ .name = "slow_sys", .at = 0x24 },
    .{ .name = "dma", .at = 0x44 },           .{ .name = "uart", .at = 0x54 },
    .{ .name = "eth", .at = 0x64 },           .{ .name = "pwm0", .at = 0x74 },
    .{ .name = "pwm1", .at = 0x84 },          .{ .name = "audio_in", .at = 0x94 },
    .{ .name = "audio_out", .at = 0xa4 },     .{ .name = "i2s", .at = 0xb4 },
    .{ .name = "mipi0_cfg", .at = 0xc4 },     .{ .name = "mipi1_cfg", .at = 0xd4 },
    .{ .name = "pcie_aux", .at = 0xe4 },      .{ .name = "usbh0_uframe", .at = 0xf4 },
    .{ .name = "usbh1_uframe", .at = 0x104 }, .{ .name = "usbh0_susp", .at = 0x114 },
    .{ .name = "usbh1_susp", .at = 0x124 },   .{ .name = "eth_tsu", .at = 0x134 },
    .{ .name = "adc", .at = 0x144 },          .{ .name = "sdio_timer", .at = 0x154 },
    .{ .name = "sdio_alt", .at = 0x164 },     .{ .name = "gp0", .at = 0x174 },
    .{ .name = "gp1", .at = 0x184 },          .{ .name = "gp2", .at = 0x194 },
    .{ .name = "gp3", .at = 0x1a4 },          .{ .name = "gp4", .at = 0x1b4 },
    .{ .name = "gp5", .at = 0x1c4 },
};
/// The three PLLs: status at +0 (bit 31 locked), power-downs at +4
/// (six bits, all set = off), the two output dividers at +0x10, +0x14.
const plls = [_]struct { name: []const u8, at: u64 }{
    .{ .name = "sys", .at = 0x8000 }, .{ .name = "audio", .at = 0xc000 }, .{ .name = "video", .at = 0x10000 },
};

/// Say what was found running, changing nothing: what the bootloader
/// leaves on is what this board pays for until something stops it.
fn noteAsFound() void {
    var line: [200]u8 = undefined;
    for ([_]bool{ true, false }) |want| {
        var n: usize = 0;
        for (if (want) "rp1clocks: found running:" else "rp1clocks: found stopped:") |ch| {
            line[n] = ch;
            n += 1;
        }
        for (all_clocks) |c| {
            if ((reg(c.at).* & ctrl_enable != 0) != want) continue;
            if (n + 1 + c.name.len > line.len) break;
            line[n] = ' ';
            @memcpy(line[n + 1 ..][0..c.name.len], c.name);
            n += 1 + c.name.len;
        }
        _ = usys.log(glog, line[0..n]);
    }
    for (plls) |p| {
        logf("rp1clocks: found pll_{s}: status {x:0>8}, power-downs {x:0>2}, outputs {x:0>8} {x:0>8}", .{ p.name, reg(p.at).*, reg(p.at + 4).* & 0x3f, reg(p.at + 0x10).*, reg(p.at + 0x14).* });
    }
    logf("rp1clocks: found sys control {x:0>8}, eth control {x:0>8}, output enables {x:0>8}", .{ reg(0x14).*, reg(0x64).*, reg(0x0).* });
}

var glog: u64 = 0;
var base: u64 = 0;

fn reg(off: u64) *volatile u32 {
    return @ptrFromInt(base + off);
}

fn logf(comptime fmt: []const u8, args: anytype) void {
    var line: [160]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, fmt, args) catch "rp1clocks: (a line too long to log)");
}

fn byId(id: u64) ?*Clock {
    for (&clocks) |*c| {
        if (c.id == id) return c;
    }
    return null;
}

/// Run `c` from the crystal as near `hz` as the divider reaches; the
/// rate it runs at, or null for a rate it may not have.
fn run(c: *Clock, hz: u64) ?u64 {
    if (hz == 0 or hz > c.max_hz) return null;
    // The divider as a 16.16 fixed-point number, nearest.
    const div = std.math.clamp(((xosc_hz << 16) + hz / 2) / hz, 1 << 16, div_max);
    const before = reg(c.at + reg_ctrl).*;
    reg(c.at + reg_div_int).* = @truncate(div >> 16);
    reg(c.at + reg_div_frac).* = @truncate(div << 16);
    reg(c.at + reg_ctrl).* = (before & ~(ctrl_source | ctrl_enable)) | (c.xosc << ctrl_source_shift);
    reg(c.at + reg_ctrl).* = reg(c.at + reg_ctrl).* | ctrl_enable;
    const actual = (xosc_hz << 16) / div;
    logf("rp1clocks: {s} running at {d} Hz; control was {x:0>8}, now reads {x:0>8}", .{ c.name, actual, before, reg(c.at + reg_ctrl).* });
    return actual;
}

fn stop(c: *Clock) void {
    reg(c.at + reg_ctrl).* = reg(c.at + reg_ctrl).* & ~ctrl_enable;
}

fn reply(chan_h: u64, resp: shared.ClockResp) void {
    _ = usys.replyTyped(shared.ClockResp, chan_h, resp, 0);
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.rp1_clocks);
    if (dev_h == 0) usys.exit(169);
    // RP1 is behind the PCIe link: nothing here answers until its
    // driver has the link's addressing in place.
    switch (usys.callTyped(shared.BusReq, shared.BusResp, setup.cap(.bus), .ready, 0)) {
        .ok => |r| if (r != .up) {
            _ = usys.log(log_h, "rp1clocks: the bus driver says the link to RP1 is not usable");
            usys.exit(170);
        },
        .err => usys.exit(171),
    }
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    _ = usys.log(log_h, "rp1clocks: RP1's clock block held; handing its clocks out one at a time");
    noteAsFound();

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            // A clock's holder is gone: stop the clock.
            if (byId(r.badge -% 1)) |c| {
                if (r.badge != 0 and c.held) {
                    stop(c);
                    c.held = false;
                }
            }
            continue;
        }
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.ClockReq, r.data) orelse {
            reply(chan_h, .refused);
            continue;
        };
        if (r.badge == 0) {
            // The supervisor: it may hand a clock out, and nothing else.
            switch (req) {
                .derive => |q| {
                    const c = byId(q.clock) orelse {
                        reply(chan_h, .refused);
                        continue;
                    };
                    if (c.held) {
                        reply(chan_h, .refused);
                        continue;
                    }
                    const minted = usys.chanMint(chan_h, c.id + 1);
                    if (minted.err != .ok) {
                        reply(chan_h, .refused);
                        continue;
                    }
                    c.held = true;
                    _ = usys.replyTyped(shared.ClockResp, chan_h, .ok, minted.data[1]);
                    _ = usys.capDrop(minted.data[1]);
                },
                else => reply(chan_h, .refused),
            }
            continue;
        }
        // A clock's holder: the badge is the clock, never a word in the
        // message.
        const c = byId(r.badge - 1) orelse {
            reply(chan_h, .refused);
            continue;
        };
        if (!c.held) {
            reply(chan_h, .refused);
            continue;
        }
        switch (req) {
            .run => |q| if (run(c, q.hz)) |hz| reply(chan_h, .{ .running = .{ .hz = hz } }) else reply(chan_h, .refused),
            .stop => {
                stop(c);
                reply(chan_h, .ok);
            },
            .derive => reply(chan_h, .refused),
        }
    }
}
