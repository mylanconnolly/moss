//! What a frame changed: a program that paints its whole window every
//! time (the widget runtime, the bar, the dock) keeps a hash of each tile
//! of what it last committed, hashes the tiles again after painting, and
//! commits only the rectangles whose tiles came out different — or
//! nothing, when nothing did. The window is still painted whole; what is
//! saved is the compositor recomposing it and the screen being written.
//!
//! A tile is `tile_w` x `tile_h` pixels. Its hash runs sixteen 32-bit
//! lanes, each `(lane ^ pixel) * K` over the pixels that fall in it (K
//! odd: every step is a bijection in both the lane and the pixel), so a
//! change confined to one lane always changes that lane, and the fold of
//! the lanes into 64 bits is a bijection in each lane in turn: a change
//! to one pixel can never hash the same. Two changes in one tile collide
//! with odds of about 2^-64.
//!
//! Changed tiles become rectangles band by band: each row of tiles gives
//! the span from its first changed tile to its last, and a band that
//! touches the one above it joins it. More than `max_rects` rectangles,
//! and the commit is their bounding box.
const std = @import("std");

pub const tile_w = 64;
pub const tile_h = 16;
/// The largest window: the largest output (shared/display.zig's, which
/// the frame checks this against; the toolkit does not import the wire).
pub const max_w = 1920;
pub const max_h = 1200;
pub const max_cols = (max_w + tile_w - 1) / tile_w;
pub const max_rows = (max_h + tile_h - 1) / tile_h;
pub const max_rects = 4;

/// Which buffer the hashes describe: a different surface, buffer or size
/// is a window the compositor has not been shown, and commits whole.
pub const Key = struct { surface: u64 = 0, buffer: usize = 0, w: usize = 0, h: usize = 0 };
pub const Rect = struct { x: usize, y: usize, w: usize, h: usize };

pub const Tracker = struct {
    key: Key = .{},
    valid: bool = false,
    hashes: [max_cols * max_rows]u64 = undefined,

    /// The compositor may not show what the hashes say (a refused commit):
    /// the next diff commits the whole window.
    pub fn forget(self: *Tracker) void {
        self.valid = false;
    }

    /// Hash `px` (key.w x key.h, rows packed) and put in `out` the
    /// rectangles that changed since the last call: none when nothing did,
    /// the whole buffer when the key is new. Returns how many.
    pub fn diff(self: *Tracker, key: Key, px: [*]const u32, out: *[max_rects]Rect) usize {
        const whole: Rect = .{ .x = 0, .y = 0, .w = key.w, .h = key.h };
        if (key.w == 0 or key.h == 0) return 0;
        const cols = (key.w + tile_w - 1) / tile_w;
        const rows = (key.h + tile_h - 1) / tile_h;
        if (cols > max_cols or rows > max_rows) {
            self.valid = false;
            out[0] = whole;
            return 1;
        }
        const fresh = !self.valid or !std.meta.eql(self.key, key);
        var n: usize = 0;
        var over = false;
        var cur: ?Rect = null;
        var box: ?Rect = null;
        for (0..rows) |ty| {
            var first: ?usize = null;
            var last: usize = 0;
            const y0 = ty * tile_h;
            const th = @min(tile_h, key.h - y0);
            for (0..cols) |tx| {
                const x0 = tx * tile_w;
                const tw = @min(tile_w, key.w - x0);
                const h = tileHash(px, key.w, x0, y0, tw, th);
                const slot = &self.hashes[ty * max_cols + tx];
                if (fresh or slot.* != h) {
                    if (first == null) first = tx;
                    last = tx;
                }
                slot.* = h;
            }
            if (fresh) continue;
            const f = first orelse {
                if (cur) |c| push(out, &n, &over, c);
                cur = null;
                continue;
            };
            const rx = f * tile_w;
            const band: Rect = .{ .x = rx, .y = y0, .w = @min((last + 1) * tile_w, key.w) - rx, .h = th };
            box = if (box) |b| unite(b, band) else band;
            if (cur) |c| {
                if (c.x <= band.x + band.w and band.x <= c.x + c.w) {
                    cur = unite(c, band);
                    continue;
                }
                push(out, &n, &over, c);
            }
            cur = band;
        }
        self.key = key;
        self.valid = true;
        if (fresh) {
            out[0] = whole;
            return 1;
        }
        if (cur) |c| push(out, &n, &over, c);
        if (over) {
            out[0] = box.?;
            return 1;
        }
        return n;
    }
};

fn push(out: *[max_rects]Rect, n: *usize, over: *bool, r: Rect) void {
    if (n.* == max_rects) {
        over.* = true;
        return;
    }
    out[n.*] = r;
    n.* += 1;
}

fn unite(a: Rect, b: Rect) Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.w, b.x + b.w);
    const y1 = @max(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

const lanes = 16;
const V = @Vector(lanes, u32);

/// One tile's hash (see the file comment). Rows are read sixteen pixels
/// at a time, which the compiler keeps in vector registers.
pub fn tileHash(px: [*]const u32, stride: usize, x0: usize, y0: usize, w: usize, h: usize) u64 {
    const k: V = @splat(0x85EB_CA6B);
    var acc: V = @splat(0x9E37_79B9);
    for (0..h) |r| {
        const row = px + (y0 + r) * stride + x0;
        var i: usize = 0;
        while (i + lanes <= w) : (i += lanes) {
            const v: V = row[i..][0..lanes].*;
            acc = (acc ^ v) *% k;
        }
        if (i < w) {
            var tail: [lanes]u32 = @splat(0);
            for (0..w - i) |j| tail[j] = row[i + j];
            acc = (acc ^ @as(V, tail)) *% k;
        }
    }
    const a: [lanes]u32 = acc;
    var hash: u64 = 0xcbf2_9ce4_8422_2325;
    for (a) |lane| hash = (hash ^ lane) *% 0x0000_0100_0000_01b3;
    return hash;
}

test "a frame that changed nothing commits nothing; the first commits whole" {
    var t: Tracker = .{};
    var px: [200 * 100]u32 = @splat(0x00112233);
    var out: [max_rects]Rect = undefined;
    const key: Key = .{ .surface = 1, .buffer = 1, .w = 200, .h = 100 };
    try std.testing.expectEqual(@as(usize, 1), t.diff(key, &px, &out));
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 200, .h = 100 }, out[0]);
    try std.testing.expectEqual(@as(usize, 0), t.diff(key, &px, &out));
    // A new size is a new window.
    try std.testing.expectEqual(@as(usize, 1), t.diff(.{ .surface = 1, .buffer = 1, .w = 100, .h = 200 }, &px, &out));
    t.forget();
    try std.testing.expectEqual(@as(usize, 1), t.diff(.{ .surface = 1, .buffer = 1, .w = 100, .h = 200 }, &px, &out));
}

test "one pixel changed commits its tile, clipped to the buffer" {
    var t: Tracker = .{};
    var px: [200 * 100]u32 = @splat(0);
    var out: [max_rects]Rect = undefined;
    const key: Key = .{ .surface = 1, .buffer = 1, .w = 200, .h = 100 };
    _ = t.diff(key, &px, &out);
    px[99 * 200 + 199] = 1; // the last pixel: the edge tile, short both ways
    try std.testing.expectEqual(@as(usize, 1), t.diff(key, &px, &out));
    try std.testing.expectEqual(Rect{ .x = 192, .y = 96, .w = 8, .h = 4 }, out[0]);
    // Every pixel of a tile, one at a time, is seen.
    for (0..tile_h) |y| for (0..tile_w) |x| {
        px[y * 200 + x] +%= 7;
        try std.testing.expectEqual(@as(usize, 1), t.diff(key, &px, &out));
        try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 64, .h = 16 }, out[0]);
    };
}

test "bands join down a column; apart they stay apart; too many is their box" {
    var t: Tracker = .{};
    var px: [640 * 320]u32 = @splat(0);
    var out: [max_rects]Rect = undefined;
    const key: Key = .{ .surface = 1, .buffer = 1, .w = 640, .h = 320 };
    _ = t.diff(key, &px, &out);
    // A field two tiles tall at the left, a clock lower down at the right.
    px[10 * 640 + 5] = 1;
    px[20 * 640 + 70] = 1;
    px[200 * 640 + 600] = 1;
    try std.testing.expectEqual(@as(usize, 2), t.diff(key, &px, &out));
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 128, .h = 32 }, out[0]);
    try std.testing.expectEqual(Rect{ .x = 576, .y = 192, .w = 64, .h = 16 }, out[1]);
    // Five separate rows of change: their bounding box.
    for (0..5) |i| px[(i * 64 + 1) * 640 + 1] = 9;
    try std.testing.expectEqual(@as(usize, 1), t.diff(key, &px, &out));
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 64, .h = 272 }, out[0]);
}
