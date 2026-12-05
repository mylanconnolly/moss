//! The Raspberry Pi 5 SoC's own pins (`brcm,brcmstb-gpio` and the
//! `brcm,bcm2712-pinctrl` beside it): the one owner of both blocks,
//! handing out single pins. These are not the 40-pin header's (those
//! are RP1's, `rp1pins`): they are board lines the SoC drives itself,
//! among them the Wi-Fi chip's power (28) and its SDIO lines (30 to
//! 35).
//!
//! The protocol is `rp1pins`'s (`PinReq`): the supervisor asks
//! `derive { pin }` and gives the badged channel to the unit whose file
//! asked; the holder may drive the pin, read it, hand it to one of the
//! SoC's peripherals (`function`; see there), set its pull, or let it go. A pin
//! has one holder; when the holder's last cap dies the pin is an input
//! again.
//!
//! Two blocks: one holds each pin's level and direction, the other
//! what each pin is connected to (four bits a pin) and how it is
//! pulled (two bits a pin). Two steppings of the SoC lay the second
//! out differently; which one this board has comes with the device
//! (its kind), and each has its own table here.
//!
//! Only the pins this system has a use for are in the tables: asking
//! for another is refused, not guessed at.
//!
//! Register layout from the vendor kernel's drivers/gpio/gpio-brcmstb.c
//! and drivers/pinctrl/bcm/pinctrl-bcm2712.c (rpi-6.12.y).
//! NOT YET RUN ON THE BOARD.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("socpins"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// The level block: banks of 32 pins, 0x20 apart.
const gio_data = 0x04;
const gio_iodir = 0x08; // a set bit is an input

/// Where a pin's connection and pull are: the word (an index of
/// 32-bit registers) and the field's place in it (4 bits wide for the
/// connection, 2 for the pull).
const Place = struct {
    pin: u8,
    mux_reg: u8,
    mux_field: u8,
    pull_reg: u8,
    pull_field: u8,
    /// The connection number of the one peripheral this system hands
    /// the pin to (0: none): the second SD controller's lines.
    periph: u8 = 0,
};

// GPIO_REGS(pin, mr, mb, pr, pb) of pinctrl-bcm2712.c, the rows for
// the pins this system uses.
const c0 = [_]Place{
    .{ .pin = 28, .mux_reg = 3, .mux_field = 4, .pull_reg = 9, .pull_field = 5 },
    .{ .pin = 30, .mux_reg = 3, .mux_field = 6, .pull_reg = 9, .pull_field = 7, .periph = 4 },
    .{ .pin = 31, .mux_reg = 3, .mux_field = 7, .pull_reg = 9, .pull_field = 8, .periph = 4 },
    .{ .pin = 32, .mux_reg = 4, .mux_field = 0, .pull_reg = 9, .pull_field = 9, .periph = 4 },
    .{ .pin = 33, .mux_reg = 4, .mux_field = 1, .pull_reg = 9, .pull_field = 10, .periph = 3 },
    .{ .pin = 34, .mux_reg = 4, .mux_field = 2, .pull_reg = 9, .pull_field = 11, .periph = 4 },
    .{ .pin = 35, .mux_reg = 4, .mux_field = 3, .pull_reg = 9, .pull_field = 12, .periph = 3 },
};
const d0 = [_]Place{
    .{ .pin = 28, .mux_reg = 2, .mux_field = 4, .pull_reg = 5, .pull_field = 10 },
    .{ .pin = 30, .mux_reg = 2, .mux_field = 6, .pull_reg = 5, .pull_field = 12, .periph = 1 },
    .{ .pin = 31, .mux_reg = 2, .mux_field = 7, .pull_reg = 5, .pull_field = 13, .periph = 1 },
    .{ .pin = 32, .mux_reg = 3, .mux_field = 0, .pull_reg = 5, .pull_field = 14, .periph = 1 },
    .{ .pin = 33, .mux_reg = 3, .mux_field = 1, .pull_reg = 6, .pull_field = 0, .periph = 1 },
    .{ .pin = 34, .mux_reg = 3, .mux_field = 2, .pull_reg = 6, .pull_field = 1, .periph = 1 },
    .{ .pin = 35, .mux_reg = 3, .mux_field = 3, .pull_reg = 6, .pull_field = 2, .periph = 1 },
};

const n_pins = 36;
var gio: u64 = 0;
var mux: u64 = 0;
var table: []const Place = &c0;
var held: [n_pins]bool = @splat(false);

fn place(pin: u64) ?Place {
    for (table) |p| {
        if (p.pin == pin) return p;
    }
    return null;
}

fn gioReg(pin: u64, off: u64) *volatile u32 {
    return @ptrFromInt(gio + (pin / 32) * 0x20 + off);
}

fn muxReg(index: u8) *volatile u32 {
    return @ptrFromInt(mux + @as(u64, index) * 4);
}

/// What the pin is connected to: 0 is this driver (a plain pin), 1 to
/// 8 one of the SoC's peripherals.
fn connect(p: Place, to: u32) void {
    const shift: u5 = @intCast(p.mux_field * 4);
    const r = muxReg(p.mux_reg);
    r.* = (r.* & ~(@as(u32, 0xf) << shift)) | (to << shift);
}

fn pull(p: Place, mode: u32) void {
    const shift: u5 = @intCast(p.pull_field * 2);
    const r = muxReg(p.pull_reg);
    r.* = (r.* & ~(@as(u32, 0x3) << shift)) | (mode << shift);
}

/// An output at `high`: the level first, then the direction, so it
/// never drives the wrong one on the way.
fn drive(p: Place, high: bool) void {
    const bit = @as(u32, 1) << @intCast(p.pin % 32);
    const data = gioReg(p.pin, gio_data);
    data.* = if (high) data.* | bit else data.* & ~bit;
    const dir = gioReg(p.pin, gio_iodir);
    dir.* = dir.* & ~bit;
    connect(p, 0);
}

/// An input, connected to nothing but this block.
fn release(p: Place) void {
    const dir = gioReg(p.pin, gio_iodir);
    dir.* = dir.* | (@as(u32, 1) << @intCast(p.pin % 32));
    connect(p, 0);
}

fn level(p: Place) bool {
    return gioReg(p.pin, gio_data).* & (@as(u32, 1) << @intCast(p.pin % 32)) != 0;
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    const gio_h = setup.device(.soc_gpio);
    var mux_h = setup.device(.soc_pinctrl);
    if (mux_h == 0) {
        mux_h = setup.device(.soc_pinctrl_d0);
        table = &d0;
    }
    if (gio_h == 0 or mux_h == 0) {
        _ = usys.warn(log_h, "socpins: not handed both of the SoC's pin blocks (levels, and connections)");
        usys.exit(169);
    }
    // Each device is the page its block lies in; the blocks are at
    // these offsets in theirs (gpio@7d508500, pinctrl@7d504100).
    const g = usys.mmioMap(gio_h);
    const m = usys.mmioMap(mux_h);
    if (g.err != .ok or m.err != .ok) usys.exit(161);
    gio = g.data[0] + 0x500;
    mux = m.data[0] + 0x100;
    if (usys.log_level != .warn) {
        var line: [160]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&line, "socpins: the SoC's pins held ({s} layout); as found: levels {x:0>8}, inputs {x:0>8}, connections {x:0>8} {x:0>8} {x:0>8}", .{
            if (table.ptr == &c0) "C0" else "D0", gioReg(0, gio_data).*, gioReg(0, gio_iodir).*, muxReg(2).*, muxReg(3).*, muxReg(4).*,
        }) catch "socpins: the SoC's pins held");
    }

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            // A pin's holder is gone: let the pin go.
            if (r.badge != 0 and r.badge <= n_pins and held[r.badge - 1]) {
                if (place(r.badge - 1)) |p| release(p);
                held[r.badge - 1] = false;
            }
            continue;
        }
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.PinReq, r.data) orelse {
            reply(chan_h, .refused);
            continue;
        };
        if (r.badge == 0) {
            // The supervisor: it may hand a pin out, and nothing else.
            switch (req) {
                .derive => |q| {
                    if (q.pin >= n_pins or held[q.pin] or place(q.pin) == null) {
                        reply(chan_h, .refused);
                        continue;
                    }
                    const minted = usys.chanMint(chan_h, q.pin + 1);
                    if (minted.err != .ok) {
                        reply(chan_h, .refused);
                        continue;
                    }
                    held[q.pin] = true;
                    _ = usys.replyTyped(shared.PinResp, chan_h, .ok, minted.data[1]);
                    _ = usys.capDrop(minted.data[1]);
                },
                else => reply(chan_h, .refused),
            }
            continue;
        }
        // A pin's holder: the badge is the pin, never a word in the
        // message.
        if (r.badge > n_pins or !held[r.badge - 1]) {
            reply(chan_h, .refused);
            continue;
        }
        const p = place(r.badge - 1) orelse {
            reply(chan_h, .refused);
            continue;
        };
        switch (req) {
            .drive => |q| {
                drive(p, q.high != 0);
                reply(chan_h, .ok);
            },
            .release => {
                release(p);
                reply(chan_h, .ok);
            },
            .read => reply(chan_h, .{ .level = .{ .high = @intFromBool(level(p)) } }),
            .function => |q| {
                // The number that connects a pin to a peripheral is
                // the layout's, which the holder does not know: here
                // `alt` 1 is "the peripheral this pin is for" (the
                // second SD controller, for pins 30 to 35), and
                // nothing else is taken.
                if (q.alt != 1 or p.periph == 0) {
                    reply(chan_h, .refused);
                    continue;
                }
                connect(p, p.periph);
                reply(chan_h, .ok);
            },
            .pull => |q| {
                if (q.mode > 2) {
                    reply(chan_h, .refused);
                    continue;
                }
                pull(p, @intCast(q.mode));
                reply(chan_h, .ok);
            },
            .derive => reply(chan_h, .refused),
        }
    }
}

fn reply(chan_h: u64, resp: shared.PinResp) void {
    _ = usys.replyTyped(shared.PinResp, chan_h, resp, 0);
}
