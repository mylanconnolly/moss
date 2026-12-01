//! Broadcom's PCIe host controller (`brcm,bcm2712-pcie`) on the
//! Raspberry Pi 5, for the link RP1 sits behind — the start of the
//! board's PCIe driver, and all of it that reaching RP1 needs.
//!
//! The bootloader does the hard part and, with `pciex4_reset=0` in
//! config.txt, leaves it done: the PHY and the link are up and RP1 is
//! running the firmware it was given. What the bootloader leaves is its
//! own arrangement, though, not the one the devicetree describes: its
//! outbound window sends CPU 0x1c_0000_0000 to PCI 0x8000_0000 and the
//! root port forwards no bus at all (read on the board: every access at
//! the tree's addresses came back 0xdeaddead, the controller's "read
//! failed" value). This driver makes the hardware match the tree, as
//! Linux's does:
//!
//!   - the outbound window: CPU 0x1f_0000_0000 -> PCI 0 (the pcie
//!     node's first `ranges` entry);
//!   - the root port: bus 1 behind it, PCI memory 0..0x4fffff forwarded,
//!     memory decoding on;
//!   - RP1 (bus 1, device 0): BAR1 — its peripherals — at PCI 0, BAR2
//!     at 0x400000, BAR0 above them (the rp1 node's `ranges`), memory
//!     decoding on;
//!   - a failed read returns all ones and no bus error.
//!
//! After that an RP1 peripheral is at the address the tree gives it,
//! which is where dtsvc registered it. RP1 is NOT made a bus master:
//! it can be read and written and cannot touch memory. Turning that on
//! belongs to the first driver that needs DMA, with whatever confines
//! it (the inbound windows this controller holds, the SoC's IOMMU).
//!
//! It then answers `BusReq.ready` for the drivers of the devices
//! behind it. Whoever holds this device decides what the link's
//! devices can reach; it is handed to this program and no other.
//!
//! The window and BAR addresses are the devicetree's, written here as
//! constants: a driver is handed a device, not the tree's properties.

const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("pciebrcm"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// Host controller registers (pcie-brcmstb's names).
const misc_win0_lo = 0x400c;
const misc_win0_hi = 0x4010;
const misc_pcie_status = 0x4068;
const misc_win0_base_limit = 0x4070;
const misc_win0_base_hi = 0x4080;
const misc_win0_limit_hi = 0x4084;
const misc_ubus_ctrl = 0x40a4;
const misc_axi_read_error_data = 0x4170;
const ext_cfg_data = 0x8000;
const ext_cfg_index = 0x9000;

const status_link_up: u32 = 0x30; // PHY link up and data link active
const ubus_reply_err_dis: u32 = 1 << 13;
const ubus_reply_decerr_dis: u32 = 1 << 19;

// Configuration space.
const cfg_id = 0x00;
const cfg_command = 0x04;
const cfg_bar0 = 0x10;
const cfg_bus = 0x18;
const cfg_memory = 0x20;
const cfg_prefetch = 0x24;
const command_memory: u32 = 1 << 1;
const command_master: u32 = 1 << 2;

// The devicetree's arrangement (bcm2712-rpi-5-b: pcie@1000120000
// `ranges`, and its rp1 child's).
const window_cpu: u64 = 0x1f_0000_0000;
const window_pci: u64 = 0;
const window_size: u64 = 0xffff_fffc;
const rp1_id: u32 = 0x0001_1de4;
const rp1_bar1_pci: u32 = 0x0000_0000; // 4 MB: the peripherals
const rp1_bar2_pci: u32 = 0x0040_0000; // 64 KB
const rp1_bar0_pci: u32 = 0x0041_0000;

var glog: u64 = 0;
var base: u64 = 0;

fn reg(off: u64) *volatile u32 {
    return @ptrFromInt(base + off);
}

/// A register of the device at bus 1, device 0, function 0.
fn rp1Cfg(off: u64) *volatile u32 {
    reg(ext_cfg_index).* = 1 << 20;
    return @ptrFromInt(base + ext_cfg_data + off);
}

fn say(text: []const u8, v: u32) void {
    var line: [120]u8 = undefined;
    var n: usize = 0;
    for ("pciebrcm: ") |c| {
        line[n] = c;
        n += 1;
    }
    for (text) |c| {
        line[n] = c;
        n += 1;
    }
    for (" 0x") |c| {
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

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.pcie_brcm);
    if (dev_h == 0) usys.exit(169);
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];

    const up = configure();
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.BusReq, r.data) orelse continue;
        switch (req) {
            .ready => {},
            .master => if (up) master(),
        }
        _ = usys.replyTyped(shared.BusResp, chan_h, if (up) .up else .down, 0);
    }
}

/// Let RP1 read and write memory: bus mastering on RP1 and on the root
/// port that forwards its requests. This program is only running if
/// the kernel has RP1's IOMMU on (it is not handed the controller
/// otherwise), so what RP1 reaches is what the kernel has granted.
var mastering = false;
fn master() void {
    if (mastering) return;
    mastering = true;
    // What the bootloader left of the inbound windows (PCI addresses
    // the controller accepts from RP1, and where it sends them).
    say("inbound window 1 (low)", reg(0x402c).*);
    say("inbound window 1 (high)", reg(0x4030).*);
    say("inbound window 2 (low)", reg(0x4034).*);
    say("inbound window 2 (high)", reg(0x4038).*);
    say("inbound window 3 (low)", reg(0x403c).*);
    say("inbound window 3 (high)", reg(0x4040).*);
    say("inbound window 1 remap", reg(0x40ac).*);
    say("inbound window 2 remap", reg(0x40b4).*);
    say("inbound window 2 remap (high)", reg(0x40b8).*);
    say("inbound window 3 remap", reg(0x40bc).*);
    reg(cfg_command).* = (reg(cfg_command).* & 0xffff) | command_master;
    rp1Cfg(cfg_command).* = (rp1Cfg(cfg_command).* & 0xffff) | command_master;
    say("RP1 is now a bus master; command reads", rp1Cfg(cfg_command).* & 0xffff);
}

/// Make the link's addressing the devicetree's. False when the link is
/// down or what is behind it is not RP1.
fn configure() bool {
    const status = reg(misc_pcie_status).*;
    if (status & status_link_up != status_link_up) {
        say("the link to RP1 is down (is pciex4_reset=0 in config.txt?); status", status);
        return false;
    }

    // A read that fails answers all ones, and not with a bus error.
    reg(misc_ubus_ctrl).* = reg(misc_ubus_ctrl).* | ubus_reply_err_dis | ubus_reply_decerr_dis;
    reg(misc_axi_read_error_data).* = 0xffff_ffff;

    // The outbound window: base and limit in megabytes, twelve low bits
    // in one register and the rest in two others.
    reg(misc_win0_lo).* = @truncate(window_pci);
    reg(misc_win0_hi).* = @truncate(window_pci >> 32);
    const base_mb = window_cpu >> 20;
    const limit_mb = (window_cpu + window_size - 1) >> 20;
    reg(misc_win0_base_limit).* = (reg(misc_win0_base_limit).* & 0x000f_000f) |
        (@as(u32, @truncate(base_mb & 0xfff)) << 4) | (@as(u32, @truncate(limit_mb & 0xfff)) << 20);
    reg(misc_win0_base_hi).* = (reg(misc_win0_base_hi).* & ~@as(u32, 0xff)) | @as(u32, @truncate((base_mb >> 12) & 0xff));
    reg(misc_win0_limit_hi).* = (reg(misc_win0_limit_hi).* & ~@as(u32, 0xff)) | @as(u32, @truncate((limit_mb >> 12) & 0xff));

    // The root port: bus 1 behind it (subordinate 1, secondary 1,
    // primary 0), and the memory it forwards there — megabyte
    // granularity, base in the low half and limit in the high.
    reg(cfg_bus).* = (reg(cfg_bus).* & 0xff00_0000) | 0x0001_0100;
    reg(cfg_memory).* = 0x0040_0000; // PCI 0x0000_0000 .. 0x004f_ffff
    reg(cfg_prefetch).* = 0x0000_fff0; // nothing prefetchable: base above limit
    reg(cfg_command).* = (reg(cfg_command).* & 0xffff) | command_memory;

    const id = rp1Cfg(cfg_id).*;
    if (id != rp1_id) {
        say("the device behind the root port is not RP1; its id reads", id);
        return false;
    }
    // Decoding off while the BARs move.
    rp1Cfg(cfg_command).* = rp1Cfg(cfg_command).* & 0xffff & ~(command_memory | (1 << 2));
    rp1Cfg(cfg_bar0 + 4).* = rp1_bar1_pci;
    rp1Cfg(cfg_bar0 + 8).* = rp1_bar2_pci;
    rp1Cfg(cfg_bar0).* = rp1_bar0_pci;
    rp1Cfg(cfg_command).* = (rp1Cfg(cfg_command).* & 0xffff) | command_memory;

    say("RP1 behind the root port, its peripherals at the devicetree's addresses; BAR1 reads", rp1Cfg(cfg_bar0 + 4).*);
    say("RP1 is not a bus master (no DMA until a driver needs it); command reads", rp1Cfg(cfg_command).* & 0xffff);
    return true;
}
