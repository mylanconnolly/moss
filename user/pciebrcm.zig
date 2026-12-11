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
//! which is where dtsvc registered it. RP1's bus-master bit is cleared
//! here and set again only when a driver asks (`BusReq.master`), and
//! then the inbound window is the tree's too. The bit is not what keeps
//! RP1 from memory: on the board (2026-12-11) the bootloader's running
//! USB controller went on being refused by the IOMMU, every 45 ms,
//! after this program cleared the bit, until its driver halted it. As
//! observed, the bit does not stop RP1's own masters reaching the
//! IOMMU; what confines RP1 is that IOMMU, which grants it only the
//! kernel's grants, page by page.
//!
//! The master bit is one for all of RP1, and the bootloader leaves
//! RP1's two USB controllers running with rings in its own memory. So
//! the unit's arg (bits 8-15) names how many of RP1's devices must
//! report themselves halted (`BusReq.quiet`, from the USB drivers)
//! before the bit goes on; an ask before then waits, 2 s at most, and
//! past that the bit goes on with a warning (`shared.busgate`).
//!
//! RP1's interrupts (`BusReq.interrupt`). RP1 sends each of its 61
//! sources as an MSI-X message: a write of the source's number to a
//! PCI address. This program owns the three things that make such a
//! write an interrupt line of the SoC's controller, and nothing else
//! does:
//!   - the SoC's message block for this link (`mip`), told to pass
//!     every message to the host as a pulse; message n is shared
//!     peripheral interrupt 128 + n;
//!   - the third inbound window: the one PCI page the messages are
//!     written to (0xff_ffff_f000), sent to that block's page;
//!   - RP1's MSI-X table (`rp1_msix`, RP1's first BAR) and RP1's own
//!     interrupt registers (`rp1_irqcfg`): for an armed source, the
//!     table entry says where and what, and the source is enabled as a
//!     level with acknowledgement, so RP1 sends once and waits for
//!     `interrupt_ack`.
//! The kernel's part is what it does for any device: the line belongs
//! to the device capability its driver holds, and is masked from
//! delivery until that driver acknowledges. Registers and values are
//! Linux's (irq-bcm2712-mip.c, pcie-brcmstb.c, mfd/rp1.c), read
//! 2026-12-03.
//!
//! It answers `BusReq` for the drivers of the devices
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
const cfg_status = 0x04; // the high half of the command word
const cfg_cap_ptr = 0x34;
const cap_pcie: u32 = 0x10;
const pcie_link_cap = 0x0c; // bits 11:10: which idle states the port has
const pcie_link_ctl = 0x10; // bits 1:0: which it may enter; status above
const aspm_l1: u32 = 0b10;
/// What the root port says it can do, set by the controller's owner.
const priv1_link_capability = 0x04dc;
const priv1_aspm_mask: u32 = 0xc00;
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
    if (usys.log_level == .warn) return;
    var line: [200]u8 = undefined;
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

/// The same line, said whatever the level: something failed or was refused.
fn warn(text: []const u8, v: u32) void {
    var line: [200]u8 = undefined;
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
    _ = usys.warn(glog, line[0..n]);
}

/// The unit's arg: 0 the link RP1 is behind (left up by the
/// bootloader), 1 the external link (brought up here from reset).
var external = false;
var dev_h: u64 = 0;

export fn umain(log_h: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    glog = log_h;
    external = arg & 0xff == 1;
    const setup = boot.take(chan_h);
    dev_h = setup.device(if (external) .pcie_ext else .pcie_brcm);
    if (dev_h == 0) usys.exit(169);
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];

    if (!external) {
        gem_h = setup.device(.gem);
        mip_h = setup.device(.mip);
        irqcfg_h = setup.device(.rp1_irqcfg);
        msix_h = setup.device(.rp1_msix);
    }
    // The unit's arg, bits 8-15: how many of RP1's devices report
    // themselves quiet (`BusReq.quiet`) before RP1 is made a bus master.
    if (!external) gate.want = @intCast((arg >> 8) & 0xff);
    const up = if (external) bringUpExternal(setup.cap(.devreset)) else configure();
    bus_chan = chan_h;
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            // The deadline for the devices' reports.
            _ = usys.notifyWait(deadline_n);
            _ = usys.timerArm(deadline_n, 0, 0);
            gateStep(gate.expired());
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.BusReq, r.data) orelse continue;
        var ok = up;
        switch (req) {
            .ready => {},
            .master => if (up) {
                if (external) ok = masterExternal() else switch (gate.ask()) {
                    .wait => {
                        if (park(r.token)) continue;
                        // No room (or no timer) to wait with: as if the
                        // deadline had passed.
                        gateStep(gate.expired());
                    },
                    else => |step| gateStep(step),
                }
            },
            .quiet => if (up and !external) gateStep(gate.reportQuiet()),
            // The external link's drive is polled; its message block
            // is another, not set up here. RP1's messages are writes
            // RP1 makes as a bus master: not before the gate opens.
            .interrupt => |q| ok = up and !external and gate.open and interruptArm(q.line, q.edge != 0),
            .interrupt_ack => |q| ok = up and !external and interruptAck(q.line),
        }
        _ = usys.replyTypedTo(shared.BusResp, chan_h, if (ok) .up else .down, 0, r.token);
    }
}

// ------------------------------------------- when RP1 may be a master

var bus_chan: u64 = 0;
/// Whether RP1 may be made a bus master yet (`shared.busgate`).
var gate: shared.busgate.Gate = .{};
/// The asks for mastering waiting on it, by reply token.
var parked: [4]u64 = @splat(0);
var n_parked: usize = 0;
var deadline_n: u64 = 0;
/// How long an ask waits for the devices' reports.
const quiet_wait_ms = 2000;

/// Hold an ask for mastering until the gate opens; the first held arms
/// the deadline. False when there is no room (or no timer) to wait.
fn park(token: u64) bool {
    if (n_parked == parked.len) return false;
    if (deadline_n == 0) {
        const n = usys.notifyCreate();
        if (n.err != .ok) return false;
        if (usys.notifyBind(n.data[0]) != .ok) return false;
        deadline_n = n.data[0];
    }
    if (n_parked == 0 and usys.timerArm(deadline_n, usys.msToTicks(quiet_wait_ms), 1) != .ok) return false;
    parked[n_parked] = token;
    n_parked += 1;
    return true;
}

fn gateStep(step: shared.busgate.Gate.Step) void {
    switch (step) {
        .wait, .answer => return,
        .open_now => {
            master();
            if (gate.want != 0) say(if (gate.want == 2)
                "RP1 a bus master only now: both USB controllers reported halted; reports"
            else
                "RP1 a bus master only now: every device the unit file names reported halted; reports", gate.quiet);
        },
        .open_late => {
            master();
            // A device the boot left running may read its old rings,
            // which the IOMMU refuses and the kernel logs.
            warn("RP1 made a bus master at the deadline: not every device reported halted; reports", gate.quiet);
        },
    }
    if (deadline_n != 0) _ = usys.timerArm(deadline_n, 0, 0);
    for (parked[0..n_parked]) |t| _ = usys.replyTypedTo(shared.BusResp, bus_chan, .up, 0, t);
    n_parked = 0;
}

/// Let RP1 read and write memory: bus mastering on RP1 and on the root
/// port that forwards its requests. This program is only running if
/// the kernel has RP1's IOMMU on (it is not handed the controller
/// otherwise), so what RP1 reaches is what the kernel has granted.
var mastering = false;
fn master() void {
    if (mastering) return;
    mastering = true;
    // The inbound windows: which PCI addresses the controller accepts
    // from RP1, and where in the CPU's address space it sends them.
    // The bootloader leaves its own (PCI 0 for 64 GB onto CPU 0, read
    // on the board: window 2 = 0x15, remap 1); the devicetree's
    // `dma-ranges` has memory at PCI 0x10_0000_0000 instead, and that
    // is the address the kernel hands a driver for a granted page.
    // The tree's other two entries are left closed until something
    // needs them: RP1's view of its own peripherals, and the page its
    // message interrupts are written to.
    inbound(1, 0, 0, 0);
    inbound(2, inbound_pci, inbound_cpu, inbound_log2);
    if (!messages) inbound(3, 0, 0, 0);
    say("inbound window 2 (low; 0x15 = 64 GB)", reg(0x4034).*);
    say("inbound window 2 (high; PCI address)", reg(0x4038).*);
    say("inbound window 2 remap (bit 0 = open)", reg(0x40b4).*);
    say("bus control, as the bootloader left it", reg(misc_ctrl).*);
    gemAsFound();
    reg(cfg_command).* = (reg(cfg_command).* & 0xffff) | command_master;
    rp1Cfg(cfg_command).* = (rp1Cfg(cfg_command).* & 0xffff) | command_master;
    say("RP1 is now a bus master; command reads", rp1Cfg(cfg_command).* & 0xffff);
}

/// RP1's Ethernet controller (Cadence's), if this program is given it:
/// a third device of RP1's that can master, which the USB drivers'
/// reports do not cover and whose own driver (net-rp1) starts tens of
/// seconds later, after the volume is opened. Read, never written,
/// just before mastering goes on: whether the bootloader left its
/// receiver or transmitter on and where its rings point, so that a
/// refusal the IOMMU logs can be matched to them. Mapped read-only, so
/// nothing this program does reaches the controller, and the
/// capability dropped after: the controller's one owner is net-rp1.
var gem_h: u64 = 0;
fn gemAsFound() void {
    if (gem_h == 0) return;
    defer {
        _ = usys.capDrop(gem_h);
        gem_h = 0;
    }
    const m = usys.mmioMapReadOnly(gem_h);
    if (m.err != .ok) return warn("Ethernet controller: could not be mapped to be read; mapping says", @intCast(@intFromEnum(m.err)));
    const g: [*]const volatile u32 = @ptrFromInt(m.data[0]);
    // The vendor kernel's macb.h: network control (bit 2 receive on,
    // bit 3 transmit on, bit 9 transmit started), network configuration,
    // DMA configuration, receive and transmit status, the two queues'
    // pointers (low and high halves).
    say("Ethernet controller as the bootloader left it: network control (bit 2 receive, bit 3 transmit)", g[0x000 / 4]);
    say("Ethernet controller: network configuration", g[0x004 / 4]);
    say("Ethernet controller: DMA configuration", g[0x010 / 4]);
    say("Ethernet controller: receive status", g[0x020 / 4]);
    say("Ethernet controller: transmit status", g[0x014 / 4]);
    say("Ethernet controller: receive ring at (low)", g[0x018 / 4]);
    say("Ethernet controller: receive ring at (high)", g[0x4d4 / 4]);
    say("Ethernet controller: transmit ring at (low)", g[0x01c / 4]);
    say("Ethernet controller: transmit ring at (high)", g[0x4c8 / 4]);
}

const inbound_pci: u64 = 0x10_0000_0000;
const inbound_cpu: u64 = 0;
const inbound_log2: u32 = 36; // 64 GB

/// Inbound window `n` (1..3): 2^`log2` bytes at PCI address `pci` sent
/// to CPU address `cpu`; `log2` 0 closes it. Sizes of 4 KB and up.
fn inbound(n: u32, pci: u64, cpu: u64, log2: u32) void {
    const bar = 0x402c + 8 * @as(u64, n - 1);
    const remap = 0x40ac + 8 * @as(u64, n - 1);
    // The size field: 64 KB and up count from 1; 4 KB to 32 KB are
    // 0x1c to 0x1f.
    const size: u32 = if (log2 == 0) 0 else if (log2 < 16) log2 - 12 + 0x1c else log2 - 15;
    reg(bar).* = (@as(u32, @truncate(pci)) & ~@as(u32, 0x1f)) | size;
    reg(bar + 4).* = @truncate(pci >> 32);
    reg(remap).* = (@as(u32, @truncate(cpu)) & ~@as(u32, 0xfff)) | @intFromBool(log2 != 0);
    reg(remap + 4).* = @truncate(cpu >> 32);
}

// ------------------------------------------------- RP1's interrupts

var mip_h: u64 = 0;
var irqcfg_h: u64 = 0;
var msix_h: u64 = 0;
var irqcfg: u64 = 0; // RP1's interrupt registers, mapped
var msix: u64 = 0; // RP1's MSI-X table, mapped
/// Whether RP1's messages have somewhere to go: tried once.
var messages = false;
var messages_tried = false;

const rp1_sources = 61;
const cap_msix: u32 = 0x11;
const command_intx_off: u32 = 1 << 10;

// Where RP1 writes a message, as a PCI address, and where the SoC's
// block for this link is.
const msg_pci: u64 = 0xff_ffff_f000;
const mip_cpu: u64 = 0x10_0013_0000;

// The SoC's message block.
const mip_cfgl_host = 0x20;
const mip_cfgh_host = 0x30;
const mip_maskl_host = 0x40;
const mip_maskh_host = 0x50;
const mip_maskl_vpu = 0x60;
const mip_maskh_vpu = 0x70;

// RP1's interrupt registers: one word a source from 0x008, and the
// same words where a write sets bits (0x800 on) or clears them.
const irqcfg_set = 0x800;
const irqcfg_clr = 0xc00;
/// Sources armed as pulses: an acknowledgement is not theirs.
var pulsed: [rp1_sources]bool = @splat(false);
const irqcfg_first = 0x008;
const irqcfg_stat_lo = 0x108;
const irqcfg_stat_hi = 0x10c;
const source_enable: u32 = 1 << 0;
const source_ack: u32 = 1 << 2;
const source_ack_wanted: u32 = 1 << 3;

fn sourceReg(line: u64, alias: u64) *volatile u32 {
    return @ptrFromInt(irqcfg + alias + irqcfg_first + 4 * line);
}

fn tableEntry(line: u64, word: u64) *volatile u32 {
    return @ptrFromInt(msix + 16 * line + 4 * word);
}

/// Where a capability of RP1's is, or null.
fn rp1Capability(id: u32) ?u64 {
    if (rp1Cfg(cfg_status).* & (1 << 20) == 0) return null;
    var at: u64 = rp1Cfg(cfg_cap_ptr).* & 0xfc;
    var hops: u32 = 0;
    while (at != 0 and hops < 48) : (hops += 1) {
        const head = rp1Cfg(at).*;
        if (head & 0xff == id) return at;
        at = (head >> 8) & 0xfc;
    }
    return null;
}

/// Everything between an RP1 source and a line of the SoC's
/// controller that is the same for every source. Once; false when this
/// machine's RP1 cannot send messages the way this program knows.
fn messagesSetUp() bool {
    if (messages_tried) return messages;
    messages_tried = true;
    if (mip_h == 0 or irqcfg_h == 0 or msix_h == 0) {
        _ = usys.warn(glog, "pciebrcm: not given the message block or RP1's interrupt registers; RP1's devices stay polled");
        return false;
    }
    const cap = rp1Capability(cap_msix) orelse {
        _ = usys.warn(glog, "pciebrcm: RP1 has no MSI-X capability; its devices stay polled");
        return false;
    };
    const control = rp1Cfg(cap).* >> 16;
    const where = rp1Cfg(cap + 4).*;
    say("RP1 messages: MSI-X control as found (table size - 1 in the low bits)", control);
    say("RP1 messages: table place (BAR in the low 3 bits, offset above)", where);
    // The table is where dtsvc registered it only if it is in the
    // first BAR, and all of it within what was registered.
    if (where & 7 != 0 or (where & ~@as(u32, 7)) + 16 * rp1_sources > 0x4000 or (control & 0x7ff) + 1 < rp1_sources) {
        _ = usys.warn(glog, "pciebrcm: RP1's MSI-X table is not where this program looks; its devices stay polled");
        return false;
    }
    const mm = usys.mmioMap(mip_h);
    const cm = usys.mmioMap(irqcfg_h);
    const tm = usys.mmioMap(msix_h);
    if (mm.err != .ok or cm.err != .ok or tm.err != .ok) {
        _ = usys.warn(glog, "pciebrcm: the message block or RP1's interrupt registers did not map; RP1's devices stay polled");
        return false;
    }
    const mip = mm.data[0];
    irqcfg = cm.data[0];
    msix = tm.data[0] + (where & ~@as(u32, 7));

    // The SoC's block: every message to the host, none to the
    // firmware's processor, each a pulse.
    const m: [*]volatile u32 = @ptrFromInt(mip);
    say("message block: host mask (low half) as found", m[mip_maskl_host / 4]);
    say("message block: pulse or level (low half) as found", m[mip_cfgl_host / 4]);
    m[mip_maskl_host / 4] = 0;
    m[mip_maskh_host / 4] = 0;
    m[mip_maskl_vpu / 4] = 0xffff_ffff;
    m[mip_maskh_vpu / 4] = 0xffff_ffff;
    m[mip_cfgl_host / 4] = 0xffff_ffff;
    m[mip_cfgh_host / 4] = 0xffff_ffff;

    // RP1 writes its messages as it writes anything: as a bus master,
    // through an inbound window. The third: the one page.
    messages = true;
    master();
    say("inbound window 3 as found (low)", reg(0x403c).*);
    inbound(3, msg_pci, mip_cpu, 12);
    say("inbound window 3 (low; the message page, 4 KB = 0x1c)", reg(0x403c).*);
    say("inbound window 3 remap (bit 0 = open)", reg(0x40bc).*);

    // Nothing sends until its source is armed: every entry masked,
    // every source off, then messages on in place of the old lines.
    for (0..rp1_sources) |i| {
        tableEntry(i, 3).* = 1;
        sourceReg(i, 0).* = 0;
    }
    rp1Cfg(cap).* = (rp1Cfg(cap).* & 0x3fff_ffff) | (1 << 31);
    rp1Cfg(cfg_command).* = (rp1Cfg(cfg_command).* & 0xffff) | command_intx_off;
    say("RP1 messages: on; MSI-X control now", rp1Cfg(cap).* >> 16);
    say("RP1 messages: sources asserted now (0..31)", @as(*volatile u32, @ptrFromInt(irqcfg + irqcfg_stat_lo)).*);
    return true;
}

/// Arm one source: its message goes to the page above saying the
/// source's number, and RP1 sends it once per acknowledgement.
///
/// `edge`: the source pulses. Then no acknowledgement is asked for
/// and RP1 sends a message at every pulse (Linux's mfd/rp1.c does the
/// same by the interrupt's type in the devicetree: the two USB
/// controllers' are "edge rising"). Armed the other way, a pulse that
/// came before the acknowledgement of the one before was not sent:
/// a mouse plugged in went unseen about one time in two.
fn interruptArm(line: u64, edge: bool) bool {
    if (line >= rp1_sources or !messagesSetUp()) return false;
    tableEntry(line, 0).* = @truncate(msg_pci);
    tableEntry(line, 1).* = @truncate(msg_pci >> 32);
    tableEntry(line, 2).* = @intCast(line);
    tableEntry(line, 3).* = 0;
    pulsed[line] = edge;
    if (edge) {
        sourceReg(line, irqcfg_clr).* = source_ack_wanted;
        sourceReg(line, irqcfg_set).* = source_enable;
    } else {
        sourceReg(line, irqcfg_set).* = source_enable | source_ack_wanted;
        sourceReg(line, irqcfg_set).* = source_ack;
    }
    say("RP1 messages: a source armed; its register reads", sourceReg(line, 0).*);
    say("RP1 messages: its table entry's address (low) reads", tableEntry(line, 0).*);
    return true;
}

fn interruptAck(line: u64) bool {
    if (line >= rp1_sources or !messages) return false;
    if (pulsed[line]) return true;
    sourceReg(line, irqcfg_set).* = source_ack;
    return true;
}

const Port = enum { root, rp1 };

fn portCfg(p: Port, off: u64) *volatile u32 {
    return switch (p) {
        .root => reg(off),
        .rp1 => rp1Cfg(off),
    };
}

/// Where a port's PCI Express capability is, or null.
fn pcieCap(p: Port) ?u64 {
    if (portCfg(p, cfg_status).* & (1 << 20) == 0) return null;
    var at: u64 = portCfg(p, cfg_cap_ptr).* & 0xfc;
    var hops: u32 = 0;
    while (at != 0 and hops < 48) : (hops += 1) {
        const head = portCfg(p, at).*;
        if (head & 0xff == cap_pcie) return at;
        at = (head >> 8) & 0xfc;
    }
    return null;
}

/// Let the link rest when nothing crosses it (the L1 state): both ends
/// power their transceivers down and wake on the next access, a few
/// microseconds late. The bootloader leaves the link always on; Linux
/// on this board turns this on by default (its configuration's policy
/// is "powersave", and its driver always advertises L1 and, for this
/// link, never L0s). The deeper L1 sub-states are left alone: they
/// need a clock-request line the board's tree calls unsafe.
///
/// The upstream end is told first, as the specification orders.
fn restWhenIdle() void {
    reg(priv1_link_capability).* = (reg(priv1_link_capability).* & ~priv1_aspm_mask) | (aspm_l1 << 10);
    const root = pcieCap(.root) orelse return warn("link rest: the root port has no PCI Express capability; left on. status", reg(cfg_status).*);
    const rp1 = pcieCap(.rp1) orelse return warn("link rest: RP1 has no PCI Express capability; left on. status", rp1Cfg(cfg_status).*);
    const root_can = (portCfg(.root, root + pcie_link_cap).* >> 10) & 3;
    const rp1_can = (portCfg(.rp1, rp1 + pcie_link_cap).* >> 10) & 3;
    say("link rest: the root port's link capabilities", portCfg(.root, root + pcie_link_cap).*);
    say("link rest: RP1's link capabilities", portCfg(.rp1, rp1 + pcie_link_cap).*);
    say("link rest: the root port's link control and status, as found", portCfg(.root, root + pcie_link_ctl).*);
    say("link rest: RP1's link control and status, as found", portCfg(.rp1, rp1 + pcie_link_ctl).*);
    if (root_can & aspm_l1 == 0 or rp1_can & aspm_l1 == 0) return say("link rest: one end cannot rest (root port, RP1 nibbles); left on", (root_can << 4) | rp1_can);
    // The status half is write-one-to-clear: written as zeroes.
    portCfg(.root, root + pcie_link_ctl).* = (portCfg(.root, root + pcie_link_ctl).* & 0xfffc) | aspm_l1;
    portCfg(.rp1, rp1 + pcie_link_ctl).* = (portCfg(.rp1, rp1 + pcie_link_ctl).* & 0xfffc) | aspm_l1;
    say("link rest: on at both ends; RP1's link control and status now", portCfg(.rp1, rp1 + pcie_link_ctl).*);
}

/// Make the link's addressing the devicetree's. False when the link is
/// down or what is behind it is not RP1.
fn configure() bool {
    const status = reg(misc_pcie_status).*;
    if (status & status_link_up != status_link_up) {
        warn("the link to RP1 is down (is pciex4_reset=0 in config.txt?); status", status);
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

    // Whether the bootloader left RP1 a bus master (bit 2), and the
    // root port forwarding its requests (bit 2 there too): the kernel
    // switched RP1's IOMMU on with an empty table long before this
    // program runs, so while both are set anything the bootloader left
    // running in RP1 reaches the IOMMU and is refused (and logged).
    say("root port's command register as the bootloader left it (bit 2: forwards DMA)", reg(cfg_command).* & 0xffff);
    say("RP1's command register as the bootloader left it (bit 2: a bus master)", rp1Cfg(cfg_command).* & 0xffff);
    const id = rp1Cfg(cfg_id).*;
    if (id != rp1_id) {
        warn("the device behind the root port is not RP1; its id reads", id);
        return false;
    }
    // Decoding off while the BARs move.
    rp1Cfg(cfg_command).* = rp1Cfg(cfg_command).* & 0xffff & ~(command_memory | (1 << 2));
    rp1Cfg(cfg_bar0 + 4).* = rp1_bar1_pci;
    rp1Cfg(cfg_bar0 + 8).* = rp1_bar2_pci;
    rp1Cfg(cfg_bar0).* = rp1_bar0_pci;
    rp1Cfg(cfg_command).* = (rp1Cfg(cfg_command).* & 0xffff) | command_memory;

    say("RP1 behind the root port, its peripherals at the devicetree's addresses; BAR1 reads", rp1Cfg(cfg_bar0 + 4).*);
    say("RP1's bus-master bit is clear until a driver asks (the IOMMU, not this bit, is what confines its DMA); command reads", rp1Cfg(cfg_command).* & 0xffff);
    restWhenIdle();
    return true;
}

// ------------------------------------------------------ the external link
//
// The single-lane link on the board's FFC connector (the M.2 HAT's;
// pcie@1000110000). The bootloader resets it on the way out ("PCI1
// reset"), so everything is done here, in the order and with the values
// of the vendor kernel's pcie-brcmstb.c for this SoC (rpi-6.12.y,
// brcm_pcie_setup, brcm_pcie_post_setup_bcm2712, brcm_pcie_start_link),
// read 2026-12-02.
//
// This link has no IOMMU. What a device on it can reach is decided by
// the inbound window, which is this driver's to set, and it sets
// exactly one: the block of memory the kernel keeps for this link's
// DMA (`dma_window`), opened only when a device's driver asks to be a
// bus master. Everything else a device asks for, the bridge refuses.
// The kernel hands the device's driver memory from that block and from
// nowhere else. So the device and its driver are confined by hardware,
// and it is this program that is trusted to set the window right.

const misc_ctrl = 0x4008;
const misc_pcie_ctrl = 0x4064; // bit 2: the device's reset line, 1 = released
const misc_retry_timeout = 0x405c;
const misc_ctrl_1 = 0x40a0;
const misc_ubus_timeout = 0x40a8;
const misc_axi_intf_ctrl = 0x416c;
const misc_hard_debug = 0x4304;
const hard_debug_serdes_off: u32 = 1 << 27;
const hard_debug_clkreq: u32 = 0x0031_0002;
const priv1_id_val3 = 0x043c;
const priv1_root_cap = 0x04f8;
const vendor_reg1 = 0x0188;
const mdio_addr = 0x1100;
const mdio_wr_data = 0x1104;
const phy_ctl_15 = 0x184c;
const pcie_cap = 0xac; // the root port's PCI Express capability
const rescal_start = 0x9500;
const rescal_status = 0x9508;

// The devicetree's arrangement for this link: memory window CPU
// 0x1b_8000_0000 -> PCI 0x8000_0000, 2 GB. The one device's registers
// go at the window's start, which is where dtsvc registered an NVMe
// drive.
const ext_window_cpu: u64 = 0x1b_8000_0000;
const ext_window_pci: u64 = 0x8000_0000;
const ext_window_size: u64 = 0x8000_0000;
const class_nvme: u32 = 0x010802;

var hz: u64 = 0;

fn delayUs(us: u64) void {
    const end = usys.cycles() +% us * hz / 1_000_000;
    while (@as(i64, @bitCast(end -% usys.cycles())) > 0) {}
}

fn resetLine(chan: u64, req: shared.ResetReq) ?shared.ResetResp {
    return switch (usys.callTyped(shared.ResetReq, shared.ResetResp, chan, req, 0)) {
        .ok => |rep| rep,
        .err => null,
    };
}

/// One write to the link's PHY (port 0) over the controller's MDIO.
fn mdioWrite(regad: u32, data: u32) bool {
    reg(mdio_addr).* = regad;
    _ = reg(mdio_addr).*;
    reg(mdio_wr_data).* = 0x8000_0000 | data;
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        if (reg(mdio_wr_data).* & 0x8000_0000 == 0) return true;
        delayUs(10);
    }
    return false;
}

fn bringUpExternal(reset: u64) bool {
    hz = usys.cycleHz();
    if (reset == 0) {
        _ = usys.warn(glog, "pciebrcm: external link: not given the bridge's reset line");
        return false;
    }
    // Out of reset before anything is read: the bridge's registers, and
    // the calibration block that sits with them, answer only then.
    const was = resetLine(reset, .status);
    _ = resetLine(reset, .deassert) orelse return false;
    delayUs(200);
    say("external link: the bridge was in reset (1) or not (0) as found", if (was) |w| @intCast(w.held.in_reset) else 0xffff_ffff);
    say("external link: status as found", reg(misc_pcie_status).*);
    say("external link: calibration start, as found", reg(rescal_start).*);
    say("external link: calibration status, as found", reg(rescal_status).*);

    // The resistor calibration all three links share. Run once per
    // boot; the link to RP1 is up, so the bootloader has run it. Run
    // here only if it does not say done.
    if (reg(rescal_status).* & 1 == 0) {
        reg(rescal_start).* = reg(rescal_start).* | 1;
        var tries: u32 = 0;
        while (tries < 20 and reg(rescal_status).* & 1 == 0) : (tries += 1) delayUs(100);
        reg(rescal_start).* = reg(rescal_start).* & ~@as(u32, 1);
        say("external link: calibration run; status now", reg(rescal_status).*);
    }

    // A clean start: into reset and out again.
    _ = resetLine(reset, .assert) orelse return false;
    delayUs(200);
    _ = resetLine(reset, .deassert) orelse return false;
    delayUs(200);
    // The device's reset line held low through all of this.
    reg(misc_pcie_ctrl).* = reg(misc_pcie_ctrl).* & ~@as(u32, 4);
    // The transceiver powered.
    reg(misc_hard_debug).* = reg(misc_hard_debug).* & ~hard_debug_serdes_off;
    delayUs(200);

    // Bus access on, a failed configuration read reported as such,
    // bursts of 512 bytes, the two read-completion-boundary modes.
    reg(misc_ctrl).* = (reg(misc_ctrl).* & ~@as(u32, 0x0030_0000)) | 0x1000 | 0x2000 | 0x400 | 0x80 | (2 << 20);

    // No inbound window at all until a device's driver asks.
    inbound(1, 0, 0, 0);
    inbound(2, 0, 0, 0);
    inbound(3, 0, 0, 0);

    if (reg(misc_pcie_status).* & 0x80 == 0) {
        warn("external link: the controller is not in root-complex mode; status", reg(misc_pcie_status).*);
        return false;
    }
    // What the root port says of itself: both idle states possible (none
    // is turned on here), and that it is a PCI bridge.
    reg(priv1_link_capability).* = reg(priv1_link_capability).* | priv1_aspm_mask;
    reg(priv1_id_val3).* = (reg(priv1_id_val3).* & 0xff00_0000) | 0x060400;

    // The outbound window, as for the other link.
    reg(misc_win0_lo).* = @truncate(ext_window_pci);
    reg(misc_win0_hi).* = @truncate(ext_window_pci >> 32);
    const base_mb = ext_window_cpu >> 20;
    const limit_mb = (ext_window_cpu + ext_window_size - 1) >> 20;
    reg(misc_win0_base_limit).* = (reg(misc_win0_base_limit).* & 0x000f_000f) |
        (@as(u32, @truncate(base_mb & 0xfff)) << 4) | (@as(u32, @truncate(limit_mb & 0xfff)) << 20);
    reg(misc_win0_base_hi).* = (reg(misc_win0_base_hi).* & ~@as(u32, 0xff)) | @as(u32, @truncate((base_mb >> 12) & 0xff));
    reg(misc_win0_limit_hi).* = (reg(misc_win0_limit_hi).* & ~@as(u32, 0xff)) | @as(u32, @truncate((limit_mb >> 12) & 0xff));
    reg(vendor_reg1).* = reg(vendor_reg1).* & ~@as(u32, 0xc); // little-endian

    // The PHY's clock generator, set for this board's 54 MHz reference.
    const phy = [_][2]u32{
        .{ 0x1f, 0x1600 }, .{ 0x16, 0x50b9 }, .{ 0x17, 0xbda1 }, .{ 0x18, 0x0094 },
        .{ 0x19, 0x97b4 }, .{ 0x1b, 0x5030 }, .{ 0x1c, 0x5030 }, .{ 0x1e, 0x0007 },
    };
    for (phy) |w| {
        if (!mdioWrite(w[0], w[1])) {
            warn("external link: a write to the PHY was not taken; register", w[0]);
            return false;
        }
    }
    delayUs(200);
    reg(phy_ctl_15).* = (reg(phy_ctl_15).* & ~@as(u32, 0xff)) | 0x12; // the power-management clock's period, 1/54 MHz

    // A read that fails answers all ones, and not with a bus error; the
    // bus and configuration-retry timeouts; the bus bridge's fixes.
    reg(misc_ubus_ctrl).* = reg(misc_ubus_ctrl).* | ubus_reply_err_dis | ubus_reply_decerr_dis;
    reg(misc_axi_read_error_data).* = 0xffff_ffff;
    reg(misc_ubus_timeout).* = 0x0b2d_0000;
    reg(misc_retry_timeout).* = 0x0aba_0000;
    reg(misc_axi_intf_ctrl).* = (reg(misc_axi_intf_ctrl).* & ~@as(u32, 1 << 7)) | (1 << 13) | (1 << 12) | (1 << 11);
    if (reg(misc_axi_intf_ctrl).* & (1 << 12) == 0)
        reg(misc_axi_intf_ctrl).* = (reg(misc_axi_intf_ctrl).* & ~@as(u32, 0x3f)) | 15;
    reg(misc_ctrl_1).* = reg(misc_ctrl_1).* & ~@as(u32, 1 << 5);

    // The link's speed: generation 2, as the tree says for this link.
    reg(priv1_link_capability).* = (reg(priv1_link_capability).* & ~@as(u32, 0xf)) | 2;
    reg(pcie_cap + 0x30).* = (reg(pcie_cap + 0x30).* & ~@as(u32, 0xf)) | 2;

    // The clock-request input ignored, then the device let out of
    // reset. A hundred milliseconds before anything is asked of it,
    // then up to a second for the link.
    reg(misc_hard_debug).* = reg(misc_hard_debug).* & ~hard_debug_clkreq;
    usys.sleepMs(20);
    reg(misc_pcie_ctrl).* = reg(misc_pcie_ctrl).* | 4;
    usys.sleepMs(100);
    var waited: u32 = 0;
    while (waited < 100 and reg(misc_pcie_status).* & status_link_up != status_link_up) : (waited += 1) usys.sleepMs(10);
    if (reg(misc_pcie_status).* & status_link_up != status_link_up) {
        warn("external link: down (no drive, no power to the slot, or it did not train); status", reg(misc_pcie_status).*);
        warn("external link: the link's last states", reg(0x1cf8).*);
        return false;
    }
    // The reference clock driven always and the clock-request line
    // ignored ("safe" in the board's tree), and the deeper idle states
    // not offered: a device sent there with that line unconnected does
    // not come back.
    reg(misc_hard_debug).* = (reg(misc_hard_debug).* & ~hard_debug_clkreq) | 0x0011_0000;
    reg(priv1_root_cap).* = (reg(priv1_root_cap).* & ~@as(u32, 0xf8)) | (2 << 3);
    say("external link: up; link status (speed in the low nibble of the high half)", reg(pcie_cap + 0x10).*);

    // The root port: bus 1 behind it, one megabyte of memory forwarded,
    // where the device's registers will be.
    reg(cfg_bus).* = (reg(cfg_bus).* & 0xff00_0000) | 0x0001_0100;
    const mem_field: u32 = @truncate((ext_window_pci >> 16) & 0xfff0);
    reg(cfg_memory).* = (mem_field << 16) | mem_field;
    reg(cfg_prefetch).* = 0x0000_fff0;
    reg(cfg_command).* = (reg(cfg_command).* & 0xffff) | command_memory;

    const id = rp1Cfg(cfg_id).*;
    const class = rp1Cfg(0x08).* >> 8;
    say("external link: the device behind it; id", id);
    if (id == 0xffff_ffff or id == 0) return false;
    if (class != class_nvme) {
        warn("external link: not an NVMe drive, and nothing here drives anything else; class", class);
        return false;
    }
    // Its registers (BAR0, 64-bit) at the window's start; decoding on,
    // not yet a bus master.
    rp1Cfg(cfg_command).* = rp1Cfg(cfg_command).* & 0xffff & ~(command_memory | command_master);
    rp1Cfg(cfg_bar0).* = @truncate(ext_window_pci);
    rp1Cfg(cfg_bar0 + 4).* = 0;
    rp1Cfg(cfg_command).* = (rp1Cfg(cfg_command).* & 0xffff) | command_memory;
    say("external link: an NVMe drive, its registers at the window's start; BAR0 reads", rp1Cfg(cfg_bar0).*);
    return true;
}

/// Let the drive read and write memory: the one inbound window, set to
/// the block the kernel keeps for this link, then bus mastering on the
/// drive and on the root port. False when there is no such block to be
/// had: the drive then stays unable to touch memory at all.
var ext_mastering = false;
fn masterExternal() bool {
    if (ext_mastering) return true;
    const w = usys.dmaWindow(dev_h);
    if (w.err != .ok) {
        _ = usys.warn(glog, "pciebrcm: external link: the kernel has no block of memory for this link's DMA; the drive is not made a bus master");
        return false;
    }
    const cpu = w.data[0];
    const size = w.data[1];
    const bus = w.data[2];
    var log2: u32 = 0;
    while ((@as(u64, 1) << @intCast(log2)) < size) log2 += 1;
    if ((@as(u64, 1) << @intCast(log2)) != size or log2 < 16 or bus & (size - 1) != 0 or cpu & 0xfff != 0) {
        _ = usys.warn(glog, "pciebrcm: external link: the block for this link's DMA is not a shape the inbound window takes");
        return false;
    }
    inbound(1, bus, cpu, log2);
    inbound(2, 0, 0, 0);
    inbound(3, 0, 0, 0);
    say("external link: the one inbound window: size code", reg(0x402c).* & 0x1f);
    say("external link: the one inbound window: remap as read back (bit 0 = open)", reg(0x40ac).*);
    say("external link: bus control (the top five bits are the memory size the bridge believes)", reg(misc_ctrl).*);
    say("external link: the one inbound window: memory it opens (low half)", @truncate(cpu));
    say("external link: the one inbound window: memory it opens (high half)", @truncate(cpu >> 32));
    reg(cfg_command).* = (reg(cfg_command).* & 0xffff) | command_master;
    rp1Cfg(cfg_command).* = (rp1Cfg(cfg_command).* & 0xffff) | command_master;
    say("external link: the drive is now a bus master, confined to that window; command reads", rp1Cfg(cfg_command).* & 0xffff);
    ext_mastering = true;
    return true;
}
