//! A probe, started by hand (`start rp1probe`): do RP1's peripherals
//! answer? They sit behind a PCIe link the bootloader brings up and the
//! bus driver (pciebrcm) then makes match the devicetree. This asks the
//! bus driver whether the link is ready, then reads RP1's clock block
//! (is the Ethernet clock running?) and the Ethernet controller (a
//! Cadence GEM: its module ID's top half is 0x0007). All ones means the
//! link answers and that block does not. Then it asks the Ethernet PHY
//! who it is, over the controller's management port (MDIO): the one
//! thing it writes there is that port's enable bit and clock divider,
//! which move no frames. The PHY is asked twice: as found, and again
//! after its reset pin (RP1 pin 32) is driven low and released, which
//! is the other thing this writes. The Pi 5's PHY is a BCM54213PE at address 1
//! (identifier 0x600d 0x84a2).

const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("rp1probe"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var glog: u64 = 0;

fn say(name: []const u8, v: u32) void {
    var line: [120]u8 = undefined;
    var n: usize = 0;
    for ("rp1probe: ") |c| {
        line[n] = c;
        n += 1;
    }
    for (name) |c| {
        line[n] = c;
        n += 1;
    }
    for (" = 0x") |c| {
        line[n] = c;
        n += 1;
    }
    var shift: u6 = 28;
    while (true) : (shift -= 4) {
        line[n] = "0123456789abcdef"[(v >> @intCast(shift)) & 0xf];
        n += 1;
        if (shift == 0) break;
    }
    _ = usys.log(glog, line[0..n]);
}

const Reg = struct { off: u64, name: []const u8 };

fn dump(base: u64, regs: []const Reg) void {
    for (regs) |r| say(r.name, @as(*volatile u32, @ptrFromInt(base + r.off)).*);
}

fn map(dev_h: u64, what: []const u8) ?u64 {
    if (dev_h == 0) {
        var line: [80]u8 = undefined;
        var n: usize = 0;
        for ("rp1probe: not handed ") |c| {
            line[n] = c;
            n += 1;
        }
        for (what) |c| {
            line[n] = c;
            n += 1;
        }
        _ = usys.log(glog, line[0..n]);
        return null;
    }
    const m = usys.mmioMap(dev_h);
    return if (m.err == .ok) m.data[0] else null;
}

// RP1's clock block (clk-rp1's names); bit 11 of a ctrl register is enable.
const clock_regs = [_]Reg{
    .{ .off = 0x014, .name = "rp1 clocks: clk_sys ctrl" },
    .{ .off = 0x064, .name = "rp1 clocks: clk_eth ctrl (bit 11 = enabled)" },
    .{ .off = 0x068, .name = "rp1 clocks: clk_eth divider" },
    .{ .off = 0x134, .name = "rp1 clocks: clk_eth_tsu ctrl (bit 11 = enabled)" },
};
// The Ethernet controller (a Cadence GEM).
const gem_regs = [_]Reg{
    .{ .off = 0x0fc, .name = "gem: module id (0x0007.... on a GEM)" },
    .{ .off = 0x000, .name = "gem: network control" },
    .{ .off = 0x004, .name = "gem: network config" },
    .{ .off = 0x280, .name = "gem: design config 1" },
};

// The GEM's management port (clause 22 MDIO).
const gem_ncr = 0x000;
const gem_ncfgr = 0x004;
const gem_nsr = 0x008;
const gem_man = 0x034;
const ncr_mpe: u32 = 1 << 4; // management port enable
const nsr_idle: u32 = 1 << 2; // no management frame in flight
/// MDC must stay under 2.5 MHz; RP1 clocks the controller at 200 MHz,
/// and divider code 5 is /96.
const mdc_div96: u32 = 5 << 18;
const mdc_mask: u32 = 7 << 18;

fn gemReg(gem: u64, off: u64) *volatile u32 {
    return @ptrFromInt(gem + off);
}

fn mdioRead(gem: u64, phy: u32, reg: u32) ?u16 {
    gemReg(gem, gem_man).* = (1 << 30) | (2 << 28) | (phy << 23) | (reg << 18) | (2 << 16);
    var spins: u32 = 0;
    while (gemReg(gem, gem_nsr).* & nsr_idle == 0) : (spins += 1) {
        if (spins > 1_000_000) return null;
    }
    return @truncate(gemReg(gem, gem_man).*);
}

// RP1's pins. Pin 32 is ETH_RST_N, the Ethernet PHY's reset, low to
// hold it in reset; it is the fifth pin of the second bank (pins
// 28..33), whose registers sit 0x4000 into each of the block's three
// parts (vendor kernel, drivers/pinctrl/pinctrl-rp1.c).
const eth_rst_bit: u32 = 1 << 4;
const pin_status = 0x04000 + 4 * 8;
const pin_ctrl = pin_status + 4;
const rio_out = 0x10000 + 0x4000;
const rio_oe = rio_out + 4;
const rio_in = rio_out + 8;
const rio_set = 0x2000; // writing here sets bits; 0x3000 clears them
const rio_clr = 0x3000;
const pin_pad = 0x20000 + 0x4000 + 4 + 4 * 4;
const funcsel_gpio: u32 = 5;
const pad_out_disable: u32 = 1 << 7;

fn pinReport(gpio: u64, when: []const u8) void {
    _ = usys.log(glog, when);
    say("pin 32 (ETH_RST_N): status (bit 23 = high)", gemReg(gpio, pin_status).*);
    say("pin 32: ctrl (low 5 bits = function; 5 is gpio)", gemReg(gpio, pin_ctrl).*);
    say("pin 32: pad (bit 7 = output disabled)", gemReg(gpio, pin_pad).*);
    say("bank 1: out (bit 4 = pin 32)", gemReg(gpio, rio_out).*);
    say("bank 1: output enable", gemReg(gpio, rio_oe).*);
    say("bank 1: in", gemReg(gpio, rio_in).*);
}

/// Take the PHY through a reset and let it go: low for 10 ms, then
/// high, then 150 ms for it to come up before it is asked anything.
fn phyRelease(gpio: u64) void {
    gemReg(gpio, rio_out + rio_clr).* = eth_rst_bit;
    gemReg(gpio, rio_oe + rio_set).* = eth_rst_bit;
    gemReg(gpio, pin_pad).* = gemReg(gpio, pin_pad).* & ~pad_out_disable;
    // Function gpio, and no override of the output or its enable.
    gemReg(gpio, pin_ctrl).* = (gemReg(gpio, pin_ctrl).* & ~@as(u32, 0xf01f)) | funcsel_gpio;
    usys.sleepMs(10);
    gemReg(gpio, rio_out + rio_set).* = eth_rst_bit;
    usys.sleepMs(150);
}

fn phyProbe(gem: u64) void {
    const ncfgr = gemReg(gem, gem_ncfgr).*;
    gemReg(gem, gem_ncfgr).* = (ncfgr & ~mdc_mask) | mdc_div96;
    gemReg(gem, gem_ncr).* = gemReg(gem, gem_ncr).* | ncr_mpe;
    const Ask = struct { reg: u32, name: []const u8 };
    const asks = [_]Ask{
        .{ .reg = 2, .name = "phy 1: identifier 1 (0x600d on the Pi 5)" },
        .{ .reg = 3, .name = "phy 1: identifier 2 (0x84a2 on the Pi 5)" },
        .{ .reg = 1, .name = "phy 1: status (latched)" },
        .{ .reg = 1, .name = "phy 1: status (bit 2 = link up, bit 5 = negotiated)" },
        .{ .reg = 0, .name = "phy 1: control" },
    };
    for (asks) |a| {
        if (mdioRead(gem, 1, a.reg)) |v| say(a.name, v) else {
            _ = usys.log(glog, "rp1probe: the management port never went idle");
            return;
        }
    }
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    const bus = setup.cap(.bus);
    if (bus == 0) {
        _ = usys.log(log_h, "rp1probe: not handed the bus driver");
        usys.exit(169);
    }
    switch (usys.callTyped(shared.BusReq, shared.BusResp, bus, .ready, 0)) {
        .ok => |r| if (r != .up) {
            _ = usys.log(log_h, "rp1probe: the bus driver says the link to RP1 is not usable; nothing read");
            usys.exit(170);
        },
        .err => usys.exit(171),
    }
    if (map(setup.device(.rp1_clocks), "RP1's clock block")) |clocks| dump(clocks, &clock_regs);
    if (map(setup.device(.gem), "the Ethernet controller")) |gem| {
        dump(gem, &gem_regs);
        const gpio = map(setup.device(.rp1_gpio), "RP1's pins");
        if (gpio) |g| pinReport(g, "rp1probe: the PHY's reset pin as found:");
        phyProbe(gem);
        if (gpio) |g| {
            _ = usys.log(log_h, "rp1probe: resetting the PHY and letting it go");
            phyRelease(g);
            pinReport(g, "rp1probe: the PHY's reset pin now:");
            phyProbe(gem);
        }
    }
    _ = usys.log(log_h, "rp1probe: done");
    usys.exit(0);
}
