//! Physical frame allocator: a bitmap over 4K frames, fed by the memory
//! map the port discovers (arch.platform). The bitmap is sized at boot
//! for the highest RAM address firmware reports — 32 KB per GB — and
//! lives in that RAM itself, so a machine's memory is used whatever its
//! size, up to what the kernel's direct map can reach.

const std = @import("std");
const arch = @import("arch.zig");
const lock = @import("lock.zig");
const mem = @import("mem.zig");

/// What every port's boot-time mapping reaches before the kernel's own
/// page tables are live (aarch64's first table maps exactly this much).
/// The bitmap is placed below it, and until `useAllMemory` nothing above
/// it is handed out: the frames the page tables are built from must be
/// writable while they are being built.
const boot_reach: u64 = 4 << 30;

/// Bit set = frame is free. Empty until init() places it.
var bitmap: []u8 = &.{};
var frame_count: usize = 0;
/// Frames at or above this are not allocated (yet).
var alloc_limit: usize = 0;
var free_frames: usize = 0;
var total_frames: usize = 0;
/// Free frames set aside for committed memory no page holds yet
/// (`promiseTo`): a domain's spawn and `mem_commit` take their promises
/// here, and a later touch takes the frame with `allocPromisedFrom`,
/// which cannot fail. Every other allocation leaves this many free
/// frames alone.
var promised: usize = 0;
var cursor: usize = 0;
/// The lowest frame that is memory at all.
var first_frame: usize = 0;
var lk: lock.SpinLock = .{};

/// Take the machine's RAM (`regions`) less what is already spoken for
/// (`reserved`: the kernel image, firmware's data). Panics when the
/// bitmap fits nowhere: there is no machine to run on.
pub fn init(regions: []const arch.platform.MemRegion, reserved: []const arch.platform.Reg) void {
    var top: u64 = 0;
    for (regions) |r| top = @max(top, r.base + r.size);
    frame_count = @intCast(mem.alignUp(top, mem.page_size) / mem.page_size);
    const bytes = mem.alignUp(frame_count / 8 + 1, mem.page_size);

    // The bitmap's home: the highest fit under boot_reach, clear of
    // everything reserved — away from low memory, which is where the
    // early allocations come from and where firmware keeps its things.
    var home: ?u64 = null;
    for (regions) |r| {
        const start = mem.alignUp(r.base, mem.page_size);
        const end = mem.alignDown(@min(r.base + r.size, boot_reach), mem.page_size);
        if (end < start or end - start < bytes) continue;
        var at = end - bytes;
        var moved = true;
        while (moved) {
            moved = false;
            for (reserved) |x| {
                if (x.size == 0 or at >= x.base + x.size or at + bytes <= x.base) continue;
                const below = mem.alignDown(x.base, mem.page_size);
                if (below < start + bytes) {
                    at = 0;
                    break;
                }
                at = below - bytes;
                moved = true;
            }
            if (at == 0) break;
        }
        if (at == 0 or at < start) continue;
        if (home == null or at > home.?) home = at;
    }
    const at = home orelse @panic("pmem: no room below 4 GB for the frame bitmap");
    bitmap = mem.physToPtr([*]u8, at)[0..bytes];
    @memset(bitmap, 0);

    first_frame = frame_count;
    for (regions) |r| {
        const first = mem.alignUp(r.base, mem.page_size) / mem.page_size;
        const last = mem.alignDown(r.base + r.size, mem.page_size) / mem.page_size;
        first_frame = @min(first_frame, first);
        var f = first;
        while (f < last and f < frame_count) : (f += 1) {
            if (!testBit(f)) {
                setBit(f);
                free_frames += 1;
                total_frames += 1;
            }
        }
    }
    reserve(at, bytes);
    for (reserved) |r| reserve(r.base, r.size);
    alloc_limit = @min(frame_count, boot_reach / mem.page_size);
}

/// The kernel's own page tables are live and reach every frame: lift the
/// boot-time limit, and start handing out the memory above it first —
/// what sits below 4 GB is the only memory a device limited to 32-bit
/// addresses can use, so it is the last to go.
pub fn useAllMemory() void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (frame_count > alloc_limit) cursor = alloc_limit;
    alloc_limit = frame_count;
}

/// Mark a physical range as permanently allocated (kernel image, DTB, ...).
pub fn reserve(base: u64, size: u64) void {
    const first = mem.alignDown(base, mem.page_size) / mem.page_size;
    const last = mem.alignUp(base + size, mem.page_size) / mem.page_size;
    var f = first;
    while (f < last and f < frame_count) : (f += 1) {
        if (testBit(f)) {
            clearBit(f);
            free_frames -= 1;
        }
    }
}

/// Allocate one 4K frame; returns its physical address. Null when the
/// only free frames left are promised.
pub fn alloc() ?u64 {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (free_frames <= promised) return null;
    return takeLocked();
}

/// Set `n` free frames aside, held by no domain (a test's: the domain
/// drill promises the machine's frames away to see a commit refused;
/// a domain's own go through `promiseTo`): false (nothing set aside)
/// when fewer than `n` free frames are unpromised. The counterpart of an account's charge: the
/// charge says the domain may hold the memory, the promise that the
/// machine has it.
pub fn promise(n: usize) bool {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (free_frames < promised + n + promiseFloor()) return false;
    promised += n;
    return true;
}

/// Free frames no promise may take: the kernel's own room (kernel
/// objects, page tables, DMA and shared buffers come only from frames
/// not promised), so a program that commits all it can still leaves
/// the machine able to make a channel or a thread: 4 MB, or a
/// sixty-fourth of memory when that is more (8 MB of 512 MB).
pub fn promiseFloor() usize {
    return @max(1024, total_frames / 64);
}

/// Give back `n` promised frames that will not be taken (a decommit, a
/// teardown).
pub fn unpromise(n: usize) void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    std.debug.assert(promised >= n);
    promised -= n;
}

// A domain's promises (DESIGN, "Committed memory"): every promise a
// domain holds is one committed page it has not touched, and the count
// of them (`Domain.lazy_left`) moves only here, under this lock, in the
// same step as `promised`. So at any moment the lock is free,
// `promised` is exactly the sum of every domain's count plus what a
// test holds outside them (`promisedBalanced`): the machine-wide rule
// the self-test and the domain drill check at every step.

/// `promise`, the `n` frames held in `held` (a domain's count).
pub fn promiseTo(held: *u64, n: usize) bool {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (free_frames < promised + n + promiseFloor()) return false;
    promised += n;
    held.* += n;
    return true;
}

/// `unpromise`, the `n` frames taken from `held`.
pub fn unpromiseFrom(held: *u64, n: usize) void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    std.debug.assert(promised >= n and held.* >= n);
    promised -= n;
    held.* -= n;
}

/// One promised frame, zeroed, the promise taken from `held`. Cannot fail: a
/// promise is a free frame no other allocation may take, and one left
/// unkept is a kernel bug (a panic), never a program's fault.
pub fn allocPromisedFrom(held: *u64) u64 {
    const pa = blk: {
        const irqs = lk.lockIrqSave();
        defer lk.unlockRestore(irqs);
        if (held.* == 0 or promised == 0 or free_frames < promised) std.debug.panic("pmem: a promised frame taken with none held ({d} held, {d} promised, {d} free)", .{ held.*, promised, free_frames });
        promised -= 1;
        held.* -= 1;
        break :blk takeLocked() orelse @panic("pmem: a promised frame was not there");
    };
    zeroPage(mem.physToPtr([*]u8, pa));
    return pa;
}

/// Free a frame taken with `allocPromisedFrom` and promise it again to
/// `held` (the page it was for could not be mapped after all).
pub fn freePromisedTo(held: *u64, pa: u64) void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    freeLocked(pa);
    promised += 1;
    held.* += 1;
}

/// The rule, read in one step: `promised` against `sum()` (the domains'
/// counts, read under this lock, where alone they change) plus `outside`
/// frames a test promised itself. Both numbers, for the caller's log.
pub fn promisedBalanced(outside: usize, sum: *const fn () usize) struct { promised: usize, held: usize } {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    return .{ .promised = promised, .held = sum() + outside };
}

fn takeLocked() ?u64 {
    var scanned: usize = 0;
    var f = cursor;
    while (scanned < alloc_limit) : (scanned += 1) {
        if (f >= alloc_limit) f = 0;
        if (testBit(f)) {
            clearBit(f);
            free_frames -= 1;
            cursor = f + 1;
            return f * mem.page_size;
        }
        f += 1;
    }
    return null;
}

/// Allocate `n` physically contiguous frames (so their direct-map VAs are
/// contiguous too); returns the physical address of the first.
pub fn allocContiguous(n: usize) ?u64 {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    if (free_frames < promised + n) return null;
    scan = .{ .n = n, .at = 0, .calls = scan.calls + 1, .live = true };
    defer scan.live = false;
    // From the first frame there is, a byte of the map at a time where
    // a byte is all taken or all free. It began at frame 0 and looked
    // at free frames one by one: on a machine whose memory starts at a
    // gigabyte that is thirty thousand steps before the first frame
    // that could be had, with this lock held and interrupts masked.
    var run: usize = 0;
    var f: usize = first_frame & ~@as(usize, 7);
    while (f < alloc_limit) {
        scan.at = f;
        if (f % 8 == 0 and f + 8 <= alloc_limit) {
            const b = bitmap[f / 8];
            if (b == 0) {
                run = 0;
                f += 8;
                continue;
            }
            // All free, and not the byte the run ends in: that one is
            // counted frame by frame, to end on the exact frame.
            if (b == 0xff and run + 8 < n) {
                run += 8;
                f += 8;
                continue;
            }
        }
        if (testBit(f)) {
            run += 1;
            if (run == n) {
                const first = f + 1 - n;
                for (first..f + 1) |g| {
                    clearBit(g);
                }
                free_frames -= n;
                return first * mem.page_size;
            }
        } else {
            run = 0;
        }
        f += 1;
    }
    return null;
}

/// Where a search for frames in a row has got to, for the report on a
/// core that has stopped: it runs with the allocator's lock held and
/// interrupts masked, and cannot be asked.
pub var scan: struct { n: usize = 0, at: usize = 0, calls: usize = 0, live: bool = false } = .{};

pub fn debugDump(comptime say: anytype) void {
    say("pmem: {d} searches for frames in a row; the last for {d}, {s} at frame {d} of {d} ({d} free of {d}, {d} of them promised)", .{ scan.calls, scan.n, if (scan.live) "STILL RUNNING" else "ended", scan.at, alloc_limit, free_frames, total_frames, promised });
}

pub fn freeContiguous(pa: u64, n: usize) void {
    for (0..n) |i| {
        free(pa + i * mem.page_size);
    }
}

/// A port may zero whole pages faster than a store loop (aarch64's DC
/// ZVA; compiler-rt's memset is a byte loop in a kernel built without
/// NEON, 650 MB/s); without that, the plain store. `len` is a multiple
/// of the page size and `ptr` page-aligned: frames, never a sub-page.
pub fn zeroPages(ptr: [*]u8, len: usize) void {
    if (@hasDecl(arch.cpu, "zeroPages")) arch.cpu.zeroPages(ptr, len) else @memset(ptr[0..len], 0);
}
fn zeroPage(page: [*]u8) void {
    zeroPages(page, mem.page_size);
}

pub fn allocZeroed() ?u64 {
    const pa = alloc() orelse return null;
    zeroPage(mem.physToPtr([*]u8, pa));
    return pa;
}

pub fn free(pa: u64) void {
    const irqs = lk.lockIrqSave();
    defer lk.unlockRestore(irqs);
    freeLocked(pa);
}

fn freeLocked(pa: u64) void {
    const f = pa / mem.page_size;
    std.debug.assert(f < frame_count);
    std.debug.assert(!testBit(f));
    setBit(f);
    free_frames += 1;
}

pub const Stats = struct {
    /// Every free frame, promised or not: what a leak check compares.
    free_bytes: u64,
    total_bytes: u64,
    /// The free frames set aside for committed, untouched memory.
    promised_bytes: u64,
};

pub fn stats() Stats {
    return .{
        .free_bytes = free_frames * mem.page_size,
        .total_bytes = total_frames * mem.page_size,
        .promised_bytes = promised * mem.page_size,
    };
}

fn testBit(f: usize) bool {
    return bitmap[f / 8] & (@as(u8, 1) << @intCast(f % 8)) != 0;
}

fn setBit(f: usize) void {
    bitmap[f / 8] |= @as(u8, 1) << @intCast(f % 8);
}

fn clearBit(f: usize) void {
    bitmap[f / 8] &= ~(@as(u8, 1) << @intCast(f % 8));
}
