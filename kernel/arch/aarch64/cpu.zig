//! The CPU as the generic kernel sees it: interrupt masking (DAIF), the
//! per-core pointer (TPIDR_EL1 at EL1, TPIDR_EL2 as the VHE host —
//! TPIDR_EL1 is one of the few registers VHE does not redirect, and a
//! guest at EL1 owns it), the cycle counter (CNTPCT), halting (WFI).
//! Every read of mutable CPU state is `asm volatile` (HACKING.md).

/// Saved interrupt state (DAIF), for irqRestore.
pub const IrqState = u64;

/// Mask IRQs on this core; returns the state to restore.
pub fn irqSave() IrqState {
    const daif = asm volatile ("mrs %[v], daif"
        : [v] "=r" (-> u64),
    );
    asm volatile ("msr daifset, #2");
    return daif;
}

pub fn irqRestore(s: IrqState) void {
    asm volatile ("msr daif, %[v]"
        :
        : [v] "r" (s),
    );
}

pub fn irqEnable() void {
    asm volatile ("msr daifclr, #2");
}

/// Mask every interrupt class (the panic path).
pub fn irqMaskAll() void {
    asm volatile ("msr daifset, #0xf");
}

/// Wait for an interrupt, once; idle loops call it repeatedly.
pub fn halt() void {
    asm volatile ("wfi");
}

/// The cycle counter (the physical counter, CNTPCT).
pub fn cycles() u64 {
    return asm volatile ("mrs %[v], cntpct_el0"
        : [v] "=r" (-> u64),
    );
}

/// Zero `len` bytes at `ptr` (page-aligned, a multiple of the cache
/// line) with DC ZVA: one instruction clears a whole line, the fastest
/// store the architecture has. The kernel is built without NEON, so
/// compiler-rt's memset is a byte loop (650 MB/s: 190 ms for a page
/// domain's 117 MB, 2026-10-08); this runs at memory speed. Falls back
/// to the plain store when zeroing by VA is prohibited.
pub fn zeroPages(ptr: [*]u8, len: usize) void {
    const dczid = asm ("mrs %[v], dczid_el0"
        : [v] "=r" (-> u64),
    );
    if (dczid & 0x10 != 0) {
        @memset(ptr[0..len], 0);
        return;
    }
    const block: usize = @as(usize, 4) << @intCast(dczid & 0xf);
    var off: usize = 0;
    while (off < len) : (off += block) {
        asm volatile ("dc zva, %[p]"
            :
            : [p] "r" (ptr + off),
            : .{ .memory = true });
    }
}

/// Write a range's cache lines back to memory (`dc cvac`), for memory
/// another boot is to read after a reset that may not write them back:
/// the kept ring.
pub fn cleanToMemory(ptr: [*]const u8, len: usize) void {
    const line: usize = 64;
    var a = @intFromPtr(ptr) & ~(line - 1);
    const end = @intFromPtr(ptr) + len;
    while (a < end) : (a += line) {
        asm volatile ("dc cvac, %[a]"
            :
            : [a] "r" (a),
            : .{ .memory = true });
    }
    asm volatile ("dsb sy" ::: .{ .memory = true });
}

/// Write a range's cache lines back and drop them (`dc civac`): memory
/// about to be mapped uncached for a device, so that no line of its
/// cacheable alias is written back over what the device is given later.
pub fn cleanInvalidate(ptr: [*]const u8, len: usize) void {
    const line: usize = 64;
    var a = @intFromPtr(ptr) & ~(line - 1);
    const end = @intFromPtr(ptr) + len;
    while (a < end) : (a += line) {
        asm volatile ("dc civac, %[a]"
            :
            : [a] "r" (a),
            : .{ .memory = true });
    }
    asm volatile ("dsb sy" ::: .{ .memory = true });
}

/// The counter's frequency (a constant).
pub fn cycleHz() u64 {
    return asm ("mrs %[v], cntfrq_el0"
        : [v] "=r" (-> u64),
    );
}

pub fn currentEl() u64 {
    const el = asm ("mrs %[el], CurrentEL"
        : [el] "=r" (-> u64),
    );
    return el >> 2;
}

/// Whether the kernel is the EL2 (VHE) host; set by the first setThisCpu.
pub var host_el2: bool = false;

/// A word describing the privilege level, for the boot banner.
pub fn describe() []const u8 {
    return if (currentEl() == 2) "EL2 (VHE host)" else "EL1";
}

/// The per-core pointer the scheduler stores (a *PerCpu as an integer).
pub fn thisCpu() usize {
    if (host_el2) {
        return asm volatile ("mrs %[v], tpidr_el2"
            : [v] "=r" (-> u64),
        );
    }
    return asm volatile ("mrs %[v], tpidr_el1"
        : [v] "=r" (-> u64),
    );
}

pub fn setThisCpu(p: usize) void {
    if (currentEl() == 2) {
        host_el2 = true;
        asm volatile ("msr tpidr_el2, %[v]"
            :
            : [v] "r" (p),
        );
    }
    asm volatile ("msr tpidr_el1, %[v]"
        :
        : [v] "r" (p),
    );
}

/// The affinity fields of MPIDR (Aff3, Aff2..Aff0): what the devicetree
/// and PSCI name a core by.
const mpidr_affinity: u64 = 0xff_00ff_ffff;

/// Every core's affinity as the devicetree lists them, the boot core
/// first: a core's index is its place here. Empty when the tree lists
/// none (a moss guest's does not) — then the index is Aff0, as QEMU
/// virt numbers its cores.
pub var affinities: [8]u64 = @splat(0);
pub var core_count: u32 = 0;

/// Adopt the tree's cores. From the boot core, before any other runs.
pub fn setCores(list: []const u64) void {
    const self_aff = affinity();
    var n: u32 = 0;
    for (list) |a| {
        if (n == affinities.len) break;
        affinities[n] = a & mpidr_affinity;
        n += 1;
    }
    // The boot core is index 0 whatever order the tree has.
    for (affinities[0..n], 0..) |a, i| {
        if (a == self_aff) {
            affinities[i] = affinities[0];
            affinities[0] = self_aff;
            core_count = n;
            return;
        }
    }
    // A list without the core that is running is not this machine's.
    core_count = 0;
}

pub fn affinity() u64 {
    const mpidr = asm volatile ("mrs %[v], mpidr_el1"
        : [v] "=r" (-> u64),
    );
    return mpidr & mpidr_affinity;
}

/// This core's index.
pub fn id() u32 {
    const a = affinity();
    for (affinities[0..core_count], 0..) |known, i| {
        if (known == a) return @intCast(i);
    }
    return @intCast(a & 0xff);
}
