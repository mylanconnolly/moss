//! A chunk pool: a general allocator over one static buffer, for
//! userspace programs that need to give memory back (msh's interpreter
//! boxes). Fixed-size chunks, first fit for a run of them, freed by
//! clearing their marks; nothing is ever handed to the kernel. Simple
//! rather than fast — the interpreter allocates a box per binding, not
//! per value, so the pool sees hundreds of calls per line, not millions.

const std = @import("std");

pub fn Pool(comptime chunk: usize, comptime nchunks: usize) type {
    return struct {
        const Self = @This();

        buf: [chunk * nchunks]u8 align(16) = undefined,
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

        fn indexOf(self: *Self, ptr: [*]u8) usize {
            return (@intFromPtr(ptr) - @intFromPtr(&self.buf)) / chunk;
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (alignment.toByteUnits() > chunk) return null;
            const n = chunksFor(len);
            while (self.low < nchunks and self.used[self.low]) self.low += 1;
            var i: usize = self.low;
            var longest: usize = 0;
            while (i + n <= nchunks) {
                var run: usize = 0;
                while (run < n and !self.used[i + run]) run += 1;
                if (run == n) {
                    @memset(self.used[i .. i + n], true);
                    self.peak = @max(self.peak, i + n);
                    if (i == self.low) self.low = i + n;
                    return @ptrCast(&self.buf[i * chunk]);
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
            if (i + new > nchunks) return false;
            for (self.used[i + old .. i + new]) |u| if (u) return false;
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
