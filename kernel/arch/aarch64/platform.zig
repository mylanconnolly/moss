//! What firmware tells this port about the machine: the devicetree QEMU
//! leaves in RAM (x0 at entry, per the arm64 Image boot protocol) —
//! memory, the boot arguments, the PCIe host bridge, the SMMU, the ITS.
//! The generic kernel sees a `Info` and the init calls below; nothing
//! outside this directory reads the tree.

const std = @import("std");
const bcmiommu = @import("bcmiommu.zig");
const dmapool = @import("dmapool.zig");
const board = @import("board.zig");
const cpuinfo = @import("cpu.zig");
const dt = @import("shared").dt;
const fbcon = @import("../../fbcon.zig");
const gic = @import("gic.zig");
const gic_lines = @import("arch.zig").intc;
const its = @import("its.zig");
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const smmu = @import("smmu.zig");
const mmu = @import("mmu.zig");
const pl011 = @import("pl011.zig");

pub const MemRegion = dt.MemRegion;
pub const PcieHost = dt.PcieHost;
pub const Reg = dt.Reg;

/// Where the log is kept across a warm reset (see `shared.keptring`),
/// or why it is not.
pub const KeptRing = union(enum) { range: Reg, none: []const u8 };

pub const Info = struct {
    kept_ring: KeptRing = .{ .none = "not looked for" },
    regions: []const MemRegion,
    /// Firmware memory the allocator must not hand out (the tree itself).
    reserved: []const Reg,
    bootargs: ?[]const u8,
    pcie: ?PcieHost,
    smmu: ?dt.Smmu = null,
    its: ?Reg = null,
    gic: ?dt.Gic = null,
    /// A firmware framebuffer for the console; QEMU virt's devicetree
    /// boot brings none.
    framebuffer: ?fbcon.Framebuffer = null,
    /// The PL031 real-time clock, when the tree has one.
    rtc: ?Reg = null,
    /// The devicetree blob itself, for the userspace enumerator.
    dtb: Reg = .{ .base = 0, .size = 0 },
};

var region_buf: [8]MemRegion = undefined;
var reserved_buf: [16]Reg = undefined;
var cpu_buf: [8]u64 = undefined;

/// Parse the tree at physical `boot_arg`. Panics on a bad tree: there is
/// no machine to run on without one.
pub fn discover(boot_arg: u64) Info {
    const fdt = dt.Fdt.parse(mem.physToPtr([*]const u8, boot_arg)) catch |e| {
        std.debug.panic("bad devicetree at 0x{x}: {t}", .{ boot_arg, e });
    };
    const regions = fdt.memoryRegions(&region_buf) catch |e| {
        std.debug.panic("devicetree memory walk failed: {t}", .{e});
    };
    reserved_buf[0] = .{ .base = boot_arg, .size = fdt.totalSize() };
    // The image lives inside the direct map on this port.
    reserved_buf[1] = .{ .base = mem.virtToPhys(mem.kernelStart()), .size = mem.kernelEnd() - mem.kernelStart() };
    // Physical page 0 is never handed out: an address of zero reads as
    // "none" too easily (a board whose RAM starts at 0 has one).
    reserved_buf[2] = .{ .base = 0, .size = mem.page_size };
    // What firmware keeps for itself (the Pi's lives below the image).
    const kept = fdt.reservedRegions(reserved_buf[3 .. reserved_buf.len - 1]);
    for (kept) |r| log.info("devicetree: firmware keeps 0x{x} + {f}", .{ r.base, @import("shared").sizes.fmt(r.size) });
    cpuinfo.setCores(fdt.cpus(&cpu_buf));
    log.info("board: {s}, {d} cores in the devicetree; console divisor {d}/64 (a {d} Hz clock at 115200)", .{ board.name(), cpuinfo.core_count, pl011.divisor(), @as(u64, pl011.divisor()) * 115200 / 4 });
    _ = bcmiommu.find(fdt);
    const pcie = fdt.pcieHost();
    if (pcie == null) log.warn("devicetree: no PCIe host; userspace drivers will find no devices", .{});
    // The kept ring: the top of RAM below 4 GB, the same place every
    // boot on the same machine. QEMU's virt loads the image and the tree
    // at the bottom of RAM on a reset and leaves the rest; the Pi's
    // firmware keeps its things low (TF-A at 0, the tree below 1 GB).
    // Whatever is reserved there already wins: no ring then, and the
    // boot's line says why.
    var nres: usize = 3 + kept.len;
    const kept_ring = keptRange(regions, reserved_buf[0..nres]);
    switch (kept_ring) {
        .range => |r| {
            reserved_buf[nres] = r;
            nres += 1;
        },
        .none => {},
    }
    known = .{
        .kept_ring = kept_ring,
        .regions = regions,
        .reserved = reserved_buf[0..nres],
        .bootargs = fdt.bootargs(),
        .pcie = pcie,
        .smmu = fdt.smmu(),
        .its = fdt.findReg("arm,gic-v3-its"),
        .gic = fdt.gic(),
        .rtc = fdt.findReg("arm,pl031"),
        .dtb = .{ .base = boot_arg, .size = fdt.totalSize() },
    };
    return known;
}

fn keptRange(regions: []const MemRegion, reserved: []const Reg) KeptRing {
    const size: u64 = @import("shared").keptring.region_size;
    const reach: u64 = 4 << 30;
    var top: u64 = 0;
    var base: u64 = 0;
    for (regions) |r| {
        const end = @min(r.base + r.size, reach) & ~@as(u64, 0xffff);
        if (end <= r.base or end - r.base < size + (16 << 20)) continue;
        if (end > top) {
            top = end;
            base = end - size;
        }
    }
    if (top == 0) return .{ .none = "no RAM below 4 GB to keep it in" };
    for (reserved) |x| {
        if (x.size == 0 or x.base >= top or x.base + x.size <= base) continue;
        return .{ .none = "the top of RAM below 4 GB is firmware's or the image's" };
    }
    return .{ .range = .{ .base = base, .size = size } };
}

/// The real-time clock, read once: Unix seconds from the PL031's data
/// register, or nothing when the machine has none.
pub fn rtcSeconds(info: *const Info) ?u64 {
    const r = info.rtc orelse return null;
    mmu.mapDeviceLive(r.base, mem.page_size) catch return null;
    const dr: *volatile u32 = @ptrFromInt(mem.physToVirt(r.base));
    return dr.*;
}

/// The machine as discovered, kept for the questions asked later.
var known: Info = undefined;

/// The devicetree blob (physical): what `devicetree_map` shows the
/// enumerator, read-only.
pub fn devicetree() Reg {
    return known.dtb;
}

fn overlaps(base: u64, size: u64, r_base: u64, r_size: u64) bool {
    return r_size != 0 and base < r_base + r_size and r_base < base + size;
}

/// Whether a userspace enumerator may register [pa, pa+len) with
/// interrupt `intid` (0 = none) as a device for a driver to map. The
/// tree it reads is firmware's and it is a program: the kernel takes
/// neither on trust. Refused: anything that is RAM (a "device" there
/// would be a window onto every domain's memory), anything the kernel
/// drives itself (the interrupt controller, the ITS, the SMMU), the PCI
/// windows (pcisvc's), and an interrupt that is not a shared peripheral
/// line or is one the kernel takes (the SMMU's).
pub fn platformDeviceAllowed(pa: u64, len: u64, intid: u32) bool {
    if (len == 0 or len > (16 << 20) or pa % mem.page_size != 0 or len % mem.page_size != 0) return false;
    for (known.regions) |r| if (overlaps(pa, len, r.base, r.size)) return false;
    if (known.gic) |g| {
        if (overlaps(pa, len, g.dist.base, g.dist.size) or overlaps(pa, len, g.cpu.base, g.cpu.size)) return false;
    }
    if (known.its) |r| if (overlaps(pa, len, r.base, r.size)) return false;
    if (known.smmu) |i| if (overlaps(pa, len, i.base, i.size)) return false;
    if (known.pcie) |h| {
        if (overlaps(pa, len, h.ecam_base, h.ecam_size) or overlaps(pa, len, h.mmio_base, h.mmio_size)) return false;
    }
    if (bcmiommu.page) |i| {
        if (overlaps(pa, len, i.base, i.size)) return false;
    }
    if (bcmiommu.refusesLink(pa, len)) return false;
    if (intid != 0) {
        if (intid < gic_lines.line_base or intid >= gic_lines.line_base + gic_lines.line_count) return false;
        if (known.smmu) |i| for (i.irqs) |q| if (q == intid) return false;
    }
    return true;
}

/// A platform device's DMA, on a machine whose IOMMU does not walk the
/// holder's page tables (the Pi 5's, see bcmiommu.zig): whether the
/// device at `pa` is behind it, a grant of pages to such devices
/// (null: refused; `holder` names the domain in a refusal's report),
/// the end of every grant a domain was given, and the look for refused
/// accesses (from the clock tick).
pub fn platformDmaCovers(pa: u64) bool {
    return bcmiommu.covers(pa);
}
pub const PlatformDmaHolder = bcmiommu.Holder;
pub fn platformDmaMap(who: *anyopaque, holder: PlatformDmaHolder, pa: u64, npages: u64) ?u64 {
    return bcmiommu.map(who, holder, pa, npages);
}
pub fn platformDmaUnmap(pa: u64, npages: u64) void {
    bcmiommu.unmap(pa, npages);
}
pub fn platformDmaRelease(who: *anyopaque) void {
    bcmiommu.release(who);
}
pub fn platformDmaPoll() void {
    bcmiommu.poll();
}

/// A platform device whose DMA goes through an IOMMU its driver asks to
/// have switched on (the Pi 5's display controller, see bcmiommu.zig):
/// the ask (`dma_confine`: the firmware frame buffer's range granted
/// first, for the rest of the boot; `want` false switches it back off),
/// whether a `dma_shm` buffer for that device is granted on it, the
/// grant and its end (keyed by the buffer), and its refusals so far.
pub const PlatformConfined = bcmiommu.Confined;
pub const PlatformConfineError = bcmiommu.ConfineError;
pub fn platformDmaConfine(dev_pa: u64, fb_pa: u64, fb_len: u64, want: bool) PlatformConfineError!PlatformConfined {
    return bcmiommu.confine(dev_pa, fb_pa, fb_len, want);
}
pub fn platformShmGranted(dev_pa: u64) bool {
    return bcmiommu.shmGranted(dev_pa);
}
pub fn platformShmGrant(dev_pa: u64, key: usize, holder: PlatformDmaHolder, pa: u64, npages: u64) bool {
    return bcmiommu.shmGrant(dev_pa, key, holder, pa, npages);
}
pub fn platformShmRelease(key: usize, pa: u64, npages: u64) void {
    bcmiommu.shmRelease(key, pa, npages);
}
pub const PlatformRefused = bcmiommu.Refused;
pub fn platformDmaRefused(dev_pa: u64) ?PlatformRefused {
    return bcmiommu.refused(dev_pa);
}

/// A link with no IOMMU whose devices get their DMA memory from a block
/// kept for it (the Pi 5's external PCIe link, see dmapool.zig): whether
/// the device at `pa` is behind it, an allocation for its holder, the
/// holder's end, and the block as the link's controller is to see it.
/// Where a domain's DMA memory is mapped (see domain.zig): 32 GB,
/// above every 32-bit PCI memory window a machine of this port has
/// (QEMU virt's is 0x1000_0000..0x3eff_ffff) and inside the 39 bits
/// that the page tables and the SMMU's context both cover.
pub const dma_window_base: u64 = 0x8_0000_0000;

pub fn platformPoolCovers(pa: u64) bool {
    return dmapool.covers(pa);
}
pub fn platformPoolAlloc(who: *anyopaque, npages: u64) ?dmapool.Grant {
    return dmapool.alloc(who, npages);
}
pub fn platformPoolRelease(who: *anyopaque) void {
    dmapool.release(who);
}
pub fn platformPoolWindow(controller_pa: u64) ?dmapool.Window {
    return dmapool.window(controller_pa);
}

/// The IOMMU, once the memory map is up (its registers need a mapping).
pub fn initIommu(info: *const Info) void {
    // The SMMU configures its interrupt lines: the controller first.
    gic.adopt(info.gic orelse @panic("devicetree: no interrupt controller (GICv3 or GICv2)"));
    if (info.smmu) |i| smmu.init(i) else log.warn("devicetree: no SMMU; device DMA is untranslated", .{});
    // The SoC with that IOMMU is the one with the unprotected external
    // link.
    dmapool.present = bcmiommu.page != null;
    if (bcmiommu.page != null) {
        if (dt.Fdt.parse(mem.physToPtr([*]const u8, info.dtb.base))) |fdt| {
            bcmiommu.report(fdt);
            bcmiommu.enable(fdt);
        } else |_| {}
    }
}

/// The interrupt controller's global part and the MSI translator, from
/// the boot core, before any core's `intc.initCore`.
pub fn initInterrupts(info: *const Info) void {
    gic.initDistributor();
    if (info.its) |r| its.init(r.base, r.size) else log.warn("devicetree: no ITS; devices stay on INTx", .{});
}

/// The line a PCI function's INTx pin (1..4) raises: the virt bridge
/// swizzles by slot onto four SPIs from `intx_base`.
pub fn intxIntid(host: PcieHost, slot: u8, pin: u8) u32 {
    return 32 + host.intx_base + ((@as(u32, slot) + pin - 1) % 4);
}
