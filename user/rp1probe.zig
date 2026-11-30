//! A probe, started by hand (`start rp1probe`): do RP1's peripherals
//! answer? They sit behind a PCIe link the bootloader brings up and the
//! bus driver (pciebrcm) then makes match the devicetree. This asks the
//! bus driver whether the link is ready, then reads RP1's clock block
//! (is the Ethernet clock running?) and the Ethernet controller (a
//! Cadence GEM: its module ID's top half is 0x0007). All ones means the
//! link answers and that block does not. It writes nothing.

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
    if (map(setup.device(.gem), "the Ethernet controller")) |gem| dump(gem, &gem_regs);
    _ = usys.log(log_h, "rp1probe: done");
    usys.exit(0);
}
