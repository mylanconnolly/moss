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
//! The store's bytes are one run that cannot fragment: blocks are cut
//! from its top, a block freed below the top is a hole, and when a
//! block does not fit above the top but the store's free bytes would
//! hold it, the live blocks are slid down over the holes (every block
//! has one owner, a picture's pixels or its file, so moving one is
//! updating one slice). The free-list heap it had been refused a
//! 1.35 MB picture with 3.9 MB free (the board, 2026-12-17).
//!
//! The page host does the fetching, decoding and drawing; this decides
//! what is kept. A pass over the pictures near the view (`begin`, then
//! `see` for each, then the loads) marks what is near and what is in
//! view before anything is let go, so a pass never evicts a picture it
//! is about to want. Whatever is kept, the layout gets a picture's size
//! (`bitmap`): a picture let go is a 1 by 1 transparent stand-in of its
//! own size, so nothing on the page moves when its pixels go. The paint
//! asks for a picture's pixels as it draws (`bitmap` again), so a block
//! moved between two paints is found where it went.
const std = @import("std");
const layout = @import("layout.zig");
const commit = @import("../commit.zig");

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
    /// The pixel bytes it last asked for and was refused (0: none): it is
    /// not decoded again until the store could hold that many for it.
    refused: usize = 0,
};

/// What `bitmap` hands the layout for a picture whose pixels are not
/// kept: one transparent pixel, its size the picture's.
const clear_pixel = [4]u8{ 0, 0, 0, 0 };

/// A block's bytes in the store: its length rounded up to 16.
fn blockLen(len: usize) usize {
    return std.mem.alignForward(usize, @max(len, 1), 16);
}

pub const Store = struct {
    region: []u8,
    /// The end of the last block; above it the store is empty.
    top: usize = 0,
    /// The bytes of the live blocks (each rounded to 16).
    live: usize = 0,
    /// Times the live blocks were slid down over the holes.
    compactions: u64 = 0,
    pics: []Pic,
    n: usize = 0,
    pass: u64 = 1,
    /// Where a line about what was let go goes (null: nowhere).
    log: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    log_ctx: ?*anyopaque = null,
    /// A name for a picture in those lines (null: its index).
    name: ?*const fn (ctx: ?*anyopaque, index: usize, buf: []u8) []const u8 = null,
    /// The region's pages when it is a reserve (DESIGN, "Committed
    /// memory"): committed as the top grows, given back at a reset and
    /// when a compaction lowers the top by much. A refused commit is a
    /// picture not kept (`commit_refused` says so), never one let go.
    backing: ?*commit.Region = null,
    commit_refused: bool = false,

    pub fn init(region: []u8, pics: []Pic) Store {
        return .{ .region = region, .pics = pics };
    }

    /// A store over a reserved region.
    pub fn initBacked(backing: *commit.Region, pics: []Pic) Store {
        return .{ .region = backing.mem, .pics = pics, .backing = backing };
    }

    /// Everything goes (a navigation), and over a reserve its pages.
    pub fn reset(s: *Store) void {
        s.top = 0;
        s.live = 0;
        s.n = 0;
        s.pass = 1;
        if (s.backing) |b| _ = b.reset(0);
    }

    /// The bytes the store holds now and can hold.
    pub fn used(s: *const Store) usize {
        return s.live;
    }
    pub fn capacity(s: *const Store) usize {
        return s.region.len;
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

    /// Whether picture `i` wants decoding: near the view, and its pixels
    /// not kept — or kept smaller than it is drawn though its file is
    /// larger (a first decode before its box knew its size, one reduced
    /// while the store was full). One refused is not tried again until
    /// the store could hold what it asked for: a decode that cannot be
    /// kept is not repeated for nothing (the board decoded one JPEG four
    /// times in ten seconds, each refused).
    pub fn wanted(s: *const Store, i: usize) bool {
        const p = &s.pics[i];
        if (p.near != s.pass or p.state == .failed) return false;
        if (p.pixels) |bm| {
            if (!smallerThanDrawn(p, bm)) return false;
        }
        if (p.refused > 0 and !s.couldKeep(i, p.refused)) return false;
        return true;
    }

    fn smallerThanDrawn(p: *const Pic, bm: layout.Bitmap) bool {
        if (p.kind != .img or p.drawn[0] == 0 or p.drawn[1] == 0) return false;
        const sz = p.size orelse return false;
        return bm.w < p.drawn[0] and bm.h < p.drawn[1] and @as(f64, @floatFromInt(bm.w)) < sz[0];
    }

    /// Whether `len` bytes could be had for picture `i`'s pixels: free,
    /// or held by what `alloc` may let go for it (its own pixels too,
    /// which a new decode replaces).
    pub fn couldKeep(s: *const Store, i: usize, len: usize) bool {
        var room = s.roomFor(i, s.pics[i].in_view);
        if (s.pics[i].pixels) |bm| room += blockLen(bm.rgba.len);
        return room >= blockLen(len);
    }

    /// The free bytes and those `alloc` may let go for picture `i`.
    fn roomFor(s: *const Store, i: usize, for_view: bool) usize {
        var room = s.region.len - s.live;
        for (s.pics[0..s.n], 0..) |*q, j| {
            if (j == i or q.in_view) continue;
            if (q.near == s.pass and !for_view) continue;
            if (q.pixels) |bm| room += blockLen(bm.rgba.len);
            if (q.file) |f| room += blockLen(f.len);
        }
        return room;
    }

    /// Keep decoded pixels for picture `i`, making room by letting go of
    /// others (`alloc`); null when even that does not make room, and the
    /// picture is not decoded again until it could (`wanted`). `size` is
    /// the picture's size in CSS pixels at zoom 1.
    pub fn keepPixels(s: *Store, i: usize, bm: layout.Bitmap, size: [2]f64) ?layout.Bitmap {
        const len = @as(usize, bm.w) * bm.h * 4;
        // Pixels kept before (a picture decoded again at a larger size)
        // go first: their room is this one's.
        const had = s.pics[i].pixels;
        if (had) |old| if (blockLen(old.rgba.len) < blockLen(len)) s.dropPixels(i);
        const mem = s.alloc(len, i, .pixels) orelse {
            s.pics[i].refused = len;
            return null;
        };
        @memcpy(mem, bm.rgba[0..len]);
        s.dropPixels(i);
        const p = &s.pics[i];
        p.pixels = .{ .w = bm.w, .h = bm.h, .rgba = mem, .density = bm.density, .size = size };
        p.size = size;
        p.state = .loaded;
        p.refused = 0;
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
        // The reduced pixels are the block's start: it shrinks in place
        // (its tail is a hole the next compaction takes back).
        s.shrink(mem, len);
        p.pixels = .{ .w = img.w, .h = img.h, .rgba = mem[0..len], .density = bm.density / @as(f64, @floatFromInt(k)), .size = bm.size };
    }

    fn dropPixels(s: *Store, i: usize) void {
        const p = &s.pics[i];
        const bm = p.pixels orelse return;
        s.release(bm.rgba);
        p.pixels = null;
    }

    fn dropFile(s: *Store, i: usize) void {
        const p = &s.pics[i];
        const f = p.file orelse return;
        s.release(f);
        p.file = null;
    }

    // ------------------------------------------------------- the bytes

    fn offsetOf(s: *const Store, b: []const u8) usize {
        return @intFromPtr(b.ptr) - @intFromPtr(s.region.ptr);
    }

    /// A block of `len` bytes above the top, sliding the live blocks down
    /// first when only that makes it fit; null when the free bytes do not.
    fn carve(s: *Store, len: usize) ?[]u8 {
        const r = blockLen(len);
        if (s.region.len - s.top < r) {
            if (s.region.len - s.live < r) return null;
            s.compact();
        }
        if (s.backing) |b| b.ensureLow(s.top + r) catch {
            // The store's own pages first: what the holes hold.
            if (s.top == s.live) {
                s.commit_refused = true;
                return null;
            }
            s.compact();
            b.ensureLow(s.top + r) catch {
                s.commit_refused = true;
                return null;
            };
        };
        const at = s.top;
        s.top += r;
        s.live += r;
        return s.region[at .. at + len];
    }

    fn release(s: *Store, b: []const u8) void {
        const r = blockLen(b.len);
        s.live -= r;
        if (s.offsetOf(b) + r == s.top) s.top -= r;
    }

    fn shrink(s: *Store, b: []const u8, len: usize) void {
        const old = blockLen(b.len);
        const new = blockLen(len);
        s.live -= old - new;
        if (s.offsetOf(b) + old == s.top) s.top -= old - new;
    }

    /// Every live block slid down over the holes, in address order, its
    /// owner's slice moved with it; the top is then the live bytes.
    fn compact(s: *Store) void {
        s.compactions += 1;
        var cursor: usize = 0;
        while (true) {
            // The live block lowest at or above the cursor.
            var best: ?struct { j: usize, file: bool, at: usize } = null;
            for (s.pics[0..s.n], 0..) |*q, j| {
                if (q.pixels) |bm| {
                    const at = s.offsetOf(bm.rgba);
                    if (at >= cursor and (best == null or at < best.?.at)) best = .{ .j = j, .file = false, .at = at };
                }
                if (q.file) |f| {
                    const at = s.offsetOf(f);
                    if (at >= cursor and (best == null or at < best.?.at)) best = .{ .j = j, .file = true, .at = at };
                }
            }
            const b = best orelse break;
            const q = &s.pics[b.j];
            const len = if (b.file) q.file.?.len else q.pixels.?.rgba.len;
            if (b.at != cursor) std.mem.copyForwards(u8, s.region[cursor .. cursor + len], s.region[b.at .. b.at + len]);
            const moved = s.region[cursor .. cursor + len];
            if (b.file) q.file = moved else q.pixels.?.rgba = moved;
            cursor += blockLen(len);
        }
        s.top = cursor;
        std.debug.assert(s.top == s.live);
        if (s.backing) |b| _ = b.trim(s.top, s.region.len);
    }

    const For = enum { pixels, file };

    /// `len` bytes from the store for picture `i`, letting go of others
    /// in turn until they fit: first the pixels of the pictures not near
    /// the view, then their files; then — for pixels of a picture in
    /// view — the pixels of pictures near but not in view, and their
    /// files. A file is kept only with what is not near; pictures in
    /// view are never let go.
    fn alloc(s: *Store, len: usize, i: usize, what: For) ?[]u8 {
        const for_view = what == .pixels and s.pics[i].in_view;
        // Nothing is let go for a block that would not fit after all: the
        // board let go of icon after icon for a photograph that was then
        // refused anyway.
        if (s.region.len - s.live < blockLen(len) and s.roomFor(i, for_view) < blockLen(len)) return null;
        var small: struct { n: usize = 0, bytes: usize = 0 } = .{};
        defer if (small.n > 0) s.sayGone(i, len, small.n, small.bytes);
        s.commit_refused = false;
        while (true) {
            if (s.carve(len)) |m| return m;
            // Over budget, not out of room: letting pictures go would
            // not make the commit, so nothing is.
            if (s.commit_refused) return null;
            const short = blockLen(len) - (s.region.len - s.live);
            const v = s.nextVictim(i, for_view, short) orelse return null;
            const bytes = bytesOf(&s.pics[v.index], if (v.what == .pixels) 0 else 1);
            // A small one is counted, not said: a line each for two
            // hundred icons is the log's room, not the store's.
            if (bytes < small_line) {
                small.n += 1;
                small.bytes += bytes;
                s.letGo(v, i, len, false);
            } else s.letGo(v, i, len, true);
        }
    }

    /// Pictures under this let go for one are said in one line.
    const small_line: usize = 64 << 10;

    fn sayGone(s: *Store, for_i: usize, need: usize, n: usize, bytes: usize) void {
        const f = s.log orelse return;
        var line: [400]u8 = undefined;
        var nb: [160]u8 = undefined;
        var sb: [96]u8 = undefined;
        const for_who = shortName(s.nameOf(for_i, &nb), &sb);
        f(s.log_ctx, std.fmt.bufPrint(&line, "picture let go: {d} small pictures' pixels or files ({d} KB, out of view or near it) for {s}'s {d} KB (the store has {d} KB of {d} KB used)", .{ n, bytes / 1024, for_who, need / 1024, s.live / 1024, s.region.len / 1024 }) catch "picture let go: small pictures");
    }

    const Victim = struct { index: usize, what: For };

    /// The next thing to let go, in the order `alloc` says. Within a
    /// tier: of those that alone make the room, the least recently near
    /// (and of those the smallest); when none does, the largest. Letting
    /// go of one icon after another for a photograph is churn: each is
    /// drawn again a moment later, and the photograph still waits.
    fn nextVictim(s: *const Store, for_i: usize, for_view: bool, short: usize) ?Victim {
        // Tiers: 0 far pixels, 1 far files, 2 near pixels, 3 near files.
        const tiers: usize = if (for_view) 4 else 2;
        var tier: usize = 0;
        while (tier < tiers) : (tier += 1) {
            var enough: ?usize = null;
            var largest: ?usize = null;
            for (s.pics[0..s.n], 0..) |*p, j| {
                if (j == for_i or p.in_view) continue;
                const near = p.near == s.pass;
                if (near != (tier >= 2)) continue;
                const bytes = bytesOf(p, tier);
                if (bytes == 0) continue;
                if (blockLen(bytes) >= short) {
                    const better = if (enough) |b| (p.near < s.pics[b].near or (p.near == s.pics[b].near and bytes < bytesOf(&s.pics[b], tier))) else true;
                    if (better) enough = j;
                }
                const bigger = if (largest) |b| (bytes > bytesOf(&s.pics[b], tier) or (bytes == bytesOf(&s.pics[b], tier) and p.near < s.pics[b].near)) else true;
                if (bigger) largest = j;
            }
            if (enough orelse largest) |b| return .{ .index = b, .what = if (tier % 2 == 0) .pixels else .file };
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

    fn letGo(s: *Store, v: Victim, for_i: usize, need: usize, say: bool) void {
        const p = &s.pics[v.index];
        const bytes = bytesOf(p, if (v.what == .pixels) 0 else 1);
        if (v.what == .pixels) {
            p.evictions += 1;
            s.dropPixels(v.index);
        } else s.dropFile(v.index);
        if (!say) return;
        const f = s.log orelse return;
        var line: [512]u8 = undefined;
        var nb1: [160]u8 = undefined;
        var nb2: [160]u8 = undefined;
        var sb1: [96]u8 = undefined;
        var sb2: [96]u8 = undefined;
        const who = shortName(s.nameOf(v.index, &nb1), &sb1);
        const for_who = shortName(s.nameOf(for_i, &nb2), &sb2);
        const why = if (p.near == s.pass) "near the view, not in it" else "out of view";
        const ago = s.pass - p.near;
        const text = std.fmt.bufPrint(&line, "picture let go: {s}: its {s} ({d} KB; {s}, last near {d} passes ago) for {s}'s {d} KB (the store has {d} KB of {d} KB used)", .{ who, if (v.what == .pixels) "pixels" else "file", bytes / 1024, why, ago, for_who, need / 1024, s.live / 1024, s.region.len / 1024 }) catch "picture let go (a line too long)";
        f(s.log_ctx, text);
    }

    fn nameOf(s: *const Store, i: usize, buf: []u8) []const u8 {
        if (s.name) |f| return f(s.log_ctx, i, buf);
        return std.fmt.bufPrint(buf, "picture {d}", .{i}) catch "a picture";
    }
};

/// What a picture's decode should cover, in device pixels: the size it
/// is drawn at, or — drawn at a size not known yet (no `width` and
/// `height`, no CSS size) — the view, never the file's size beyond it
/// (a 4000x3000 photograph is kept 2000x1500 under a 1920x902 view until
/// its box says how small it is drawn). The page host and `webshot`
/// both decode by this.
pub fn decodeWant(drawn: [2]u32, view: [2]u32) [2]u32 {
    if (drawn[0] > 0 and drawn[1] > 0) return drawn;
    return .{ @max(view[0], 1), @max(view[1], 1) };
}

/// Pixels kept, and by how much they were halved to fit (1: whole).
pub const Kept = struct { bm: layout.Bitmap, k: u32 };

/// Keep picture `i`'s decoded pixels; a picture in view that the store
/// cannot hold whole — it holds nothing but pictures in view — is halved
/// in its own buffer (`bm.rgba`, the decoder's) until it fits. Null for
/// a picture not in view that does not fit: it waits (`wanted`).
pub fn keepFitting(s: *Store, i: usize, bm0: layout.Bitmap, size: [2]f64) ?Kept {
    if (s.keepPixels(i, bm0, size)) |kept| return .{ .bm = kept, .k = 1 };
    if (!s.pics[i].in_view) return null;
    var bm = bm0;
    var k: u32 = 1;
    while (bm.w > 1 and bm.h > 1 and k < 64) {
        const img = @import("../image.zig").reduce(.{ .w = bm.w, .h = bm.h, .rgba = @constCast(bm.rgba) }, 2);
        bm = .{ .w = img.w, .h = img.h, .rgba = img.rgba, .density = bm.density / 2 };
        k *= 2;
        if (s.keepPixels(i, bm, size)) |kept| return .{ .bm = kept, .k = k };
    }
    return null;
}

/// A name for a log line: a long URL keeps its first 60 bytes and its
/// last 30, an ellipsis between (a line that did not fit had been
/// printed as "picture let go" and nothing more).
pub fn shortName(name: []const u8, out: *[96]u8) []const u8 {
    if (name.len <= 93) return name;
    @memcpy(out[0..60], name[0..60]);
    @memcpy(out[60..63], "\u{2026}");
    @memcpy(out[63..93], name[name.len - 30 ..]);
    return out[0..93];
}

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

fn filled(len: usize, v: u8) ![]u8 {
    const m = try std.testing.allocator.alloc(u8, len);
    @memset(m, v);
    return m;
}

test "picstore: free bytes in holes are room: the store slides what it keeps down, and nothing near is let go" {
    // The board: a 720x480 picture (1350 KB) refused with 3.9 MB of a
    // 6 MB free-list heap free, in pieces.
    const region = try std.testing.allocator.alloc(u8, 6 << 20);
    defer std.testing.allocator.free(region);
    var pics: [9]Pic = undefined;
    var s = Store.init(region, &pics);
    for (0..9) |_| _ = s.add(.img).?;
    s.begin();
    for (0..9) |i| s.see(i, .{ 400, 375 }, false);
    // Eight near pictures of 600 KB each, every one marked by its index.
    const piece: usize = 600 << 10;
    for (0..8) |i| {
        const px = try filled(piece, @intCast(i + 1));
        defer std.testing.allocator.free(px);
        try std.testing.expect(s.keepPixels(i, .{ .w = 400, .h = 384, .rgba = px }, .{ 400, 384 }) != null);
    }
    // Every other one's node goes: 2.4 MB in four holes and 1.3 MB above.
    var i: usize = 8;
    while (i > 0) : (i -= 2) s.remove(i - 2);
    try std.testing.expectEqual(@as(usize, 5), s.n);
    try std.testing.expect(s.capacity() - s.used() > 3 << 20);
    // A near picture of 1350 KB: no hole holds it, the room does.
    const big = try filled(720 * 480 * 4, 0xee);
    defer std.testing.allocator.free(big);
    const at = s.add(.img).?;
    s.see(at, .{ 720, 480 }, false);
    try std.testing.expect(s.keepPixels(at, .{ .w = 720, .h = 480, .rgba = big }, .{ 720, 480 }) != null);
    try std.testing.expect(s.compactions >= 1);
    for (s.pics[0..s.n]) |p| try std.testing.expectEqual(@as(u32, 0), p.evictions);
    // What moved kept its pixels: each slot's bytes are still its mark.
    for (s.pics[0..s.n]) |p| {
        const bm = p.pixels orelse continue;
        const mark = bm.rgba[0];
        for (bm.rgba) |b| try std.testing.expectEqual(mark, b);
    }
    try std.testing.expectEqual(s.used(), s.top);
}

test "picstore: a grid of twelve 720x480 photographs drawn 300x200, all in view, kept at their drawn size" {
    // Yahoo's grid on the board: reduced 1:2, then 1:4, with the store
    // not even full. In view and at the size drawn, a dozen of them
    // fit a store sized for the view many times over.
    const ta = std.testing.allocator;
    const file = try image.testPng(ta, 720, 480, photo);
    defer ta.free(file);
    const region = try ta.alloc(u8, 12 << 20);
    defer ta.free(region);
    var pics: [12]Pic = undefined;
    var s = Store.init(region, &pics);
    for (0..12) |_| _ = s.add(.img).?;
    const scratch_buf = try ta.alloc(u8, 10 << 20);
    defer ta.free(scratch_buf);
    // Pass 1: the boxes' sizes unknown (no `width`/`height`): decoded at
    // the file's size, 1350 KB each — 16 MB for the twelve; what does not
    // fit is refused, not reduced. Pass 2: laid out, each drawn 300x200;
    // the kept ones are cut down to it and the refused ones now fit.
    var pass: usize = 0;
    while (pass < 3) : (pass += 1) {
        s.begin();
        for (0..12) |i| s.see(i, if (pass == 0) .{ 0, 0 } else .{ 300, 200 }, true);
        for (0..12) |i| {
            if (!s.wanted(i)) {
                s.fitToDrawn(i);
                continue;
            }
            var fba = std.heap.FixedBufferAllocator.init(scratch_buf);
            const p = s.pics[i];
            const fit = try image.decodeCover(fba.allocator(), file, s.capacity(), p.drawn[0], p.drawn[1]);
            const bm: layout.Bitmap = .{ .w = fit.img.w, .h = fit.img.h, .rgba = fit.img.rgba, .density = @as(f64, @floatFromInt(fit.img.w)) / @as(f64, @floatFromInt(fit.src_w)) };
            if (s.keepPixels(i, bm, .{ @floatFromInt(fit.src_w), @floatFromInt(fit.src_h) }) != null) s.fitToDrawn(i);
        }
    }
    for (s.pics[0..12]) |p| {
        const bm = p.pixels orelse return error.TestUnexpectedResult;
        // Covers what is drawn; never reduced below it.
        try std.testing.expect(bm.w >= 300 and bm.h >= 200);
        try std.testing.expect(bm.w < 600 or bm.h < 400);
        try std.testing.expectEqual(@as(u32, 0), p.evictions);
    }
    try std.testing.expect(s.used() <= 12 * 360 * 240 * 4 + 12 * 16);
}

var test_lines: [8][512]u8 = undefined;
var test_line_lens: [8]usize = @splat(0);
var test_n_lines: usize = 0;
fn testLog(_: ?*anyopaque, text: []const u8) void {
    const k = test_n_lines % 8;
    const n = @min(text.len, 512);
    @memcpy(test_lines[k][0..n], text[0..n]);
    test_line_lens[k] = n;
    test_n_lines += 1;
}
fn testName(_: ?*anyopaque, i: usize, buf: []u8) []const u8 {
    // A CDN's picture URL: long, with a query.
    var w = std.Io.Writer.fixed(buf);
    w.print("https://images.example.test/a/very/long/path/to/the/picture/{d}/", .{i}) catch {};
    while (w.end < buf.len - 12) w.writeAll("x") catch break;
    w.writeAll("?w=640&q=85") catch {};
    return w.buffered();
}

test "picstore: a photograph in view lets go of one large picture, not of the icons one by one; long names fit the line" {
    const region = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(region);
    var pics: [203]Pic = undefined;
    var s = Store.init(region, &pics);
    s.log = testLog;
    s.name = testName;
    test_n_lines = 0;
    // 200 inline svg icons of 4 KB and two photographs of 1200 KB,
    // all seen on an earlier pass, now far from the view.
    for (0..203) |_| _ = s.add(.svg).?;
    s.begin();
    for (0..202) |i| s.see(i, .{ 32, 32 }, false);
    const icon = try filled(32 * 32 * 4, 1);
    defer std.testing.allocator.free(icon);
    const photo_px = try filled(600 * 512 * 4, 2);
    defer std.testing.allocator.free(photo_px);
    for (0..200) |i| try std.testing.expect(s.keepPixels(i, .{ .w = 32, .h = 32, .rgba = icon }, .{ 32, 32 }) != null);
    s.pics[200].kind = .img;
    s.pics[201].kind = .img;
    try std.testing.expect(s.keepPixels(200, .{ .w = 600, .h = 512, .rgba = photo_px }, .{ 600, 512 }) != null);
    try std.testing.expect(s.keepPixels(201, .{ .w = 600, .h = 512, .rgba = photo_px }, .{ 600, 512 }) != null);
    // The view moves: a 720x480 photograph in view, 1350 KB, with about
    // 800 KB free.
    s.begin();
    s.pics[202].kind = .img;
    s.see(202, .{ 720, 480 }, true);
    const big = try filled(720 * 480 * 4, 3);
    defer std.testing.allocator.free(big);
    try std.testing.expect(s.keepPixels(202, .{ .w = 720, .h = 480, .rgba = big }, .{ 720, 480 }) != null);
    var icons_gone: usize = 0;
    for (s.pics[0..200]) |p| icons_gone += p.evictions;
    try std.testing.expectEqual(@as(usize, 0), icons_gone);
    try std.testing.expectEqual(@as(u32, 1), s.pics[200].evictions + s.pics[201].evictions);
    // Its line is whole: the names cut short in the middle.
    try std.testing.expectEqual(@as(usize, 1), test_n_lines);
    const line = test_lines[0][0..test_line_lens[0]];
    try std.testing.expect(std.mem.startsWith(u8, line, "picture let go: https://images.example.test/"));
    try std.testing.expect(std.mem.indexOf(u8, line, "\u{2026}") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "of 4096 KB used)"));
}

test "picstore: a picture refused is not decoded again until the store could hold it" {
    const region = try std.testing.allocator.alloc(u8, 1 << 20);
    defer std.testing.allocator.free(region);
    var pics: [3]Pic = undefined;
    var s = Store.init(region, &pics);
    for (0..3) |_| _ = s.add(.img).?;
    const px = try filled(400 * 400 * 4, 5);
    defer std.testing.allocator.free(px);
    s.begin();
    for (0..3) |i| s.see(i, .{ 400, 400 }, false);
    try std.testing.expect(s.keepPixels(0, .{ .w = 400, .h = 400, .rgba = px }, .{ 400, 400 }) != null);
    try std.testing.expect(s.keepPixels(1, .{ .w = 400, .h = 400, .rgba = px }, .{ 400, 400 }) == null);
    // Laid out again, scrolled a little: the same pictures near, the
    // store as full. Not wanted: the decode would be refused again.
    s.begin();
    for (0..3) |i| s.see(i, .{ 400, 400 }, false);
    try std.testing.expect(!s.wanted(1));
    // Picture 0 leaves the view's neighbourhood: its room could be had.
    s.begin();
    s.see(1, .{ 400, 400 }, false);
    try std.testing.expect(s.wanted(1));
    try std.testing.expect(s.keepPixels(1, .{ .w = 400, .h = 400, .rgba = px }, .{ 400, 400 }) != null);
    try std.testing.expect(!s.wanted(1));
}

test "picstore: over a reserve a refused commit is a picture not kept, and nothing let go for it" {
    const host = commit.host;
    host.clear();
    defer host.clear();
    const bytes = 2 << 20;
    const mem = try std.testing.allocator.alignedAlloc(u8, .fromByteUnits(commit.page), bytes);
    defer std.testing.allocator.free(mem);
    var bits: [commit.Region.bitsFor(bytes)]u64 = undefined;
    var region = commit.Region.init(mem, &bits, &host.ops);
    var pics: [3]Pic = undefined;
    var s = Store.initBacked(&region, &pics);
    for (0..3) |_| _ = s.add(.img).?;
    const px = try std.testing.allocator.alloc(u8, 300 * 300 * 4);
    defer std.testing.allocator.free(px);
    @memset(px, 7);
    const bm: layout.Bitmap = .{ .w = 300, .h = 300, .rgba = px };
    s.begin();
    s.see(0, .{ 300, 300 }, false);
    s.see(1, .{ 300, 300 }, true);
    try std.testing.expect(s.keepPixels(0, bm, .{ 300, 300 }) != null);
    try std.testing.expect(region.committed >= 300 * 300 * 4);
    // The account full: the picture in view is refused, though the store
    // has room and a picture out of view could be let go for it.
    host.limit = host.committed;
    try std.testing.expect(s.keepPixels(1, bm, .{ 300, 300 }) == null);
    try std.testing.expect(s.commit_refused and s.pics[0].pixels != null);
    // Given memory again, it is kept; a reset gives every page back.
    host.limit = std.math.maxInt(usize);
    try std.testing.expect(s.keepPixels(1, bm, .{ 300, 300 }) != null);
    s.reset();
    try std.testing.expectEqual(@as(usize, 0), region.committed);
}
