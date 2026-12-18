//! Output modes offered by the current virtual GPU backend. Hardware drivers
//! will supply their own validated timing catalog behind the same output API.
const std = @import("std");
pub const max_w = 1920;
pub const max_h = 1200;
pub const max_pages = (max_w * max_h * 4 + 4095) / 4096;
/// The most pages one shared buffer may have that every program can
/// count on: the kernel's bound (`ipc.shm_max_pages`) is asserted at
/// least this, and a request past its own bound is refused. A program
/// sizing a buffer by its own wants (a page's tile, `webhost.overRows`)
/// bounds it by this, never by a number of its own.
pub const shm_buffer_pages: u64 = max_pages;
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
/// What each of a page flip's buffers is owed: every rectangle changed
/// since that buffer last had its picture brought up to date. A frame's
/// damage is owed to every buffer; bringing one up to date (`take`)
/// pays what it is owed and nothing else. With two buffers the one
/// about to be drawn holds the picture of two frames ago, so it is owed
/// this frame's damage and the last one's: the rule falls out, and a
/// third buffer would need no other code. A buffer that holds nothing
/// yet, or holds another pixel format, is owed the whole screen.
pub fn Owed(comptime nbuf: usize) type {
    return struct {
        const Self = @This();
        pub const max_rects = 8;

        rects: [nbuf][max_rects]Rect = undefined,
        n: [nbuf]usize = @splat(0),
        whole: [nbuf]bool = @splat(true),

        /// A rectangle changed on the screen. Owed rectangles that
        /// overlap it are merged with it when their union is at most a
        /// quarter more than the two apart (a window dragged a few
        /// pixels a move is one rectangle a little larger than the
        /// window, not a stack of nearly the same one: until 2026-12-12
        /// each was kept apart and copied whole, so a present while
        /// dragging wrote more than a whole screen); else kept apart;
        /// when full, merged into the one whose union grows least.
        pub fn damage(o: *Self, r: Rect) void {
            if (r.w == 0 or r.h == 0) return;
            for (0..nbuf) |b| {
                if (o.whole[b]) continue;
                var cur = r;
                var i: usize = 0;
                var inside = false;
                while (i < o.n[b]) {
                    const q = o.rects[b][i];
                    if (contains(q, cur)) {
                        inside = true;
                        break;
                    }
                    const u = unite(q, cur);
                    if (contains(cur, q) or u.w * u.h * 4 <= (q.w * q.h + cur.w * cur.h) * 5) {
                        // Taken into `cur`; the ones looked at before may
                        // now merge with the larger rectangle: again.
                        cur = u;
                        o.n[b] -= 1;
                        o.rects[b][i] = o.rects[b][o.n[b]];
                        i = 0;
                        continue;
                    }
                    i += 1;
                }
                if (inside) continue;
                if (o.n[b] == max_rects) {
                    var best: usize = 0;
                    var best_growth: usize = std.math.maxInt(usize);
                    for (o.rects[b][0..o.n[b]], 0..) |q, j| {
                        const u = unite(q, cur);
                        const growth = u.w * u.h - q.w * q.h;
                        if (growth < best_growth) {
                            best_growth = growth;
                            best = j;
                        }
                    }
                    o.rects[b][best] = unite(o.rects[b][best], cur);
                    continue;
                }
                o.rects[b][o.n[b]] = cur;
                o.n[b] += 1;
            }
        }

        /// Buffer `b` holds nothing usable: the whole screen is owed.
        pub fn forget(o: *Self, b: usize) void {
            o.whole[b] = true;
            o.n[b] = 0;
        }

        pub const Debt = union(enum) { whole, rects: []const Rect };

        /// What `b` is owed, now to be paid: the caller copies it, and
        /// from here `b` owes nothing until the next damage. The slice
        /// lives until the next call on `b`.
        pub fn take(o: *Self, b: usize) Debt {
            defer {
                o.whole[b] = false;
                o.n[b] = 0;
            }
            if (o.whole[b]) return .whole;
            return .{ .rects = o.rects[b][0..o.n[b]] };
        }
    };
}

fn contains(outer: Rect, inner: Rect) bool {
    return inner.x >= outer.x and inner.y >= outer.y and inner.x + inner.w <= outer.x + outer.w and inner.y + inner.h <= outer.y + outer.h;
}

fn unite(a: Rect, b: Rect) Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.w, b.x + b.w);
    const y1 = @max(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

test "a page flip's buffers: no stale pixel across flips, whatever the damage" {
    // The model: a "backing" (the composed picture) and two buffers; each
    // frame some rectangles of the backing change (owed to both), then
    // the back buffer is paid what it is owed and becomes the front. The
    // front must equal the backing after every flip. Also with a buffer
    // forgotten (a format change) now and then.
    const w = 97;
    const h = 61;
    var backing: [w * h]u32 = @splat(0);
    var bufs: [2][w * h]u32 = .{ @splat(0xdead), @splat(0xbeef) };
    var o: Owed(2) = .{};
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var front: usize = 1;
    var frame: u32 = 1;
    while (frame < 4000) : (frame += 1) {
        const k = rnd.uintLessThan(usize, 12); // sometimes more than max_rects
        for (0..k) |_| {
            const x = rnd.uintLessThan(usize, w);
            const y = rnd.uintLessThan(usize, h);
            const r: Rect = .{ .x = x, .y = y, .w = 1 + rnd.uintLessThan(usize, w - x), .h = 1 + rnd.uintLessThan(usize, h - y) };
            for (r.y..r.y + r.h) |yy| for (r.x..r.x + r.w) |xx| {
                backing[yy * w + xx] = frame;
            };
            o.damage(r);
        }
        if (rnd.uintLessThan(u32, 97) == 0) o.forget(rnd.uintLessThan(usize, 2));
        const back = 1 - front;
        switch (o.take(back)) {
            .whole => @memcpy(&bufs[back], &backing),
            .rects => |rs| for (rs) |r| {
                for (r.y..r.y + r.h) |yy| @memcpy(bufs[back][yy * w + r.x ..][0..r.w], backing[yy * w + r.x ..][0..r.w]);
            },
        }
        front = back;
        try std.testing.expectEqualSlices(u32, &backing, &bufs[front]);
    }
}

test "what a buffer is owed: whole at first, then this frame's and the last" {
    var o: Owed(2) = .{};
    try std.testing.expect(o.take(0) == .whole);
    try std.testing.expect(o.take(1) == .whole);
    o.damage(.{ .x = 1, .y = 1, .w = 2, .h = 2 });
    try std.testing.expectEqual(@as(usize, 1), o.take(0).rects.len);
    o.damage(.{ .x = 10, .y = 10, .w = 2, .h = 2 });
    // Buffer 1 is owed both frames' rectangles; buffer 0 only the second.
    try std.testing.expectEqual(@as(usize, 2), o.take(1).rects.len);
    try std.testing.expectEqual(@as(usize, 1), o.take(0).rects.len);
    // A rectangle inside one owed is not owed again; past eight, the
    // ninth goes into the one whose union with it grows least.
    o.damage(.{ .x = 0, .y = 0, .w = 50, .h = 50 });
    o.damage(.{ .x = 5, .y = 5, .w = 5, .h = 5 });
    try std.testing.expectEqual(@as(usize, 1), o.take(1).rects.len);
    for (0..9) |i| o.damage(.{ .x = i * 10, .y = 0, .w = 3, .h = 3 });
    const d = o.take(1).rects;
    try std.testing.expectEqual(@as(usize, 8), d.len);
    var px: usize = 0;
    for (d) |q| px += q.w * q.h;
    try std.testing.expectEqual(@as(usize, 7 * 9 + 13 * 3), px);
}

test "a window dragged: what a buffer is owed is about the window, not a stack of it" {
    // A 700x770 window moved 6 px right and 4 down at a time, a few
    // moves a present, each move's damage the box of where it was and
    // where it went (as the compositor's move does). With two buffers
    // each is owed two presents' moves: before 2026-12-12 every move
    // was its own rectangle, about 4 MB at 32 bits each.
    var o: Owed(2) = .{};
    _ = o.take(0);
    _ = o.take(1);
    var x: usize = 100;
    var y: usize = 100;
    var back: usize = 0;
    var worst: usize = 0;
    for (0..40) |_| {
        for (0..4) |_| {
            o.damage(.{ .x = x, .y = y, .w = 700 + 6, .h = 770 + 4 });
            x += 6;
            y += 4;
        }
        var px: usize = 0;
        switch (o.take(back)) {
            .whole => unreachable,
            .rects => |rs| for (rs) |q| {
                px += q.w * q.h;
            },
        }
        worst = @max(worst, px);
        back = 1 - back;
    }
    // Eight moves of 6 by 4 px: one rectangle of (706+42) x (774+28).
    try std.testing.expectEqual(@as(usize, (700 + 6 + 7 * 6) * (770 + 4 + 7 * 4)), worst);
}

/// A present timed to the frame (DESIGN, "A present timed to the
/// frame"): the compositor's half. The display driver owns the frame
/// clock (its vertical blank interrupt) and says, on asking
/// (`FlipReq.clock`), when the last blank came and how long a frame is,
/// in the system counter's ticks, which the compositor reads too. The
/// compositor owns composition and knows what a present costs it (the
/// copy into the buffer off the screen and the flip call), so it holds
/// the deadline: the slot is the next blank less a margin and the
/// longest of its last presents (`bound`), and a present goes out at
/// the last wake it can count on before the slot, rather than as soon
/// as a frame is owed. It cannot be woken at the slot itself: user
/// space has the kernel's 10 ms tick and no finer timer, so the wake it
/// counts on is that tick (`next_wake`, the compositor's prediction of
/// its next tick), and a present lands somewhere in the tick before the
/// slot. A miss (the flip taken a frame after the blank it aimed at) is
/// safe by construction (the buffer drawn into is one the controller
/// neither shows nor is pointed at until the flip, so a late flip only
/// shows a frame later, whole) and widens the margin. Pure: the times
/// are passed in; host-tested below.
pub const Pacer = struct {
    /// Counter ticks a second.
    hz: u64,
    /// The driver's clock: a blank's time and the frame's length, and
    /// when it was had (counter ticks; `period` 0: none).
    at: u64 = 0,
    period: u64 = 0,
    got: u64 = 0,
    margin: u64 = 0,
    costs: [cost_n]u64 = @splat(0),
    cost_len: u32 = 0,
    cost_i: u32 = 0,
    /// The blank the present in flight aims at (0: none, or not timed).
    target: u64 = 0,
    hits_row: u32 = 0,
    s: Stats = .{},

    /// Presents the bound is the longest of.
    pub const cost_n = 32;
    pub const margin_start_us: u64 = 2000;
    pub const margin_floor_us: u64 = 1000;
    pub const margin_step_us: u64 = 1000;
    pub const margin_max_us: u64 = 8000;
    /// Blanks made in a row before the margin narrows a step.
    pub const narrow_after: u32 = 600;
    pub const narrow_us: u64 = 250;
    /// The bound until a few presents have been timed.
    pub const bound_start_us: u64 = 4000;
    /// The clock is asked again when older than this.
    pub const stale_ms: u64 = 250;

    pub const Stats = struct {
        paced: u32 = 0,
        made: u32 = 0,
        missed: u32 = 0,
        missed_more: u32 = 0,
        past_slot: u32 = 0,
        waits: u32 = 0,
        widened: u32 = 0,
        /// Presents not timed: one costs more than a frame.
        too_long: u32 = 0,
        ahead_sum_us: u64 = 0,
        ahead_max_us: u64 = 0,
    };

    pub fn init(hz: u64) Pacer {
        var p: Pacer = .{ .hz = @max(hz, 1) };
        p.margin = p.ticks(margin_start_us);
        return p;
    }

    pub fn ticks(p: *const Pacer, us: u64) u64 {
        return @intCast(@as(u128, us) * p.hz / 1_000_000);
    }

    pub fn toUs(p: *const Pacer, t: u64) u64 {
        return @intCast(@as(u128, t) * 1_000_000 / p.hz);
    }

    /// The driver's answer to `clock`, had at `now`.
    pub fn setClock(p: *Pacer, at: u64, period: u64, now: u64) void {
        p.at = at;
        p.period = period;
        p.got = now;
    }

    /// A clock recent enough to plan by.
    pub fn fresh(p: *const Pacer, now: u64) bool {
        return p.period != 0 and now -| p.got < p.ticks(stale_ms * 1000);
    }

    /// The first blank after `now`, projected from the clock.
    pub fn nextBlank(p: *const Pacer, now: u64) u64 {
        if (now < p.at) return p.at;
        return p.at + ((now - p.at) / p.period + 1) * p.period;
    }

    /// The longest of the last presents (`bound_start_us` at least
    /// until four have been timed).
    pub fn bound(p: *const Pacer) u64 {
        var b: u64 = 0;
        for (p.costs[0..p.cost_len]) |c| b = @max(b, c);
        if (p.cost_len < 4) b = @max(b, p.ticks(bound_start_us));
        return b;
    }

    /// What a present cost, from the decision to the flip's answer.
    pub fn cost(p: *Pacer, t: u64) void {
        p.costs[p.cost_i] = t;
        p.cost_i = (p.cost_i + 1) % cost_n;
        p.cost_len = @min(p.cost_len + 1, cost_n);
    }

    pub const Plan = enum { now, wait };

    /// A frame is owed and no flip is in flight, at `now`; the
    /// compositor will be woken again by `next_wake` at the latest (its
    /// tick, predicted). `now`: present (aimed at the next blank, kept
    /// in `target`); `wait`: the slot is later than the next wake.
    pub fn plan(p: *Pacer, now: u64, next_wake: u64) Plan {
        const t = p.nextBlank(now);
        const lead = p.margin + p.bound();
        if (lead >= p.period) {
            // A present costs more than a frame: timing it gains
            // nothing; it goes now, as without a clock.
            p.target = 0;
            p.s.too_long +|= 1;
            return .now;
        }
        const slot = t - lead;
        if (now < slot and next_wake < slot) {
            p.s.waits +|= 1;
            return .wait;
        }
        p.target = t;
        p.s.paced +|= 1;
        if (now >= slot) p.s.past_slot +|= 1;
        const ahead = p.toUs(t - now);
        p.s.ahead_sum_us +|= ahead;
        p.s.ahead_max_us = @max(p.s.ahead_max_us, ahead);
        return .now;
    }

    pub const Outcome = enum { none, made, missed };

    /// The flip in flight was seen taken at the blank `taken` (the
    /// driver's clock; 0: not known). Made: the blank aimed at. Missed:
    /// a later one; the margin widens a step (to `margin_max_us`).
    /// After `narrow_after` made in a row it narrows a little (to
    /// `margin_floor_us`).
    pub fn shown(p: *Pacer, taken: u64) Outcome {
        const tgt = p.target;
        p.target = 0;
        if (tgt == 0 or taken == 0 or p.period == 0) return .none;
        const half = p.period / 2;
        if (taken + half >= tgt and taken <= tgt + half) {
            p.s.made +|= 1;
            p.hits_row += 1;
            if (p.hits_row >= narrow_after) {
                p.hits_row = 0;
                p.margin = @max(p.ticks(margin_floor_us), p.margin -| p.ticks(narrow_us));
            }
            return .made;
        }
        if (taken < tgt) return .none;
        const frames = (taken - tgt + half) / p.period;
        p.s.missed +|= 1;
        if (frames > 1) p.s.missed_more +|= 1;
        p.hits_row = 0;
        const wider = @min(p.ticks(margin_max_us), p.margin + p.ticks(margin_step_us));
        if (wider != p.margin) p.s.widened +|= 1;
        p.margin = wider;
        return .missed;
    }

    /// "N presents, M made the blank, K missed (L by 2+ frames), J past
    /// the slot, W waits, X too long to time; ahead of the blank avg/max
    /// A/B ms; margin X ms (widened V), bound Y ms, period P ms". Under
    /// 256 bytes with its prefix.
    pub fn write(p: *const Pacer, w: *std.Io.Writer) void {
        const s = &p.s;
        const avg = if (s.paced == 0) 0 else s.ahead_sum_us / s.paced;
        const per = p.toUs(p.period);
        const mg = p.toUs(p.margin);
        const bd = p.toUs(p.bound());
        w.print("{d} presents, {d} made the blank, {d} missed ({d} by 2+ frames), {d} past the slot, {d} waits, {d} too long to time; ahead of the blank avg/max {d}.{d}/{d}.{d} ms; margin {d}.{d} ms (widened {d}), bound {d}.{d} ms, period {d}.{d:0>2} ms", .{
            s.paced,   s.made,          s.missed,  s.missed_more, s.past_slot,     s.waits,    s.too_long,      avg / 1000, avg % 1000 / 100, s.ahead_max_us / 1000, s.ahead_max_us % 1000 / 100,
            mg / 1000, mg % 1000 / 100, s.widened, bd / 1000,     bd % 1000 / 100, per / 1000, per % 1000 / 10,
        }) catch {};
    }
};

test "a present timed to the frame: the slot, the wake it waits for, a miss widening the margin" {
    const T = std.testing;
    const hz: u64 = 54_000_000;
    var p = Pacer.init(hz);
    const ms = hz / 1000;
    const period: u64 = 902_000; // 16.7 ms
    const at: u64 = 1_000 * ms;
    p.setClock(at, period, at);
    try T.expect(p.fresh(at + 100 * ms));
    try T.expect(!p.fresh(at + 300 * ms));
    // The next blank, projected many frames on.
    try T.expectEqual(at + period, p.nextBlank(at));
    try T.expectEqual(at + 101 * period, p.nextBlank(at + 100 * period + 5));
    // Before four presents were timed the bound is 4 ms: lead 6 ms.
    try T.expectEqual(p.ticks(4000), p.bound());
    const t1 = at + period;
    const slot = t1 - p.ticks(6000);
    // Just after a blank, the next tick (10 ms on) still before the slot:
    // wait for it.
    try T.expectEqual(Pacer.Plan.wait, p.plan(at + ms / 2, at + ms / 2 + 10 * ms));
    try T.expectEqual(@as(u64, 0), p.target);
    // At that tick the one after is past the slot: present, aimed at t1.
    try T.expectEqual(Pacer.Plan.now, p.plan(at + 10 * ms, at + 20 * ms));
    try T.expectEqual(t1, p.target);
    try T.expect(at + 10 * ms < slot);
    try T.expectEqual(@as(u32, 0), p.s.past_slot);
    // Taken at t1: made, the margin as it was.
    try T.expectEqual(Pacer.Outcome.made, p.shown(t1));
    try T.expectEqual(p.ticks(2000), p.margin);
    // A wake past the slot still presents (it may miss).
    try T.expectEqual(Pacer.Plan.now, p.plan(slot + ms, slot + 11 * ms));
    try T.expectEqual(@as(u32, 1), p.s.past_slot);
    // Taken a frame late: missed, the margin a step wider.
    try T.expectEqual(Pacer.Outcome.missed, p.shown(t1 + period));
    try T.expectEqual(p.ticks(3000), p.margin);
    try T.expectEqual(@as(u32, 0), p.s.missed_more);
    // Misses widen it to the cap and no further.
    for (0..10) |_| {
        _ = p.plan(slot + ms, slot + 11 * ms);
        _ = p.shown(p.target + 2 * period);
    }
    try T.expectEqual(p.ticks(8000), p.margin);
    try T.expect(p.s.missed_more > 0);
    // The bound is the longest of the last presents.
    for (0..Pacer.cost_n) |i| p.cost(if (i == 5) 3 * ms else ms);
    try T.expectEqual(3 * ms, p.bound());
    for (0..Pacer.cost_n) |_| p.cost(ms);
    try T.expectEqual(ms, p.bound());
    // Made in a row: the margin narrows, to its floor and no further.
    for (0..Pacer.narrow_after * 40) |_| {
        try T.expectEqual(Pacer.Plan.now, p.plan(at + ms, at + 20 * ms));
        try T.expectEqual(Pacer.Outcome.made, p.shown(p.target));
    }
    try T.expectEqual(p.ticks(1000), p.margin);
    // A present that costs more than a frame is not timed.
    for (0..Pacer.cost_n) |_| p.cost(20 * ms);
    try T.expectEqual(Pacer.Plan.now, p.plan(at + ms, at + 2 * ms));
    try T.expectEqual(@as(u64, 0), p.target);
    try T.expectEqual(Pacer.Outcome.none, p.shown(t1));
    // A blank not known: nothing counted.
    for (0..Pacer.cost_n) |_| p.cost(ms);
    _ = p.plan(at + 15 * ms, at + 25 * ms);
    try T.expectEqual(Pacer.Outcome.none, p.shown(0));
    // The line fits the log's 256 bytes at its widest.
    var big = p;
    big.s = .{ .paced = 99999, .made = 99999, .missed = 99999, .missed_more = 99999, .past_slot = 99999, .waits = 99999, .widened = 99999, .too_long = 99999, .ahead_sum_us = 99999 * 16_000, .ahead_max_us = 16_999 };
    var line: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    w.writeAll("gpu: flips: paced: ") catch {};
    big.write(&w);
    try T.expect(w.buffered().len < line.len);
    try T.expect(std.mem.endsWith(u8, w.buffered(), " ms"));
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
