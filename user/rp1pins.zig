//! RP1's pins (`raspberrypi,rp1-gpio`) on the Raspberry Pi 5: the one
//! owner of the pin block, handing out single pins.
//!
//! The block is one device with all 54 of RP1's pins in it — the
//! 40-pin header, the Ethernet PHY's reset, the lines to the camera and
//! display connectors. A driver that needs one of them (the network
//! service, to let the PHY out of reset) is not given the block: it is
//! given a channel to this program that names its one pin, and can
//! drive that pin, read it, or let it go, and nothing else.
//!
//!   - The supervisor (the unbadged channel) asks `derive { pin }` and
//!     gets a channel badged for that pin, which it gives to the unit
//!     whose file asked (`{ tag: pin, unit: rp1-pins, pin: 32 }`).
//!   - A pin has one holder at a time: a second `derive` of a held pin
//!     is refused.
//!   - When the holder's last cap dies the pin is let go — an input
//!     again, undriven, which for a reset line with a pull-down is the
//!     device back in reset. A driver that dies leaves nothing driven.
//!
//! Register layout from the vendor kernel's drivers/pinctrl/
//! pinctrl-rp1.c, exercised on the board (2026-11-30, pin 32).

const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("rp1pins"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const n_pins = 54;

// The block's three parts: per-pin status and control, the registered
// input/output words ("rio"), and the pads.
const io_base = 0x00000;
const rio_base = 0x10000;
const pads_base = 0x20000;
const bank_step = 0x4000;
const rio_out = 0x0;
const rio_oe = 0x4;
const rio_in = 0x8;
const rio_set = 0x2000; // an alias that sets the bits written
const rio_clr = 0x3000; // and one that clears them
const funcsel_gpio: u32 = 5;
/// Function select, and the overrides of the output and of its enable.
const ctrl_claimed: u32 = 0xf01f;
const funcsel_none: u32 = 0x1f;
const pad_out_disable: u32 = 1 << 7;
const pad_in_enable: u32 = 1 << 6;

var base: u64 = 0;
var held: [n_pins]bool = @splat(false);

const Where = struct { bank: u64, bit: u5 };

/// Three banks: pins 0..27, 28..33, 34..53.
fn where(pin: u64) Where {
    if (pin < 28) return .{ .bank = 0, .bit = @intCast(pin) };
    if (pin < 34) return .{ .bank = 1, .bit = @intCast(pin - 28) };
    return .{ .bank = 2, .bit = @intCast(pin - 34) };
}

fn reg(off: u64) *volatile u32 {
    return @ptrFromInt(base + off);
}

fn ctrl(w: Where) *volatile u32 {
    return reg(io_base + w.bank * bank_step + @as(u64, w.bit) * 8 + 4);
}

fn pad(w: Where) *volatile u32 {
    return reg(pads_base + w.bank * bank_step + 4 + @as(u64, w.bit) * 4);
}

fn rio(w: Where, off: u64) *volatile u32 {
    return reg(rio_base + w.bank * bank_step + off);
}

/// An output at `high`. The level is set before the pin is switched
/// to it, so it never drives the wrong one on the way.
fn drive(pin: u64, high: bool) void {
    const w = where(pin);
    const bit = @as(u32, 1) << w.bit;
    rio(w, rio_out + if (high) @as(u64, rio_set) else rio_clr).* = bit;
    rio(w, rio_oe + rio_set).* = bit;
    pad(w).* = pad(w).* & ~pad_out_disable;
    ctrl(w).* = (ctrl(w).* & ~ctrl_claimed) | funcsel_gpio;
}

/// The pin handed to peripheral function `alt`: the peripheral decides
/// its level and whether it drives, and it reads the pin: the pad's
/// input is turned on too (as Linux's driver does at every function
/// change), without which a peripheral's input reads a constant low.
fn function(pin: u64, alt: u32) void {
    const w = where(pin);
    pad(w).* = (pad(w).* & ~pad_out_disable) | pad_in_enable;
    ctrl(w).* = (ctrl(w).* & ~ctrl_claimed) | alt;
}

/// As the bootloader leaves a pin nobody uses: no function, its output
/// off.
fn release(pin: u64) void {
    const w = where(pin);
    pad(w).* = pad(w).* | pad_out_disable;
    rio(w, rio_oe + rio_clr).* = @as(u32, 1) << w.bit;
    ctrl(w).* = (ctrl(w).* & ~ctrl_claimed) | funcsel_none;
}

fn level(pin: u64) bool {
    const w = where(pin);
    return rio(w, rio_in).* & (@as(u32, 1) << w.bit) != 0;
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.rp1_gpio);
    if (dev_h == 0) usys.exit(169);
    // RP1 is behind the PCIe link: nothing here answers until its
    // driver has the link's addressing in place.
    switch (usys.callTyped(shared.BusReq, shared.BusResp, setup.cap(.bus), .ready, 0)) {
        .ok => |r| if (r != .up) {
            _ = usys.warn(log_h, "rp1pins: the bus driver says the link to RP1 is not usable");
            usys.exit(170);
        },
        .err => usys.exit(171),
    }
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    _ = usys.log(log_h, "rp1pins: RP1's 54 pins held; handing them out one at a time");

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            // A pin's holder is gone: let the pin go.
            if (r.badge != 0 and r.badge <= n_pins and held[r.badge - 1]) {
                release(r.badge - 1);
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
                    if (q.pin >= n_pins or held[q.pin]) {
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
        const pin = r.badge - 1;
        switch (req) {
            .drive => |q| {
                drive(pin, q.high != 0);
                reply(chan_h, .ok);
            },
            .release => {
                release(pin);
                reply(chan_h, .ok);
            },
            .read => reply(chan_h, .{ .level = .{ .high = @intFromBool(level(pin)) } }),
            .function => |q| {
                // Functions 0..4 are peripherals' on every pin; 5 and up
                // are the pin block's own and not asked for this way.
                if (q.alt > 4) {
                    reply(chan_h, .refused);
                    continue;
                }
                function(pin, @intCast(q.alt));
                reply(chan_h, .ok);
            },
            // The pads' pulls are left as the bootloader set them.
            .pull => reply(chan_h, .refused),
            .derive => reply(chan_h, .refused),
        }
    }
}

fn reply(chan_h: u64, resp: shared.PinResp) void {
    _ = usys.replyTyped(shared.PinResp, chan_h, resp, 0);
}
