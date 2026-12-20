//! An arena over a heap that frees: bump allocation in chunks of a fixed
//! size taken from the child, every chunk given back at `deinit`. What
//! the page domain's rebuilt things (an incremental layout, the restyles'
//! overlay, a cascade made for new sheets) are made in, over its layout
//! heap (DESIGN, "Layouts that fit twice").
//!
//! Why not `std.heap.ArenaAllocator` (Zig 0.16): its fast path reserves a
//! request by adding it to the node's end before it knows it fits, and
//! when it does not, the path that grows the node in place through the
//! child sizes the growth from that already-advanced end, so the request
//! is paid for twice. Over a child that can grow its newest block in
//! place — `heapalloc`'s top block can — every allocation that crosses
//! the node's end costs double, and an arena that grows by a stream of
//! appends crosses it every time: a layout of 121,695 boxes that holds
//! 80 MB in a bump region held 159 MB of the page's layout heap through
//! it (2026-12-20, `WEBSHOT_LAYOUTMEM`).
//!
//! Here a chunk never grows. A request that does not fit the current
//! chunk starts a new one (its size `chunk`, or the request's own when
//! larger: a request of more than a quarter chunk gets a chunk of its
//! own, put behind the current one so the current one's room is not
//! left behind). The newest allocation of the current chunk can grow,
//! shrink and be freed in place, as a bump arena's; anything else is
//! given back with the whole arena.
const std = @import("std");

pub const BumpArena = struct {
    child: std.mem.Allocator,
    /// The size of an ordinary chunk, its header included.
    chunk: usize = default_chunk,
    /// The chunk being cut (null: none yet); the others follow it.
    head: ?*Chunk = null,
    /// Bytes the chunks hold, headers included, and bytes handed out.
    capacity: usize = 0,
    used: usize = 0,

    pub const default_chunk: usize = 1 << 20;

    const Chunk = struct {
        next: ?*Chunk,
        /// The chunk's length, the header included.
        len: usize,
        /// The offset of the first byte not handed out.
        top: usize,

        fn base(c: *Chunk) [*]u8 {
            return @ptrCast(c);
        }
    };
    const header = std.mem.alignForward(usize, @sizeOf(Chunk), 16);

    pub fn init(child: std.mem.Allocator) BumpArena {
        return .{ .child = child };
    }

    pub fn initChunk(child: std.mem.Allocator, chunk: usize) BumpArena {
        return .{ .child = child, .chunk = chunk };
    }

    pub fn allocator(self: *BumpArena) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn deinit(self: *BumpArena) void {
        var it = self.head;
        while (it) |c| {
            it = c.next;
            self.child.rawFree(c.base()[0..c.len], .of(Chunk), @returnAddress());
        }
        self.head = null;
        self.capacity = 0;
        self.used = 0;
    }

    /// The bytes taken from the child.
    pub fn queryCapacity(self: *const BumpArena) usize {
        return self.capacity;
    }

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn newChunk(self: *BumpArena, len: usize) ?*Chunk {
        const mem = self.child.rawAlloc(len, .of(Chunk), @returnAddress()) orelse return null;
        const c: *Chunk = @ptrCast(@alignCast(mem));
        c.* = .{ .next = null, .len = len, .top = header };
        self.capacity += len;
        return c;
    }

    fn cut(c: *Chunk, n: usize, alignment: std.mem.Alignment) ?[*]u8 {
        const addr = @intFromPtr(c.base());
        const start = alignment.forward(addr + c.top) - addr;
        if (start + n > c.len) return null;
        c.top = start + n;
        return c.base() + start;
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *BumpArena = @ptrCast(@alignCast(ctx));
        if (self.head) |h| if (cut(h, n, alignment)) |p| {
            self.used += n;
            return p;
        };
        const need = header + n + alignment.toByteUnits();
        if (need > self.chunk / 4) {
            // A chunk of its own, behind the current one.
            const c = self.newChunk(need) orelse return null;
            const p = cut(c, n, alignment).?;
            if (self.head) |h| {
                c.next = h.next;
                h.next = c;
            } else self.head = c;
            self.used += n;
            return p;
        }
        const c = self.newChunk(self.chunk) orelse return null;
        c.next = self.head;
        self.head = c;
        self.used += n;
        return cut(c, n, alignment).?;
    }

    /// Whether `mem` is the newest allocation of the current chunk.
    fn isLast(self: *BumpArena, mem: []u8) ?*Chunk {
        const h = self.head orelse return null;
        return if (@intFromPtr(mem.ptr) + mem.len == @intFromPtr(h.base()) + h.top) h else null;
    }

    fn resize(ctx: *anyopaque, mem: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const self: *BumpArena = @ptrCast(@alignCast(ctx));
        const h = self.isLast(mem) orelse return new_len <= mem.len;
        const start = @intFromPtr(mem.ptr) - @intFromPtr(h.base());
        if (start + new_len > h.len) return false;
        h.top = start + new_len;
        self.used = self.used + new_len - mem.len;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, mem, alignment, new_len, ra)) mem.ptr else null;
    }

    fn free(ctx: *anyopaque, mem: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *BumpArena = @ptrCast(@alignCast(ctx));
        const h = self.isLast(mem) orelse return;
        h.top -= mem.len;
        self.used -= mem.len;
    }
};

test "bumparena: a stream of appends over a heap that grows in place costs what it holds" {
    const heapalloc = @import("heapalloc.zig");
    const ta = std.testing.allocator;
    const buf = try ta.alignedAlloc(u8, .@"16", 64 << 20);
    defer ta.free(buf);
    var heap = heapalloc.Allocator.init(buf);
    var ar = BumpArena.init(heap.allocator());
    const a = ar.allocator();
    // Many lists grown in turn (as a layout's children and lines are),
    // and blocks of many sizes.
    var lists: [64]std.ArrayList(u32) = @splat(.empty);
    var asked: usize = 0;
    for (0..20_000) |i| {
        try lists[i % lists.len].append(a, @intCast(i));
        const n = 16 + (i * 7919) % 900;
        _ = try a.alloc(u8, n);
        asked += n;
    }
    const big = try a.alloc(u8, 3 << 20);
    asked += big.len;
    var held: usize = 0;
    for (lists) |l| held += l.capacity * 4;
    // What the heap gave the arena is what it handed out within a chunk
    // and a sixteenth (the tails a chunk could not fit, the growths a
    // list left behind are in `used`).
    try std.testing.expect(heap.live <= ar.used + ar.used / 16 + ar.chunk);
    try std.testing.expect(ar.used >= asked + held);
    // The newest allocation grows, shrinks and frees in place.
    const p = try a.alloc(u8, 100);
    const used = ar.used;
    try std.testing.expect(a.resize(p, 200));
    try std.testing.expectEqual(used + 100, ar.used);
    a.free(p.ptr[0 .. p.len + 100]);
    try std.testing.expectEqual(used - 100, ar.used);
    ar.deinit();
    try std.testing.expectEqual(@as(usize, 0), heap.live);
}

test "bumparena: what std.heap.ArenaAllocator held twice over, this holds once" {
    const heapalloc = @import("heapalloc.zig");
    const ta = std.testing.allocator;
    const buf = try ta.alignedAlloc(u8, .@"16", 64 << 20);
    defer ta.free(buf);
    // The workload: 20,000 blocks of 16-915 bytes (9 MB). Through Zig
    // 0.16's arena over this heap: 18,185 KB of the heap (2026-12-20).
    var heap = heapalloc.Allocator.init(buf);
    var ar = BumpArena.init(heap.allocator());
    defer ar.deinit();
    var asked: usize = 0;
    for (0..20_000) |i| {
        const n = 16 + (i * 7919) % 900;
        _ = try ar.allocator().alloc(u8, n);
        asked += n;
    }
    try std.testing.expect(heap.live <= asked + asked / 16 + ar.chunk);
}
