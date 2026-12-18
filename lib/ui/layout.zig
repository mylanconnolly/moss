//! The tree layout engine: how a declarative view — rows, columns,
//! sections, splits, scroll viewports and leaves — measures and places
//! itself, as an algorithm over a *node interface* rather than over any
//! particular tree. The mshl runtime plugs in its record tree; a test
//! plugs in a struct tree and asserts placements. Nothing here knows a
//! record key, a pixel or a font: leaves report their size for a width
//! and paint themselves when asked, through the tree.
//!
//! The same code runs the measuring pass and the painting pass, so the
//! two can never disagree: a paint pass returns exactly the size the
//! measure pass predicted.
//!
//! The `Tree` a program supplies is a type with (all `pub`):
//!   const Node = …;                          // a node handle (copyable)
//!   fn kind(t: *Tree, n: Node) Kind;
//!   fn children(t: *Tree, n: Node) []const Node;
//!   fn gap(t: *Tree, n: Node) usize;          // between siblings
//!   fn flex(t: *Tree, n: Node) usize;         // row track weight, 0 = natural width
//!   fn alignTop(t: *Tree, n: Node) bool;      // a row's children sit on its top edge, not centred
//!   fn grow(t: *Tree, n: Node) usize;         // a column child's share of spare height, 0 = natural
//!   fn alignOf(t: *Tree, n: Node) Align;      // where a child narrower than its track sits
//!   fn gridTracks(t: *Tree, n: Node, buf: *[max_tracks]usize) []const usize; // a grid's column weights
//!   fn scrollHeight(t: *Tree, n: Node) usize; // a scroll viewport's height
//!   fn scrollChild(t: *Tree, n: Node) ?Node;
//!   fn splitLeft(t: *Tree, n: Node) ?Node;    fn splitRight(t: *Tree, n: Node) ?Node;
//!   fn splitLeftWidth(t: *Tree, n: Node) usize;
//!   fn leafMeasure(t: *Tree, n: Node, avail_w: usize, avail_h: usize) Size;
//!   fn leafPaint(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize) Size;
//!   fn childPaint(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize) Size;
//!       // paint a child: clip to its allocation, then call Engine.paint
//!
//!   fn viewportPaint(t: *Tree, n: Node, child: Node, x: usize, y: usize, w: usize, h: usize) Size;
//!   fn sectionBegin(t: *Tree, x: usize, y: usize, w: usize, h: usize) void; // the panel
//!   fn sectionEnd(t: *Tree) void;
//!   fn dividerPaint(t: *Tree, x: usize, y: usize, h: usize) void;          // a split's rule
//!
//! A grid places its children into fixed column tracks (equal, or
//! weighted like a row's flex tracks), left to right then down, every
//! row as tall as its tallest cell; a child narrower than its track sits
//! at the track's start unless it asks for the centre or the end — and
//! the same `alignOf` moves a narrow child inside a row's flex track or
//! a column's width, so a dialog's buttons can sit centred or a form's
//! Apply at the right without a spacer widget. A grid that grows shares
//! the height it is offered among its rows, and offers each cell its
//! row's height (a keypad that grows with its window).
//!
//! Heights flow down as an *offer*: `avail_h` is the height a node may
//! take, 0 meaning "your natural height". A column keeps its fixed
//! children natural and splits what is left of its offer among the
//! children that `grow`; rows and splits hand their offer through; a
//! leaf that grows (a list, a chart) stretches to the offer. A window
//! sizes itself with no offer, then paints with its content height, so
//! a maximized window's table grows into the room instead of scrolling.
const std = @import("std");
const geometry = @import("geometry.zig");
const Size = geometry.Size;
const space = geometry.space;
const flow = @import("flow.zig");

pub const Kind = enum { none, row, column, section, scroll, split, grid, leaf };
/// Where a child narrower than its track sits within it.
pub const Align = enum { start, center, end };
/// A grid has at most this many column tracks.
pub const max_tracks: usize = 12;

/// A section's inner inset (clamped to half the width).
pub const section_inset: usize = space.large;
/// A split's rule: a hairline plus breathing room each side.
pub const split_gap: usize = space.medium;
/// Below this much room for the right pane, a split stacks its panes.
pub const split_min_right: usize = 160;
/// A split's left pane is never narrower than this.
pub const split_min_left: usize = 80;

pub fn Engine(comptime Tree: type) type {
    return struct {
        const Node = Tree.Node;

        pub fn measure(t: *Tree, n: Node, avail_w: usize, avail_h: usize) Size {
            return layout(t, n, 0, 0, avail_w, avail_h, false);
        }
        pub fn paint(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize) Size {
            return layout(t, n, x, y, avail_w, avail_h, true);
        }

        /// The row's two modes: with any flex child and room for the
        /// fixed ones, proportional tracks on one line; otherwise a
        /// greedy wrapping flow. Children centre vertically on their line
        /// unless the row is top-aligned (two panels of unequal height
        /// side by side read better sharing a top edge).
        fn row(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize, do_paint: bool) Size {
            const children = t.children(n);
            const g = t.gap(n);
            const top = t.alignTop(n);
            var total: usize = 0;
            var fixed: usize = g * (children.len -| 1);
            for (children) |child| {
                const weight = t.flex(child);
                total += weight;
                if (weight == 0) fixed += layout(t, child, 0, 0, avail_w, avail_h, false).w;
            }
            if (total > 0 and fixed < avail_w) {
                var before: usize = 0;
                var height: usize = 0;
                for (children) |child| {
                    const weight = t.flex(child);
                    const width = if (weight == 0) layout(t, child, 0, 0, avail_w, avail_h, false).w else flow.trackWidth(avail_w - fixed, total, before, weight);
                    height = @max(height, layout(t, child, 0, 0, width, avail_h, false).h);
                    before += weight;
                }
                before = 0;
                var xx = x;
                for (children) |child| {
                    const weight = t.flex(child);
                    const width = if (weight == 0) layout(t, child, 0, 0, avail_w, avail_h, false).w else flow.trackWidth(avail_w - fixed, total, before, weight);
                    const size = layout(t, child, 0, 0, width, avail_h, false);
                    const dx = shift(t.alignOf(child), width, size.w);
                    if (do_paint) _ = t.childPaint(child, xx + dx, if (top) y else y + (height - size.h) / 2, width - dx, avail_h);
                    xx += width + g;
                    before += weight;
                }
                return .{ .w = avail_w, .h = height };
            }
            var line = flow.Flow{ .width = avail_w, .gap = g };
            var row_h: usize = 0;
            for (children) |child| row_h = @max(row_h, layout(t, child, 0, 0, avail_w, avail_h, false).h);
            for (children) |child| {
                const sz = layout(t, child, 0, 0, avail_w, avail_h, false);
                const place = line.put(.{ .w = sz.w, .h = row_h });
                if (do_paint) _ = t.childPaint(child, x + place.x, if (top) y + place.y else y + place.y + (row_h - sz.h) / 2, place.w, avail_h);
            }
            return line.size();
        }

        /// A column stacks its children with the gap between; a section
        /// is a column inset inside a panel.
        fn column(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize, do_paint: bool, section: bool) Size {
            if (!section) {
                const e = edgeOf(t, n);
                if (e > 0) return edgeColumn(t, n, x, y, avail_w, avail_h, do_paint, e);
            }
            const children = t.children(n);
            const g = t.gap(n);
            const inset: usize = if (section) @min(section_inset, avail_w / 2) else 0;
            const width = avail_w - 2 * inset;
            // Natural heights first; the growing children share what is
            // left of the offer, proportionally, and never shrink below
            // their natural height.
            var fixed: usize = g * (children.len -| 1);
            var grow_total: usize = 0;
            const offer = avail_h -| 2 * inset;
            for (children) |child| {
                const weight = growOf(t, child, width, offer);
                if (weight == 0) fixed += layout(t, child, 0, 0, width, 0, false).h else grow_total += weight;
            }
            const spare = if (grow_total > 0 and offer > fixed) offer - fixed else 0;
            var height: usize = 0;
            var before: usize = 0;
            for (children, 0..) |child, i| {
                if (i > 0) height += g;
                const weight = growOf(t, child, width, offer);
                const share = if (weight == 0) 0 else flow.trackWidth(spare, grow_total, before, weight);
                height += layout(t, child, 0, 0, width, share, false).h;
                before += weight;
            }
            // A column that is offered more than it needs takes it: the
            // room is its own, below what it holds. So a column that
            // grows and holds nothing is a gap that takes up the slack,
            // which is how the rest of a window is kept at its bottom,
            // and a panel that grows is a panel to the bottom. A column
            // reported its natural height whatever it was offered, and
            // a window made larger had its content in a band at the top.
            const total = @max(height + 2 * inset, avail_h);
            if (do_paint) {
                if (section) t.sectionBegin(x, y, avail_w, total);
                defer if (section) t.sectionEnd();
                var yy = y + inset;
                before = 0;
                for (children, 0..) |child, i| {
                    if (i > 0) yy += g;
                    const weight = growOf(t, child, width, offer);
                    const share = if (weight == 0) 0 else flow.trackWidth(spare, grow_total, before, weight);
                    const dx = switch (t.alignOf(child)) {
                        .start => 0,
                        else => |a| shift(a, width, layout(t, child, 0, 0, width, share, false).w),
                    };
                    yy += t.childPaint(child, x + inset + dx, yy, width - dx, share).h;
                    before += weight;
                }
            }
            return .{ .w = avail_w, .h = total };
        }

        /// A column child's share of the spare height: its `grow` weight,
        /// unless, offered the column's whole offer, it takes no room at
        /// all — a hidden tab's page leaf. Such a child had its share all
        /// the same, and the page shown beside it got half the room
        /// (2026-12-17: two tabs, a 1920x902 page laid out 1920x472 and
        /// the window's lower half left black).
        fn growOf(t: *Tree, child: Node, w: usize, offer: usize) usize {
            const weight = t.grow(child);
            if (weight == 0 or offer == 0) return weight;
            return if (layout(t, child, 0, 0, w, offer, false).h == 0) 0 else weight;
        }

        /// The edge a column keeps around what does not bleed (0: none;
        /// the window's root column, laid out edge to edge because a
        /// child bleeds, keeps the window's inset here).
        fn edgeOf(t: *Tree, n: Node) usize {
            return if (comptime @hasDecl(Tree, "edgeInset")) t.edgeInset(n) else 0;
        }
        fn bleedOf(t: *Tree, n: Node) ?usize {
            return if (comptime @hasDecl(Tree, "bleed")) t.bleed(n) else null;
        }

        /// The room above child `i` of an edge column: between two
        /// children that keep the edge, the gap; between one that does
        /// and one that bleeds, the edge (a run of ordinary children is
        /// inset on every side, as a whole window's content is); between
        /// two that bleed, nothing.
        fn edgeAbove(t: *Tree, children: []const Node, i: usize, g: usize, e: usize) usize {
            const here = bleedOf(t, children[i]) != null;
            if (i == 0) return if (here) 0 else e;
            const prev = bleedOf(t, children[i - 1]) != null;
            if (here and prev) return 0;
            if (!here and !prev) return g;
            return e;
        }

        /// A column whose children keep an edge `e` on every side, but
        /// for those that bleed: they run its whole width with no gap
        /// above or below, inset by their own amount if they name one
        /// (a status line's few pixels). Growth is shared as in `column`.
        fn edgeColumn(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize, do_paint: bool, e: usize) Size {
            const children = t.children(n);
            const g = t.gap(n);
            const inner = avail_w -| 2 * e;
            var fixed: usize = 0;
            var grow_total: usize = 0;
            for (children, 0..) |child, i| {
                fixed += edgeAbove(t, children, i, g, e);
                const b = bleedOf(t, child);
                const w = if (b) |bi| avail_w -| 2 * bi else inner;
                if (b) |bi| fixed += 2 * bi;
                const weight = growOf(t, child, w, avail_h);
                if (weight == 0) fixed += layout(t, child, 0, 0, w, 0, false).h else grow_total += weight;
            }
            if (children.len > 0 and bleedOf(t, children[children.len - 1]) == null) fixed += e;
            const spare = if (grow_total > 0 and avail_h > fixed) avail_h - fixed else 0;
            var height: usize = 0;
            var before: usize = 0;
            var yy = y;
            for (children, 0..) |child, i| {
                const above = edgeAbove(t, children, i, g, e);
                height += above;
                yy += above;
                const b = bleedOf(t, child);
                const pad = b orelse 0;
                const cx = if (b != null) x + pad else x + e;
                const w = if (b) |bi| avail_w -| 2 * bi else inner;
                const weight = growOf(t, child, w, avail_h);
                const share = if (weight == 0) 0 else flow.trackWidth(spare, grow_total, before, weight);
                before += weight;
                const h = if (do_paint) blk: {
                    const dx = switch (t.alignOf(child)) {
                        .start => 0,
                        else => |a| shift(a, w, layout(t, child, 0, 0, w, share, false).w),
                    };
                    break :blk t.childPaint(child, cx + dx, yy + pad, w - dx, share).h;
                } else layout(t, child, 0, 0, w, share, false).h;
                height += h + 2 * pad;
                yy += h + 2 * pad;
            }
            if (children.len > 0 and bleedOf(t, children[children.len - 1]) == null) height += e;
            return .{ .w = avail_w, .h = @max(height, avail_h) };
        }

        /// A fixed-width left pane, a rule, and a right pane filling the
        /// rest — or, when the right pane would be too narrow, the two
        /// stacked.
        fn split(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize, do_paint: bool) Size {
            const left = t.splitLeft(n);
            const right = t.splitRight(n);
            const left_w = @min(avail_w, @max(t.splitLeftWidth(n), split_min_left));
            if (avail_w < left_w + split_gap + split_min_right) {
                const l = if (left) |v| (if (do_paint) t.childPaint(v, x, y, avail_w, 0) else layout(t, v, 0, 0, avail_w, 0, false)) else Size{};
                const r = if (right) |v| (if (do_paint) t.childPaint(v, x, y + l.h + split_gap, avail_w, 0) else layout(t, v, 0, 0, avail_w, 0, false)) else Size{};
                return .{ .w = avail_w, .h = l.h + split_gap + r.h };
            }
            const div = 1 + split_gap;
            const rw = avail_w -| (left_w + div);
            const l = if (left) |v| (if (do_paint) t.childPaint(v, x, y, left_w, avail_h) else layout(t, v, 0, 0, left_w, avail_h, false)) else Size{};
            const r = if (right) |v| (if (do_paint) t.childPaint(v, x + left_w + div, y, rw, avail_h) else layout(t, v, 0, 0, rw, avail_h, false)) else Size{};
            const h = @max(l.h, r.h);
            if (do_paint) t.dividerPaint(x + left_w + split_gap / 2, y, h);
            return .{ .w = avail_w, .h = h };
        }

        /// The x offset that aligns a child of width `w` in a track of
        /// width `track` (never negative: an overfull child stays put).
        fn shift(a: Align, track: usize, w: usize) usize {
            return switch (a) {
                .start => 0,
                .center => (track -| w) / 2,
                .end => track -| w,
            };
        }

        /// Column tracks of fixed count, filled left to right then down.
        /// Each row is as tall as its tallest cell measured at its track's
        /// width; cells centre vertically on the row unless the grid is
        /// top-aligned, and sit in their track as `alignOf` says. Weights
        /// of zero (or none) mean equal tracks.
        ///
        /// A grid is its natural height, unless it grows (`grow` on the
        /// grid itself) and is offered more: then its rows share the
        /// extra evenly and each cell is offered its row's height, so a
        /// keypad's keys that fill their cells grow with the window. A
        /// grid that does not grow is never offered height, whatever its
        /// parent is offered.
        fn grid(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize, do_paint: bool) Size {
            const children = t.children(n);
            const g = t.gap(n);
            const top = t.alignTop(n);
            var buf: [max_tracks]usize = undefined;
            const given = t.gridTracks(n, &buf);
            var weights: [max_tracks]usize = @splat(1);
            const ncols = @max(1, @min(given.len, max_tracks));
            var total: usize = 0;
            for (given[0..@min(given.len, max_tracks)], 0..) |w, i| {
                weights[i] = w;
                total += w;
            }
            if (total == 0) {
                weights = @splat(1);
                total = ncols;
            }
            const inner = avail_w -| g * (ncols - 1);
            // The natural height, and how much more each row may take.
            var natural: usize = 0;
            var nrows: usize = 0;
            var i: usize = 0;
            while (i < children.len) : (i += ncols) {
                if (i > 0) natural += g;
                natural += gridRowHeight(t, children[i..@min(i + ncols, children.len)], inner, &weights, total);
                nrows += 1;
            }
            const stretch = t.grow(n) > 0 and avail_h > natural;
            const extra = if (stretch) avail_h - natural else 0;
            if (!do_paint) return .{ .w = avail_w, .h = natural + extra };
            var height: usize = 0;
            var r: usize = 0;
            i = 0;
            while (i < children.len) : ({
                i += ncols;
                r += 1;
            }) {
                const cells = children[i..@min(i + ncols, children.len)];
                if (i > 0) height += g;
                const row_h = gridRowHeight(t, cells, inner, &weights, total) + flow.trackWidth(extra, nrows, r, 1);
                const offer: usize = if (stretch) row_h else 0;
                var before: usize = 0;
                var xx = x;
                for (cells, 0..) |child, c| {
                    const tw = flow.trackWidth(inner, total, before, weights[c]);
                    const sz = layout(t, child, 0, 0, tw, offer, false);
                    const dx = shift(t.alignOf(child), tw, sz.w);
                    _ = t.childPaint(child, xx + dx, if (top) y + height else y + height + (row_h -| sz.h) / 2, tw - dx, offer);
                    xx += tw + g;
                    before += weights[c];
                }
                height += row_h;
            }
            return .{ .w = avail_w, .h = height };
        }

        /// A grid row's natural height: its tallest cell at its track's width.
        fn gridRowHeight(t: *Tree, cells: []const Node, inner: usize, weights: *const [max_tracks]usize, total: usize) usize {
            var row_h: usize = 0;
            var before: usize = 0;
            for (cells, 0..) |child, c| {
                const tw = flow.trackWidth(inner, total, before, weights[c]);
                row_h = @max(row_h, layout(t, child, 0, 0, tw, 0, false).h);
                before += weights[c];
            }
            return row_h;
        }

        fn layout(t: *Tree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize, do_paint: bool) Size {
            return switch (t.kind(n)) {
                .none => .{},
                .row => row(t, n, x, y, avail_w, avail_h, do_paint),
                .column => column(t, n, x, y, avail_w, avail_h, do_paint, false),
                .section => column(t, n, x, y, avail_w, avail_h, do_paint, true),
                .scroll => blk: {
                    // Its own height, or the offer when that is more (a
                    // scrolling area that grows with its window).
                    const h = @max(t.scrollHeight(n), avail_h);
                    if (!do_paint) break :blk .{ .w = avail_w, .h = h };
                    const child = t.scrollChild(n) orelse break :blk .{};
                    break :blk t.viewportPaint(n, child, x, y, avail_w, h);
                },
                .split => split(t, n, x, y, avail_w, avail_h, do_paint),
                .grid => grid(t, n, x, y, avail_w, avail_h, do_paint),
                .leaf => if (do_paint) t.leafPaint(n, x, y, avail_w, avail_h) else t.leafMeasure(n, avail_w, avail_h),
            };
        }
    };
}

// ------------------------------------------------------------------ tests

const TestNode = struct {
    kind: Kind = .leaf,
    w: usize = 0,
    h: usize = 0,
    gap: usize = 0,
    flex: usize = 0,
    top: bool = false,
    grow: usize = 0,
    @"align": Align = .start,
    tracks: []const usize = &.{},
    children: []const *const TestNode = &.{},
    scroll_h: usize = 0,
    left: ?*const TestNode = null,
    right: ?*const TestNode = null,
    left_w: usize = 0,
    edge: usize = 0,
    bleed: ?usize = null,
    /// Takes no room whatever it is offered (a hidden tab's page).
    hidden: bool = false,
};
const Paint = struct { node: *const TestNode, x: usize, y: usize, w: usize };
const TestTree = struct {
    pub const Node = *const TestNode;
    paints: [32]Paint = undefined,
    /// The height each painted leaf was offered.
    offers: [32]usize = undefined,
    n: usize = 0,
    sections: [8][4]usize = undefined,
    nsections: usize = 0,
    dividers: usize = 0,
    viewports: usize = 0,
    const Eng = Engine(TestTree);
    fn kind(_: *TestTree, n: Node) Kind {
        return n.kind;
    }
    fn children(_: *TestTree, n: Node) []const Node {
        return n.children;
    }
    fn alignTop(_: *TestTree, n: Node) bool {
        return n.top;
    }
    fn grow(_: *TestTree, n: Node) usize {
        return n.grow;
    }
    fn alignOf(_: *TestTree, n: Node) Align {
        return n.@"align";
    }
    fn gridTracks(_: *TestTree, n: Node, buf: *[max_tracks]usize) []const usize {
        const count = @min(n.tracks.len, max_tracks);
        @memcpy(buf[0..count], n.tracks[0..count]);
        return buf[0..count];
    }
    fn gap(_: *TestTree, n: Node) usize {
        return n.gap;
    }
    fn edgeInset(_: *TestTree, n: Node) usize {
        return n.edge;
    }
    fn bleed(_: *TestTree, n: Node) ?usize {
        return n.bleed;
    }
    fn flex(_: *TestTree, n: Node) usize {
        return n.flex;
    }
    fn scrollHeight(_: *TestTree, n: Node) usize {
        return n.scroll_h;
    }
    fn scrollChild(_: *TestTree, n: Node) ?Node {
        return if (n.children.len > 0) n.children[0] else null;
    }
    fn splitLeft(_: *TestTree, n: Node) ?Node {
        return n.left;
    }
    fn splitRight(_: *TestTree, n: Node) ?Node {
        return n.right;
    }
    fn splitLeftWidth(_: *TestTree, n: Node) usize {
        return n.left_w;
    }
    fn leafMeasure(_: *TestTree, n: Node, avail_w: usize, avail_h: usize) Size {
        if (n.hidden) return .{};
        return .{ .w = @min(n.w, avail_w), .h = if (n.grow > 0) @max(n.h, avail_h) else n.h };
    }
    fn leafPaint(t: *TestTree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize) Size {
        t.paints[t.n] = .{ .node = n, .x = x, .y = y, .w = avail_w };
        t.offers[t.n] = avail_h;
        t.n += 1;
        if (n.hidden) return .{};
        return .{ .w = @min(n.w, avail_w), .h = if (n.grow > 0) @max(n.h, avail_h) else n.h };
    }
    fn childPaint(t: *TestTree, n: Node, x: usize, y: usize, avail_w: usize, avail_h: usize) Size {
        return Eng.paint(t, n, x, y, avail_w, avail_h);
    }
    fn viewportPaint(t: *TestTree, _: Node, child: Node, x: usize, y: usize, w: usize, h: usize) Size {
        t.viewports += 1;
        _ = Eng.paint(t, child, x, y, w, h);
        return .{ .w = w, .h = h };
    }
    fn sectionBegin(t: *TestTree, x: usize, y: usize, w: usize, h: usize) void {
        t.sections[t.nsections] = .{ x, y, w, h };
        t.nsections += 1;
    }
    fn sectionEnd(_: *TestTree) void {}
    fn dividerPaint(t: *TestTree, _: usize, _: usize, _: usize) void {
        t.dividers += 1;
    }
};
const E = Engine(TestTree);

test "a row wraps into lines of uniform height and centres children on them" {
    const a: TestNode = .{ .w = 60, .h = 20 };
    const b: TestNode = .{ .w = 50, .h = 30 };
    const c: TestNode = .{ .w = 40, .h = 10 };
    const r: TestNode = .{ .kind = .row, .gap = 10, .children = &.{ &a, &b, &c } };
    var t: TestTree = .{};
    // a+b fill line 1, c wraps; every line is as tall as the tallest child (30).
    try std.testing.expectEqual(Size{ .w = 120, .h = 70 }, E.measure(&t, &r, 120, 0));
    try std.testing.expectEqual(Size{ .w = 120, .h = 70 }, E.paint(&t, &r, 0, 100, 120, 0));
    try std.testing.expectEqual(@as(usize, 3), t.n);
    try std.testing.expectEqual(@as(usize, 105), t.paints[0].y); // a centred on the 30-tall line
    try std.testing.expectEqual(@as(usize, 70), t.paints[1].x);
    try std.testing.expectEqual(@as(usize, 150), t.paints[2].y); // c on line 2 (100 + 30 + gap 10), centred on its 30-tall line
}

test "flex children share the width left by fixed ones without drift" {
    const fixed: TestNode = .{ .w = 40, .h = 10 };
    const f1: TestNode = .{ .w = 10, .h = 12, .flex = 1 };
    const f2: TestNode = .{ .w = 10, .h = 8, .flex = 2 };
    const r: TestNode = .{ .kind = .row, .gap = 5, .children = &.{ &fixed, &f1, &f2 } };
    var t: TestTree = .{};
    try std.testing.expectEqual(Size{ .w = 200, .h = 12 }, E.measure(&t, &r, 200, 0));
    _ = E.paint(&t, &r, 0, 0, 200, 0);
    try std.testing.expectEqual(@as(usize, 40), t.paints[0].w);
    try std.testing.expectEqual(@as(usize, 150), t.paints[1].w + t.paints[2].w); // 200 - 40 - 2 gaps
    try std.testing.expect(t.paints[2].w > t.paints[1].w);
    try std.testing.expectEqual(@as(usize, 45), t.paints[1].x);
    // Too narrow for the fixed children: the row falls back to wrapping.
    try std.testing.expect(E.measure(&t, &r, 30, 0).h > 12);
}

test "columns stack with gaps and sections inset inside a panel" {
    const a: TestNode = .{ .w = 30, .h = 10 };
    const b: TestNode = .{ .w = 30, .h = 20 };
    const col: TestNode = .{ .kind = .column, .gap = 4, .children = &.{ &a, &b } };
    const sec: TestNode = .{ .kind = .section, .gap = 4, .children = &.{ &a, &b } };
    var t: TestTree = .{};
    try std.testing.expectEqual(Size{ .w = 100, .h = 34 }, E.measure(&t, &col, 100, 0));
    try std.testing.expectEqual(Size{ .w = 100, .h = 34 + 2 * section_inset }, E.measure(&t, &sec, 100, 0));
    _ = E.paint(&t, &sec, 10, 10, 100, 0);
    try std.testing.expectEqual(@as(usize, 1), t.nsections);
    try std.testing.expectEqual([4]usize{ 10, 10, 100, 34 + 2 * section_inset }, t.sections[0]);
    try std.testing.expectEqual(@as(usize, 10 + section_inset), t.paints[0].x);
    try std.testing.expectEqual(@as(usize, 10 + section_inset + 10 + 4), t.paints[1].y);
    try std.testing.expectEqual(@as(usize, 100 - 2 * section_inset), t.paints[1].w);
    // A section narrower than two insets halves the inset rather than underflowing.
    try std.testing.expectEqual(Size{ .w = 20, .h = 34 + 20 }, E.measure(&t, &sec, 20, 0));
}

test "a split stacks when the right pane would be too narrow and rules otherwise" {
    const l: TestNode = .{ .w = 500, .h = 50 };
    const r: TestNode = .{ .w = 500, .h = 80 };
    const s: TestNode = .{ .kind = .split, .left = &l, .right = &r, .left_w = 200 };
    var t: TestTree = .{};
    try std.testing.expectEqual(Size{ .w = 600, .h = 80 }, E.measure(&t, &s, 600, 0));
    _ = E.paint(&t, &s, 0, 0, 600, 0);
    try std.testing.expectEqual(@as(usize, 200), t.paints[0].w);
    try std.testing.expectEqual(@as(usize, 200 + 1 + split_gap), t.paints[1].x);
    try std.testing.expectEqual(@as(usize, 600 - 200 - 1 - split_gap), t.paints[1].w);
    try std.testing.expectEqual(@as(usize, 1), t.dividers);
    var narrow: TestTree = .{};
    try std.testing.expectEqual(Size{ .w = 300, .h = 50 + split_gap + 80 }, E.measure(&narrow, &s, 300, 0));
    _ = E.paint(&narrow, &s, 0, 0, 300, 0);
    try std.testing.expectEqual(@as(usize, 0), narrow.dividers);
    try std.testing.expectEqual(@as(usize, 50 + split_gap), narrow.paints[1].y);
}

test "a scroll node measures as its viewport and paints through the tree" {
    const tall: TestNode = .{ .w = 100, .h = 900 };
    const sc: TestNode = .{ .kind = .scroll, .scroll_h = 240, .children = &.{&tall} };
    var t: TestTree = .{};
    try std.testing.expectEqual(Size{ .w = 300, .h = 240 }, E.measure(&t, &sc, 300, 0));
    try std.testing.expectEqual(Size{ .w = 300, .h = 240 }, E.paint(&t, &sc, 0, 0, 300, 0));
    try std.testing.expectEqual(@as(usize, 1), t.viewports);
    try std.testing.expectEqual(@as(usize, 1), t.n);
}

test "measure and paint agree on a nested tree" {
    const a: TestNode = .{ .w = 80, .h = 20 };
    const b: TestNode = .{ .w = 80, .h = 20, .flex = 1 };
    const inner: TestNode = .{ .kind = .row, .gap = 8, .children = &.{ &a, &b, &a } };
    const outer: TestNode = .{ .kind = .column, .gap = 6, .children = &.{ &inner, &a, &inner } };
    var t: TestTree = .{};
    for ([_]usize{ 50, 120, 300, 1000 }) |w| {
        const m = E.measure(&t, &outer, w, 0);
        const p = E.paint(&t, &outer, 7, 9, w, 0);
        try std.testing.expectEqual(m, p);
    }
}

test "a top-aligned row keeps unequal children on one top edge" {
    const a = TestNode{ .w = 40, .h = 30 };
    const b = TestNode{ .w = 40, .h = 10, .flex = 1 };
    const r = TestNode{ .kind = .row, .top = true, .children = &.{ &a, &b } };
    var t = TestTree{};
    const size = TestTree.Eng.paint(&t, &r, 0, 100, 200, 0);
    try std.testing.expectEqual(@as(usize, 30), size.h);
    try std.testing.expectEqual(@as(usize, 100), t.paints[0].y);
    try std.testing.expectEqual(@as(usize, 100), t.paints[1].y); // not centred at 110
}

test "a column offers its spare height to the children that grow" {
    const a = TestNode{ .w = 40, .h = 30 };
    const b = TestNode{ .w = 40, .h = 50, .grow = 1 };
    const c = TestNode{ .w = 40, .h = 20 };
    const col = TestNode{ .kind = .column, .gap = 10, .children = &.{ &a, &b, &c } };
    var t = TestTree{};
    // No offer: natural heights, 30 + 10 + 50 + 10 + 20.
    try std.testing.expectEqual(@as(usize, 120), TestTree.Eng.measure(&t, &col, 200, 0).h);
    // An offer of 300: b takes what is left, 300 - (30 + 20 + 20 gaps) = 230.
    const size = TestTree.Eng.paint(&t, &col, 0, 0, 200, 300);
    try std.testing.expectEqual(@as(usize, 300), size.h);
    try std.testing.expectEqual(@as(usize, 40), t.paints[1].y);
    try std.testing.expectEqual(@as(usize, 40 + 230 + 10), t.paints[2].y);
    // An offer smaller than the natural height changes nothing.
    try std.testing.expectEqual(@as(usize, 120), TestTree.Eng.measure(&t, &col, 200, 100).h);
}

test "a column offered more than it needs takes it, so a growing empty one keeps the rest at the bottom" {
    const top = TestNode{ .w = 40, .h = 30 };
    const gap = TestNode{ .kind = .column, .grow = 1 };
    const bottom = TestNode{ .w = 40, .h = 20 };
    const col = TestNode{ .kind = .column, .gap = 10, .children = &.{ &top, &gap, &bottom } };
    var t = TestTree{};
    // No offer: the gap is nothing, 30 + 10 + 0 + 10 + 20.
    try std.testing.expectEqual(@as(usize, 70), TestTree.Eng.measure(&t, &col, 200, 0).h);
    // Offered 400: the last child sits at the bottom, 400 - 20.
    const size = TestTree.Eng.paint(&t, &col, 0, 0, 200, 400);
    try std.testing.expectEqual(@as(usize, 400), size.h);
    try std.testing.expectEqual(@as(usize, 0), t.paints[0].y);
    try std.testing.expectEqual(@as(usize, 380), t.paints[1].y);
    // A column that does not grow is offered nothing and stays as it is.
    const inner = TestNode{ .kind = .column, .children = &.{&top} };
    const outer = TestNode{ .kind = .column, .children = &.{ &inner, &bottom } };
    var u = TestTree{};
    _ = TestTree.Eng.paint(&u, &outer, 0, 0, 200, 400);
    try std.testing.expectEqual(@as(usize, 30), u.paints[1].y);
}

test "a scroll area that grows takes the height it is offered" {
    const tall: TestNode = .{ .w = 100, .h = 900 };
    const sc: TestNode = .{ .kind = .scroll, .scroll_h = 150, .grow = 1, .children = &.{&tall} };
    const foot = TestNode{ .w = 40, .h = 20 };
    const col = TestNode{ .kind = .column, .children = &.{ &sc, &foot } };
    var t = TestTree{};
    try std.testing.expectEqual(@as(usize, 170), TestTree.Eng.measure(&t, &col, 300, 0).h);
    try std.testing.expectEqual(@as(usize, 500), TestTree.Eng.paint(&t, &col, 0, 0, 300, 500).h);
}

test "a grid fills equal tracks left to right then down, each row as tall as its tallest cell" {
    const a = TestNode{ .w = 30, .h = 20 };
    const b = TestNode{ .w = 30, .h = 40 };
    const grid = TestNode{ .kind = .grid, .gap = 10, .tracks = &.{ 0, 0, 0 }, .children = &.{ &a, &b, &a, &a, &b } };
    var t = TestTree{};
    // Two rows: 40 (b's) + gap + 40 (b's).
    try std.testing.expectEqual(Size{ .w = 320, .h = 90 }, E.measure(&t, &grid, 320, 0));
    try std.testing.expectEqual(Size{ .w = 320, .h = 90 }, E.paint(&t, &grid, 0, 0, 320, 0));
    try std.testing.expectEqual(@as(usize, 5), t.n);
    try std.testing.expectEqual(@as(usize, 0), t.paints[0].x);
    try std.testing.expectEqual(@as(usize, 100), t.paints[0].w); // (320 - 2 gaps) / 3
    try std.testing.expectEqual(@as(usize, 110), t.paints[1].x);
    try std.testing.expectEqual(@as(usize, 220), t.paints[2].x);
    try std.testing.expectEqual(@as(usize, 10), t.paints[0].y); // a centred on the 40-tall row
    try std.testing.expectEqual(@as(usize, 0), t.paints[1].y);
    try std.testing.expectEqual(@as(usize, 50), t.paints[4].y); // row 2 starts at 40 + gap
    try std.testing.expectEqual(@as(usize, 110), t.paints[4].x); // second track
}

test "a grid's weighted tracks share the width like a row's flex, and cells align in them" {
    const wide = TestNode{ .w = 500, .h = 10 };
    const narrow_c = TestNode{ .w = 20, .h = 10, .@"align" = .center };
    const narrow_e = TestNode{ .w = 20, .h = 10, .@"align" = .end };
    const grid = TestNode{ .kind = .grid, .tracks = &.{ 1, 3 }, .children = &.{ &narrow_c, &wide, &narrow_e, &wide } };
    var t = TestTree{};
    _ = E.paint(&t, &grid, 0, 0, 400, 0);
    try std.testing.expectEqual(@as(usize, 100), t.paints[1].x); // the 1:3 split
    try std.testing.expectEqual(@as(usize, 300), t.paints[1].w);
    try std.testing.expectEqual(@as(usize, 40), t.paints[0].x); // (100 - 20) / 2
    try std.testing.expectEqual(@as(usize, 60), t.paints[0].w); // the room left after the shift
    try std.testing.expectEqual(@as(usize, 80), t.paints[2].x); // 100 - 20
    // No tracks given: one column.
    const one = TestNode{ .kind = .grid, .children = &.{ &wide, &wide } };
    try std.testing.expectEqual(Size{ .w = 400, .h = 20 }, E.measure(&t, &one, 400, 0));
}

test "alignment moves a narrow child inside a row's flex track and a column's width" {
    const btn = TestNode{ .w = 40, .h = 10, .@"align" = .end };
    const fill = TestNode{ .w = 10, .h = 10, .flex = 1, .@"align" = .center };
    const label = TestNode{ .w = 50, .h = 10 };
    const r = TestNode{ .kind = .row, .children = &.{ &label, &fill } };
    var t = TestTree{};
    _ = E.paint(&t, &r, 0, 0, 200, 0);
    try std.testing.expectEqual(@as(usize, 50 + (150 - 10) / 2), t.paints[1].x); // centred in its 150 track
    const col = TestNode{ .kind = .column, .children = &.{ &label, &btn } };
    var t2 = TestTree{};
    _ = E.paint(&t2, &col, 0, 0, 200, 0);
    try std.testing.expectEqual(@as(usize, 0), t2.paints[0].x);
    try std.testing.expectEqual(@as(usize, 160), t2.paints[1].x); // 200 - 40
    try std.testing.expectEqual(@as(usize, 40), t2.paints[1].w);
    // An overfull child stays at the start rather than underflowing.
    const huge = TestNode{ .w = 900, .h = 10, .@"align" = .end };
    const col2 = TestNode{ .kind = .column, .children = &.{&huge} };
    var t3 = TestTree{};
    _ = E.paint(&t3, &col2, 0, 0, 200, 0);
    try std.testing.expectEqual(@as(usize, 0), t3.paints[0].x);
}

test "measure and paint agree on a grid inside a column" {
    const a = TestNode{ .w = 80, .h = 20 };
    const b = TestNode{ .w = 80, .h = 32, .@"align" = .center };
    const grid = TestNode{ .kind = .grid, .gap = 8, .tracks = &.{ 2, 1 }, .children = &.{ &a, &b, &a } };
    const outer = TestNode{ .kind = .column, .gap = 6, .children = &.{ &a, &grid, &a } };
    var t = TestTree{};
    for ([_]usize{ 50, 120, 300, 1000 }) |w| {
        const m = E.measure(&t, &outer, w, 0);
        const p = E.paint(&t, &outer, 7, 9, w, 0);
        try std.testing.expectEqual(m, p);
    }
}

test "a grid that grows shares the extra height among its rows and offers each cell its row's height" {
    const key = TestNode{ .w = 30, .h = 20, .grow = 1 }; // a key that fills its cell
    const label = TestNode{ .w = 30, .h = 20 }; // a cell that keeps its own height
    const cells = [_]*const TestNode{ &key, &key, &label, &key };
    const grows = TestNode{ .kind = .grid, .gap = 10, .grow = 1, .tracks = &.{ 0, 0 }, .children = &cells };
    var t = TestTree{};
    // Natural: two 20-tall rows and a gap.
    try std.testing.expectEqual(Size{ .w = 200, .h = 50 }, E.measure(&t, &grows, 200, 0));
    // Offered 110: 60 more, 30 to each row, so rows of 50 and the second at 60.
    try std.testing.expectEqual(Size{ .w = 200, .h = 110 }, E.measure(&t, &grows, 200, 110));
    try std.testing.expectEqual(Size{ .w = 200, .h = 110 }, E.paint(&t, &grows, 0, 0, 200, 110));
    try std.testing.expectEqual(@as(usize, 0), t.paints[0].y);
    try std.testing.expectEqual(@as(usize, 60 + 15), t.paints[2].y); // the label, centred on its 50-tall row
    try std.testing.expectEqual(@as(usize, 60), t.paints[3].y); // the key fills it from the top
    // In a column that offers its spare height to the grid, the same.
    const foot = TestNode{ .w = 40, .h = 20 };
    const col = TestNode{ .kind = .column, .children = &.{ &grows, &foot } };
    var u = TestTree{};
    _ = E.paint(&u, &col, 0, 0, 200, 130);
    try std.testing.expectEqual(@as(usize, 110), u.paints[4].y); // the foot, below a 110-tall grid
    // A grid that does not grow keeps its natural height, whatever it is offered.
    const fixed = TestNode{ .kind = .grid, .gap = 10, .tracks = &.{ 0, 0 }, .children = &cells };
    var v = TestTree{};
    try std.testing.expectEqual(Size{ .w = 200, .h = 50 }, E.paint(&v, &fixed, 0, 0, 200, 110));
    try std.testing.expectEqual(@as(usize, 30), v.paints[3].y);
}

test "an edge column insets its ordinary children and lets the bleeding ones run its width" {
    // A find bar, a page that bleeds and grows, a status line that bleeds
    // with a 4-pixel inset of its own: the window's root, laid out edge
    // to edge with the window's inset (24) kept around the find bar.
    const find = TestNode{ .w = 500, .h = 30 };
    const page = TestNode{ .w = 600, .h = 100, .grow = 1, .bleed = 0 };
    const status = TestNode{ .w = 600, .h = 16, .bleed = 4 };
    const root = TestNode{ .kind = .column, .gap = 8, .edge = 24, .children = &.{ &find, &page, &status } };
    var t = TestTree{};
    // Natural: 24 + 30 + 24 (the find bar's run, edged), the page, the
    // status line and its 4 above and below.
    try std.testing.expectEqual(Size{ .w = 600, .h = 24 + 30 + 24 + 100 + 4 + 16 + 4 }, E.measure(&t, &root, 600, 0));
    _ = E.paint(&t, &root, 0, 50, 600, 400);
    try std.testing.expectEqual(Paint{ .node = &find, .x = 24, .y = 74, .w = 552 }, t.paints[0]);
    // The page: the whole width, under the find bar's edge, and what is
    // left of 400 after the others (400 - 78 - 24 = 298).
    try std.testing.expectEqual(Paint{ .node = &page, .x = 0, .y = 128, .w = 600 }, t.paints[1]);
    try std.testing.expectEqual(Paint{ .node = &status, .x = 4, .y = 128 + 298 + 4, .w = 592 }, t.paints[2]);
    // Nothing ordinary first: the page alone at the top, flush.
    const flush = TestNode{ .kind = .column, .gap = 8, .edge = 24, .children = &.{ &page, &status } };
    var u = TestTree{};
    _ = E.paint(&u, &flush, 0, 0, 600, 0);
    try std.testing.expectEqual(@as(usize, 0), u.paints[0].y);
    try std.testing.expectEqual(@as(usize, 104), u.paints[1].y);
    // Without an edge a column is as it always was, `bleed` or not.
    const plain = TestNode{ .kind = .column, .gap = 8, .children = &.{ &find, &status } };
    var v = TestTree{};
    _ = E.paint(&v, &plain, 0, 0, 600, 0);
    try std.testing.expectEqual(Paint{ .node = &status, .x = 0, .y = 38, .w = 600 }, v.paints[1]);
}

test "a growing child that takes no room has no share: a hidden tab's page leaves the shown one the whole column" {
    // The browser's pages: one gap-less column of page leaves, each
    // growing, every one but the shown tab's hidden; above it the tab
    // strip, below it the status line (the window's root column).
    const strip = TestNode{ .w = 600, .h = 39 };
    const shown = TestNode{ .w = 600, .h = 472, .grow = 1 };
    const hidden = TestNode{ .w = 600, .h = 472, .grow = 1, .hidden = true };
    const pages = TestNode{ .kind = .column, .grow = 1, .bleed = 0, .children = &.{ &hidden, &shown } };
    const status = TestNode{ .w = 600, .h = 20, .bleed = 4 };
    const root = TestNode{ .kind = .column, .gap = 8, .edge = 24, .children = &.{ &strip, &pages, &status } };
    var t = TestTree{};
    _ = E.paint(&t, &root, 0, 0, 600, 1100);
    // strip at 24 (39 tall), its edge of 24 below, the pages column, the
    // status line with its 4 above and below: 1100 - (24+39+24) - 28.
    const room: usize = 1100 - (24 + 39 + 24) - (4 + 20 + 4);
    try std.testing.expectEqual(@as(usize, 0), t.offers[1]); // the hidden page: offered nothing
    try std.testing.expectEqual(&shown, t.paints[2].node);
    try std.testing.expectEqual(room, t.offers[2]);
    try std.testing.expectEqual(@as(usize, 24 + 39 + 24), t.paints[2].y);
    try std.testing.expectEqual(@as(usize, 24 + 39 + 24 + room + 4), t.paints[3].y);
    // The other tab shown: the same room, whichever leaf it is.
    const shown2 = TestNode{ .w = 600, .h = 472, .grow = 1 };
    const hidden2 = TestNode{ .w = 600, .h = 472, .grow = 1, .hidden = true };
    const pages2 = TestNode{ .kind = .column, .grow = 1, .bleed = 0, .children = &.{ &shown2, &hidden2 } };
    const root2 = TestNode{ .kind = .column, .gap = 8, .edge = 24, .children = &.{ &strip, &pages2, &status } };
    var u = TestTree{};
    _ = E.paint(&u, &root2, 0, 0, 600, 1100);
    try std.testing.expectEqual(room, u.offers[1]);
    try std.testing.expectEqual(@as(usize, 0), u.offers[2]);
    // Measure and paint agree.
    try std.testing.expectEqual(Size{ .w = 600, .h = 1100 }, E.measure(&u, &root2, 600, 1100));
}
