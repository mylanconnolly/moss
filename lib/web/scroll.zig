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
//!
//! A pinned box that stays where it is on the screen keeps its pixels
//! (since round two, the same day): when nothing but it and plain
//! backgrounds paints where it can be (a sticky side column over an
//! empty column), or when it is opaque over its border box and nothing
//! the painter puts above it reaches there (a fixed header with a solid
//! ground, content passing under it), its `keep` rect is left out of the
//! move and copied from the shown frame, and only what the moved rows
//! carried out of it is painted. A stuck sticky column then costs
//! nothing a step.
const std = @import("std");
const sorted = @import("sorted.zig");
const ui = @import("../ui.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const style = @import("style.zig");
const cull = @import("cull.zig");
const damage = @import("damage.zig");

const Layout = layout.Layout;
const BoxId = layout.BoxId;

/// What does not move with the page, found once per layout.
pub const Pins = struct {
    /// Every `position: fixed` box, and every sticky one outside a fixed
    /// subtree.
    fixed: []const Pin = &.{},
    sticky: []const Pin = &.{},
    /// A scroll can only be shown by painting the viewport whole; the box
    /// that decided it, and how (for a host's log: "whole: layout" alone
    /// left the board guessing which box, 2026-12-17).
    whole: bool = false,
    whole_box: ?BoxId = null,
    whole_why: WholeWhy = .none,
    /// The scroll containers that can scroll (a wheel over one may be
    /// its, not the page's); none means a wheel is always the page's.
    scrollers: []const BoxId = &.{},
    /// Every box's ink (`cull`), for the painter to skip by.
    ink: []const cull.Ink = &.{},

    /// A pinned subtree: its box, and the rows its pixels may cover in
    /// the coordinates it was laid out in (the viewport's for a fixed
    /// box, the document's for a sticky one, before its offset): its
    /// boxes and lines, a fixed descendant aside (that is a pin of its
    /// own), widened by the largest vertical translation in it and a
    /// few pixels for a focus ring or a caret. `keep`, in the same
    /// coordinates, is what of it may be kept while it stays put on the
    /// screen (see the file's comment), and why.
    pub const Pin = struct {
        box: BoxId,
        left: f64,
        top: f64,
        right: f64,
        bottom: f64,
        /// The same without the slack: its boxes and lines.
        tight: Area = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
        keep: ?Area = null,
        why: Keep = .no,
        /// The first box found painting where it can be (why it is not
        /// kept alone), for a host's log.
        blocked_by: ?BoxId = null,
    };
    pub const Area = struct { left: f64, top: f64, right: f64, bottom: f64 };
    /// `alone`: nothing but the pin and plain backgrounds paints where
    /// it can be; `covers`: it is opaque over its border box and
    /// nothing above it reaches there.
    pub const Keep = enum { no, alone, covers };
    /// Why a layout's scroll is painted whole: a background attached to
    /// the viewport, or a pinned subtree holding a transform other than a
    /// translation (the box whose transform it is).
    pub const WholeWhy = enum { none, fixed_background, turned };

    /// Rings and carets reach a few pixels past a border box.
    const slack: f64 = 4;

    pub fn collect(a: std.mem.Allocator, l: *const Layout) error{OutOfMemory}!Pins {
        var fixed: std.ArrayList(Pin) = .empty;
        var sticky: std.ArrayList(Pin) = .empty;
        var scrollers: std.ArrayList(BoxId) = .empty;
        var stack: std.ArrayList(BoxId) = .empty;
        defer stack.deinit(a);
        var whole = false;
        var whole_box: ?BoxId = null;
        var whole_why: WholeWhy = .none;
        const ink = try cull.compute(a, l);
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
                if (st.background_attachment == .fixed and st.background_image != .none and !whole) {
                    whole = true;
                    whole_box = id;
                    whole_why = .fixed_background;
                }
                if (layout.isScrollContainer(b) and b.laid_out and layout.scrollMax(l, id) > 0) try scrollers.append(a, id);
                const list = if (st.position == .fixed) &fixed else if (st.position == .sticky and !layout.inFixed(l, id)) &sticky else continue;
                var turned: BoxId = id;
                var pin = try pinOf(a, l, ink, id, &stack, &turned) orelse {
                    if (!whole) {
                        whole_box = turned;
                        whole_why = .turned;
                    }
                    whole = true;
                    continue;
                };
                try keepOf(a, l, ink, &pin, &stack);
                try list.append(a, pin);
            }
        }
        return .{ .fixed = fixed.items, .sticky = sticky.items, .whole = whole, .whole_box = whole_box, .whole_why = whole_why, .scrollers = scrollers.items, .ink = ink };
    }

    /// A pinned subtree's rows; null when a transform other than a
    /// translation is in it (where it reaches is the painter's to know).
    /// What a box that clips its overflow holds counts only inside it (a
    /// sticky menu that scrolls holds a list many viewports long), but
    /// for an absolutely positioned box, which may be painted past it.
    fn pinOf(a: std.mem.Allocator, l: *const Layout, ink: []const cull.Ink, id: BoxId, stack: *std.ArrayList(BoxId), turned: *BoxId) error{OutOfMemory}!?Pin {
        const root = l.get(id);
        var left = root.x;
        var top = root.y;
        var right = root.x + root.w;
        var bottom = root.y + root.h;
        var reach: f64 = 0;
        var reach_x: f64 = 0;
        const inf = std.math.inf(f64);
        const Clip = struct { x0: f64, y0: f64, x1: f64, y1: f64 };
        var clips: std.ArrayList(Clip) = .empty;
        defer clips.deinit(a);
        stack.clearRetainingCapacity();
        try stack.append(a, id);
        try clips.append(a, .{ .x0 = -inf, .y0 = -inf, .x1 = inf, .y1 = inf });
        while (stack.pop()) |cid| {
            const c = clips.pop().?;
            const b = l.get(cid);
            if (cid != id and b.style.position == .fixed) continue;
            // A turn or a scale: the subtree's ink (`cull`) holds where
            // it can paint, the circle round its origin; a skew or a
            // matrix reaches where only the painter knows.
            var turns = false;
            for (b.style.transform_fns) |f| {
                if (f.asTranslation()) |t| {
                    reach_x += @abs(resolveLP(t[0], b.w));
                    reach += @abs(resolveLP(t[1], b.h));
                } else turns = true;
            }
            if (turns) {
                const k = if (cid < ink.len) ink[cid] else cull.Ink.all;
                if (k.isAll()) {
                    turned.* = cid;
                    return null;
                }
                if (k.x0 <= k.x1 and k.y0 <= k.y1) {
                    left = @min(left, @max(c.x0, k.x0));
                    top = @min(top, @max(c.y0, k.y0));
                    right = @max(right, @min(c.x1, k.x1));
                    bottom = @max(bottom, @min(c.y1, k.y1));
                }
                continue;
            }
            if (b.laid_out and b.kind != .text and b.kind != .inline_box) {
                left = @min(left, @max(c.x0, b.x));
                top = @min(top, @max(c.y0, b.y));
                right = @max(right, @min(c.x1, b.x + b.w));
                bottom = @max(bottom, @min(c.y1, b.y + b.h));
            }
            for (b.lines.items) |ln| {
                left = @min(left, @max(c.x0, ln.x));
                top = @min(top, @max(c.y0, ln.y));
                right = @max(right, @min(c.x1, ln.x + ln.w));
                bottom = @max(bottom, @min(c.y1, ln.y + ln.h));
            }
            // What its children may paint in.
            var inner = c;
            if (b.kind != .text and layout.clipsOverflow(b)) {
                const axes = layout.clipAxes(b.style);
                const m = if (layout.clipsAtEdge(b.style)) @max(0, b.style.overflow_clip_margin) else 0;
                if (axes[0]) {
                    inner.x0 = @max(inner.x0, b.x - m);
                    inner.x1 = @min(inner.x1, b.x + b.w + m);
                }
                if (axes[1]) {
                    inner.y0 = @max(inner.y0, b.y - m);
                    inner.y1 = @min(inner.y1, b.y + b.h + m);
                }
            }
            for (b.children.items) |ch| {
                const cb = l.get(ch);
                try stack.append(a, ch);
                try clips.append(a, if (cb.kind != .text and cb.style.position == .absolute) .{ .x0 = -inf, .y0 = -inf, .x1 = inf, .y1 = inf } else inner);
            }
        }
        const tight: Area = .{ .left = left - reach_x, .top = top - reach, .right = right + reach_x, .bottom = bottom + reach };
        return .{ .box = id, .left = tight.left - slack, .top = tight.top - slack, .right = tight.right + slack, .bottom = tight.bottom + slack, .tight = tight };
    }

    fn resolveLP(lp: style.LengthPercent, of: f64) f64 {
        return switch (lp) {
            .px => |x| x,
            .percent => |pc| of * pc / 100,
            .calc => |c| c.of(of),
        };
    }

    /// Whether, and what of, a pin may keep its pixels while it stays
    /// put on the screen. Never under a box that clips it, composites it
    /// or moves it (an overflow box, a layer, a sticky or fixed box
    /// above it), and never when it is turned or translucent itself.
    /// `covers` asks more: that the root's positioned layer paints it
    /// (no positioned or floated box above it either), so its place in
    /// the painting order is known; `alone` does not care about order
    /// (Vector's sticky column is inside a relatively positioned page).
    fn keepOf(a: std.mem.Allocator, l: *const Layout, ink: []const cull.Ink, pin: *Pin, stack: *std.ArrayList(BoxId)) error{OutOfMemory}!void {
        const p = l.get(pin.box);
        const fixed = p.style.position == .fixed;
        if (layout.isLayerBox(p)) return;
        var ordered = true;
        var up = p.parent;
        while (up) |u| : (up = l.get(u).parent) {
            const ub = l.get(u);
            if (ub.kind == .root) break;
            if (layout.isLayerBox(ub) or layout.clipsOverflow(ub) or ub.style.position == .sticky or ub.style.position == .fixed) return;
            if (ub.style.position != .static or ub.isFloat() or (!fixed and !ub.isBlockLevel())) ordered = false;
        }
        // Where it can be, in the coordinates the page's boxes are laid
        // out in: a sticky box's travel (its ink holds it), or for a
        // fixed box its columns over every row (the page passes under
        // it), and its own rows for another fixed box.
        const inf = std.math.inf(f64);
        const t = pin.tight;
        const tr = cull.travel(l, pin.box);
        const zone: cull.Ink = if (fixed) .{ .x0 = t.left, .y0 = -inf, .x1 = t.right, .y1 = inf } else .{ .x0 = t.left, .y0 = t.top + tr[0], .x1 = t.right, .y1 = t.bottom + tr[1] };
        const zone_fixed: cull.Ink = .{ .x0 = t.left, .y0 = t.top, .x1 = t.right, .y1 = t.bottom };
        var alone = true;
        var above = false;
        stack.clearRetainingCapacity();
        try stack.append(a, l.root);
        while (stack.pop()) |id| {
            if (id == pin.box) continue;
            const b = l.get(id);
            if (b.kind == .text) continue;
            if (b.style.display == .none) continue;
            const anc = isAncestor(l, id, pin.box);
            const z = zone;
            if (!anc and b.style.position == .fixed) {
                // An empty fixed box (no area, nothing in it, no outline)
                // paints nothing: Reddit's sign-in prompt parked at the
                // viewport's bottom edge, 0 px tall, kept its sidebar from
                // being kept (2026-12-17).
                if (b.children.items.len == 0 and b.lines.items.len == 0 and (b.w <= 0 or b.h <= 0) and b.style.outlineWidth() == 0) continue;
                // Another fixed subtree, in the viewport's coordinates:
                // over a fixed pin it is tested by the pin's own rect;
                // over a sticky one, each step asks (`scrollTo`).
                if (fixed and ink[id].meets(zone_fixed.x0, zone_fixed.y0, zone_fixed.x1, zone_fixed.y1)) {
                    alone = false;
                    if (pin.blocked_by == null) pin.blocked_by = id;
                    if (isAbove(l, id, pin.box)) above = true;
                }
                continue;
            }
            if (anc) {
                if (!plainOver(l, id, z)) {
                    alone = false;
                    if (pin.blocked_by == null) pin.blocked_by = id;
                }
                try stack.appendSlice(a, b.children.items);
                continue;
            }
            // A subtree whose pixels move other than with its rows (a
            // translation, its own scroll, a sticky offset): its whole
            // ink stands for it.
            if (b.style.transform_fns.len > 0 or layout.isScrollContainer(b) or b.style.position == .sticky) {
                const r = if (layout.isScrollContainer(b)) cull.Ink{ .x0 = b.x, .y0 = b.y, .x1 = b.x + b.w, .y1 = b.y + b.h } else ink[id];
                if (r.meets(z.x0, z.y0, z.x1, z.y1)) {
                    alone = false;
                    if (pin.blocked_by == null) pin.blocked_by = id;
                    if (isAbove(l, id, pin.box)) above = true;
                }
                continue;
            }
            if (paintsAt(l, id, z)) {
                alone = false;
                if (pin.blocked_by == null) pin.blocked_by = id;
                if (isAbove(l, id, pin.box)) above = true;
            }
            if (!alone and above) return;
            try stack.appendSlice(a, b.children.items);
        }
        if (alone) {
            pin.keep = t;
            pin.why = .alone;
            return;
        }
        if (above or !ordered) return;
        // Opaque over its border box: what is under it never shows.
        const st = p.style;
        if (st.background_color.a < 1 or st.mask_image != .none or st.opacity < 1) return;
        for (st.border_radius) |r| if (r != .px or r.px != 0) return;
        pin.keep = .{ .left = p.x, .top = p.y, .right = p.x + p.w, .bottom = p.y + p.h };
        pin.why = .covers;
    }

    fn isAncestor(l: *const Layout, id: BoxId, of: BoxId) bool {
        var up = l.get(of).parent;
        while (up) |u| : (up = l.get(u).parent) if (u == id) return true;
        return false;
    }

    fn zOf(l: *const Layout, id: BoxId) i32 {
        return l.get(id).style.z_index orelse 0;
    }

    /// Whether the painter may put the box above the pin (a pin the
    /// root's positioned layer paints): when it, or a box above it, is
    /// positioned or a layer, and later in that layer's order. In-flow
    /// content paints before that layer.
    fn isAbove(l: *const Layout, id: BoxId, pin: BoxId) bool {
        const pz = zOf(l, pin);
        var cur: ?BoxId = id;
        while (cur) |c| : (cur = l.get(c).parent) {
            const b = l.get(c);
            if (b.kind == .root) break;
            if (b.style.position == .static and !layout.isLayerBox(b)) continue;
            const z = zOf(l, c);
            if (z > pz or (z == pz and c > pin)) return true;
        }
        return false;
    }

    /// How far a line's glyphs stand past its line box: what a
    /// line-height under the face's own height leaves out — but Nastaliq
    /// cascades below its own metrics, by up to its glyph reach whatever
    /// the line's height (`layout.glyphReach`).
    fn lineInkReach(st: anytype, h: f64) f64 {
        const reach = layout.glyphReach(st);
        if (reach > st.font_size + 2) return reach;
        return @max(0, (st.font_size * 1.25 - h) / 2) + 2;
    }

    /// Whether a box paints anything of its own (not its children's)
    /// inside the zone.
    fn paintsAt(l: *const Layout, id: BoxId, z: cull.Ink) bool {
        const b = l.get(id);
        const st = b.style;
        for (b.lines.items) |ln| {
            // A glyph stands past a line box only by what a line-height
            // under the face's own height leaves out.
            const s = lineInkReach(st, ln.h);
            if ((cull.Ink{ .x0 = ln.x, .y0 = ln.y - s, .x1 = ln.x + ln.w, .y1 = ln.y + ln.h + s }).meets(z.x0, z.y0, z.x1, z.y1)) return true;
        }
        if (b.kind == .inline_box) return false; // its spans are its block's lines
        const r: cull.Ink = .{ .x0 = b.x, .y0 = b.y, .x1 = b.x + b.w, .y1 = b.y + b.h };
        if (!r.meets(z.x0, z.y0, z.x1, z.y1)) return false;
        if (st.visibility != .visible and st.background_color.a == 0) return false;
        if (st.background_color.a > 0 or st.background_image != .none or st.mask_image != .none) return true;
        for (0..4) |side| if (b.border[side] > 0 and st.borderColor(side).a > 0) return true;
        if (b.node) |n| {
            const doc = l.doc;
            for ([_][]const u8{ "img", "object", "input", "textarea", "select", "button", "canvas", "video", "iframe" }) |name| if (doc.isHtml(n, name)) return true;
            if (doc.get(n).namespace == .svg) return true;
        }
        return false;
    }

    /// Whether an ancestor's own painting is the same at every place of
    /// the zone, so a pin moving through it (or the page moving under
    /// it) shows the same ground: no picture, gradient, border, corner
    /// or text there, and a background that covers the zone or misses it.
    fn plainOver(l: *const Layout, id: BoxId, z: cull.Ink) bool {
        const b = l.get(id);
        const st = b.style;
        if (b.kind == .root) return true;
        if (layout.isScrollContainer(b) or layout.isLayerBox(b)) return false;
        for (b.lines.items) |ln| {
            // A glyph stands past a line box only by what a line-height
            // under the face's own height leaves out.
            const s = lineInkReach(st, ln.h);
            if ((cull.Ink{ .x0 = ln.x, .y0 = ln.y - s, .x1 = ln.x + ln.w, .y1 = ln.y + ln.h + s }).meets(z.x0, z.y0, z.x1, z.y1)) return false;
        }
        const r: cull.Ink = .{ .x0 = b.x, .y0 = b.y, .x1 = b.x + b.w, .y1 = b.y + b.h };
        if (!r.meets(z.x0, z.y0, z.x1, z.y1)) return true;
        if (st.background_image != .none or st.mask_image != .none) return false;
        for (0..4) |side| if (b.border[side] > 0 and st.borderColor(side).a > 0) return false;
        if (st.background_color.a == 0) return true;
        for (st.border_radius) |rr| if (rr != .px or rr.px != 0) return false;
        // html and body hand their ground to the canvas, which is the
        // whole viewport.
        if (b.node) |n| if (l.doc.isHtml(n, "html") or l.doc.isHtml(n, "body")) return true;
        return b.x <= z.x0 and b.x + b.w >= z.x1 and b.y <= z.y0 and b.y + b.h >= z.y1;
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

/// Why a step was painted whole.
pub const Whole = enum {
    no,
    /// The caller painted whole (`paintWhole`).
    asked,
    /// A viewport or more: nothing kept is still in view.
    jump,
    /// Three quarters of the viewport needed painting anyway.
    most,
    /// The layout forbids moving rows (a background attached to the
    /// viewport, a pinned box turned or scaled).
    layout,
    /// A step of a fraction of a pixel.
    fraction,
    /// More separate rects than are kept apart.
    rects,
};

pub const Result = struct {
    /// Painted whole (the step was a viewport or more, or the layout
    /// forbids moving rows), and why.
    whole: bool = false,
    why: Whole = .no,
    /// Pixels painted, and in how many rects (each a walk of the
    /// layout, skipping what is outside it).
    pixels: usize = 0,
    rects: usize = 0,
    /// Pixels a pinned box kept from the shown frame.
    kept: usize = 0,
    /// Pixels moved from the shown frame (the rows that stay, less what
    /// was painted over them): what a scroll step did not paint.
    moved: usize = 0,
};

/// Paint the viewport whole at `y`.
pub fn paintWhole(l: *const Layout, f: Frame, y: f64, opts: paint.Options) paint.Error!Result {
    const canvas = ui.Canvas.init(f.dst, f.w, f.h);
    canvas.fillAll(f.ground);
    try paint.paintWith(l, &canvas, y, opts);
    return .{ .whole = true, .why = .asked, .pixels = f.w * f.h, .rects = 1 };
}

fn paintWholeFor(l: *const Layout, f: Frame, y: f64, opts: paint.Options, why: Whole) paint.Error!Result {
    var r = try paintWhole(l, f, y, opts);
    r.why = why;
    return r;
}

const max_rects = 32;
const max_keeps = 8;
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
    fn empty(r: Rect) bool {
        return r.x1 <= r.x0 or r.y1 <= r.y0;
    }
    fn meets(r: Rect, o: Rect) bool {
        return r.x0 < o.x1 and o.x0 < r.x1 and r.y0 < o.y1 and o.y0 < r.y1;
    }

    /// A span of the viewport (fractional, unclamped), rounded out.
    fn out(w: usize, h: usize, x0: f64, y0: f64, x1: f64, y1: f64) Rect {
        const wf: f64 = @floatFromInt(w);
        const hf: f64 = @floatFromInt(h);
        return .{
            .x0 = @intFromFloat(@min(wf, @max(0, @floor(x0)))),
            .y0 = @intFromFloat(@min(hf, @max(0, @floor(y0)))),
            .x1 = @intFromFloat(@min(wf, @max(0, @ceil(x1)))),
            .y1 = @intFromFloat(@min(hf, @max(0, @ceil(y1)))),
        };
    }
    /// The same, rounded in: only whole pixels inside it.
    fn in(w: usize, h: usize, x0: f64, y0: f64, x1: f64, y1: f64) Rect {
        const wf: f64 = @floatFromInt(w);
        const hf: f64 = @floatFromInt(h);
        return .{
            .x0 = @intFromFloat(@min(wf, @max(0, @ceil(x0)))),
            .y0 = @intFromFloat(@min(hf, @max(0, @ceil(y0)))),
            .x1 = @intFromFloat(@min(wf, @max(0, @floor(x1)))),
            .y1 = @intFromFloat(@min(hf, @max(0, @floor(y1)))),
        };
    }
};
const Rects = struct {
    items: [max_rects]Rect = undefined,
    n: usize = 0,
    w: usize,
    h: usize,
    /// Kept rects: what is added is added less these, and no join
    /// reaches into one.
    keeps: []const Rect = &.{},

    /// A span of the viewport (fractional, unclamped); false when the
    /// list is full even after joining.
    fn add(rs: *Rects, x0: f64, y0: f64, x1: f64, y1: f64) bool {
        return rs.addLess(Rect.out(rs.w, rs.h, x0, y0, x1, y1), 0);
    }

    /// A rect less the kept ones from the `k`th on.
    fn addLess(rs: *Rects, r: Rect, k: usize) bool {
        if (r.empty()) return true;
        if (k == rs.keeps.len) return rs.put(r);
        const c = rs.keeps[k];
        if (!r.meets(c)) return rs.addLess(r, k + 1);
        // Above, below, then left and right of it in its rows.
        const mid_y0 = @max(r.y0, c.y0);
        const mid_y1 = @min(r.y1, c.y1);
        return rs.addLess(.{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = mid_y0 }, k + 1) and
            rs.addLess(.{ .x0 = r.x0, .y0 = mid_y1, .x1 = r.x1, .y1 = r.y1 }, k + 1) and
            rs.addLess(.{ .x0 = r.x0, .y0 = mid_y0, .x1 = @max(r.x0, @min(r.x1, c.x0)), .y1 = mid_y1 }, k + 1) and
            rs.addLess(.{ .x0 = @min(r.x1, @max(r.x0, c.x1)), .y0 = mid_y0, .x1 = r.x1, .y1 = mid_y1 }, k + 1);
    }

    fn put(rs: *Rects, r: Rect) bool {
        if (rs.n == max_rects) {
            rs.joinBy(true);
            if (rs.n == max_rects) return false;
        }
        rs.items[rs.n] = r;
        rs.n += 1;
        return true;
    }

    /// Join rects whose hull costs little more than the two (each rect
    /// is a walk of the layout, which costs more than a few pixels) and
    /// does not reach into a kept rect. `loose` (the list is full, or a
    /// damage paint's): up to a quarter more and 32 rows; else a scroll
    /// step's, whose walks the inks cut short: 4 rows more at most — the
    /// loose join made Reddit's band, header and pinned columns one rect
    /// that painted a 500 px step's moved rows over again (2026-12-18).
    fn joinBy(rs: *Rects, loose: bool) void {
        var changed = true;
        while (changed) {
            changed = false;
            var i: usize = 0;
            while (i < rs.n) : (i += 1) {
                var j = i + 1;
                while (j < rs.n) {
                    const u = rs.items[i].hull(rs.items[j]);
                    var into_keep = false;
                    for (rs.keeps) |c| if (u.meets(c)) {
                        into_keep = true;
                    };
                    const cost = if (loose) (rs.items[i].area() + rs.items[j].area()) * 5 / 4 + 32 * rs.w else rs.items[i].area() + rs.items[j].area() + 4 * rs.w;
                    if (!into_keep and u.area() <= cost) {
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

/// What is left of a rect once others are cut out of it: at most 16
/// pieces (what does not fit is dropped, and painted).
const Pieces = struct {
    items: [16]Rect = undefined,
    n: usize = 0,

    fn put(p: *Pieces, r: Rect) void {
        if (r.empty() or p.n == p.items.len) return;
        p.items[p.n] = r;
        p.n += 1;
    }

    /// Each piece less `c`: what is above, below, left and right of it.
    fn cut(p: *Pieces, c: Rect) void {
        if (c.empty()) return;
        var out: Pieces = .{};
        for (p.items[0..p.n]) |r| {
            if (!r.meets(c)) {
                out.put(r);
                continue;
            }
            const y0 = @max(r.y0, c.y0);
            const y1 = @min(r.y1, c.y1);
            out.put(.{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = y0 });
            out.put(.{ .x0 = r.x0, .y0 = y1, .x1 = r.x1, .y1 = r.y1 });
            out.put(.{ .x0 = r.x0, .y0 = y0, .x1 = @max(r.x0, @min(r.x1, c.x0)), .y1 = y1 });
            out.put(.{ .x0 = @min(r.x1, @max(r.x0, c.x1)), .y0 = y0, .x1 = r.x1, .y1 = y1 });
        }
        p.* = out;
    }

    fn takeLargest(p: *Pieces) ?Rect {
        if (p.n == 0) return null;
        var best: usize = 0;
        for (p.items[1..p.n], 1..) |r, i| if (r.area() > p.items[best].area()) {
            best = i;
        };
        const r = p.items[best];
        p.items[best] = p.items[p.n - 1];
        p.n -= 1;
        return r;
    }
};

/// A pin that stays put on the screen this step: where it may paint,
/// and what of that it keeps (none when it may not).
const Still = struct { at: Rect, keep: ?Rect, ink: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 } };

/// Show the page at `new_y` where `src` showed it at `old_y`: the rows
/// move, and the rects nothing moved into correctly are painted.
pub fn scrollTo(l: *const Layout, pins: *const Pins, f: Frame, old_y: f64, new_y: f64, opts_in: paint.Options) paint.Error!Result {
    var opts = opts_in;
    if (opts.ink == null and pins.ink.len > 0) opts.ink = pins.ink;
    const moved_f = new_y - old_y;
    const hf: f64 = @floatFromInt(f.h);
    const wf: f64 = @floatFromInt(f.w);
    if (pins.whole) return paintWholeFor(l, f, new_y, opts, .layout);
    if (moved_f != @round(moved_f)) return paintWholeFor(l, f, new_y, opts, .fraction);
    if (@abs(moved_f) >= hf) return paintWholeFor(l, f, new_y, opts, .jump);
    if (moved_f == 0) {
        if (f.dst != f.src) @memcpy(f.dst[0 .. f.w * f.h], f.src[0 .. f.w * f.h]);
        return .{};
    }
    // The pins that stay put on the screen, and what each keeps: a
    // focus ring (drawn over everything, at the focus's place in the
    // document) or a highlight across a kept rect, or a fixed box over
    // a kept sticky one, keeps nothing this step.
    var still_buf: [max_rects]Still = undefined;
    var n_still: usize = 0;
    var keeps_buf: [max_keeps]Rect = undefined;
    var n_keeps: usize = 0;
    for (pins.fixed) |p| {
        if (n_still == still_buf.len) return paintWholeFor(l, f, new_y, opts, .rects);
        still_buf[n_still] = .{ .at = Rect.out(f.w, f.h, p.left, p.top, p.right, p.bottom), .keep = if (p.keep) |k| Rect.in(f.w, f.h, k.left, k.top, k.right, k.bottom) else null, .ink = Rect.out(f.w, f.h, p.tight.left, p.tight.top, p.tight.right, p.tight.bottom) };
        n_still += 1;
    }
    const n_fixed = n_still;
    var rs: Rects = .{ .w = f.w, .h = f.h };
    for (pins.sticky) |p| {
        const off_old = layout.flowOffset(l, p.box, old_y);
        const off_new = layout.flowOffset(l, p.box, new_y);
        if (off_old == off_new) continue; // carried along with its rows
        const at_old = off_old - old_y;
        const at_new = off_new - new_y;
        if (@abs(at_old - at_new) < 1e-6) {
            if (n_still == still_buf.len) return paintWholeFor(l, f, new_y, opts, .rects);
            still_buf[n_still] = .{ .at = Rect.out(f.w, f.h, p.left, p.top + at_new, p.right, p.bottom + at_new), .keep = if (p.keep) |k| Rect.in(f.w, f.h, k.left, k.top + at_new, k.right, k.bottom + at_new) else null };
            n_still += 1;
            continue;
        }
        // It moved on the screen: where it was, carried along by the
        // move, and where it is now.
        if (!rs.add(p.left, p.top + off_old - new_y, p.right, p.bottom + off_old - new_y)) return paintWholeFor(l, f, new_y, opts, .rects);
        if (!rs.add(p.left, p.top + off_new - new_y, p.right, p.bottom + off_new - new_y)) return paintWholeFor(l, f, new_y, opts, .rects);
    }
    const still = still_buf[0..n_still];
    for (still, 0..) |*s, i| {
        const k = s.keep orelse continue;
        s.keep = null;
        if (k.empty() or opts.focus != null) continue;
        // What may not be kept of it is cut out of it, and the rest kept
        // (a fixed header over a sticky column cost the column its keep,
        // and Reddit's steps painted 70-100% of the view, 2026-12-17): a
        // highlight where it was or is, a fixed box's ink over a sticky
        // one, the rects another sticky box moves through.
        var pieces: Pieces = .{};
        pieces.put(k);
        for (opts.highlights) |hl| {
            for ([_]f64{ old_y, new_y }) |y| pieces.cut(Rect.out(f.w, f.h, hl.x, hl.y - y, hl.x + hl.w, hl.y - y + hl.h));
        }
        if (i >= n_fixed) for (still[0..n_fixed]) |fx| pieces.cut(fx.ink);
        for (rs.items[0..rs.n]) |r| pieces.cut(r);
        // The largest pieces, while there is room; a sliver is painted.
        while (n_keeps < max_keeps) {
            const big = pieces.takeLargest() orelse break;
            if (big.area() < 16 * f.w / 8) break;
            keeps_buf[n_keeps] = big;
            n_keeps += 1;
            s.keep = big;
        }
    }
    const keeps = keeps_buf[0..n_keeps];
    // The moving rects were added before any keep was known; none of
    // them meets a keep (checked above).
    rs.keeps = keeps;
    // The band that came into view.
    _ = if (moved_f > 0) rs.add(0, hf - moved_f, wf, hf) else rs.add(0, 0, wf, -moved_f);
    // A pin that stays put: what the move carried out of it, and what
    // of it is not kept (its edges, where it blends with what moves).
    const mi: isize = @intFromFloat(moved_f);
    for (still) |s| {
        const a = s.at;
        const y0: isize = @as(isize, @intCast(a.y0)) - mi;
        const y1: isize = @as(isize, @intCast(a.y1)) - mi;
        const hi: isize = @intCast(f.h);
        const carried: Rect = .{ .x0 = a.x0, .x1 = a.x1, .y0 = @intCast(std.math.clamp(y0, 0, hi)), .y1 = @intCast(std.math.clamp(y1, 0, hi)) };
        if (!rs.addLess(carried, 0)) return paintWholeFor(l, f, new_y, opts, .rects);
        if (!rs.addLess(a, 0)) return paintWholeFor(l, f, new_y, opts, .rects);
    }
    rs.joinBy(false);
    const painted = rs.area();
    // All of it: one walk, no copy. Short of that the rows that stay are
    // moved, not painted: a 500 px step in a 902 px view keeps its 402
    // rows (it was painted whole as "most" from three quarters, which
    // every step over Reddit's fixed header and sticky columns came to,
    // 2026-12-17).
    if (painted >= f.w * f.h) return paintWholeFor(l, f, new_y, opts, .most);
    // The rows that stay, from the shown frame (overlapping when it is
    // the same buffer: the direction of the copy matters), around the
    // kept rects; those are copied as they are.
    const nm: usize = @intFromFloat(@abs(moved_f));
    const keep_rows = f.h - nm;
    const msp = paint.Profile.begin(opts.profile, .moves);
    if (keeps.len == 0) {
        if (moved_f > 0) {
            std.mem.copyForwards(u32, f.dst[0 .. keep_rows * f.w], f.src[nm * f.w .. f.h * f.w]);
        } else {
            std.mem.copyBackwards(u32, f.dst[nm * f.w .. f.h * f.w], f.src[0 .. keep_rows * f.w]);
        }
    } else {
        var k: usize = 0;
        while (k < keep_rows) : (k += 1) {
            // Down: rows top to bottom; up: bottom to top.
            const row = if (moved_f > 0) k else f.h - 1 - k;
            const from = if (moved_f > 0) row + nm else row - nm;
            moveRow(f, row, from, keeps);
        }
        if (f.dst != f.src) for (keeps) |c| {
            var y = c.y0;
            while (y < c.y1) : (y += 1) @memcpy(f.dst[y * f.w + c.x0 .. y * f.w + c.x1], f.src[y * f.w + c.x0 .. y * f.w + c.x1]);
        };
    }
    msp.end();
    var kept: usize = 0;
    for (keeps) |c| kept += c.area();
    var canvas = ui.Canvas.init(f.dst, f.w, f.h);
    for (rs.items[0..rs.n]) |r| {
        canvas.clip_x0 = r.x0;
        canvas.clip_x1 = r.x1;
        canvas.clip_y0 = r.y0;
        canvas.clip_y1 = r.y1;
        const gsp = paint.Profile.begin(opts.profile, .fills);
        canvas.fillRect(r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0, f.ground);
        gsp.end();
        try paint.paintWith(l, &canvas, new_y, opts);
    }
    return .{ .pixels = painted, .rects = rs.n, .kept = kept, .moved = (f.w * f.h) -| painted -| kept };
}

/// Show `l` at `y` where `f.src` shows the same document at the same
/// place laid out before a restyle (a transition's frame, a `:hover`):
/// only `rects` — where `damage.between` says pixels may differ, in
/// document coordinates — are painted, over the shown frame's pixels.
/// Nothing of them on the screen: nothing painted (`pixels` 0, not
/// whole), `dst` untouched, and nothing to commit.
pub fn paintRects(l: *const Layout, f: Frame, y: f64, rects: []const damage.Rect, opts: paint.Options) paint.Error!Result {
    const wf: f64 = @floatFromInt(f.w);
    var rs: Rects = .{ .w = f.w, .h = f.h };
    // Three pixels round each: the focus ring stands two outside its box.
    for (rects) |r| if (!rs.add(@max(0, r.x0 - 3), r.y0 - y - 3, @min(wf, r.x1 + 3), r.y1 - y + 3)) return paintWholeFor(l, f, y, opts, .rects);
    rs.joinBy(true);
    // Nothing of it on the screen: `dst` is left as it is (the caller
    // shows `src` still).
    if (rs.n == 0) return .{};
    const painted = rs.area();
    if (painted * 4 >= f.w * f.h * 3) return paintWholeFor(l, f, y, opts, .most);
    if (f.dst != f.src) @memcpy(f.dst[0 .. f.w * f.h], f.src[0 .. f.w * f.h]);
    var canvas = ui.Canvas.init(f.dst, f.w, f.h);
    for (rs.items[0..rs.n]) |r| {
        canvas.clip_x0 = r.x0;
        canvas.clip_x1 = r.x1;
        canvas.clip_y0 = r.y0;
        canvas.clip_y1 = r.y1;
        canvas.fillRect(r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0, f.ground);
        try paint.paintWith(l, &canvas, y, opts);
    }
    return .{ .pixels = painted, .rects = rs.n };
}

/// One row of the shown frame into its new place, less the kept rects'
/// columns in that row (their pixels stay where they are).
fn moveRow(f: Frame, row: usize, from: usize, keeps: []const Rect) void {
    const d = f.dst + row * f.w;
    const s = f.src + from * f.w;
    var x: usize = 0;
    while (x < f.w) {
        // The next kept span in this row at or after x.
        var cut_at: usize = f.w;
        var cut_end: usize = f.w;
        for (keeps) |c| if (row >= c.y0 and row < c.y1 and c.x1 > x and c.x0 < cut_at) {
            cut_at = @max(x, c.x0);
            cut_end = c.x1;
        };
        if (cut_at > x) std.mem.copyForwards(u32, d[x..cut_at], s[x..cut_at]);
        if (cut_at >= f.w) break;
        x = @max(cut_end, cut_at + 1);
    }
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
    const l = try layout.layoutDocument(a, doc, styles, test_fonts orelse fixed.fonts(), @floatFromInt(w), @floatFromInt(h));
    return .{ .l = l, .w = w, .h = h };
}

/// Scroll through the page in `steps` (down to the end and back up),
/// each step through `scrollTo` from the frame before, and see every
/// frame equal a whole paint at the same place.
fn expectScrollsLikeWhole(src: []const u8, steps: []const f64, double: bool) !void {
    _ = try scrollsLikeWhole(src, steps, double, 160, 240, .{});
}

const Tally = struct { banded: usize = 0, pixels: usize = 0, kept: usize = 0, steps: usize = 0 };

fn scrollsLikeWhole(src: []const u8, steps: []const f64, double: bool, w: usize, h: usize, opts: paint.Options) !Tally {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, src, w, h);
    const pins = try Pins.collect(a, r.l);
    const bufs = [2][]u32{ try a.alloc(u32, r.w * r.h), try a.alloc(u32, r.w * r.h) };
    const want = try a.alloc(u32, r.w * r.h);
    var shown: usize = 0;
    _ = try paintWhole(r.l, .{ .dst = bufs[0].ptr, .src = bufs[0].ptr, .w = r.w, .h = r.h }, 0, opts);
    var y: f64 = 0;
    const max_y = @max(0, @floor(r.l.height - @as(f64, @floatFromInt(r.h))));
    var t: Tally = .{};
    for (steps) |dy| {
        const ny = @min(max_y, @max(0, y + dy));
        const dst: usize = if (double) shown ^ 1 else shown;
        if (opts.surfaces) |sf| sf.newStep();
        const res = try scrollTo(r.l, &pins, .{ .dst = bufs[dst].ptr, .src = bufs[shown].ptr, .w = r.w, .h = r.h }, y, ny, opts);
        if (!res.whole and res.pixels > 0) t.banded += 1;
        if (ny != y) t.steps += 1;
        t.pixels += res.pixels;
        t.kept += res.kept;
        shown = dst;
        y = ny;
        // The reference paints every box (no inks), from nothing kept.
        var plain = opts;
        plain.ink = null;
        plain.surfaces = null;
        _ = try paintWhole(r.l, .{ .dst = want.ptr, .src = want.ptr, .w = r.w, .h = r.h }, y, plain);
        for (bufs[shown], want, 0..) |g, wv, i| if (g != wv) {
            var n: usize = 0;
            var bb: [4]usize = .{ r.w, r.h, 0, 0 };
            for (bufs[shown], want, 0..) |g2, w2, j| if (g2 != w2) {
                n += 1;
                bb = .{ @min(bb[0], j % r.w), @min(bb[1], j / r.w), @max(bb[2], j % r.w), @max(bb[3], j / r.w) };
            };
            std.debug.print("scroll to {d} (from a step of {d}): first difference at ({d}, {d}): {x:0>6} vs {x:0>6}; {d} px differ in ({d}, {d})-({d}, {d})\n", .{ y, dy, i % r.w, i / r.w, g & 0xffffff, wv & 0xffffff, n, bb[0], bb[1], bb[2], bb[3] });
            return error.TestExpectedEqual;
        };
    }
    // The steps were banded, not painted whole behind the test's back.
    if (t.banded * 2 < steps.len) std.debug.print("only {d} of {d} steps banded\n", .{ t.banded, steps.len });
    try std.testing.expect(t.banded * 2 >= steps.len);
    return t;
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

// A fixed header over a sticky column, and a step of more than half the
// view: the rows that stay are moved (Reddit's 500 px steps in a 902 px
// view were painted whole as "most", 2026-12-17), the column keeps all
// of itself but what the header's ink covers, and every frame equals a
// whole paint.
const pinned_page =
    \\<!DOCTYPE html><body style="margin:0;background:#fff">
    \\<div style="position:fixed;top:0;left:0;right:0;height:16px;background:#123456;z-index:2"></div>
    \\<div style="display:flex;padding-top:16px">
    \\<div style="width:50px;flex:none"><div style="position:sticky;top:8px;height:200px;background:#00aa00"></div></div>
    \\<div style="flex:1">
    \\<div style="height:90px;background:#c00"></div><div style="height:90px;background:#0c0"></div>
    \\<div style="height:90px;background:#00c"></div><div style="height:90px;background:#cc0"></div>
    \\<div style="height:90px;background:#0cc"></div><div style="height:90px;background:#c0c"></div>
    \\<div style="height:90px;background:#888"></div><div style="height:90px;background:#444"></div>
    \\<div style="height:90px;background:#c00"></div><div style="height:90px;background:#0c0"></div>
    \\</div></div></body>
;

/// A feed of what makes layers: blurred pictures in rounded boxes that
/// clip, translucent groups, a clip path, a turned box, rounded borders.
const layered_page =
    \\<!DOCTYPE html><body style="margin:0;background:#f4f4f4">
    \\<div style="position:fixed;top:0;left:0;right:0;height:14px;background:rgba(255,255,255,.8)"></div>
++ ("<div style=\"margin:6px;border-radius:9px;overflow:hidden;position:relative;height:70px;border:2px solid #345\">" ++
    "<div style=\"position:absolute;left:0;top:0;width:100%;height:100%;background:linear-gradient(90deg,#c33,#3c3,#33c);filter:blur(20px)\"></div>" ++
    "<div style=\"position:relative;margin:8px;height:30px;background:#fff;opacity:.6;border-radius:6px\"><b>a</b></div></div>\n") ** 5 ++
    \\<div style="margin:6px;height:40px;background:#08f;clip-path:circle(30%)"></div>
    \\<div style="margin:6px;height:40px;width:60px;background:#f80;transform:rotate(7deg)"></div>
    \\<div style="margin:6px;height:50px;background:#9a9;filter:blur(3px) brightness(1.2)"></div>
    \\<div style="height:120px;background:linear-gradient(#fff,#000)"></div>
    \\</body>
;

test "scroll: layers kept between steps (whole, reduced, let go) equal whole paints" {
    // A region with room for one blurred surface whole and a few reduced:
    // some are kept whole, some reduced, some made again after another
    // pushed them out — every step equal to a whole paint from nothing.
    // The scratch is the testing allocator: every block a paint takes is
    // checked given back (the page resets its scratch each paint).
    const region = try std.testing.allocator.alloc(u32, 60_000);
    defer std.testing.allocator.free(region);
    var sf: paint.Surfaces = .{ .region = region };
    const steps = [_]f64{ 9, 13, 7, 30, 11, 5, -6, -21, 17, 40, 3, 60, -33, 12, 9, 80, -70, 25, 25, 25, -90, 41, 13 };
    _ = try scrollsLikeWhole(layered_page, &steps, true, 160, 240, .{ .scratch = std.testing.allocator, .surfaces = &sf });
    try std.testing.expect(sf.made > sf.made_reduced and sf.made_reduced > 0 and sf.hits > 0);
    // And with the same buffer for both frames.
    sf.drop();
    _ = try scrollsLikeWhole(layered_page, &steps, false, 160, 240, .{ .scratch = std.testing.allocator, .surfaces = &sf });
}

test "scroll: a step past half the view moves the rows that stay; a sticky column under a fixed header keeps the rest of itself" {
    const steps = [_]f64{ 130, 130, 130, 5, -130, 130 };
    const t = try scrollsLikeWhole(pinned_page, &steps, true, 160, 240, .{});
    try std.testing.expect(t.banded == steps.len);
    try std.testing.expect(t.kept > 0);
    // Each 130 px step of a 240 px view painted far less than the view.
    try std.testing.expect(t.pixels < steps.len * 160 * 240 * 3 / 4);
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

test "scroll: a skewed fixed box paints whole; a turned or scaled one is a pin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const skewed = try layOut(a, "<!DOCTYPE html><body style='margin:0'><div style='position:fixed;top:0;width:20px;height:20px;transform:skewX(30deg)'></div><div style='height:2000px'></div>", 100, 80);
    const sp = try Pins.collect(a, skewed.l);
    try std.testing.expect(sp.whole);
    try std.testing.expectEqual(Pins.WholeWhy.turned, sp.whole_why);
    // A turn's reach is the circle round its origin (its ink): bounded,
    // so the rows move and the pin's rows are painted.
    const page = "<!DOCTYPE html><body style='margin:0'><div style='position:fixed;top:4px;left:30px;width:20px;height:20px;background:red;transform:rotate(30deg)'></div><div style='position:fixed;top:40px;left:4px;width:20px;height:10px;background:blue;transform:scale(1.5)'></div><div style='height:200px;background:linear-gradient(white,black)'></div><p>x</p><div style='height:2000px'></div>";
    const r = try layOut(a, page, 100, 80);
    const pins = try Pins.collect(a, r.l);
    try std.testing.expect(!pins.whole);
    try std.testing.expectEqual(@as(usize, 2), pins.fixed.len);
    const steps = [_]f64{ 7, 13, 30, -12, 60, -5 };
    const t = try scrollsLikeWhole(page, &steps, true, 300, 300, .{});
    try std.testing.expectEqual(t.steps, t.banded);
}

test "scroll: an identity transform on a fixed box (scale(1), rotate(0)) moves nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A utility sheet's `transform` with every part at rest (Reddit's
    // skip link made every scroll step whole, 2026-12-17).
    const page = "<!DOCTYPE html><body style='margin:0'><a style='position:fixed;top:2px;left:2px;width:30px;height:10px;background:green;transform:translate(0,0) rotate(0deg) skewX(0deg) scale(1,1)'>s</a><div style='height:2000px;background:linear-gradient(red,blue)'></div>";
    const r = try layOut(a, page, 100, 80);
    const pins = try Pins.collect(a, r.l);
    try std.testing.expect(!pins.whole);
    const steps = [_]f64{ 9, 21, -4 };
    const t = try scrollsLikeWhole(page, &steps, false, 100, 80, .{});
    try std.testing.expectEqual(t.steps, t.banded);
}

test "scroll: an empty fixed box keeps no other from being kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A fixed header with a solid ground, and a 0 px tall fixed box at
    // the viewport's top edge (a navigation indicator, a parked prompt).
    const page = "<!DOCTYPE html><body style='margin:0'><div style='position:fixed;top:0;left:0;width:100%;height:0'></div><div style='position:fixed;top:0;left:0;width:100%;height:16px;background:#eee'>h</div><div style='height:2000px;background:linear-gradient(red,blue)'></div>";
    const r = try layOut(a, page, 100, 80);
    const pins = try Pins.collect(a, r.l);
    try std.testing.expect(!pins.whole);
    var kept = false;
    for (pins.fixed) |p| if (p.keep != null) {
        kept = true;
    };
    try std.testing.expect(kept);
    const steps = [_]f64{ 9, 21, -4 };
    _ = try scrollsLikeWhole(page, &steps, true, 100, 80, .{});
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

/// A page with something of everything the inks must bound: floats,
/// absolutes and fixed boxes, relative ones with a z-index, a scrolled
/// container, a sticky box in a sticky box, translations, a rotation,
/// a translucent box, a tight line-height and a big font.
const mixed_page = mixed_head ++
    \\<p style="font-size:40px;line-height:10px;margin:0">Big tight text over two lines</p>
++ mixed_tail;
/// The same without the tight text: the test faces draw no glyph whose
/// top is above the canvas, so text that crosses the top edge is not
/// the same pixels at every scroll, and the whole paint is not a
/// reference for it.
const mixed_scroll_page = mixed_head ++ mixed_tail;
const mixed_head =
    \\<!DOCTYPE html><body style="margin:0;background:#fafafa">
    \\<div style="position:fixed;top:0;left:0;width:160px;height:10px;background:#123456"></div>
    \\<div style="height:30px;background:#eee;position:relative;z-index:2"><span style="position:absolute;top:50px;left:5px;width:20px;height:40px;background:#909"></span></div>
    \\<div style="float:left;width:30px;height:70px;background:#c60"></div>
    \\<div style="opacity:0.9"><div style="margin-left:40px;height:20px;overflow:hidden;background:#ccc"><div style="height:200px;background:#06c"></div><div style="position:relative"><div style="position:absolute;top:-150px;left:0;width:30px;height:30px;background:#f80"></div></div></div></div>
;
const mixed_tail =
    \\<div style="height:80px;overflow:auto;background:#ddd" id=sc><div style="height:300px;background:linear-gradient(#0f0,#00f)"></div></div>
    \\<p style="margin:10px 0;line-height:20px"><span style="position:relative;top:3px;outline:9px solid #f0f;outline-offset:2px;background:#ff0;color:rgba(0,0,255,0.5)">an outlined positioned span</span></p>
    \\<div style="margin-top:0.4px;height:30.4px;background:#555"></div>
    \\<div style="line-height:12px"><span style="display:inline-block;height:6px;vertical-align:top"><div style="height:70px;width:40px;background:#0a0"></div></span></div>
    \\<div style="position:relative;top:-20px;left:10px;height:40px;background:#a00;transform:translateY(30px)"></div>
    \\<div style="height:50px;background:#0a0;transform:rotate(10deg)"></div>
    \\<div style="height:60px;background:#00a;opacity:0.5">faded <b>text</b></div>
    \\<div style="height:400px"><div style="position:sticky;top:15px;height:120px;background:#ff0"><div style="position:sticky;top:20px;height:30px;background:#f0f"></div></div></div>
    \\<div style="position:relative;height:40px"><div style="position:absolute;bottom:-60px;right:0;width:50px;height:50px;background:#0ff"></div></div>
    \\<div style="column-count:3;column-gap:6px;column-rule:2px solid #333;background:#cfc;line-height:16px"><ul style="margin:0;padding:0 2px;list-style:none;background:#9cf;border:1px solid #036"><li>one <a>two</a></li><li style="break-inside:avoid">three four five six</li><li>seven</li><li><span style="display:inline-block;width:20px;height:30px;background:#c39"></span> eight</li><li style="outline:2px solid #f00">nine ten</li></ul></div>
    \\<div style="height:300px;background:linear-gradient(#fff,#000)">tail <i>text</i> here</div>
    \\</body>
;

test "cull: bands painted skipping what is outside them equal bands painted whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ long_page, mixed_page }) |src| {
        const r = try layOut(a, src, 160, 240);
        // The scrolled container keeps an offset, as a host sets it.
        for (0..r.l.boxes.len) |i| {
            const b = r.l.boxes.at(i);
            if (layout.isScrollContainer(b) and b.laid_out) {
                b.scroll_top = 37;
                r.l.has_scrolled = true;
            }
        }
        const ink = try cull.compute(a, r.l);
        const got = try a.alloc(u32, r.w * r.h);
        const want = try a.alloc(u32, r.w * r.h);
        var with: usize = 0;
        var without: usize = 0;
        const ref = try a.alloc(u32, r.w * r.h);
        var y: f64 = 0;
        while (y < 900) : (y += 29) {
            // The reference: the viewport painted whole, every box.
            const whole = ui.Canvas.init(ref.ptr, r.w, r.h);
            whole.fillAll(0xffffff);
            try paint.paintWith(r.l, &whole, y, .{});
            var y0: usize = 0;
            while (y0 < r.h) : (y0 += 7) {
                const y1 = @min(r.h, y0 + 9);
                // A band of it painted again over the reference, with the
                // inks and without: each must leave it as it was (a glyph
                // standing past its line box above or below the band
                // included).
                for ([_]?[]const cull.Ink{ ink, null }, [_]*usize{ &with, &without }, [_][]u32{ got, want }) |k, count, buf| {
                    @memcpy(buf, ref);
                    var c = ui.Canvas.init(buf.ptr, r.w, r.h);
                    c.clip_y0 = y0;
                    c.clip_y1 = y1;
                    c.clip_x0 = 20;
                    c.clip_x1 = 150;
                    c.fillRect(20, y0, 130, y1 - y0, 0xffffff);
                    try paint.paintWith(r.l, &c, y, .{ .ink = k, .visits = count });
                    for (buf, ref, 0..) |g, wv, i| if (g != wv) {
                        std.debug.print("scroll {d}, band {d}..{d} ({s} inks): first difference at ({d}, {d}): {x:0>6} vs {x:0>6}\n", .{ y, y0, y1, if (k != null) "with" else "without", i % r.w, i / r.w, g & 0xffffff, wv & 0xffffff });
                        return error.TestExpectedEqual;
                    };
                }
            }
        }
        // And it skipped much of the page.
        if (with * 3 > without * 2) std.debug.print("entered {d} boxes with inks, {d} without\n", .{ with, without });
        try std.testing.expect(with * 3 <= without * 2);
    }
    // Scrolling through it banded, over the inks, equals whole paints.
    const steps = [_]f64{ 7, 13, 1, 40, 25, 60, 3, 90, 119, 33, -5, -48, -1, -100, -20, -77, -200, 300, -64 };
    _ = try scrollsLikeWhole(mixed_scroll_page, &steps, false, 160, 240, .{});
    _ = try scrollsLikeWhole(mixed_scroll_page, &steps, true, 160, 240, .{});
}

/// A sticky side column over an empty column, the page's text beside it
/// (Vector's pinned menus).
const column_page =
    \\<!DOCTYPE html><body style="margin:0;background:#fff">
    \\<div style="display:flex">
    \\<div style="width:40px"><div style="position:sticky;top:0;height:150px"><div style="height:20px;background:#00a"></div>menu <a>one</a><div style="height:20px;margin-top:30px;background:#0a0"></div></div></div>
    \\<div style="flex:1">
    \\<div style="height:300px;background:linear-gradient(#f00,#00f)"></div><p>text and more text</p>
    \\<div style="height:300px;background:linear-gradient(#ff0,#0ff)"></div><p>text and more text</p>
    \\<div style="height:300px;background:linear-gradient(#0f0,#f0f)"></div>
    \\</div></div>
    \\</body>
;

test "scroll: a stuck sticky column alone in its column keeps its pixels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try layOut(arena.allocator(), column_page, 160, 240);
    const pins = try Pins.collect(arena.allocator(), r.l);
    try std.testing.expectEqual(@as(usize, 1), pins.sticky.len);
    try std.testing.expectEqual(Pins.Keep.alone, pins.sticky[0].why);
    const steps = [_]f64{ 10, 10, 10, 25, 3, 50, 10, -10, -7, -30, 100, 10, 10 };
    for ([_]bool{ false, true }) |double| {
        const t = try scrollsLikeWhole(column_page, &steps, double, 160, 240, .{});
        // Every step kept the column and painted the band beside it, and
        // the few pixels round the column where a ring of it could be
        // (4 px: about 1,300 a step), not the column (6,000).
        try std.testing.expect(t.kept > 0);
        var dist: usize = 0;
        for (steps) |s| dist += @intFromFloat(@abs(s));
        if (t.pixels > dist * 160 + steps.len * 1400) std.debug.print("painted {d} px for {d} rows of 160\n", .{ t.pixels, dist });
        try std.testing.expect(t.pixels <= dist * 160 + steps.len * 1400);
    }
    // Inside a relatively positioned page (Vector's), as alone.
    const wrapped = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:relative;margin-top:10px'>" ++ column_page["<!DOCTYPE html><body style=\"margin:0;background:#fff\">".len..];
    const rw = try layOut(arena.allocator(), wrapped, 160, 240);
    const pw = try Pins.collect(arena.allocator(), rw.l);
    try std.testing.expectEqual(Pins.Keep.alone, pw.sticky[0].why);
    const tw = try scrollsLikeWhole(wrapped, &steps, true, 160, 240, .{});
    try std.testing.expect(tw.kept > 0);
    // With a highlight across it it is painted, and right.
    _ = try scrollsLikeWhole(column_page, &steps, true, 160, 240, .{ .highlights = &.{.{ .x = 0, .y = 100, .w = 160, .h = 400, .color = 0xffe066 }} });
}

const header_page =
    \\<!DOCTYPE html><body style="margin:0;background:#fff">
    \\<div style="position:fixed;top:0;left:0;right:0;height:30px;background:#123456;color:#fff">a header</div>
    \\<div style="height:3000px;background:linear-gradient(#f00,#00f)">text under it</div>
    \\</body>
;

test "scroll: an opaque fixed header keeps its pixels as the page passes under it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, header_page, 160, 240);
    const pins = try Pins.collect(a, r.l);
    try std.testing.expectEqual(Pins.Keep.covers, pins.fixed[0].why);
    const steps = [_]f64{ 10, 20, 30, 1, 50, -20, -10, 77 };
    for ([_]bool{ false, true }) |double| {
        const t = try scrollsLikeWhole(header_page, &steps, double, 160, 240, .{});
        try std.testing.expect(t.kept > 0);
        // The band and the few rows at the header's edge, not the header.
        var dist: usize = 0;
        for (steps) |s| dist += @intFromFloat(@abs(s));
        if (t.pixels > (dist + steps.len * 6) * 160) std.debug.print("painted {d} px for {d} rows of 160\n", .{ t.pixels, dist });
        try std.testing.expect(t.pixels <= (dist + steps.len * 6) * 160);
    }
    // A positioned box later in the order, over its columns, paints
    // above it: then nothing is kept, and the frames are still right.
    const above = "<!DOCTYPE html><body style='margin:0'><div style='position:fixed;top:0;left:0;right:0;height:30px;background:#123456'></div><div style='height:3000px;background:linear-gradient(#f00,#00f)'><div style='position:relative;left:20px;width:30px;height:2000px;background:#0f0'></div></div></body>";
    const r2 = try layOut(a, above, 160, 240);
    const pins2 = try Pins.collect(a, r2.l);
    try std.testing.expectEqual(Pins.Keep.no, pins2.fixed[0].why);
    _ = try scrollsLikeWhole(above, &steps, true, 160, 240, .{});
    // A transparent sticky bar with the page moving under it: repainted.
    const bar = "<!DOCTYPE html><body style='margin:0'><div style='position:sticky;top:0;height:20px'>a bar</div><div style='height:3000px;background:linear-gradient(#f00,#00f)'></div></body>";
    const r3 = try layOut(a, bar, 160, 240);
    const pins3 = try Pins.collect(a, r3.l);
    try std.testing.expectEqual(Pins.Keep.no, pins3.sticky[0].why);
    _ = try scrollsLikeWhole(bar, &steps, false, 160, 240, .{});
}

test "scroll: a box a band cuts ends on the row a whole paint ends it" {
    // A box from 10.4 to 40.8: a whole paint rounds where it starts and
    // its height (rows 10 to 40); a band from row 20 rounded the rest of
    // it from the band's top and filled row 40 too — one stale row a
    // step under the portal's language list (2026-12-15). And its line
    // of text in an inline-block taller than its line: a band below the
    // line box still paints what stands out of it.
    const page =
        \\<!DOCTYPE html><body style="margin:0;background:#fff">
        \\<div style="height:10.4px"></div><div style="height:30.4px;background:#555"></div>
        \\<div style="line-height:12px"><span style="display:inline-block;height:6px;vertical-align:top"><div style="height:70px;width:40px;background:#0a0"></div></span></div>
        \\<div style="height:400px"></div>
        \\</body>
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, page, 100, 120);
    const ink = try cull.compute(a, r.l);
    const want = try a.alloc(u32, r.w * r.h);
    const got = try a.alloc(u32, r.w * r.h);
    const whole = ui.Canvas.init(want.ptr, r.w, r.h);
    whole.fillAll(0xffffff);
    try paint.paintWith(r.l, &whole, 0, .{});
    for ([_]?[]const cull.Ink{ null, ink }) |k| {
        var y0: usize = 0;
        while (y0 < r.h) : (y0 += 5) {
            @memcpy(got, want);
            var c = ui.Canvas.init(got.ptr, r.w, r.h);
            c.clip_y0 = y0;
            c.clip_y1 = @min(r.h, y0 + 13);
            c.fillRect(0, y0, r.w, c.clip_y1 - y0, 0xffffff);
            try paint.paintWith(r.l, &c, 0, .{ .ink = k });
            for (got, want, 0..) |g, wv, i| if (g != wv) {
                std.debug.print("band {d}: first difference at ({d}, {d}): {x:0>6} vs {x:0>6}\n", .{ y0, i % r.w, i / r.w, g & 0xffffff, wv & 0xffffff });
                return error.TestExpectedEqual;
            };
        }
    }
    const steps = [_]f64{ 3, 7, 11, 5, 17, 2, 9, -4, -13, -6, 30, -25 };
    _ = try scrollsLikeWhole(page, &steps, false, 100, 120, .{});
}

/// Lay `frames` out one after another (the same tree, its styles
/// changed), each shown over the last through `damage.between` and
/// `paintRects`, and see every frame equal a whole paint.
fn framesLikeWhole(frames: []const []const u8, y: f64, w: usize, h: usize) !usize {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r = try layOut(a, frames[0], w, h);
    var ink = try cull.compute(a, r.l);
    const bufs = [2][]u32{ try a.alloc(u32, w * h), try a.alloc(u32, w * h) };
    const want = try a.alloc(u32, w * h);
    var shown: usize = 0;
    _ = try paintWhole(r.l, .{ .dst = bufs[0].ptr, .src = bufs[0].ptr, .w = w, .h = h }, y, .{ .ink = ink });
    var painted: usize = 0;
    for (frames[1..]) |src| {
        const snap = try damage.snapshot(a, r.l, ink);
        r = try layOut(a, src, w, h);
        ink = try cull.compute(a, r.l);
        var rs: damage.Rects = .{};
        const rects = damage.between(snap, r.l, ink, &rs, false, .{ .scroll_y = y }) orelse return error.TestUnexpectedResult;
        const f: Frame = .{ .dst = bufs[shown ^ 1].ptr, .src = bufs[shown].ptr, .w = w, .h = h };
        const res = try paintRects(r.l, f, y, rects, .{ .ink = ink });
        try std.testing.expect(!res.whole);
        painted += res.pixels;
        if (res.pixels > 0) shown ^= 1;
        _ = try paintWhole(r.l, .{ .dst = want.ptr, .src = want.ptr, .w = w, .h = h }, y, .{});
        for (bufs[shown], want, 0..) |g, wv, i| if (g != wv) {
            std.debug.print("frame {s}: first difference at ({d}, {d}): {x:0>6} vs {x:0>6}\n", .{ src[src.len - @min(src.len, 300) ..][0..60], i % w, i / w, g & 0xffffff, wv & 0xffffff });
            return error.TestExpectedEqual;
        };
    }
    return painted;
}

test "scroll: a colour changing in a fixed bar and in a stuck sticky column, scrolled, equals whole paints" {
    // The boxes' inks are where the painter tests them: a fixed bar's in
    // the viewport's rows, a stuck column's child where the flow put it.
    // Their damage is where they paint, scrolled 150 rows down.
    const head = "<!DOCTYPE html><style>body{margin:0;background:#fff} .bar{position:fixed;left:0;bottom:0;width:120px;height:20px;background:#234} .bar i{display:block;width:30px;height:10px;background:";
    const mid = "} .page{display:flex} .col{width:40px;flex:none} .stick{position:sticky;top:0;height:100px;background:#ddd} .stick i{display:block;height:12px;margin-top:20px;background:";
    const tail = "} .feed{flex:1;height:2000px;background:linear-gradient(#a2c,#2ac)}</style><div class=bar><i></i></div><div class=page><div class=col><div class=stick><i></i></div></div><div class=feed></div></div>";
    const frames = [_][]const u8{
        head ++ "#f00" ++ mid ++ "#0a0" ++ tail,
        head ++ "#ff0" ++ mid ++ "#0a0" ++ tail,
        head ++ "#ff0" ++ mid ++ "#00a" ++ tail,
        head ++ "#0ff" ++ mid ++ "#a0a" ++ tail,
    };
    _ = try framesLikeWhole(&frames, 150, 160, 120);
    _ = try framesLikeWhole(&frames, 0, 160, 120);
}

test "scroll: a list opening frame by frame paints its edge and equals whole paints" {
    const head = "<!DOCTYPE html><style>body{margin:0;background:#101418;color:#eee;font:14px sans-serif} .btn{display:block;height:30px;background:#202122} .list{overflow:hidden;background:#223;border-bottom:2px solid #789;max-height:";
    const tail = "px} .tall{height:600px;background:linear-gradient(#a2c,#2ac)} p{margin:0}</style><div class=btn>languages</div><div class=list><div class=tall><p>one</p><p>two</p><p>three</p></div></div><p>after the list</p><p>and more</p>";
    const frames = [_][]const u8{ head ++ "0" ++ tail, head ++ "12" ++ tail, head ++ "40.5" ++ tail, head ++ "90" ++ tail, head ++ "170" ++ tail, head ++ "300" ++ tail, head ++ "700" ++ tail };
    const painted = try framesLikeWhole(&frames, 0, 160, 240);
    // Each frame is its moving edge and what moved below it, never the
    // viewport whole (six frames of 160x240).
    try std.testing.expect(painted < 6 * 160 * 240 / 2);
    // Scrolled so the list's top is above the viewport: the same.
    _ = try framesLikeWhole(&frames, 20, 160, 240);
}

test "scroll: right-to-left lines in a list opening frame by frame equal whole paints" {
    const head = "<!DOCTYPE html><style>body{margin:0;background:#101418;color:#eee;font:14px sans-serif} .btn{display:block;height:30px;background:#202122} .list{overflow:hidden;background:#223;max-height:";
    const tail = "px} p{margin:0}</style><div class=btn dir=rtl>שפות abc</div><div class=list dir=rtl><p>אבג <b style='border:1px solid #fff'>דהו abc</b> 12</p><p>العربية (عالم)</p><p>three ثلاثة</p></div><p dir=rtl>אחרי הרשימה</p><p>and מעט more</p>";
    const frames = [_][]const u8{ head ++ "0" ++ tail, head ++ "12" ++ tail, head ++ "30.5" ++ tail, head ++ "60" ++ tail, head ++ "300" ++ tail };
    _ = try framesLikeWhole(&frames, 0, 160, 240);
    _ = try framesLikeWhole(&frames, 20, 160, 240);
}

test "scroll: a colour changing on hover repaints that box alone, as a whole paint would" {
    const a = "<!DOCTYPE html><style>body{margin:0} a{display:block;height:20px;color:#00f;background:#eee} #h{background:#eee}</style><a>one</a><a id=h>two</a><a>three</a><p>text below</p>";
    const b = "<!DOCTYPE html><style>body{margin:0} a{display:block;height:20px;color:#00f;background:#eee} #h{background:#fc0;color:#000}</style><a>one</a><a id=h>two</a><a>three</a><p>text below</p>";
    const painted = try framesLikeWhole(&.{ a, b, a }, 0, 120, 100);
    // Its rows and a glyph's reach around them, not the viewport.
    try std.testing.expect(painted > 0 and painted < 2 * 120 * 70);
}

test "scroll: a growing box's bottom border is repainted where it was" {
    const head = "<!DOCTYPE html><style>body{margin:0;background:#fff} .list{overflow:hidden;background:#223;border-bottom:6px solid #e33;max-height:";
    const tail = "px} .tall{height:600px}</style><div class=list><div class=tall></div></div>";
    _ = try framesLikeWhole(&.{ head ++ "10" ++ tail, head ++ "30" ++ tail, head ++ "31.5" ++ tail, head ++ "20" ++ tail }, 0, 80, 120);
}

test "scroll: an arrow turning frame by frame repaints around itself, as a whole paint would" {
    const head = "<!DOCTYPE html><style>body{margin:0} p{margin:0;height:20px} i{display:inline-block;width:16px;height:6px;background:#36c;border-bottom:4px solid #c33;transform:rotate(";
    const tail = "deg)}</style><p>above</p><p>left <i></i> right</p><p>below</p><p>more</p><p>and more</p><p>the end</p>";
    const painted = try framesLikeWhole(&.{ head ++ "0" ++ tail, head ++ "30" ++ tail, head ++ "95" ++ tail, head ++ "180" ++ tail }, 0, 120, 160);
    try std.testing.expect(painted < 3 * 120 * 160 / 2);
}

/// The faces layOut sets text in, when a test gives real ones (else the
/// fixed cells).
var test_fonts: ?layout.Fonts = null;

const shaped_lines =
    \\<p style="font-size:30px;line-height:10px;margin:0">हिन्दी क्षत्रिय ภาษาไทย น้ำ ปั้น</p>
    \\<p style="font-size:24px;line-height:8px;margin:0">မြန်မာ ကြွ ಕನ್ನಡ ರ್ಕ தமிழ் கொ ស្ត្រី</p>
    \\<p style="margin:0">ಕನ್ನಡ ವಿಕಿಪೀಡಿಯ and မြန်မာဘာသာ on a line of their own height</p>
    \\<p dir="rtl" style="font-size:26px;line-height:9px;margin:0">مَرْحَبًا بِالعالَم (abc) שָׁלוֹם 123</p>
    \\<p dir="rtl" style="margin:0;width:120px">אבג <b style="border:2px solid #c00">דהו abc</b> الثالث ويكيبيديا الموسوعة</p>
    \\<p style="margin:0">left אבג <i style="background:#ccf">דהו xyz</i> end</p>
    \\<p lang="ur" dir="rtl" style="font-size:40px;line-height:10px;margin:0">تحقیقات ﷺ مستحکم</p>
    \\<p lang="ur" dir="rtl" style="font-size:22px;margin:0;width:150px">کیا آپ ٹھیک ہیں؟ یہ نستعلیق ہے</p>
    \\<p lang="bo" style="font-size:24px;line-height:9px;margin:0">བསྒྲུབས་རྒྱ་ཧཱུྃ ܐܬܘܪܝܐ ދިވެހި</p>
;

test "scroll: a Nastaliq line changing colour repaints all its ink, as a whole paint would" {
    // Nastaliq's words cascade a font size and more below their line
    // box; a damage repaint around the line alone would leave the old
    // colour on the tails.
    const fonts = @import("fonts.zig");
    const heap = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try fonts.testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    test_fonts = ff.fonts();
    defer test_fonts = null;
    const a = "<!DOCTYPE html><style>body{margin:0;background:#fff} p{margin:0;font-size:40px;line-height:12px} #u{color:#00f}</style><p>above</p><p lang=ur dir=rtl id=u>تحقیقات ﷺ مستحکم</p><p>below one</p><p>below two</p><p>below three</p>";
    const b = "<!DOCTYPE html><style>body{margin:0;background:#fff} p{margin:0;font-size:40px;line-height:12px} #u{color:#c00}</style><p>above</p><p lang=ur dir=rtl id=u>تحقیقات ﷺ مستحکم</p><p>below one</p><p>below two</p><p>below three</p>";
    _ = try framesLikeWhole(&.{ a, b, a }, 0, 300, 160);
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
}

test "cull: shaped glyphs (marks above, below, before their base) are inside the inks" {
    // The mixed page with lines of shaped scripts in their own faces, two
    // of them so tight that every mark stands outside its line box: bands
    // painted over the inks equal bands painted whole, and scrolling
    // through it banded equals whole paints.
    const fonts = @import("fonts.zig");
    const heap = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(heap);
    const ff = try fonts.testFaces(heap);
    defer std.testing.allocator.destroy(ff);
    test_fonts = ff.fonts();
    defer test_fonts = null;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = mixed_head ++ shaped_lines ++ mixed_tail;
    const r = try layOut(a, src, 160, 240);
    try std.testing.expectEqual(@as(u32, 0), ff.missing.distinct);
    const ink = try cull.compute(a, r.l);
    const got = try a.alloc(u32, r.w * r.h);
    const ref = try a.alloc(u32, r.w * r.h);
    var y: f64 = 0;
    while (y < 300) : (y += 23) {
        const whole = ui.Canvas.init(ref.ptr, r.w, r.h);
        whole.fillAll(0xffffff);
        try paint.paintWith(r.l, &whole, y, .{});
        var y0: usize = 0;
        while (y0 < r.h) : (y0 += 7) {
            const y1 = @min(r.h, y0 + 9);
            @memcpy(got, ref);
            var c = ui.Canvas.init(got.ptr, r.w, r.h);
            c.clip_y0 = y0;
            c.clip_y1 = y1;
            c.fillRect(0, y0, r.w, y1 - y0, 0xffffff);
            try paint.paintWith(r.l, &c, y, .{ .ink = ink });
            for (got, ref, 0..) |g, wv, i| if (g != wv) {
                std.debug.print("scroll {d}, band {d}..{d}: first difference at ({d}, {d})\n", .{ y, y0, y1, i % r.w, i / r.w });
                return error.TestExpectedEqual;
            };
        }
    }
    const steps = [_]f64{ 7, 13, 1, 40, 25, 60, 3, 90, 119, 33, -5, -48, -1, -100, -20, -77, -200, 300, -64 };
    _ = try scrollsLikeWhole(mixed_scroll_page ++ shaped_lines, &steps, false, 160, 240, .{});
}

// ------------------------------------------------------------ the tile

/// An asynchronous scroll's tile: the viewport's buffer is `m` rows
/// taller above and below it, so the page's host can move what it shows
/// at once when the user scrolls and the page is busy (a script running
/// for seconds), before the page paints the new place. The viewport
/// rows are `m` down; `above` and `below` count the rows next to it that
/// hold the document as it is now — what scrolls, never a fixed box
/// (painted with `paint.Options.view_top`: placed by the viewport, which
/// is outside these rows) — and the host shows a row past them as the
/// page's ground, never what an older frame left there.
///
/// A scroll step keeps the counts with little painting: the rows the
/// viewport left are painted into the side it left them on (a band, as
/// the band that came in is painted into the viewport by `scrollTo`),
/// the rest of each side moves with the step, and what moved past its
/// end is dropped. `fill` paints what is missing when the page has a
/// moment (the loop's `overdraw`); a change of the document cuts the
/// counts back to the rows its damage leaves alone (`cut`), and a whole
/// paint to none.
pub const Overdraw = struct {
    /// Rows above and below the viewport (0: no tile).
    m: usize = 0,
    above: usize = 0,
    below: usize = 0,

    /// Valid rows wanted at `y` in a document `extent` tall: no more than
    /// the document has above and below the viewport.
    pub fn need(o: *const Overdraw, y: f64, extent: f64, h: usize) [2]usize {
        const above: usize = @intFromFloat(@max(0, @floor(y)));
        const below: usize = @intFromFloat(@max(0, @floor(extent - y - @as(f64, @floatFromInt(h)))));
        return .{ @min(o.m, above), @min(o.m, below) };
    }

    pub fn owed(o: *const Overdraw, y: f64, extent: f64, h: usize) bool {
        if (o.m == 0) return false;
        const n = o.need(y, extent, h);
        return o.above < n[0] or o.below < n[1];
    }

    /// The rows `dst` keeps of `src` after the viewport moved from
    /// `old_y` to `new_y` (whole pixels; `dst` may be `src`), and the
    /// rows it left painted into its side. The viewport rows are not
    /// touched (`scrollTo` does them). Pixels painted.
    pub fn step(o: *Overdraw, l: *const Layout, dst: [*]u32, src: [*]const u32, w: usize, h: usize, old_y: f64, new_y: f64, ground: u32, opts: paint.Options) paint.Error!usize {
        if (o.m == 0) return 0;
        const m = o.m;
        const dyf = new_y - old_y;
        if (dyf == 0) {
            if (@intFromPtr(dst) != @intFromPtr(src)) o.copyValid(dst, src, w, h);
            return 0;
        }
        if (dyf != @round(dyf) or @abs(dyf) >= @as(f64, @floatFromInt(m))) {
            o.above = 0;
            o.below = 0;
            return 0;
        }
        const d: usize = @intFromFloat(@abs(dyf));
        const below0 = m + h; // the below side's first row
        var painted: usize = 0;
        if (dyf > 0) {
            // Down: the above side moves up by d, and the d rows the
            // viewport left are painted next to it.
            const keep = @min(o.above, m - d);
            moveRows(dst, src, w, m - d - keep, m - keep, keep);
            painted += try o.band(l, dst, w, h, new_y, m - d, m, ground, opts);
            o.above = keep + d;
            // The below side moves up by d: its first d rows are the
            // viewport's now.
            const kb = o.below -| d;
            moveRows(dst, src, w, below0, below0 + d, kb);
            o.below = kb;
        } else {
            // Up: the below side moves down by d, the rows the viewport
            // left painted at its top; the above side moves down by d.
            const keep = @min(o.below, m - d);
            moveRows(dst, src, w, below0 + d, below0, keep);
            painted += try o.band(l, dst, w, h, new_y, below0, below0 + d, ground, opts);
            o.below = keep + d;
            const ka = o.above -| d;
            moveRows(dst, src, w, m - ka, m - ka - d, ka);
            o.above = ka;
        }
        return painted;
    }

    /// Paint what is missing at `y` into `tile` (in place: the host shows
    /// none of those rows until told). Pixels painted.
    /// One side only (`below`, or above): what a scroll step paints in the
    /// direction it went, in the frame it makes, so the window always has
    /// rows to move into that way. Pixels painted.
    pub fn fillSide(o: *Overdraw, l: *const Layout, tile: [*]u32, w: usize, h: usize, y: f64, extent: f64, ground: u32, opts: paint.Options, below: bool) paint.Error!usize {
        if (o.m == 0) return 0;
        const n = o.need(y, extent, h);
        if (below) {
            if (o.below >= n[1]) return 0;
            const px_n = try o.band(l, tile, w, h, y, o.m + h + o.below, o.m + h + n[1], ground, opts);
            o.below = n[1];
            return px_n;
        }
        if (o.above >= n[0]) return 0;
        const px_n = try o.band(l, tile, w, h, y, o.m - n[0], o.m - o.above, ground, opts);
        o.above = n[0];
        return px_n;
    }

    pub fn fill(o: *Overdraw, l: *const Layout, tile: [*]u32, w: usize, h: usize, y: f64, extent: f64, ground: u32, opts: paint.Options) paint.Error!usize {
        if (o.m == 0) return 0;
        const n = o.need(y, extent, h);
        var painted: usize = 0;
        if (o.above < n[0]) {
            painted += try o.band(l, tile, w, h, y, o.m - n[0], o.m - o.above, ground, opts);
            o.above = n[0];
        }
        if (o.below < n[1]) {
            painted += try o.band(l, tile, w, h, y, o.m + h + o.below, o.m + h + n[1], ground, opts);
            o.below = n[1];
        }
        return painted;
    }

    /// A change of the document painted where `rects` say (document
    /// coordinates) at `y`: the rows next to the viewport up to the
    /// first damage stay; the rest are owed again.
    pub fn cut(o: *Overdraw, y: f64, h: usize, rects: []const damage.Rect) void {
        const top = y - @as(f64, @floatFromInt(o.above));
        const vb = y + @as(f64, @floatFromInt(h));
        const bot = vb + @as(f64, @floatFromInt(o.below));
        for (rects) |r| {
            if (r.y0 < y and r.y1 > top) o.above = @min(o.above, @as(usize, @intFromFloat(@max(0, @floor(y - r.y1)))));
            if (r.y1 > vb and r.y0 < bot) o.below = @min(o.below, @as(usize, @intFromFloat(@max(0, @floor(r.y0 - vb)))));
        }
    }

    /// The valid rows of `src` into `dst` (a frame painted into the other
    /// buffer keeps the sides the shown one has).
    pub fn copyValid(o: *const Overdraw, dst: [*]u32, src: [*]const u32, w: usize, h: usize) void {
        if (o.m == 0 or @intFromPtr(dst) == @intFromPtr(src)) return;
        const a0 = (o.m - o.above) * w;
        @memcpy(dst[a0 .. o.m * w], src[a0 .. o.m * w]);
        const b0 = (o.m + h) * w;
        @memcpy(dst[b0 .. b0 + o.below * w], src[b0 .. b0 + o.below * w]);
    }

    /// Tile rows [r0, r1) (outside the viewport) painted for a viewport
    /// at `y`: the document from `y - m` down the tile, the viewport's
    /// own boxes placed in its rows and so clipped away.
    fn band(o: *const Overdraw, l: *const Layout, tile: [*]u32, w: usize, h: usize, y: f64, r0: usize, r1: usize, ground: u32, opts_in: paint.Options) paint.Error!usize {
        if (r1 <= r0) return 0;
        var opts = opts_in;
        opts.view_top = @floatFromInt(o.m);
        opts.focus = null;
        var canvas = ui.Canvas.init(tile, w, o.m + h + o.m);
        canvas.clip_y0 = r0;
        canvas.clip_y1 = r1;
        canvas.fillRect(0, r0, w, r1 - r0, ground);
        try paint.paintWith(l, &canvas, y - @as(f64, @floatFromInt(o.m)), opts);
        return (r1 - r0) * w;
    }
};

/// `n` rows from row `from` of `src` to row `to` of `dst` (the same
/// buffer or not; overlapping rows are copied in the safe direction).
fn moveRows(dst: [*]u32, src: [*]const u32, w: usize, to: usize, from: usize, n: usize) void {
    if (n == 0) return;
    const d = dst[to * w .. (to + n) * w];
    const s = src[from * w .. (from + n) * w];
    if (to <= from) std.mem.copyForwards(u32, d, s) else std.mem.copyBackwards(u32, d, s);
}

fn tileLike(r: Rendered, a: std.mem.Allocator, m: usize, y: f64) ![]u32 {
    const tile = try a.alloc(u32, r.w * (r.h + 2 * m));
    var canvas = ui.Canvas.init(tile.ptr, r.w, r.h + 2 * m);
    canvas.fillAll(0xffffff);
    try paint.paintWith(r.l, &canvas, y - @as(f64, @floatFromInt(m)), .{ .view_top = @floatFromInt(m) });
    return tile;
}

test "scroll: a tile's viewport is the viewport painted alone, fixed and sticky boxes where they are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ long_page, pinned_page }) |src| {
        const r = try layOut(a, src, 160, 120);
        const want = try a.alloc(u32, r.w * r.h);
        const m: usize = 60;
        for ([_]f64{ 0, 7, 50, 130, 200 }) |y| {
            _ = try paintWhole(r.l, .{ .dst = want.ptr, .src = want.ptr, .w = r.w, .h = r.h }, y, .{});
            const tile = try tileLike(r, a, m, y);
            try std.testing.expectEqualSlices(u32, want, tile[m * r.w .. (m + r.h) * r.w]);
            // Above and below, no fixed box: the header's colour is in
            // the viewport's rows only.
            for (tile[0 .. m * r.w]) |px| try std.testing.expect(px & 0xffffff != 0x123456);
        }
    }
}

test "scroll: the tile's sides kept by steps equal sides painted afresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, long_page, 160, 120);
    const m: usize = 60;
    const th = r.h + 2 * m;
    const pins = try Pins.collect(a, r.l);
    const extent = r.l.height;
    for ([_]bool{ false, true }) |double| {
        const bufs = [2][]u32{ try a.alloc(u32, r.w * th), try a.alloc(u32, r.w * th) };
        var shown: usize = 0;
        var o: Overdraw = .{ .m = m };
        var y: f64 = 0;
        _ = try paintWhole(r.l, .{ .dst = bufs[0].ptr + m * r.w, .src = bufs[0].ptr + m * r.w, .w = r.w, .h = r.h }, 0, .{});
        _ = try o.fill(r.l, bufs[0].ptr, r.w, r.h, y, extent, 0xffffff, .{});
        const steps = [_]f64{ 7, 13, 40, 59, 3, -5, -48, -20, 30, -59, 61, 25, -9 };
        for (steps, 0..) |dy, k| {
            const max_y = @max(0, @floor(extent - @as(f64, @floatFromInt(r.h))));
            const ny = @min(max_y, @max(0, y + dy));
            const dst: usize = if (double) shown ^ 1 else shown;
            const fd: Frame = .{ .dst = bufs[dst].ptr + m * r.w, .src = bufs[shown].ptr + m * r.w, .w = r.w, .h = r.h };
            _ = try scrollTo(r.l, &pins, fd, y, ny, .{});
            _ = try o.step(r.l, bufs[dst].ptr, bufs[shown].ptr, r.w, r.h, y, ny, 0xffffff, .{});
            shown = dst;
            y = ny;
            // Every other step the missing rows are filled, as the
            // page's loop does when it has a moment.
            if (k % 2 == 1) _ = try o.fill(r.l, bufs[shown].ptr, r.w, r.h, y, extent, 0xffffff, .{});
            const want = try tileLike(r, a, m, y);
            const got = bufs[shown];
            const a0 = (m - o.above) * r.w;
            try std.testing.expectEqualSlices(u32, want[a0 .. m * r.w], got[a0 .. m * r.w]);
            const b0 = (m + r.h) * r.w;
            try std.testing.expectEqualSlices(u32, want[b0 .. b0 + o.below * r.w], got[b0 .. b0 + o.below * r.w]);
            try std.testing.expectEqualSlices(u32, want[m * r.w .. b0], got[m * r.w .. b0]);
        }
        try std.testing.expect(o.above > 0 or o.below > 0);
    }
    // A change below the viewport cuts the side below at it.
    var o: Overdraw = .{ .m = m, .above = 60, .below = 60 };
    o.cut(100, 120, &.{.{ .x0 = 0, .y0 = 250, .x1 = 10, .y1 = 260 }});
    try std.testing.expectEqual(@as(usize, 30), o.below);
    try std.testing.expectEqual(@as(usize, 60), o.above);
    o.cut(100, 120, &.{.{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 70 }});
    try std.testing.expectEqual(@as(usize, 30), o.above);
}

// ------------------------------------------------------ pinned layers

/// The rows of one strip of a layer's atlas: every piece (a layer's
/// pixels, and what is under it) is cut into strips this tall, laid in
/// shelves this tall, left to right (`pack`): the window and the page
/// find a strip by the same arithmetic, so nothing but the layers' sizes
/// is said.
pub const strip_rows: usize = 32;
pub const max_layers = 16;
pub const max_strips = 512;

/// A pinned layer of an asynchronous scroll's frame: a fixed box, or a
/// sticky box whose scrollport is the viewport. `x`, `y`, `w`, `h` are
/// where it is on the frame's viewport (rows from the viewport's top). The
/// window, scrolled to `S` where the frame is at `s0`, draws it
/// `-( (S - clamp(S, lo, hi)) - (s0 - clamp(s0, lo, hi)) )` rows from
/// there: a fixed box never moves (an unbounded range), a sticky box
/// moves until it sticks and after its container leaves, a box that only
/// scrolls (lo = hi) moves with the page.
///
/// Two kinds:
/// - `alpha`: the box painted alone with an alpha (its pixels over
///   black, with 255 less the most any channel rose over white in the top
///   byte), in the atlas, with what is under it beside: a translucent
///   header.
/// - `in_place`: the box is opaque over its whole rect (or has a backdrop
///   filter, held with its last backdrop): its pixels are the frame's own,
///   where they are, and the window copies them from the frame — no atlas
///   at all. What is under it is kept only when something the window
///   moves can come out from under it (`under`): not for a box as tall as
///   the view (a side column: every row the window moves under it lands
///   under it again), yes for a header.
pub const Layer = struct {
    box: BoxId = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    lo: f64 = 0,
    hi: f64 = 0,
    kind: Kind = .alpha,
    /// The rows of what is under it that are kept, from its top: all of
    /// them for a translucent box; for an opaque one only those the window
    /// can bring out from under it — all of a header's (scrolling up
    /// shows its rows below it), the top `m` of a box that reaches the
    /// view's foot (scrolling down shows them under what is above it;
    /// scrolling up, its own rows land on itself or below the view).
    under_h: u32 = 0,

    pub const Kind = enum(u1) { alpha, in_place };

    /// Its pieces in the atlas: the pixels (alpha) and what is under it.
    pub fn pieces(ly: Layer) usize {
        return @as(usize, @intFromBool(ly.kind == .alpha)) + @intFromBool(ly.under_h > 0);
    }
    pub fn pinPiece(ly: Layer) ?usize {
        return if (ly.kind == .alpha) 0 else null;
    }
    pub fn underPiece(ly: Layer) ?usize {
        if (ly.under_h == 0) return null;
        return if (ly.kind == .alpha) 1 else 0;
    }
    /// A piece's rows: the pixels' are the layer's, the under piece's its
    /// kept rows.
    pub fn pieceRows(ly: Layer, piece: usize) usize {
        if (ly.pinPiece()) |pp| if (pp == piece) return ly.h;
        return ly.under_h;
    }
    fn strips(ly: Layer, piece: usize) usize {
        return (ly.pieceRows(piece) + strip_rows - 1) / strip_rows;
    }
    /// The atlas it costs (for choosing what to hold).
    pub fn atlasPixels(ly: Layer) usize {
        var n: usize = 0;
        for (0..ly.pieces()) |pc| n += ly.strips(pc) * strip_rows * ly.w;
        return n;
    }

    /// Rows it stands from where the frame has it, the window at `S`.
    pub fn shift(ly: Layer, s0: f64, S: f64) i64 {
        const a = S - std.math.clamp(S, ly.lo, ly.hi);
        const b = s0 - std.math.clamp(s0, ly.lo, ly.hi);
        return -@as(i64, @intFromFloat(@round(a - b)));
    }
};

/// The frame's pinned content, as the window may use it.
pub const PinnedState = enum(u8) {
    /// No pinned box: the window moves the tile freely.
    none = 0,
    /// The layers are this frame's: the window composes.
    valid = 1,
    /// There are pinned boxes and the layers are not painted yet: the
    /// window shows the frame where it is until they are.
    stale = 2,
    /// Pinned boxes that cannot be held apart (a turn, a box painted
    /// over one): the window moves everything, as before.
    smear = 3,
    /// Pinned content covers the viewport opaquely (a modal's scrim):
    /// nothing visible scrolls, and the window does not move.
    still = 4,
};

/// Where each strip of `layers`' pieces lies in a `w` x `rows` atlas, in
/// order (each layer's pixels, then what is under it): each strip in the
/// first shelf with room across for it, else a new shelf (so two side
/// columns' strips share shelves); `out` gets the strips' (x, y); null
/// when they do not fit.
pub fn pack(layers: []const Layer, w: usize, rows: usize, out: [][2]u32) ?usize {
    var used: [max_strips]u32 = undefined;
    const n_shelves = rows / strip_rows;
    var open: usize = 0;
    var n: usize = 0;
    for (layers) |ly| for (0..ly.pieces()) |pc| {
        const pw: usize = ly.w;
        if (pw > w) return null;
        var k: usize = 0;
        while (k < ly.strips(pc)) : (k += 1) {
            if (n == out.len) return null;
            var shelf: usize = 0;
            while (shelf < open and used[shelf] + pw > w) shelf += 1;
            if (shelf == open) {
                if (open == n_shelves or open == used.len) return null;
                used[open] = 0;
                open += 1;
            }
            out[n] = .{ used[shelf], @intCast(shelf * strip_rows) };
            used[shelf] += @intCast(pw);
            n += 1;
        }
    };
    return n;
}

/// The rows of a `w`-wide atlas `layers` take, packed as `pack` packs
/// them (its shelves, each `strip_rows`): what a page asks of the window.
pub fn atlasRowsOf(layers: []const Layer, w: usize) usize {
    var used: [max_strips]u32 = undefined;
    var open: usize = 0;
    var n: usize = 0;
    for (layers) |ly| for (0..ly.pieces()) |pc| {
        const pw: usize = ly.w;
        if (pw > w) continue;
        for (0..ly.strips(pc)) |_| {
            if (n == max_strips) return open * strip_rows;
            var shelf: usize = 0;
            while (shelf < open and used[shelf] + pw > w) shelf += 1;
            if (shelf == open) {
                used[open] = 0;
                open += 1;
            }
            used[shelf] += @intCast(pw);
            n += 1;
        }
    };
    return open * strip_rows;
}

/// Where row `q` of piece `piece` of layer `li` is in the atlas, by
/// `origins` (`pack`).
pub fn stripRow(layers: []const Layer, origins: []const [2]u32, li: usize, piece: usize, q: usize) [2]usize {
    var first: usize = 0;
    for (layers[0..li]) |ly| for (0..ly.pieces()) |pc| {
        first += ly.strips(pc);
    };
    for (0..piece) |pc| first += layers[li].strips(pc);
    const o = origins[first + q / strip_rows];
    return .{ o[0], o[1] + q % strip_rows };
}

/// A layer atlas: rows of `w` pixels in up to `max_segs` segments of
/// `seg_rows` rows each (each segment its own shared buffer: one buffer
/// may be at most `display.shm_buffer_pages`), `rows` in all. A segment's
/// rows are a whole number of shelves (`strip_rows`), so no strip lies
/// across two; row `y` is row `y % seg_rows` of segment `y / seg_rows`.
pub const max_segs = 4;
pub const Atlas = struct {
    segs: [max_segs][*]u32 = undefined,
    n_segs: usize = 0,
    seg_rows: usize = 1,
    w: usize = 0,
    rows: usize = 0,

    /// One buffer of `rows` rows.
    pub fn single(px: [*]u32, w: usize, rows: usize) Atlas {
        var a: Atlas = .{ .n_segs = 1, .seg_rows = @max(1, rows), .w = w, .rows = rows };
        a.segs[0] = px;
        return a;
    }
    pub fn row(a: Atlas, y: usize) [*]u32 {
        return a.segs[y / a.seg_rows] + (y % a.seg_rows) * a.w;
    }
    pub fn at(a: Atlas, xy: [2]usize) [*]u32 {
        return a.row(xy[1]) + xy[0];
    }
    /// The same memory as `b` (a build that reads and writes one half).
    pub fn same(a: Atlas, b: Atlas) bool {
        return a.n_segs > 0 and b.n_segs > 0 and a.segs[0] == b.segs[0];
    }
    /// A canvas over the segment holding row `y`, and `y` in it.
    fn canvasAt(a: Atlas, y: usize) struct { c: ui.Canvas, y: usize } {
        return .{ .c = ui.Canvas.init(a.segs[y / a.seg_rows], a.w, a.seg_rows), .y = y % a.seg_rows };
    }
};

/// Composes what the window shows of a frame scrolled to `S` (the frame
/// is at `s0`): row `i` of the viewport, from the tile (`m` rows each
/// side, `above` and `below` good), what is under a pinned box where the
/// frame's own rows hold one, the translucent layers blended where they
/// stand, and the opaque ones copied from the frame where they stand.
pub const Compose = struct {
    tile: [*]const u32,
    w: usize,
    h: usize,
    m: usize,
    above: usize,
    below: usize,
    ground: u32,
    s0: f64,
    S: f64,
    layers: []const Layer = &.{},
    atlas: Atlas = .{},
    origins: []const [2]u32 = &.{},

    pub fn row(c: *const Compose, i: usize, out: []u32) void {
        const d: i64 = @as(i64, @intFromFloat(@round(c.S))) - @as(i64, @intFromFloat(@round(c.s0)));
        const r = @as(i64, @intCast(i)) + d;
        const hh: i64 = @intCast(c.h);
        if (r >= -@as(i64, @intCast(c.above)) and r < hh + @as(i64, @intCast(c.below))) {
            const at: usize = @intCast((@as(i64, @intCast(c.m)) + r) * @as(i64, @intCast(c.w)));
            @memcpy(out[0..c.w], c.tile[at .. at + c.w]);
        } else @memset(out[0..c.w], c.ground);
        // What is under each pinned box, where the frame's rows hold it.
        if (r >= 0 and r < hh) for (c.layers, 0..) |ly, li| {
            const up = ly.underPiece() orelse continue;
            if (r < ly.y or r >= ly.y + @as(i64, ly.under_h)) continue;
            const q: usize = @intCast(r - ly.y);
            const at = stripRow(c.layers, c.origins, li, up, q);
            const x0: usize = @intCast(@max(0, ly.x));
            @memcpy(out[x0 .. x0 + ly.w], c.atlas.at(at)[0..ly.w]);
        };
        const ii: i64 = @intCast(i);
        // The translucent layers where they stand, then the opaque ones
        // (from the frame: where an opaque box and a translucent one over
        // it both hold still, the frame's pixels are the two together).
        for ([_]Layer.Kind{ .alpha, .in_place }) |kind| for (c.layers, 0..) |ly, li| {
            if (ly.kind != kind) continue;
            const top = @as(i64, ly.y) + ly.shift(c.s0, c.S);
            if (ii < top or ii >= top + @as(i64, ly.h)) continue;
            const q: usize = @intCast(ii - top);
            const x0: usize = @intCast(@max(0, ly.x));
            if (kind == .alpha) {
                const at = stripRow(c.layers, c.origins, li, 0, q);
                blendRow(out[x0 .. x0 + ly.w], c.atlas.at(at)[0..ly.w]);
            } else {
                const fr = @as(i64, ly.y) + @as(i64, @intCast(q));
                if (fr < 0 or fr >= hh) continue;
                const at: usize = (c.m + @as(usize, @intCast(fr))) * c.w + x0;
                @memcpy(out[x0 .. x0 + ly.w], c.tile[at .. at + ly.w]);
            }
        };
    }
};

/// Pixels with their alpha in the top byte (premultiplied: the colour is
/// what they are over black) over `dst`.
pub fn blendRow(dst: []u32, src: []const u32) void {
    for (dst, src) |*d, s| {
        const a = s >> 24;
        if (a == 255) {
            d.* = s & 0xffffff;
            continue;
        }
        if (a == 0 and s & 0xffffff == 0) continue;
        const k = 255 - a;
        var o: u32 = 0;
        inline for (.{ 16, 8, 0 }) |sh| {
            const sc = (s >> sh) & 0xff;
            const x = ((d.* >> sh) & 0xff) * k + 128;
            // x / 255, rounded, without a division (exact for x < 65536).
            o |= @as(u32, @min(255, sc + ((x + (x >> 8)) >> 8))) << sh;
        }
        d.* = o;
    }
}

/// What became of one pinned box (for the page's log line).
pub const Fate = struct {
    box: BoxId,
    w: u32,
    h: u32,
    what: What,
    why: []const u8 = "",
    /// Held translucent, painted twice for its alpha (over black and over
    /// white): painted once over a clear canvas it was not the frame, or
    /// it has what cannot be painted so (a backdrop filter).
    twice: bool = false,
    pub const What = enum { alpha, in_place, moves };
};

/// The frame's pinned layers, as built (`layersOf`, then `buildLayers`).
pub const Built = struct {
    state: PinnedState = .none,
    n: usize = 0,
    layers: [max_layers]Layer = undefined,
    origins: [max_strips][2]u32 = undefined,
    n_origins: usize = 0,
    why: []const u8 = "",
    /// Pixels painted for this frame's layers (the rest were kept).
    painted: usize = 0,
    boxes: [max_layers]BoxId = undefined,
    /// Every pinned box considered, and what became of it.
    fates: [max_layers]Fate = undefined,
    n_fates: usize = 0,
    /// What `buildLayers` made them from: the offset, the page's ground,
    /// each layer's element (a layout's box ids are its own), and each
    /// translucent layer's content key (`pinKey`).
    at: f64 = 0,
    ground: u32 = 0,
    nodes: [max_layers]?layout.NodeId = undefined,
    keys: [max_layers]u64 = undefined,
    /// The layout's part of each key (`pinContent`).
    contents: [max_layers]u64 = undefined,
    /// This build's work: translucent layers whose pixels were kept from
    /// the layers before, and those painted (`twice`: of them, twice for
    /// their alpha); rows of what is under them kept (moved) and painted.
    pins_kept: u32 = 0,
    pins_painted: u32 = 0,
    twice: u32 = 0,
    under_kept: usize = 0,
    under_painted: usize = 0,

    pub fn slice(b: *const Built) []const Layer {
        return b.layers[0..b.n];
    }
    /// The boxes the scrolling content is painted without (those held).
    pub fn skip(b: *const Built) []const BoxId {
        if (b.state != .valid and b.state != .stale) return &.{};
        return b.boxes[0..b.n];
    }
    /// A word for what became of the pinned boxes, to log when it changes.
    pub fn signature(b: *const Built) u64 {
        var h: u64 = 0xcbf29ce484222325 ^ @as(u64, @intFromEnum(b.state));
        for (b.fates[0..b.n_fates]) |f| {
            h = (h ^ f.box) *% 0x100000001b3;
            h = (h ^ @as(u64, @intFromEnum(f.what))) *% 0x100000001b3;
            h = (h ^ @as(u64, @intFromBool(f.twice))) *% 0x100000001b3;
        }
        return h;
    }
    fn fateOf(b: *Built, box: BoxId) ?*Fate {
        for (b.fates[0..b.n_fates]) |*f| if (f.box == box) return f;
        return null;
    }
    fn fate(b: *Built, f: Fate) void {
        if (b.n_fates == b.fates.len) return;
        b.fates[b.n_fates] = f;
        b.n_fates += 1;
    }
};

/// The layers a layout's pins make at `s0`: where they are and how they
/// hold, opaque ones in place, translucent ones in an atlas of `aw` x
/// `arows` as far as it holds them — fixed boxes first, then the
/// cheapest, so a header is held when two view-tall translucent columns
/// are more than the atlas
/// (those move with the page; each fate is kept for the log).
pub fn layersOf(l: *const Layout, pins: *const Pins, w: usize, h: usize, m: usize, s0: f64, out: *Built, aw: usize, arows: usize) void {
    out.* = .{};
    if (pins.fixed.len + pins.sticky.len == 0) return;
    if (pins.whole) {
        out.state = .smear;
        out.why = "a pinned box is turned or skewed";
        return;
    }
    const wf: f64 = @floatFromInt(w);
    const hf: f64 = @floatFromInt(h);
    const mf: f64 = @floatFromInt(m);
    var cand: [max_layers]Layer = undefined;
    var n_cand: usize = 0;
    // Sticky boxes first: a fixed header is over a sticky column (the
    // check in `paintLayers` says when the order is wrong).
    for ([_]bool{ false, true }) |fixed_pass| {
        const list = if (fixed_pass) pins.fixed else pins.sticky;
        for (list) |pin| {
            var ly: Layer = .{ .box = pin.box };
            var top = pin.tight.top;
            var bottom = pin.tight.bottom;
            if (fixed_pass) {
                // A fixed box under a transformed ancestor scrolls with it.
                if (!layout.inFixed(l, pin.box)) continue;
                ly.lo = -1e15;
                ly.hi = 1e15;
                top = @max(0, top);
                bottom = @min(hf, bottom);
            } else {
                if (!viewportSticky(l, pin.box)) continue;
                const off = layout.flowOffset(l, pin.box, s0);
                top += off - s0;
                bottom += off - s0;
                top = @max(-mf, top);
                bottom = @min(hf + mf, bottom);
                const hold = stickyHold(l, pin.box);
                ly.lo = hold[0];
                ly.hi = hold[1];
            }
            const left = @max(0, pin.tight.left);
            const right = @min(wf, pin.tight.right);
            if (right <= left or bottom <= top) continue;
            const b = l.get(pin.box);
            // A fixed box over the whole viewport with an opaque ground
            // (a modal's scrim): nothing that scrolls shows.
            if (fixed_pass and b.x <= 0 and b.y <= 0 and b.x + b.w >= wf and b.y + b.h >= hf and b.style.background_color.a >= 1 and b.style.opacity >= 1) {
                out.* = .{ .state = .still, .why = "pinned content covers the viewport" };
                return;
            }
            ly.x = @intFromFloat(@floor(left));
            ly.y = @intFromFloat(@floor(top));
            ly.w = @intFromFloat(@ceil(right) - @floor(left));
            ly.h = @intFromFloat(@ceil(bottom) - @floor(top));
            // Its own pixels, where they are in the frame, when the frame
            // has all of them: opaque (or filtering its backdrop) and
            // inside the view's rows (a sticky box reaching past them has
            // pixels the frame does not hold: it goes in the atlas).
            const in_view = ly.y >= 0 and ly.y + @as(i32, @intCast(ly.h)) <= @as(i32, @intCast(h));
            ly.under_h = ly.h;
            if (in_view and (hasBackdrop(l, pin.box) or opaqueOver(l, pin.box, pin.tight))) {
                ly.kind = .in_place;
                const top_ = ly.y <= 1;
                const foot = ly.y + @as(i32, @intCast(ly.h)) >= @as(i32, @intCast(h)) - 1;
                ly.under_h = if (top_ and foot) 0 else if (foot) @intCast(@min(ly.h, m)) else ly.h;
            }
            if (n_cand == max_layers) {
                out.fate(.{ .box = pin.box, .w = ly.w, .h = ly.h, .what = .moves, .why = "more pinned boxes than layers" });
                continue;
            }
            cand[n_cand] = ly;
            n_cand += 1;
        }
    }
    // What the atlas holds, the cheapest first; the paint order kept.
    var chosen: [max_layers]bool = @splat(false);
    var order: [max_layers]usize = undefined;
    for (0..n_cand) |k| order[k] = k;
    sorted.stable(usize, order[0..n_cand], cand[0..n_cand], struct {
        // A fixed box first (a header's jump is the one seen), then the
        // cheapest.
        fn lt(cs: []Layer, a: usize, b: usize) bool {
            const fa = cs[a].lo < -1e14;
            const fb = cs[b].lo < -1e14;
            if (fa != fb) return fa;
            return cs[a].atlasPixels() < cs[b].atlasPixels();
        }
    }.lt);
    var origins: [max_strips][2]u32 = undefined;
    for (order[0..n_cand]) |k| {
        chosen[k] = true;
        var trial: [max_layers]Layer = undefined;
        var nt: usize = 0;
        for (0..n_cand) |j| if (chosen[j]) {
            trial[nt] = cand[j];
            nt += 1;
        };
        if (pack(trial[0..nt], aw, arows, &origins) == null) chosen[k] = false;
    }
    for (cand[0..n_cand], 0..) |ly, k| {
        if (!chosen[k]) {
            out.fate(.{ .box = ly.box, .w = ly.w, .h = ly.h, .what = .moves, .why = if (aw == 0) "no atlas" else "larger than what is left of the atlas" });
            continue;
        }
        out.layers[out.n] = ly;
        out.boxes[out.n] = ly.box;
        out.n += 1;
        out.fate(.{ .box = ly.box, .w = ly.w, .h = ly.h, .what = if (ly.kind == .alpha) .alpha else .in_place });
    }
    if (out.n > 0) out.state = .stale else if (n_cand > 0) {
        out.state = .smear;
        out.why = "no pinned box fits the atlas";
    }
}

/// Whether a pinned box's own ground covers everything it paints,
/// opaquely: an opaque background, no rounded corners, nothing that
/// makes it see-through or moves its pixels, and nothing of it outside
/// its border box. Then the frame holds exactly its pixels over its
/// rect, and nothing under it ever shows.
fn opaqueOver(l: *const Layout, id: BoxId, tight: Pins.Area) bool {
    const b = l.get(id);
    const st = b.style;
    if (st.background_color.a < 1 or st.opacity < 1 or st.mask_image != .none or st.transform_fns.len > 0) return false;
    for (st.border_radius) |r| if (r != .px or r.px != 0) return false;
    if (layout.isLayerBox(b)) return false;
    const slack = 0.5;
    return tight.left >= b.x - slack and tight.top >= b.y - slack and tight.right <= b.x + b.w + slack and tight.bottom <= b.y + b.h + slack;
}

/// A sticky box whose scrollport is the viewport (one inside a scroll
/// container moves with that container, as content).
fn viewportSticky(l: *const Layout, id: BoxId) bool {
    var up = l.get(id).parent;
    while (up) |u| : (up = l.get(u).parent) {
        const b = l.get(u);
        if (b.kind == .root) break;
        if (layout.isScrollContainer(b)) return false;
    }
    return true;
}

/// The window offsets over which a sticky box holds still: where its
/// offset rises one for one with the scroll (`layout.stickyOffset`,
/// non-decreasing in it). A box that never sticks to the top moves with
/// the page (lo = hi).
fn stickyHold(l: *const Layout, id: BoxId) [2]f64 {
    const cap = layout.stickyOffset(l, id, 1e9);
    if (cap <= 0) return .{ 0, 0 };
    var lo: f64 = -1e9;
    var hi: f64 = 1e9;
    var k: usize = 0;
    while (k < 80 and hi - lo > 0.25) : (k += 1) {
        const mid = (lo + hi) / 2;
        if (layout.stickyOffset(l, id, mid) > 0) hi = mid else lo = mid;
    }
    const start = @round(lo);
    return .{ start, start + cap };
}

fn hasBackdrop(l: *const Layout, id: BoxId) bool {
    var stack: [64]BoxId = undefined;
    var n: usize = 1;
    stack[0] = id;
    var seen: usize = 0;
    while (n > 0 and seen < 4096) : (seen += 1) {
        n -= 1;
        const b = l.get(stack[n]);
        if (b.style.has_backdrop_filter) return true;
        for (b.children.items) |c| if (n < stack.len) {
            stack[n] = c;
            n += 1;
        };
    }
    return false;
}

/// Rows [q0, q1) of layer `li`'s under piece: the page without any held
/// pinned box, beneath where the layer is on the frame at `s0`.
fn paintUnder(l: *const Layout, built: *const Built, li: usize, q0: usize, q1: usize, s0: f64, atlas: Atlas, ground: u32, opts: paint.Options) paint.Error!void {
    const ls = built.slice();
    const ly = ls[li];
    const up = ly.underPiece() orelse return;
    var q = (q0 / strip_rows) * strip_rows;
    while (q < q1) : (q += strip_rows) {
        const a = @max(q, q0);
        const b = @min(@min(q + strip_rows, ly.under_h), q1);
        if (b <= a) continue;
        const at = stripRow(ls, built.origins[0..built.n_origins], li, up, q);
        const seg = atlas.canvasAt(at[1]);
        var canvas = seg.c;
        canvas.clip_x0 = at[0];
        canvas.clip_x1 = at[0] + ly.w;
        canvas.clip_y0 = seg.y + (a - q);
        canvas.clip_y1 = seg.y + (b - q);
        canvas.fillRect(at[0], canvas.clip_y0, ly.w, b - a, ground);
        const ly_top: f64 = @floatFromInt(@as(i64, ly.y) + @as(i64, @intCast(q)));
        var uo = opts;
        uo.focus = null;
        uo.skip = built.boxes[0..built.n];
        uo.dx = @as(f64, @floatFromInt(ly.x)) - @as(f64, @floatFromInt(at[0]));
        uo.view_top = @as(f64, @floatFromInt(seg.y)) - ly_top;
        try paint.paintWith(l, &canvas, s0 + ly_top - @as(f64, @floatFromInt(seg.y)), uo);
    }
}

/// Paint layer `li`'s pixels once, over a clear canvas that keeps alpha
/// (`Canvas.alpha`): premultiplied, the coverage in the top byte. False
/// when something in it cannot be painted so (a backdrop filter: the
/// caller paints it twice).
fn paintPinOnce(l: *const Layout, built: *const Built, li: usize, s0: f64, atlas: Atlas, opts: paint.Options) paint.Error!bool {
    const ls = built.slice();
    const ly = ls[li];
    var notes: paint.Notes = .{};
    var q: usize = 0;
    while (q < ly.h) : (q += strip_rows) {
        const n_rows: usize = @min(strip_rows, ly.h - q);
        const at = stripRow(ls, built.origins[0..built.n_origins], li, 0, q);
        const seg = atlas.canvasAt(at[1]);
        var canvas = seg.c;
        for (0..n_rows) |k| @memset(atlas.at(.{ at[0], at[1] + k })[0..ly.w], 0);
        canvas.alpha = true;
        canvas.clip_x0 = at[0];
        canvas.clip_x1 = at[0] + ly.w;
        canvas.clip_y0 = seg.y;
        canvas.clip_y1 = seg.y + n_rows;
        const ly_top: f64 = @floatFromInt(@as(i64, ly.y) + @as(i64, @intCast(q)));
        var po = opts;
        po.notes = &notes;
        po.dx = @as(f64, @floatFromInt(ly.x)) - @as(f64, @floatFromInt(at[0]));
        po.view_top = @as(f64, @floatFromInt(seg.y)) - ly_top;
        try paint.paintPinned(l, &canvas, s0 + ly_top - @as(f64, @floatFromInt(seg.y)), po, ly.box);
    }
    if (opts.notes) |n| {
        n.filters_dropped += notes.filters_dropped;
        n.dropped_pixels = @max(n.dropped_pixels, notes.dropped_pixels);
    }
    return notes.alpha_lost == 0;
}

/// Paint layer `li`'s pixels twice — over white into its under piece's
/// place, over black into its own — and take the alpha from the two (255
/// less the most any channel rose over white), then paint what is under
/// it (the white render's place). The way every layer was painted until
/// 2026-12-20; now for one that cannot be painted once.
fn paintPinTwice(l: *const Layout, built: *const Built, li: usize, s0: f64, atlas: Atlas, ground: u32, opts: paint.Options) paint.Error!void {
    const ls = built.slice();
    const ly = ls[li];
    const origins = built.origins[0..built.n_origins];
    var q: usize = 0;
    while (q < ly.h) : (q += strip_rows) {
        const n_rows: usize = @min(strip_rows, ly.h - q);
        const pin_at = stripRow(ls, origins, li, 0, q);
        const und_at = stripRow(ls, origins, li, 1, q);
        const ly_top: f64 = @floatFromInt(@as(i64, ly.y) + @as(i64, @intCast(q)));
        const lx: f64 = @floatFromInt(ly.x);
        for ([_][2]usize{ und_at, pin_at }, [_]u32{ 0xffffff, 0 }) |at, bg| {
            const seg = atlas.canvasAt(at[1]);
            var canvas = seg.c;
            canvas.clip_x0 = at[0];
            canvas.clip_x1 = at[0] + ly.w;
            canvas.clip_y0 = seg.y;
            canvas.clip_y1 = seg.y + n_rows;
            canvas.fillRect(at[0], seg.y, ly.w, n_rows, bg);
            var po = opts;
            po.dx = lx - @as(f64, @floatFromInt(at[0]));
            po.view_top = @as(f64, @floatFromInt(seg.y)) - ly_top;
            try paint.paintPinned(l, &canvas, s0 + ly_top - @as(f64, @floatFromInt(seg.y)), po, ly.box);
        }
        for (0..n_rows) |k| {
            const bl = atlas.at(.{ pin_at[0], pin_at[1] + k })[0..ly.w];
            const wh = atlas.at(.{ und_at[0], und_at[1] + k })[0..ly.w];
            for (bl, wh) |*b, wv| {
                var rise: u32 = 0;
                inline for (.{ 16, 8, 0 }) |sh| {
                    const bc = (b.* >> sh) & 0xff;
                    const wc = (wv >> sh) & 0xff;
                    rise = @max(rise, wc -| bc);
                }
                b.* = ((255 - rise) << 24) | (b.* & 0xffffff);
            }
        }
    }
    try paintUnder(l, built, li, 0, ly.h, s0, atlas, ground, opts);
}

/// A word for what a translucent layer's pixels are a painting of: the
/// box's subtree — every box's place relative to the pin, its edges, its
/// text and what of its style paints, its lines and their fragments, its
/// pictures and a control's value — the ancestors' paint (an opacity or a
/// clip they give it), where the box falls on the layer's own rect (its
/// fraction of a pixel too), the layer's size, the caret, and `epoch` (the
/// host's count of changes that paint without a box saying so: a picture
/// arrived, a script drew). Two layers with one key paint the same
/// pixels, whatever else of the page changed between them, wherever the
/// page is scrolled.
pub fn pinKey(l: *const Layout, ly: Layer, s0: f64, epoch: u64, opts: paint.Options) u64 {
    return pinPlace(l, ly, s0, epoch, opts) ^ pinContent(l, ly);
}

/// The part of `pinKey` that is not the layout's: where the box falls on
/// the layer's rect, its size, the caret and the host's count.
fn pinPlace(l: *const Layout, ly: Layer, s0: f64, epoch: u64, opts: paint.Options) u64 {
    var h = std.hash.Wyhash.init(0x706c_6163 ^ epoch);
    const b = l.get(ly.box);
    const fixed = ly.lo < -1e14;
    const off: f64 = if (fixed) 0 else layout.flowOffset(l, ly.box, s0) - s0;
    hashF(&h, b.x - @as(f64, @floatFromInt(ly.x)));
    hashF(&h, b.y + off - @as(f64, @floatFromInt(ly.y)));
    h.update(std.mem.asBytes(&[_]u32{ ly.w, ly.h }));
    if (opts.caret) |c| {
        h.update(std.mem.asBytes(&[_]usize{ c.node, c.lo, c.hi, c.cursor, @intFromBool(c.shown), @intFromEnum(c.bias), c.color }));
        hashF(&h, c.shift);
    }
    return h.final();
}

/// Subtrees too deep for the key's walk, each given a key of its own.
var unkeyed: u64 = 0;

/// The part of `pinKey` that is the layout's: the box's subtree and its
/// ancestors (the same while the layout is: `Build.same_layout`).
fn pinContent(l: *const Layout, ly: Layer) u64 {
    var h = std.hash.Wyhash.init(0x7069_6e73);
    var styles: StyleHashes = .{};
    const b = l.get(ly.box);
    // The ancestors: what they give the pin (an opacity, a clip, a
    // transform) is in their styles and their place around it.
    var up = b.parent;
    while (up) |u| : (up = l.get(u).parent) {
        const a = l.get(u);
        hashBox(&h, l, a, b, &styles);
    }
    h.update("|");
    var stack: [256]BoxId = undefined;
    var n: usize = 1;
    stack[0] = ly.box;
    while (n > 0) {
        n -= 1;
        const d = l.get(stack[n]);
        hashBox(&h, l, d, b, &styles);
        // A sticky box inside it moves with the scroll: a key of its own
        // (painted afresh each time; rare in a pinned box).
        if (d.style.position == .sticky and stack[n] != ly.box) {
            unkeyed +%= 1;
            h.update(std.mem.asBytes(&unkeyed));
        }
        for (d.lines.items) |ln| {
            for ([_]f64{ ln.x - b.x, ln.y - b.y, ln.w, ln.h, ln.baseline - b.y }) |v| hashF(&h, v);
            for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
                const f = l.fragments.get(fi);
                h.update(std.mem.asBytes(&[_]u32{ f.box, @intFromEnum(f.kind), @intFromBool(f.dead), f.level }));
                for ([_]f64{ f.x - b.x, f.y - b.y, f.w, f.h, f.baseline - b.y }) |v| hashF(&h, v);
                h.update(std.mem.asBytes(&f.text.len));
                h.update(f.text);
            }
        }
        if (d.node) |node| {
            if (l.images) |imgs| if (imgs.get(node)) |bm| {
                h.update(std.mem.asBytes(&[_]usize{ bm.w, bm.h, @intFromPtr(bm.rgba.ptr), bm.rgba.len }));
                hashF(&h, bm.density);
            };
            h.update(std.mem.asBytes(&paint.controlKey(l.doc, node)));
        }
        for (d.children.items) |c| {
            if (n == stack.len) {
                // Deeper than the walk keeps: a key no other matches.
                unkeyed +%= 1;
                h.update(std.mem.asBytes(&unkeyed));
                return h.final() ^ 0x5eed;
            }
            stack[n] = c;
            n += 1;
        }
    }
    return h.final();
}

/// A box in a key: its kind, its element, its place relative to `rel`'s,
/// its size, offsets, scroll, edges, text, and what of its style paints.
fn hashBox(h: *std.hash.Wyhash, l: *const Layout, d: *const layout.Box, rel: *const layout.Box, styles: *StyleHashes) void {
    _ = l;
    h.update(std.mem.asBytes(&[_]u32{ @intFromEnum(d.kind), if (d.node) |nd| nd + 1 else 0 }));
    for ([_]f64{ d.x - rel.x, d.y - rel.y, d.w, d.h, d.rel_dx, d.rel_dy, d.scroll_top, d.scroll_left }) |v| hashF(h, v);
    for (d.border) |v| hashF(h, v);
    for (d.padding) |v| hashF(h, v);
    inline for (.{ d.text, d.marker_text }) |t| {
        h.update(std.mem.asBytes(&t.len));
        h.update(t);
    }
    h.update(std.mem.asBytes(&styles.of(d.style)));
}

fn hashF(h: *std.hash.Wyhash, v: f64) void {
    const x: f64 = if (v == 0) 0 else v;
    h.update(std.mem.asBytes(&x));
}

/// The paint hashes of the styles a key walk meets (a subtree's boxes
/// share a few computed styles).
const StyleHashes = struct {
    keys: [64]usize = @splat(0),
    vals: [64]u64 = undefined,
    fn of(c: *StyleHashes, st: *const style.Computed) u64 {
        const k = @intFromPtr(st);
        const slot = (k >> 4) % c.keys.len;
        if (c.keys[slot] == k) return c.vals[slot];
        const v = damage.paintHash(st);
        c.keys[slot] = k;
        c.vals[slot] = v;
        return v;
    }
};

/// The boxes of `pins` (in their layout `l`) that are the elements
/// `held`'s layers were made of: what a host's damage keeps apart from
/// what is under the layers (`damage.At.held`).
pub fn heldBoxes(l: *const Layout, pins: *const Pins, held: *const Built, out: *[max_layers]BoxId) []const BoxId {
    var n: usize = 0;
    for ([_][]const Pins.Pin{ pins.fixed, pins.sticky }) |list| for (list) |pin| {
        const nd = l.get(pin.box).node orelse continue;
        for (held.nodes[0..held.n]) |hn| if (hn != null and hn.? == nd) {
            if (n < out.len) {
                out[n] = pin.box;
                n += 1;
            }
            break;
        };
    };
    return out[0..n];
}

/// The layers a frame had (`built`, valid, in `atlas`), for the next
/// frame's to be made from: what of the document changed since they were
/// painted (`damage`, document rects of the scrolling content, from the
/// host's damage paints; `whole`: anything may have).
pub const Prior = struct {
    built: *const Built,
    atlas: Atlas,
    damage: []const damage.Rect = &.{},
    whole: bool = false,
};

/// How to build: the host's count of changes that paint with no box
/// saying so (`pinKey`), the layers before, and whether to paint a
/// translucent layer once over a clear canvas (else twice, over black and
/// over white, as before 2026-12-20).
pub const Build = struct {
    epoch: u64 = 0,
    prior: ?Prior = null,
    once: bool = true,
    /// The layout is the one `prior` was made from (a scroll step with no
    /// layout since): the layers' content keys are theirs, and what is
    /// under them is moved without a check (it is the content as it was,
    /// moved; what came in is painted as the frame's band is).
    same_layout: bool = false,
};

/// Paint `built`'s layers (from `layersOf`, stale) into `atlas` (the half
/// for the frame in `view`), check them against the frame, and say
/// whether they hold (`built.state`). `ground` is what the under pieces
/// lie on.
///
/// With `how.prior` (the layers of an earlier frame and where they are),
/// what has not changed is kept rather than painted: a translucent
/// layer's pixels when its content key (`pinKey`) is the one it had —
/// whatever else of the page was laid out again — and the rows of what is
/// under each layer that are still in the earlier piece, moved by how far
/// the content moved beneath it, unless a damage rect crosses them. Only
/// what was painted is checked against the frame (composed over what is
/// under it at the frame's own offset, it must be the frame within 3 a
/// channel on all but 0.5% of each layer's pixels): a layer painted once
/// that is not the frame is painted again twice (said in its fate), and
/// one that still is not, or is not for another reason (a box over it),
/// makes the frame's pinned content move with the page.
pub fn buildLayers(l: *const Layout, built: *Built, view: [*]const u32, w: usize, h: usize, s0: f64, atlas: Atlas, ground: u32, opts_in: paint.Options, how: Build) paint.Error!void {
    if (built.state != .stale) return;
    built.painted = 0;
    built.at = s0;
    built.ground = ground;
    const n_or = pack(built.slice(), atlas.w, atlas.rows, &built.origins) orelse {
        built.state = .smear;
        built.why = "the pinned boxes are larger than the layer atlas";
        return;
    };
    built.n_origins = n_or;
    var opts = opts_in;
    opts.focus = null;
    opts.view_top = 0;
    opts.skip = &.{};
    const ls = built.slice();
    for (ls, 0..) |ly, li| built.nodes[li] = l.get(ly.box).node;
    // Each translucent layer's key: its place now and its content — the
    // last layers' for the same element while the layout is the one they
    // were made from (hashing a column's subtree every step was most of a
    // step that moved them), else walked.
    for (ls, 0..) |ly, li| {
        built.contents[li] = 0;
        built.keys[li] = 0;
        if (ly.kind != .alpha) continue;
        const same: ?u64 = if (how.same_layout) if (how.prior) |p| blk: {
            const nd = built.nodes[li] orelse break :blk null;
            for (p.built.slice(), 0..) |o, oi| if (o.kind == .alpha and p.built.nodes[oi] == nd) break :blk p.built.contents[oi];
            break :blk null;
        } else null else null;
        built.contents[li] = same orelse pinContent(l, ly);
        built.keys[li] = pinPlace(l, ly, s0, how.epoch, opts) ^ built.contents[li];
    }
    // What of the layers before can be kept: the same memory only when
    // every strip lies where it did (then a kept pin is left where it
    // is, and what is under one moves in place).
    const prior: ?Prior = if (how.prior) |p| blk: {
        if (p.built.state != .valid or p.atlas.w != atlas.w) break :blk null;
        if (p.atlas.same(atlas)) {
            if (p.built.n_origins != n_or or p.built.n != built.n) break :blk null;
            if (!std.mem.eql([2]u32, p.built.origins[0..n_or], built.origins[0..n_or])) break :blk null;
            // And each layer the same element at the same index and size,
            // so nothing is copied over a piece not yet read.
            for (p.built.slice(), ls, 0..) |o, ly, i| {
                if (p.built.nodes[i] == null or p.built.nodes[i] != built.nodes[i]) break :blk null;
                if (o.kind != ly.kind or o.w != ly.w or o.h != ly.h or o.under_h != ly.under_h) break :blk null;
            }
        }
        break :blk p;
    } else null;
    const in_place = if (prior) |p| p.atlas.same(atlas) else false;
    // What is under the layers was painted without the boxes held then: it
    // is kept only when they are the ones held now, over the same ground.
    const same_held = if (prior) |p| p.built.ground == ground and sameNodes(p.built, built) else false;
    var fresh_pin: [max_layers]bool = @splat(false);
    var once: [max_layers]bool = @splat(false);
    // Rows of each layer's under piece painted afresh (a bit a row).
    var fresh_rows: [max_layers]RowSet = undefined;
    for (&fresh_rows) |*fr| fr.* = .{};
    for (ls, 0..) |ly, li| {
        const old: ?struct { b: *const Built, i: usize } = if (prior) |p| blk: {
            const nd = built.nodes[li] orelse break :blk null;
            for (p.built.slice(), 0..) |o, oi| if (p.built.nodes[oi] == nd and o.kind == ly.kind) break :blk .{ .b = p.built, .i = oi };
            break :blk null;
        } else null;
        // The pin's pixels.
        if (ly.pinPiece()) |pp| {
            const keep = if (old) |o| o.b.keys[o.i] == built.keys[li] and o.b.layers[o.i].w == ly.w and o.b.layers[o.i].h == ly.h else false;
            if (keep) {
                const o = old.?;
                if (!in_place or o.i != li) {
                    const src = prior.?.atlas;
                    const olay = o.b.slice();
                    for (0..ly.h) |q| {
                        const d = stripRow(ls, built.origins[0..n_or], li, pp, q);
                        const sr = stripRow(olay, o.b.origins[0..o.b.n_origins], o.i, olay[o.i].pinPiece().?, q);
                        @memcpy(atlas.at(d)[0..ly.w], src.at(sr)[0..ly.w]);
                    }
                }
                built.pins_kept += 1;
            } else {
                fresh_pin[li] = true;
                built.pins_painted += 1;
                built.painted +|= @as(usize, ly.w) * ly.h;
                if (how.once and try paintPinOnce(l, built, li, s0, atlas, opts)) {
                    once[li] = true;
                } else {
                    // Twice: its under piece is painted with it.
                    try paintPinTwice(l, built, li, s0, atlas, ground, opts);
                    built.twice += 1;
                    if (built.fateOf(ly.box)) |f| f.twice = true;
                    built.painted +|= @as(usize, ly.w) * ly.h * 2;
                    built.under_painted +|= @as(usize, ly.w) * ly.h;
                    fresh_rows[li].fill(0, ly.h);
                    continue;
                }
            }
        }
        // What is under it: rows still in the earlier piece, where no
        // damage crosses them, moved; the rest painted.
        const up = ly.underPiece() orelse continue;
        var kept_any = false;
        if (old) |o| if (same_held and !prior.?.whole) {
            const ol = o.b.layers[o.i];
            const dsf = s0 - prior.?.built.at;
            if (ol.underPiece() != null and ol.x == ly.x and ol.w == ly.w and @abs(dsf - @round(dsf)) < 1e-6) {
                const k: i64 = @as(i64, @intFromFloat(@round(dsf))) + (@as(i64, ly.y) - @as(i64, ol.y));
                const olay = o.b.slice();
                const oup = ol.underPiece().?;
                const src = prior.?.atlas;
                const x0: f64 = @floatFromInt(ly.x);
                const x1 = x0 + @as(f64, @floatFromInt(ly.w));
                // In place, rows move toward where they came from: up
                // (k > 0) top first, down bottom first.
                var step: usize = 0;
                while (step < ly.under_h) : (step += 1) {
                    const q: usize = if (k >= 0) step else ly.under_h - 1 - step;
                    const qo: i64 = @as(i64, @intCast(q)) + k;
                    const doc_y = s0 + @as(f64, @floatFromInt(@as(i64, ly.y) + @as(i64, @intCast(q))));
                    if (qo < 0 or qo >= ol.under_h or damaged(prior.?.damage, doc_y, x0, x1)) {
                        fresh_rows[li].set(q);
                        continue;
                    }
                    kept_any = true;
                    if (in_place and o.i == li and k == 0) continue;
                    const d = stripRow(ls, built.origins[0..n_or], li, up, q);
                    const sr = stripRow(olay, o.b.origins[0..o.b.n_origins], o.i, oup, @intCast(qo));
                    @memcpy(atlas.at(d)[0..ly.w], src.at(sr)[0..ly.w]);
                }
            }
        };
        if (!kept_any) fresh_rows[li].fill(0, ly.under_h);
        // The fresh rows, a run at a time.
        var q: usize = 0;
        while (q < ly.under_h) {
            if (!fresh_rows[li].has(q)) {
                q += 1;
                continue;
            }
            var e = q + 1;
            while (e < ly.under_h and fresh_rows[li].has(e)) e += 1;
            try paintUnder(l, built, li, q, e, s0, atlas, ground, opts);
            built.painted +|= (e - q) * ly.w;
            built.under_painted +|= (e - q) * ly.w;
            q = e;
        }
        built.under_kept +|= (ly.under_h - fresh_rows[li].count(ly.under_h)) * ly.w;
    }
    // The check, of what was painted.
    var row: [4096]u32 = undefined;
    if (w > row.len) {
        built.state = .smear;
        built.why = "wider than a composed row";
        return;
    }
    var off: [max_layers]usize = @splat(0);
    var tot: [max_layers]usize = @splat(0);
    // With the layout the last layers' (a step and no more), what is under
    // them is the same content moved, and its new rows are painted as the
    // frame's are: only what was painted of the layers themselves is
    // checked (as their moves were until 2026-12-20).
    var no_rows: [max_layers]RowSet = undefined;
    for (&no_rows) |*nr| nr.* = .{};
    const checked_rows = if (how.same_layout and prior != null) &no_rows else &fresh_rows;
    checkRows(built, view, w, h, s0, atlas, ground, &fresh_pin, checked_rows, null, &row, &off, &tot);
    // A layer painted once that is not the frame: twice, and checked again.
    var again: [max_layers]bool = @splat(false);
    var any_again = false;
    for (ls, 0..) |ly, li| if (once[li] and off[li] * 200 > tot[li] + 1) {
        again[li] = true;
        any_again = true;
        try paintPinTwice(l, built, li, s0, atlas, ground, opts);
        built.twice += 1;
        if (built.fateOf(ly.box)) |f| f.twice = true;
        built.painted +|= @as(usize, ly.w) * ly.h * 2;
        fresh_rows[li].fill(0, ly.h);
    };
    if (any_again) {
        @memset(&off, 0);
        @memset(&tot, 0);
        checkRows(built, view, w, h, s0, atlas, ground, &fresh_pin, &fresh_rows, &again, &row, &off, &tot);
    }
    for (ls, 0..) |_, li| if (off[li] * 200 > tot[li] + 1) {
        built.state = .smear;
        built.why = "composed, the pinned boxes are not the frame (painted over, or under an effect)";
        return;
    };
    built.state = .valid;
}

/// The frame's rows that something painted this build reaches — a fresh
/// translucent layer's, or a fresh row of what is under any layer — (of
/// the layers in `only`, when given) composed at the frame's own offset
/// and compared with the frame inside each translucent layer: `off`
/// counts each layer's pixels more than 3 a channel off, `tot` its
/// pixels checked.
fn checkRows(built: *const Built, view: [*]const u32, w: usize, h: usize, s0: f64, atlas: Atlas, ground: u32, fresh_pin: *const [max_layers]bool, fresh_rows: *const [max_layers]RowSet, only: ?*const [max_layers]bool, row: *[4096]u32, off: *[max_layers]usize, tot: *[max_layers]usize) void {
    const ls = built.slice();
    const c: Compose = .{ .tile = view, .w = w, .h = h, .m = 0, .above = 0, .below = 0, .ground = ground, .s0 = s0, .S = s0, .layers = ls, .atlas = atlas, .origins = built.origins[0..built.n_origins] };
    for (0..h) |i| {
        const ii: i64 = @intCast(i);
        var touched = false;
        var alpha_here = false;
        for (ls, 0..) |ly, li| {
            if (ii < ly.y or ii >= ly.y + @as(i64, ly.h)) continue;
            if (only) |o| if (!o[li]) continue;
            if (ly.kind == .alpha) alpha_here = true;
            if (fresh_pin[li]) touched = true;
            const q: usize = @intCast(ii - ly.y);
            if (q < ly.under_h and fresh_rows[li].has(q)) touched = true;
        }
        if (!touched or !alpha_here) continue;
        c.row(i, row);
        for (ls, 0..) |ly, li| {
            if (ly.kind != .alpha or ii < ly.y or ii >= ly.y + @as(i64, ly.h)) continue;
            if (only) |o| if (!o[li]) continue;
            const x0: usize = @intCast(@max(0, ly.x));
            const x1 = @min(w, x0 + ly.w);
            tot[li] += x1 - x0;
            for (row[x0..x1], view[i * w + x0 ..][0 .. x1 - x0]) |a, b| {
                inline for (.{ 16, 8, 0 }) |sh| {
                    const x = @as(i32, @intCast((a >> sh) & 0xff)) - @as(i32, @intCast((b >> sh) & 0xff));
                    if (@abs(x) > 3) {
                        off[li] += 1;
                        break;
                    }
                }
            }
        }
    }
}

/// Whether the held boxes of two builds are the same elements.
fn sameNodes(a: *const Built, b: *const Built) bool {
    if (a.n != b.n) return false;
    for (0..b.n) |i| {
        var found = false;
        for (0..a.n) |j| if (a.nodes[j] != null and a.nodes[j] == b.nodes[i]) {
            found = true;
        };
        if (!found) return false;
    }
    return true;
}

/// Whether a damage rect crosses document row `y` between `x0` and `x1`.
fn damaged(rs: []const damage.Rect, y: f64, x0: f64, x1: f64) bool {
    for (rs) |r| if (r.y0 < y + 1 and r.y1 > y and r.x0 < x1 and r.x1 > x0) return true;
    return false;
}

/// A bit a row of a piece (a view is at most `max_rows` tall).
const max_rows = 4096;
const RowSet = struct {
    bits: std.StaticBitSet(max_rows) = .initEmpty(),
    fn set(r: *RowSet, q: usize) void {
        if (q < max_rows) r.bits.set(q);
    }
    fn has(r: *const RowSet, q: usize) bool {
        return q >= max_rows or r.bits.isSet(q);
    }
    fn fill(r: *RowSet, a: usize, b: usize) void {
        r.bits.setRangeValue(.{ .start = @min(a, max_rows), .end = @min(b, max_rows) }, true);
    }
    fn count(r: *const RowSet, n: usize) usize {
        var k: usize = 0;
        for (0..n) |q| k += @intFromBool(r.has(q));
        return k;
    }
};

/// `buildLayers` with nothing kept: every layer painted afresh.
pub fn paintLayers(l: *const Layout, built: *Built, view: [*]const u32, w: usize, h: usize, s0: f64, atlas: Atlas, ground: u32, opts: paint.Options) paint.Error!void {
    return buildLayers(l, built, view, w, h, s0, atlas, ground, opts, .{});
}

const LayerCase = struct { src: []const u8, s0: f64, S: f64, want: PinnedState, held: ?[4]i64 = null, arows: usize = 480, in_place: ?usize = null, moves: ?usize = null, skip_check: bool = false };

/// Lay out `src` at 200x120, paint the frame at `s0` with a tile of 50
/// rows each way, build its layers, and compose what the window shows at
/// `S`: it must be the page's own paint at `S` within a rounding, but
/// for `held` (a backdrop-filtered box: the frame's pixels at `s0`).
fn expectLayers(c: LayerCase) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try layOut(a, c.src, 200, 120);
    const pins = try Pins.collect(a, r.l);
    const m: usize = 50;
    const w = r.w;
    const h = r.h;
    const ground: u32 = (paint.rootBackground(r.l) orelse 0xffffff) & 0xffffff;
    var built: Built = .{};
    const arows: usize = c.arows;
    layersOf(r.l, &pins, w, h, m, c.s0, &built, w, arows);
    const tile = try a.alloc(u32, w * (h + 2 * m));
    const view = tile.ptr + m * w;
    _ = try paintWhole(r.l, .{ .dst = view, .src = view, .w = w, .h = h, .ground = ground }, c.s0, .{});
    // The frame's own viewport is the plain paint, pixel for pixel.
    const plain = try a.alloc(u32, w * h);
    _ = try paintWhole(r.l, .{ .dst = plain.ptr, .src = plain.ptr, .w = w, .h = h, .ground = ground }, c.s0, .{});
    try std.testing.expectEqualSlices(u32, plain, view[0 .. w * h]);
    const atlas = try a.alloc(u32, w * @max(1, arows));
    try paintLayers(r.l, &built, view, w, h, c.s0, Atlas.single(atlas.ptr, w, arows), ground, .{});
    if (built.state != c.want) {
        std.debug.print("state {s} ({s}), wanted {s}\n", .{ @tagName(built.state), built.why, @tagName(c.want) });
        return error.TestUnexpectedResult;
    }
    var n_in: usize = 0;
    var n_moves: usize = 0;
    for (built.fates[0..built.n_fates]) |f| switch (f.what) {
        .in_place => n_in += 1,
        .moves => n_moves += 1,
        .alpha => {},
    };
    if (c.in_place) |want| try std.testing.expectEqual(want, n_in);
    if (c.moves) |want| try std.testing.expectEqual(want, n_moves);
    // Every translucent layer here is painted once, its alpha kept by the
    // painter (none needs the two paints over black and white).
    try std.testing.expectEqual(@as(u32, 0), built.twice);
    if (c.skip_check) return;
    var o: Overdraw = .{ .m = m };
    _ = try o.fill(r.l, tile.ptr, w, h, c.s0, r.l.height, ground, .{ .skip = built.skip() });
    const want = try a.alloc(u32, w * h);
    _ = try paintWhole(r.l, .{ .dst = want.ptr, .src = want.ptr, .w = w, .h = h, .ground = ground }, c.S, .{});
    const layers: []const Layer = if (built.state == .valid) built.slice() else &.{};
    const comp: Compose = .{ .tile = tile.ptr, .w = w, .h = h, .m = m, .above = o.above, .below = o.below, .ground = ground, .s0 = c.s0, .S = c.S, .layers = layers, .atlas = Atlas.single(atlas.ptr, w, arows), .origins = built.origins[0..built.n_origins] };
    var row: [256]u32 = undefined;
    var bad: usize = 0;
    for (0..h) |i| {
        comp.row(i, &row);
        for (0..w) |x| {
            var wp = want[i * w + x];
            if (c.held) |hr| if (@as(i64, @intCast(x)) >= hr[0] and @as(i64, @intCast(x)) < hr[2] and @as(i64, @intCast(i)) >= hr[1] and @as(i64, @intCast(i)) < hr[3]) {
                wp = plain[i * w + x];
            };
            inline for (.{ 16, 8, 0 }) |sh| {
                const dd = @as(i32, @intCast((row[x] >> sh) & 0xff)) - @as(i32, @intCast((wp >> sh) & 0xff));
                if (@abs(dd) > 3) {
                    if (bad < 3) std.debug.print("at ({d},{d}): {x:0>6} vs {x:0>6}\n", .{ x, i, row[x] & 0xffffff, wp & 0xffffff });
                    bad += 1;
                    break;
                }
            }
        }
    }
    if (bad > 0) for (built.slice()) |ly| std.debug.print("layer box {d} at {d},{d} {d}x{d} hold {d}..{d} {s} under {d}\n", .{ ly.box, ly.x, ly.y, ly.w, ly.h, ly.lo, ly.hi, @tagName(ly.kind), ly.under_h });
    try std.testing.expectEqual(@as(usize, 0), bad);
}

const bands_body =
    \\<div style="height:60px;background:#c00"></div><div style="height:60px;background:#0c0"></div>
    \\<div style="height:60px;background:#00c"></div><div style="height:60px;background:#cc0"></div>
    \\<div style="height:60px;background:#0cc"></div><div style="height:60px;background:#c0c"></div>
    \\<div style="height:60px;background:#888"></div><div style="height:60px;background:#444"></div>
    \\<div style="height:60px;background:#c00"></div><div style="height:60px;background:#0c0"></div>
;

test "scroll: an opaque fixed header is held still in place while the window scrolls ahead" {
    // Opaque: its pixels are the frame's, copied where they stand; what
    // is under it is kept (scrolling up brings rows out from under it).
    try expectLayers(.{ .src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:fixed;top:0;left:0;right:0;height:20px;background:#123456'></div>" ++ bands_body, .s0 = 100, .S = 140, .want = .valid, .in_place = 1 });
    try expectLayers(.{ .src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:fixed;top:0;left:0;right:0;height:20px;background:#123456'></div>" ++ bands_body, .s0 = 100, .S = 70, .want = .valid, .in_place = 1 });
}

const columns_page =
    \\<!DOCTYPE html><body style='margin:0;background:#fff'>
    \\<div style='position:fixed;top:0;left:0;right:0;height:14px;background:rgba(255,255,255,0.7);z-index:2'></div>
    \\<div style='display:flex;padding-top:14px'>
    \\<div style='width:40px;flex:none'><div style='position:sticky;top:14px;height:106px;background:GROUND'>a</div></div>
    \\<div style='flex:1'>BANDS</div>
    \\<div style='width:50px;flex:none'><div style='position:sticky;top:14px;height:106px;background:GROUND'>b</div></div>
    \\</div></body>
;

fn columnsPage(comptime ground: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        var rest: []const u8 = columns_page;
        while (std.mem.indexOf(u8, rest, "GROUND")) |i| {
            out = out ++ rest[0..i] ++ ground;
            rest = rest[i + 6 ..];
        }
        out = out ++ rest;
        var out2: []const u8 = "";
        rest = out;
        const i = std.mem.indexOf(u8, rest, "BANDS").?;
        out2 = rest[0..i] ++ bands_body ++ rest[i + 5 ..];
        break :blk out2;
    };
}

test "scroll: view-tall opaque sticky columns are held in place with no atlas, a translucent header over them" {
    // The columns: opaque, as tall as the view, in place and with nothing
    // under them kept; the header translucent, in the atlas.
    try expectLayers(.{ .src = columnsPage("#ddeeff"), .s0 = 100, .S = 140, .want = .valid, .in_place = 2 });
    try expectLayers(.{ .src = columnsPage("#ddeeff"), .s0 = 100, .S = 60, .want = .valid, .in_place = 2 });
}

test "scroll: translucent columns past the atlas move with the page, the header still held" {
    // An atlas of 64 rows: the header (two 32-row strips) and nothing
    // more; both columns move.
    try expectLayers(.{ .src = columnsPage("rgba(220,230,250,0.8)"), .s0 = 100, .S = 140, .want = .valid, .arows = 64, .moves = 2, .skip_check = true });
    // With room, all three are held and composed.
    try expectLayers(.{ .src = columnsPage("rgba(220,230,250,0.8)"), .s0 = 100, .S = 140, .want = .valid });
}

test "scroll: a translucent fixed header is composed over what moves under it" {
    try expectLayers(.{ .src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:fixed;top:0;left:0;right:0;height:24px;background:rgba(255,255,255,0.6);color:#000'>head</div>" ++ bands_body, .s0 = 100, .S = 145, .want = .valid });
}

test "scroll: a fixed header over a stuck sticky column" {
    try expectLayers(.{ .src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:fixed;top:0;left:0;right:0;height:16px;background:rgba(18,52,86,0.8);z-index:2'></div><div style='display:flex;padding-top:16px'><div style='width:40px;flex:none'><div style='position:sticky;top:16px;height:60px;background:#00aa00'></div></div><div style='flex:1'>" ++ bands_body ++ "</div></div>", .s0 = 100, .S = 140, .want = .valid });
}

test "scroll: a translucent header over a translucent sticky column" {
    // No text: the tests' fixed-cell font draws no cell whose top is
    // above the canvas, and a layer's strips cut lines anywhere (the real
    // faces draw what of a glyph is in the strip; the browser drill's
    // glass.html has text in both).
    const src = "<!DOCTYPE html><body style='margin:0;background:#fff;font:16px sans-serif'><header style='position:fixed;top:0;left:0;right:0;height:40px;background:rgba(18,52,86,0.55);color:#fff;z-index:2'></header><div style='display:flex;padding-top:40px'><div style='width:60px;flex:none'><div style='position:sticky;top:40px;height:70px;background:rgba(255,255,255,0.6)'><div style='height:10px;margin:20px 8px;background:#246'></div></div></div><div style='flex:1'>" ++ bands_body ++ "</div></div>";
    try expectLayers(.{ .src = src, .s0 = 100, .S = 140, .want = .valid });
    try expectLayers(.{ .src = src, .s0 = 0, .S = 30, .want = .valid });
}

test "scroll: a step's layers moved from the last frame's equal layers painted afresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ long_page, pinned_page }) |src| {
        const r = try layOut(a, src, 200, 120);
        const pins = try Pins.collect(a, r.l);
        const w = r.w;
        const h = r.h;
        const view = try a.alloc(u32, w * h);
        const arows: usize = 480;
        const at0 = try a.alloc(u32, w * arows);
        const at1 = try a.alloc(u32, w * arows);
        const at2 = try a.alloc(u32, w * arows);
        var s0: f64 = 40;
        _ = try paintWhole(r.l, .{ .dst = view.ptr, .src = view.ptr, .w = w, .h = h }, s0, .{});
        var prev: Built = .{};
        layersOf(r.l, &pins, w, h, 50, s0, &prev, w, arows);
        try paintLayers(r.l, &prev, view.ptr, w, h, s0, Atlas.single(at0.ptr, w, arows), 0xffffff, .{});
        try std.testing.expectEqual(PinnedState.valid, prev.state);
        for ([_]f64{ 7, 30, -12, 45 }) |dy| {
            const s1 = s0 + dy;
            _ = try paintWhole(r.l, .{ .dst = view.ptr, .src = view.ptr, .w = w, .h = h }, s1, .{});
            var moved: Built = .{};
            layersOf(r.l, &pins, w, h, 50, s1, &moved, w, arows);
            try buildLayers(r.l, &moved, view.ptr, w, h, s1, Atlas.single(at1.ptr, w, arows), 0xffffff, .{}, .{ .prior = .{ .built = &prev, .atlas = Atlas.single(at0.ptr, w, arows) }, .same_layout = true });
            try std.testing.expectEqual(PinnedState.valid, moved.state);
            var n_alpha: u32 = 0;
            for (moved.slice()) |ly| n_alpha += @intFromBool(ly.kind == .alpha);
            try std.testing.expectEqual(n_alpha, moved.pins_kept + moved.pins_painted);
            var fresh: Built = .{};
            layersOf(r.l, &pins, w, h, 50, s1, &fresh, w, arows);
            try paintLayers(r.l, &fresh, view.ptr, w, h, s1, Atlas.single(at2.ptr, w, arows), 0xffffff, .{});
            try std.testing.expectEqual(PinnedState.valid, fresh.state);
            for (fresh.slice(), 0..) |ly, li| for (0..ly.pieces()) |piece| for (0..ly.pieceRows(piece)) |q| {
                const p0 = stripRow(fresh.slice(), fresh.origins[0..fresh.n_origins], li, piece, q);
                try std.testing.expectEqualSlices(u32, at2[p0[1] * w + p0[0] ..][0..ly.w], at1[p0[1] * w + p0[0] ..][0..ly.w]);
            };
            @memcpy(at0, at1);
            prev = moved;
            s0 = s1;
        }
    }
}

/// A page of a translucent fixed header, a translucent sticky column and
/// a feed, its counter (in the feed far below, or in the column) set to
/// `n`: a timer's change between scroll steps.
fn tickingPage(a: std.mem.Allocator, n: usize, in_column: bool) ![]const u8 {
    const feed_counter = if (in_column) 0 else n;
    const col_counter = if (in_column) n else 0;
    var bands: []const u8 = "";
    for (0..12) |k| {
        bands = try std.fmt.allocPrint(a, "{s}<div style='height:60px;background:#{x:0>3}'>{d}</div>", .{ bands, (k * 0x357) & 0xfff, k });
        // The counter near the top: the steps take it under the header.
        if (k == 1) bands = try std.fmt.allocPrint(a, "{s}<p id=c style='margin:0;height:30px;background:#{x:0>3}'>{d} new</p>", .{ bands, (feed_counter * 0x2b9 + 0x888) & 0xfff, 100 + feed_counter });
    }
    return std.fmt.allocPrint(a,
        \\<!DOCTYPE html><body style='margin:0;background:#fff;font:16px sans-serif'>
        \\<header style='position:fixed;top:0;left:0;right:0;height:40px;background:rgba(18,52,86,0.55);z-index:2'></header>
        \\<div style='display:flex;padding-top:20px'>
        \\<div style='flex:1'>{s}</div>
        \\<div style='width:60px;flex:none'><div style='position:sticky;top:20px;height:100px;background:rgba(255,255,255,0.6)'><div style='height:10px;margin:20px 8px;background:#246'></div><div style='height:{d}px;margin:4px 8px;background:#a42'></div></div></div>
        \\</div></body>
    , .{ bands, 4 + col_counter % 20 });
}

test "scroll: layers kept between steps while the page lays out again elsewhere equal layers painted afresh, and the frames whole paints" {
    // Between every two steps a timer changes the page (a counter far
    // below, or one in the sticky column) and the page is laid out again
    // and painted where it changed (`damage`). Each step's layers are made
    // from the last ones (`buildLayers` with its prior and the damage
    // since): a pin whose content is the same is kept, what is under each
    // moved, and the rest painted. They must be the layers painted afresh
    // at that place, piece for piece, and each frame a whole paint.
    for ([_]bool{ false, true }) |in_column| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const w: usize = 200;
        const h: usize = 120;
        const m: usize = 50;
        const arows: usize = 480;
        var r = try layOut(a, try tickingPage(a, 0, in_column), w, h);
        var pins = try Pins.collect(a, r.l);
        const bufs = [2][]u32{ try a.alloc(u32, w * h), try a.alloc(u32, w * h) };
        const atl = [2][]u32{ try a.alloc(u32, w * arows), try a.alloc(u32, w * arows) };
        const fresh = try a.alloc(u32, w * arows);
        const want = try a.alloc(u32, w * h);
        var shown: usize = 0;
        var y: f64 = 0;
        _ = try paintWhole(r.l, .{ .dst = bufs[0].ptr, .src = bufs[0].ptr, .w = w, .h = h }, y, .{ .ink = pins.ink });
        var held: Built = .{};
        layersOf(r.l, &pins, w, h, m, y, &held, w, arows);
        try buildLayers(r.l, &held, bufs[0].ptr, w, h, y, Atlas.single(atl[0].ptr, w, arows), 0xffffff, .{}, .{});
        try std.testing.expectEqual(PinnedState.valid, held.state);
        var held_half: usize = 0;
        var dmg: [64]damage.Rect = undefined;
        var n_dmg: usize = 0;
        var whole = false;
        var kept_pins: usize = 0;
        var kept_under: usize = 0;
        var tick: usize = 0;
        // Down to where the header (40 rows) is over the counter, then
        // steps shorter than it: rows under it are kept unless changed.
        for ([_]f64{ 100, 5, 8, -6, 10, 7, -9, 12, 6, 30, -25 }) |dy| {
            // Two timers' changes, each a layout and a frame where it changed.
            for (0..2) |_| {
                tick += 1;
                const snap = try damage.snapshot(a, r.l, pins.ink);
                r = try layOut(a, try tickingPage(a, tick, in_column), w, h);
                pins = try Pins.collect(a, r.l);
                var rs: damage.Rects = .{};
                var under: damage.Rects = .{};
                var hb: [max_layers]BoxId = undefined;
                const dst = shown ^ 1;
                const f: Frame = .{ .dst = bufs[dst].ptr, .src = bufs[shown].ptr, .w = w, .h = h };
                if (damage.between(snap, r.l, pins.ink, &rs, false, .{ .scroll_y = y, .held = heldBoxes(r.l, &pins, &held, &hb), .under = &under })) |rects| {
                    // What is under the layers: changes but those inside them.
                    for (under.items[0..under.n]) |rc| {
                        if (n_dmg == dmg.len) whole = true else {
                            dmg[n_dmg] = rc;
                            n_dmg += 1;
                        }
                    }
                    const res = try paintRects(r.l, f, y, rects, .{ .ink = pins.ink });
                    if (res.pixels > 0 or res.whole) shown = dst;
                } else {
                    whole = true;
                    _ = try paintWhole(r.l, f, y, .{ .ink = pins.ink });
                    shown = dst;
                }
            }
            // The step.
            const ny = @max(0, y + dy);
            const dst = shown ^ 1;
            _ = try scrollTo(r.l, &pins, .{ .dst = bufs[dst].ptr, .src = bufs[shown].ptr, .w = w, .h = h }, y, ny, .{ .ink = pins.ink });
            var nb: Built = .{};
            layersOf(r.l, &pins, w, h, m, ny, &nb, w, arows);
            try buildLayers(r.l, &nb, bufs[dst].ptr, w, h, ny, Atlas.single(atl[dst].ptr, w, arows), 0xffffff, .{}, .{ .prior = .{ .built = &held, .atlas = Atlas.single(atl[held_half].ptr, w, arows), .damage = dmg[0..n_dmg], .whole = whole } });
            try std.testing.expectEqual(PinnedState.valid, nb.state);
            kept_pins += nb.pins_kept;
            kept_under += nb.under_kept;
            shown = dst;
            y = ny;
            _ = try paintWhole(r.l, .{ .dst = want.ptr, .src = want.ptr, .w = w, .h = h }, y, .{});
            try std.testing.expectEqualSlices(u32, want, bufs[shown]);
            var fb: Built = .{};
            layersOf(r.l, &pins, w, h, m, y, &fb, w, arows);
            try buildLayers(r.l, &fb, bufs[shown].ptr, w, h, y, Atlas.single(fresh.ptr, w, arows), 0xffffff, .{}, .{});
            try std.testing.expectEqual(fb.n, nb.n);
            for (fb.slice(), 0..) |ly, li| for (0..ly.pieces()) |piece| for (0..ly.pieceRows(piece)) |q| {
                const p0 = stripRow(fb.slice(), fb.origins[0..fb.n_origins], li, piece, q);
                const p1 = stripRow(nb.slice(), nb.origins[0..nb.n_origins], li, piece, q);
                try std.testing.expectEqualSlices(u32, fresh[p0[1] * w + p0[0] ..][0..ly.w], atl[dst][p1[1] * w + p1[0] ..][0..ly.w]);
            };
            held = nb;
            held_half = dst;
            n_dmg = 0;
            whole = false;
        }
        // Something was kept: the header always (its content never
        // changes), the column when its counter is not in it; rows under.
        try std.testing.expect(kept_pins >= 8);
        try std.testing.expect(kept_under > 0);
    }
}

test "scroll: the scroll fixtures' pinned boxes compose to their own frames, and hold" {
    // Fixed headers (one translated, one parked above the view), a fixed
    // foot, sticky columns: at several places, each frame composed from
    // its layers is the frame, and the window ahead of it shows the page
    // as the page would paint it there.
    for ([_][2]f64{ .{ 0, 30 }, .{ 60, 100 }, .{ 120, 90 }, .{ 200, 240 } }) |at| {
        try expectLayers(.{ .src = long_page, .s0 = at[0], .S = at[1], .want = .valid });
        try expectLayers(.{ .src = pinned_page, .s0 = at[0], .S = at[1], .want = .valid });
    }
}

test "scroll: a translucent layer with a backdrop filter is painted twice for its alpha, and says so" {
    // A sticky box taller than the view (its pixels past the frame's rows:
    // in the atlas, translucent) with a backdrop filter: over a clear
    // canvas there is no backdrop, so it cannot be painted once.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='display:flex'><div style='width:50px;flex:none'><div style='position:sticky;top:0;height:200px;backdrop-filter:blur(3px);background:rgba(255,255,255,0.4)'></div></div><div style='flex:1'>" ++ bands_body ++ "</div></div>";
    const r = try layOut(a, src, 200, 120);
    const pins = try Pins.collect(a, r.l);
    const view = try a.alloc(u32, r.w * r.h);
    _ = try paintWhole(r.l, .{ .dst = view.ptr, .src = view.ptr, .w = r.w, .h = r.h }, 60, .{});
    const atlas = try a.alloc(u32, r.w * 480);
    var built: Built = .{};
    layersOf(r.l, &pins, r.w, r.h, 50, 60, &built, r.w, 480);
    try std.testing.expectEqual(@as(usize, 1), built.n);
    try std.testing.expectEqual(Layer.Kind.alpha, built.layers[0].kind);
    try buildLayers(r.l, &built, view.ptr, r.w, r.h, 60, Atlas.single(atlas.ptr, r.w, 480), 0xffffff, .{}, .{});
    try std.testing.expectEqual(@as(u32, 1), built.twice);
    try std.testing.expect(built.fates[0].twice);
}

test "scroll: a fixed box with a backdrop filter is held with its last backdrop" {
    try expectLayers(.{ .src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:fixed;top:0;left:0;width:100px;height:30px;backdrop-filter:blur(4px);background:rgba(255,255,255,0.3)'></div>" ++ bands_body, .s0 = 100, .S = 130, .want = .valid, .held = .{ 0, 0, 100, 30 } });
}

test "scroll: a fixed scrim over the whole viewport keeps the window from moving" {
    try expectLayers(.{ .src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:fixed;top:0;left:0;right:0;bottom:0;background:#333'></div>" ++ bands_body, .s0 = 100, .S = 100, .want = .still });
}

test "scroll: a sticky table header, stuck and before it sticks" {
    // The engine's sticky box is held to its parent: a header row group
    // is held to its table (a cell, to its row).
    const src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='height:150px;background:#eee'></div><table style='border-collapse:collapse;width:200px'><thead style='position:sticky;top:0'><tr><th style='background:#246;height:20px'></th></tr></thead><tbody>" ++ ("<tr><td style='height:40px;background:#c80'></td></tr><tr><td style='height:40px;background:#08c'></td></tr>" ** 6) ++ "</tbody></table><div style='height:300px'></div>";
    // Stuck at 200 (its top at 150), held to 230.
    try expectLayers(.{ .src = src, .s0 = 200, .S = 230, .want = .valid });
    // Not yet stuck at 100: it moves with the page, then sticks.
    try expectLayers(.{ .src = src, .s0 = 100, .S = 145, .want = .valid });
}

test "scroll: a fixed box in a transformed ancestor scrolls with the page" {
    try expectLayers(.{ .src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='transform:translateX(0px)'><div style='position:fixed;top:0;left:0;width:50px;height:20px;background:#123456'></div>" ++ bands_body ++ "</div>", .s0 = 100, .S = 140, .want = .none });
}
