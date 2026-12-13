//! The Raspberry Pi 5's IOMMUs (`brcm,bcm2712-iommu`): three small
//! translators in the BCM2712. Two are used here: `/axi/iommu@5280`,
//! which stands between RP1 (Ethernet, USB) and memory, and
//! `/axi/iommu@5200`, which the vendor tree puts in front of the display
//! controller (the HVS: the one node whose `iommus` names it). The
//! kernel owns them, as it owns the SMMU and VT-d: they are what
//! confines a device's DMA to its driver's grants, so no program may
//! map their registers (`platform.platformDeviceAllowed` refuses the
//! page).
//!
//! What is known of the registers comes from the vendor kernel's driver
//! (raspberrypi/linux, drivers/iommu/bcm2712-iommu.c): a two-level table
//! of 32-bit entries over 4 KiB pages, an address cap, and a "bypass"
//! range of addresses that are passed through untranslated — Linux
//! leaves the first 40 GB bypassed, which confines nothing.
//!
//! RP1's is switched on at boot with no bypass and an empty table:
//! every DMA from RP1 is refused until a page is granted. A grant is a
//! DMA allocation by a domain that holds one of RP1's devices
//! (`domain.mapDma`): the page goes into the table at its own physical
//! address, and the driver is told the address the device must use —
//! the physical address plus the PCIe link's inbound offset.
//!
//! The HVS's is left as the firmware left it (off: the HVS reads by
//! physical address, untranslated) until the display driver asks, with
//! the HVS's device capability and the firmware frame buffer's
//! (`dma_confine`): only then is its table built — the frame buffer
//! first, granted read-only for the rest of the boot, because the
//! firmware's display list names it and is scanned out every frame —
//! and translation switched on, in one write, with no bypass. From then
//! on every `dma_shm` buffer made for the HVS is granted (read-only: it
//! only reads) for as long as the buffer's frames exist, and nothing
//! else is reachable by it. A buffer made before the ask is never
//! granted, then or later: that is what the `hvsrefuse` trial's probe
//! points the HVS at to see a refusal (its proof that the HVS reads
//! through this IOMMU at all), with no surface of its own here. The
//! ask is the display driver's (the standing display, `hvsflip`, at
//! every Pi boot but a `display=firmware` one, since 2026-12-12; and
//! the `try=hvsiommu` and `try=hvsrefuse` trials), never the kernel's
//! own: the board's refusal probe showed this IOMMU is in the HVS's
//! path (PROVEN, 2026-12-12). The driver may switch it back off (its revert),
//! to the registers as they were found, said in the log.
//!
//! How this differs from the SMMU, and why:
//!  - The SMMU walks the holder's own page tables, so a device reaches
//!    its driver's whole address space. This one has its own table
//!    format and gets only the DMA grants: tighter.
//!  - There is one table for each instance (the hardware has no
//!    per-device tables). Two drivers of RP1 devices are not confined
//!    from each other's DMA pages, only from everything else.
//!  - Grants are identity-mapped (device page = physical page), so they
//!    must lie under 4 GiB, the table's reach. The identity is not a
//!    weakness — only granted pages have entries — and it means an
//!    address is the same page whether or not translation is in the
//!    path, which keeps the hardware proof of it harmless either way.
//!  - RP1's grants are dropped when their domain is destroyed, not when
//!    it hands its device on; the HVS's when the buffer's frames are
//!    freed (the compositor holds the buffers too), and the frame
//!    buffer's never.
//!  - The IOMMU raises no interrupt the tree describes: refusals are
//!    noticed by `poll` from the clock tick (every tick for the first
//!    seconds of boot, when the bootloader's devices and the first
//!    drivers' bring-up are what could be refused; once a second
//!    after), and at once when the display driver asks (`refused`),
//!    and logged with the grants nearest the refused address and whose
//!    they are, each instance's apart.
//!
//! The table is read by the IOMMU straight from memory, behind the
//! CPU's caches: every write to it is cleaned to memory before use.
//! The bookkeeping is bcmgrants.zig's (pure, host-tested).

const std = @import("std");
const dt = @import("shared").dt;
const lock = @import("../../lock.zig");
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const mmu = @import("mmu.zig");
const cpu = @import("cpu.zig");
const pmem = @import("../../pmem.zig");
const refusalrun = @import("refusalrun.zig");
const bg = @import("bcmgrants.zig");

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

const ctrl_cap_exceeded: u32 = 1 << 27;
const ctrl_cap_exceeded_abort: u32 = 1 << 26;
const ctrl_pt_invalid: u32 = 1 << 20;
const ctrl_pt_invalid_abort: u32 = 1 << 19;
const ctrl_pt_invalid_en: u32 = 1 << 16;
const ctrl_write_violation: u32 = 1 << 12;
const ctrl_write_violation_abort: u32 = 1 << 11;
const ctrl_tlb_clearing: u32 = 1 << 7;
const ctrl_stats_clear: u32 = 1 << 3;
const ctrl_tlb_clear: u32 = 1 << 2;
const ctrl_enable: u32 = 1 << 0;
/// The sticky "something was refused" flags.
const ctrl_refusals = ctrl_cap_exceeded | ctrl_pt_invalid | ctrl_write_violation;
/// Translating, every kind of violation aborted back to the device.
const ctrl_run = ctrl_cap_exceeded_abort | ctrl_pt_invalid_abort | ctrl_pt_invalid_en |
    ctrl_write_violation_abort | ctrl_enable;

const info_bypass: u32 = 1 << 29;
const misc_single_table: u32 = 1 << 31;
const enable_bit: u32 = 1 << 31;

/// Where RP1's peripherals appear to the CPU (the link's outbound
/// window: `ranges` of /axi/pcie@1000120000 and of its `rp1` child).
const rp1_window_base: u64 = 0x1f_0000_0000;
const rp1_window_size: u64 = 0x40_0000;
/// What a device behind the link adds to a physical address to reach
/// it (the link's inbound window: `dma-ranges` of the same node, PCI
/// 0x10_0000_0000 onto CPU 0).
const rp1_inbound_offset: u64 = 0x10_0000_0000;
const reach = bg.reach;

/// The registers as found, for the log and for switching back.
const Regs = struct {
    ctrl: u32 = 0,
    pt_base: u32 = 0,
    cap: u32 = 0,
    bypass_start: u32 = 0,
    bypass_end: u32 = 0,
    misc: u32 = 0,
    illegal: u32 = 0,
};

/// One IOMMU and its grants.
const Instance = struct {
    path: []const u8,
    /// What a refusal names as the device refused ("RP1", "the HVS").
    who: []const u8,
    lk: lock.SpinLock = .{},
    regs: u64 = 0,
    top_pa: u64 = 0,
    trap_pa: u64 = 0,
    /// Translating, bypass off.
    on: bool = false,
    /// Grants are made (the table exists), on or not.
    tabled: bool = false,
    found: Regs = .{},
    grants: bg.Table(128) = .{},
    /// DMA accesses refused since boot, as `poll` has noticed them, and
    /// the last one's address.
    refusals: u64 = 0,
    last_refused: u64 = 0,
    /// The run of refusals being counted (refusalrun.zig). Only `poll`
    /// touches it, under `lk`'s try or from one caller at a time.
    run: refusalrun.Run = .{},
    /// The page of the one device the tree puts behind it (the HVS's
    /// registers), for the instance switched on by ask; 0 for RP1's.
    master: u64 = 0,
};

var rp1: Instance = .{ .path = "/axi/iommu@5280", .who = "RP1" };
var hvs: Instance = .{ .path = "/axi/iommu@5200", .who = "the HVS" };
var cache_regs: u64 = 0;

/// RP1's translating, bypass off. False on every machine but the Pi 5.
pub var on = false;

const paths = [_][]const u8{ "/axi/iommu@5100", "/axi/iommu@5200", "/axi/iommu@5280" };

/// Find the IOMMUs in the tree; false on a machine that has none.
pub fn find(fdt: dt.Fdt) bool {
    const d = fdt.deviceByPath(rp1.path) orelse return false;
    if (!d.is("brcm,bcm2712-iommu")) return false;
    page = .{ .base = d.base & ~@as(u64, 0xfff), .size = 0x1000 };
    return true;
}

fn rd(base: u64, off: u64) u32 {
    return mem.physToPtr(*volatile u32, base + off).*;
}

fn readRegs(base: u64) Regs {
    return .{
        .ctrl = rd(base, r_ctrl),
        .pt_base = rd(base, r_pt_base),
        .cap = rd(base, r_addr_cap),
        .bypass_start = rd(base, r_bypass_start),
        .bypass_end = rd(base, r_bypass_end),
        .misc = rd(base, r_misc),
        .illegal = rd(base, r_illegal),
    };
}

/// Log each IOMMU's state as the bootloader left it, and what the tree
/// puts behind the HVS's.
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
        if (c.base >= p.base and c.base < p.base + p.size) {
            log.info("iommu: bcm2712 cache: ctrl={x:0>8}", .{rd(c.base, 0)});
            cache_regs = c.base;
        }
    }
    findHvs(fdt, p);
}

/// The HVS's IOMMU: the device the tree puts behind it, which must be
/// the HVS and nothing else. Anything else (another master, none, an
/// IOMMU this kernel does not know): it is never switched on, and the
/// display driver's ask is refused, said here once.
fn findHvs(fdt: dt.Fdt, p: dt.Reg) void {
    const d = fdt.deviceByPath(hvs.path) orelse return;
    if (d.base < p.base or d.base >= p.base + p.size or !d.is("brcm,bcm2712-iommu")) return;
    const ph = d.phandle orelse {
        log.info("iommu: bcm2712 {s}: no phandle in the tree, so no device is behind it; never switched on", .{hvs.path});
        return;
    };
    const first = fdt.iommuMaster(ph, 0) orelse {
        log.info("iommu: bcm2712 {s}: no device in the tree names it (iommus); never switched on", .{hvs.path});
        return;
    };
    if (fdt.iommuMaster(ph, 1)) |other| {
        log.warn("iommu: bcm2712 {s}: more than one device names it (the second at {x}); it is never switched on, since that would refuse a device no grant is made for", .{ hvs.path, other.base });
        return;
    }
    if (!first.is("brcm,bcm2712-hvs")) {
        log.warn("iommu: bcm2712 {s}: the device behind it, at {x}, is not the HVS; never switched on", .{ hvs.path, first.base });
        return;
    }
    hvs.master = first.base & ~@as(u64, 0xfff);
    hvs.regs = d.base;
    hvs.found = readRegs(d.base);
    log.info("iommu: bcm2712 {s}: in front of the HVS ({x}), the one device the tree names behind it; left as the firmware left it (control {x:0>8}{s}), and switched on only when the display driver asks (hvsflip, or its hvsiommu trial)", .{
        hvs.path, hvs.master, hvs.found.ctrl, if (hvs.found.ctrl & ctrl_enable == 0) ": not translating, the HVS's reads go to memory as addressed" else ": TRANSLATING as found",
    });
}

fn wr(base: u64, off: u64, v: u32) void {
    mem.physToPtr(*volatile u32, base + off).* = v;
}

/// Write what the CPU's caches hold of [pa, pa+len) out to memory,
/// where the IOMMU reads it.
fn clean(pa: u64, len: u64) void {
    var a = mem.physToVirt(pa) & ~@as(u64, 63);
    const end = mem.physToVirt(pa) + len;
    while (a < end) : (a += 64) {
        asm volatile ("dc cvac, %[a]"
            :
            : [a] "r" (a),
        );
    }
    asm volatile ("dsb ish");
}

/// Forget every cached translation: the shared cache, then this
/// IOMMU's own. Under `lk`, and only while it translates (the control
/// write that clears its cache switches it on).
fn flush(in: *Instance) void {
    if (!in.on) return;
    if (cache_regs != 0) {
        const c = mem.physToPtr(*volatile u32, cache_regs);
        c.* = 1 | 2; // enable | flush
        var i: u32 = 0;
        while (i < 100_000 and c.* & 4 != 0) : (i += 1) {}
    }
    wr(in.regs, r_ctrl, ctrl_run | ctrl_tlb_clear);
    var i: u32 = 0;
    while (i < 100_000 and rd(in.regs, r_ctrl) & ctrl_tlb_clearing != 0) : (i += 1) {}
}

/// The table's two pages of its own (the top level and the page a
/// refused access is sent to), once. Under `lk`.
fn table(in: *Instance) bool {
    if (in.tabled) return true;
    const top = pmem.allocZeroed() orelse return false;
    const trap = pmem.allocZeroed() orelse {
        pmem.free(top);
        return false;
    };
    clean(top, mem.page_size);
    clean(trap, mem.page_size);
    in.top_pa = top;
    in.trap_pa = trap;
    in.tabled = true;
    return true;
}

/// Program the instance: no bypass, the table, the trap page, the cap
/// at the table's reach; then translation on. Under `lk`, table made.
fn switchOn(in: *Instance) void {
    // Off, sticky flags and statistics cleared, translations forgotten.
    wr(in.regs, r_ctrl, ctrl_refusals | ctrl_stats_clear | ctrl_tlb_clear);
    // Two-level tables; addresses at or past the table's reach refused;
    // no bypass range at all.
    wr(in.regs, r_misc, rd(in.regs, r_misc) & ~misc_single_table);
    wr(in.regs, r_addr_cap, enable_bit + @as(u32, @intCast(reach >> 28)) - 1);
    wr(in.regs, r_bypass_start, 0);
    wr(in.regs, r_bypass_end, 0);
    wr(in.regs, r_pt_base, @intCast(in.top_pa >> 12));
    // Where a refused access is sent instead: a page nothing else uses.
    wr(in.regs, r_illegal, enable_bit + @as(u32, @intCast(in.trap_pa >> 12)));
    in.on = true;
    flush(in);
    wr(in.regs, r_ctrl, ctrl_run);
}

/// Whether the version is the one this kernel knows (the vendor
/// driver's: two-level tables, a bypass range).
fn known(base: u64) bool {
    const info = rd(base, r_debug_info);
    return info & 0xf >= 4 and info & info_bypass != 0;
}

/// Switch RP1's IOMMU on, bypass off, table empty. After `report`
/// (which maps the registers). A machine without it: nothing.
pub fn enable(fdt: dt.Fdt) void {
    const p = page orelse return;
    const d = fdt.deviceByPath(rp1.path) orelse return;
    if (d.base < p.base or d.base >= p.base + p.size) return;
    if (!known(d.base)) {
        log.warn("iommu: bcm2712: not the version this kernel knows (info {x:0>8}); left off, RP1's DMA is NOT confined", .{rd(d.base, r_debug_info)});
        return;
    }
    rp1.regs = d.base;
    rp1.found = readRegs(d.base);
    const saved = rp1.lk.lockIrqSave();
    const ok = table(&rp1);
    if (ok) switchOn(&rp1);
    rp1.lk.unlockRestore(saved);
    if (!ok) return;
    on = true;
    log.info("iommu: bcm2712 {s}: on, no bypass, empty table (ctrl {x:0>8}); RP1's DMA reaches only what is granted", .{ rp1.path, rd(rp1.regs, r_ctrl) });
}

/// Whether the device whose registers are at `pa` does its DMA through
/// RP1's IOMMU.
pub fn covers(pa: u64) bool {
    return on and pa >= rp1_window_base and pa < rp1_window_base + rp1_window_size;
}

/// The controller of the PCIe link RP1 is behind. Whoever drives it can
/// make RP1 a bus master, so on a machine that has this IOMMU it is
/// handed out only once the IOMMU is on: a Pi whose IOMMU could not be
/// switched on gets no RP1 at all, not an unconfined one.
const rp1_link_base: u64 = 0x10_0012_0000;
const rp1_link_size: u64 = 0x1_0000;
pub fn refusesLink(pa: u64, len: u64) bool {
    if (page == null or on) return false;
    return pa < rp1_link_base + rp1_link_size and rp1_link_base < pa + len;
}

/// Whether a grant may be made of [pa, +npages): within the table's reach.
pub fn reachable(pa: u64, npages: u64) bool {
    return bg.reachable(pa, npages);
}

/// Write a grant's entries. Under `lk`; false when a second-level page
/// could not be had (the entries written so far are taken back).
fn writeEntries(in: *Instance, g: *const bg.Grant) bool {
    const pa = g.pa;
    const npages = g.npages;
    const writeable = g.writeable;
    const top = mem.physToPtr([*]volatile u32, in.top_pa);
    var i: u64 = 0;
    while (i < npages) : (i += 1) {
        const pfn = (pa >> 12) + i;
        if (top[bg.topIndex(pfn)] == 0) {
            const l2 = pmem.allocZeroed() orelse {
                clearEntries(in, pa, i, g);
                return false;
            };
            clean(l2, mem.page_size);
            top[bg.topIndex(pfn)] = @as(u32, @intCast(l2 >> 12)) | bg.pte_valid;
            clean(in.top_pa + bg.topIndex(pfn) * 4, 4);
        }
        const l2_pa = @as(u64, top[bg.topIndex(pfn)] & 0x0fff_ffff) << 12;
        const e = mem.physToPtr([*]volatile u32, l2_pa);
        const old = e[bg.l2Index(pfn)];
        // A page another grant holds writeable stays writeable.
        e[bg.l2Index(pfn)] = bg.pte(pfn, writeable or old & bg.pte_writeable != 0);
        clean(l2_pa + bg.l2Index(pfn) * 4, 4);
    }
    return true;
}

/// Clear the entries of [pa, +npages), but for a page another live
/// grant than `g` still holds (rewritten as that one says). Under `lk`.
fn clearEntries(in: *Instance, pa: u64, npages: u64, g: *const bg.Grant) void {
    const top = mem.physToPtr([*]volatile u32, in.top_pa);
    var i: u64 = 0;
    while (i < npages) : (i += 1) {
        const pfn = (pa >> 12) + i;
        if (top[bg.topIndex(pfn)] == 0) continue;
        const l2_pa = @as(u64, top[bg.topIndex(pfn)] & 0x0fff_ffff) << 12;
        const still = in.grants.stillHeld(pfn, g);
        mem.physToPtr([*]volatile u32, l2_pa)[bg.l2Index(pfn)] = if (still) |w| bg.pte(pfn, w) else 0;
        clean(l2_pa + bg.l2Index(pfn) * 4, 4);
    }
}

/// A grant on `in`: recorded, its entries written, the IOMMU's cache
/// forgotten. Under `lk`.
fn grantLocked(in: *Instance, key: usize, holder: bg.Holder, pa: u64, npages: u64, writeable: bool) bool {
    if (!in.tabled or !bg.reachable(pa, npages)) return false;
    const g = in.grants.add(key, holder, pa, npages, writeable) orelse return false;
    if (!writeEntries(in, g)) {
        in.grants.drop(g);
        return false;
    }
    flush(in);
    return true;
}

/// Take back every grant made for `key`. Under `lk`.
fn releaseLocked(in: *Instance, key: usize) bool {
    var any = false;
    while (in.grants.nextOf(key)) |g| {
        const pa = g.pa;
        const n = g.npages;
        clearEntries(in, pa, n, g);
        in.grants.drop(g);
        any = true;
    }
    if (any) flush(in);
    return any;
}

pub const Holder = bg.Holder;

/// Grant RP1's devices the pages at `pa`, on behalf of `who`. Returns
/// the address a device uses for the first, or null (not reachable, no
/// room to record it, no memory for a table page).
pub fn map(who: *anyopaque, holder: Holder, pa: u64, npages: u64) ?u64 {
    if (!on) return null;
    const saved = rp1.lk.lockIrqSave();
    defer rp1.lk.unlockRestore(saved);
    if (!grantLocked(&rp1, @intFromPtr(who), holder, pa, npages, true)) return null;
    // The pages themselves: the kernel has just zeroed them through the
    // cache, and the device reads and writes memory behind it. Cleaned
    // now, so that no zero still in the cache lands on top of what the
    // device writes later.
    clean(pa, npages * mem.page_size);
    return rp1_inbound_offset + pa;
}

/// Take back one grant (its allocation failed further on).
pub fn unmap(pa: u64, npages: u64) void {
    const saved = rp1.lk.lockIrqSave();
    defer rp1.lk.unlockRestore(saved);
    const g = rp1.grants.exact(pa, npages) orelse return;
    clearEntries(&rp1, pa, npages, g);
    rp1.grants.drop(g);
    flush(&rp1);
}

/// Take back every grant made for `who` (its domain is being
/// destroyed), before its pages are freed.
pub fn release(who: *anyopaque) void {
    if (!on) return;
    const saved = rp1.lk.lockIrqSave();
    defer rp1.lk.unlockRestore(saved);
    _ = releaseLocked(&rp1, @intFromPtr(who));
}

// ------------------------------------------------------- the HVS's

/// Whether the device whose registers are at `pa` is the one behind the
/// HVS's IOMMU (the instance switched on by ask).
fn hvsDevice(pa: u64) bool {
    return hvs.master != 0 and pa & ~@as(u64, 0xfff) == hvs.master;
}

/// Whether `dma_shm` buffers for the device at `pa` are granted on its
/// IOMMU: the HVS, once its driver has asked for confinement on this
/// boot (whether or not it has since switched it back off: the table is
/// kept true either way).
pub fn shmGranted(pa: u64) bool {
    return hvsDevice(pa) and @atomicLoad(bool, &hvs.tabled, .acquire);
}

/// Grant a `dma_shm` buffer of the device at `dev_pa` (read-only: the
/// HVS only reads), keyed by the buffer, until `shmRelease`. Said in
/// the log, outside the lock. False: not granted (out of reach, no
/// room, no memory), and the buffer must not be handed out.
pub fn shmGrant(dev_pa: u64, key: usize, holder: Holder, pa: u64, npages: u64) bool {
    if (!hvsDevice(dev_pa)) return false;
    const saved = hvs.lk.lockIrqSave();
    const ok = grantLocked(&hvs, key, holder, pa, npages, false);
    const live = hvs.grants.live();
    const now_on = hvs.on;
    hvs.lk.unlockRestore(saved);
    if (ok) {
        log.info("iommu: bcm2712 {s}: granted {x}+{d} read-only to the HVS: a dma_shm buffer of {s} (domain {d}), until its frames are freed; {d} grants live, translation {s}", .{ hvs.path, pa, npages * mem.page_size, holder.name, holder.id, live, if (now_on) "on" else "off" });
    } else {
        log.warn("iommu: bcm2712 {s}: could NOT grant {x}+{d} to the HVS for {s} (out of the table's reach under 4 GiB, no room for a grant, or no memory for a table page); the buffer is refused", .{ hvs.path, pa, npages * mem.page_size, holder.name });
    }
    return ok;
}

/// A granted buffer's frames are being freed: its grant goes first.
pub fn shmRelease(key: usize, pa: u64, npages: u64) void {
    const saved = hvs.lk.lockIrqSave();
    const any = releaseLocked(&hvs, key);
    const live = hvs.grants.live();
    hvs.lk.unlockRestore(saved);
    if (any) log.info("iommu: bcm2712 {s}: grant {x}+{d} taken back (the buffer's last holder let it go); {d} grants live", .{ hvs.path, pa, npages * mem.page_size, live });
}

pub const ConfineError = error{ NotBehind, Unknown, NoMemory, Unreachable };
pub const Confined = struct { ctrl: u32, already: bool };

/// The display driver's ask: confine the HVS. `fb` is the firmware's
/// frame buffer (the `framebuffer` device's range), granted read-only
/// for the rest of the boot before translation goes on, because the
/// firmware's list is scanned out of it every frame. `want` false:
/// switch back off, to the registers as they were found. Every step
/// said.
pub fn confine(dev_pa: u64, fb_pa: u64, fb_len: u64, want: bool) ConfineError!Confined {
    if (!hvsDevice(dev_pa)) return error.NotBehind;
    if (!want) return unconfine();
    if (!known(hvs.regs)) {
        log.warn("iommu: bcm2712 {s}: not the version this kernel knows (info {x:0>8}); NOT switched on, the HVS's reads are not confined", .{ hvs.path, rd(hvs.regs, r_debug_info) });
        return error.Unknown;
    }
    const fb_pages = (fb_len + mem.page_size - 1) / mem.page_size;
    if (!bg.reachable(fb_pa, fb_pages)) {
        log.warn("iommu: bcm2712 {s}: the firmware's frame buffer {x}+{d} is out of the table's reach (under 4 GiB); NOT switched on", .{ hvs.path, fb_pa, fb_len });
        return error.Unreachable;
    }
    const before = readRegs(hvs.regs);
    var saved = hvs.lk.lockIrqSave();
    if (hvs.on) {
        hvs.lk.unlockRestore(saved);
        return .{ .ctrl = rd(hvs.regs, r_ctrl), .already = true };
    }
    const lasting = @intFromPtr(&hvs);
    var fresh = false;
    const ok = table(&hvs) and (hvs.grants.nextOf(lasting) != null or blk: {
        fresh = true;
        break :blk grantLocked(&hvs, lasting, .{ .name = "firmware frame buffer", .id = 0 }, fb_pa, fb_pages, false);
    });
    hvs.lk.unlockRestore(saved);
    if (!ok) {
        log.warn("iommu: bcm2712 {s}: no memory for the table or the frame buffer's grant; NOT switched on", .{hvs.path});
        return error.NoMemory;
    }
    log.info("iommu: bcm2712 {s}: before: ctrl={x:0>8} cap={x:0>8} bypass={x:0>8}..{x:0>8} table={x:0>8} misc={x:0>8} illegal={x:0>8}", .{ hvs.path, before.ctrl, before.cap, before.bypass_start, before.bypass_end, before.pt_base, before.misc, before.illegal });
    log.info("iommu: bcm2712 {s}: granted {x}+{d} read-only to the HVS: the firmware's frame buffer (the framebuffer device), for the rest of the boot, since the firmware's display list names it{s}", .{ hvs.path, fb_pa, fb_pages * mem.page_size, if (fresh) "" else " (granted at an earlier ask)" });
    saved = hvs.lk.lockIrqSave();
    switchOn(&hvs);
    const live = hvs.grants.live();
    hvs.lk.unlockRestore(saved);
    const after = readRegs(hvs.regs);
    log.info("iommu: bcm2712 {s}: after: ctrl={x:0>8} cap={x:0>8} bypass={x:0>8}..{x:0>8} table={x:0>8} misc={x:0>8} illegal={x:0>8}", .{ hvs.path, after.ctrl, after.cap, after.bypass_start, after.bypass_end, after.pt_base, after.misc, after.illegal });
    log.info("iommu: bcm2712 {s}: on, no bypass, {d} grant(s) (ctrl {x:0>8}); the HVS's reads reach only what is granted", .{ hvs.path, live, after.ctrl });
    return .{ .ctrl = after.ctrl, .already = false };
}

/// Back to the registers as found (the display driver's revert). The
/// grants are kept, and the table kept true, should it ask again.
fn unconfine() ConfineError!Confined {
    const saved = hvs.lk.lockIrqSave();
    const was = hvs.on;
    if (was) {
        const f = hvs.found;
        // Translation off first, then the rest as it was.
        wr(hvs.regs, r_ctrl, f.ctrl & ~ctrl_refusals);
        wr(hvs.regs, r_misc, f.misc);
        wr(hvs.regs, r_addr_cap, f.cap);
        wr(hvs.regs, r_bypass_start, f.bypass_start);
        wr(hvs.regs, r_bypass_end, f.bypass_end);
        wr(hvs.regs, r_pt_base, f.pt_base);
        wr(hvs.regs, r_illegal, f.illegal);
        hvs.on = false;
    }
    hvs.lk.unlockRestore(saved);
    const now = readRegs(hvs.regs);
    if (was) {
        log.warn("iommu: bcm2712 {s}: switched OFF at the display driver's ask, back as the firmware left it: ctrl={x:0>8} cap={x:0>8} bypass={x:0>8}..{x:0>8} table={x:0>8}; the HVS's reads are not confined from here on", .{ hvs.path, now.ctrl, now.cap, now.bypass_start, now.bypass_end, now.pt_base });
    }
    return .{ .ctrl = now.ctrl, .already = !was };
}

pub const Refused = struct { count: u64, last: u64, on: bool };

/// The HVS's refusals since boot, looked for now (the display driver's
/// watch asks every tenth of a second).
pub fn refused(dev_pa: u64) ?Refused {
    if (!hvsDevice(dev_pa)) return null;
    pollOne(&hvs);
    return .{ .count = @atomicLoad(u64, &hvs.refusals, .monotonic), .last = @atomicLoad(u64, &hvs.last_refused, .monotonic), .on = @atomicLoad(bool, &hvs.on, .monotonic) };
}

// ------------------------------------------------------- refusals

fn uptimeMs() u64 {
    const hz = cpu.cycleHz();
    return if (hz < 1000) 0 else cpu.cycles() / (hz / 1000);
}

/// Notice and log refused accesses on every instance that translates.
/// From the clock tick: every tick in the first seconds of boot, once a
/// second after (`timer.zig`).
pub fn poll() void {
    pollOne(&rp1);
    pollOne(&hvs);
}

/// One instance. The refusal flags are sticky, so a look covers every
/// refusal since the last; the address register holds one of them.
///
/// The first refusal of a run (the same violation register and flags)
/// is reported in full; the repeats are counted, and the run is
/// summarised in one line when another kind of refusal comes or a
/// second passes without one (`refusalrun`). On the board (2026-12-11)
/// the bootloader's USB controller, left running, was refused every
/// 45 ms for two seconds: 92 identical lines before this.
///
/// What the hardware says of a refusal, as far as the vendor driver
/// (bcm2712-iommu.c) names it: the flags in the control register (no
/// valid entry for the page; past the address cap; a write to a page
/// whose entry is not writeable) and the violation address register.
/// It does not say whether a refused access to an unmapped page was a
/// read or a write: every RP1 grant is writeable, so "write refused"
/// never appears for a granted RP1 page, and "no grant" covers both;
/// every HVS grant is read-only, so a write by the HVS to one is said
/// as "write refused".
fn pollOne(in: *Instance) void {
    if (!@atomicLoad(bool, &in.on, .acquire)) return;
    if (!in.lk.tryLock()) return;
    const c = rd(in.regs, r_ctrl);
    if (c & ctrl_refusals == 0) {
        const s = in.run.quiet(uptimeMs());
        in.lk.unlock();
        if (s) |x| sayRun(in, x, "none since");
        return;
    }
    const vio = rd(in.regs, r_vio_addr);
    wr(in.regs, r_ctrl, ctrl_run | (c & ctrl_refusals));
    // The violation register is not documented. Read on the board
    // (2026-12-01): a refused access to 0x05393000 left 0x0029c980 in
    // it, the address shifted right by five. The raw value is logged
    // beside the guess.
    const addr = @as(u64, vio) << 5;
    const near = in.grants.nearest(addr);
    const granted = in.grants.made;
    in.refusals += 1;
    in.last_refused = addr;
    const n = in.refusals;
    const step = in.run.refused(.{ .vio = vio, .flags = c & ctrl_refusals }, uptimeMs());
    in.lk.unlock();
    // No logging under `lk`: everything is copied out first.
    if (step.summary) |s| sayRun(in, s, "then another address");
    if (!step.full) return;
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    const tag: []const u8 = if (in == &rp1) "" else in.path;
    log.warn("iommu: bcm2712{s}{s}: refused DMA from {s} ({s}{s}{s} ); near address {x} (violation register {x:0>8}, control {x:0>8}); refusal {d}", .{
        if (tag.len != 0) " " else "",
        tag,
        in.who,
        if (c & ctrl_pt_invalid != 0) " no grant for the address;" else "",
        if (c & ctrl_cap_exceeded != 0) " address past the table's reach;" else "",
        if (c & ctrl_write_violation != 0) " write refused;" else "",
        addr,
        vio,
        c,
        n,
    });
    if (granted == 0) {
        log.warn("iommu: bcm2712{s}{s}: refusal {d}: no grant had been made yet, so it came from before any driver's DMA memory existed (a device as the bootloader left it); repeats of it are counted, not logged", .{ if (tag.len != 0) " " else "", tag, n });
    } else if (near.inside) |g| {
        if (c & ctrl_write_violation != 0 and !g.writeable) {
            log.warn("iommu: bcm2712{s}{s}: refusal {d}: the address is inside a read-only grant, {s}: {s} wrote to it", .{ if (tag.len != 0) " " else "", tag, n, bg.grantText(&b1, g), in.who });
        } else log.warn("iommu: bcm2712{s}{s}: refusal {d}: the address is INSIDE a grant, {s} (its entry is missing: the kernel's bug)", .{ if (tag.len != 0) " " else "", tag, n, bg.grantText(&b1, g) });
    } else {
        const gap_below: u64 = if (near.below) |g| addr - g.end() else 0;
        const gap_above: u64 = if (near.above) |g| g.pa - addr else 0;
        log.warn("iommu: bcm2712{s}{s}: refusal {d}: {d} grants live, {d} made since boot; nearest below: {s}, ending {x} before it; nearest above: {s}, starting {x} after it", .{
            if (tag.len != 0) " " else "", tag, n, near.live, granted, bg.grantText(&b1, near.below), gap_below, bg.grantText(&b2, near.above), gap_above,
        });
    }
}

/// One line for a run of identical refusals, its first reported whole.
fn sayRun(in: *Instance, s: refusalrun.Summary, how: []const u8) void {
    const tag: []const u8 = if (in == &rp1) "" else in.path;
    log.warn("iommu: bcm2712{s}{s}: {d} refusals near address {x} (violation register {x:0>8}) between +{d}.{d:0>3} and +{d}.{d:0>3}, {s}; the first was reported in full, the rest counted", .{
        if (tag.len != 0) " " else "",
        tag,
        s.count,
        @as(u64, s.key.vio) << 5,
        s.key.vio,
        s.first_ms / 1000,
        s.first_ms % 1000,
        s.last_ms / 1000,
        s.last_ms % 1000,
        how,
    });
}
