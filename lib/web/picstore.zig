//! A page's pictures in a store of fixed size: the decoded pixels of
//! the pictures at or near the view, kept at the size they are drawn,
//! and the files they came from beside them while there is room. When
//! the store is full, what a picture needs is made by letting go of the
//! pixels, then the files, of the pictures farthest from the view —
//! least recently near first — and a picture let go is decoded again,
//! from its kept file or a fetch, when it comes back. A picture in view
//! is never let go for another, and nothing in view is reduced below
//! the size it is drawn while a picture out of view holds pixels.
//!
//! The page host does the fetching, decoding and drawing; this decides
//! what is kept. A pass over the pictures near the view (`begin`, then
//! `see` for each, then the loads) marks what is near and what is in
//! view before anything is let go, so a pass never evicts a picture it
//! is about to want. Whatever is kept, the layout gets a picture's size
//! (`bitmap`): a picture let go is a 1 by 1 transparent stand-in of its
//! own size, so nothing on the page moves when its pixels go.
const std = @import("std");
const heapalloc = @import("../heapalloc.zig");
const layout = @import("layout.zig");

pub const Kind = enum { img, background, svg };

/// One picture: what the layout must always know, and what is kept.
pub const Pic = struct {
    kind: Kind = .img,
    state: enum { pending, loaded, failed } = .pending,
    /// Its size in CSS pixels (at zoom 1), known once it first decoded.
    size: ?[2]f64 = null,
    /// The pixels kept (in the store), and the device pixels its box was
    /// last drawn at.
    pixels: ?layout.Bitmap = null,
    drawn: [2]u32 = .{ 0, 0 },
    /// The file it came from (in the store), while there is room.
    file: ?[]u8 = null,
    /// The pass it was last near the view, and whether it was in view.
    near: u64 = 0,
    in_view: bool = false,
    /// Times its pixels were let go and decoded again.
    evictions: u32 = 0,
};

/// What `bitmap` hands the layout for a picture whose pixels are not
/// kept: one transparent pixel, its size the picture's.
const clear_pixel = [4]u8{ 0, 0, 0, 0 };

pub const Store = struct {
    heap: heapalloc.Allocator,
    pics: []Pic,
    n: usize = 0,
    pass: u64 = 1,
    /// Where a line about what was let go goes (null: nowhere).
    log: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    log_ctx: ?*anyopaque = null,
    /// A name for a picture in those lines (null: its index).
    name: ?*const fn (ctx: ?*anyopaque, index: usize, buf: []u8) []const u8 = null,

    pub fn init(region: []u8, pics: []Pic) Store {
        return .{ .heap = heapalloc.Allocator.init(region), .pics = pics };
    }

    /// Everything goes (a navigation).
    pub fn reset(s: *Store) void {
        s.heap = heapalloc.Allocator.init(s.heap.region);
        s.n = 0;
        s.pass = 1;
    }

    /// The bytes the store holds now (headers included) and can hold.
    pub fn used(s: *const Store) usize {
        return s.heap.live;
    }
    pub fn capacity(s: *const Store) usize {
        return s.heap.region.len;
    }

    /// A new picture's slot, or null when every slot is taken.
    pub fn add(s: *Store, kind: Kind) ?usize {
        if (s.n == s.pics.len) return null;
        s.pics[s.n] = .{ .kind = kind, .near = s.pass };
        s.n += 1;
        return s.n - 1;
    }

    /// A picture whose node went: its slot takes the last one's (the
    /// caller moves its own index the same way).
    pub fn remove(s: *Store, i: usize) void {
        s.dropPixels(i);
        s.dropFile(i);
        s.pics[i] = s.pics[s.n - 1];
        s.n -= 1;
    }

    /// A pass over the pictures near the view starts: nothing is near
    /// until `see` says so.
    pub fn begin(s: *Store) void {
        s.pass += 1;
        for (s.pics[0..s.n]) |*p| p.in_view = false;
    }

    /// Picture `i` is near the view this pass (in it, when `in_view`),
    /// drawn at `drawn` device pixels (0: not known yet).
    pub fn see(s: *Store, i: usize, drawn: [2]u32, in_view: bool) void {
        const p = &s.pics[i];
        p.near = s.pass;
        p.in_view = p.in_view or in_view;
        if (drawn[0] > 0 and drawn[1] > 0) p.drawn = drawn;
    }

    /// What the layout and the paint get for picture `i`: its pixels, or
    /// a transparent stand-in of its size when they are not kept; null
    /// before it ever decoded.
    pub fn bitmap(s: *const Store, i: usize) ?layout.Bitmap {
        const p = &s.pics[i];
        if (p.state != .loaded) return null;
        if (p.pixels) |bm| return bm;
        const sz = p.size orelse return null;
        return .{ .w = 1, .h = 1, .rgba = &clear_pixel, .density = 1, .size = sz };
    }

    /// Whether picture `i` wants decoding: near the view and its pixels
    /// not kept.
    pub fn wanted(s: *const Store, i: usize) bool {
        const p = &s.pics[i];
        return p.near == s.pass and p.pixels == null and p.state != .failed;
    }

    /// Keep decoded pixels for picture `i`, making room by letting go of
    /// others (`makeRoom`); null when even that does not make room.
    /// `size` is the picture's size in CSS pixels at zoom 1.
    pub fn keepPixels(s: *Store, i: usize, bm: layout.Bitmap, size: [2]f64) ?layout.Bitmap {
        const len = @as(usize, bm.w) * bm.h * 4;
        const mem = s.alloc(len, i, .pixels) orelse return null;
        @memcpy(mem, bm.rgba[0..len]);
        s.dropPixels(i);
        const p = &s.pics[i];
        p.pixels = .{ .w = bm.w, .h = bm.h, .rgba = mem, .density = bm.density, .size = size };
        p.size = size;
        p.state = .loaded;
        return p.pixels.?;
    }

    /// Keep the file picture `i` came from, if there is room without
    /// letting go of anything near the view.
    pub fn keepFile(s: *Store, i: usize, bytes: []const u8) void {
        if (s.pics[i].file != null) return;
        const mem = s.alloc(bytes.len, i, .file) orelse return;
        @memcpy(mem, bytes);
        s.pics[i].file = mem;
    }

    /// Kept pixels more than twice the size they are drawn at, both
    /// ways, reduced by the largest whole factor that still covers it,
    /// in place: a picture first decoded before its box knew its size.
    pub fn fitToDrawn(s: *Store, i: usize) void {
        const p = &s.pics[i];
        const bm = p.pixels orelse return;
        if (p.drawn[0] == 0 or p.drawn[1] == 0) return;
        const k = @min(bm.w / p.drawn[0], bm.h / p.drawn[1]);
        if (k < 2) return;
        const mem: []u8 = @constCast(bm.rgba);
        const img = @import("../image.zig").reduce(.{ .w = bm.w, .h = bm.h, .rgba = mem }, k);
        const len = @as(usize, img.w) * img.h * 4;
        // The reduced pixels are the buffer's start: it shrinks in place,
        // or they move to a block of their size (or, with no room for
        // one, stay where they are, the buffer whole).
        const a = s.heap.allocator();
        const kept: []u8 = if (a.resize(mem, len)) mem[0..len] else blk: {
            const fresh = a.alloc(u8, len) catch {
                p.pixels = .{ .w = img.w, .h = img.h, .rgba = mem, .density = bm.density / @as(f64, @floatFromInt(k)), .size = bm.size };
                return;
            };
            @memcpy(fresh, mem[0..len]);
            a.free(mem);
            break :blk fresh;
        };
        p.pixels = .{ .w = img.w, .h = img.h, .rgba = kept, .density = bm.density / @as(f64, @floatFromInt(k)), .size = bm.size };
    }

    fn dropPixels(s: *Store, i: usize) void {
        const p = &s.pics[i];
        const bm = p.pixels orelse return;
        s.heap.allocator().free(@constCast(bm.rgba));
        p.pixels = null;
    }

    fn dropFile(s: *Store, i: usize) void {
        const p = &s.pics[i];
        const f = p.file orelse return;
        s.heap.allocator().free(f);
        p.file = null;
    }

    const For = enum { pixels, file };

    /// `len` bytes from the store for picture `i`, letting go of others
    /// in turn until they fit: first the pixels of the pictures not near
    /// the view, least recently near first, then their files; then — for
    /// pixels of a picture in view — the pixels of pictures near but not
    /// in view, and their files. A file is kept only with what is not
    /// near; pictures in view are never let go.
    fn alloc(s: *Store, len: usize, i: usize, what: For) ?[]u8 {
        const a = s.heap.allocator();
        const for_view = what == .pixels and s.pics[i].in_view;
        while (true) {
            if (a.alloc(u8, len)) |m| return m else |_| {}
            const v = s.nextVictim(i, for_view) orelse return null;
            s.letGo(v, i, len);
        }
    }

    const Victim = struct { index: usize, what: For };

    /// The next thing to let go, in the order `alloc` says.
    fn nextVictim(s: *const Store, for_i: usize, for_view: bool) ?Victim {
        // Tiers: 0 far pixels, 1 far files, 2 near pixels, 3 near files.
        // A file makes room only of what is far (it is a sixteenth of
        // its pixels, and saves a fetch when its picture comes back).
        const tiers: usize = if (for_view) 4 else 2;
        var tier: usize = 0;
        while (tier < tiers) : (tier += 1) {
            var best: ?usize = null;
            for (s.pics[0..s.n], 0..) |*p, j| {
                if (j == for_i or p.in_view) continue;
                const near = p.near == s.pass;
                if (near != (tier >= 2)) continue;
                const has = if (tier % 2 == 0) p.pixels != null else p.file != null;
                if (!has) continue;
                // Least recently near first; of those, the largest.
                if (best) |b| {
                    const q = &s.pics[b];
                    if (p.near > q.near) continue;
                    if (p.near == q.near and bytesOf(p, tier) <= bytesOf(q, tier)) continue;
                }
                best = j;
            }
            if (best) |b| return .{ .index = b, .what = if (tier % 2 == 0) .pixels else .file };
        }
        return null;
    }

    fn bytesOf(p: *const Pic, tier: usize) usize {
        if (tier % 2 == 0) {
            const bm = p.pixels orelse return 0;
            return bm.rgba.len;
        }
        return if (p.file) |f| f.len else 0;
    }

    fn letGo(s: *Store, v: Victim, for_i: usize, need: usize) void {
        const p = &s.pics[v.index];
        const bytes = bytesOf(p, if (v.what == .pixels) 0 else 1);
        if (v.what == .pixels) {
            p.evictions += 1;
            s.dropPixels(v.index);
        } else s.dropFile(v.index);
        const f = s.log orelse return;
        var line: [320]u8 = undefined;
        var nb1: [160]u8 = undefined;
        var nb2: [160]u8 = undefined;
        const who = s.nameOf(v.index, &nb1);
        const for_who = s.nameOf(for_i, &nb2);
        const why = if (p.near == s.pass) "near the view, not in it" else "out of view";
        const ago = s.pass - p.near;
        const text = std.fmt.bufPrint(&line, "picture let go: {s}: its {s} ({d} KB; {s}, last near {d} passes ago) for {s}'s {d} KB (the store has {d} KB of {d} KB used)", .{ who, if (v.what == .pixels) "pixels" else "file", bytes / 1024, why, ago, for_who, need / 1024, s.heap.live / 1024, s.heap.region.len / 1024 }) catch "picture let go";
        f(s.log_ctx, text);
    }

    fn nameOf(s: *const Store, i: usize, buf: []u8) []const u8 {
        if (s.name) |f| return f(s.log_ctx, i, buf);
        return std.fmt.bufPrint(buf, "picture {d}", .{i}) catch "a picture";
    }
};

// ---------------------------------------------------------------- tests

const image = @import("../image.zig");

fn photo(x: u32, y: u32) [4]u8 {
    return .{ @truncate(x *% 7), @truncate(y *% 5), @truncate((x ^ y) *% 3), 255 };
}

// A long page of photographs scrolled through and back, as the page
// host drives the store: each pass marks the pictures near the view (a
// screen above, two below) and which are in it, then decodes the wanted
// ones from their files at the size they are drawn.
test "picstore: a page of photographs scrolled through keeps what is in view whole, within the store" {
    const ta = std.testing.allocator;
    // 120 photographs of 640 by 640, each drawn 600 by 400 device
    // pixels, 450 apart; a viewport 900 high; a store of 6 MB.
    const n = 120;
    const file = try image.testPng(ta, 640, 640, photo);
    defer ta.free(file);
    const region = try ta.alloc(u8, 6 << 20);
    defer ta.free(region);
    var pics: [n]Pic = undefined;
    var s = Store.init(region, &pics);
    for (0..n) |_| _ = s.add(.img).?;
    const scratch_buf = try ta.alloc(u8, 8 << 20);
    defer ta.free(scratch_buf);
    const vh: f64 = 900;
    var fetched: usize = 0;
    var decoded: usize = 0;
    var y: f64 = 0;
    var steps: usize = 0;
    var back = false;
    while (steps < 2 * 60) : (steps += 1) {
        s.begin();
        for (0..n) |i| {
            const top: f64 = @as(f64, @floatFromInt(i)) * 450;
            if (top + 400 < y - vh or top > y + 3 * vh) continue;
            const in_view = top + 400 > y and top < y + vh;
            s.see(i, if (s.pics[i].size != null) .{ 600, 400 } else .{ 0, 0 }, in_view);
        }
        for (0..n) |i| {
            if (!s.wanted(i)) {
                s.fitToDrawn(i);
                continue;
            }
            var fba = std.heap.FixedBufferAllocator.init(scratch_buf);
            const bytes = s.pics[i].file orelse blk: {
                fetched += 1;
                break :blk file;
            };
            const p = s.pics[i];
            const fit = try image.decodeCover(fba.allocator(), bytes, s.capacity(), p.drawn[0], p.drawn[1]);
            decoded += 1;
            const bm: layout.Bitmap = .{ .w = fit.img.w, .h = fit.img.h, .rgba = fit.img.rgba, .density = @as(f64, @floatFromInt(fit.img.w)) / @as(f64, @floatFromInt(fit.src_w)) };
            const kept = s.keepPixels(i, bm, .{ @floatFromInt(fit.src_w), @floatFromInt(fit.src_h) });
            // A picture in view is never refused.
            if (p.in_view) try std.testing.expect(kept != null);
            if (kept != null) {
                s.keepFile(i, bytes);
                s.fitToDrawn(i);
            }
        }
        // Everything in view is kept, at least at the size it is drawn
        // once that is known; the store never holds more than it has.
        for (0..n) |i| {
            const p = &s.pics[i];
            if (!p.in_view) continue;
            const bm = p.pixels orelse return error.TestUnexpectedResult;
            if (p.drawn[0] > 0) {
                try std.testing.expect(bm.w >= p.drawn[0] and bm.h >= p.drawn[1]);
                // ... and not more than twice it either way.
                try std.testing.expect(bm.w < 2 * p.drawn[0] or bm.h < 2 * p.drawn[1]);
            }
            const sz = s.bitmap(i).?.size.?;
            try std.testing.expectEqual(@as(f64, 640), sz[0]);
        }
        try std.testing.expect(s.used() <= s.capacity());
        if (!back and y + vh >= @as(f64, n) * 450) back = true;
        y = if (back) @max(0, y - 900) else y + 900;
    }
    // Scrolled down and back: the far ones were let go along the way and
    // came back (this test's files are stored PNGs, as big as their
    // pixels, so few are kept; a site's JPEG is a tenth of them).
    var evicted: u32 = 0;
    for (s.pics[0..n]) |p| evicted += p.evictions;
    try std.testing.expect(evicted > 0);
    try std.testing.expect(decoded > n);
    try std.testing.expect(fetched <= decoded);
    // A picture let go still has its size for the layout.
    var stand_ins: usize = 0;
    for (0..n) |i| if (s.pics[i].pixels == null and s.pics[i].state == .loaded) {
        stand_ins += 1;
        const bm = s.bitmap(i).?;
        try std.testing.expectEqual(@as(u32, 1), bm.w);
        try std.testing.expectEqual(@as(f64, 640), bm.size.?[1]);
    };
    try std.testing.expect(stand_ins > 0);
}

test "picstore: a picture in view takes the room of one near it, never of one in view" {
    const region = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(region);
    var pics: [4]Pic = undefined;
    var s = Store.init(region, &pics);
    for (0..4) |_| _ = s.add(.img).?;
    const px = try std.testing.allocator.alloc(u8, 300 * 300 * 4);
    defer std.testing.allocator.free(px);
    @memset(px, 7);
    const bm: layout.Bitmap = .{ .w = 300, .h = 300, .rgba = px };
    // Two near pictures fill most of the megabyte; neither in view.
    s.begin();
    s.see(0, .{ 300, 300 }, false);
    s.see(1, .{ 300, 300 }, false);
    s.see(2, .{ 300, 300 }, true);
    s.see(3, .{ 300, 300 }, true);
    try std.testing.expect(s.keepPixels(0, bm, .{ 300, 300 }) != null);
    try std.testing.expect(s.keepPixels(3, bm, .{ 300, 300 }) != null);
    // A third, near and not in view, finds no room: nothing far to let
    // go, and near pictures do not give way to each other.
    try std.testing.expect(s.keepPixels(1, bm, .{ 300, 300 }) == null);
    // One in view takes the room of the near one (0), not of 3.
    try std.testing.expect(s.keepPixels(2, bm, .{ 300, 300 }) != null);
    try std.testing.expect(s.pics[0].pixels == null);
    try std.testing.expect(s.pics[3].pixels != null);
    try std.testing.expectEqual(@as(u32, 1), s.pics[0].evictions);
}
