//! The bookkeeping of one Pi 5 IOMMU's grants (bcmiommu.zig): who was
//! granted which pages, the table entries a grant writes, which entries
//! may go when a grant is taken back, and the grants nearest a refused
//! address. Pure, host-tested (`zig build test`); the table itself (in
//! memory the IOMMU reads) is bcmiommu's.
//!
//! A grant has a key: the domain whose DMA allocations it is (RP1's
//! drivers, `domain.mapDma`), the shared buffer it is (`dma_shm` on a
//! confined display controller: taken back when the buffer's frames are
//! freed, whoever held it last), or the instance itself for a grant
//! that lasts the boot (the firmware's frame buffer, which the
//! firmware's display list names for as long as the machine runs).

const std = @import("std");

pub const page_size: u64 = 4096;
/// The table's reach: one top-level page of 1024 entries, 4 MiB each.
pub const reach: u64 = 4 << 30;

pub const pte_valid: u32 = 1 << 28;
pub const pte_writeable: u32 = 1 << 29;

/// A second-level entry: the page itself (identity: device page =
/// physical page), valid, and writeable only when the grant says so.
pub fn pte(pfn: u64, writeable: bool) u32 {
    return @as(u32, @intCast(pfn)) | pte_valid | (if (writeable) pte_writeable else 0);
}
/// Which top-level entry, and which entry of its second-level page.
pub fn topIndex(pfn: u64) usize {
    return @intCast(pfn >> 10);
}
pub fn l2Index(pfn: u64) usize {
    return @intCast(pfn & 1023);
}

/// Whether [pa, +npages) is in the table's reach.
pub fn reachable(pa: u64, npages: u64) bool {
    return npages != 0 and pa % page_size == 0 and pa + npages * page_size <= reach;
}

/// Who a grant is made for, as a refusal's report names them.
pub const Holder = struct { name: []const u8, id: u32 };

pub const Grant = struct {
    /// 0: a free slot.
    key: usize = 0,
    pa: u64 = 0,
    npages: u64 = 0,
    name: [24]u8 = @splat(0),
    name_len: u8 = 0,
    id: u32 = 0,
    writeable: bool = true,

    pub fn holder(g: *const Grant) []const u8 {
        return g.name[0..g.name_len];
    }
    pub fn end(g: *const Grant) u64 {
        return g.pa + g.npages * page_size;
    }
    pub fn holds(g: *const Grant, addr: u64) bool {
        return g.key != 0 and addr >= g.pa and addr < g.end();
    }
};

/// The grants on either side of a refused address, and one holding it
/// (which would be the kernel's bug: a granted page with no entry).
pub const Near = struct { below: ?Grant = null, above: ?Grant = null, inside: ?Grant = null, live: u32 = 0 };

pub fn Table(comptime n: usize) type {
    return struct {
        const Self = @This();
        grants: [n]Grant = @splat(.{}),
        /// Grants made since boot (taken back or not): a refusal noticed
        /// while it is 0 came from before any grant existed.
        made: u64 = 0,

        /// Record a grant; null when every slot is taken (or the key is 0).
        pub fn add(t: *Self, key: usize, holder: Holder, pa: u64, npages: u64, writeable: bool) ?*Grant {
            if (key == 0) return null;
            const g = for (&t.grants) |*g| {
                if (g.key == 0) break g;
            } else return null;
            g.* = .{ .key = key, .pa = pa, .npages = npages, .id = holder.id, .writeable = writeable };
            g.name_len = @intCast(@min(holder.name.len, g.name.len));
            @memcpy(g.name[0..g.name_len], holder.name[0..g.name_len]);
            t.made +%= 1;
            return g;
        }

        /// The next live grant made for `key` (to be taken back: the
        /// caller clears its entries, then `drop`s it).
        pub fn nextOf(t: *Self, key: usize) ?*Grant {
            if (key == 0) return null;
            for (&t.grants) |*g| if (g.key == key) return g;
            return null;
        }

        /// The grant for exactly these pages, if one is live.
        pub fn exact(t: *Self, pa: u64, npages: u64) ?*Grant {
            for (&t.grants) |*g| if (g.key != 0 and g.pa == pa and g.npages == npages) return g;
            return null;
        }

        pub fn drop(_: *Self, g: *Grant) void {
            g.* = .{};
        }

        /// What a page's entry must say with `except` taken back: null
        /// when no other live grant holds it (the entry goes), else
        /// whether one that does is writeable.
        pub fn stillHeld(t: *const Self, pfn: u64, except: *const Grant) ?bool {
            const addr = pfn * page_size;
            var held: ?bool = null;
            for (&t.grants) |*g| {
                if (g == except or !g.holds(addr)) continue;
                held = (held orelse false) or g.writeable;
            }
            return held;
        }

        pub fn live(t: *const Self) u32 {
            var k: u32 = 0;
            for (&t.grants) |*g| {
                if (g.key != 0) k += 1;
            }
            return k;
        }

        pub fn nearest(t: *const Self, addr: u64) Near {
            var r: Near = .{};
            for (&t.grants) |*g| {
                if (g.key == 0) continue;
                r.live += 1;
                if (g.holds(addr)) {
                    r.inside = g.*;
                } else if (g.end() <= addr) {
                    if (r.below == null or g.end() > r.below.?.end()) r.below = g.*;
                } else if (r.above == null or g.pa < r.above.?.pa) {
                    r.above = g.*;
                }
            }
            return r;
        }
    };
}

/// "3ba34000+4096 (xhci, domain 23)": one grant, for a report line; a
/// grant with no domain ("the firmware's frame buffer") is said without.
pub fn grantText(buf: []u8, g: ?Grant) []const u8 {
    const v = g orelse return "none";
    if (v.id == 0) return std.fmt.bufPrint(buf, "{x}+{d} ({s})", .{ v.pa, v.npages * page_size, v.holder() }) catch "?";
    return std.fmt.bufPrint(buf, "{x}+{d} ({s}, domain {d})", .{ v.pa, v.npages * page_size, v.holder(), v.id }) catch "?";
}

const T = std.testing;

test "a grant's entries: identity, valid, writeable only when granted so" {
    const pfn: u64 = 0x3f800000 >> 12;
    try T.expectEqual(@as(u32, 0x3f800 | pte_valid), pte(pfn, false));
    try T.expectEqual(@as(u32, 0x3f800 | pte_valid | pte_writeable), pte(pfn, true));
    try T.expectEqual(@as(usize, 0xfe), topIndex(pfn));
    try T.expectEqual(@as(usize, 0), l2Index(pfn));
    // The board's pointer image (2026-12-12) and the last page in reach.
    try T.expectEqual(@as(usize, 0x2c), topIndex(0x0b01d000 >> 12));
    try T.expectEqual(@as(usize, 0x1d), l2Index(0x0b01d000 >> 12));
    try T.expect(reachable(0xffff_f000, 1));
    try T.expect(!reachable(0xffff_f000, 2));
    try T.expect(!reachable(0x1_0000_0000, 1));
    try T.expect(!reachable(0x3f80_0000, 0));
    try T.expect(!reachable(0x3f80_0800, 1));
}

test "grants by key: the firmware's buffer lasts, a buffer's goes with it" {
    var t: Table(8) = .{};
    var inst: u8 = 0;
    var shm_a: u8 = 0;
    var shm_b: u8 = 0;
    const fb = t.add(@intFromPtr(&inst), .{ .name = "firmware frame buffer", .id = 0 }, 0x3f80_0000, 2048, false).?;
    try T.expectEqualStrings("firmware frame buffer", fb.holder());
    _ = t.add(@intFromPtr(&shm_a), .{ .name = "hvsdrv", .id = 41 }, 0x0a00_0000, 2025, true).?;
    _ = t.add(@intFromPtr(&shm_b), .{ .name = "hvsdrv", .id = 41 }, 0x0b01_d000, 4, true).?;
    try T.expectEqual(@as(u32, 3), t.live());
    try T.expectEqual(@as(u64, 3), t.made);
    // Taking back one buffer's grant leaves the others.
    var n: u32 = 0;
    while (t.nextOf(@intFromPtr(&shm_a))) |g| : (n += 1) t.drop(g);
    try T.expectEqual(@as(u32, 1), n);
    try T.expectEqual(@as(u32, 2), t.live());
    try T.expect(t.nextOf(@intFromPtr(&shm_a)) == null);
    try T.expect(t.exact(0x0b01_d000, 4) != null);
    try T.expect(t.exact(0x0b01_d000, 3) == null);
    try T.expect(t.add(0, .{ .name = "x", .id = 1 }, 0, 1, true) == null);
}

test "a full table refuses a grant rather than forget one" {
    var t: Table(2) = .{};
    _ = t.add(1, .{ .name = "a", .id = 1 }, 0x1000, 1, true).?;
    _ = t.add(2, .{ .name = "b", .id = 2 }, 0x2000, 1, true).?;
    try T.expect(t.add(3, .{ .name = "c", .id = 3 }, 0x3000, 1, true) == null);
    try T.expectEqual(@as(u64, 2), t.made);
}

test "an entry two grants hold stays until both are taken back, writeable if either is" {
    var t: Table(4) = .{};
    const a = t.add(1, .{ .name = "a", .id = 1 }, 0x10_000, 4, false).?;
    const b = t.add(2, .{ .name = "b", .id = 2 }, 0x12_000, 4, true).?;
    try T.expect(t.stillHeld(0x10, a) == null);
    try T.expectEqual(@as(?bool, true), t.stillHeld(0x12, a));
    try T.expectEqual(@as(?bool, false), t.stillHeld(0x13, b));
    try T.expect(t.stillHeld(0x15, b) == null);
}

test "a refused address is placed between the grants nearest it" {
    var t: Table(8) = .{};
    _ = t.add(1, .{ .name = "firmware frame buffer", .id = 0 }, 0x3f80_0000, 2048, false).?;
    _ = t.add(2, .{ .name = "hvsdrv", .id = 41 }, 0x0a00_0000, 0x7e9, true).?;
    _ = t.add(3, .{ .name = "hvsdrv", .id = 41 }, 0x0b01_d000, 4, true).?;
    const n = t.nearest(0x0b02_1000);
    try T.expectEqual(@as(u32, 3), n.live);
    try T.expect(n.inside == null);
    try T.expectEqual(@as(u64, 0x0b01_d000), n.below.?.pa);
    try T.expectEqual(@as(u64, 0x3f80_0000), n.above.?.pa);
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    try T.expectEqualStrings("b01d000+16384 (hvsdrv, domain 41)", grantText(&b1, n.below));
    try T.expectEqualStrings("3f800000+8388608 (firmware frame buffer)", grantText(&b2, n.above));
    try T.expectEqual(@as(u64, 0x3f80_0000), t.nearest(0x3f80_1234).inside.?.pa);
    try T.expectEqualStrings("none", grantText(&b1, t.nearest(0).below));
}
