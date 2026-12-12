//! The devicetree enumerator: firmware's description of the machine,
//! read by a program. What pcisvc is for the PCI bus, for the devices a
//! board has outside any bus — its console UART, an SoC's random number
//! generator, and as drivers are written, the rest of a Raspberry Pi.
//!
//! Root hands it the platform capability. With that it maps the
//! firmware's devicetree read-only (`devicetree_map`), finds the nodes
//! it knows a driver for, and registers each as a platform device
//! (`platform_register`: one register range, at most one interrupt) —
//! the kernel vets every range and line it is asked for, since the tree
//! is firmware's and this is a program. It then serves the device
//! capabilities to root in the order found (the enumerator protocol,
//! `PciReq.next`), exactly as pcisvc does. It drives nothing.
//!
//! A new board device is a row in `known` (or, for a device the tree
//! singles out some other way, a few lines like the console's) and a
//! driver program — no kernel change. A machine described by ACPI
//! rather than a devicetree gets an enumerator of its own.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

const dt = shared.dt;

comptime {
    asm (usys.imageHeader("dtsvc"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// Devices found by what they are: the first node with this compatible.
const Known = struct {
    compatible: []const u8,
    kind: shared.DeviceKind,
    /// Whether its driver takes the node's interrupt (a polled device's
    /// line is not handed over).
    interrupt: bool,
    /// The device's extent when it is more than the node's first `reg`
    /// entry (several entries, one block): 0 takes the first entry's.
    span: u64 = 0,
    /// Another name the same device goes by.
    also: []const u8 = "",
};
const known = [_]Known{
    // The Raspberry Pi 5's hardware random number generator (rng200).
    .{ .compatible = "brcm,bcm2711-rng200", .kind = .hwrng, .interrupt = false },
    // The Raspberry Pi 5's Ethernet controller, inside RP1 behind a PCIe
    // link the bootloader brought up. Its interrupt is RP1's own, which
    // reaches the SoC's controller as a message: see `rp1_line`.
    .{ .compatible = "raspberrypi,rp1-gem", .kind = .gem, .interrupt = false },
    // RP1's clock block.
    .{ .compatible = "raspberrypi,rp1-clocks", .kind = .rp1_clocks, .interrupt = false },
    // RP1's pins: three `reg` entries (function select, levels, pads)
    // 64 KiB apart, taken as the one block they are.
    .{ .compatible = "raspberrypi,rp1-gpio", .kind = .rp1_gpio, .interrupt = false, .span = 0x30000 },
    // The SoC's temperature sensor, a register of its AVS monitor block.
    .{ .compatible = "brcm,bcm2711-avs-monitor", .kind = .thermal, .interrupt = false },
    // The mailbox to the Raspberry Pi's firmware; polled.
    .{ .compatible = "brcm,bcm2835-mbox", .kind = .vc_mailbox, .interrupt = false },
    // The card slot's SD host controller; polled.
    .{ .compatible = "brcm,bcm2712-sdhci", .kind = .sdhci, .interrupt = false },
    // The SoC's reset lines, one of which holds the external PCIe
    // link's bridge.
    .{ .compatible = "brcm,brcmstb-reset", .kind = .soc_reset, .interrupt = false },
    // What the SoC's own pins are connected to. Two steppings of the
    // SoC lay the block out differently, and the tree says which this
    // is by the name; each is a kind of its own, so the pin driver is
    // handed the layout with the block.
    .{ .compatible = "brcm,bcm2712c0-pinctrl", .also = "brcm,bcm2712-pinctrl", .kind = .soc_pinctrl, .interrupt = false },
    .{ .compatible = "brcm,bcm2712d0-pinctrl", .kind = .soc_pinctrl_d0, .interrupt = false },
};

/// Devices found by where they are, when what they are does not single
/// one out: the Pi 5 has three PCIe controllers with one compatible, and
/// the one RP1 sits behind is the node at this path.
const KnownPath = struct {
    path: []const u8,
    kind: shared.DeviceKind,
    /// Whether its driver takes the node's interrupt, as for `Known`.
    interrupt: bool = false,
    /// For a device inside RP1: which of RP1's interrupt sources it
    /// is (the node's `interrupts`, which counts in RP1's numbers and
    /// not the machine's). Its driver is told the number with the
    /// device, to ask the link's driver to arm it.
    rp1_source: ?u32 = null,
};
const known_paths = [_]KnownPath{
    .{ .path = "/axi/pcie@1000120000", .kind = .pcie_brcm },
    // The external link (the M.2 HAT's). The tree marks it disabled,
    // which is the firmware's word to Linux; its driver here brings it
    // up when something behind it is asked for.
    .{ .path = "/axi/pcie@1000110000", .kind = .pcie_ext },
    // RP1 has two PWM blocks with one compatible; the cooling fan is
    // on the second.
    .{ .path = "/axi/pcie@1000120000/rp1/pwm@9c000", .kind = .rp1_pwm },
    // The message-interrupt block of the link RP1 is behind (that
    // link's `msi-parent`; the external link has one of its own).
    .{ .path = "/axi/msi-controller@1000130000", .kind = .mip },
    // The SoC's own pins (two blocks share the compatible; this is the
    // one with the Wi-Fi chip's power and SDIO lines).
    .{ .path = "/soc@107c000000/gpio@7d508500", .kind = .soc_gpio },
    // The second SD host controller, with the Wi-Fi chip soldered to
    // it. Its two `reg` entries (the controller, and Broadcom's own
    // configuration 0x400 above it) are in the one page. Its
    // interrupt is handed over: the chip says through it that it has
    // frames (the SDIO card interrupt).
    .{ .path = "/axi/mmc@1100000", .kind = .sdio, .interrupt = true },
    // RP1's two USB host controllers (xHCI inside Synopsys's wrapper;
    // the tree says `dr_mode = "host"` for both). The board's four
    // sockets are shared between them; which socket is on which is
    // read on the board, not here.
    .{ .path = "/axi/pcie@1000120000/rp1/usb@200000", .kind = .xhci, .rp1_source = 31 },
    .{ .path = "/axi/pcie@1000120000/rp1/usb@300000", .kind = .xhci, .rp1_source = 36 },
    // The display hardware the firmware leaves scanning out its frame
    // buffer: the compositor (HVS: registers and display-list memory,
    // 0x1a000 bytes) and its two pixel valves, the first then the
    // second (each one page). The tree marks them disabled, the
    // firmware's word to Linux. Registered so that a unit can be given
    // them: the display probe (hvsprobe.msh, started by hand) maps them
    // read-only; the display driver's trials (hvs.msh and the others)
    // hold the HVS and both valves, and take the vertical blank
    // interrupt of the valve behind the channel they adopt. A valve's
    // interrupt goes to the GIC directly (SPI 0x65, 0x6e), so it is
    // handed over with it; the HVS's own lines are behind the display's
    // L2 controller (0x7c502000), which nothing here drives.
    .{ .path = "/hvs@107c580000", .kind = .hvs },
    .{ .path = "/soc@107c000000/pixelvalve@7c410000", .kind = .pixelvalve, .interrupt = true },
    .{ .path = "/soc@107c000000/pixelvalve@7c411000", .kind = .pixelvalve, .interrupt = true },
};

/// RP1's interrupts. RP1 sends its source n as message n (its driver
/// writes the table so), and the SoC's block for that link turns
/// message n into shared peripheral interrupt 128 + n, as a pulse (the
/// block's node: `msi-ranges = <&gic SPI 128 EDGE_RISING 64>`, offset
/// 0). The tree gives the Ethernet controller source 6.
fn rp1Line(source: u32) u32 {
    return 32 + 128 + source;
}
const rp1_source_eth: u32 = 6;

/// RP1's blocks the tree has no node for, by where they are from the
/// Ethernet controller's registers, which it does (RP1's memory map:
/// Ethernet at 0x100000 of its peripherals, its interrupt registers at
/// 0x108000; its first BAR, the MSI-X table, is put at 0x410000 by the
/// link's driver, after the peripherals and the second BAR).
const rp1_eth_at: u64 = 0x10_0000;
const rp1_irqcfg_at: u64 = 0x10_8000;
const rp1_msix_at: u64 = 0x41_0000;

const max_found = 32;
const Found = struct { cap: u64, kind: u64 };
var found: [max_found]Found = undefined;
var nfound: usize = 0;

var platform_h: u64 = 0;

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    platform_h = setup.cap(.platform);
    if (platform_h == 0) {
        _ = usys.warn(log_h, "dtsvc: not handed the platform capability; nothing to enumerate");
        usys.exit(0);
    }
    const m = usys.devicetreeMap(platform_h);
    if (m.err == .ok) {
        if (dt.Fdt.parse(@ptrFromInt(m.data[0]))) |fdt| {
            if (fdt.totalSize() <= m.data[1]) enumerate(log_h, fdt);
        } else |_| _ = usys.warn(log_h, "dtsvc: the firmware's devicetree does not parse");
    }
    if (nfound == 0) _ = usys.log(log_h, "dtsvc: no devices this system has a driver for in the devicetree");

    // Serve the devices to root, in the order found.
    var next: usize = 0;
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(162);
        const req = shared.decodeMsg(shared.PciReq, r.data) orelse continue;
        switch (req) {
            .next => {
                if (next < nfound) {
                    _ = usys.replyTyped(shared.PciResp, chan_h, .{ .device = .{ .kind = found[next].kind } }, found[next].cap);
                    next += 1;
                } else {
                    _ = usys.replyTyped(shared.PciResp, chan_h, .done, 0);
                }
            },
        }
    }
}

fn enumerate(log_h: u64, fdt: dt.Fdt) void {
    // The console: the node /chosen's stdout-path names — a tree may
    // hold several UARTs, and only the firmware says which is the
    // console. A PL011 is what the serial console driver drives.
    if (fdt.stdoutPath()) |path| {
        if (fdt.deviceByPath(path)) |d| {
            if (!d.is("arm,pl011")) {
                _ = usys.warn(log_h, "dtsvc: the console the firmware names is not a PL011; no serial console driver for it");
            } else if (d.intid) |intid| {
                register(log_h, .uart, d, intid);
            } else _ = usys.warn(log_h, "dtsvc: the console UART has no interrupt in the devicetree; not registered");
        }
    }
    for (known) |k| {
        var d = (if (k.also.len != 0) fdt.deviceByCompatible(&.{ k.compatible, k.also }) else fdt.deviceByCompatible(&.{k.compatible})) orelse continue;
        if (k.span != 0) d.size = k.span;
        if (k.kind == .gem) {
            register(log_h, .gem, d, rp1Line(rp1_source_eth) | @as(u32, @intCast(shared.platform_intid_edge)));
            const rp1 = d.base - rp1_eth_at;
            registerAt(log_h, .rp1_irqcfg, rp1 + rp1_irqcfg_at, 0x1000);
            registerAt(log_h, .rp1_msix, rp1 + rp1_msix_at, 0x4000);
            continue;
        }
        register(log_h, k.kind, d, if (k.interrupt) d.intid orelse 0 else 0);
    }
    for (known_paths) |k| {
        const d = fdt.deviceByPath(k.path) orelse continue;
        if (k.rp1_source) |source| {
            registerWith(log_h, k.kind, d, rp1Line(source) | @as(u32, @intCast(shared.platform_intid_edge)), source);
            continue;
        }
        register(log_h, k.kind, d, if (k.interrupt) d.intid orelse 0 else 0);
        // What can sit on the external link is an NVMe drive, and the
        // tree does not describe it: its registers are where that
        // link's driver puts the first device it finds, the start of
        // the link's memory window (the node's `ranges`). Registered on
        // the strength of the controller being there; whether a drive
        // is, its driver learns from the link's.
        if (k.kind == .pcie_ext) registerAt(log_h, .nvme, ext_link_window, 0x4000);
    }
    registerScreen(log_h, fdt);
}

/// The Pi 5's firmware keeps its frame buffer in the last 8 MB below
/// 1 GB and leaves that out of the memory it describes; the tree has
/// no node for it (the firmware writes one only when the tree's own
/// `fb` node is off). Registered there on the strength of the board
/// (the link RP1 is behind) and of a firmware to ask (its mailbox).
/// The address goes with the device, and its driver holds it against
/// what the firmware answers before it writes a pixel.
const pi5_screen_at: u64 = 0x3f80_0000;
const pi5_screen_len: u64 = 0x80_0000;

fn registerScreen(log_h: u64, fdt: dt.Fdt) void {
    if (fdt.deviceByPath("/axi/pcie@1000120000") == null) return;
    if (fdt.deviceByCompatible(&.{"brcm,bcm2835-mbox"}) == null) return;
    if (nfound == max_found) return;
    const r = usys.platformRegister(platform_h, @intFromEnum(shared.DeviceKind.framebuffer), pi5_screen_at, pi5_screen_len, 0, pi5_screen_at);
    if (r.err != .ok) {
        _ = usys.warn(log_h, if (r.err == .denied) "dtsvc: the kernel refused the firmware's frame buffer as a device (it lies in memory the kernel was given, or over a device); no screen" else "dtsvc: the firmware's frame buffer could not be registered; no screen");
        return;
    }
    found[nfound] = .{ .cap = r.data[0], .kind = @intFromEnum(shared.DeviceKind.framebuffer) };
    nfound += 1;
}

/// The CPU address of the external PCIe link's memory window.
const ext_link_window: u64 = 0x1b_8000_0000;

fn registerAt(log_h: u64, kind: shared.DeviceKind, base: u64, len: u64) void {
    if (nfound == max_found) return;
    const r = usys.platformRegister(platform_h, @intFromEnum(kind), base, len, 0, 0);
    if (r.err != .ok) {
        _ = usys.warn(log_h, "dtsvc: a device the tree has no node for (behind a PCIe link) could not be registered");
        return;
    }
    found[nfound] = .{ .cap = r.data[0], .kind = @intFromEnum(kind) };
    nfound += 1;
}

/// Register one device: the pages its registers lie in, and its line.
fn register(log_h: u64, kind: shared.DeviceKind, d: dt.Fdt.Device, intid: u32) void {
    // A network card's address goes with the device: the firmware
    // wrote it into the tree, and the card itself may not hold it.
    registerWith(log_h, kind, d, intid, if (d.mac) |m| shared.macIdent(m) else 0);
}

/// The same, with the one word that goes with the device (what
/// `device_info` hands its driver) given.
fn registerWith(log_h: u64, kind: shared.DeviceKind, d: dt.Fdt.Device, intid: u32, ident: u64) void {
    if (nfound == max_found) return;
    const first = d.base & ~@as(u64, 4095);
    const len = ((d.base + @max(d.size, 1) + 4095) & ~@as(u64, 4095)) - first;
    const r = usys.platformRegister(platform_h, @intFromEnum(kind), first, len, intid, ident);
    if (r.err != .ok) {
        _ = usys.warn(log_h, if (r.err == .denied) "dtsvc: the kernel refused a device the devicetree describes (its range or interrupt is not a device's to have)" else "dtsvc: a device could not be registered");
        return;
    }
    found[nfound] = .{ .cap = r.data[0], .kind = @intFromEnum(kind) };
    nfound += 1;
}
