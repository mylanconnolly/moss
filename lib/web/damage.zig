//! What changed on the screen between two layouts of one document whose
//! tree did not change — a frame of a transition or an animation, a
//! restyle for `:hover` or `:active` — so the host paints only that
//! (with `scroll.paintRects`) or nothing, instead of the viewport whole.
//!
//! Before laying out again the host takes a `Snapshot` of the layout it
//! has (each box's place, sizes and a hash of what of its computed style
//! paints, each fragment's place and text, each box's ink); after, it
//! asks `between` for the rects in document coordinates where pixels may
//! differ. Two layouts are compared box by box and fragment by fragment
//! by index: the same document laid out twice makes its boxes and
//! fragments in the same order, and when the counts or a box's node
//! differ, the answer is "whole" — but for a text run whose node was
//! replaced in its place (a script's `textContent`: a timer's counter),
//! whose text its box and fragments hold: it adds where it painted and
//! where it paints now (since 2026-12-20). A box that changed adds where it
//! painted and where it paints now (its ink, `cull`, which holds its
//! subtree); one that only grew or shrank in height, with nothing on it
//! that depends on its height (a background picture or gradient, rounded
//! bottom corners, a transform, a clip path), adds only the rows between
//! its old and new bottom edge and its bottom border — the portal's
//! language list opening is a box whose max-height grows each frame, and
//! its rows above the moving edge never change. A moved fragment adds
//! its old and new rects, widened by a font size (a glyph stands past
//! its line box).
//!
//! What this does not see, so a host must not use it for: a change of
//! the document that paints without any box saying so (attributes, a
//! picture that arrived, a field's value). The host paints whole then.
const std = @import("std");
const sorted = @import("sorted.zig");
const layout = @import("layout.zig");
const style = @import("style.zig");
const cull = @import("cull.zig");
const dom = @import("dom.zig");

const Layout = layout.Layout;
const Computed = style.Computed;

/// A box as a snapshot holds it: what `between` reads as values (its
/// vertical extent, its ink, what its bottom edge reaches), and the rest
/// of what decides whether it changed as one hash (`rest`: its node's
/// place across, its width, offsets, scroll, edges, text and marker, and
/// what of its style paints). Until 2026-12-20 the rest was held field by
/// field, 232 bytes a box, and two snapshots of a streamed page's 57,000
/// boxes were 16 MB of its 128 MB layout region; now 80 (and a
/// fragment 48, from 72).
pub const BoxGeom = struct {
    node: u32,
    kind: u8,
    /// The box's height alone may change what it paints (see `strip`).
    height_paints: bool,
    y: f64,
    h: f64,
    bottom_reach: f64,
    /// The glyph reach less its rounding (`layout.glyphReach`).
    font_size: f64,
    rest: u64,
    ink: cull.Ink,
};

/// A fragment as a snapshot holds it: its place, and its baseline and
/// text as one hash.
pub const FragGeom = struct {
    box: u32,
    dead: bool,
    kind: u8,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    rest: u64,
};

comptime {
    std.debug.assert(@sizeOf(BoxGeom) <= 80 and @sizeOf(FragGeom) <= 48);
}

pub const Snapshot = struct {
    boxes: []BoxGeom,
    frags: []FragGeom,

    pub fn deinit(s: Snapshot, a: std.mem.Allocator) void {
        a.free(s.boxes);
        a.free(s.frags);
    }

    pub fn bytes(s: Snapshot) usize {
        return s.boxes.len * @sizeOf(BoxGeom) + s.frags.len * @sizeOf(FragGeom);
    }
};

/// The geometry of `l`, with each box's ink (`ink`, one per box, as
/// `cull.compute` makes them), into `a`.
pub fn snapshot(a: std.mem.Allocator, l: *const Layout, ink: []const cull.Ink) error{OutOfMemory}!Snapshot {
    const boxes = try a.alloc(BoxGeom, l.boxes.len);
    errdefer a.free(boxes);
    const frags = try a.alloc(FragGeom, l.fragments.len);
    var hashes: HashCache = .{};
    for (boxes, 0..) |*g, i| g.* = geomOf(l, @intCast(i), if (i < ink.len) ink[i] else cull.Ink.all, &hashes);
    for (frags, 0..) |*g, i| g.* = fragOf(l.fragments.get(i));
    return .{ .boxes = boxes, .frags = frags };
}

/// Where pixels may differ between the layout the snapshot was taken of
/// and `l` (with `ink` its boxes' inks), as rects in document
/// coordinates, into `out`; null when that cannot be said (the layouts
/// do not pair up, a changed box paints everywhere, more rects than
/// `out` holds after joining): paint whole. With `keep`, the snapshot
/// becomes `l`'s as it is compared (a frame's snapshot is the next
/// frame's, without hashing every box's style twice) — when the answer
/// is null it is half one and half the other: drop it.
pub fn between(old: Snapshot, l: *const Layout, ink: []const cull.Ink, out: *Rects, keep: bool, where: At) ?[]const Rect {
    out.n = 0;
    if (where.under) |u| u.n = 0;
    const at: Place = .{ .l = l, .w = where };
    if (old.boxes.len != l.boxes.len or old.frags.len != l.fragments.len) {
        if (trace) |t| t(@intCast(l.boxes.len), 9, .{ .x0 = @floatFromInt(old.boxes.len), .y0 = @floatFromInt(old.frags.len), .x1 = @floatFromInt(l.boxes.len), .y1 = @floatFromInt(l.fragments.len) });
        return null;
    }
    var hashes: HashCache = .{};
    for (old.boxes, 0..) |*slot, i| {
        const o = slot.*;
        const n = geomOf(l, @intCast(i), if (i < ink.len) ink[i] else cull.Ink.all, &hashes);
        if (keep) slot.* = n;
        if (o.kind != n.kind) return null;
        if (o.node != n.node) {
            // A text run whose node was replaced (a script's
            // `textContent`: a timer's counter, a clock) at the same place
            // in the tree: its text is in its box and its fragments, which
            // are compared — where it painted and where it paints now. Any
            // other element replaced may paint what no box says (a
            // picture's source): whole.
            if (n.kind != @intFromEnum(layout.Kind.text)) return null;
            if (o.ink.isAll() or n.ink.isAll()) return null;
            if (trace) |t| t(@intCast(i), 3, .{ .x0 = @min(o.ink.x0, n.ink.x0), .y0 = @min(o.ink.y0, n.ink.y0), .x1 = @max(o.ink.x1, n.ink.x1), .y1 = @max(o.ink.y1, n.ink.y1) });
            if (!at.addInk(out, @intCast(i), o.ink) or !at.addInk(out, @intCast(i), n.ink)) return null;
            continue;
        }
        if (sameBox(o, n)) continue;
        if (strip(o, n)) |r| {
            if (trace) |t| t(@intCast(i), 0, r);
            if (!at.add(out, @intCast(i), r)) return null;
            continue;
        }
        if (o.ink.isAll() or n.ink.isAll()) {
            if (trace) |t| t(@intCast(i), 7, .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 });
            return null;
        }
        if (trace) |t| t(@intCast(i), 1, .{ .x0 = @min(o.ink.x0, n.ink.x0), .y0 = @min(o.ink.y0, n.ink.y0), .x1 = @max(o.ink.x1, n.ink.x1), .y1 = @max(o.ink.y1, n.ink.y1) });
        if (!at.addInk(out, @intCast(i), o.ink) or !at.addInk(out, @intCast(i), n.ink)) return null;
    }
    for (old.frags, 0..) |*slot, i| {
        const o = slot.*;
        const n = fragOf(l.fragments.get(i));
        if (keep) slot.* = n;
        if (std.meta.eql(o, n)) continue;
        if (o.box != n.box) return null;
        const s = (if (n.box < old.boxes.len) old.boxes[n.box].font_size else 16) + 2;
        if (!o.dead and !at.add(out, n.box, .{ .x0 = o.x - s, .y0 = o.y - s, .x1 = o.x + o.w + s, .y1 = o.y + o.h + s })) return null;
        if (!n.dead and !at.add(out, n.box, .{ .x0 = n.x - s, .y0 = n.y - s, .x1 = n.x + n.w + s, .y1 = n.y + n.h + s })) return null;
    }
    return out.items[0..out.n];
}

/// Where the layouts are painted, and what a host keeps apart: `under`
/// (when given) gets the rects of every change but those inside the
/// `held` boxes' subtrees — what is under a scroll's pinned layers is
/// painted without them, so what changes in them does not change it.
pub const At = struct {
    scroll_y: f64 = 0,
    held: []const layout.BoxId = &.{},
    under: ?*Rects = null,
};

/// Where a box's rect paints in document coordinates. A box's ink and
/// its fragments are in the coordinates the painter tests them in: a box
/// in a fixed subtree in the viewport's (its rows are the document's
/// `scroll_y` further down), and one inside a sticky box where the flow
/// put it (it paints anywhere that box can be moved to: `cull.travel`).
/// Until 2026-12-20 the rect was taken as it was, so a colour changing
/// in a fixed toolbar or a stuck sidebar was painted where the box would
/// be unscrolled and unstuck — off the screen, the frame left as it was.
const Place = struct {
    l: *const Layout,
    w: At,

    fn of(p: Place, id: u32, r_in: Rect) Rect {
        var r = r_in;
        if (id >= p.l.boxes.len) return r;
        if (layout.inFixed(p.l, id)) {
            r.y0 += p.w.scroll_y;
            r.y1 += p.w.scroll_y;
        }
        var up: ?layout.BoxId = id;
        while (up) |u| : (up = p.l.get(u).parent) {
            if (p.l.get(u).style.position != .sticky) continue;
            const tr = cull.travel(p.l, u);
            r.y0 += tr[0];
            r.y1 += tr[1];
        }
        return r;
    }
    fn add(p: Place, out: *Rects, id: u32, r: Rect) bool {
        const placed = p.of(id, r);
        if (p.w.under) |u| if (!p.inHeld(id)) {
            _ = u.add(placed);
        };
        return out.add(placed);
    }
    fn addInk(p: Place, out: *Rects, id: u32, r: cull.Ink) bool {
        if (r.x1 <= r.x0 or r.y1 <= r.y0) return true; // paints nothing
        return p.add(out, id, .{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 });
    }
    /// Whether the box is one of `held` or inside one.
    fn inHeld(p: Place, id: u32) bool {
        if (p.w.held.len == 0 or id >= p.l.boxes.len) return false;
        var up: ?layout.BoxId = id;
        while (up) |u| : (up = p.l.get(u).parent) {
            for (p.w.held) |hb| if (hb == u) return true;
        }
        return false;
    }
};

fn sameBox(o: BoxGeom, n: BoxGeom) bool {
    var a = o;
    var b = n;
    // The inks follow from the rest.
    a.ink = cull.Ink.empty;
    b.ink = cull.Ink.empty;
    return std.meta.eql(a, b);
}

/// A box that only changed height, with nothing on it that depends on
/// its height: the rows between its old and new bottom edges, with its
/// bottom border and outline, across its ink's width.
fn strip(o: BoxGeom, n: BoxGeom) ?Rect {
    if (o.height_paints or n.height_paints) return null;
    var a = o;
    var b = n;
    a.h = 0;
    b.h = 0;
    a.ink = cull.Ink.empty;
    b.ink = cull.Ink.empty;
    if (!std.meta.eql(a, b)) return null;
    const top = @min(o.y + o.h, n.y + n.h) - n.bottom_reach - 1;
    const bottom = @max(o.y + o.h, n.y + n.h) + n.bottom_reach + 1;
    // A box whose subtree reaches anywhere (a fixed or turned box in
    // it: the root, often) still paints its own edge in these rows; what
    // moved inside it is each box's own business. Across everything.
    if (o.ink.isAll() or n.ink.isAll()) return .{ .x0 = -1e9, .y0 = top, .x1 = 1e9, .y1 = bottom };
    return .{ .x0 = @min(o.ink.x0, n.ink.x0), .y0 = top, .x1 = @max(o.ink.x1, n.ink.x1), .y1 = bottom };
}

pub const Rect = struct { x0: f64, y0: f64, x1: f64, y1: f64 };

/// A tool's look at what `between` adds and why (0: a strip, 1: a
/// changed box's old and new inks, 2: a moved fragment, 3: a text run
/// whose node was replaced; 7 and 9: why the answer is whole).
pub var trace: ?*const fn (id: u32, why: u8, r: Rect) void = null;

/// A few rects, joined when one is full.
pub const Rects = struct {
    items: [max]Rect = undefined,
    n: usize = 0,
    pub const max = 16;

    fn addInk(rs: *Rects, r: cull.Ink) bool {
        if (r.x1 <= r.x0 or r.y1 <= r.y0) return true; // paints nothing
        return rs.add(.{ .x0 = r.x0, .y0 = r.y0, .x1 = r.x1, .y1 = r.y1 });
    }

    pub fn add(rs: *Rects, r: Rect) bool {
        if (r.x1 <= r.x0 or r.y1 <= r.y0) return true;
        // Inside or overlapping one already there: the hull.
        for (rs.items[0..rs.n]) |*e| if (r.x0 <= e.x1 and e.x0 <= r.x1 and r.y0 <= e.y1 and e.y0 <= r.y1) {
            e.* = hull(e.*, r);
            return true;
        };
        if (rs.n == max) {
            // Full: the two nearest in y become one.
            sorted.stable(Rect, rs.items[0..rs.n], {}, byTop);
            var best: usize = 0;
            var gap: f64 = std.math.inf(f64);
            for (0..rs.n - 1) |i| {
                const g = rs.items[i + 1].y0 - rs.items[i].y1;
                if (g < gap) {
                    gap = g;
                    best = i;
                }
            }
            rs.items[best] = hull(rs.items[best], rs.items[best + 1]);
            std.mem.copyForwards(Rect, rs.items[best + 1 .. rs.n - 1], rs.items[best + 2 .. rs.n]);
            rs.n -= 1;
        }
        rs.items[rs.n] = r;
        rs.n += 1;
        return true;
    }

    fn byTop(_: void, a: Rect, b: Rect) bool {
        return a.y0 < b.y0;
    }
};

fn hull(a: Rect, b: Rect) Rect {
    return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
}

fn fragOf(f: *const layout.Fragment) FragGeom {
    var h = std.hash.Wyhash.init(0);
    hashF(&h, f.baseline);
    h.update(std.mem.asBytes(&f.text.len));
    h.update(f.text);
    return .{ .box = f.box, .dead = f.dead, .kind = @intFromEnum(f.kind), .x = f.x, .y = f.y, .w = f.w, .h = f.h, .rest = h.final() };
}

/// A float's value in a hash: equal values hash equal (0 and -0 are one).
fn hashF(h: *std.hash.Wyhash, v: f64) void {
    const x: f64 = if (v == 0) 0 else v;
    h.update(std.mem.asBytes(&x));
}

fn geomOf(l: *const Layout, id: layout.BoxId, ink: cull.Ink, hashes: *HashCache) BoxGeom {
    const b = l.get(id);
    const st = b.style;
    const radius_bottom = st.border_radius[2] != .px or st.border_radius[2].px != 0 or st.border_radius[3] != .px or st.border_radius[3].px != 0;
    var h = std.hash.Wyhash.init(0x6765_6f6d);
    inline for (.{ b.x, b.w, b.rel_dx, b.rel_dy, b.scroll_top, b.scroll_left }) |v| hashF(&h, v);
    for (b.border) |v| hashF(&h, v);
    for (b.padding) |v| hashF(&h, v);
    inline for (.{ b.text, b.marker_text }) |t| {
        h.update(std.mem.asBytes(&t.len));
        h.update(t);
    }
    const ph = hashes.of(st);
    h.update(std.mem.asBytes(&ph));
    return .{
        .node = b.node orelse std.math.maxInt(u32),
        .kind = @intFromEnum(b.kind),
        .y = b.y,
        .h = b.h,
        .rest = h.final(),
        .height_paints = st.background_image != .none or st.mask_image != .none or radius_bottom or st.has_transform or st.clip_path != .none or b.kind == .text,
        .bottom_reach = b.border[2] + st.outlineWidth() + @abs(st.outline_offset),
        .font_size = layout.glyphReach(st) - 2,
        .ink = ink,
    };
}

/// What of a computed style can change pixels when the box's geometry
/// has not: everything but the properties that act only through the
/// geometry (sizes, margins, offsets, flex and grid placement — their
/// effect is the box's place, compared on its own), the transitions'
/// and animations' own settings, and the custom properties (they act
/// only through what they computed into). Hashed through the values,
/// slices included: two cascades make equal styles at new addresses.
const geometry_only = [_][]const u8{
    "width",                 "height",              "min_width",          "min_height",
    "max_width",             "max_height",          "margin",             "inset",
    "flex_grow",             "flex_shrink",         "flex_basis",         "order",
    "align_self",            "justify_self",        "grid_place",         "transition_property",
    "transition_none",       "transition_duration", "transition_delay",   "transition_timing",
    "animation_name",        "animation_duration",  "animation_delay",    "animation_timing",
    "animation_iterations",  "animation_direction", "animation_fill",     "animation_paused",
    "customs",
};

fn isGeometryOnly(comptime name: []const u8) bool {
    @setEvalBranchQuota(100_000);
    for (geometry_only) |g| if (std.mem.eql(u8, g, name)) return true;
    return false;
}

/// A layout's boxes share computed styles (equal ones are one, per
/// cascade): each is hashed once.
const HashCache = struct {
    keys: [1024]usize = @splat(0),
    vals: [1024]u64 = undefined,

    fn of(c: *HashCache, st: *const Computed) u64 {
        const k = @intFromPtr(st);
        const slot = (k >> 4) % c.keys.len;
        if (c.keys[slot] == k) return c.vals[slot];
        const h = paintHash(st);
        c.keys[slot] = k;
        c.vals[slot] = h;
        return h;
    }
};

pub fn paintHash(st: *const Computed) u64 {
    var h = std.hash.Wyhash.init(0x6461_6d61);
    inline for (std.meta.fields(Computed)) |f| {
        if (comptime !isGeometryOnly(f.name)) deepHash(&h, @field(st.*, f.name));
    }
    return h.final();
}

fn deepHash(h: *std.hash.Wyhash, v: anytype) void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => h.update(std.mem.asBytes(&v)),
        .optional => if (v) |x| {
            h.update(&.{1});
            deepHash(h, x);
        } else h.update(&.{0}),
        .array => for (v) |x| deepHash(h, x),
        .@"struct" => |s| inline for (s.fields) |f| deepHash(h, @field(v, f.name)),
        .@"union" => |u| {
            if (u.tag_type) |_| {
                h.update(std.mem.asBytes(&@intFromEnum(std.meta.activeTag(v))));
                switch (v) {
                    inline else => |payload| deepHash(h, payload),
                }
            } else h.update(std.mem.asBytes(&v));
        },
        .pointer => |p| switch (p.size) {
            .slice => {
                h.update(std.mem.asBytes(&v.len));
                if (p.child == u8) h.update(v) else for (v) |x| deepHash(h, x);
            },
            // A pointer to one: the thing it points at (none of a
            // style's own point back into it).
            .one => deepHash(h, v.*),
            else => h.update(std.mem.asBytes(&@intFromPtr(v))),
        },
        .void => {},
        else => h.update(std.mem.asBytes(&v)),
    }
}

// ------------------------------------------------------------------ tests

const html = @import("html.zig");

const Laid = struct { l: *Layout, ink: []cull.Ink };

fn layOut(a: std.mem.Allocator, src: []const u8, w: f64, h: f64) !Laid {
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = w, .height = h };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const st = try a.create(style.Styles);
    st.* = try style.compute(a, doc, sheets, env);
    const fx = try a.create(layout.FixedFonts);
    fx.* = .{};
    const l = try layout.layoutDocument(a, doc, st, fx.fonts(), w, h);
    return .{ .l = l, .ink = try cull.compute(a, l) };
}

test "damage: the same layout twice differs nowhere" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "<style>p { color: red; padding: 4px }</style><p>one</p><p>two</p>";
    const x = try layOut(a, src, 300, 200);
    const y = try layOut(a, src, 300, 200);
    const snap = try snapshot(a, x.l, x.ink);
    var rs: Rects = .{};
    const d = between(snap, y.l, y.ink, &rs, false, .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), d.len);
}

test "damage: a box that grows paints only its moving edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try layOut(a, "<style>body{margin:0} .list { overflow: hidden; max-height: 100px; background: #224 } .tall { height: 3000px }</style><div class=list><div class=tall>x</div></div><p>after</p>", 300, 200);
    const y = try layOut(a, "<style>body{margin:0} .list { overflow: hidden; max-height: 160px; background: #224 } .tall { height: 3000px }</style><div class=list><div class=tall>x</div></div><p>after</p>", 300, 200);
    const snap = try snapshot(a, x.l, x.ink);
    var rs: Rects = .{};
    const d = between(snap, y.l, y.ink, &rs, false, .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expect(d.len > 0);
    // Nothing above the list's old bottom (100) but its edge's row.
    for (d) |r| try std.testing.expect(r.y0 >= 98);
}

test "damage: a colour that changed paints that box, not the page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try layOut(a, "<style>body{margin:0} div { height: 50px } #b { background: blue }</style><div>a</div><div id=b>b</div><div>c</div>", 300, 200);
    const y = try layOut(a, "<style>body{margin:0} div { height: 50px } #b { background: red }</style><div>a</div><div id=b>b</div><div>c</div>", 300, 200);
    const snap = try snapshot(a, x.l, x.ink);
    var rs: Rects = .{};
    const d = between(snap, y.l, y.ink, &rs, false, .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expect(d.len > 0);
    for (d) |r| {
        try std.testing.expect(r.y0 >= 50 - 20);
        try std.testing.expect(r.y1 <= 100 + 20);
    }
}

test "damage: a text run replaced in its place paints where it was and is, an element replaced is whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "<style>body{margin:0} p{margin:0;height:40px}</style><p>top</p><p><span id=c>123 new</span></p><p>end</p>";
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = 300, .height = 200 };
    const lay = struct {
        fn of(al: std.mem.Allocator, d: *dom.Document, e: style.Env) !Laid {
            const sheets = try style.collectDocumentSheets(al, d, e);
            const st = try al.create(style.Styles);
            st.* = try style.compute(al, d, sheets, e);
            const fx = try al.create(layout.FixedFonts);
            fx.* = .{};
            const l = try layout.layoutDocument(al, d, st, fx.fonts(), e.width, e.height);
            return .{ .l = l, .ink = try cull.compute(al, l) };
        }
    };
    const x = try lay.of(a, doc, env);
    const snap = try snapshot(a, x.l, x.ink);
    // The span's text node, as `textContent` replaces it.
    var span: ?dom.NodeId = null;
    var it = doc.walk(0);
    while (it.next()) |id| if (doc.isHtml(id, "span")) {
        span = id;
    };
    const old_text = doc.get(span.?).first_child.?;
    doc.detach(old_text);
    doc.appendChild(span.?, try doc.createText("456 new"));
    const y = try lay.of(a, doc, env);
    var rs: Rects = .{};
    const d = between(snap, y.l, y.ink, &rs, false, .{}) orelse return error.TestUnexpectedResult;
    try std.testing.expect(d.len > 0);
    // The second paragraph's rows, give or take a glyph's reach.
    for (d) |r| {
        try std.testing.expect(r.y0 >= 40 - 20);
        try std.testing.expect(r.y1 <= 80 + 20);
    }
    // An element put in the span's place: whole.
    const snap2 = try snapshot(a, y.l, y.ink);
    const p = doc.get(span.?).parent.?;
    doc.detach(span.?);
    const em = try doc.createElement(.html, "span");
    doc.appendChild(em, try doc.createText("456 new"));
    doc.appendChild(p, em);
    const z = try lay.of(a, doc, env);
    try std.testing.expect(between(snap2, z.l, z.ink, &rs, false, .{}) == null);
}

test "damage: a different tree is whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try layOut(a, "<p>one</p>", 300, 200);
    const y = try layOut(a, "<p>one</p><p>two</p>", 300, 200);
    const snap = try snapshot(a, x.l, x.ink);
    var rs: Rects = .{};
    try std.testing.expect(between(snap, y.l, y.ink, &rs, false, .{}) == null);
}

test "damage: the paint hash sees values, not addresses" {
    var p: Computed = .{};
    var q: Computed = .{};
    const fam_a = [_][]const u8{"serif"};
    const fam_b = [_][]const u8{"serif"};
    p.font_family = &fam_a;
    q.font_family = &fam_b;
    try std.testing.expectEqual(paintHash(&p), paintHash(&q));
    q.max_height = .{ .px = 10 };
    try std.testing.expectEqual(paintHash(&p), paintHash(&q));
    q.color = @import("color.zig").Color.rgb(1, 2, 3);
    try std.testing.expect(paintHash(&p) != paintHash(&q));
}
