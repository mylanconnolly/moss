//! What a layout answers for the page's observers (`script.Host.boxes`,
//! `observers.zig`): where each observed element's box is in the
//! viewport, what the clipping boxes between it and its observer's root
//! cut it to, and the root's own area — read from a `layout.Layout` the
//! host has already made, never laying one out.
//!
//! A page host keeps one `Cache` and passes its layout's generation:
//! within one layout the elements' boxes are found once (one pass over
//! the boxes, and over the fragments when an inline element is asked
//! about), and every later question — the next scroll step's — costs a
//! walk up from each target's box, so an update is proportional to the
//! targets, not the page. The cache's memory lives as long as the layout
//! it describes: the host gives an allocator that is reset with the
//! layout (the page domain's layout arena), and a new generation drops
//! the old entries without freeing them.
//!
//! Coordinates: the layout's boxes are in document pixels at the page's
//! zoom, a `position: fixed` subtree in the viewport's; a sticky box and
//! the content of a scrolled container move by `layout.flowOffset`'s
//! rules. Answers are in CSS pixels relative to the viewport, as
//! `getBoundingClientRect`, a container's horizontal scroll included
//! (`Box.scroll_left`, 2026-12-18). Not taken into account: transforms
//! other than the translation already in a box's place, `clip-path`.
const std = @import("std");
const dom = @import("dom.zig");
const layout = @import("layout.zig");
const observers = @import("observers.zig");
const Layout = layout.Layout;
const BoxId = layout.BoxId;
const NodeId = dom.NodeId;
pub const BoxQuery = observers.BoxQuery;
pub const BoxAnswer = observers.BoxAnswer;

pub const View = struct {
    /// The viewport's scroll, in the layout's pixels.
    scroll_y: f64 = 0,
    /// Layout pixels to a CSS pixel (the page's zoom).
    scale: f64 = 1,
    /// The viewport, in CSS pixels.
    width: f64,
    height: f64,
};

/// Ancestors followed from a target (deeper is clipped short).
const max_depth = 1024;

/// `Cache.one`'s walk up a target's ancestors (a page is one thread).
var walk_scratch: struct {
    chain: [max_depth]BoxId = undefined,
    off: [max_depth]f64 = undefined,
    off_x: [max_depth]f64 = undefined,
    fixed: [max_depth]bool = undefined,
} = .{};

pub const Cache = struct {
    layout: ?*const Layout = null,
    gen: u64 = 0,
    map: std.AutoHashMapUnmanaged(NodeId, Entry) = .empty,
    /// Passes over the boxes so far (a host's or a test's count).
    passes: u64 = 0,

    const Entry = struct {
        /// Looked for in a pass over this layout's boxes.
        looked: bool = false,
        /// The principal box: a block-level or atomic one if there is
        /// one, else the first inline piece.
        box: ?BoxId = null,
        inline_: bool = false,
        /// The union of its boxes (and an inline's fragments), document
        /// coordinates.
        have: bool = false,
        rect: [4]f64 = .{ 0, 0, 0, 0 },

        fn add(e: *Entry, r: [4]f64) void {
            if (!e.have) {
                e.rect = r;
                e.have = true;
                return;
            }
            const x0 = @min(e.rect[0], r[0]);
            const y0 = @min(e.rect[1], r[1]);
            const x1 = @max(e.rect[0] + e.rect[2], r[0] + r[2]);
            const y1 = @max(e.rect[1] + e.rect[3], r[1] + r[3]);
            e.rect = .{ x0, y0, x1 - x0, y1 - y0 };
        }
    };

    /// Answer every query from `l` (generation `gen`) as seen through
    /// `view`. Allocation failure answers "no box" for what it could not
    /// look up.
    pub fn answer(c: *Cache, a: std.mem.Allocator, l: *const Layout, gen: u64, view: View, qs: []const BoxQuery, out: []BoxAnswer) void {
        if (c.layout != l or c.gen != gen) {
            c.map = .empty;
            c.layout = l;
            c.gen = gen;
        }
        var missing = false;
        for (qs) |q| for ([2]?NodeId{ q.target, q.root }) |maybe| if (maybe) |n| {
            const e = c.map.getOrPut(a, n) catch continue;
            if (!e.found_existing) {
                e.value_ptr.* = .{};
                missing = true;
            }
        };
        if (missing) c.fill(a, l);
        for (qs, out) |q, *o| o.* = c.one(l, view, q);
    }

    /// One pass over the boxes for the entries not yet looked for.
    fn fill(c: *Cache, a: std.mem.Allocator, l: *const Layout) void {
        c.passes += 1;
        var pieces: std.AutoHashMapUnmanaged(BoxId, NodeId) = .empty;
        var bi: usize = 0;
        while (bi < l.boxes.len) {
            const run = l.boxes.slice(bi);
            for (run, 0..) |*b, k| {
                const node = b.node orelse continue;
                const e = c.map.getPtr(node) orelse continue;
                if (e.looked) continue;
                const id: BoxId = @intCast(bi + k);
                switch (b.kind) {
                    .inline_box, .text => {
                        if (e.box == null) {
                            e.box = id;
                            e.inline_ = true;
                        }
                        pieces.put(a, id, node) catch {};
                        // An inline broken by blocks holds them too.
                        if (layout.hoistedRect(l, id)) |h| e.add(h);
                    },
                    else => {
                        if (e.box == null or e.inline_) {
                            e.box = id;
                            e.inline_ = false;
                        }
                        e.add(.{ b.x, b.y, b.w, b.h });
                    },
                }
            }
            bi += run.len;
        }
        if (pieces.count() > 0) {
            var fi: usize = 0;
            while (fi < l.fragments.len) {
                const run = l.fragments.slice(fi);
                for (run) |*f| {
                    if (f.dead) continue;
                    const node = pieces.get(f.box) orelse continue;
                    c.map.getPtr(node).?.add(.{ f.x, f.y, f.w, f.h });
                }
                fi += run.len;
            }
        }
        var it = c.map.valueIterator();
        while (it.next()) |e| e.looked = true;
    }

    fn one(c: *const Cache, l: *const Layout, v: View, q: BoxQuery) BoxAnswer {
        var out: BoxAnswer = .{};
        if (q.root) |r| {
            if (c.map.get(r)) |re| if (re.box) |rb| if (re.have) {
                const b = l.get(rb);
                const area: [4]f64 = if (re.inline_) re.rect else if (layout.clipsOverflow(b)) paddingBox(b) else .{ b.x, b.y, b.w, b.h };
                out.root = toView(area, layout.flowOffset(l, rb, v.scroll_y), layout.inFixed(l, rb), v);
            };
        } else out.root = .{ 0, 0, v.width, v.height };
        const e = c.map.get(q.target) orelse return out;
        const bid = e.box orelse return out;
        if (!e.have) return out;
        out.rendered = true;
        // The box and its ancestors, then each one's offset and whether
        // it is fixed, from the top down (`flowOffset` and `inFixed` per
        // ancestor would be a walk each).
        // Kept between calls, not on the stack: a safe build fills a
        // local array declared `undefined`, and these four were 21 KB
        // filled per target — two thirds of an update over 3,300
        // targets (2026-12-20).
        const chain = &walk_scratch.chain;
        const off = &walk_scratch.off;
        const off_x = &walk_scratch.off_x;
        const fixed = &walk_scratch.fixed;
        var n: usize = 0;
        var cur: ?BoxId = bid;
        while (cur) |id| : (cur = l.get(id).parent) {
            if (n == chain.len) break;
            chain[n] = id;
            n += 1;
        }
        const moved = l.has_sticky or l.has_scrolled;
        var acc: f64 = 0;
        var acc_x: f64 = 0;
        var fx = false;
        var k = n;
        while (k > 0) {
            k -= 1;
            const b = l.get(chain[k]);
            const sticky: f64 = if (l.has_sticky and b.style.position == .sticky) layout.stickyOffset(l, chain[k], v.scroll_y) else 0;
            off[k] = if (moved) acc + sticky else 0;
            off_x[k] = if (moved) acc_x else 0;
            if (moved) acc += sticky - b.scroll_top;
            if (moved) acc_x -= b.scroll_left;
            fx = fx or (l.has_fixed and b.style.position == .fixed);
            fixed[k] = fx;
        }
        out.border = toViewX(e.rect, off_x[0], off[0], fixed[0], v);
        if (!e.inline_) {
            const b = l.get(bid);
            out.size = .{ b.w / v.scale, b.h / v.scale };
            out.content = .{ b.padding[3] / v.scale, b.padding[0] / v.scale, b.contentW() / v.scale, b.contentH() / v.scale };
        }
        // Up the containing-block chain (Intersection Observer §3.2.5):
        // an absolutely placed box is not clipped by the boxes between it
        // and its positioned containing block, a fixed one by nothing but
        // a transformed ancestor (as `layout.containingBlockFor` decides).
        const Need = enum { any, positioned, transformed };
        var need: Need = switch (l.get(bid).style.position) {
            .absolute => .positioned,
            .fixed => .transformed,
            else => .any,
        };
        out.in_root = q.root == null;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            const pb = l.get(chain[i]);
            if (pb.kind == .anon_block) continue;
            const eligible = switch (need) {
                .any => true,
                .positioned => pb.kind == .root or pb.style.position != .static or pb.style.has_transform,
                .transformed => pb.kind == .root or pb.style.has_transform,
            };
            if (!eligible) continue;
            if (q.root) |r| if (pb.node == r) {
                out.in_root = true;
                break;
            };
            if (layout.clipsOverflow(pb)) {
                const pv = toViewX(paddingBox(pb), off_x[i], off[i], fixed[i], v);
                if (out.clip) |cr| {
                    if (observers.edgeIntersect(cr, pv)) |x| out.clip = x else out.clip_empty = true;
                } else out.clip = pv;
            }
            need = switch (pb.style.position) {
                .absolute => .positioned,
                .fixed => .transformed,
                else => .any,
            };
        }
        return out;
    }
};

fn paddingBox(b: *const layout.Box) [4]f64 {
    return .{ b.x + b.border[3], b.y + b.border[0], b.w - b.border[1] - b.border[3], b.h - b.border[0] - b.border[2] };
}

fn toViewX(r: [4]f64, off_x: f64, off: f64, fixed: bool, v: View) [4]f64 {
    const t = toView(r, off, fixed, v);
    return .{ t[0] + off_x / v.scale, t[1], t[2], t[3] };
}

fn toView(r: [4]f64, off: f64, fixed: bool, v: View) [4]f64 {
    const y = r[1] + off - (if (fixed) 0 else v.scroll_y);
    return .{ r[0] / v.scale, y / v.scale, r[2] / v.scale, r[3] / v.scale };
}

// ------------------------------------------------------------------ tests

const html = @import("html.zig");
const style = @import("style.zig");

fn layoutOf(a: std.mem.Allocator, src: []const u8) !*Layout {
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = 400, .height = 300 };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    return layout.layoutDocument(a, doc, styles, fixed.fonts(), 400, 300);
}

fn byId(doc: *const dom.Document, want: []const u8) NodeId {
    var w = doc.walk(dom.document_id);
    while (w.next()) |id| if (doc.get(id).kind == .element) if (doc.getAttr(id, "id")) |v| if (std.mem.eql(u8, v, want)) return id;
    unreachable;
}

test "boxes: a fixed box ignores the scroll, a scrolled container moves and clips its content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try layoutOf(a,
        \\<body style="margin:0"><div id=bar style="position:fixed; top:0; height:20px; width:100px"></div>
        \\<div id=box style="margin-top:100px; height:50px; overflow:auto"><div style="height:80px"></div><div id=in style="height:10px"></div></div>
        \\<div id=pos style="position:relative; height:10px"><div id=abs style="position:absolute; top:0; height:5px; width:5px"></div></div>
        \\<div style="height:1000px"></div>
    );
    const doc = l.doc;
    const bar = byId(doc, "bar");
    const box = byId(doc, "box");
    const in_ = byId(doc, "in");
    var cache: Cache = .{};
    const v: View = .{ .scroll_y = 40, .width = 400, .height = 300 };
    var out: [3]BoxAnswer = undefined;
    cache.answer(a, l, 1, v, &.{ .{ .target = bar }, .{ .target = in_ }, .{ .target = in_, .root = box } }, &out);
    try std.testing.expectEqual(@as(f64, 0), out[0].border[1]);
    // `in` is 80 px into a 50 px scroller at 100: at 140 in the viewport
    // scrolled 40, cut away by the scroller's box (60..110).
    try std.testing.expectEqual(@as(f64, 140), out[1].border[1]);
    try std.testing.expectEqual(@as(f64, 60), out[1].clip.?[1]);
    try std.testing.expect(out[2].in_root and out[2].clip == null);
    try std.testing.expectEqual(@as(f64, 60), out[2].root.?[1]);
    // The scroller scrolled 40: its content moves up, its box does not.
    var bl: ?BoxId = null;
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == box) {
        bl = @intCast(i);
    };
    l.box(bl.?).scroll_top = 40;
    l.has_scrolled = true;
    cache.answer(a, l, 1, v, &.{ .{ .target = in_ }, .{ .target = in_, .root = box } }, out[0..2]);
    try std.testing.expectEqual(@as(f64, 100), out[0].border[1]);
    try std.testing.expectEqual(@as(f64, 60), out[1].root.?[1]);
    // One pass found them all, the second question asked nothing new.
    try std.testing.expectEqual(@as(u64, 1), cache.passes);
    // An absolutely placed box is not under a scroller it is not placed
    // by; under the relative box it is.
    const abs = byId(doc, "abs");
    cache.answer(a, l, 1, v, &.{ .{ .target = abs, .root = byId(doc, "pos") }, .{ .target = abs } }, out[0..2]);
    try std.testing.expect(out[0].in_root and out[1].rendered);
    try std.testing.expectEqual(@as(u64, 2), cache.passes);
}
