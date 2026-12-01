//! The Raspberry Pi 5's IOMMUs (`brcm,bcm2712-iommu`): three small
//! translators in the BCM2712, one of which (`/axi/iommu@5280`) stands
//! between the RP1 — Ethernet, USB — and memory. The kernel owns them,
//! as it owns the SMMU and VT-d: they are what confines a device's DMA
//! to its driver's grants, so no program may map their registers
//! (`platform.platformDeviceAllowed` refuses the page).
//!
//! Today this only reports what the bootloader left: nothing is written.
//! What is known of the registers comes from the vendor kernel's driver
//! (raspberrypi/linux, drivers/iommu/bcm2712-iommu.c): a two-level table
//! of 32-bit entries over 4 KiB pages, an address cap, and a "bypass"
//! range of addresses that are passed through untranslated — Linux
//! leaves the first 40 GB bypassed, which confines nothing. Confinement
//! is the bypass range switched off and a table that holds only the
//! driver's grants; that is the work this file is the start of.

const dt = @import("shared").dt;
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const mmu = @import("mmu.zig");

/// The page all three sets of registers (and their shared cache's) are in.
pub var page: ?dt.Reg = null;

const r_ctrl = 0x00;
const r_pt_base = 0x04;
const r_addr_cap = 0x14;
const r_bypass_start = 0x1c;
const r_bypass_end = 0x20;
const r_misc = 0x24;
const r_illegal = 0x30;
const r_vio_addr = 0x34;
const r_debug_info = 0x38;

const paths = [_][]const u8{ "/axi/iommu@5100", "/axi/iommu@5200", "/axi/iommu@5280" };

/// Find the IOMMUs in the tree; false on a machine that has none.
pub fn find(fdt: dt.Fdt) bool {
    const d = fdt.deviceByPath(paths[2]) orelse return false;
    if (!d.is("brcm,bcm2712-iommu")) return false;
    page = .{ .base = d.base & ~@as(u64, 0xfff), .size = 0x1000 };
    return true;
}

fn rd(base: u64, off: u64) u32 {
    return mem.physToPtr(*volatile u32, base + off).*;
}

/// Log each IOMMU's state as the bootloader left it.
pub fn report(fdt: dt.Fdt) void {
    const p = page orelse return;
    mmu.mapDeviceLive(p.base, p.size) catch {
        log.warn("iommu: bcm2712: cannot map the registers", .{});
        return;
    };
    for (paths) |path| {
        const d = fdt.deviceByPath(path) orelse continue;
        if (d.base < p.base or d.base >= p.base + p.size) continue;
        log.info("iommu: bcm2712 {s}: ctrl={x:0>8} info={x:0>8} cap={x:0>8} bypass={x:0>8}..{x:0>8} table={x:0>8} misc={x:0>8} illegal={x:0>8} vio={x:0>8}", .{
            path,
            rd(d.base, r_ctrl),
            rd(d.base, r_debug_info),
            rd(d.base, r_addr_cap),
            rd(d.base, r_bypass_start),
            rd(d.base, r_bypass_end),
            rd(d.base, r_pt_base),
            rd(d.base, r_misc),
            rd(d.base, r_illegal),
            rd(d.base, r_vio_addr),
        });
    }
    if (fdt.deviceByPath("/axi/iommuc@5b00")) |c| {
        if (c.base >= p.base and c.base < p.base + p.size)
            log.info("iommu: bcm2712 cache: ctrl={x:0>8}", .{rd(c.base, 0)});
    }
}
