//! The interrupt controller, as the devicetree names it: a GICv3
//! (distributor + per-core redistributors, the CPU interface in ICC
//! system registers — QEMU virt, with an ITS beside it) or a GICv2
//! (distributor + a memory-mapped CPU interface — the Raspberry Pi 5's
//! GIC-400, and QEMU virt under `gic-version=2`). One driver, chosen at
//! boot: the two share the distributor's enable/pending/config layout and
//! differ in how a core is brought in, how an SPI is routed, how an SGI
//! is sent, and how an interrupt is taken and retired.
//!
//! v3: group 1 only; redistributors linear by core index with a 0x20000
//! stride (as on virt). v2: one group as the non-secure world sees it,
//! every line at priority 0xa0 under a 0xf0 mask — the values Linux uses,
//! which hold whether or not firmware kept the secure half for itself.

const cpuinfo = @import("cpu.zig");
const dt = @import("../../dt.zig");
const its = @import("its.zig");
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const mmu = @import("mmu.zig");
const sched = @import("../../sched.zig");

/// A GICv2: no system-register CPU interface, no ITS, no ICH registers
/// for a guest's virtual interface.
pub var v2 = false;

var gicd_base: u64 = 0;
/// v3: the redistributors.
var gicr_base: u64 = 0;
/// v2: the CPU interface.
var gicc_base: u64 = 0;
const gicr_stride: u64 = 0x2_0000;

const gicd_ctlr_are_ns: u32 = 1 << 4;
const gicd_ctlr_enable_g1ns: u32 = 1 << 1;
const gicr_waker_processor_sleep: u32 = 1 << 1;
const gicr_waker_children_asleep: u32 = 1 << 2;

// v2 CPU interface registers.
const gicc_ctlr = 0x00;
const gicc_pmr = 0x04;
const gicc_bpr = 0x08;
const gicc_iar = 0x0c;
const gicc_eoir = 0x10;

const v2_priority: u32 = 0xa0a0_a0a0;
const v2_priority_mask: u32 = 0xf0;

pub const spurious_intid: u32 = 1023;

/// v2: what each core's last acknowledge read, whole — the end of
/// interrupt must hand an SGI's source-core field back with its id.
/// Interrupts do not nest, so one word per core.
var v2_taken: [sched.max_cpus]u32 = @splat(spurious_intid);

/// v2: each core's CPU-interface bit — what an SPI's target byte and an
/// SGI's target list name it by. Read back from the controller (a core's
/// view of ITARGETSR0 is its own bit), not assumed to be the core index.
var v2_target: [sched.max_cpus]u8 = @splat(0);

fn gicd(offset: u64) *volatile u32 {
    return mem.physToPtr(*volatile u32, gicd_base + offset);
}

fn gicc(offset: u64) *volatile u32 {
    return mem.physToPtr(*volatile u32, gicc_base + offset);
}

fn gicrRd(cpu: u32, offset: u64) *volatile u32 {
    return mem.physToPtr(*volatile u32, gicr_base + cpu * gicr_stride + offset);
}

pub fn redistributorBase(cpu: u32) u64 {
    return gicr_base + cpu * gicr_stride;
}

fn gicrSgi(cpu: u32, offset: u64) *volatile u32 {
    return mem.physToPtr(*volatile u32, gicr_base + cpu * gicr_stride + 0x1_0000 + offset);
}

/// Adopt the controller the tree describes and map its windows. Before
/// anything configures a line — the IOMMU does, ahead of the
/// distributor's own init. Once.
pub fn adopt(info: dt.Gic) void {
    if (gicd_base != 0) return;
    v2 = info.version == .v2;
    gicd_base = info.dist.base;
    mmu.mapDeviceLive(gicd_base, 0x1_0000) catch @panic("gic: cannot map the distributor");
    if (v2) {
        gicc_base = info.cpu.base;
        mmu.mapDeviceLive(gicc_base, 0x2000) catch @panic("gic: cannot map the CPU interface");
    } else {
        gicr_base = info.cpu.base;
        mmu.mapDeviceLive(gicr_base, @min(info.cpu.size, sched.max_cpus * gicr_stride)) catch @panic("gic: cannot map the redistributors");
    }
}

/// Once, from the boot core: turn the distributor on.
pub fn initDistributor() void {
    if (v2) {
        // Lines enabled before now (the IOMMU's) keep their enable bits.
        gicd(0x0).* = 0;
        // Every shared line at one priority below the mask.
        const lines = ((gicd(0x4).* & 0x1f) + 1) * 32; // GICD_TYPER.ITLinesNumber
        var intid: u32 = 32;
        while (intid < lines) : (intid += 4) gicd(0x400 + intid).* = v2_priority;
        gicd(0x0).* = 1;
        log.info("gicv2: distributor at 0x{x} up, {d} lines, CPU interface at 0x{x}", .{ gicd_base, lines, gicc_base });
        return;
    }
    gicd(0x0).* = gicd_ctlr_are_ns | gicd_ctlr_enable_g1ns;
    log.info("gicv3: distributor at 0x{x} up", .{gicd_base});
}

/// On every core, by that core, before it enables IRQs.
pub fn initCore(cpu: u32) void {
    if (v2) {
        // This core's banked SGI/PPI priorities, then the resched SGI
        // (enabled per-core or cross-core wakeup kicks silently vanish).
        var off: u64 = 0;
        while (off < 32) : (off += 4) gicd(0x400 + off).* = v2_priority;
        const own: u8 = @truncate(gicd(0x800).*);
        v2_target[cpu] = if (own != 0) own else @as(u8, 1) << @intCast(cpu);
        gicd(0x100).* = @as(u32, 1) << @intCast(resched_sgi);
        gicc(gicc_pmr).* = v2_priority_mask;
        gicc(gicc_bpr).* = 0;
        gicc(gicc_ctlr).* = 1;
        return;
    }
    // Wake this core's redistributor.
    gicrRd(cpu, 0x14).* = gicrRd(cpu, 0x14).* & ~gicr_waker_processor_sleep;
    while (gicrRd(cpu, 0x14).* & gicr_waker_children_asleep != 0) {}
    its.initRedistributor(cpu);

    // SGIs/PPIs: group 1, highest priority.
    gicrSgi(cpu, 0x80).* = 0xffff_ffff; // IGROUPR0
    // The resched SGI must be enabled per-core or cross-core wakeup kicks
    // silently vanish (ISENABLER is set-bits, no RMW needed).
    gicrSgi(cpu, 0x100).* = @as(u32, 1) << @intCast(resched_sgi);

    // System-register CPU interface on, priority mask open, group 1 enabled.
    asm volatile (
        \\msr icc_sre_el1, %[one]
        \\isb
        \\msr icc_pmr_el1, %[pmr]
        \\msr icc_igrpen1_el1, %[one]
        \\isb
        :
        : [one] "r" (@as(u64, 1)),
          [pmr] "r" (@as(u64, 0xff)),
    );
}

/// Enable a PPI/SGI (intid < 32) on the given core — which, on a v2,
/// must be the calling core: its view of the register is banked.
pub fn enableLocalInterrupt(cpu: u32, intid: u5) void {
    if (v2) {
        gicd(0x100).* = @as(u32, 1) << intid; // ISENABLER0, this core's
        return;
    }
    gicrSgi(cpu, 0x100).* = @as(u32, 1) << intid; // ISENABLER0
}

fn gicd64(offset: u64) *volatile u64 {
    return mem.physToPtr(*volatile u64, gicd_base + offset);
}

/// Enable a shared peripheral interrupt (intid >= 32), routed to core 0.
pub fn enableSpi(intid: u32) void {
    const reg = intid / 32;
    const bit = @as(u32, 1) << @intCast(intid % 32);
    if (v2) {
        // ITARGETSR: a byte per line, a bit per CPU interface.
        mem.physToPtr(*volatile u8, gicd_base + 0x800 + intid).* = if (v2_target[0] != 0) v2_target[0] else 1;
        gicd(0x100 + reg * 4).* = bit; // ISENABLER
        return;
    }
    gicd(0x80 + reg * 4).* = gicd(0x80 + reg * 4).* | bit; // IGROUPR: group 1
    gicd64(0x6000 + @as(u64, intid) * 8).* = 0; // IROUTER: affinity 0.0.0.0
    gicd(0x100 + reg * 4).* = bit; // ISENABLER
}

/// Make an SPI edge-triggered (GICD_ICFGR): pulsed sources — the SMMU's
/// event and error lines — are lost on a level-sensitive configuration.
pub fn configureEdge(intid: u32) void {
    const reg = intid / 16;
    const shift: u5 = @intCast((intid % 16) * 2 + 1);
    gicd(0xc00 + reg * 4).* = gicd(0xc00 + reg * 4).* | (@as(u32, 1) << shift);
}

pub fn gicdRead(offset: u64) u32 {
    return gicd(offset).*;
}

/// Mask an SPI (until the handler acks a level-triggered source).
pub fn disableSpi(intid: u32) void {
    const reg = intid / 32;
    const bit = @as(u32, 1) << @intCast(intid % 32);
    gicd(0x180 + reg * 4).* = bit; // ICENABLER
}

/// SGI used only to nudge a core into its preemption path.
pub const resched_sgi: u32 = 1;

/// Send the resched SGI to one core (affinity 0.0.0.cpu on a v3, as on
/// QEMU virt; the core's own CPU-interface bit on a v2).
pub fn sendSgi(cpu: u32) void {
    if (v2) {
        gicd(0xf00).* = (@as(u32, v2_target[cpu]) << 16) | resched_sgi; // GICD_SGIR
        return;
    }
    const val: u64 = (@as(u64, resched_sgi) << 24) | (@as(u64, 1) << @intCast(cpu));
    asm volatile (
        \\msr icc_sgi1r_el1, %[v]
        \\isb
        :
        : [v] "r" (val),
    );
}

pub fn acknowledge() u32 {
    if (v2) {
        const taken = gicc(gicc_iar).*;
        v2_taken[cpuinfo.id()] = taken;
        return taken & 0x3ff;
    }
    const intid = asm volatile ("mrs %[v], icc_iar1_el1"
        : [v] "=r" (-> u64),
    );
    return @truncate(intid);
}

pub fn endOfInterrupt(intid: u32) void {
    if (v2) {
        gicc(gicc_eoir).* = v2_taken[cpuinfo.id()];
        return;
    }
    asm volatile ("msr icc_eoir1_el1, %[v]"
        :
        : [v] "r" (@as(u64, intid)),
    );
}
