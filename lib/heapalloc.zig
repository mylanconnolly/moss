//! A general-purpose allocator over one region of bytes, for programs
//! that hold a static heap and no kernel-provided one: the script
//! domain's bookkeeping (shapes, atoms, lists that grow by doubling)
//! and the page domain's document heap.
//!
//! Every block, of any size, is exact-sized in 16-byte granules and
//! coalesces: a block freed merges with a free neighbour on either side
//! (boundary tags), and a block freed at the region's top lowers the
//! top. Free blocks wait in segregated lists by size — one list per
//! size up to 496 bytes, then sixteen lists for each power of two —
//! with a bitmap of the lists that are not empty, so an allocation
//! finds the smallest list whose every block fits in a few instructions
//! and splits what it takes. Nothing is a slab: memory freed as a
//! thousand 3 KB blocks serves one 3 MB request once they are
//! neighbours. The class-slab allocator this replaced kept a small
//! block in the size it was first cut to; Reddit's front page left
//! 9.4 MB free in its 32 MB bookkeeping heap, 6 MB of it as 2–4 KB
//! class blocks, and a 4.6 MB bundle then failed to compile
//! (2026-12-17). Before that, the classes above 4 KB had stranded five
//! real sites' arena chunks and doubling lists (2026-09-28).
//!
//! The 16-byte header before every payload is the whole per-block cost:
//! `back` (how far before it the block starts, for a payload moved up
//! to a large alignment), `tag` (the owner's word, `setTag`/`tagOf`),
//! `bits` and `size`. The record at a block's start says its size,
//! whether it is free, and whether the block before it is free; a free
//! block also keeps its size in its last four bytes, which is how the
//! block after it finds it — a live block needs no footer, since its
//! successor's "before me is free" bit is clear. A free block's list
//! links take the first eight bytes (offsets into the region, 32-bit).
//! The smallest block is 32 bytes. A block whose payload is moved up
//! for an alignment over 16 carries a copy of its record at its start.
//!
//! What an allocation tries, in order: the head of its exact list (up
//! to 496 bytes: no split); for a request up to 4 KB, the victim — the
//! rest of the block last split for a small request, kept out of the
//! lists and cut from its start in turn as the top would be; the
//! smallest non-empty list whose blocks all fit (a good fit, split, its
//! rest the new victim for a small request); the bytes above the top;
//! then the request's own list, walked for one that fits (a request
//! between the lists' bounds). Out of memory is when none of these has
//! it. `resize` grows in place at the top or into a free neighbour,
//! and a shrink gives its tail back. Without the victim a page load's
//! small allocations split a freed compile chunk one list operation
//! pair at a time, and the replay of a real load's 200,000 operations
//! ran 1.7 times the old allocator's time; with it, within a quarter
//! (and level under ReleaseSafe, the page's build).
//!
//! Committed memory (DESIGN, "Committed memory"): over a reserved region
//! (`backing`, a `commit.Region`) the heap commits as its top grows, a
//! refused commit being its out of memory like any other, and `trim`
//! gives back what lies above the top and the inside of each large free
//! block (a "hollow" block, `hollow_bit`), which is committed again
//! before it is used. Without `backing` the region is all there.
//!
//! Textbook techniques, written here from their published descriptions:
//! boundary tags with the "previous block is free" bit (Knuth, TAOCP
//! vol. 1, §2.5), two-level segregated lists with bitmaps (Masmano et
//! al., "TLSF: a New Dynamic Memory Allocator for Real-Time Systems",
//! ECRTS 2004) and the "designated victim" of Doug Lea's description of
//! his allocator ("A Memory Allocator", 1996 article; no code read).
const std = @import("std");
const Alignment = std.mem.Alignment;
const commit = @import("commit.zig");

const header_len: usize = 16;
const granule: usize = 16;
/// The smallest block: a record and a footer apart.
const min_block: usize = 32;
/// Sizes in granules below this each have their own list (up to 496 bytes).
const exact_granules: u32 = 32;
/// Lists per power of two above the exact ones.
const sub_lists: u32 = 16;
const sub_shift: u5 = 4;
/// Lists in all: exact ones, then sixteen per power of two of granules
/// from 2^5 up to 2^27 (a block's size is a u32).
const n_lists: usize = exact_granules + (28 - 5) * sub_lists;
const n_words: usize = (n_lists + 63) / 64;
const nil: u32 = 0xffff_ffff;
/// Requests up to this size are cut from the victim (see `victim`).
const victim_max: usize = 4096;

/// The record's `bits`.
const free_bit: u32 = 1;
const prev_free_bit: u32 = 2;
/// On a free block: its inside was given back (`trim`), all but the
/// page its record is in and the page its footer is in.
const hollow_bit: u32 = 4;
/// The least free block `trim` hollows: smaller ones are kept whole.
pub const hollow_min: usize = 1 << 20;

const Header = extern struct {
    /// How far before this header the block's first byte is (the
    /// payload may sit later than the block's start, for a large
    /// alignment). On a free block: the next block in its list.
    back: u32,
    /// The owner's word about the block (`setTag`, `tagOf`): a program's
    /// census of who holds its heap. The allocator never reads it. On a
    /// free block: the previous block in its list.
    tag: u32 = 0,
    /// `free_bit` and `prev_free_bit`, read only at a block's start.
    bits: u32,
    /// The block's size in bytes, header included.
    size: u32,

    fn block(h: *const Header) usize {
        return @intFromPtr(h) - h.back;
    }
};

/// The word the owner keeps with a live block (0 until set).
pub fn tagOf(ptr: [*]const u8) u32 {
    const h: *const Header = @ptrFromInt(@intFromPtr(ptr) - header_len);
    return h.tag;
}

pub fn setTag(ptr: [*]u8, tag: u32) void {
    const h: *Header = @ptrFromInt(@intFromPtr(ptr) - header_len);
    h.tag = tag;
}

/// The list a free block of `size` bytes waits in.
fn listOf(size: usize) usize {
    const g: u32 = @intCast(size / granule);
    if (g < exact_granules) return g;
    const fl: u5 = std.math.log2_int(u32, g);
    const sl = (g >> (fl - sub_shift)) & (sub_lists - 1);
    return exact_granules + @as(usize, fl - 5) * sub_lists + sl;
}

/// The first list whose every block holds `size` bytes (the request
/// rounded up to its list's next bound), or null when none can.
fn listFitting(size: usize) ?usize {
    const g: usize = size / granule;
    if (g < exact_granules) return g;
    const fl: u6 = std.math.log2_int(usize, g);
    const up = g + (@as(usize, 1) << @intCast(fl - sub_shift)) - 1;
    if (up >= (@as(usize, 1) << 28)) return null;
    const l = listOf(up * granule);
    return if (l < n_lists) l else null;
}

pub const Allocator = struct {
    region: []u8,
    top: usize = 0,
    /// Each list's first block (an offset into the region), `nil` when empty.
    heads: [n_lists]u32 = @splat(nil),
    /// A bit per list that is not empty.
    nonempty: [n_words]u64 = @splat(0),
    /// The rest of the block last split for a small request: free, in
    /// no list, and the next small requests are cut from its start in
    /// turn, as from the top (`nil`: none).
    victim: u32 = nil,
    /// Bytes handed out and not yet freed (block sizes, headers
    /// included), for a program's own accounting.
    live: usize = 0,
    /// The region's pages when it is a reserve committed as the top
    /// grows (null: all there).
    backing: ?*commit.Region = null,

    pub fn init(region: []u8) Allocator {
        std.debug.assert(region.len < nil);
        return .{ .region = region };
    }

    /// A heap over a reserved region, committed as its top grows.
    pub fn initBacked(backing: *commit.Region) Allocator {
        std.debug.assert(backing.mem.len < nil);
        return .{ .region = backing.mem, .backing = backing };
    }

    /// The top may reach `end`: committed (true), or refused (false,
    /// the heap's out of memory).
    inline fn grow(a: *Allocator, end: usize) bool {
        const b = a.backing orelse return true;
        b.ensureLow(end) catch return false;
        return true;
    }

    /// A free block about to be used: its inside committed again if it
    /// was given back (false: refused, the block left as it was).
    inline fn reclaim(a: *Allocator, at: usize) bool {
        const r = a.rec(at);
        if (r.bits & hollow_bit == 0) return true;
        a.backing.?.commitRange(at, r.size) catch return false;
        r.bits &= ~hollow_bit;
        return true;
    }

    /// Give memory back (over a reserve): what lies above the top past
    /// `keep` bytes, and the inside of every free block of `hollow_min`
    /// or more. Called where a program has just freed a lot (a
    /// collection, a document let go); the region gives back only what
    /// is worth a call (`commit.trim_min`). Returns the bytes given back.
    pub fn trim(a: *Allocator, keep: usize) usize {
        const b = a.backing orelse return 0;
        const before = b.committed;
        _ = b.trimKeep(a.top, a.region.len, keep);
        const first = listOf(hollow_min);
        for (first..n_lists) |l| {
            var at = a.heads[l];
            while (at != nil) : (at = a.rec(at).back) {
                const r = a.rec(at);
                if (r.bits & hollow_bit != 0 or r.size < hollow_min) continue;
                // The record's page and the footer's stay.
                b.decommitRange(at + header_len + 16, r.size - header_len - 16 - 4);
                r.bits |= hollow_bit;
            }
        }
        return before - b.committed;
    }

    /// A heap over a reserve starts over: nothing allocated, every page
    /// past `keep` bytes given back.
    pub fn resetBacked(a: *Allocator, keep: usize) void {
        const b = a.backing.?;
        _ = b.reset(keep);
        a.* = initBacked(b);
    }

    pub fn allocator(a: *Allocator) std.mem.Allocator {
        return .{ .ptr = a, .vtable = &vtable };
    }

    /// Where the region went: the top, the live bytes, and what waits
    /// free by size and the largest free block — what a program that ran
    /// out with bytes to spare was asking for and could not have.
    pub fn report(a: *const Allocator, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        // Free blocks by size: under 128 B, 512 B, 2, 8, 32, 128, 512 KB, 2 MB, more.
        const bounds = [_]usize{ 128, 512, 2 << 10, 8 << 10, 32 << 10, 128 << 10, 512 << 10, 2 << 20, std.math.maxInt(usize) };
        const names = [_][]const u8{ "<128", "<512", "<2K", "<8K", "<32K", "<128K", "<512K", "<2M", ">=2M" };
        var counts: [bounds.len]usize = @splat(0);
        var bytes: [bounds.len]usize = @splat(0);
        var free_total: usize = 0;
        var free_n: usize = 0;
        var largest: usize = 0;
        for (a.heads ++ [1]u32{nil}, 0..) |head, li| {
            // The victim is free and in no list: counted as one more.
            var at = if (li == n_lists) a.victim else head;
            while (at != nil) : (at = if (li == n_lists) nil else a.rec(at).back) {
                const size: usize = a.rec(at).size;
                free_total += size;
                free_n += 1;
                largest = @max(largest, size);
                var i: usize = 0;
                while (size >= bounds[i]) i += 1;
                counts[i] += 1;
                bytes[i] += size;
            }
        }
        w.print("top {d} KB of {d}, live {d} KB, free {d} KB in {d} blocks, largest {d} KB:", .{ a.top / 1024, a.region.len / 1024, a.live / 1024, free_total / 1024, free_n, largest / 1024 }) catch return w.buffered();
        for (counts, 0..) |n, i| {
            if (n == 0) continue;
            w.print(" {s}×{d}={d}K", .{ names[i], n, bytes[i] / 1024 }) catch break;
        }
        return w.buffered();
    }

    /// The bytes the free blocks below the top hold in whole pieces of
    /// `piece` bytes: what an arena taking chunks of that size can still
    /// find there besides the room above the top.
    pub fn freeInPieces(a: *const Allocator, piece: usize) usize {
        var n: usize = 0;
        for (a.heads ++ [1]u32{nil}, 0..) |head, li| {
            var at = if (li == n_lists) a.victim else head;
            while (at != nil) : (at = if (li == n_lists) nil else a.rec(at).back) {
                const size: usize = a.rec(at).size;
                n += size / piece * piece;
            }
        }
        return n;
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn };

    inline fn base(a: *const Allocator) usize {
        return @intFromPtr(a.region.ptr);
    }

    /// The record at a block's start, by its offset.
    inline fn rec(a: *const Allocator, at: usize) *Header {
        return @ptrFromInt(a.base() + at);
    }

    inline fn footer(a: *const Allocator, end: usize) *u32 {
        return @ptrFromInt(a.base() + end - 4);
    }

    fn link(a: *Allocator, at: usize, size: usize) void {
        a.linkAs(at, size, false);
    }

    fn linkAs(a: *Allocator, at: usize, size: usize, hollow: bool) void {
        const l = listOf(size);
        const r = a.rec(at);
        r.* = .{ .back = a.heads[l], .tag = nil, .bits = free_bit | if (hollow) hollow_bit else 0, .size = @intCast(size) };
        if (a.heads[l] != nil) a.rec(a.heads[l]).tag = @intCast(at);
        a.heads[l] = @intCast(at);
        a.nonempty[l / 64] |= @as(u64, 1) << @intCast(l % 64);
        a.footer(at + size).* = @intCast(size);
    }

    fn unlink(a: *Allocator, at: usize) void {
        if (at == a.victim) {
            a.victim = nil;
            return;
        }
        const r = a.rec(at);
        const next = r.back;
        const prev = r.tag;
        if (next != nil) a.rec(next).tag = prev;
        if (prev != nil) {
            a.rec(prev).back = next;
        } else {
            const l = listOf(r.size);
            a.heads[l] = next;
            if (next == nil) a.nonempty[l / 64] &= ~(@as(u64, 1) << @intCast(l % 64));
        }
    }

    /// The first non-empty list at or after `from`.
    inline fn firstFrom(a: *const Allocator, from: usize) ?usize {
        var wi = from / 64;
        var m = a.nonempty[wi] & (~@as(u64, 0) << @intCast(from % 64));
        while (m == 0) {
            wi += 1;
            if (wi == n_words) return null;
            m = a.nonempty[wi];
        }
        return wi * 64 + @ctz(m);
    }

    /// A block of exactly `size` bytes (a multiple of 16, at least
    /// `min_block`), as an offset, its record's size set (to `size`, or
    /// a little more when the rest would be under a block): see the
    /// header comment for the order.
    inline fn take(a: *Allocator, size: usize) ?usize {
        const g = size / granule;
        if (g < exact_granules) {
            // An exact list's head fits as it is: no split.
            const at = a.heads[g];
            if (at != nil) {
                const next = a.rec(at).back;
                a.heads[g] = next;
                if (next != nil) a.rec(next).tag = nil else a.nonempty[0] &= ~(@as(u64, 1) << @intCast(g));
                // A free block never ends at the top.
                a.rec(at + size).bits &= ~prev_free_bit;
                return at;
            }
        }
        // The victim is never hollow: it is in no list `trim` walks.
        if (size <= victim_max and a.victim != nil) {
            const at: usize = a.victim;
            const have: usize = a.rec(at).size;
            if (have >= size) {
                a.victim = nil;
                a.carve(at, have, size, true);
                return at;
            }
        }
        return a.takeSlow(size);
    }

    fn takeSlow(a: *Allocator, size: usize) ?usize {
        if (listFitting(size)) |l0| if (a.firstFrom(l0)) |l| {
            const at = a.heads[l];
            if (a.reclaim(at)) {
                a.unlink(at);
                a.carve(at, a.rec(at).size, size, size <= victim_max);
                return at;
            }
        };
        if (size <= a.region.len - a.top and a.grow(a.top + size)) {
            const at = a.top;
            a.top += size;
            a.rec(at).size = @intCast(size);
            return at;
        }
        const l = listOf(size);
        if (l < n_lists) {
            var at = a.heads[l];
            while (at != nil) : (at = a.rec(at).back) if (a.rec(at).size >= size and a.reclaim(at)) {
                a.unlink(at);
                a.carve(at, a.rec(at).size, size, false);
                return at;
            };
        }
        // The victim, when it was too small for the fast path's turn
        // but is the one block that fits (a large request).
        if (a.victim != nil and a.rec(a.victim).size >= size) {
            const at: usize = a.victim;
            a.victim = nil;
            a.carve(at, a.rec(at).size, size, false);
            return at;
        }
        return null;
    }

    /// The free block at `at` (`have` bytes, in no list, its own
    /// predecessor live) becomes a live block of `size`; the rest, when
    /// there is a block's worth, a free block after it — the victim
    /// (the old one listed) for a small request, else listed.
    inline fn carve(a: *Allocator, at: usize, have: usize, size: usize, to_victim: bool) void {
        const r = a.rec(at);
        const rest = have - size;
        if (rest >= min_block) {
            r.size = @intCast(size);
            // What follows the rest already knows its predecessor is free.
            if (to_victim) {
                if (a.victim != nil) a.link(a.victim, a.rec(a.victim).size);
                a.victim = @intCast(at + size);
                const vr = a.rec(at + size);
                vr.bits = free_bit;
                vr.size = @intCast(rest);
                a.footer(at + have).* = @intCast(rest);
            } else a.link(at + size, rest);
        } else {
            r.size = @intCast(have);
            a.rec(at + have).bits &= ~prev_free_bit;
        }
        r.bits = 0;
    }

    /// Bytes [at, at+size) given back: merged with a free block either
    /// side, lowering the top when they end there, else listed.
    fn release(a: *Allocator, at_in: usize, size_in: usize, prev_free: bool) void {
        var at = at_in;
        var size = size_in;
        const end = at + size;
        // A neighbour given back inside makes the merged block so.
        var hollow = false;
        if (end != a.top) {
            const nr = a.rec(end);
            if (nr.bits & free_bit != 0) {
                hollow = nr.bits & hollow_bit != 0;
                a.unlink(end);
                size += nr.size;
            }
        }
        if (prev_free) {
            const psize = a.footer(at).*;
            at -= psize;
            if (a.rec(at).bits & hollow_bit != 0) hollow = true;
            a.unlink(at);
            size += psize;
        }
        if (at + size == a.top) {
            a.top = at;
            if (hollow) a.backing.?.fell(at);
            return;
        }
        a.linkAs(at, size, hollow);
        a.rec(at + size).bits |= prev_free_bit;
    }

    fn blockSize(need: usize) ?usize {
        const size = @max(min_block, (need + granule - 1) & ~(granule - 1));
        return if (size >= nil) null else size;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const a: *Allocator = @ptrCast(@alignCast(ctx));
        const al = alignment.toByteUnits();
        // Room for the header, the payload, and moving the payload up to
        // its alignment when that is more than the block's own 16.
        const slack: usize = if (al > granule) al else 0;
        if (len > std.math.maxInt(u32)) return null;
        const size = blockSize(header_len + len + slack) orelse return null;
        const at = a.take(size) orelse return null;
        const block = a.base() + at;
        const r = a.rec(at);
        const got: u32 = r.size;
        r.* = .{ .back = 0, .tag = 0, .bits = 0, .size = got };
        a.live += got;
        if (slack == 0) return @ptrFromInt(block + header_len);
        const payload = alignment.forward(block + header_len);
        const back: u32 = @intCast(payload - header_len - block);
        if (back != 0) {
            const h: *Header = @ptrFromInt(payload - header_len);
            h.* = .{ .back = back, .tag = 0, .bits = 0, .size = got };
        }
        return @ptrFromInt(payload);
    }

    inline fn headerOf(ptr: [*]u8) *Header {
        return @ptrFromInt(@intFromPtr(ptr) - header_len);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const a: *Allocator = @ptrCast(@alignCast(ctx));
        const h = headerOf(memory.ptr);
        const at = h.block() - a.base();
        const r = a.rec(at);
        const old: usize = r.size;
        if (new_len > std.math.maxInt(u32)) return false;
        const size = blockSize(@intFromPtr(memory.ptr) - h.block() + new_len) orelse return false;
        var got: usize = undefined;
        if (size <= old) {
            // A shrink gives its tail back when there is a block's worth.
            if (old - size < min_block) return true;
            got = size;
            a.release(at + size, old - size, false);
        } else if (at + old == a.top) {
            // The newest block grows by taking the bytes after it — what
            // a list being built gets from a bump allocator, without the copy.
            if (size - old > a.region.len - a.top) return false;
            if (!a.grow(at + size)) return false;
            a.top = at + size;
            got = size;
        } else {
            const nr = a.rec(at + old);
            if (nr.bits & free_bit == 0 or old + nr.size < size) return false;
            if (!a.reclaim(at + old)) return false;
            const have = old + nr.size;
            a.unlink(at + old);
            if (have - size >= min_block) {
                got = size;
                a.link(at + size, have - size);
            } else {
                got = have;
                if (at + have != a.top) a.rec(at + have).bits &= ~prev_free_bit;
            }
        }
        a.live = a.live - old + got;
        r.size = @intCast(got);
        h.size = @intCast(got);
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resizeFn(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const a: *Allocator = @ptrCast(@alignCast(ctx));
        const at = headerOf(memory.ptr).block() - a.base();
        const r = a.rec(at);
        const size: usize = r.size;
        a.live -= size;
        a.release(at, size, r.bits & prev_free_bit != 0);
    }

    /// Walk every block from the region's start to the top and check
    /// the records agree with the lists (tests).
    fn verify(a: *const Allocator) !void {
        var at: usize = 0;
        var prev_free = false;
        var free_seen: usize = 0;
        var live_seen: usize = 0;
        while (at < a.top) {
            const r = a.rec(at);
            try std.testing.expect(r.size >= min_block and r.size % granule == 0);
            try std.testing.expectEqual(prev_free, r.bits & prev_free_bit != 0);
            const is_free = r.bits & free_bit != 0;
            if (a.backing) |bk| {
                // Over a reserve: every byte of a block is committed but
                // the inside of a hollow one.
                if (is_free and r.bits & hollow_bit != 0) {
                    try std.testing.expect(bk.isCommitted(at) and bk.isCommitted(at + r.size - 4));
                } else {
                    var p = at & ~(commit.page - 1);
                    while (p < at + r.size) : (p += commit.page) try std.testing.expect(bk.isCommitted(p));
                }
            }
            if (is_free) {
                try std.testing.expect(!prev_free);
                try std.testing.expectEqual(r.size, a.footer(at + r.size).*);
                free_seen += 1;
            } else live_seen += r.size;
            prev_free = is_free;
            at += r.size;
        }
        try std.testing.expectEqual(a.top, at);
        try std.testing.expect(!prev_free);
        try std.testing.expectEqual(a.live, live_seen);
        var listed: usize = 0;
        for (a.heads, 0..) |head, l| {
            try std.testing.expectEqual(head != nil, a.nonempty[l / 64] & (@as(u64, 1) << @intCast(l % 64)) != 0);
            var f = head;
            var prev: u32 = nil;
            while (f != nil) : (f = a.rec(f).back) {
                try std.testing.expectEqual(prev, a.rec(f).tag);
                try std.testing.expectEqual(l, listOf(a.rec(f).size));
                prev = f;
                listed += 1;
            }
        }
        if (a.victim != nil) {
            try std.testing.expect(a.rec(a.victim).bits & free_bit != 0);
            listed += 1;
        }
        try std.testing.expectEqual(free_seen, listed);
    }
};

test "heapalloc: the standard allocator suite" {
    const region = try std.testing.allocator.alignedAlloc(u8, .@"16", 8 << 20);
    defer std.testing.allocator.free(region);
    var a = Allocator.init(region);
    try std.heap.testAllocator(a.allocator());
    try std.heap.testAllocatorAligned(a.allocator());
    try std.heap.testAllocatorLargeAlignment(a.allocator());
    try std.heap.testAllocatorAlignedShrink(a.allocator());
    try a.verify();
    try std.testing.expectEqual(@as(usize, 0), a.live);
}

test "heapalloc: the lists' bounds" {
    // A larger block never waits in an earlier list, and every block in
    // a request's fitting list holds it: the list before holds a size
    // one granule short, and the fitting one is at most one list on.
    var size: usize = min_block;
    var last: usize = 0;
    while (size < 512 << 20) : (size += if (size < 4 << 20) granule else (size / 97) & ~(granule - 1)) {
        const l = listOf(size);
        try std.testing.expect(l < n_lists and l >= last);
        last = l;
        const f = listFitting(size).?;
        try std.testing.expect(f == l or f == l + 1);
        if (size > min_block) try std.testing.expect(listOf(size - granule) < f);
    }
    try std.testing.expectEqual(@as(usize, 2), listOf(32));
    try std.testing.expectEqual(@as(usize, 31), listOf(496));
    try std.testing.expectEqual(@as(usize, 32), listOf(512));
    try std.testing.expect(listOf(0xffff_fff0) < n_lists);
}

test "heapalloc: freed blocks come back, and the region's end is the limit" {
    const region = try std.testing.allocator.alignedAlloc(u8, .@"16", 256 << 10);
    defer std.testing.allocator.free(region);
    var a = Allocator.init(region);
    const al = a.allocator();
    // A doubling list: every old buffer is reused by a later one.
    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(al);
    var i: u64 = 0;
    while (i < 2000) : (i += 1) try list.append(al, i);
    try std.testing.expectEqual(@as(u64, 1999), list.items[1999]);
    const top_after = a.top;
    var other: std.ArrayList(u64) = .empty;
    defer other.deinit(al);
    i = 0;
    while (i < 2000) : (i += 1) try other.append(al, i);
    // The second list took the first's freed growth blocks; the region
    // grew by one block only, the final one (the first list keeps its own).
    try std.testing.expect(a.top - top_after <= 32768);
    // A list built alone grows in place at the top: no block per step.
    var alone = Allocator.init(region[128 << 10 ..]);
    var l3: std.ArrayList(u64) = .empty;
    defer l3.deinit(alone.allocator());
    i = 0;
    while (i < 2000) : (i += 1) try l3.append(alone.allocator(), i);
    try std.testing.expect(alone.top <= 32768);
    // Out of memory is an error, not a fault.
    try std.testing.expectError(error.OutOfMemory, al.alloc(u8, 1 << 20));
    const before = a.live;
    const p = try al.alloc(u8, 100);
    try std.testing.expect(a.live > before);
    al.free(p);
    try std.testing.expectEqual(before, a.live);
    try a.verify();
}

test "heapalloc: arena chunks and doubling lists do not partition the region" {
    const region = try std.testing.allocator.alignedAlloc(u8, .@"16", 16 << 20);
    defer std.testing.allocator.free(region);
    var a = Allocator.init(region);
    const al = a.allocator();
    // Ten compiles' worth of arena chunks (the arena grows them by
    // half again each time; ten megabytes a round, freed together),
    // each round leaving a little live behind: the class-ladder
    // allocator ran out on the third round.
    var kept: std.ArrayList([]u8) = .empty;
    defer kept.deinit(std.testing.allocator);
    for (0..10) |_| {
        var arena = std.heap.ArenaAllocator.init(al);
        _ = try arena.allocator().alloc(u8, 512 << 10);
        _ = try arena.allocator().alloc(u8, 1 << 20);
        _ = try arena.allocator().alloc(u8, 2 << 20);
        try kept.append(std.testing.allocator, try al.alloc(u8, 100 << 10));
        arena.deinit();
    }
    // Two lists doubling in turn, 200 KB each in the end.
    var l1: std.ArrayList(u64) = .empty;
    var l2: std.ArrayList(u64) = .empty;
    defer l1.deinit(al);
    defer l2.deinit(al);
    for (0..25_000) |i| {
        try l1.append(al, i);
        try l2.append(al, i);
    }
    // A large free block in the middle merges with the ones around it.
    const x = try al.alloc(u8, 300 << 10);
    const y = try al.alloc(u8, 300 << 10);
    const z = try al.alloc(u8, 300 << 10);
    _ = try al.alloc(u8, 16);
    al.free(x);
    al.free(z);
    al.free(y);
    const top_before = a.top;
    const big = try al.alloc(u8, 850 << 10);
    try std.testing.expectEqual(top_before, a.top);
    al.free(big);
    for (kept.items) |k| al.free(k);
    try a.verify();
}

test "heapalloc: small blocks freed among survivors serve a third of the region" {
    const region = try std.testing.allocator.alignedAlloc(u8, .@"16", 4 << 20);
    defer std.testing.allocator.free(region);
    var a = Allocator.init(region);
    const al = a.allocator();
    // The region filled with small blocks of every size, 24 to 4000
    // bytes, until it refuses.
    var blocks: std.ArrayList([]u8) = .empty;
    defer blocks.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x4ea9);
    const rnd = prng.random();
    while (true) {
        const len = rnd.intRangeAtMost(usize, 24, 4000);
        const p = al.alloc(u8, len) catch break;
        try blocks.append(std.testing.allocator, p);
    }
    try std.testing.expect(a.top + 4096 > region.len);
    // All freed but scattered survivors (one in fifty: what a page's
    // long-lived shapes and atoms look like among a compile's churn),
    // except across the middle two-fifths, where the churn was alone.
    var survivors: std.ArrayList([]u8) = .empty;
    defer survivors.deinit(std.testing.allocator);
    for (blocks.items, 0..) |b, i| {
        const off = @intFromPtr(b.ptr) - @intFromPtr(region.ptr);
        const middle = off > region.len * 3 / 10 and off < region.len * 7 / 10;
        if (i % 50 == 0 and !middle) {
            try survivors.append(std.testing.allocator, b);
            continue;
        }
        al.free(b);
    }
    try a.verify();
    // A third of the region in one block: the slab allocator had these
    // bytes free as thousands of class blocks and refused it.
    const third = try al.alloc(u8, region.len / 3);
    try a.verify();
    al.free(third);
    for (survivors.items) |b| al.free(b);
    try std.testing.expectEqual(@as(usize, 0), a.top);
}

test "heapalloc: thousands of 2-4 KB blocks freed, then one megabyte" {
    const region = try std.testing.allocator.alignedAlloc(u8, .@"16", 8 << 20);
    defer std.testing.allocator.free(region);
    var a = Allocator.init(region);
    const al = a.allocator();
    // Three megabytes of 2-4 KB blocks (one in 512 kept), then the
    // rest of the region filled with blocks that stay.
    var churn: std.ArrayList([]u8) = .empty;
    defer churn.deinit(std.testing.allocator);
    var keep: std.ArrayList([]u8) = .empty;
    defer keep.deinit(std.testing.allocator);
    var i: usize = 0;
    while (a.top < 3 << 20) : (i += 1) {
        const p = try al.alloc(u8, 2000 + (i * 1013) % 2080);
        try (if (i % 512 == 511) &keep else &churn).append(std.testing.allocator, p);
    }
    while (al.alloc(u8, 3000)) |p| try keep.append(std.testing.allocator, p) else |_| {}
    try std.testing.expect(churn.items.len > 700);
    for (churn.items) |p| al.free(p);
    try a.verify();
    const mb = try al.alloc(u8, 1 << 20);
    @memset(mb, 0xa5);
    al.free(mb);
    for (keep.items) |k| al.free(k);
    try std.testing.expectEqual(@as(usize, 0), a.live);
    try std.testing.expectEqual(@as(usize, 0), a.top);
}

test "heapalloc: random allocations, resizes and frees never overlap" {
    const region = try std.testing.allocator.alignedAlloc(u8, .@"16", 2 << 20);
    defer std.testing.allocator.free(region);
    var a = Allocator.init(region);
    const al = a.allocator();
    const Live = struct { mem: []u8, fill: u8, alignment: Alignment };
    var shadow: std.ArrayList(Live) = .empty;
    defer shadow.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var ops: usize = 0;
    while (ops < 60_000) : (ops += 1) {
        const roll = rnd.uintLessThan(u32, 100);
        if (roll < 50 or shadow.items.len == 0) {
            const len: usize = switch (rnd.uintLessThan(u32, 10)) {
                0...5 => rnd.intRangeAtMost(usize, 1, 200),
                6...8 => rnd.intRangeAtMost(usize, 200, 5000),
                else => rnd.intRangeAtMost(usize, 5000, 120_000),
            };
            const alignment: Alignment = if (rnd.uintLessThan(u32, 20) == 0) .@"64" else .@"8";
            const p = al.rawAlloc(len, alignment, 0) orelse continue;
            try std.testing.expect(alignment.check(@intFromPtr(p)));
            const fill: u8 = @truncate(ops);
            @memset(p[0..len], fill);
            try shadow.append(std.testing.allocator, .{ .mem = p[0..len], .fill = fill, .alignment = alignment });
        } else if (roll < 70) {
            const i = rnd.uintLessThan(usize, shadow.items.len);
            const s = &shadow.items[i];
            const new_len = if (rnd.boolean()) s.mem.len / 2 + 1 else s.mem.len * 2 + 7;
            if (al.rawResize(s.mem, s.alignment, new_len, 0)) {
                if (new_len > s.mem.len) @memset(s.mem.ptr[s.mem.len..new_len], s.fill);
                s.mem = s.mem.ptr[0..new_len];
            }
        } else {
            const i = rnd.uintLessThan(usize, shadow.items.len);
            const s = shadow.swapRemove(i);
            for (s.mem) |b| try std.testing.expectEqual(s.fill, b);
            al.rawFree(s.mem, s.alignment, 0);
        }
        if (ops % 4096 == 0) {
            try a.verify();
            // No two live blocks overlap, and each still holds its fill.
            const items = shadow.items;
            std.mem.sort(Live, items, {}, struct {
                fn lt(_: void, x: Live, y: Live) bool {
                    return @intFromPtr(x.mem.ptr) < @intFromPtr(y.mem.ptr);
                }
            }.lt);
            for (items, 0..) |s, k| {
                for (s.mem) |b| try std.testing.expectEqual(s.fill, b);
                if (k > 0) try std.testing.expect(@intFromPtr(items[k - 1].mem.ptr) + items[k - 1].mem.len + header_len <= @intFromPtr(s.mem.ptr));
            }
        }
    }
    for (shadow.items) |s| {
        for (s.mem) |b| try std.testing.expectEqual(s.fill, b);
        al.rawFree(s.mem, s.alignment, 0);
    }
    try a.verify();
    try std.testing.expectEqual(@as(usize, 0), a.live);
    try std.testing.expectEqual(@as(usize, 0), a.top);
}

test "heapalloc: over a reserve it commits as the top grows, is refused like a full region, and gives back" {
    const host = commit.host;
    host.clear();
    defer host.clear();
    const bytes = 32 << 20;
    const mem = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(commit.page), bytes);
    defer std.testing.allocator.free(mem);
    var bits: [commit.Region.bitsFor(bytes)]u64 = undefined;
    var region = commit.Region.init(mem, &bits, &host.ops);
    var a = Allocator.initBacked(&region);
    const al = a.allocator();
    // Small and large blocks: committed as the top passes.
    var blocks: [64][]u8 = undefined;
    for (&blocks, 0..) |*b, i| {
        b.* = try al.alloc(u8, if (i % 4 == 0) (1536 << 10) else 3000);
        @memset(b.*, @truncate(i));
    }
    try a.verify();
    try std.testing.expect(region.committed >= a.top and region.committed < a.top + 2 * commit.default_step);
    // Refused: the heap's ordinary out of memory, nothing changed.
    host.limit = host.committed;
    const top = a.top;
    try std.testing.expectError(error.OutOfMemory, al.alloc(u8, 4 << 20));
    try std.testing.expectEqual(top, a.top);
    try std.testing.expectEqual(@as(?commit.Refusal, commit.Refusal.AccountFull), region.last_refusal);
    host.limit = std.math.maxInt(usize);
    // Free the large blocks: each a large free block among small ones.
    for (blocks, 0..) |b, i| if (i % 4 == 0 and i != 60) al.free(b);
    const before = region.committed;
    const gone = a.trim(commit.default_step);
    try std.testing.expect(gone > 10 << 20);
    try std.testing.expectEqual(before - gone, region.committed);
    try std.testing.expectEqual(host.committed, region.committed);
    try a.verify();
    // A hollow block taken again: committed first, and every byte usable.
    const again = try al.alloc(u8, 1 << 20);
    @memset(again, 0x5a);
    try a.verify();
    // Neighbours freed beside a hollow block merge into a hollow block.
    for (blocks, 0..) |b, i| if (i % 4 != 0 and i < 32) al.free(b);
    try a.verify();
    const big = try al.alloc(u8, 6 << 20);
    @memset(big, 1);
    try a.verify();
    // Everything freed: the top falls through hollow blocks to zero, and
    // growth from there commits them again.
    al.free(big);
    al.free(again);
    for (blocks, 0..) |b, i| if (i % 4 != 0 and i >= 32 or i == 60) al.free(b);
    try std.testing.expectEqual(@as(usize, 0), a.top);
    const whole = try al.alloc(u8, 20 << 20);
    @memset(whole, 2);
    try a.verify();
    al.free(whole);
    a.resetBacked(0);
    try std.testing.expectEqual(@as(usize, 0), region.committed);
    try std.testing.expectEqual(@as(usize, 0), host.committed);
}
