//! Scrolling a painted viewport: the rows that stay in view move by the
//! distance and only what that cannot be right for is painted again —
//! the band that came into view, and the rows a `position: fixed` or
//! `position: sticky` box covers (where it was, carried along by the
//! move, and where it is now). Until 2026-12-15 a page with one fixed or
//! sticky box anywhere was painted whole on every step (Wikipedia's has
//! both: a fixed header parked above the viewport, a sticky side menu),
//! so a wheel notch cost a full 1880×980 paint where it now costs a
//! band.
//!
//! What a scroll moves rigidly is everything painted in document
//! coordinates. What does not: a fixed box (painted in the viewport's),
//! a sticky box whose stuck offset changed with the scroll, and a
//! background attached to the viewport. `Pins` lists the first two once
//! per layout; a layout with the third, or with a pinned box turned or
//! scaled by a transform (whose reach the painter alone knows), is
//! painted whole, as before.
const std = @import("std");
const ui = @import("../ui.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const style = @import("style.zig");

const Layout = layout.Layout;
const BoxId = layout.BoxId;

/// What does not move with the page, found once per layout.
pub const Pins = struct {
    /// Every `position: fixed` box, and every sticky one outside a fixed
    /// subtree.
    fixed: []const Pin = &.{},
    sticky: []const Pin = &.{},
    /// A scroll can only be shown by painting the viewport whole.
    whole: bool = false,
    /// The scroll containers that can scroll (a wheel over one may be
    /// its, not the page's); none means a wheel is always the page's.
    scrollers: []const BoxId = &.{},

    /// A pinned subtree: its box, and the rows its pixels may cover in
    /// the coordinates it was laid out in (the viewport's for a fixed
    /// box, the document's for a sticky one, before its offset): its
    /// boxes and lines, a fixed descendant aside (that is a pin of its
    /// own), widened by the largest vertical translation in it and a
    /// few pixels for a focus ring or a caret.
    pub const Pin = struct { box: BoxId, left: f64, top: f64, right: f64, bottom: f64 };

    /// Rings and carets reach a few pixels past a border box.
    const slack: f64 = 4;

    pub fn collect(a: std.mem.Allocator, l: *const Layout) error{OutOfMemory}!Pins {
        var fixed: std.ArrayList(Pin) = .empty;
        var sticky: std.ArrayList(Pin) = .empty;
        var scrollers: std.ArrayList(BoxId) = .empty;
        var stack: std.ArrayList(BoxId) = .empty;
        var whole = false;
        var bi: usize = 0;
        while (bi < l.boxes.len) {
            const run = l.boxes.slice(bi);
            const base = bi;
            bi += run.len;
            for (run, 0..) |*b, k| {
                if (b.kind == .text) continue;
                const id: BoxId = @intCast(base + k);
                const st = b.style;
                if (st.display == .none) continue;
                if (st.background_attachment == .fixed and st.background_image != .none) whole = true;
                if (layout.isScrollContainer(b) and b.laid_out and layout.scrollMax(l, id) > 0) try scrollers.append(a, id);
                const list = if (st.position == .fixed) &fixed else if (st.position == .sticky and !layout.inFixed(l, id)) &sticky else continue;
                const pin = try pinOf(a, l, id, &stack) orelse {
                    whole = true;
                    continue;
                };
                try list.append(a, pin);
            }
        }
        stack.deinit(a);
        return .{ .fixed = fixed.items, .sticky = sticky.items, .whole = whole, .scrollers = scrollers.items };
    }

    /// A pinned subtree's rows; null when a transform other than a
    /// translation is in it (where it reaches is the painter's to know).
    fn pinOf(a: std.mem.Allocator, l: *const Layout, id: BoxId, stack: *std.ArrayList(BoxId)) error{OutOfMemory}!?Pin {
        const root = l.get(id);
        var left = root.x;
        var top = root.y;
        var right = root.x + root.w;
        var bottom = root.y + root.h;
        var reach: f64 = slack;
        var reach_x: f64 = slack;
        stack.clearRetainingCapacity();
        try stack.append(a, id);
        while (stack.pop()) |cid| {
            const b = l.get(cid);
            if (cid != id and b.style.position == .fixed) continue;
            for (b.style.transform_fns) |f| switch (f) {
                .translate => |t| {
                    reach_x += @abs(resolveLP(t[0], b.w));
                    reach += @abs(resolveLP(t[1], b.h));
                },
                else => return null,
            };
            if (b.laid_out and b.kind != .text and b.kind != .inline_box) {
                left = @min(left, b.x);
                top = @min(top, b.y);
                right = @max(right, b.x + b.w);
                bottom = @max(bottom, b.y + b.h);
            }
            for (b.lines.items) |ln| {
                left = @min(left, ln.x);
                top = @min(top, ln.y);
                right = @max(right, ln.x + ln.w);
                bottom = @max(bottom, ln.y + ln.h);
            }
            try stack.appendSlice(a, b.children.items);
        }
        return .{ .box = id, .left = left - reach_x, .top = top - reach, .right = right + reach_x, .bottom = bottom + reach };
    }

    fn resolveLP(lp: style.LengthPercent, of: f64) f64 {
        return switch (lp) {
            .px => |x| x,
            .percent => |pc| of * pc / 100,
            .calc => |c| c.of(of),
        };
    }

    /// Whether a scroll container that can scroll is under a viewport
    /// point (then the wheel there may be its).
    pub fn scrollerAt(p: *const Pins, l: *const Layout, x: f64, y: f64, scroll_y: f64) bool {
        for (p.scrollers) |id| {
            const b = l.get(id);
            if (x < b.x or x >= b.x + b.w) continue;
            const top = (if (layout.inFixed(l, id)) b.y else b.y - scroll_y) + layout.flowOffset(l, id, scroll_y);
            if (y >= top and y < top + b.h) return true;
        }
        return false;
    }
};

/// The viewport's buffers: `dst` is painted, `src` holds the frame now
/// shown (the same buffer when there is only one).
pub const Frame = struct {
    dst: [*]u32,
    src: [*]const u32,
    w: usize,
    h: usize,
    /// What the viewport is filled with under the page.
    ground: u32 = 0xffffff,
};

pub const Result = struct {
    /// Painted whole (the step was a viewport or more, or the layout
    /// forbids moving rows).
    whole: bool = false,
    /// Pixels painted, and in how many rects (each a walk of the
    /// layout).
    pixels: usize = 0,
    rects: usize = 0,
};

/// Paint the viewport whole at `y`.
pub fn paintWhole(l: *const Layout, f: Frame, y: f64, opts: paint.Options) paint.Error!Result {
    const canvas = ui.Canvas.init(f.dst, f.w, f.h);
    canvas.fillAll(f.ground);
    try paint.paintWith(l, &canvas, y, opts);
    return .{ .whole = true, .pixels = f.w * f.h, .rects = 1 };
}

const max_rects = 16;
/// A rect of viewport pixels, [x0, x1) × [y0, y1).
const Rect = struct {
    x0: usize,
    y0: usize,
    x1: usize,
    y1: usize,

    fn area(r: Rect) usize {
        return (r.x1 - r.x0) * (r.y1 - r.y0);
    }
    fn hull(r: Rect, o: Rect) Rect {
        return .{ .x0 = @min(r.x0, o.x0), .y0 = @min(r.y0, o.y0), .x1 = @max(r.x1, o.x1), .y1 = @max(r.y1, o.y1) };
    }
};
const Rects = struct {
    items: [max_rects]Rect = undefined,
    n: usize = 0,
    w: usize,
    h: usize,

    /// A span of the viewport (fractional, unclamped); false when the
    /// list is full even after joining.
    fn add(rs: *Rects, x0: f64, y0: f64, x1: f64, y1: f64) bool {
        const wf: f64 = @floatFromInt(rs.w);
        const hf: f64 = @floatFromInt(rs.h);
        const r: Rect = .{
            .x0 = @intFromFloat(@min(wf, @max(0, @floor(x0)))),
            .y0 = @intFromFloat(@min(hf, @max(0, @floor(y0)))),
            .x1 = @intFromFloat(@min(wf, @max(0, @ceil(x1)))),
            .y1 = @intFromFloat(@min(hf, @max(0, @ceil(y1)))),
        };
        if (r.x1 <= r.x0 or r.y1 <= r.y0) return true; // off the viewport
        if (rs.n == max_rects) {
            rs.join();
            if (rs.n == max_rects) return false;
        }
        rs.items[rs.n] = r;
        rs.n += 1;
        return true;
    }

    /// Join rects whose hull costs little more than the two (each rect
    /// is a walk of the layout, which costs more than a few pixels).
    fn join(rs: *Rects) void {
        var changed = true;
        while (changed) {
            changed = false;
            var i: usize = 0;
            while (i < rs.n) : (i += 1) {
                var j = i + 1;
                while (j < rs.n) {
                    const u = rs.items[i].hull(rs.items[j]);
                    if (u.area() <= (rs.items[i].area() + rs.items[j].area()) * 5 / 4 + 32 * rs.w) {
                        rs.items[i] = u;
                        rs.items[j] = rs.items[rs.n - 1];
                        rs.n -= 1;
                        changed = true;
                    } else j += 1;
                }
            }
        }
    }

    fn area(rs: *const Rects) usize {
        var t: usize = 0;
        for (rs.items[0..rs.n]) |r| t += r.area();
        return t;
    }
};

/// Show the page at `new_y` where `src` showed it at `old_y`: the rows
/// move, and the rects nothing moved into correctly are painted.
pub fn scrollTo(l: *const Layout, pins: *const Pins, f: Frame, old_y: f64, new_y: f64, opts: paint.Options) paint.Error!Result {
    const moved_f = new_y - old_y;
    const hf: f64 = @floatFromInt(f.h);
    const wf: f64 = @floatFromInt(f.w);
    if (pins.whole or moved_f != @round(moved_f) or @abs(moved_f) >= hf) return paintWhole(l, f, new_y, opts);
    if (moved_f == 0) {
        if (f.dst != f.src) @memcpy(f.dst[0 .. f.w * f.h], f.src[0 .. f.w * f.h]);
        return .{};
    }
    var rs: Rects = .{ .w = f.w, .h = f.h };
    // The band that came into view.
    _ = if (moved_f > 0) rs.add(0, hf - moved_f, wf, hf) else rs.add(0, 0, wf, -moved_f);
    // A fixed box: where its old pixels were carried, and where it is.
    for (pins.fixed) |p| {
        if (!rs.add(p.left, p.top, p.right, p.bottom)) return paintWhole(l, f, new_y, opts);
        if (!rs.add(p.left, p.top - moved_f, p.right, p.bottom - moved_f)) return paintWhole(l, f, new_y, opts);
    }
    // A sticky box whose offset changed with the scroll: the same.
    for (pins.sticky) |p| {
        const off_old = layout.flowOffset(l, p.box, old_y);
        const off_new = layout.flowOffset(l, p.box, new_y);
        if (off_old == off_new) continue; // carried along with its rows
        if (!rs.add(p.left, p.top + off_old - new_y, p.right, p.bottom + off_old - new_y)) return paintWhole(l, f, new_y, opts);
        if (!rs.add(p.left, p.top + off_new - new_y, p.right, p.bottom + off_new - new_y)) return paintWhole(l, f, new_y, opts);
    }
    rs.join();
    const painted = rs.area();
    // Most of the viewport anyway: one walk beats several.
    if (painted * 4 >= f.w * f.h * 3) return paintWhole(l, f, new_y, opts);
    // The rows that stay, from the shown frame (overlapping when it is
    // the same buffer: the direction of the copy matters).
    const nm: usize = @intFromFloat(@abs(moved_f));
    const keep = f.h - nm;
    if (moved_f > 0) {
        std.mem.copyForwards(u32, f.dst[0 .. keep * f.w], f.src[nm * f.w .. f.h * f.w]);
    } else {
        std.mem.copyBackwards(u32, f.dst[nm * f.w .. f.h * f.w], f.src[0 .. keep * f.w]);
    }
    var canvas = ui.Canvas.init(f.dst, f.w, f.h);
    for (rs.items[0..rs.n]) |r| {
        canvas.clip_x0 = r.x0;
        canvas.clip_x1 = r.x1;
        canvas.clip_y0 = r.y0;
        canvas.clip_y1 = r.y1;
        canvas.fillRect(r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0, f.ground);
        try paint.paintWith(l, &canvas, new_y, opts);
    }
    return .{ .pixels = painted, .rects = rs.n };
}

// ------------------------------------------------------------------ tests

const html = @import("html.zig");

const Rendered = struct { l: *Layout, w: usize, h: usize };

fn layOut(a: std.mem.Allocator, src: []const u8, w: usize, h: usize) !Rendered {
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocument(a, doc, styles, fixed.fonts(), @floatFromInt(w), @floatFromInt(h));
    return .{ .l = l, .w = w, .h = h };
}

/// Scroll through the page in `steps` (down to the end and back up),
/// each step through `scrollTo` from the frame before, and see every
/// frame equal a whole paint at the same place.
fn expectScrollsLikeWhole(src: []const u8, steps: []const f64, double: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, src, 160, 240);
    const pins = try Pins.collect(a, r.l);
    const bufs = [2][]u32{ try a.alloc(u32, r.w * r.h), try a.alloc(u32, r.w * r.h) };
    const want = try a.alloc(u32, r.w * r.h);
    var shown: usize = 0;
    _ = try paintWhole(r.l, .{ .dst = bufs[0].ptr, .src = bufs[0].ptr, .w = r.w, .h = r.h }, 0, .{});
    var y: f64 = 0;
    const max_y = @max(0, @floor(r.l.height - @as(f64, @floatFromInt(r.h))));
    var banded: usize = 0;
    for (steps) |dy| {
        const ny = @min(max_y, @max(0, y + dy));
        const dst: usize = if (double) shown ^ 1 else shown;
        const res = try scrollTo(r.l, &pins, .{ .dst = bufs[dst].ptr, .src = bufs[shown].ptr, .w = r.w, .h = r.h }, y, ny, .{});
        if (!res.whole and res.pixels > 0) banded += 1;
        shown = dst;
        y = ny;
        _ = try paintWhole(r.l, .{ .dst = want.ptr, .src = want.ptr, .w = r.w, .h = r.h }, y, .{});
        for (bufs[shown], want, 0..) |g, wv, i| if (g != wv) {
            std.debug.print("scroll to {d}: first difference at ({d}, {d}): {x:0>6} vs {x:0>6}\n", .{ y, i % r.w, i / r.w, g & 0xffffff, wv & 0xffffff });
            return error.TestExpectedEqual;
        };
    }
    // The steps were banded, not painted whole behind the test's back.
    if (banded * 2 < steps.len) std.debug.print("only {d} of {d} steps banded\n", .{ banded, steps.len });
    try std.testing.expect(banded * 2 >= steps.len);
}

const long_page =
    \\<!DOCTYPE html><body style="margin:0;background:#fff">
    \\<div style="position:fixed;top:0;left:0;right:0;height:12px;background:#123456"></div>
    \\<div style="position:fixed;bottom:0;left:20px;width:30px;height:9px;background:#654321;transform:translateY(-4px)"></div>
    \\<div style="position:fixed;top:0;left:0;right:0;height:30px;background:#0000aa;transform:translateY(-100%)"></div>
    \\<div style="height:40px;background:#eee"></div>
    \\<div style="display:flex">
    \\<div style="width:40px"><div style="position:sticky;top:12px;height:50px;background:#00aa00"></div></div>
    \\<div style="flex:1">
    \\<div style="height:30px;background:#c00"></div><div style="height:30px;background:#0c0"></div>
    \\<div style="height:30px;background:#00c"></div><div style="height:30px;background:#cc0"></div>
    \\<div style="height:30px;background:#0cc"></div><div style="height:30px;background:#c0c"></div>
    \\<div style="height:30px;background:#888"></div><div style="height:30px;background:#444"></div>
    \\<div style="height:30px;background:#c00"></div><div style="height:30px;background:#0c0"></div>
    \\<div style="height:30px;background:#00c"></div><div style="height:30px;background:#cc0"></div>
    \\</div></div>
    \\<div style="height:200px;background:linear-gradient(#fff,#000)"></div>
    \\</body>
;

test "scroll: banded steps over fixed and sticky boxes equal whole paints" {
    const steps = [_]f64{ 7, 13, 1, 40, 25, 60, 3, 90, 119, 33, -5, -48, -1, -100, -20, -77, -200, 300, -64 };
    try expectScrollsLikeWhole(long_page, &steps, false);
    try expectScrollsLikeWhole(long_page, &steps, true);
}

test "scroll: a page with nothing pinned paints only the band" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, "<!DOCTYPE html><body style='margin:0'><div style='height:2000px;background:linear-gradient(red,blue)'></div>", 100, 80);
    const pins = try Pins.collect(a, r.l);
    try std.testing.expect(pins.fixed.len == 0 and pins.sticky.len == 0 and !pins.whole);
    const buf = try a.alloc(u32, r.w * r.h);
    _ = try paintWhole(r.l, .{ .dst = buf.ptr, .src = buf.ptr, .w = r.w, .h = r.h }, 0, .{});
    const res = try scrollTo(r.l, &pins, .{ .dst = buf.ptr, .src = buf.ptr, .w = r.w, .h = r.h }, 0, 10, .{});
    try std.testing.expectEqual(@as(usize, 10 * r.w), res.pixels);
    try std.testing.expectEqual(@as(usize, 1), res.rects);
}

test "scroll: a rotated fixed box paints whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, "<!DOCTYPE html><body style='margin:0'><div style='position:fixed;top:0;width:20px;height:20px;transform:rotate(30deg)'></div><div style='height:2000px'></div>", 100, 80);
    const pins = try Pins.collect(a, r.l);
    try std.testing.expect(pins.whole);
}

test "scroll: a scroll container that can scroll is found under the point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, "<!DOCTYPE html><body style='margin:0'><div style='height:50px;overflow:auto'><div style='height:400px'></div></div><div style='height:2000px'></div>", 100, 80);
    const pins = try Pins.collect(a, r.l);
    try std.testing.expectEqual(@as(usize, 1), pins.scrollers.len);
    try std.testing.expect(pins.scrollerAt(r.l, 10, 10, 0));
    try std.testing.expect(!pins.scrollerAt(r.l, 10, 60, 0));
    try std.testing.expect(!pins.scrollerAt(r.l, 10, 10, 100));
}
