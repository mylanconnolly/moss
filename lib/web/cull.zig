//! Where each box's subtree can put pixels, found once per layout, so a
//! paint clipped to a band skips what is wholly outside it. Until
//! 2026-12-15 every rect a scroll repainted walked every box of the
//! page (4,450 on the long fixture), so a 100-row band cost about a
//! third of a whole paint; with the ink of each subtree known, the
//! painter enters only the boxes whose ink meets the clip.
//!
//! A box's ink is in the coordinates the painter tests it in — the
//! document's, or the viewport's for a fixed box and everything in it —
//! and covers everything painted while the painter is inside the box:
//! its border box, its lines and their fragments (widened for glyphs
//! that reach past a line box), every descendant's ink, the whole range
//! a sticky box can be moved through (its containing block's content
//! box bounds it), and the reach of a translation. A subtree the painter
//! cannot bound — a fixed box inside it (painted in other coordinates),
//! a rotation, scale or skew — has an unbounded ink and is never
//! skipped.
const std = @import("std");
const layout = @import("layout.zig");
const style = @import("style.zig");
const filter = @import("filter.zig");

const Layout = layout.Layout;
const BoxId = layout.BoxId;

pub const Ink = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,

    const inf = std.math.inf(f64);
    /// Paints nothing.
    pub const empty: Ink = .{ .x0 = inf, .y0 = inf, .x1 = -inf, .y1 = -inf };
    /// Cannot be bounded: never skipped.
    pub const all: Ink = .{ .x0 = -inf, .y0 = -inf, .x1 = inf, .y1 = inf };

    fn add(r: *Ink, x0: f64, y0: f64, x1: f64, y1: f64) void {
        r.x0 = @min(r.x0, x0);
        r.y0 = @min(r.y0, y0);
        r.x1 = @max(r.x1, x1);
        r.y1 = @max(r.y1, y1);
    }

    fn join(r: *Ink, o: Ink) void {
        r.add(o.x0, o.y0, o.x1, o.y1);
    }

    pub fn isAll(r: Ink) bool {
        return r.y0 == -inf or r.y1 == inf or r.x0 == -inf or r.x1 == inf;
    }

    /// Whether it meets the rect [x0, x1) × [y0, y1).
    pub fn meets(r: Ink, x0: f64, y0: f64, x1: f64, y1: f64) bool {
        return r.x1 > x0 and r.x0 < x1 and r.y1 > y0 and r.y0 < y1;
    }
};

/// Every box's ink, by box id. Boxes the root does not reach keep an
/// unbounded ink (never skipped).
pub fn compute(a: std.mem.Allocator, l: *const Layout) error{OutOfMemory}![]Ink {
    const n = l.boxes.len;
    const ink = try a.alloc(Ink, n);
    @memset(ink, Ink.all);
    if (n == 0) return ink;
    // What of a subtree is absolutely positioned and may escape a
    // clipping box inside it (painted by a box further up).
    const loose = try a.alloc(Ink, n);
    defer a.free(loose);
    @memset(loose, Ink.all);
    // Pre-order from the root; walked backwards, every child comes
    // before its parent.
    var order: std.ArrayList(BoxId) = .empty;
    defer order.deinit(a);
    var stack: std.ArrayList(BoxId) = .empty;
    defer stack.deinit(a);
    try stack.append(a, l.root);
    while (stack.pop()) |id| {
        try order.append(a, id);
        for (l.get(id).children.items) |c| if (c < n) try stack.append(a, c);
    }
    // Each box's own fragments, wherever its lines are: an inline box's
    // geometry is only these (they sit in its block's lines), and the
    // painter enters a relatively positioned inline box from its unit's
    // layer, not through that block (until 2026-12-15 such a box had an
    // empty ink and a band skipped it: the portal's "1,000,000+
    // articles" heading went missing where a band crossed it).
    const frag = try a.alloc(Ink, n);
    defer a.free(frag);
    @memset(frag, Ink.empty);
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.dead or f.box >= n) continue;
        // A glyph can reach past its line box (a tight line-height, an
        // italic's overhang, a bullet drawn before its marker); an
        // outline is drawn outside the span.
        const st = l.get(f.box).style;
        const s = layout.glyphReach(st) + outlineReach(st);
        frag[f.box].add(f.x - s, f.y - s, f.x + f.w + s, f.y + f.h + s);
    }
    var i = order.items.len;
    while (i > 0) {
        i -= 1;
        const id = order.items[i];
        const two = own(l, id, ink, loose, frag[id]);
        ink[id] = two.ink;
        loose[id] = two.loose;
    }
    return ink;
}

const Two = struct { ink: Ink, loose: Ink };

/// How far outside a box its outline is drawn (the portal's language
/// button has one of 25 px, more than its font's size).
fn outlineReach(st: anytype) f64 {
    const w = st.outlineWidth();
    return if (w == 0) 0 else w + @max(0, st.outline_offset);
}

/// One box's ink from its own geometry and its children's inks, and
/// what of it is loose (absolutely positioned, maybe painted outside a
/// clip in it).
fn own(l: *const Layout, id: BoxId, ink: []const Ink, loose: []const Ink, frags: Ink) Two {
    const b = l.get(id);
    if (b.kind == .text) return .{ .ink = frags, .loose = Ink.empty };
    var r = Ink.empty;
    if (frags.y0 <= frags.y1) r.join(frags);
    // Its border box (an inline box's geometry is its fragments, in its
    // block's lines); a pixel of slack for rounding at the edges.
    // An outline is drawn outside it, by its width and offset.
    const o = 1 + outlineReach(b.style);
    if (b.kind != .inline_box and (b.laid_out or (b.w > 0 and b.h > 0))) r.add(b.x - o, b.y - o, b.x + b.w + o, b.y + b.h + o);
    // A multicol container's rules, in its gaps as tall as its columns:
    // columns that overflow its box sideways take theirs along. (A box
    // broken across columns has the union of its fragments as its box.)
    if (b.multicol) {
        const rw = b.style.columnRuleWidth();
        if (rw > 0) for (layout.columnRows(l, id)) |row| {
            const x1 = b.x + row.dx + @as(f64, @floatFromInt(row.count)) * (row.col_w + row.gap);
            r.add(b.x + row.dx - 1, b.y + row.dy - 1, x1 + rw + 1, b.y + row.dy + row.h + 1);
        };
    }
    var kids = Ink.empty;
    for (b.lines.items) |ln| {
        kids.add(ln.x - 1, ln.y - 1, ln.x + ln.w + 1, ln.y + ln.h + 1);
        for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
            if (fi >= l.fragments.len) break;
            const f = l.fragments.get(fi);
            if (f.dead) continue;
            // A glyph can reach past its line box (a tight line-height,
            // an italic's overhang, a bullet drawn before its marker).
            const fs: f64 = if (f.box < l.boxes.len) layout.glyphReach(l.get(f.box).style) - 2 else 16;
            const s = fs + 2 + (if (f.box < l.boxes.len) outlineReach(l.get(f.box).style) else 0);
            kids.add(f.x - s, f.y - s, f.x + f.w + s, f.y + f.h + s);
        }
    }
    var esc = Ink.empty;
    for (b.children.items) |c| {
        if (c >= ink.len) return .{ .ink = Ink.all, .loose = Ink.all };
        const cb = l.get(c);
        // A fixed descendant paints in the viewport's coordinates.
        if (cb.kind != .text and cb.style.position == .fixed) return .{ .ink = Ink.all, .loose = Ink.all };
        if (ink[c].isAll() or loose[c].isAll()) return .{ .ink = Ink.all, .loose = Ink.all };
        kids.join(ink[c]);
        esc.join(loose[c]);
        if (cb.kind != .text and cb.style.position == .absolute) esc.join(ink[c]);
    }
    // A box that clips its overflow keeps what is in it inside its box
    // (on the axes it clips), but for the absolutely positioned boxes a
    // box further up paints.
    const st = b.style;
    if (b.kind != .root and layout.clipsOverflow(b) and kids.y0 <= kids.y1) {
        const axes = layout.clipAxes(st);
        const m = if (layout.clipsAtEdge(st)) @max(0, st.overflow_clip_margin) else 0;
        if (axes[0]) {
            kids.x0 = @max(kids.x0, b.x - m - 1);
            kids.x1 = @min(kids.x1, b.x + b.w + m + 1);
        }
        if (axes[1]) {
            kids.y0 = @max(kids.y0, b.y - m - 1);
            kids.y1 = @min(kids.y1, b.y + b.h + m + 1);
        }
    }
    if (kids.x0 <= kids.x1 and kids.y0 <= kids.y1) r.join(kids);
    if (esc.x0 <= esc.x1 and esc.y0 <= esc.y1) r.join(esc);
    if (r.y1 < r.y0) return .{ .ink = r, .loose = esc };
    // A filter spreads the subtree's ink (a blur by three deviations, a
    // shadow by its offset and blur), before any transform moves it.
    if (st.filter.len > 0) {
        const fo = filter.outset(st.filter);
        r.x0 -= fo[0];
        r.y0 -= fo[1];
        r.x1 += fo[2];
        r.y1 += fo[3];
        if (esc.y0 <= esc.y1) esc = r;
    }
    // A translation moves the whole subtree; a rotation or a scale about
    // the transform origin keeps it within the circle round the origin
    // through its farthest corner (scaled), applied innermost first —
    // the portal's arrow turns as its list opens, and an unbounded ink
    // made each frame of that a whole paint (2026-12-15); a skew or a
    // matrix takes it where only the painter knows.
    const ox = b.x + resolveLP(st.transform_origin[0], b.w);
    const oy = b.y + resolveLP(st.transform_origin[1], b.h);
    var fi = st.transform_fns.len;
    while (fi > 0) {
        fi -= 1;
        // A function that only translates (an identity scale, rotation or
        // skew among them) moves the subtree by that.
        if (st.transform_fns[fi].asTranslation()) |t| {
            const dx = @abs(resolveLP(t[0], b.w));
            const dy = @abs(resolveLP(t[1], b.h));
            r.x0 -= dx;
            r.x1 += dx;
            r.y0 -= dy;
            r.y1 += dy;
            if (esc.y0 <= esc.y1) esc = r;
            continue;
        }
        switch (st.transform_fns[fi]) {
            .translate => unreachable,
            // A scale about the origin takes the rect to a rect: exactly
            // there (a pixel of slack). The circle a rotation needs was
            // 1.7 times as wide for Reddit's `scale(1.2)` backdrops, and
            // reached the fixed sidebar beside them (2026-12-17).
            .scale => |sc| {
                const xa = ox + (r.x0 - ox) * sc[0];
                const xb = ox + (r.x1 - ox) * sc[0];
                const ya = oy + (r.y0 - oy) * sc[1];
                const yb = oy + (r.y1 - oy) * sc[1];
                if (!std.math.isFinite(xa + xb + ya + yb)) return .{ .ink = Ink.all, .loose = Ink.all };
                r = .{ .x0 = @min(xa, xb) - 1, .y0 = @min(ya, yb) - 1, .x1 = @max(xa, xb) + 1, .y1 = @max(ya, yb) + 1 };
            },
            .rotate => {
                const far_x = @max(@abs(r.x0 - ox), @abs(r.x1 - ox));
                const far_y = @max(@abs(r.y0 - oy), @abs(r.y1 - oy));
                const rad = @sqrt(far_x * far_x + far_y * far_y) + 1;
                if (!std.math.isFinite(rad)) return .{ .ink = Ink.all, .loose = Ink.all };
                r = .{ .x0 = ox - rad, .y0 = oy - rad, .x1 = ox + rad, .y1 = oy + rad };
            },
            else => return .{ .ink = Ink.all, .loose = Ink.all },
        }
        if (esc.y0 <= esc.y1) esc = r;
    }
    // A sticky box is moved within its containing block's content box
    // (`layout.stickyOffset`): from where the flow put it as far as
    // that lets it go, either way.
    if (st.position == .sticky) {
        const tr = travel(l, id);
        r.y0 += tr[0];
        r.y1 += tr[1];
        if (esc.y0 <= esc.y1) esc = r;
    }
    return .{ .ink = r, .loose = esc };
}

/// How far a sticky box can be moved from where the flow put it, up
/// and down: its containing block's content box bounds it.
pub fn travel(l: *const Layout, id: BoxId) [2]f64 {
    const b = l.get(id);
    if (b.style.position != .sticky) return .{ 0, 0 };
    const parent = l.get(b.parent orelse return .{ 0, 0 });
    const outer_top = b.y - b.margin[0];
    const outer_bottom = b.y + b.h + b.margin[2];
    return .{ @min(0, parent.contentY() - outer_top), @max(0, parent.contentY() + parent.contentH() - outer_bottom) };
}

fn resolveLP(lp: style.LengthPercent, of: f64) f64 {
    return switch (lp) {
        .px => |x| x,
        .percent => |pc| of * pc / 100,
        .calc => |c| c.of(of),
    };
}

/// Whether the painter, at this scroll and canvas offset, can skip the
/// box: its ink is wholly outside the clip [x0, x1) × [y0, y1) (canvas
/// pixels).
pub fn outside(r: Ink, scroll: f64, dx: f64, x0: usize, y0: usize, x1: usize, y1: usize) bool {
    return r.y1 - scroll <= @as(f64, @floatFromInt(y0)) or r.y0 - scroll >= @as(f64, @floatFromInt(y1)) or
        r.x1 - dx <= @as(f64, @floatFromInt(x0)) or r.x0 - dx >= @as(f64, @floatFromInt(x1));
}
