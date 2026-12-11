//! The Raspberry Pi 5's IOMMUs (`brcm,bcm2712-iommu`): three small
//! translators in the BCM2712, one of which (`/axi/iommu@5280`) stands
//! between the RP1 — Ethernet, USB — and memory. The kernel owns them,
//! as it owns the SMMU and VT-d: they are what confines a device's DMA
//! to its driver's grants, so no program may map their registers
//! (`platform.platformDeviceAllowed` refuses the page).
//!
//! What is known of the registers comes from the vendor kernel's driver
//! (raspberrypi/linux, drivers/iommu/bcm2712-iommu.c): a two-level table
//! of 32-bit entries over 4 KiB pages, an address cap, and a "bypass"
//! range of addresses that are passed through untranslated — Linux
//! leaves the first 40 GB bypassed, which confines nothing.
//!
//! Here RP1's IOMMU is switched on with no bypass and an empty table:
//! every DMA from RP1 is refused until a page is granted. A grant is a
//! DMA allocation by a domain that holds one of RP1's devices
//! (`domain.mapDma`): the page goes into the table at its own physical
//! address, and the driver is told the address the device must use —
//! the physical address plus the PCIe link's inbound offset.
//!
//! How this differs from the SMMU, and why:
//!  - The SMMU walks the holder's own page tables, so a device reaches
//!    its driver's whole address space. This one has its own table
//!    format and gets only the DMA grants: tighter.
//!  - There is one table for everything behind RP1 (the hardware has no
//!    per-device tables). Two drivers of RP1 devices are not confined
//!    from each other's DMA pages, only from everything else.
//!  - Grants are identity-mapped (device page = physical page), so they
//!    must lie under 4 GiB, the table's reach. The identity is not a
//!    weakness — only granted pages have entries — and it means an
//!    address is the same page whether or not translation is in the
//!    path, which keeps the hardware proof of it harmless either way.
//!  - A grant is dropped when its domain is destroyed, not when it
//!    hands its device on.
//!  - The IOMMU raises no interrupt the tree describes: refusals are
//!    noticed by `poll` from the clock tick (every tick for the first
//!    seconds of boot, when the bootloader's devices and the first
//!    drivers' bring-up are what could be refused; once a second
//!    after) and logged with the grants nearest the refused address
//!    and whose they are.
//!
//! The table is read by the IOMMU straight from memory, behind the
//! CPU's caches: every write to it is cleaned to memory before use.
//! NOT YET PROVEN ON THE BOARD: that this IOMMU is in the path of the
//! Ethernet controller's DMA at all (the vendor tree attaches it only
//! to RP1's camera and display blocks).

const std = @import("std");
const dt = @import("shared").dt;
const lock = @import("../../lock.zig");
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const mmu = @import("mmu.zig");
const cpu = @import("cpu.zig");
const pmem = @import("../../pmem.zig");
const refusalrun = @import("refusalrun.zig");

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

const r_shoot_down = 0x18;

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
const pte_valid: u32 = 1 << 28;
const pte_writeable: u32 = 1 << 29;

/// RP1's IOMMU and the PCIe link it stands behind.
const rp1_path = "/axi/iommu@5280";
/// Where RP1's peripherals appear to the CPU (the link's outbound
/// window: `ranges` of /axi/pcie@1000120000 and of its `rp1` child).
const rp1_window_base: u64 = 0x1f_0000_0000;
const rp1_window_size: u64 = 0x40_0000;
/// What a device behind the link adds to a physical address to reach
/// it (the link's inbound window: `dma-ranges` of the same node, PCI
/// 0x10_0000_0000 onto CPU 0).
const rp1_inbound_offset: u64 = 0x10_0000_0000;
/// The table's reach: one top-level page of 1024 entries, 4 MiB each.
const reach: u64 = 4 << 30;

var lk: lock.SpinLock = .{};
var regs: u64 = 0;
var cache_regs: u64 = 0;
var top_pa: u64 = 0;
/// Translating, bypass off. False on every machine but the Pi 5.
pub var on = false;
/// DMA accesses refused since boot, as `poll` has noticed them.
pub var refusals: u64 = 0;
/// Grants made since boot (taken back or not): a refusal noticed while
/// it is 0 came from before any driver's DMA memory existed.
var n_granted: u64 = 0;

/// A grant, with its holder's name and domain number copied in (for a
/// refusal's report, which is made from the clock tick and must not
/// reach into a domain that may be going away).
const Grant = struct {
    who: ?*anyopaque = null,
    pa: u64 = 0,
    npages: u64 = 0,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    id: u32 = 0,

    fn holder(g: *const Grant) []const u8 {
        return g.name[0..g.name_len];
    }
};
/// Who a grant is made for, as a refusal's report names them.
pub const Holder = struct { name: []const u8, id: u32 };
var grants: [128]Grant = @splat(.{});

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

fn wr(off: u64, v: u32) void {
    mem.physToPtr(*volatile u32, regs + off).* = v;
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
/// IOMMU's own. Under `lk`.
fn flush() void {
    if (cache_regs != 0) {
        const c = mem.physToPtr(*volatile u32, cache_regs);
        c.* = 1 | 2; // enable | flush
        var i: u32 = 0;
        while (i < 100_000 and c.* & 4 != 0) : (i += 1) {}
    }
    wr(r_ctrl, ctrl_run | ctrl_tlb_clear);
    var i: u32 = 0;
    while (i < 100_000 and rd(regs, r_ctrl) & ctrl_tlb_clearing != 0) : (i += 1) {}
}

/// Switch RP1's IOMMU on, bypass off, table empty. After `report`
/// (which maps the registers). A machine without it: nothing.
pub fn enable(fdt: dt.Fdt) void {
    const p = page orelse return;
    const d = fdt.deviceByPath(rp1_path) orelse return;
    if (d.base < p.base or d.base >= p.base + p.size) return;
    const info = rd(d.base, r_debug_info);
    if (info & 0xf < 4 or info & info_bypass == 0) {
        log.warn("iommu: bcm2712: not the version this kernel knows (info {x:0>8}); left off, RP1's DMA is NOT confined", .{info});
        return;
    }
    const top = pmem.allocZeroed() orelse return;
    const trap = pmem.allocZeroed() orelse return;
    clean(top, mem.page_size);
    clean(trap, mem.page_size);
    regs = d.base;
    top_pa = top;
    if (fdt.deviceByPath("/axi/iommuc@5b00")) |c| {
        if (c.base >= p.base and c.base < p.base + p.size) cache_regs = c.base;
    }
    // Off, sticky flags and statistics cleared, translations forgotten.
    wr(r_ctrl, ctrl_refusals | ctrl_stats_clear | ctrl_tlb_clear);
    // Two-level tables; addresses at or past the table's reach refused;
    // no bypass range at all.
    wr(r_misc, rd(regs, r_misc) & ~misc_single_table);
    wr(r_addr_cap, enable_bit + @as(u32, @intCast(reach >> 28)) - 1);
    wr(r_bypass_start, 0);
    wr(r_bypass_end, 0);
    wr(r_pt_base, @intCast(top >> 12));
    // Where a refused access is sent instead: a page nothing else uses.
    wr(r_illegal, enable_bit + @as(u32, @intCast(trap >> 12)));
    flush();
    wr(r_ctrl, ctrl_run);
    on = true;
    log.info("iommu: bcm2712 {s}: on, no bypass, empty table (ctrl {x:0>8}); RP1's DMA reaches only what is granted", .{ rp1_path, rd(regs, r_ctrl) });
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
    return pa + npages * mem.page_size <= reach;
}

/// Grant RP1's devices the pages at `pa`, on behalf of `who`. Returns
/// the address a device uses for the first, or null (not reachable, no
/// room to record it, no memory for a table page).
pub fn map(who: *anyopaque, holder: Holder, pa: u64, npages: u64) ?u64 {
    if (!on or !reachable(pa, npages)) return null;
    const saved = lk.lockIrqSave();
    defer lk.unlockRestore(saved);
    const g = for (&grants) |*g| {
        if (g.who == null) break g;
    } else return null;
    const top = mem.physToPtr([*]volatile u32, top_pa);
    var i: u64 = 0;
    while (i < npages) : (i += 1) {
        const pfn = (pa >> 12) + i;
        if (top[pfn >> 10] == 0) {
            const l2 = pmem.allocZeroed() orelse {
                unmapLocked(pa, i);
                return null;
            };
            clean(l2, mem.page_size);
            top[pfn >> 10] = @as(u32, @intCast(l2 >> 12)) | pte_valid;
            clean(top_pa + (pfn >> 10) * 4, 4);
        }
        const l2_pa = @as(u64, top[pfn >> 10] & 0x0fff_ffff) << 12;
        mem.physToPtr([*]volatile u32, l2_pa)[pfn & 1023] = @as(u32, @intCast(pfn)) | pte_valid | pte_writeable;
        clean(l2_pa + (pfn & 1023) * 4, 4);
    }
    flush();
    // The pages themselves: the kernel has just zeroed them through the
    // cache, and the device reads and writes memory behind it. Cleaned
    // now, so that no zero still in the cache lands on top of what the
    // device writes later.
    clean(pa, npages * mem.page_size);
    g.* = .{ .who = who, .pa = pa, .npages = npages, .id = holder.id };
    g.name_len = @intCast(@min(holder.name.len, g.name.len));
    @memcpy(g.name[0..g.name_len], holder.name[0..g.name_len]);
    n_granted +%= 1;
    return rp1_inbound_offset + pa;
}

fn unmapLocked(pa: u64, npages: u64) void {
    const top = mem.physToPtr([*]volatile u32, top_pa);
    var i: u64 = 0;
    while (i < npages) : (i += 1) {
        const pfn = (pa >> 12) + i;
        if (top[pfn >> 10] == 0) continue;
        const l2_pa = @as(u64, top[pfn >> 10] & 0x0fff_ffff) << 12;
        mem.physToPtr([*]volatile u32, l2_pa)[pfn & 1023] = 0;
        clean(l2_pa + (pfn & 1023) * 4, 4);
    }
}

/// Take back one grant (its allocation failed further on).
pub fn unmap(pa: u64, npages: u64) void {
    const saved = lk.lockIrqSave();
    defer lk.unlockRestore(saved);
    for (&grants) |*g| {
        if (g.who != null and g.pa == pa and g.npages == npages) g.* = .{};
    }
    unmapLocked(pa, npages);
    flush();
}

/// Take back every grant made for `who` (its domain is being
/// destroyed), before its pages are freed.
pub fn release(who: *anyopaque) void {
    if (!on) return;
    const saved = lk.lockIrqSave();
    defer lk.unlockRestore(saved);
    var any = false;
    for (&grants) |*g| {
        if (g.who != who) continue;
        unmapLocked(g.pa, g.npages);
        g.* = .{};
        any = true;
    }
    if (any) flush();
}

/// The grants on either side of a refused address, and one holding it
/// (which would be this file's bug: a granted page with no entry).
const Near = struct { below: ?Grant = null, above: ?Grant = null, inside: ?Grant = null, live: u32 = 0 };

fn nearest(addr: u64) Near {
    var n: Near = .{};
    for (&grants) |*g| {
        if (g.who == null) continue;
        n.live += 1;
        const end = g.pa + g.npages * mem.page_size;
        if (addr >= g.pa and addr < end) {
            n.inside = g.*;
        } else if (end <= addr) {
            if (n.below == null or end > n.below.?.pa + n.below.?.npages * mem.page_size) n.below = g.*;
        } else if (n.above == null or g.pa < n.above.?.pa) {
            n.above = g.*;
        }
    }
    return n;
}

/// "3ba34000+4096 (xhci, domain 23)": one grant, for a report line.
fn grantText(buf: []u8, g: ?Grant) []const u8 {
    const v = g orelse return "none";
    return std.fmt.bufPrint(buf, "{x}+{d} ({s}, domain {d})", .{ v.pa, v.npages * mem.page_size, v.holder(), v.id }) catch "?";
}

/// The run of refusals being counted (refusalrun.zig). Only `poll`
/// touches it, and only core 0's tick calls `poll`.
var run: refusalrun.Run = .{};

fn uptimeMs() u64 {
    const hz = cpu.cycleHz();
    return if (hz < 1000) 0 else cpu.cycles() / (hz / 1000);
}

/// Notice and log a refused access. From the clock tick: every tick in
/// the first seconds of boot, once a second after (`timer.zig`). The
/// refusal flags are sticky, so a look covers every refusal since the
/// last; the address register holds one of them.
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
/// read or a write: every grant here is writeable, so "write refused"
/// never appears for a granted page, and "no grant" covers both.
pub fn poll() void {
    if (!on) return;
    if (!lk.tryLock()) return;
    const c = rd(regs, r_ctrl);
    if (c & ctrl_refusals == 0) {
        lk.unlock();
        if (run.quiet(uptimeMs())) |s| sayRun(s, "none since");
        return;
    }
    const vio = rd(regs, r_vio_addr);
    wr(r_ctrl, ctrl_run | (c & ctrl_refusals));
    // The violation register is not documented. Read on the board
    // (2026-12-01): a refused access to 0x05393000 left 0x0029c980 in
    // it, the address shifted right by five. The raw value is logged
    // beside the guess.
    const addr = @as(u64, vio) << 5;
    const near = nearest(addr);
    const granted = n_granted;
    lk.unlock();
    // No logging under `lk`: everything is copied out first.
    refusals += 1;
    const step = run.refused(.{ .vio = vio, .flags = c & ctrl_refusals }, uptimeMs());
    if (step.summary) |s| sayRun(s, "then another address");
    if (!step.full) return;
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    log.warn("iommu: bcm2712: refused DMA from RP1 ({s}{s}{s} ); near address {x} (violation register {x:0>8}, control {x:0>8}); refusal {d}", .{
        if (c & ctrl_pt_invalid != 0) " no grant for the address;" else "",
        if (c & ctrl_cap_exceeded != 0) " address past the table's reach;" else "",
        if (c & ctrl_write_violation != 0) " write refused;" else "",
        addr,
        vio,
        c,
        refusals,
    });
    if (granted == 0) {
        log.warn("iommu: bcm2712: refusal {d}: no grant had been made yet, so it came from before any driver's DMA memory existed (a device as the bootloader left it); repeats of it are counted, not logged", .{refusals});
    } else if (near.inside) |g| {
        log.warn("iommu: bcm2712: refusal {d}: the address is INSIDE a grant, {s} (its entry is missing: the kernel's bug)", .{ refusals, grantText(&b1, g) });
    } else {
        const gap_below: u64 = if (near.below) |g| addr - (g.pa + g.npages * mem.page_size) else 0;
        const gap_above: u64 = if (near.above) |g| g.pa - addr else 0;
        log.warn("iommu: bcm2712: refusal {d}: {d} grants live, {d} made since boot; nearest below: {s}, ending {x} before it; nearest above: {s}, starting {x} after it", .{
            refusals, near.live, granted, grantText(&b1, near.below), gap_below, grantText(&b2, near.above), gap_above,
        });
    }
}

/// One line for a run of identical refusals, its first reported whole.
fn sayRun(s: refusalrun.Summary, how: []const u8) void {
    log.warn("iommu: bcm2712: {d} refusals near address {x} (violation register {x:0>8}) between +{d}.{d:0>3} and +{d}.{d:0>3}, {s}; the first was reported in full, the rest counted", .{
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
