//! Page tables: replaces the coarse boot map with a proper kernel address
//! space, then drops the boot identity map.
//!
//! 4K granule, 39-bit kernel VA (levels 1..3). RAM gets the direct map
//! (virt = phys + kvirt_offset) as 2MB blocks, RW+PXN; the 2MB spans holding
//! the kernel image are carved into 4K pages so the image is W^X: text RX,
//! rodata RO, data/bss/stack RW, all non-executable except text. Device MMIO
//! (UART, GIC) is mapped 4K at direct-map addresses with device attributes.

const board = @import("board.zig");
const std = @import("std");
const dt = @import("shared").dt;
const kalloc = @import("../../kalloc.zig");
const log = @import("../../log.zig");
const mem = @import("../../mem.zig");
const pmem = @import("../../pmem.zig");

const valid = 1 << 0;
const table_or_page = 1 << 1; // in L1/L2: table; in L3: page (0 = 2MB/1GB block in L1/L2)
const attr_device = 0 << 2; // MAIR idx0 (Device-nGnRnE, set up in boot.zig)
const attr_normal = 1 << 2; // MAIR idx1 (Normal WB WA)
const attr_uncached = 2 << 2; // MAIR idx2 (Normal, not cached: writes may be gathered)
const ap_el0 = 1 << 6;
const ap_ro = 1 << 7;
const sh_inner = 3 << 8;
const af = 1 << 10;
const ng = 1 << 11;
const pxn = 1 << 53;
const uxn = 1 << 54;
/// Software bit: this mapping does not own its frame (shm grants); address
/// space teardown must not free it.
const sw_unowned = 1 << 55;

const Perms = enum {
    kernel_text, // RX, read-only
    kernel_ro, // no execute anywhere
    kernel_rw, // no execute anywhere
    device,

    fn bits(self: Perms) u64 {
        return switch (self) {
            .kernel_text => attr_normal | sh_inner | af | uxn | ap_ro,
            .kernel_ro => attr_normal | sh_inner | af | uxn | pxn | ap_ro,
            .kernel_rw => attr_normal | sh_inner | af | uxn | pxn,
            .device => attr_device | af | uxn | pxn,
        };
    }
};

const block_2m: u64 = 2 << 20;

var root_pa: u64 = 0;

pub const Error = error{OutOfFrames};

pub fn init(regions: []const dt.MemRegion) Error!void {
    root_pa = pmem.allocZeroed() orelse return Error.OutOfFrames;

    const kstart_pa = mem.virtToPhys(mem.kernelStart());
    const kend_pa = mem.virtToPhys(mem.kernelEnd());
    const kspan_start = mem.alignDown(kstart_pa, block_2m);
    const kspan_end = mem.alignUp(kend_pa, block_2m);

    for (regions) |r| {
        const start = mem.alignDown(r.base, block_2m);
        const end = mem.alignUp(r.base + r.size, block_2m);
        var pa = start;
        while (pa < end) : (pa += block_2m) {
            if (pa >= kspan_start and pa < kspan_end) {
                try mapKernelImageChunk(pa);
            } else {
                try mapBlock2M(pa, .kernel_rw);
            }
        }
    }

    // Device windows, 4K pages at direct-map addresses.
    // The console only: the interrupt controller maps its own windows
    // from the devicetree (gic.initDistributor).
    try mapDeviceRange(mem.alignDown(board.uartPhys(), mem.page_size), mem.page_size); // the console PL011
}

/// Map one 2MB span overlapping the kernel image as 4K pages with W^X perms.
fn mapKernelImageChunk(chunk_pa: u64) Error!void {
    const kstart_pa = mem.virtToPhys(mem.kernelStart());
    const text_end_pa = mem.virtToPhys(mem.textEnd());
    const rodata_end_pa = mem.virtToPhys(mem.rodataEnd());
    const kend_pa = mem.virtToPhys(mem.kernelEnd());

    var pa = chunk_pa;
    while (pa < chunk_pa + block_2m) : (pa += mem.page_size) {
        const perms: Perms = if (pa < kstart_pa or pa >= kend_pa)
            .kernel_rw
        else if (pa < text_end_pa)
            .kernel_text
        else if (pa < rodata_end_pa)
            .kernel_ro
        else
            .kernel_rw;
        try mapPage4K(pa, perms);
    }
}

/// Map a device window into the live kernel tables (post-activate): PCI
/// ECAM, discovered after the memory map is up.
/// A framebuffer: device memory here (no write-combining attribute is
/// set up on this port; nothing hands it a framebuffer yet).
pub fn mapFramebuffer(base: u64, size: u64) Error!void {
    return mapDeviceLive(base, size);
}

pub fn mapDeviceLive(base: u64, size: u64) Error!void {
    try mapDeviceRange(base, size);
    asm volatile (
        \\dsb ishst
        \\tlbi vmalle1is
        \\dsb ish
        \\isb
    );
}

fn mapDeviceRange(base: u64, size: u64) Error!void {
    var pa = base;
    while (pa < base + size) : (pa += mem.page_size) {
        try mapPage4K(pa, .device);
    }
}

fn mapBlock2M(pa: u64, perms: Perms) Error!void {
    const va = mem.physToVirt(pa);
    const l2 = try walk(root_pa, l1Index(va));
    entryAt(l2, l2Index(va)).* = pa | perms.bits() | valid;
}

fn mapPage4K(pa: u64, perms: Perms) Error!void {
    const va = mem.physToVirt(pa);
    const l2 = try walk(root_pa, l1Index(va));
    const l3 = try walk(l2, l2Index(va));
    entryAt(l3, l3Index(va)).* = pa | perms.bits() | valid | table_or_page;
}

/// Get the table one level down from table_pa[index], allocating it if the
/// slot is empty.
fn walk(table_pa: u64, index: usize) Error!u64 {
    const entry = entryAt(table_pa, index);
    if (entry.* & valid != 0) {
        std.debug.assert(entry.* & table_or_page != 0);
        return entry.* & 0x0000_ffff_ffff_f000;
    }
    const next = pmem.allocZeroed() orelse return Error.OutOfFrames;
    entry.* = next | valid | table_or_page;
    return next;
}

fn entryAt(table_pa: u64, index: usize) *volatile u64 {
    const table = mem.physToPtr([*]volatile u64, table_pa);
    return &table[index];
}

fn l1Index(va: u64) usize {
    return @intCast((va >> 30) & 0x1ff);
}

fn l2Index(va: u64) usize {
    return @intCast((va >> 21) & 0x1ff);
}

fn l3Index(va: u64) usize {
    return @intCast((va >> 12) & 0x1ff);
}

/// User-space (TTBR0) mappings — non-global so per-domain ASIDs isolate TLB
/// entries; W^X in user space too: code is read-only + EL0-executable, data
/// is EL0-writable + never executable anywhere.
pub const UserPerms = enum {
    code, // R X (EL0), read-only everywhere, PXN
    data, // RW (EL0+EL1), XN everywhere
    rodata, // R (EL0), no execute anywhere (blob grants)
    device, // MMIO for userspace drivers: Device-nGnRnE, RW, XN
    device_ro, // the same, read-only: a driver that must only look
    /// A frame buffer: memory something else reads behind the caches.
    /// Not cached, but memory and not registers, so the processor may
    /// gather neighbouring writes into one (what makes filling a
    /// screen fast; as registers every pixel is a bus write alone).
    framebuffer,
    /// The ITS doorbell in a driver domain's tables: reachable by the
    /// domain's devices (privileged transactions, see smmu.attach), not
    /// by its code (AP = privileged only).
    msi_doorbell,

    fn bits(self: UserPerms) u64 {
        return switch (self) {
            .code => attr_normal | sh_inner | af | ng | ap_el0 | ap_ro | pxn,
            .data => attr_normal | sh_inner | af | ng | ap_el0 | pxn | uxn,
            .rodata => attr_normal | sh_inner | af | ng | ap_el0 | ap_ro | pxn | uxn,
            .device => attr_device | af | ng | ap_el0 | pxn | uxn,
            .device_ro => attr_device | af | ng | ap_el0 | ap_ro | pxn | uxn,
            .framebuffer => attr_uncached | sh_inner | af | ng | ap_el0 | pxn | uxn,
            .msi_doorbell => attr_device | af | ng | pxn | uxn,
        };
    }
};

/// Spawn may leave a domain's .bss unmapped and let the first touch of
/// each page populate it (domain.faultIn): the port answers a user
/// translation fault by name and its IOMMU shares the domain's tables
/// (domain.populateLazy runs before a device attaches).
pub const demand_zero = true;

/// Whether `va` has a page mapped in the domain's tree; no allocation.
pub fn userPagePresent(root_pa_user: u64, va: u64) bool {
    const l2 = lookupUser(root_pa_user, l1Index(va)) orelse return false;
    const l3 = lookupUser(l2, l2Index(va)) orelse return false;
    return entryAt(l3, l3Index(va)).* & valid != 0;
}

/// A page table write is complete for the table walker on every core:
/// what a page mapped from a fault needs before the faulting access is
/// retried.
pub fn settleMappings() void {
    asm volatile ("dsb ishst" ::: .{ .memory = true });
}

/// Map one user page into a domain's TTBR0 tree, allocating intermediate
/// tables from the domain's kernel-object account. Unowned mappings (shm
/// grants) are tagged so teardown leaves their frames to the object that
/// owns them.
pub fn mapUserPage(
    root_pa_user: u64,
    va: u64,
    pa: u64,
    perms: UserPerms,
    table_account: *kalloc.Account,
) !void {
    return mapUserPageTagged(root_pa_user, va, pa, perms, table_account, true);
}

pub fn mapUserPageTagged(
    root_pa_user: u64,
    va: u64,
    pa: u64,
    perms: UserPerms,
    table_account: *kalloc.Account,
    owned: bool,
) !void {
    const tag: u64 = if (owned) 0 else sw_unowned;
    const l2 = try walkUser(root_pa_user, l1Index(va), table_account);
    const l3 = try walkUser(l2, l2Index(va), table_account);
    entryAt(l3, l3Index(va)).* = pa | perms.bits() | tag | valid | table_or_page;
}

/// Unmap `npages` user pages at `va` (an shm window: every entry must be
/// present and unowned). The entries are cleared and their TLB entries
/// retired on every core before the caller lets the frames go; the
/// intermediate tables stay for the next mapping at the same address
/// (teardown reclaims them).
pub fn unmapUserPages(root_pa_user: u64, va: u64, npages: u64, asid: u16) void {
    for (0..npages) |i| {
        const a = va + i * mem.page_size;
        const l2 = lookupUser(root_pa_user, l1Index(a)) orelse @panic("unmapUserPages: no L2");
        const l3 = lookupUser(l2, l2Index(a)) orelse @panic("unmapUserPages: no L3");
        const e = entryAt(l3, l3Index(a));
        std.debug.assert(e.* & valid != 0 and e.* & sw_unowned != 0);
        e.* = 0;
    }
    asm volatile ("dsb ishst");
    for (0..npages) |i| {
        const a = va + i * mem.page_size;
        asm volatile ("tlbi vale1is, %[v]"
            :
            : [v] "r" ((@as(u64, asid) << 48) | ((a >> 12) & 0xfff_ffff_ffff)),
        );
    }
    asm volatile (
        \\dsb ish
        \\isb
    );
}

/// Make the tables under `va` in a domain's tree (from `table_account`),
/// so that a page mapped there later needs no allocation: what a
/// committed page's first touch relies on (domain.commit).
pub fn prepareUserTables(root_pa_user: u64, va: u64, table_account: *kalloc.Account) !void {
    const l2 = try walkUser(root_pa_user, l1Index(va), table_account);
    _ = try walkUser(l2, l2Index(va), table_account);
}

/// Clear the page the domain owns at `va` (a .bss page being
/// decommitted) and return its frame; null when nothing it owns is
/// mapped there. The tables stay. The frame may not be reused until
/// `retireUserPages` has run for the address.
pub fn takeUserPage(root_pa_user: u64, va: u64) ?u64 {
    const l2 = lookupUser(root_pa_user, l1Index(va)) orelse return null;
    const l3 = lookupUser(l2, l2Index(va)) orelse return null;
    const e = entryAt(l3, l3Index(va));
    const v = e.*;
    if (v & valid == 0 or v & sw_unowned != 0) return null;
    e.* = 0;
    return v & 0x0000_ffff_ffff_f000;
}

/// Every core forgets [va, va + npages) of the address space tagged
/// `asid` (broadcast invalidation, waited for), after entries there were
/// cleared with `takeUserPage`. Call with interrupts enabled (the x86_64
/// port's shootdown waits on other cores).
pub fn retireUserPages(root_pa_user: u64, va: u64, npages: u64, asid: u16) void {
    _ = root_pa_user;
    asm volatile ("dsb ishst" ::: .{ .memory = true });
    for (0..npages) |i| {
        const a = va + i * mem.page_size;
        asm volatile ("tlbi vale1is, %[v]"
            :
            : [v] "r" ((@as(u64, asid) << 48) | ((a >> 12) & 0xfff_ffff_ffff)),
        );
    }
    asm volatile (
        \\dsb ish
        \\isb
        ::: .{ .memory = true });
}

fn lookupUser(table_pa: u64, index: usize) ?u64 {
    const entry = entryAt(table_pa, index);
    if (entry.* & valid == 0) return null;
    return entry.* & 0x0000_ffff_ffff_f000;
}

fn walkUser(table_pa: u64, index: usize, account: *kalloc.Account) !u64 {
    const entry = entryAt(table_pa, index);
    if (entry.* & valid != 0) {
        return entry.* & 0x0000_ffff_ffff_f000;
    }
    const page = try kalloc.allocPage(account);
    const next = mem.virtToPhys(@intFromPtr(page));
    entry.* = next | valid | table_or_page;
    return next;
}

/// Tear down a user TTBR0 tree: leaf pages are credited to `user_account`,
/// table pages to `table_account`, and everything returns to pmem.
pub fn destroyUserSpace(
    root_pa_user: u64,
    user_account: *kalloc.Account,
    table_account: *kalloc.Account,
    asid: u16,
) void {
    const l1 = mem.physToPtr([*]volatile u64, root_pa_user);
    for (0..512) |e1| {
        if (l1[e1] & valid == 0) continue;
        const l2_pa = l1[e1] & 0x0000_ffff_ffff_f000;
        const l2 = mem.physToPtr([*]volatile u64, l2_pa);
        for (0..512) |e2| {
            if (l2[e2] & valid == 0) continue;
            const l3_pa = l2[e2] & 0x0000_ffff_ffff_f000;
            const l3 = mem.physToPtr([*]volatile u64, l3_pa);
            for (0..512) |e3| {
                if (l3[e3] & valid == 0) continue;
                if (l3[e3] & sw_unowned != 0) continue; // shm: owner frees it
                const page_pa = l3[e3] & 0x0000_ffff_ffff_f000;
                kalloc.freePage(user_account, mem.physToPtr([*]u8, page_pa));
            }
            kalloc.freePage(table_account, mem.physToPtr([*]u8, l3_pa));
        }
        kalloc.freePage(table_account, mem.physToPtr([*]u8, l2_pa));
    }
    kalloc.freePage(table_account, mem.physToPtr([*]u8, root_pa_user));

    // Retire every TLB entry tagged with this ASID before the slot is reused.
    asm volatile (
        \\dsb ish
        \\tlbi aside1is, %[v]
        \\dsb ish
        \\isb
        :
        : [v] "r" (@as(u64, asid) << 48),
    );
}

/// Switch TTBR1 to the rebuilt tables and disable TTBR0 walks (TCR.EPD0),
/// dropping the boot identity map. The kernel has no low-half mappings until
/// user address spaces arrive in Phase 3.
pub fn activate() void {
    asm volatile (
        \\msr ttbr1_el1, %[root]
        \\isb
        \\tlbi vmalle1
        \\dsb ish
        \\isb
        :
        : [root] "r" (root_pa),
    );
    const tcr = asm volatile ("mrs %[v], tcr_el1"
        : [v] "=r" (-> u64),
    );
    asm volatile (
        \\msr tcr_el1, %[v]
        \\isb
        \\tlbi vmalle1
        \\dsb ish
        \\isb
        :
        : [v] "r" (tcr | (1 << 7)),
    );
}

/// Program the user half for the incoming thread: its domain's tables
/// (walks enabled, entries tagged by ASID), or no user space at all for
/// kernel threads (walks disabled via TCR.EPD0 — kernel-only contexts can
/// never reach stale user mappings). `root_pa` = 0 means none.
pub fn switchUser(user_root: u64, asid: u16) void {
    const epd0: u64 = 1 << 7;
    const tcr = asm volatile ("mrs %[v], tcr_el1"
        : [v] "=r" (-> u64),
    );
    if (user_root != 0) {
        asm volatile (
            \\msr ttbr0_el1, %[ttbr]
            \\msr tcr_el1, %[tcr]
            \\isb
            :
            : [ttbr] "r" (user_root | (@as(u64, asid) << 48)),
              [tcr] "r" (tcr & ~epd0),
        );
    } else if (tcr & epd0 == 0) {
        asm volatile (
            \\msr tcr_el1, %[tcr]
            \\isb
            :
            : [tcr] "r" (tcr | epd0),
        );
    }
}

/// Make page-table writes visible to every walker — the other cores and
/// the IOMMU, which walks a driver domain's tables too.
pub fn publishTables() void {
    asm volatile ("dsb ishst");
}
