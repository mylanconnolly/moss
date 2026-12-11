//! Output modes offered by the current virtual GPU backend. Hardware drivers
//! will supply their own validated timing catalog behind the same output API.
const std = @import("std");
pub const max_w = 1920;
pub const max_h = 1200;
pub const max_pages = (max_w * max_h * 4 + 4095) / 4096;
pub const Mode = struct { w: u32, h: u32 };
pub const modes = [_]Mode{ .{ .w = 1024, .h = 768 }, .{ .w = 1280, .h = 720 }, .{ .w = 1280, .h = 800 }, .{ .w = 1280, .h = 1024 }, .{ .w = 1600, .h = 900 }, .{ .w = 1920, .h = 1080 }, .{ .w = 1920, .h = 1200 } };
pub fn valid(w: u32, h: u32) bool {
    return w >= 1024 and h >= 720 and w <= max_w and h <= max_h;
}
/// A pixel as the display service keeps it (blue in the low byte,
/// then green, then red) as the sixteen bits of a 5-6-5 frame buffer.
pub fn rgb565(word: u32) u16 {
    const r: u16 = @truncate(word >> 19 & 0x1f);
    const g: u16 = @truncate(word >> 10 & 0x3f);
    const b: u16 = @truncate(word >> 3 & 0x1f);
    return r << 11 | g << 5 | b;
}
/// The display service's backing: 32-bit pixels, `stride` bytes a row,
/// in pieces mapped apart (each `chunk_bytes` long but the last; piece
/// c's first byte at address `chunks[c]`).
pub const Backing = struct { chunks: []const u64, chunk_bytes: usize, stride: usize };
/// A screen in plain memory: `w` x `h` pixels of `bytes` (4 or 2) each,
/// `pitch` bytes a row, from address `base`.
pub const Screen = struct { base: u64, pitch: usize, bytes: usize, w: usize, h: usize };
pub const Rect = struct { x: usize, y: usize, w: usize, h: usize };

/// Copy one rectangle of the backing to the screen (a firmware frame
/// buffer: the Pi's), clipped to the screen: a row at a time, each
/// piece in the widest stores the copy makes, 16-bit pixels packed in
/// ordinary memory first. The screen is never read. Host-tested below
/// against a whole-screen copy (16 and 32 bits; rectangles far apart,
/// overlapping, clipped at the edges, odd-sized, and rows that cross a
/// piece of the backing).
pub fn copyRect(b: Backing, scr: Screen, r: Rect) void {
    if (r.x >= scr.w or r.y >= scr.h) return;
    const w = @min(r.w, scr.w - r.x);
    const h = @min(r.h, scr.h - r.y);
    var y = r.y;
    while (y < r.y + h) : (y += 1) {
        var off = y * b.stride + r.x * 4;
        var d = scr.base + y * scr.pitch + r.x * scr.bytes;
        var left = w;
        while (left > 0) {
            const c = off / b.chunk_bytes;
            if (c >= b.chunks.len) return;
            const within = off - c * b.chunk_bytes;
            const n = @min(left, (b.chunk_bytes - within) / 4);
            const src: [*]const u32 = @ptrFromInt(b.chunks[c] + within);
            if (scr.bytes == 4) {
                const dst: [*]u32 = @ptrFromInt(d);
                @memcpy(dst[0..n], src[0..n]);
            } else {
                var packed16: [256]u16 = undefined;
                var done: usize = 0;
                while (done < n) {
                    const take: usize = @min(n - done, packed16.len);
                    for (0..take) |i| packed16[i] = rgb565(src[done + i]);
                    const dst: [*]u16 = @ptrFromInt(d + done * 2);
                    @memcpy(dst[0..take], packed16[0..take]);
                    done += take;
                }
            }
            off += n * 4;
            d += n * scr.bytes;
            left -= n;
        }
    }
}

test "the copy out to a plain screen, against a whole copy" {
    const a = std.testing.allocator;
    // A small screen, and pieces small enough that rows cross them at
    // odd places (a piece is 3 rows and 52 bytes).
    const sw = 61;
    const sh = 37;
    const stride = sw * 4;
    const chunk_bytes = 3 * stride + 52;
    const total = stride * sh;
    const nchunks = (total + chunk_bytes - 1) / chunk_bytes;
    const pieces = try a.alloc([]u32, nchunks);
    defer a.free(pieces);
    var addrs: [64]u64 = undefined;
    for (pieces, 0..) |*p, c| {
        p.* = try a.alloc(u32, chunk_bytes / 4);
        addrs[c] = @intFromPtr(p.*.ptr);
    }
    defer for (pieces) |p| a.free(p);
    const back: Backing = .{ .chunks = addrs[0..nchunks], .chunk_bytes = chunk_bytes, .stride = stride };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    for ([_]usize{ 4, 2 }) |bytes| {
        const pitch = sw * bytes + 4 * bytes; // a pitch wider than the row
        const got = try a.alignedAlloc(u8, .@"4", pitch * sh);
        defer a.free(got);
        const want = try a.alloc(u8, pitch * sh);
        defer a.free(want);
        @memset(got, 0xa5);
        const scr: Screen = .{ .base = @intFromPtr(got.ptr), .pitch = pitch, .bytes = bytes, .w = sw, .h = sh };
        const rects = [_]Rect{
            .{ .x = 0, .y = 0, .w = sw, .h = sh }, // the whole screen first
            .{ .x = 3, .y = 2, .w = 11, .h = 16 }, // an arrow
            .{ .x = 45, .y = 25, .w = 11, .h = 16 }, // and one far from it
            .{ .x = 5, .y = 4, .w = 17, .h = 9 }, // overlapping the first
            .{ .x = 55, .y = 30, .w = 11, .h = 16 }, // clipped right and below
            .{ .x = 0, .y = 36, .w = 61, .h = 1 }, // the last row
            .{ .x = 60, .y = 0, .w = 1, .h = 37 }, // the last column
            .{ .x = 7, .y = 3, .w = 53, .h = 5 }, // rows across pieces
            .{ .x = 70, .y = 40, .w = 5, .h = 5 }, // off the screen: nothing
        };
        for (rects) |r| {
            // New pixels in the backing everywhere, as a frame would draw,
            // then that rectangle copied out.
            for (pieces) |p| for (p) |*px| {
                px.* = rnd.int(u32) & 0x00ff_ffff;
            };
            copyRect(back, scr, r);
            // What the screen must hold now: inside the (clipped) rect the
            // backing's pixels, outside it what was there.
            if (r.x >= sw or r.y >= sh) continue;
            const x1 = @min(r.x + r.w, sw);
            const y1 = @min(r.y + r.h, sh);
            for (r.y..y1) |y| for (r.x..x1) |x| {
                const off = y * stride + x * 4;
                const px = pieces[off / chunk_bytes][(off % chunk_bytes) / 4];
                const at = y * pitch + x * bytes;
                if (bytes == 4) std.mem.writeInt(u32, want[at..][0..4], px, .little) else std.mem.writeInt(u16, want[at..][0..2], rgb565(px), .little);
            };
            if (r.w == sw and r.h == sh) {
                // The first: the whole screen. Outside the rows' pixels
                // (the pitch's tail) nothing was written.
                for (0..sh) |y| @memset(want[y * pitch + sw * bytes .. (y + 1) * pitch], 0xa5);
            }
            try std.testing.expectEqualSlices(u8, want, got);
        }
    }
}

test "a pixel in sixteen bits" {
    try std.testing.expectEqual(@as(u16, 0xffff), rgb565(0x00ff_ffff));
    try std.testing.expectEqual(@as(u16, 0xf800), rgb565(0x00ff_0000));
    try std.testing.expectEqual(@as(u16, 0x07e0), rgb565(0x0000_ff00));
    try std.testing.expectEqual(@as(u16, 0x001f), rgb565(0xff00_00ff));
    try std.testing.expectEqual(@as(u16, 0x34d9), rgb565(0x0033_99cc));
}
pub fn offered(w: u32, h: u32, preferred: Mode) bool {
    if (!valid(w, h)) return false;
    if (w == preferred.w and h == preferred.h) return true;
    for (modes) |m| if (m.w == w and m.h == h) return true;
    return false;
}
test "output modes respect backing limits and reject arbitrary requests" {
    const preferred: Mode = .{ .w = 1366, .h = 768 };
    for (modes) |m| {
        try std.testing.expect(offered(m.w, m.h, preferred));
        try std.testing.expect((@as(usize, m.w) * m.h * 4 + 4095) / 4096 <= max_pages);
    }
    try std.testing.expect(offered(1366, 768, preferred));
    try std.testing.expect(!offered(1000, 800, preferred));
    try std.testing.expect(!offered(3840, 2160, .{ .w = 3840, .h = 2160 }));
}
