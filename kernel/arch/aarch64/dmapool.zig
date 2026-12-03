//! A block of memory kept for one PCIe link's DMA: the Raspberry Pi 5's
//! external link (the M.2 HAT's), which has no IOMMU.
//!
//! RP1's link is confined by the SoC's IOMMU, which the kernel programs
//! page by page (bcmiommu.zig). The external link's controller has no
//! such thing in front of it. What it has is the bridge's inbound
//! window: the one range of bus addresses the bridge accepts from a
//! device and where in memory it sends them. So the arrangement, decided
//! 2026-12-02, is:
//!
//!   - This block is taken from the allocator once and never given
//!     back. Nothing else is ever in it.
//!   - A domain handed a device behind that link gets its DMA memory
//!     from this block and from nowhere else (`dma_alloc` -> `alloc`).
//!   - The bridge's driver is told where the block is (`window`, for
//!     the holder of the controller's own device) and sets the inbound
//!     window to exactly it. The bridge then refuses everything else a
//!     device on the link asks for.
//!
//! The kernel's part is the first two and it cannot check the third:
//! that one register is the bridge driver's, in userspace, and this
//! design trusts that driver to set it. The driver of the device behind
//! the link, and the device itself, are trusted with nothing but the
//! block.
//!
//! The block has one holder at a time (one device driver's domain); its
//! allocations are never freed singly and all end when the holder dies.
//! A device still writing after its driver died writes into the block.

const lock = @import("../../lock.zig");
const mem = @import("../../mem.zig");
const pmem = @import("../../pmem.zig");

/// Where the external link's devices have their registers: the CPU side
/// of the bridge's outbound window (the devicetree's `ranges` for
/// pcie@1000110000).
const link_window_base: u64 = 0x1b_8000_0000;
const link_window_size: u64 = 0x8000_0000;
/// That link's controller.
const controller_base: u64 = 0x10_0011_0000;

/// 4 MB: a driver's queues and its bounce pages many times over.
pub const pages: u64 = 1024;
/// The bus address a device uses for the block's first byte (the
/// devicetree's `dma-ranges` puts memory at this bus address).
pub const bus_base: u64 = 0x10_0000_0000;

var lk: lock.SpinLock = .{};
var base_pa: u64 = 0;
var next: u64 = 0;
var holder: ?*anyopaque = null;
/// Set by the platform when the machine is one that has this link.
pub var present = false;

/// Whether the device whose registers are at `pa` is behind the link.
pub fn covers(pa: u64) bool {
    return present and pa >= link_window_base and pa < link_window_base + link_window_size;
}

fn ensure() bool {
    if (base_pa != 0) return true;
    // Aligned to its own size, as the bridge's inbound window wants a
    // range to be: twice the block is taken and what lies either side
    // of the aligned part is given back.
    const size = pages * mem.page_size;
    const got = pmem.allocContiguous(@intCast(2 * pages)) orelse return false;
    const aligned = (got + size - 1) & ~(size - 1);
    var pa = got;
    while (pa < got + 2 * size) : (pa += mem.page_size) {
        if (pa < aligned or pa >= aligned + size) pmem.free(pa);
    }
    base_pa = aligned;
    pmem.zeroPages(mem.physToPtr([*]u8, base_pa), size);
    clean(base_pa, size);
    return true;
}

/// Write what the CPU's caches hold of [pa, pa+len) out to memory: a
/// device on this board reads memory behind them.
fn clean(pa: u64, len: u64) void {
    var a = mem.physToVirt(pa);
    const end = a + len;
    while (a < end) : (a += 64) {
        asm volatile ("dc cvac, %[a]"
            :
            : [a] "r" (a),
        );
    }
    asm volatile ("dsb ish");
}

pub const Grant = struct { pa: u64, dev: u64 };

/// `npages` of the block for `who`, zeroed: where they are, and the bus
/// address a device uses for them. Null when the block is another
/// domain's, is used up, or could not be had.
pub fn alloc(who: *anyopaque, npages: u64) ?Grant {
    const saved = lk.lockIrqSave();
    defer lk.unlockRestore(saved);
    if (!present or !ensure()) return null;
    if (holder != null and holder != who) return null;
    if (npages > pages - next) return null;
    holder = who;
    const pa = base_pa + next * mem.page_size;
    const off = next * mem.page_size;
    next += npages;
    pmem.zeroPages(mem.physToPtr([*]u8, pa), npages * mem.page_size);
    clean(pa, npages * mem.page_size);
    return .{ .pa = pa, .dev = bus_base + off };
}

/// The holder is gone: the block is free for the next one. Its pages
/// stay the block's.
pub fn release(who: *anyopaque) void {
    const saved = lk.lockIrqSave();
    defer lk.unlockRestore(saved);
    if (holder == who) {
        holder = null;
        next = 0;
    }
}

pub const Window = struct { cpu: u64, size: u64, bus: u64 };

/// For the holder of the controller at `controller_pa`: the block, as
/// the inbound window to set. Null for any other device.
pub fn window(controller_pa: u64) ?Window {
    if (!present or controller_pa != controller_base) return null;
    const saved = lk.lockIrqSave();
    defer lk.unlockRestore(saved);
    if (!ensure()) return null;
    return .{ .cpu = base_pa, .size = pages * mem.page_size, .bus = bus_base };
}
