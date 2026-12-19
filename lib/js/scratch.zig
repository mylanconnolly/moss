//! A scratch arena for a compile: chunks of one size from a child
//! allocator, freed together, in the order they came. The standard
//! arena grows each chunk by half again, so its chunks add up to about
//! three times what is live, and on the page's layout stack — which
//! gives memory back only in order — that was the peak: a page ran out
//! of memory compiling with its heaps a fifth used (2026-09-28). Here
//! the peak is what is live plus one chunk. A request bigger than a
//! chunk gets a chunk of its own. The newest allocation grows in place
//! when there is room, as a list being built wants.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const ChunkArena = struct {
    child: Allocator,
    chunk_size: usize,
    /// The newest chunk; each chunk's header names the one before it,
    /// so the arena keeps no list of its own — on a stack child a list
    /// above the chunks kept every chunk from going back (a page ran
    /// out of memory compiling after a few dozen compiles, 2026-09-28).
    top: ?*Header = null,
    /// The newest chunk's fill, header included.
    end: usize = 0,
    /// Bytes held from the child, now and at the most.
    held_now: usize = 0,
    peak: usize = 0,
    /// One chunk of the usual size a reset gave up, kept for the next
    /// allocation: a pre-parse drops a body's chunks and the next body
    /// wants one at once (counted in `held_now` while kept).
    spare: ?*Header = null,

    const Header = struct { prev: ?*Header, len: usize };
    const header_len: usize = 32;

    pub fn init(child: Allocator, chunk_size: usize) ChunkArena {
        return .{ .child = child, .chunk_size = chunk_size };
    }

    /// Every chunk back to the child, newest first (a stack child
    /// wants that order).
    pub fn deinit(a: *ChunkArena) void {
        var cur = a.top;
        while (cur) |h| {
            const prev = h.prev;
            a.giveBack(h);
            cur = prev;
        }
        a.top = null;
        if (a.spare) |h| a.giveBack(h);
        a.spare = null;
    }

    /// A chunk back to the child. Through `rawFree`: `Allocator.free`
    /// first fills the bytes with 0xAA in a safe build, and a compile's
    /// chunks are 64 KB each — the fills were a fifth of the front end's
    /// time on the host (2026-12-18, the native profiler). Nothing reads
    /// a chunk after it is given back, so the fill guards nothing here.
    fn giveBack(a: *ChunkArena, h: *Header) void {
        const bytes: [*]u8 = @ptrCast(h);
        a.child.rawFree(bytes[0..h.len], .@"16", @returnAddress());
    }

    pub fn allocator(a: *ChunkArena) Allocator {
        return .{ .ptr = a, .vtable = &vtable };
    }

    /// A point to come back to: what was allocated after it goes back
    /// to the child (the parser drops a function body it has summarised).
    pub const Mark = struct { top: ?*Header, end: usize };
    pub fn mark(a: *const ChunkArena) Mark {
        return .{ .top = a.top, .end = a.end };
    }
    /// Free every chunk made since `m` and rewind the one it was in.
    pub fn reset(a: *ChunkArena, m: Mark) void {
        while (a.top != m.top) {
            const h = a.top.?;
            const prev = h.prev;
            if (a.spare == null and h.len == a.chunk_size) {
                a.spare = h;
            } else {
                a.held_now -= h.len;
                a.giveBack(h);
            }
            a.top = prev;
        }
        a.end = m.end;
    }

    /// Bytes held from the child right now: every chunk, whole.
    pub fn held(a: *const ChunkArena) usize {
        var n: usize = 0;
        var cur = a.top;
        while (cur) |h| : (cur = h.prev) n += h.len;
        if (a.spare) |h| n += h.len;
        return n;
    }

    const vtable: Allocator.VTable = .{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn };

    fn chunkBytes(h: *Header) [*]u8 {
        return @ptrCast(h);
    }

    fn allocFn(ctx: *anyopaque, n: usize, alignment: Alignment, _: usize) ?[*]u8 {
        const a: *ChunkArena = @ptrCast(@alignCast(ctx));
        if (a.top) |h| {
            const base = @intFromPtr(h);
            const start = alignment.forward(base + a.end) - base;
            if (start + n <= h.len) {
                a.end = start + n;
                return chunkBytes(h) + start;
            }
        }
        const need = header_len + n + alignment.toByteUnits();
        if (a.spare) |h| if (need <= h.len) {
            a.spare = null;
            h.prev = a.top;
            a.top = h;
            const start = alignment.forward(@intFromPtr(h) + header_len) - @intFromPtr(h);
            a.end = start + n;
            return chunkBytes(h) + start;
        };
        var size = @max(a.chunk_size, need);
        // A heap a long-lived page has fragmented may have no run of the
        // usual chunk's size but many smaller ones: halve down to what
        // this allocation needs before giving up (Reddit's front page
        // refused a 64 KB chunk with 10 MB free in runs of 2 to 4 KB).
        // `rawAlloc`, not `alignedAlloc`: the latter fills the chunk with
        // 0xAA in a safe build (see `giveBack`).
        const chunk = while (true) {
            if (a.child.rawAlloc(size, .@"16", @returnAddress())) |c| break c[0..size];
            if (size == need) return null;
            size = @max(need, size / 2);
        };
        const h: *Header = @ptrCast(@alignCast(chunk.ptr));
        h.* = .{ .prev = a.top, .len = size };
        a.top = h;
        a.held_now += size;
        a.peak = @max(a.peak, a.held_now);
        const start = alignment.forward(@intFromPtr(h) + header_len) - @intFromPtr(h);
        a.end = start + n;
        return chunk.ptr + start;
    }

    fn isLast(a: *ChunkArena, memory: []u8) bool {
        const h = a.top orelse return false;
        return @intFromPtr(memory.ptr) + memory.len == @intFromPtr(h) + a.end;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        const a: *ChunkArena = @ptrCast(@alignCast(ctx));
        if (new_len <= memory.len) {
            if (a.isLast(memory)) a.end -= memory.len - new_len;
            return true;
        }
        if (!a.isLast(memory)) return false;
        const h = a.top.?;
        const start = @intFromPtr(memory.ptr) - @intFromPtr(h);
        if (start + new_len > h.len) return false;
        a.end = start + new_len;
        return true;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resizeFn(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        const a: *ChunkArena = @ptrCast(@alignCast(ctx));
        // Only the newest allocation comes back; the rest waits for deinit.
        if (a.isLast(memory)) a.end -= memory.len;
    }
};

test "scratch: chunks fill in order, the last allocation grows in place, all goes back" {
    var arena = ChunkArena.init(std.testing.allocator, 4096);
    defer arena.deinit();
    const al = arena.allocator();
    var list: std.ArrayList(u64) = .empty;
    for (0..1000) |i| try list.append(al, i);
    try std.testing.expectEqual(@as(u64, 999), list.items[999]);
    const big = try al.alloc(u8, 10_000);
    try std.testing.expectEqual(@as(usize, 10_000), big.len);
    var chunks: usize = 0;
    var cur = arena.top;
    while (cur) |h| : (cur = h.prev) chunks += 1;
    try std.testing.expect(chunks >= 3);
    const small = try al.alloc(u8, 16);
    small[0] = 7;
    try std.heap.testAllocator(al);
}

test "scratch: a reset gives back what came after the mark, chunks and all" {
    var arena = ChunkArena.init(std.testing.allocator, 4096);
    defer arena.deinit();
    const al = arena.allocator();
    const keep = try al.alloc(u8, 100);
    keep[0] = 1;
    const m = arena.mark();
    _ = try al.alloc(u8, 3000);
    _ = try al.alloc(u8, 3000); // a second chunk
    _ = try al.alloc(u8, 10_000); // a chunk of its own
    try std.testing.expect(arena.held() > 16_000);
    arena.reset(m);
    // The chunk the mark was in, and one of the usual size kept spare.
    try std.testing.expectEqual(@as(usize, 2 * 4096), arena.held());
    try std.testing.expect(arena.spare != null);
    const again = try al.alloc(u8, 100);
    try std.testing.expectEqual(@intFromPtr(keep.ptr) + 100, @intFromPtr(again.ptr)); // right after what was kept
    try std.testing.expectEqual(@as(u8, 1), keep[0]);
    // The spare serves the next chunk.
    const spare = arena.spare.?;
    _ = try al.alloc(u8, 4000);
    try std.testing.expectEqual(spare, arena.top.?);
    try std.testing.expect(arena.spare == null);
}
