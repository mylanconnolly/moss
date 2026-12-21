//! A chunk pool: a general allocator over one static buffer, for
//! userspace programs that need to give memory back (msh's interpreter
//! boxes). Fixed-size chunks, first fit for a run of them, freed by
//! clearing their marks; nothing is ever handed to the kernel. Simple
//! rather than fast — the interpreter allocates a box per binding, not
//! per value, so the pool sees hundreds of calls per line, not millions.

const std = @import("std");
const commit = @import("commit.zig");

/// A pool whose chunks are its own static buffer, all of it charged
/// with the program's image.
pub fn Pool(comptime chunk: usize, comptime nchunks: usize) type {
    return PoolOver(chunk, nchunks, false);
}

/// A pool over a reserved region (`commit.Region`, set in `region`
/// before the first allocation): the chunks are committed as the
/// highest chunk ever used rises (`peak`), so a program is charged for
/// the boxes it has had, not the pool's ceiling. A refused commit is
/// the allocation's out of memory (`refused_commit` says so). `cap`
/// may hold the pool below `nchunks` (a ceiling chosen at run time).
/// The `refused_commit` optional's null is zero, as every default is:
/// a pool static is all zero and stays in .bss.
pub fn Grown(comptime chunk: usize, comptime nchunks: usize) type {
    return PoolOver(chunk, nchunks, true);
}

fn PoolOver(comptime chunk: usize, comptime nchunks: usize, comptime grown: bool) type {
    return struct {
        const Self = @This();
        pub const bytes = chunk * nchunks;

        buf: if (grown) void else [chunk * nchunks]u8 align(16) = if (grown) {} else undefined,
        region: if (grown) ?*commit.Region else void = if (grown) null else {},
        /// The chunks this pool may use: all of them when 0 (zero, so a
        /// pool static stays in .bss and out of the image's bytes).
        cap: usize = 0,
        /// The last refusal was the region's commit, not a full pool.
        refused_commit: if (grown) ?commit.Refusal else void = if (grown) null else {},
        used: [nchunks]bool = [_]bool{false} ** nchunks,
        /// High-water mark, for the host's curiosity.
        peak: usize = 0,
        /// What the last refused request wanted and the longest free run
        /// there was: a host's out-of-memory report reads these.
        last_refused: usize = 0,
        last_free_run: usize = 0,
        /// How many chunks were in use at that refusal (a report after
        /// a teardown would otherwise count what the teardown freed).
        last_busy: usize = 0,
        /// No chunk below this is free: where a search begins. Every
        /// search began at the first chunk, and a program that keeps
        /// half the pool (a browser's state and its pages) paid for
        /// walking that half at each of the hundreds of boxes a
        /// redraw makes: a keystroke took several times what it
        /// should, and a drill ran out of its minute (2026-12-09).
        low: usize = 0,

        pub fn allocator(self: *Self) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &vtable };
        }

        const vtable = std.mem.Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

        fn chunksFor(len: usize) usize {
            return @max(1, (len + chunk - 1) / chunk);
        }

        fn usable(self: *const Self) usize {
            return if (self.cap == 0) nchunks else @min(self.cap, nchunks);
        }

        fn base(self: *Self) [*]u8 {
            return if (grown) self.region.?.mem.ptr else &self.buf;
        }

        fn indexOf(self: *Self, ptr: [*]u8) usize {
            return (@intFromPtr(ptr) - @intFromPtr(self.base())) / chunk;
        }

        /// Chunks [0, end) are usable: committed, for a grown pool.
        inline fn reach(self: *Self, end: usize) bool {
            if (!grown) return true;
            self.region.?.ensureLow(end * chunk) catch |e| {
                self.refused_commit = e;
                return false;
            };
            return true;
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (alignment.toByteUnits() > chunk) return null;
            const n = chunksFor(len);
            const top = self.usable();
            while (self.low < top and self.used[self.low]) self.low += 1;
            var i: usize = self.low;
            var longest: usize = 0;
            while (i + n <= top) {
                var run: usize = 0;
                while (run < n and !self.used[i + run]) run += 1;
                if (run == n) {
                    if (!self.reach(i + n)) {
                        self.last_refused = n;
                        self.last_free_run = longest;
                        return null;
                    }
                    @memset(self.used[i .. i + n], true);
                    self.peak = @max(self.peak, i + n);
                    if (i == self.low) self.low = i + n;
                    return self.base() + i * chunk;
                }
                longest = @max(longest, run);
                i += run + 1;
            }
            self.last_refused = n;
            self.last_free_run = longest;
            var busy: usize = 0;
            for (self.used) |u| if (u) {
                busy += 1;
            };
            self.last_busy = busy;
            return null;
        }

        fn resize(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const i = self.indexOf(memory.ptr);
            const old = chunksFor(memory.len);
            const new = chunksFor(new_len);
            if (new <= old) {
                @memset(self.used[i + new .. i + old], false);
                if (new < old) self.low = @min(self.low, i + new);
                return true;
            }
            if (i + new > self.usable()) return false;
            for (self.used[i + old .. i + new]) |u| if (u) return false;
            if (!self.reach(i + new)) return false;
            @memset(self.used[i + old .. i + new], true);
            self.peak = @max(self.peak, i + new);
            return true;
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
        }

        fn free(ctx: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const i = self.indexOf(memory.ptr);
            @memset(self.used[i .. i + chunksFor(memory.len)], false);
            self.low = @min(self.low, i);
        }
    };
}

test "pool: allocate, free, reuse, grow in place" {
    const P = Pool(64, 16);
    const p = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(p);
    p.* = .{};
    const a = p.allocator();
    const x = try a.alloc(u8, 100); // 2 chunks
    const y = try a.alloc(u8, 10); // 1 chunk
    try std.testing.expectEqual(@as(usize, 3), p.peak);
    a.free(x);
    const z = try a.alloc(u8, 64); // reuses x's first chunk
    try std.testing.expectEqual(@intFromPtr(x.ptr), @intFromPtr(z.ptr));
    try std.testing.expect(a.resize(z, 128)); // grows into x's second chunk
    const z2: []u8 = z.ptr[0..128];
    try std.testing.expect(!a.resize(z2, 200)); // y is in the way
    a.free(y);
    a.free(z2);
    try std.testing.expect(a.alloc(u8, 64 * 17) == error.OutOfMemory);
    var arena = std.heap.ArenaAllocator.init(a);
    _ = try arena.allocator().alloc(u8, 300);
    arena.deinit();
    for (p.used) |u| try std.testing.expect(!u);
}

test "pool: a search begins where the free chunks do" {
    const P = Pool(64, 64);
    const p = try std.testing.allocator.create(P);
    defer std.testing.allocator.destroy(p);
    p.* = .{};
    const a = p.allocator();
    var held: [40][]u8 = undefined;
    for (&held) |*h| h.* = try a.alloc(u8, 64);
    try std.testing.expectEqual(@as(usize, 40), p.low);
    // A hole lower down is found again, and filled first.
    a.free(held[7]);
    try std.testing.expectEqual(@as(usize, 7), p.low);
    const again = try a.alloc(u8, 10);
    try std.testing.expectEqual(@intFromPtr(held[7].ptr), @intFromPtr(again.ptr));
    // A run that does not fit the first hole goes further on, and the
    // hole is still where the next small one goes.
    a.free(again);
    const two = try a.alloc(u8, 100);
    try std.testing.expectEqual(@as(usize, 40), (@intFromPtr(two.ptr) - @intFromPtr(&p.buf)) / 64);
    try std.testing.expectEqual(@as(usize, 7), p.low);
    const small = try a.alloc(u8, 1);
    try std.testing.expectEqual(@intFromPtr(held[7].ptr), @intFromPtr(small.ptr));
    a.free(small);
    a.free(two);
    for (held[0..7]) |h| a.free(h);
    for (held[8..]) |h| a.free(h);
    for (p.used) |u| try std.testing.expect(!u);
    try std.testing.expectEqual(@as(usize, 0), p.low);
}

test "pool: a grown pool commits as its peak rises, and a refusal is its out of memory" {
    commit.host.clear();
    defer commit.host.clear();
    const P = Grown(256, 64);
    const mem = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(commit.page), P.bytes);
    defer std.testing.allocator.free(mem);
    var bits: [commit.Region.bitsFor(P.bytes)]u64 = undefined;
    var r = commit.Region.init(mem, &bits, &commit.host.ops);
    r.step = commit.page;
    var p: P = .{ .region = &r };
    const a = p.allocator();
    const x = try a.alloc(u8, 100);
    try std.testing.expectEqual(commit.page, r.committed);
    @memset(x, 1);
    // Sixteen chunks a page: the seventeenth commits the next.
    var held: [16][]u8 = undefined;
    for (&held) |*h| h.* = try a.alloc(u8, 256);
    try std.testing.expectEqual(2 * commit.page, r.committed);
    // Refused by the account: null, nothing marked used, and said why.
    commit.host.limit = r.committed;
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 16 * 256));
    try std.testing.expectEqual(@as(?commit.Refusal, commit.Refusal.AccountFull), p.refused_commit);
    try std.testing.expectEqual(@as(usize, 17), p.peak);
    // A run inside what is committed still fits.
    a.free(held[3]);
    _ = try a.alloc(u8, 200);
    commit.host.limit = std.math.maxInt(usize);
    // The cap holds the pool below its ceiling.
    p.cap = 20;
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 4 * 256));
}
