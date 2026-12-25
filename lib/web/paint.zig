//! Painting a laid-out page into the toolkit's canvas: the canvas
//! background from the root or body, then every box in CSS 2.1's
//! order — a block's background and borders, its in-flow children,
//! its floats, its lines' inline backgrounds, text and markers — with
//! the positioned boxes around the flow in `z-index` order (negative
//! beneath it, the rest above, ties by document order). `overflow` other than `visible` clips a
//! box's children to its padding box. Text goes through the `Fonts`
//! that laid it out, so the pixels a test asserts and the pixels a
//! page domain shows come from the same calls.
const std = @import("std");
const sorted = @import("sorted.zig");
const ui = @import("../ui.zig");
const layout = @import("layout.zig");
const style = @import("style.zig");
const color = @import("color.zig");
const cull = @import("cull.zig");
const filter = @import("filter.zig");
const commit = @import("../commit.zig");
const textrun = @import("../textrun.zig");
const bidi = @import("../bidi.zig");

/// A field's value is shaped for its caret and selection up to this
/// many bytes (`fieldCut`); past it the caret is drawn at the end.
pub const field_stops = 1025;

/// A field's base direction: its `direction`, or its content's first
/// strong character under `unicode-bidi: plaintext` (a textarea or a pre
/// with `dir=auto`; HTML resolves an input's `dir=auto` in the cascade).
pub fn fieldDirection(st: *const style.Computed) bidi.Direction {
    if (st.unicode_bidi == .plaintext) return .auto;
    return if (st.direction == .rtl) .rtl else .ltr;
}

/// Whether a field's value is set as a bidi line: it reads right to
/// left, or holds right-to-left text (else the plain path, unchanged).
pub fn fieldNeedsBidi(value: []const u8, dir: bidi.Direction) bool {
    if (dir == .rtl) return true;
    return bidi.needsResolution(value[0..fieldCut(value)]);
}

/// Where a field's text starts at the left: a right-to-left paragraph
/// sits at the content box's right.
pub fn fieldOrigin(v: textrun.Visual, cx: f64, cw: f64) f64 {
    return if (v.rtl) cx + cw - v.width else cx;
}

/// Where a field's placeholder starts in its content box, `width` wide:
/// by the field's `text-align` (CSS Text 3 §6.1), its start side by the
/// line's direction; one too wide starts at the start. The value
/// itself keeps to the start, where the editor's caret and hit test
/// (`user/webpage.zig`) expect it.
fn placeholderShift(st: *const style.Computed, cw: f64, width: f64, rtl: bool) f64 {
    const room = cw - width;
    if (room <= 0) return if (rtl) room else 0;
    return switch (st.text_align) {
        .center, ._webkit_center => room / 2,
        .right => room,
        .left => 0,
        .end => if (rtl) 0 else room,
        .start, .justify => if (rtl) room else 0,
    };
}

/// A field's value (up to `fieldCut`) as a bidi line: resolved with
/// `dir` as its base, each level run's stops in its direction, the
/// clusters in display order into `out`. The resolve's scratch is on
/// this call's stack (a field's value is at most 1 KB: ~30 KB, and the
/// run list), taken only for a value that needs it; a value too big for
/// it is one left-to-right run.
pub noinline fn fieldVisual(fonts: layout.Fonts, font: layout.Font, value: []const u8, dir: bidi.Direction, out: []textrun.Cell) textrun.Visual {
    const text = value[0..fieldCut(value)];
    var scratch: [64 << 10]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    const a = fba.allocator();
    var stop_buf: [field_stops]textrun.Stop = undefined;
    const Ctx = struct {
        fonts: layout.Fonts,
        font: layout.Font,
        fn stopsOf(c: @This(), t: []const u8, rtl: bool, buf: []textrun.Stop) []const textrun.Stop {
            var f = c.font;
            f.rtl = rtl;
            return c.fonts.stops(f, t, buf).list;
        }
    };
    const ctx: Ctx = .{ .fonts = fonts, .font = font };
    const one = [_]bidi.Run{.{ .start = 0, .end = text.len, .level = 0 }};
    const levels = a.alloc(bidi.Level, text.len) catch return textrun.Visual.build(text, &one, false, ctx, Ctx.stopsOf, &stop_buf, out);
    const para = bidi.resolve(a, text, dir, levels) catch return textrun.Visual.build(text, &one, false, ctx, Ctx.stopsOf, &stop_buf, out);
    const lv = a.alloc(bidi.Level, text.len) catch return textrun.Visual.build(text, &one, false, ctx, Ctx.stopsOf, &stop_buf, out);
    const runs = a.alloc(bidi.Run, @max(1, text.len)) catch return textrun.Visual.build(text, &one, false, ctx, Ctx.stopsOf, &stop_buf, out);
    const line = para.line(0, text.len, lv, runs);
    return textrun.Visual.build(text, line.runs, para.base & 1 == 1, ctx, Ctx.stopsOf, &stop_buf, out);
}

/// Where a field's value is cut for its stops: at most `field_stops - 1`
/// bytes, at a code point.
pub fn fieldCut(value: []const u8) usize {
    var i = @min(value.len, field_stops - 1);
    while (i > 0 and i < value.len and value[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

const Layout = layout.Layout;
const Box = layout.Box;
const BoxId = layout.BoxId;
const NodeId = layout.NodeId;
const Document = layout.Document;
const Canvas = ui.Canvas;

pub const Error = error{OutOfMemory};

/// A rect in document pixels, tinted over what is under it (a find
/// match, a selection).
pub const Highlight = struct { x: f64, y: f64, w: f64, h: f64, color: u32 };

/// A field's editing state, for the painter: byte offsets into its
/// value, the pixels its text is scrolled left by so the caret stays in
/// its box, and whether the caret shows this frame (it blinks).
pub const Caret = struct {
    node: NodeId,
    lo: usize,
    hi: usize,
    cursor: usize,
    /// Which side of a direction boundary the caret is drawn on.
    bias: textrun.Bias = .prev,
    shift: f64 = 0,
    shown: bool = true,
    /// The selection's ground (the text over it stays its own colour).
    color: u32 = 0xb4d5fe,
};

/// What a host of the page adds to the picture: highlights, and the
/// focused element (its box, or its fragments for an inline one, get
/// a ring).
pub const Options = struct {
    highlights: []const Highlight = &.{},
    focus: ?NodeId = null,
    /// The field being edited: its selection and caret are painted
    /// over its value (the page keeps the editor; the painter only
    /// draws where it says).
    caret: ?Caret = null,
    /// Memory for the layers a translucent, transformed or clipped box
    /// is painted into (freed within the paint; a layer that does not
    /// fit paints plainly, without its effect). None: no layers.
    scratch: ?std.mem.Allocator = null,
    /// The ring's colour, and a control's frame and face.
    accent: u32 = 0x2f6fde,
    frame: u32 = 0x8a8a8a,
    face: u32 = 0xe4e4e4,
    /// Each box's ink (`cull.compute`, by box id): a box whose ink is
    /// wholly outside the clip is not entered. None: every box is.
    ink: ?[]const cull.Ink = null,
    /// Counts the boxes the painter entered (for a host's log).
    visits: ?*usize = null,
    /// What the painter could not do, for the host to say (once).
    notes: ?*Notes = null,
    /// Filtered surfaces kept between paints (null: none kept).
    surfaces: ?*Surfaces = null,
    /// Canvas rows above the viewport: the canvas is a taller tile with
    /// the viewport `view_top` rows down (its rows are the document's
    /// from `scroll_y`, the tile's top). What is placed by the viewport —
    /// a fixed box, a background attached to it, where a sticky box
    /// sticks — is placed there, so the rows above and below show only
    /// what scrolls (an asynchronous scroll's overdraw, painted with a
    /// clip outside the viewport). 0: the canvas is the viewport.
    view_top: f64 = 0,
    /// Subtrees not painted (an asynchronous scroll's pinned layers: the
    /// scrolling content is painted without them, they are painted
    /// alone, `paintPinned`).
    skip: []const BoxId = &.{},
    /// Where the canvas's x = 0 is in the layout's x (a piece of a layer
    /// painted into a strip of an atlas).
    dx: f64 = 0,
    /// The viewport's scroll across (a frame's: the page's viewport has
    /// none): what scrolls moves left by it, a fixed subtree and a
    /// background attached to the viewport do not.
    scroll_x: f64 = 0,
    /// Where the paint's time goes, by kind (null: not timed).
    profile: ?*Profile = null,
    /// What paints an `<iframe>`'s document in its content box (the
    /// host's frames, `web.frameview`); null: a frame is its box alone.
    frames: ?Frames = null,
};

/// The host's frames, for the painter: `paint` draws the document an
/// `<iframe>` element `node` of layout `parent` holds, into `canvas`
/// (already clipped to the element's content box, its corners left to
/// the caller), its viewport's top left at canvas point (`x`, `y`) and
/// `w` by `h` pixels; `opts` are the parent's, for what a paint shares
/// (its scratch, notes and profile, this hook).
pub const Frames = struct {
    ctx: *anyopaque,
    paint: *const fn (ctx: *anyopaque, parent: *const Layout, node: NodeId, canvas: *const Canvas, x: f64, y: f64, w: f64, h: f64, opts: Options) Error!void,
};

/// A paint's time by kind of work, in the embedder's clock ticks: what a
/// scroll step's paint spent on text, pictures, rounded shapes and clips,
/// gradients, layers (a translucent, transformed, filtered or clipped
/// box's own buffer: made, cleared, premultiplied and composited),
/// filters, plain fills, borders, the lists a unit gathers before it
/// paints (its positioned boxes, sorted) and rows moved; a host adds what
/// it does around the paint (`pinned`: the held layers it moves or
/// builds; `sides`: the tile's rows). Each kind is *exclusive*: a span
/// inside another (a picture in a layer) is its own kind's, not the outer
/// one's, so the kinds add up and what is left of the time is the walk
/// itself (entering boxes, culling, clips). Until 2026-12-19 layers were
/// inclusive and left out of the sum, so a layer's composite, surfaces
/// and filter were counted as "the walk and the rest".
pub const Profile = struct {
    clock: *const fn () u64,
    ticks: [cats]u64 = @splat(0),
    calls: [cats]u32 = @splat(0),
    /// Pixels a picture was resampled for (drawn at a size not its own).
    scaled_px: u64 = 0,
    /// Layers' surfaces made, and their pixels.
    layer_n: u64 = 0,
    layer_px: u64 = 0,
    /// The time of the spans that ended inside the open one.
    inner: u64 = 0,

    pub const Cat = enum(u4) { text, pictures, rounded, gradients, layers, filters, fills, borders, gather, moves, pinned, sides };
    pub const cats = @typeInfo(Cat).@"enum".fields.len;

    pub fn add(a: *Profile, b: Profile) void {
        for (0..cats) |k| {
            a.ticks[k] += b.ticks[k];
            a.calls[k] += b.calls[k];
        }
        a.scaled_px += b.scaled_px;
        a.layer_n += b.layer_n;
        a.layer_px += b.layer_px;
    }
    pub fn total(a: *const Profile) u64 {
        var t: u64 = 0;
        for (a.ticks) |v| t += v;
        return t;
    }
    /// A span of `cat` begun (`end` it); nothing when `pr` is null.
    pub fn begin(pr_: ?*Profile, cat: Cat) Span {
        const pr = pr_ orelse return .{};
        const saved = pr.inner;
        pr.inner = 0;
        return .{ .prof = pr, .cat = cat, .t0 = pr.clock(), .saved = saved };
    }
};

pub const Span = struct {
    prof: ?*Profile = null,
    cat: Profile.Cat = .fills,
    t0: u64 = 0,
    saved: u64 = 0,
    pub fn end(sp: Span) void {
        const pr = sp.prof orelse return;
        const el = pr.clock() -% sp.t0;
        pr.ticks[@intFromEnum(sp.cat)] += el -| pr.inner;
        pr.calls[@intFromEnum(sp.cat)] += 1;
        pr.inner = sp.saved + el;
    }
};

/// Filtered surfaces kept from one paint to the next (a filter's output,
/// premultiplied, over the whole of its element's reach), so a scroll
/// step that repaints a band across a blurred element composites the
/// band from what the last paint made instead of rendering and blurring
/// it again; the band moves with the kept pixels because a surface is
/// placed by document coordinates. The memory is the host's: a region
/// it sets aside (the page domain lends the top of its picture scratch,
/// and takes it back — `drop` — before a picture decodes there). The
/// host calls `drop` before any paint other than a scroll step: a
/// surface is good while nothing but the scroll position changed (no
/// restyle, relayout, picture, caret or hover since it was made).
pub const Surfaces = struct {
    region: []u32 = &.{},
    top: usize = 0,
    /// When the region is part of a reserve (DESIGN, "Committed
    /// memory"): the reserve, and where the region starts in it. A
    /// surface's pixels are committed before it is made; refused, it is
    /// not made (its part painted, as for one that does not fit).
    backing: ?*commit.Region = null,
    backing_off: usize = 0,
    entries: [max_entries]Entry = undefined,
    n: usize = 0,
    /// Composites from a kept surface, and surfaces made, since start.
    hits: u64 = 0,
    made: u64 = 0,
    /// Of those made, kept reduced (`filter.Reduced`).
    made_reduced: u64 = 0,
    /// Elements whose surfaces were wanted and not kept since the last
    /// change (the next want makes them whole).
    missed: [max_entries]NodeId = undefined,
    n_missed: usize = 0,
    /// The step being painted (`newStep`); an entry's `used` is the
    /// last step that composited from it.
    epoch: u32 = 0,
    /// Pictures drawn from a kept one, and kept, since start.
    pic_hits: u64 = 0,
    pic_made: u64 = 0,
    /// The pictures wanted lately (`wantedBefore`).
    pic_wanted: [16]u64 = @splat(0),
    pic_wanted_at: usize = 0,

    pub const max_entries = 16;
    /// `picture`: a scaled picture at its drawn size (`Painter.keptPicture`),
    /// good for as long as the picture's pixels are; the rest are
    /// filtered surfaces, good while only the scroll changes.
    const Entry = struct { node: NodeId, key: u64, x: f64, y: f64, w: usize, h: usize, px: []u32, at: usize = 0, used: u32 = 0, reduced: ?filter.Reduced = null, picture: bool = false };
    /// The node a picture entry is kept under (its key says which).
    pub const picture_node: NodeId = std.math.maxInt(NodeId);

    /// Before any paint but a scroll step: the filtered surfaces go (the
    /// page may have changed under them), the pictures stay — packed to
    /// the region's start (their pixels are what they were).
    pub fn drop(s: *Surfaces) void {
        std.sort.insertion(Entry, s.entries[0..s.n], {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.at < b.at;
            }
        }.lt);
        var kept: usize = 0;
        var top: usize = 0;
        for (s.entries[0..s.n]) |e| {
            if (!e.picture) continue;
            var moved = e;
            if (e.at != top) std.mem.copyForwards(u32, s.region[top .. top + e.px.len], e.px);
            moved.at = top;
            moved.px = s.region[top .. top + e.px.len];
            s.entries[kept] = moved;
            kept += 1;
            top += e.px.len;
        }
        s.n = kept;
        s.top = top;
        s.n_missed = 0;
    }

    /// Everything goes (the region is lent to something else: a
    /// picture's decode, which may move the pictures too).
    pub fn dropAll(s: *Surfaces) void {
        s.n = 0;
        s.top = 0;
        s.n_missed = 0;
        s.pic_wanted = @splat(0);
    }

    /// Whether the picture `key` was wanted lately; noted when not.
    fn wantedBefore(s: *Surfaces, key: u64) bool {
        for (s.pic_wanted) |k| if (k == key) return true;
        s.pic_wanted[s.pic_wanted_at % s.pic_wanted.len] = key;
        s.pic_wanted_at += 1;
        return false;
    }

    /// A new scroll step (or frame): what the steps before used may be
    /// let go for what this one wants (`room`).
    pub fn newStep(s: *Surfaces) void {
        s.epoch +%= 1;
    }

    fn find(s: *Surfaces, node: NodeId, key: u64) ?*const Entry {
        for (s.entries[0..s.n]) |*e| if (e.node == node and e.key == key) {
            e.used = s.epoch;
            return e;
        };
        return null;
    }

    /// Whether a surface for `node` was wanted and not kept since the
    /// last change; noted when it was not.
    fn missedBefore(s: *Surfaces, node: NodeId) bool {
        for (s.missed[0..s.n_missed]) |m| if (m == node) return true;
        s.missed[s.n_missed % s.missed.len] = node;
        s.n_missed = @min(s.missed.len, s.n_missed + 1);
        return false;
    }

    /// Whether a surface of `len` pixels can be kept now: beside what is
    /// kept, else once what neither this step nor the one before used is
    /// let go and the rest packed to the region's start. What they used
    /// stays: a surface that does not fit beside it is not made (its part
    /// is painted, as for a surface not kept). Until 2026-12-19 one that
    /// did not fit let *everything* go, and a scroll across a feed of
    /// blurred pictures — the band and the tile's two sides wanting three
    /// or four surfaces where two fit — made each whole again every step.
    fn room(s: *Surfaces, len: usize) bool {
        if (!s.roomPlaced(len)) return false;
        if (s.backing) |b| b.commitRange(s.backing_off + s.top * 4, len * 4) catch return false;
        return true;
    }

    fn roomPlaced(s: *Surfaces, len: usize) bool {
        if (len > s.region.len) return false;
        if (s.n < max_entries and s.top + len <= s.region.len) return true;
        // Those kept, in the order they lie, moved down (sixteen at most:
        // an insertion sort, with no cache for a safe build to fill).
        std.sort.insertion(Entry, s.entries[0..s.n], {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.at < b.at;
            }
        }.lt);
        var kept: usize = 0;
        var top: usize = 0;
        for (s.entries[0..s.n]) |e| {
            // Used this step or the one before: a step wants the band's
            // surfaces before the sides', so a side's from the last step is
            // still wanted later in this one.
            if (s.epoch -% e.used > 1) continue;
            var moved = e;
            if (e.at != top) std.mem.copyForwards(u32, s.region[top .. top + e.px.len], e.px);
            moved.at = top;
            moved.px = s.region[top .. top + e.px.len];
            if (moved.reduced) |*r| r.small.px = moved.px;
            s.entries[kept] = moved;
            kept += 1;
            top += e.px.len;
        }
        s.n = kept;
        s.top = top;
        return s.n < max_entries and s.top + len <= s.region.len;
    }

    /// The room `room` said there is.
    fn take(s: *Surfaces, len: usize) []u32 {
        const out = s.region[s.top .. s.top + len];
        s.top += len;
        return out;
    }
};

/// The most pixels a layer may have: two surfaces of it (renders over
/// black and over white, 8 MB) and a third for a filter's passes fit the
/// paint's scratch beside nested layers.
pub const layer_max_pixels: usize = 1 << 20;

/// Pixels from the paint's scratch for a buffer the caller fills whole
/// at once (a layer's surface cleared to its ground, a saved corner, a
/// backdrop copied): taken raw, since `Allocator.alloc` in a safe build
/// first fills every byte with 0xAA — a second pass over a megapixel
/// surface that was then cleared anyway.
fn allocPx(a: std.mem.Allocator, n: usize) ?[]u32 {
    const bytes = a.rawAlloc(n * @sizeOf(u32), .of(u32), @returnAddress()) orelse return null;
    const ptr: [*]u32 = @ptrCast(@alignCast(bytes));
    return ptr[0..n];
}

fn freePx(a: std.mem.Allocator, s: []u32) void {
    a.rawFree(std.mem.sliceAsBytes(s), .of(u32), @returnAddress());
}

/// What a paint left undone: filters painted without their effect (no
/// scratch for the layer, or a layer past `layer_max_pixels`), and the
/// largest such layer's pixels.
pub const Notes = struct {
    filters_dropped: u32 = 0,
    dropped_pixels: usize = 0,
    /// Paints on a canvas that keeps alpha (`Canvas.alpha`) that could
    /// not keep it (a backdrop filter: there is no backdrop).
    alpha_lost: u32 = 0,
};

/// Paint the whole layout, scrolled by `scroll_y` document pixels
/// (the canvas's own translation is not used; the painter subtracts).
pub fn paint(l: *const Layout, canvas: *const Canvas, scroll_y: f64) Error!void {
    return paintWith(l, canvas, scroll_y, .{});
}

/// One pinned subtree (a fixed or sticky box) alone, as the whole paint
/// paints it, over whatever the canvas holds: no canvas ground, nothing
/// else of the page.
pub fn paintPinned(l: *const Layout, canvas: *const Canvas, scroll_y: f64, opts: Options, id: BoxId) Error!void {
    var p: Painter = .{ .l = l, .canvas = canvas.*, .scroll = scroll_y, .opts = opts, .dx = opts.dx + opts.scroll_x, .sx = opts.scroll_x };
    try p.paintPositioned(id);
}

pub fn paintWith(l: *const Layout, canvas: *const Canvas, scroll_y: f64, opts: Options) Error!void {
    var p: Painter = .{ .l = l, .canvas = canvas.*, .scroll = scroll_y, .opts = opts, .dx = opts.dx + opts.scroll_x, .sx = opts.scroll_x };
    // The canvas background: the root element's, else the body's, as
    // CSS propagates it; else left as the caller filled it.
    // The canvas's background — inside the clip only: a band repaint that
    // filled the whole viewport erased the rows a scroll had just moved
    // (the page went page-background grey as it scrolled, 2026-09-24).
    if (rootBackground(l)) |bg| {
        const sp_ = p.timed(.fills);
        defer sp_.end();
        p.canvas.fillRect(0, 0, p.canvas.w, p.canvas.h, bg);
    }
    // The root's content paints the positioned boxes around its flow
    // (`paintContent`): the negative z-index ones beneath it, the rest
    // above, in tree order within a z-index.
    try p.paintBox(l.root);
    for (opts.highlights) |h| p.tint(h);
    if (opts.focus) |f| p.focusRing(f);
}

/// The outermost relatively positioned (or sticky) inline-level box a
/// line fragment of `box` lies in, up to the block holding the line:
/// the unit of the positioned layer that paints it (CSS 2.1 Appendix E
/// paints a positioned inline as positioned boxes are, not with the
/// flow). Null when it paints with the flow.
fn positionedInline(l: *const Layout, box: BoxId) ?BoxId {
    var found: ?BoxId = null;
    var cur: ?BoxId = box;
    var first = true;
    while (cur) |c| : (first = false) {
        const b = l.get(c);
        // A text box shares its parent's style: the parent decides. The
        // fragment's own box (an atomic's) counts, whatever it is; above
        // it, only inline boxes are still in the line.
        if (b.kind != .text) {
            if (!first and b.kind != .inline_box) break;
            if (b.style.position == .relative or b.style.position == .sticky) found = c;
        }
        cur = b.parent;
    }
    return found;
}

/// Whether `box` is `unit` or inside it.
fn within(l: *const Layout, box: BoxId, unit: BoxId) bool {
    var cur: ?BoxId = box;
    while (cur) |c| : (cur = l.get(c).parent) {
        if (c == unit) return true;
        if (l.get(c).kind != .inline_box and l.get(c).kind != .text and c != box) return false;
    }
    return false;
}

/// The nearest ancestor box that is a positioned box or a flex or grid
/// item with a z-index: the stacking context `id` paints in (null: the
/// root's).
fn stackingParent(l: *const Layout, id: BoxId) ?BoxId {
    var cur = l.get(id).parent;
    while (cur) |c| : (cur = l.get(c).parent) {
        if (zBox(l, c)) return c;
    }
    return null;
}

/// A box with a z-index that makes it a stacking context: positioned,
/// or a flex or grid item (CSS Flexbox 1 §4.3).
fn zBox(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    if (b.kind == .root or b.kind == .text or b.style.z_index == null) return false;
    return b.style.position != .static or layout.isZItem(l, id);
}

/// Whether a box's content is a unit that keeps its z-indexed
/// descendants: the root, a stacking context, or a box that clips (the
/// painter clips a unit as a whole). A relatively positioned box with
/// `z-index: auto` is not one: what has a z-index inside it belongs to
/// the unit around it (CSS 2.1 Appendix E), and is hoisted there.
fn ownsLayer(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    if (b.kind == .root or zBox(l, id) or layout.isLayerBox(b) or layout.clipsOverflow(b)) return true;
    // Only a unit the flow's collection reaches (and hoists from) gives
    // its z-indexed boxes away: an in-flow block that is relatively
    // positioned or sticky. Any other box a unit paints (an absolute, a
    // float, an inline-block) keeps them.
    return !((b.style.position == .relative or b.style.position == .sticky) and b.isBlockLevel() and !b.isOutOfFlow());
}

/// A block-level box that paints in its unit's positioned layer, not
/// with the flow: relatively positioned or sticky, a layer box, or a
/// flex or grid item with a z-index.
fn layerUnit(l: *const Layout, id: BoxId) bool {
    const b = l.get(id);
    return b.style.position == .relative or b.style.position == .sticky or layout.isLayerBox(b) or layout.isZItem(l, id);
}

fn zOf(l: *const Layout, id: BoxId) i32 {
    return l.get(id).style.z_index orelse 0;
}

/// A positioned box of a unit's layer, with its z-index; ties keep
/// tree order (box ids are build order, which is tree order).
const Layered = struct { box: BoxId, z: i32 };

fn layerBelow(_: void, a: Layered, b: Layered) bool {
    if (a.z != b.z) return a.z < b.z;
    return a.box < b.box;
}

/// A layer pixel premultiplied from its renders over black and over
/// white: alpha is one less the difference, and the render over black is
/// already the colour times it.
fn premultiplied(black: u32, white: u32) u32 {
    var diff: u32 = 0;
    inline for (.{ 0, 8, 16 }) |shf| diff += ((white >> shf) & 0xff) -| ((black >> shf) & 0xff);
    const a: u32 = 255 - @min(255, (diff + 1) / 3);
    if (a == 0) return 0;
    var out: u32 = a << 24;
    inline for (.{ 0, 8, 16 }) |shf| {
        const ch: u32 = @min(a, (black >> shf) & 0xff);
        out |= ch << shf;
    }
    return out;
}

/// `a` and `b` mixed channel by channel: `t` of `b`, `1 - t` of `a`,
/// with `Canvas.blend`'s arithmetic (so a clipped edge and a painted
/// one of the same coverage agree to the bit).
fn mixWords(a: u32, b: u32, t: f64) u32 {
    const cov: u32 = @intFromFloat(@round(std.math.clamp(t, 0, 1) * 255));
    if (cov >= 255) return b;
    var out: u32 = 0;
    inline for (.{ 0, 8, 16 }) |sh| {
        const f = (b >> sh) & 0xff;
        const d = (a >> sh) & 0xff;
        out |= (((f * cov + d * (255 - cov)) / 255) & 0xff) << sh;
    }
    return out;
}

/// `mixWords` on a canvas that keeps alpha (`Canvas.alpha`): the top
/// byte mixed as the colours are (both words premultiplied, so the mix
/// of the two is too).
fn mixWordsA(a: u32, b: u32, t: f64, alpha: bool) u32 {
    if (!alpha) return mixWords(a, b, t);
    const cov: u32 = @intFromFloat(@round(std.math.clamp(t, 0, 1) * 255));
    if (cov >= 255) return b;
    var out: u32 = 0;
    inline for (.{ 0, 8, 16, 24 }) |sh| {
        const f = (b >> sh) & 0xff;
        const d = (a >> sh) & 0xff;
        out |= (((f * cov + d * (255 - cov)) / 255) & 0xff) << sh;
    }
    return out;
}

pub fn rootBackground(l: *const Layout) ?u32 {
    const root = l.get(l.root);
    for (root.children.items) |c| {
        const root_el = l.get(c);
        if (root_el.style.background_color.a > 0) return root_el.style.background_color.word();
        for (root_el.children.items) |cc| {
            const body = l.get(cc);
            if (body.node != null and l.doc.isHtml(body.node.?, "body") and body.style.background_color.a > 0) return body.style.background_color.word();
        }
    }
    return null;
}

const Painter = struct {
    l: *const Layout,
    canvas: Canvas,
    scroll: f64,
    opts: Options = .{},
    /// What the canvas's x = 0 is in document x: a layer's painter
    /// targets a buffer that starts at the layer's left edge.
    dx: f64 = 0,
    /// The viewport's scroll across in `dx` (`Options.scroll_x`; 0 inside
    /// a fixed subtree, which does not move with it).
    sx: f64 = 0,
    /// The layer box being painted into its own buffer (so its
    /// `paintBox` paints plainly, once).
    layer_root: ?BoxId = null,

    fn px(v: f64) usize {
        return @intFromFloat(@max(0, @round(v)));
    }

    fn timed(p: *const Painter, cat: Profile.Cat) Span {
        return Profile.begin(p.opts.profile, cat);
    }

    /// A rectangle in document coordinates, clipped by the canvas.
    /// A solid rect, clamped to the canvas's clip: the page's background
    /// is one of these, and a band repaint that let it cover the whole
    /// viewport erased the rows a scroll had just moved (2026-09-24).
    fn fill(p: *const Painter, x: f64, y: f64, w: f64, h: f64, word: u32) void {
        const sp_ = p.timed(.fills);
        defer sp_.end();
        if (w <= 0 or h <= 0) return;
        // The rows and columns are the rect's own, rounded where it is,
        // and only then cut by the clip: a rect rounded after the cut
        // ended a row early or late in a band that cut its top (the
        // portal's language list, bottom at 871.4 on the screen: a
        // whole paint filled row 871, a band from 865 stopped at 870,
        // and every scroll step left a stale row, 2026-12-15). Halves
        // round up, as for a glyph (`fonts.draw`): the same on both
        // sides of the canvas's top edge.
        const x0 = @floor(x - p.dx + 0.5);
        const y0 = @floor(y - p.scroll + 0.5);
        const x1 = x0 + @round(w);
        const y1 = y0 + @round(h);
        const cx0: f64 = @floatFromInt(p.canvas.clip_x0);
        const cy0: f64 = @floatFromInt(p.canvas.clip_y0);
        const cx1: f64 = @floatFromInt(@min(p.canvas.clip_x1, p.canvas.w));
        const cy1: f64 = @floatFromInt(@min(p.canvas.clip_y1, p.canvas.h));
        const fx0 = @max(cx0, x0);
        const fy0 = @max(cy0, y0);
        const fx1 = @min(cx1, x1);
        const fy1 = @min(cy1, y1);
        if (fx1 <= fx0 or fy1 <= fy0) return;
        p.canvas.fillRect(@intFromFloat(fx0), @intFromFloat(fy0), @intFromFloat(fx1 - fx0), @intFromFloat(fy1 - fy0), word);
    }

    /// A positioned box from the global list: a fixed one (or one inside
    /// a fixed subtree) was laid out in viewport coordinates and paints
    /// without the scroll.
    fn paintPositioned(p: *Painter, id: BoxId) Error!void {
        if (!layout.inFixed(p.l, id)) return p.paintBox(id);
        const saved = p.scroll;
        p.scroll = -p.opts.view_top;
        defer p.scroll = saved;
        const saved_dx = p.dx;
        const saved_sx = p.sx;
        p.dx -= p.sx;
        p.sx = 0;
        defer {
            p.dx = saved_dx;
            p.sx = saved_sx;
        }
        if (p.opts.view_top == 0) return p.paintBox(id);
        // In a tile, a fixed box shows in the viewport's rows only: one
        // parked above it (a header slid out of view) must not appear in
        // the rows above, which an asynchronous scroll shows.
        const c = p.canvas;
        defer p.canvas = c;
        const v0: usize = @intFromFloat(@max(0, p.opts.view_top));
        const v1: usize = @intFromFloat(@max(0, p.opts.view_top + p.l.viewport_h));
        p.canvas.clip_y0 = @max(c.clip_y0, v0);
        p.canvas.clip_y1 = @min(c.clip_y1, v1);
        if (p.canvas.clip_y1 <= p.canvas.clip_y0) return;
        try p.paintBox(id);
    }

    /// The area a background layer is positioned in: the box's padding
    /// box, or the viewport for `background-attachment: fixed` (in the
    /// painter's coordinates: the scroll is where the viewport is).
    const Area = struct { x: f64, y: f64, w: f64, h: f64 };

    fn backgroundArea(p: *const Painter, b: *const Box) Area {
        if (b.style.background_attachment == .fixed) return .{ .x = p.sx, .y = p.scroll + p.opts.view_top, .w = p.l.viewport_w, .h = p.l.viewport_h };
        return .{ .x = b.x + b.border[3], .y = b.y + b.border[0], .w = b.w - b.border[1] - b.border[3], .h = b.h - b.border[0] - b.border[2] };
    }

    /// Whether the box's ink is wholly outside the clip, so nothing it
    /// or anything inside it paints can show (`cull`); else it counts
    /// as entered.
    fn culled(p: *const Painter, id: BoxId) bool {
        if (p.inkOutside(id, p.scroll)) return true;
        if (p.opts.visits) |v| v.* += 1;
        return false;
    }

    /// The test alone, at a scroll: the lists the painter gathers before
    /// entering anything test a fixed box at 0, the viewport's origin.
    fn inkOutside(p: *const Painter, id: BoxId, scroll: f64) bool {
        const ink = p.opts.ink orelse return false;
        if (id >= ink.len or id == p.l.root) return false;
        const c = p.canvas;
        return cull.outside(ink[id], scroll, p.dx, c.clip_x0, c.clip_y0, @min(c.clip_x1, c.w), @min(c.clip_y1, c.h));
    }

    fn gathered(p: *const Painter, id: BoxId) bool {
        if (p.opts.ink == null) return true;
        return !p.inkOutside(id, if (layout.inFixed(p.l, id)) -p.opts.view_top else p.scroll);
    }

    fn paintBox(p: *Painter, id: BoxId) Error!void {
        for (p.opts.skip) |k| if (k == id) return;
        if (p.culled(id)) return;
        const b = p.l.get(id);
        if (b.style.visibility != .visible or b.style.opacity == 0) return;
        if (layout.isLayerBox(b) and (p.layer_root == null or p.layer_root.? != id)) return p.paintLayered(id);
        return p.paintPlain(id);
    }

    /// A 2D affine map, CSS's `matrix(a, b, c, d, e, f)`: x' = ax + cy + e,
    /// y' = bx + dy + f.
    const Affine = [6]f64;
    const identity: Affine = .{ 1, 0, 0, 1, 0, 0 };

    fn mul(m: Affine, n: Affine) Affine {
        // m ∘ n: n first.
        return .{
            m[0] * n[0] + m[2] * n[1],
            m[1] * n[0] + m[3] * n[1],
            m[0] * n[2] + m[2] * n[3],
            m[1] * n[2] + m[3] * n[3],
            m[0] * n[4] + m[2] * n[5] + m[4],
            m[1] * n[4] + m[3] * n[5] + m[5],
        };
    }

    fn apply(m: Affine, x: f64, y: f64) [2]f64 {
        return .{ m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5] };
    }

    fn invert(m: Affine) ?Affine {
        const det = m[0] * m[3] - m[1] * m[2];
        if (@abs(det) < 1e-9) return null;
        const a = m[3] / det;
        const b = -m[1] / det;
        const c = -m[2] / det;
        const d = m[0] / det;
        return .{ a, b, c, d, -(a * m[4] + c * m[5]), -(b * m[4] + d * m[5]) };
    }

    /// A box's transform in the painter's coordinates: its functions in
    /// order about its `transform-origin`.
    fn transformOf(p: *const Painter, b: *const Box) Affine {
        const st = b.style;
        if (st.transform_fns.len == 0) return identity;
        const ox = b.x + resolveLP(st.transform_origin[0], b.w);
        const oy = b.y - p.scroll + resolveLP(st.transform_origin[1], b.h);
        var m: Affine = .{ 1, 0, 0, 1, ox, oy };
        for (st.transform_fns) |f| {
            const fm: Affine = switch (f) {
                .translate => |t| .{ 1, 0, 0, 1, resolveLP(t[0], b.w), resolveLP(t[1], b.h) },
                .scale => |s| .{ s[0], 0, 0, s[1], 0, 0 },
                .rotate => |deg| blk: {
                    const r = deg * std.math.pi / 180;
                    break :blk .{ @cos(r), @sin(r), -@sin(r), @cos(r), 0, 0 };
                },
                .skew => |sk| .{ 1, @tan(sk[1] * std.math.pi / 180), @tan(sk[0] * std.math.pi / 180), 1, 0, 0 },
                .matrix => |mm| mm,
            };
            m = mul(m, fm);
        }
        return mul(m, .{ 1, 0, 0, 1, -ox, -oy });
    }

    fn resolveLP(lp: style.LengthPercent, of: f64) f64 {
        return switch (lp) {
            .px => |x| x,
            .percent => |pc| of * pc / 100,
            .calc => |c| c.of(of),
        };
    }

    /// Whether a document point is inside the box's `clip-path` shape.
    fn clipInside(b: *const Box, x: f64, y: f64) bool {
        const st = b.style;
        switch (st.clip_path) {
            .none => return true,
            .inset => |in| {
                const x0 = b.x + resolveLP(in.left, b.w);
                const x1 = b.x + b.w - resolveLP(in.right, b.w);
                const y0 = b.y + resolveLP(in.top, b.h);
                const y1 = b.y + b.h - resolveLP(in.bottom, b.h);
                if (!(x >= x0 and x < x1 and y >= y0 and y < y1)) return false;
                const r = @min(resolveLP(in.radius, b.w), (x1 - x0) / 2, (y1 - y0) / 2);
                if (r <= 0) return true;
                const cx = @max(x0 + r, @min(x1 - r, x));
                const cy = @max(y0 + r, @min(y1 - r, y));
                return (x - cx) * (x - cx) + (y - cy) * (y - cy) <= r * r;
            },
            .circle => |c| {
                const cx = b.x + resolveLP(c.cx, b.w);
                const cy = b.y + resolveLP(c.cy, b.h);
                const r = if (c.r) |rr| resolveLP(rr, @sqrt((b.w * b.w + b.h * b.h) / 2)) else @min(@min(cx - b.x, b.x + b.w - cx), @min(cy - b.y, b.y + b.h - cy));
                return (x - cx) * (x - cx) + (y - cy) * (y - cy) <= r * r;
            },
            .ellipse => |e| {
                const cx = b.x + resolveLP(e.cx, b.w);
                const cy = b.y + resolveLP(e.cy, b.h);
                const rx = if (e.rx) |rr| resolveLP(rr, b.w) else @min(cx - b.x, b.x + b.w - cx);
                const ry = if (e.ry) |rr| resolveLP(rr, b.h) else @min(cy - b.y, b.y + b.h - cy);
                if (rx <= 0 or ry <= 0) return false;
                const u = (x - cx) / rx;
                const v = (y - cy) / ry;
                return u * u + v * v <= 1;
            },
            .polygon => |pts| {
                // Even-odd crossing count.
                var inside = false;
                var j = pts.len - 1;
                for (pts, 0..) |pt, i| {
                    const xi = b.x + resolveLP(pt[0], b.w);
                    const yi = b.y + resolveLP(pt[1], b.h);
                    const xj = b.x + resolveLP(pts[j][0], b.w);
                    const yj = b.y + resolveLP(pts[j][1], b.h);
                    if ((yi > y) != (yj > y) and x < (xj - xi) * (y - yi) / (yj - yi) + xi) inside = !inside;
                    j = i;
                }
                return inside;
            },
        }
    }

    /// A translucent, transformed, clipped or filtered box: its subtree
    /// painted into a layer of its own — twice, over black and over
    /// white, so the alpha of every pixel is the difference — then its
    /// filter run over that (Filter Effects 1 §4: the filter first,
    /// then the clip, the mask and the opacity, all before the
    /// transform places it), then composited onto the canvas through
    /// its transform (each destination pixel mapped back and sampled at
    /// the nearest layer pixel), its clip shape and its opacity. A
    /// filter needs the layer grown by how far it spreads ink
    /// (`filter.outset`) and the part painted grown by how far each
    /// pixel reads (its reach): the rest of the box need not be drawn.
    ///
    /// The layer's memory is the paint's scratch (`Options.scratch`:
    /// the page domain's picture scratch, reset for each paint): two
    /// surfaces of the layer's size, and for a filter a third for its
    /// passes once the white one is given back. A layer past
    /// `layer_max_pixels`, or one the scratch cannot hold, paints
    /// plainly — clipped by what clips it, without its effect — and a
    /// filter that is dropped that way is counted in `Options.notes`
    /// for the host to say once.
    fn paintLayered(p: *Painter, id: BoxId) Error!void {
        const sp_ = p.timed(.layers);
        defer sp_.end();
        const b = p.l.get(id);
        const scratch = p.opts.scratch orelse return p.plainFallback(id, 0);
        const sb = layout.paintBounds(p.l, id);
        if (sb.w <= 0 or sb.h <= 0) return;
        const fl = b.style.filter;
        const filtering = fl.len > 0 and !filter.isIdentity(fl);
        const ext: [4]f64 = if (filtering) filter.outset(fl) else .{ 0, 0, 0, 0 };
        const reach = @max(@max(ext[0], ext[1]), @max(ext[2], ext[3]));
        const m = p.transformOf(b);
        const inv = invert(m) orelse return;
        // The source rect in painter space (x document, y scrolled), and
        // where the transform puts it on the canvas.
        const src: [4]f64 = .{ sb.x - ext[0], sb.y - p.scroll - ext[1], sb.x + sb.w + ext[2], sb.y - p.scroll + sb.h + ext[3] };
        var dx0: f64 = std.math.inf(f64);
        var dy0: f64 = std.math.inf(f64);
        var dx1: f64 = -std.math.inf(f64);
        var dy1: f64 = -std.math.inf(f64);
        for ([_][2]f64{ .{ src[0], src[1] }, .{ src[2], src[1] }, .{ src[0], src[3] }, .{ src[2], src[3] } }) |c| {
            const q = apply(m, c[0], c[1]);
            dx0 = @min(dx0, q[0]);
            dy0 = @min(dy0, q[1]);
            dx1 = @max(dx1, q[0]);
            dy1 = @max(dy1, q[1]);
        }
        // Clamp to the canvas's clip (canvas x = painter x - dx).
        const cx0 = @max(@floor(dx0), @as(f64, @floatFromInt(p.canvas.clip_x0)) + p.dx);
        const cy0 = @max(@floor(dy0), @as(f64, @floatFromInt(p.canvas.clip_y0)));
        const cx1 = @min(@ceil(dx1), @as(f64, @floatFromInt(@min(p.canvas.clip_x1, p.canvas.w))) + p.dx);
        const cy1 = @min(@ceil(dy1), @as(f64, @floatFromInt(@min(p.canvas.clip_y1, p.canvas.h))));
        if (cx1 <= cx0 or cy1 <= cy0) return;
        // The part of the source that maps into it, and what a filter
        // reads around that.
        var sx0: f64 = std.math.inf(f64);
        var sy0: f64 = std.math.inf(f64);
        var sx1: f64 = -std.math.inf(f64);
        var sy1: f64 = -std.math.inf(f64);
        for ([_][2]f64{ .{ cx0, cy0 }, .{ cx1, cy0 }, .{ cx0, cy1 }, .{ cx1, cy1 } }) |c| {
            const q = apply(inv, c[0], c[1]);
            sx0 = @min(sx0, q[0]);
            sy0 = @min(sy0, q[1]);
            sx1 = @max(sx1, q[0]);
            sy1 = @max(sy1, q[1]);
        }
        sx0 = @max(@floor(sx0) - 1 - reach, @floor(src[0]));
        sy0 = @max(@floor(sy0) - 1 - reach, @floor(src[1]));
        sx1 = @min(@ceil(sx1) + 1 + reach, @ceil(src[2]));
        sy1 = @min(@ceil(sy1) + 1 + reach, @ceil(src[3]));
        if (sx1 <= sx0 or sy1 <= sy0) return;
        // A filtered layer is kept whole between paints when the host
        // keeps surfaces: rendered over all its reach once, composited
        // band by band after (`Surfaces`).
        var keep: ?struct { node: NodeId, key: u64, len: usize, reduced: bool, part: [2]f64 } = null;
        if (filtering) if (p.opts.surfaces) |sf| if (b.node) |node| {
            const fx0 = @floor(src[0]);
            const fy0 = @floor(src[1]);
            const fw = @ceil(src[2]) - fx0;
            const fh = @ceil(src[3]) - fy0;
            const len = @as(usize, @intFromFloat(@max(0, fw))) * @as(usize, @intFromFloat(@max(0, fh)));
            if (len > 0 and len <= layer_max_pixels and len <= sf.region.len) {
                const key = surfaceKey(p.l, b, fx0, fy0 + p.scroll, fw, fh);
                if (sf.find(node, key)) |e| {
                    sf.hits += 1;
                    p.backdrop(b);
                    if (e.reduced) |r| {
                        // Kept reduced (a lone blur): the rows the part
                        // wanted reads, stretched as the whole would be.
                        const top = e.y - p.scroll;
                        const r0: usize = @intFromFloat(std.math.clamp(@floor(sy0 - top), 0, @as(f64, @floatFromInt(r.h))));
                        const r1: usize = @intFromFloat(std.math.clamp(@ceil(sy1 - top), 0, @as(f64, @floatFromInt(r.h))));
                        if (r1 <= r0) return;
                        const band = allocPx(scratch, (r1 - r0) * r.w) orelse return p.plainFallback(id, (r1 - r0) * r.w);
                        defer freePx(scratch, band);
                        {
                            const fsp = p.timed(.filters);
                            defer fsp.end();
                            r.rows(scratch, r0, r1, band) catch return;
                        }
                        return p.composite(b, inv, .{ cx0, cy0, cx1, cy1 }, band, null, r.w, r.h, e.x, top, r0);
                    }
                    return p.composite(b, inv, .{ cx0, cy0, cx1, cy1 }, e.px, null, e.w, e.h, e.x, e.y - p.scroll, 0);
                }
                // Made whole the second time it is wanted with nothing
                // else changed (a scroll across it, which will want the
                // next band and the next), or when the part wanted is
                // most of it; a single repaint (a hover, a caret) paints
                // only its part.
                const wanted = (sx1 - sx0) * (sy1 - sy0);
                // A lone blur that reduces is kept reduced (`filter.Reduced`:
                // a k²th of the pixels), and stretched per composite.
                // Whole when it fits (a composite from it is a read); reduced
                // when only that fits (a composite stretches the rows it
                // reads: 2-3 ns a pixel).
                const want = sf.missedBefore(node) or wanted * 2 >= fw * fh;
                var red = filter.reducedSize(fl, @intFromFloat(fw), @intFromFloat(fh));
                if (want and sf.room(len)) red = null;
                const klen = if (red) |rs| rs[0] * rs[1] else len;
                if (want and sf.room(klen)) {
                    const part: [2]f64 = .{ sy0, sy1 };
                    sx0 = fx0;
                    sy0 = fy0;
                    sx1 = fx0 + fw;
                    sy1 = fy0 + fh;
                    keep = .{ .node = node, .key = key, .len = klen, .reduced = red != null, .part = part };
                }
            }
        };
        // A blur that works on a reduced copy reduces in blocks counted
        // from the layer's corner: a part of the layer starts and ends on
        // the whole layer's block grid, so a band painted alone is the
        // same pixels as that band of the whole (no seam where two meet).
        if (filtering and keep == null) {
            const g: f64 = @floatFromInt(filter.grid(fl));
            const ox = @floor(src[0]);
            const oy = @floor(src[1]);
            sx0 = ox + @floor((sx0 - ox) / g) * g;
            sy0 = oy + @floor((sy0 - oy) / g) * g;
            sx1 = @min(@ceil(src[2]), ox + @ceil((sx1 - ox) / g) * g);
            sy1 = @min(@ceil(src[3]), oy + @ceil((sy1 - oy) / g) * g);
        }
        const lw: usize = @intFromFloat(sx1 - sx0);
        const lh: usize = @intFromFloat(sy1 - sy0);
        if (lw == 0 or lh == 0 or lw * lh > layer_max_pixels) return p.plainFallback(id, lw * lh);
        if (p.opts.profile) |pr| {
            pr.layer_n += 1;
            pr.layer_px += lw * lh;
        }
        const black = allocPx(scratch, lw * lh) orelse return p.plainFallback(id, lw * lh);
        defer freePx(scratch, black);
        var white: ?[]u32 = allocPx(scratch, lw * lh) orelse return p.plainFallback(id, lw * lh);
        defer if (white) |wh| freePx(scratch, wh);
        for ([_][]u32{ black, white.? }, [_]u32{ 0x000000, 0xffffff }) |buf, bg| {
            const lc = Canvas.init(buf.ptr, lw, lh);
            lc.fillAll(bg);
            var q = p.*;
            q.canvas = lc;
            q.dx = sx0;
            q.scroll = p.scroll + sy0;
            q.layer_root = id;
            try q.paintPlain(id);
        }
        if (filtering) {
            // Premultiplied (the render over black is the colour times
            // its alpha), the white surface given back, the functions run.
            for (black, white.?) |*bl, wh| bl.* = premultiplied(bl.*, wh);
            freePx(scratch, white.?);
            white = null;
            // Kept reduced: the blur stops before its stretch, the small
            // surface is kept, and this paint composites the rows it
            // wants from it as a hit would.
            if (keep) |k| if (k.reduced) if (p.opts.surfaces) |sf| if (sf.room(k.len)) {
                const kept = sf.take(k.len);
                const r = blk: {
                    const fsp = p.timed(.filters);
                    defer fsp.end();
                    break :blk filter.blurReduced(scratch, .{ .px = black, .w = lw, .h = lh }, fl, .transparent, kept) catch {
                        sf.top -= k.len;
                        if (p.opts.notes) |n| n.filters_dropped += 1;
                        return;
                    };
                };
                sf.entries[sf.n] = .{ .node = k.node, .key = k.key, .x = sx0, .y = sy0 + p.scroll, .w = lw, .h = lh, .px = kept, .at = sf.top - kept.len, .used = sf.epoch, .reduced = r };
                sf.n += 1;
                sf.made += 1;
                sf.made_reduced += 1;
                p.backdrop(b);
                // The rows of the part this paint wants (as a hit finds them).
                const r0: usize = @intFromFloat(std.math.clamp(@floor(k.part[0] - sy0), 0, @as(f64, @floatFromInt(lh))));
                const r1: usize = @intFromFloat(std.math.clamp(@ceil(k.part[1] - sy0), 0, @as(f64, @floatFromInt(lh))));
                if (r1 <= r0) return;
                r.rows(scratch, r0, r1, black[0 .. (r1 - r0) * lw]) catch return;
                return p.composite(b, inv, .{ cx0, cy0, cx1, cy1 }, black[0 .. (r1 - r0) * lw], null, lw, lh, sx0, sy0, r0);
            };
            {
                const fsp = p.timed(.filters);
                defer fsp.end();
                filter.apply(scratch, .{ .px = black, .w = lw, .h = lh }, fl, b.style.color, .transparent) catch {
                    if (p.opts.notes) |n| n.filters_dropped += 1;
                };
            }
            if (keep) |k| if (!k.reduced) if (p.opts.surfaces) |sf| if (lw * lh == k.len and sf.room(k.len)) {
                const kept = sf.take(lw * lh);
                @memcpy(kept, black);
                sf.entries[sf.n] = .{ .node = k.node, .key = k.key, .x = sx0, .y = sy0 + p.scroll, .w = lw, .h = lh, .px = kept, .at = sf.top - kept.len, .used = sf.epoch };
                sf.n += 1;
                sf.made += 1;
            };
        }
        p.backdrop(b);
        return p.composite(b, inv, .{ cx0, cy0, cx1, cy1 }, black, white, lw, lh, sx0, sy0, 0);
    }

    /// What a kept surface is a rendering of: the element's box, its
    /// style (the interned pointer), the layout, and the surface's
    /// place and size in document coordinates.
    fn surfaceKey(l: *const Layout, b: *const Box, x: f64, y: f64, w: f64, h: f64) u64 {
        var hs = std.hash.Wyhash.init(0);
        for ([_]f64{ b.x, b.y, b.w, b.h, x, y, w, h }) |v| hs.update(std.mem.asBytes(&v));
        hs.update(std.mem.asBytes(&@intFromPtr(b.style)));
        hs.update(std.mem.asBytes(&@intFromPtr(l)));
        return hs.final();
    }

    /// A layer onto the canvas: each destination pixel in [d0, d1)
    /// mapped back through the inverse transform to the layer (at
    /// `ox`, `oy` in painter space), there sampled at the nearest pixel,
    /// cut by the clip shape, scaled by the opacity. The layer is a
    /// premultiplied surface, or (with `white`) the pair of renders.
    fn composite(p: *Painter, b: *const Box, inv: Affine, d: [4]f64, black: []const u32, white: ?[]const u32, lw: usize, lh: usize, ox: f64, oy: f64, row0: usize) void {
        const opacity = b.style.opacity;
        const clipped = b.style.clip_path != .none;
        const sx0 = ox;
        const sy0 = oy;
        // No turn or scale (the common case: an opacity, a filter, a
        // translation): each row maps to one layer row, the clip's rows
        // and columns are found once, and the pixels are read and
        // written in place — the same arithmetic per pixel as the
        // general loop below, so the two agree to the bit.
        if (inv[0] == 1 and inv[1] == 0 and inv[2] == 0 and inv[3] == 1 and p.canvas.offset_y == 0)
            return p.compositeRows(b, d, black, white, lw, lh, sx0, sy0, inv[4], inv[5], opacity, row0, clipped);
        var y = d[1];
        while (y < d[3]) : (y += 1) {
            var x = d[0];
            while (x < d[2]) : (x += 1) {
                const s = apply(inv, x + 0.5, y + 0.5);
                const u = s[0] - sx0;
                const v = s[1] - sy0;
                if (u < 0 or v < 0 or u >= @as(f64, @floatFromInt(lw)) or v >= @as(f64, @floatFromInt(lh))) continue;
                if (clipped and !clipInside(b, s[0], s[1] + p.scroll)) continue;
                const vi: usize = @intFromFloat(v);
                if (vi < row0 or vi - row0 >= black.len / lw) continue;
                const i = (vi - row0) * lw + @as(usize, @intFromFloat(u));
                const bl = black[i];
                const a = if (white) |wh| blk: {
                    var diff: u32 = 0;
                    inline for (.{ 0, 8, 16 }) |shf| diff += ((wh[i] >> shf) & 0xff) -| ((bl >> shf) & 0xff);
                    break :blk 1 - @as(f64, @floatFromInt(diff)) / (3 * 255);
                } else @as(f64, @floatFromInt(bl >> 24)) / 255;
                if (a <= 0.002) continue;
                var fg: u32 = 0;
                inline for (.{ 0, 8, 16 }) |shf| {
                    const c = @as(f64, @floatFromInt((bl >> shf) & 0xff)) / a;
                    fg |= @as(u32, @intFromFloat(@min(255, @round(c)))) << shf;
                }
                const cov = @min(1, a * opacity);
                p.canvas.blend(@intFromFloat(x - p.dx), @intFromFloat(y), fg, @intFromFloat(@round(cov * 255)));
            }
        }
    }

    /// `composite` for a layer moved but not turned or scaled (and not
    /// cut by a clip path): row by row, the layer's row and the clip's
    /// columns found once a row. The per-pixel arithmetic is the general
    /// loop's, written out (`s = x + 0.5 + tx` is what the identity's
    /// `apply` computes), so both make the same pixels.
    fn compositeRows(p: *Painter, b: *const Box, d: [4]f64, black: []const u32, white: ?[]const u32, lw: usize, lh: usize, sx0: f64, sy0: f64, tx: f64, ty: f64, opacity: f64, row0: usize, clipped: bool) void {
        const c = p.canvas;
        const lwf: f64 = @floatFromInt(lw);
        const lhf: f64 = @floatFromInt(lh);
        const cx0 = c.clip_x0;
        const cx1 = @min(c.clip_x1, c.w);
        const cy0 = c.clip_y0;
        const cy1 = @min(c.clip_y1, c.h);
        const opaque_layer = opacity >= 1;
        var y = d[1];
        while (y < d[3]) : (y += 1) {
            const v = ((y + 0.5) + ty) - sy0;
            if (v < 0 or v >= lhf) continue;
            if (y < 0) continue;
            const cy: usize = @intFromFloat(y);
            if (cy < cy0 or cy >= cy1) continue;
            const vi: usize = @intFromFloat(v);
            if (vi < row0 or vi - row0 >= black.len / lw) continue;
            const lrow = (vi - row0) * lw;
            const crow = c.px + cy * c.w;
            var x = d[0];
            while (x < d[2]) : (x += 1) {
                const s0 = (x + 0.5) + tx;
                const u = s0 - sx0;
                if (u < 0 or u >= lwf) continue;
                if (clipped and !clipInside(b, s0, ((y + 0.5) + ty) + p.scroll)) continue;
                const xc = x - p.dx;
                if (xc < 0) continue;
                const cx: usize = @intFromFloat(xc);
                if (cx < cx0 or cx >= cx1) continue;
                const i = lrow + @as(usize, @intFromFloat(u));
                const bl = black[i];
                // An opaque pixel of a layer at full opacity: the colour
                // itself (what the arithmetic below makes of a = 1: c / 1
                // rounds to c, coverage 255 writes it), and a clear one of
                // a premultiplied surface nothing.
                if (white) |wh| {
                    if (opaque_layer and wh[i] == bl) {
                        crow[cx] = c.solid(bl & 0xffffff);
                        continue;
                    }
                } else {
                    const a8 = bl >> 24;
                    if (a8 == 0) continue;
                    if (opaque_layer and a8 == 255) {
                        crow[cx] = c.solid(bl & 0xffffff);
                        continue;
                    }
                }
                const a = if (white) |wh| blk: {
                    var diff: u32 = 0;
                    inline for (.{ 0, 8, 16 }) |shf| diff += ((wh[i] >> shf) & 0xff) -| ((bl >> shf) & 0xff);
                    break :blk 1 - @as(f64, @floatFromInt(diff)) / (3 * 255);
                } else @as(f64, @floatFromInt(bl >> 24)) / 255;
                if (a <= 0.002) continue;
                var fg: u32 = 0;
                inline for (.{ 0, 8, 16 }) |shf| {
                    const ch = @as(f64, @floatFromInt((bl >> shf) & 0xff)) / a;
                    fg |= @as(u32, @intFromFloat(@min(255, @round(ch)))) << shf;
                }
                const cov: u32 = @intFromFloat(@round(@min(1, a * opacity) * 255));
                if (cov == 0) continue;
                const at = &crow[cx];
                if (cov >= 255) {
                    at.* = c.solid(fg);
                    continue;
                }
                at.* = Canvas.blendWord(at.*, fg, cov, c.alpha);
            }
        }
    }

    /// A layer painted without its effect (no scratch, or too large):
    /// clipped as anything in its place is; a filter that is lost so is
    /// counted for the host to report.
    fn plainFallback(p: *Painter, id: BoxId, pixels: usize) Error!void {
        const st = p.l.get(id).style;
        if (p.opts.notes) |n| if (st.filter.len > 0 or st.backdrop_filter.len > 0) {
            n.filters_dropped += 1;
            n.dropped_pixels = @max(n.dropped_pixels, pixels);
        };
        return p.paintPlain(id);
    }

    /// `backdrop-filter` (Filter Effects 2 §3): what is painted behind
    /// the box, in its border box (rounded with its corners), run
    /// through the functions and put back, before the box paints. The
    /// backdrop is what this canvas holds under it — a layer's own
    /// buffer when the box is inside one, which is the spec's Backdrop
    /// Root (§3.1). Read inside the canvas's clip only (what is outside
    /// may be the box's own last frame); a blur extends the edge pixels
    /// past that (`Edge.clamp`), as Chrome extends a backdrop's edges.
    /// A transformed box's backdrop is taken under its untransformed
    /// border box.
    fn backdrop(p: *Painter, b: *const Box) void {
        const fl = b.style.backdrop_filter;
        if (fl.len == 0 or filter.isIdentity(fl)) return;
        // Over a clear canvas there is no backdrop to filter, and what it
        // puts back is opaque where the page's is not: a layer painted
        // once for its alpha cannot hold this (the caller paints it twice).
        if (p.canvas.alpha) if (p.opts.notes) |n| {
            n.alpha_lost += 1;
        };
        const cb = p.clipBounds(b.x, b.y, b.w, b.h);
        if (cb.x1 <= cb.x0 or cb.y1 <= cb.y0) return;
        const x0: usize = @intFromFloat(cb.x0);
        const y0: usize = @intFromFloat(cb.y0);
        const w: usize = @intFromFloat(cb.x1 - cb.x0);
        const h: usize = @intFromFloat(cb.y1 - cb.y0);
        const scratch = p.opts.scratch orelse {
            if (p.opts.notes) |n| n.filters_dropped += 1;
            return;
        };
        if (w * h > layer_max_pixels) {
            if (p.opts.notes) |n| {
                n.filters_dropped += 1;
                n.dropped_pixels = @max(n.dropped_pixels, w * h);
            }
            return;
        }
        const surf = allocPx(scratch, w * h) orelse {
            if (p.opts.notes) |n| n.filters_dropped += 1;
            return;
        };
        defer freePx(scratch, surf);
        const c = p.canvas;
        for (0..h) |r| for (0..w) |k| {
            surf[r * w + k] = 0xff000000 | (c.px[(y0 + r) * c.w + x0 + k] & 0xffffff);
        };
        {
            const fsp = p.timed(.filters);
            defer fsp.end();
            filter.apply(scratch, .{ .px = surf, .w = w, .h = h }, fl, b.style.color, .clamp) catch {
                if (p.opts.notes) |n| n.filters_dropped += 1;
                return;
            };
        }
        const radii = p.radiiOf(b);
        const rounded = radii[0] > 0 or radii[1] > 0 or radii[2] > 0 or radii[3] > 0;
        const op = b.style.opacity;
        for (0..h) |r| for (0..w) |k| {
            var cov: f64 = op;
            if (rounded) cov *= roundCover(b.x - p.dx, b.y - p.scroll, b.w, b.h, radii, @floatFromInt(x0 + k), @floatFromInt(y0 + r));
            if (cov <= 0) continue;
            const v = surf[r * w + k];
            const a = v >> 24;
            if (a == 0) continue;
            // Unpremultiplied for the blend (a backdrop stays opaque but
            // for `opacity()` among the functions).
            var fg: u32 = 0;
            inline for (.{ 0, 8, 16 }) |shf| {
                const ch: u32 = @min(255, (((v >> shf) & 0xff) * 255 + a / 2) / a);
                fg |= ch << shf;
            }
            const at = &c.px[(y0 + r) * c.w + x0 + k];
            at.* = mixWords(at.*, fg, cov * @as(f64, @floatFromInt(a)) / 255);
        };
    }

    fn paintPlain(p: *Painter, id: BoxId) Error!void {
        const b = p.l.get(id);
        if (b.style.display == .none) return;
        if (b.kind == .text or b.kind == .br) return;
        // A control paints itself — except a `button` element, whose
        // face is its style and whose content is laid out like any box's.
        if (b.node) |n| if (controlOf(p.l.doc, n)) |kind| if (!p.l.doc.isHtml(n, "button")) {
            p.control(b, n, kind);
            p.outline(b.x, b.y, b.w, b.h, p.radiiOf(b), b.style);
            return;
        };
        // A relatively positioned inline box, painted from its unit's
        // layer: its fragments in the lines of the block that holds it.
        if (b.kind == .inline_box) return p.paintInlineUnit(id);
        // A frame: its background and borders, then its document in its
        // content box (the host's), clipped to it and to its corners.
        if (b.node) |n| if (p.opts.frames) |fr| if (p.l.doc.isHtml(n, "iframe")) return p.paintFrame(b, id, n, fr);
        // A picture (an `img`, an `object` whose data decoded, an inline
        // `svg`): its background and borders as any box's, then the
        // picture in its content box, and no children.
        var picture_bm: ?layout.Bitmap = null;
        if (b.node) |n| if (p.l.doc.isHtml(n, "img") or p.l.doc.isHtml(n, "object") or (p.l.doc.get(n).namespace == .svg and std.mem.eql(u8, p.l.doc.get(n).name, "svg"))) {
            if (p.l.images) |imgs| if (imgs.get(n)) |bm| {
                picture_bm = bm;
            };
        };
        // Backgrounds and borders on the border box (the root's are the
        // canvas's), then the picture, or the content in the order CSS
        // paints a stacking context's flow (Appendix E): every block's
        // background first, then the floats, then the inline content —
        // so a float covers the blocks beside it and text and atomics
        // paint over the float (Acid2's eyes: an object in a line sits
        // on a float, 2026-10-07).
        // A sticky box paints at its stuck offset, everything in it too.
        const saved_scroll = p.scroll;
        defer p.scroll = saved_scroll;
        if (b.style.position == .sticky) p.scroll -= layout.stickyOffset(p.l, id, p.scroll + p.opts.view_top);
        // A backdrop filter works on what is behind the box, before the
        // box paints (in a layer, `paintLayered` does it on the canvas
        // the layer goes onto).
        if (p.layer_root == null or p.layer_root.? != id) p.backdrop(b);
        if (b.kind != .root and (b.kind != .inline_box or picture_bm != null) and b.kind != .anon_block) p.paintSelf(b, id);
        if (picture_bm) |bm| {
            {
                const save = p.roundClipReplaced(b);
                defer if (save) |sv| p.roundClipEnd(sv);
                p.picture(b, bm);
            }
            p.outline(b.x, b.y, b.w, b.h, p.radiiOf(b), b.style);
            return;
        }
        const saved = p.canvas;
        p.clipTo(b);
        p.paintClipped(id) catch |e| {
            p.canvas = saved;
            return e;
        };
        // The outline over the content, outside the box's own clip.
        p.canvas = saved;
        if (b.kind != .root and b.kind != .anon_block) p.boxOutline(b, id);
    }

    /// An `<iframe>` with the host's frames: its own background and
    /// borders, then the frame's document painted by the host into the
    /// content box (`Frames`), under the box's rounded corners as a
    /// picture is; its outline over all. A sticky one is where it sticks.
    fn paintFrame(p: *Painter, b: *const Box, id: BoxId, node: NodeId, fr: Frames) Error!void {
        const saved_scroll = p.scroll;
        defer p.scroll = saved_scroll;
        if (b.style.position == .sticky) p.scroll -= layout.stickyOffset(p.l, id, p.scroll + p.opts.view_top);
        if (p.layer_root == null or p.layer_root.? != id) p.backdrop(b);
        p.paintSelf(b, id);
        const cx = b.x + b.border[3] + b.padding[3] - p.dx;
        const cy = b.y + b.border[0] + b.padding[0] - p.scroll;
        const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
        const ch = b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
        if (cw > 0 and ch > 0) {
            const saved = p.canvas;
            defer p.canvas = saved;
            // Whole pixels: the frame's document is painted unscaled.
            const x0 = @round(cx);
            const y0 = @round(cy);
            const x1 = x0 + @round(cw);
            const y1 = y0 + @round(ch);
            p.canvas.clip_x0 = @max(p.canvas.clip_x0, px(x0));
            p.canvas.clip_y0 = @max(p.canvas.clip_y0, px(y0));
            p.canvas.clip_x1 = @min(p.canvas.clip_x1, px(@max(0, x1)));
            p.canvas.clip_y1 = @min(p.canvas.clip_y1, px(@max(0, y1)));
            if (p.canvas.clip_x1 > p.canvas.clip_x0 and p.canvas.clip_y1 > p.canvas.clip_y0) {
                const save = p.roundClipReplaced(b);
                defer if (save) |sv| p.roundClipEnd(sv);
                try fr.paint(fr.ctx, p.l, node, &p.canvas, x0, y0, @round(cw), @round(ch), p.opts);
            }
        }
        p.outline(b.x, b.y, b.w, b.h, p.radiiOf(b), b.style);
    }

    /// A relatively positioned (or sticky) inline box as a unit of its
    /// block's positioned layer (CSS 2.1 Appendix E, step 8): its
    /// backgrounds, then the text and atomics inside it, then its
    /// outlines — the fragments of the holding block's lines that are
    /// it or inside it, which the flow passed over.
    fn paintInlineUnit(p: *Painter, id: BoxId) Error!void {
        var holder = p.l.get(id).parent orelse return;
        while (p.l.get(holder).kind == .inline_box) holder = p.l.get(holder).parent orelse return;
        // Its outline reaches past its line (the portal's button: 25 px),
        // and a band may hold the outline alone.
        const ust = p.l.get(id).style;
        const reach = if (ust.outlineWidth() == 0) 0 else ust.outlineWidth() + @max(0, ust.outline_offset);
        for (p.l.get(holder).lines.items) |ln| {
            if (ln.y + ln.h + reach - p.scroll <= @as(f64, @floatFromInt(p.canvas.clip_y0)) or ln.y - reach - p.scroll >= @as(f64, @floatFromInt(p.canvas.clip_y1))) {
                if (!p.glyphsReach(ln)) continue;
            }
            const lo = ln.first_frag;
            const hi = ln.first_frag + ln.frag_count;
            for (lo..hi) |fi| {
                const f = p.l.fragments.get(fi);
                if (f.kind == .inline_span and within(p.l, f.box, id)) p.inlineSpan(f.*);
            }
            for (lo..hi) |fi| {
                const f = p.l.fragments.get(fi);
                if (!within(p.l, f.box, id)) continue;
                switch (f.kind) {
                    .text, .marker => p.text(f.*),
                    .atomic => try p.paintBox(f.box),
                    else => {},
                }
            }
            for (lo..hi) |fi| {
                const f = p.l.fragments.get(fi);
                if (f.kind == .inline_span and within(p.l, f.box, id)) p.outline(f.x, f.y, f.w, f.h, .{ 0, 0, 0, 0 }, p.l.get(f.box).style);
            }
        }
    }

    /// A box's outline (CSS UI 4 §4.1): a band `outline-width` wide
    /// outside its border box, `outline-offset` away, over everything
    /// the box painted; it takes no room. Rounded with the box's corners
    /// (the radii grown by the distance), as browsers draw it; dotted and
    /// dashed draw solid, as borders do here.
    fn outline(p: *const Painter, x: f64, y: f64, w: f64, h: f64, radii: [4]f64, st: *const style.Computed) void {
        const ow = st.outlineWidth();
        if (ow <= 0) return;
        const c = st.outline_color orelse st.color;
        if (c.a <= 0) return;
        const o = st.outline_offset;
        const ix = x - o;
        const iy = y - o;
        const iw = w + 2 * o;
        const ih = h + 2 * o;
        if (iw <= 0 or ih <= 0) return;
        const rounded = radii[0] > 0 or radii[1] > 0 or radii[2] > 0 or radii[3] > 0;
        if (!rounded and c.a >= 1) {
            const word = c.word();
            p.fill(ix - ow, iy - ow, iw + 2 * ow, ow, word);
            p.fill(ix - ow, iy + ih, iw + 2 * ow, ow, word);
            p.fill(ix - ow, iy, ow, ih, word);
            p.fill(ix + iw, iy, ow, ih, word);
            return;
        }
        var outer: [4]f64 = undefined;
        var inner: [4]f64 = undefined;
        for (0..4) |k| {
            outer[k] = if (radii[k] > 0) @max(0, radii[k] + o + ow) else 0;
            inner[k] = if (radii[k] > 0) @max(0, radii[k] + o) else 0;
        }
        p.roundRect(ix - ow, iy - ow, iw + 2 * ow, ih + 2 * ow, outer, .{ ix, iy, iw, ih, inner[0], inner[1], inner[2], inner[3] }, c);
    }

    /// A box's content, as a unit: its positioned layer's negative
    /// z-indexes, its flow in the three phases, then the rest of the
    /// layer (CSS 2.1 Appendix E) — scrolled by its offset when it is a
    /// scroll container — then its scrollbar. The layer holds the
    /// relatively positioned and sticky boxes in its flow (each a unit
    /// of its own, not descended into), and the absolutely positioned
    /// boxes this box clips, or every unclipped one for the root.
    fn paintContent(p: *Painter, id: BoxId) Error!void {
        const b = p.l.get(id);
        const saved_scroll = p.scroll;
        defer p.scroll = saved_scroll;
        p.scroll += b.scroll_top;
        // Scrolled across: the content's document x is further left on
        // the canvas (`dx` is the document x of the canvas's left edge).
        const saved_dx = p.dx;
        defer p.dx = saved_dx;
        p.dx += b.scroll_left;
        // Given back after (last in, first out: the layout's arenas take
        // back their latest block). Until 2026-12-19 it never was, and
        // every paint left each unit's list in the layout's arena — on
        // the page, a scroll's worth of steps grew it for nothing.
        var layer: std.ArrayList(Layered) = .empty;
        defer layer.deinit(p.l.a);
        const gsp = p.timed(.gather);
        try p.collectLayer(id, &layer);
        // An absolutely positioned box no clip holds paints in the
        // stacking context it is in (CSS 2.1 Appendix E): a positioned
        // ancestor with a z-index paints it with its own content, above
        // that content's backgrounds — not the root, beneath it (a
        // fixed header with `z-index` hid its absolutely placed search
        // bar under its own background, 2026-12-17).
        if (b.kind == .root) {
            for (p.l.absolutes.items) |ab| if (p.gathered(ab.box) and layout.clipAncestor(p.l, ab.box) == null and stackingParent(p.l, ab.box) == null) try layer.append(p.l.a, .{ .box = ab.box, .z = zOf(p.l, ab.box) });
        } else {
            if (layout.clipsOverflow(b) or layout.isLayerBox(b)) {
                for (p.l.absolutes.items) |ab| if (p.gathered(ab.box) and layout.clipAncestor(p.l, ab.box) == id) try layer.append(p.l.a, .{ .box = ab.box, .z = zOf(p.l, ab.box) });
            }
            if (zBox(p.l, id)) {
                for (p.l.absolutes.items) |ab| if (p.gathered(ab.box) and layout.clipAncestor(p.l, ab.box) == null and stackingParent(p.l, ab.box) == id) try layer.append(p.l.a, .{ .box = ab.box, .z = zOf(p.l, ab.box) });
            }
        }
        sorted.stable(Layered, layer.items, {}, layerBelow);
        gsp.end();
        var i: usize = 0;
        while (i < layer.items.len and layer.items[i].z < 0) : (i += 1) try p.paintPositioned(layer.items[i].box);
        try p.paintFlow(id, .backgrounds);
        try p.paintFlow(id, .floats);
        try p.paintFlow(id, .inlines);
        while (i < layer.items.len) : (i += 1) try p.paintPositioned(layer.items[i].box);
        p.scroll = saved_scroll;
        p.dx = saved_dx;
        if (layout.isScrollContainer(b)) p.scrollbar(b, id);
    }

    /// A box's content inside its clip (`clipTo` has narrowed the
    /// canvas to the padding box): when the box clips its overflow and
    /// has rounded corners, the clip is rounded too (CSS Backgrounds 3
    /// §5.3: the padding edge's curve, the outer radius less the
    /// border), anti-aliased as the box's own corners are. The corner
    /// squares are kept before the content paints and mixed back after
    /// by how much of each pixel lies outside the curve: what paints
    /// over a pixel is linear in the pixel, so keeping `c` of the new
    /// value and `1 - c` of the old is the content clipped by a
    /// coverage of `c`, whatever the content was — a transformed,
    /// translucent or filtered layer, a picture, text. Without scratch
    /// memory for the squares the clip stays square.
    fn paintClipped(p: *Painter, id: BoxId) Error!void {
        const b = p.l.get(id);
        const save = p.roundClipBegin(b);
        defer if (save) |sv| p.roundClipEnd(sv);
        try p.paintContent(id);
    }

    const CornerSave = struct {
        /// The clip's rounded rect in canvas pixels, and its radii.
        x: f64,
        y: f64,
        w: f64,
        h: f64,
        r: [4]f64,
        /// Each corner's square of canvas pixels: x0, y0, x1, y1.
        rects: [4][4]usize,
        pix: []u32,
    };

    fn roundClipBegin(p: *Painter, b: *const Box) ?CornerSave {
        const sp_ = p.timed(.rounded);
        defer sp_.end();
        if (b.kind == .root or !layout.clipsOverflow(b)) return null;
        // A clip on one axis only (`overflow-x: clip`) is not rounded.
        const axes = layout.clipAxes(b.style);
        if (!axes[0] or !axes[1]) return null;
        // A clip reaching past the padding box (`overflow-clip-margin`)
        // stays square.
        if (layout.clipsAtEdge(b.style) and (b.style.overflow_clip_margin != 0 or b.style.overflow_clip_box != .padding_box)) return null;
        const outer = p.radiiOf(b);
        if (outer[0] <= 0 and outer[1] <= 0 and outer[2] <= 0 and outer[3] <= 0) return null;
        const bd = b.border;
        // The padding edge's radii: the outer less the wider border at
        // the corner (circular, as the painter's corners are).
        const r: [4]f64 = .{
            @max(0, outer[0] - @max(bd[3], bd[0])),
            @max(0, outer[1] - @max(bd[1], bd[0])),
            @max(0, outer[2] - @max(bd[1], bd[2])),
            @max(0, outer[3] - @max(bd[3], bd[2])),
        };
        const x = b.x + bd[3] - p.dx;
        const y = b.y + bd[0] - p.scroll;
        const w = b.w - bd[1] - bd[3];
        const h = b.h - bd[0] - bd[2];
        return p.roundClipAt(x, y, w, h, r);
    }

    /// A replaced box's content is trimmed to its content edge's curve,
    /// whatever its `overflow` (CSS Backgrounds 3 §5.3): a round avatar
    /// is `border-radius: 50%` on an `img`, square until now.
    fn roundClipReplaced(p: *Painter, b: *const Box) ?CornerSave {
        const outer = p.radiiOf(b);
        if (outer[0] <= 0 and outer[1] <= 0 and outer[2] <= 0 and outer[3] <= 0) return null;
        const bd = b.border;
        const pd = b.padding;
        const r: [4]f64 = .{
            @max(0, outer[0] - @max(bd[3] + pd[3], bd[0] + pd[0])),
            @max(0, outer[1] - @max(bd[1] + pd[1], bd[0] + pd[0])),
            @max(0, outer[2] - @max(bd[1] + pd[1], bd[2] + pd[2])),
            @max(0, outer[3] - @max(bd[3] + pd[3], bd[2] + pd[2])),
        };
        return p.roundClipAt(b.x + bd[3] + pd[3] - p.dx, b.y + bd[0] + pd[0] - p.scroll, b.w - bd[1] - bd[3] - pd[1] - pd[3], b.h - bd[0] - bd[2] - pd[0] - pd[2], r);
    }

    fn roundClipAt(p: *Painter, x: f64, y: f64, w: f64, h: f64, r: [4]f64) ?CornerSave {
        const scratch = p.opts.scratch orelse return null;
        if (w <= 0 or h <= 0) return null;
        const c = p.canvas;
        const cx0: f64 = @floatFromInt(c.clip_x0);
        const cy0: f64 = @floatFromInt(c.clip_y0);
        const cx1: f64 = @floatFromInt(@min(c.clip_x1, c.w));
        const cy1: f64 = @floatFromInt(@min(c.clip_y1, c.h));
        var sv: CornerSave = .{ .x = x, .y = y, .w = w, .h = h, .r = r, .rects = undefined, .pix = &.{} };
        var total: usize = 0;
        for (0..4) |k| {
            const rk = r[k];
            const left = k == 0 or k == 3;
            const top = k == 0 or k == 1;
            const fx0 = if (left) x else x + w - rk;
            const fy0 = if (top) y else y + h - rk;
            const x0 = @max(cx0, @floor(fx0));
            const y0 = @max(cy0, @floor(fy0));
            const x1 = @min(cx1, @ceil(fx0 + rk));
            const y1 = @min(cy1, @ceil(fy0 + rk));
            if (rk <= 0 or x1 <= x0 or y1 <= y0) {
                sv.rects[k] = .{ 0, 0, 0, 0 };
                continue;
            }
            sv.rects[k] = .{ @intFromFloat(x0), @intFromFloat(y0), @intFromFloat(x1), @intFromFloat(y1) };
            total += (sv.rects[k][2] - sv.rects[k][0]) * (sv.rects[k][3] - sv.rects[k][1]);
        }
        if (total == 0) return null;
        sv.pix = allocPx(scratch, total) orelse return null;
        var i: usize = 0;
        for (sv.rects) |rc| for (rc[1]..rc[3]) |py| for (rc[0]..rc[2]) |px_| {
            sv.pix[i] = c.px[py * c.w + px_];
            i += 1;
        };
        return sv;
    }

    fn roundClipEnd(p: *Painter, sv: CornerSave) void {
        const sp_ = p.timed(.rounded);
        defer sp_.end();
        const c = p.canvas;
        var i: usize = 0;
        for (sv.rects) |rc| for (rc[1]..rc[3]) |py| for (rc[0]..rc[2]) |px_| {
            const before = sv.pix[i];
            i += 1;
            const cov = roundCover(sv.x, sv.y, sv.w, sv.h, sv.r, @floatFromInt(px_), @floatFromInt(py));
            if (cov >= 1) continue;
            const at = &c.px[py * c.w + px_];
            if (cov <= 0) {
                at.* = before;
                continue;
            }
            at.* = mixWordsA(before, at.*, cov, c.alpha);
        };
        if (p.opts.scratch) |scratch| freePx(scratch, sv.pix);
    }

    /// The relatively positioned and sticky block-level boxes of a
    /// unit's flow: the subtree, not entering another unit (a float, a
    /// clipping box, or a positioned box, each painting its own).
    fn collectLayer(p: *Painter, id: BoxId, out: *std.ArrayList(Layered)) Error!void {
        return p.collectFlowLayer(id, ownsLayer(p.l, id), out);
    }

    fn collectFlowLayer(p: *Painter, id: BoxId, owner: bool, out: *std.ArrayList(Layered)) Error!void {
        // The relatively positioned inline-level boxes of its lines (each
        // once, the outermost: what is inside paints with it).
        var last: ?BoxId = null;
        for (p.l.get(id).lines.items) |ln| for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
            const f = p.l.fragments.get(fi);
            const u = positionedInline(p.l, f.box) orelse continue;
            if (last == u) continue;
            last = u;
            const seen = for (out.items) |it| {
                if (it.box == u) break true;
            } else false;
            if (!seen) try out.append(p.l.a, .{ .box = u, .z = zOf(p.l, u) });
        };

        // The block-level units: each relatively positioned, sticky,
        // layer or z-indexed box once (not entered: it paints its own),
        // and in a unit that owns its layer the z-indexed boxes inside
        // relatively positioned ones that do not (hoisted, CSS 2.1
        // Appendix E: a `z-index: 10` flex item in a `position: relative`
        // slide paints over the slide's absolutely placed backdrop, which
        // the unit around the slide paints). A unit that does not own
        // its layer leaves those to the one that does.
        for (p.l.get(id).children.items) |c| {
            if (p.inkOutside(c, p.scroll)) continue;
            const cb = p.l.get(c);
            if (cb.isOutOfFlow() or !cb.isBlockLevel()) continue;
            if (zBox(p.l, c)) {
                if (owner) try out.append(p.l.a, .{ .box = c, .z = zOf(p.l, c) });
                continue;
            }
            if (layerUnit(p.l, c)) {
                try out.append(p.l.a, .{ .box = c, .z = zOf(p.l, c) });
                if (owner and !ownsLayer(p.l, c)) try p.hoistFrom(c, out);
                continue;
            }
            if (layout.clipsOverflow(cb)) continue;
            try p.collectFlowLayer(c, owner, out);
        }
    }

    /// The z-indexed boxes in a unit that does not own its layer, for
    /// the unit that does.
    fn hoistFrom(p: *Painter, id: BoxId, out: *std.ArrayList(Layered)) Error!void {
        for (p.l.get(id).children.items) |c| {
            const cb = p.l.get(c);
            if (cb.kind == .text or cb.isOutOfFlow() or !cb.isBlockLevel()) continue;
            if (zBox(p.l, c)) {
                try out.append(p.l.a, .{ .box = c, .z = zOf(p.l, c) });
                continue;
            }
            if (ownsLayer(p.l, c)) continue;
            try p.hoistFrom(c, out);
        }
    }

    /// A scroll container's vertical scrollbar: a thumb at the right
    /// edge of its padding box, when there is anything to scroll.
    fn scrollbar(p: *Painter, b: *const Box, id: BoxId) void {
        const max = layout.scrollMax(p.l, id);
        if (max <= 0) return;
        const inner_h = b.h - b.border[0] - b.border[2];
        const extent = layout.scrollExtent(p.l, id);
        if (extent <= 0 or inner_h <= 0) return;
        const thumb_h = @max(scrollbar_min, @floor(inner_h * inner_h / extent));
        const track_y = b.y + b.border[0];
        const thumb_y = track_y + @floor((inner_h - thumb_h) * (b.scroll_top / max));
        const x = b.x + b.w - b.border[1] - scrollbar_w;
        p.fill(x, thumb_y, scrollbar_w, thumb_h, scrollbar_color);
    }

    const scrollbar_w: f64 = 6;
    const scrollbar_min: f64 = 12;
    const scrollbar_color: u32 = 0x888888;

    /// A box's own background and borders.
    fn paintSelf(p: *Painter, b: *const Box, id: BoxId) void {
        if (b.col_split) return p.paintPieces(b, id);
        defer if (b.multicol) p.columnRules(b, id);
        const radii = p.radiiOf(b);
        const rounded = radii[0] > 0 or radii[1] > 0 or radii[2] > 0 or radii[3] > 0;
        if (!(isHtmlOrBody(p.l, id) and rootBackground(p.l) != null) and !p.maskedBackground(b)) {
            if (b.style.background_color.a > 0) {
                // Rounded or translucent: blended per pixel.
                if (rounded or b.style.background_color.a < 1) p.roundRect(b.x, b.y, b.w, b.h, radii, null, b.style.background_color) else p.fill(b.x, b.y, b.w, b.h, b.style.background_color.word());
            }
            p.backgroundImage(b);
        }
        if (rounded) p.roundBorders(b, radii) else p.borders(b);
    }

    /// A box broken across columns: its background and borders on each
    /// fragment, the top edge on the first and the bottom on the last
    /// (`box-decoration-break: slice`; corners are not rounded).
    fn paintPieces(p: *Painter, b: *const Box, id: BoxId) void {
        for (layout.columnPieces(p.l, id)) |pc| {
            var piece = b.*;
            piece.col_split = false;
            piece.x = b.x + pc.dx;
            piece.y = b.y + pc.dy;
            piece.w = pc.w;
            piece.h = pc.h;
            if (!pc.first) piece.border[0] = 0;
            if (!pc.last) piece.border[2] = 0;
            p.paintSelf(&piece, id);
        }
    }

    /// A box's outline: around each fragment when columns broke it.
    fn boxOutline(p: *const Painter, b: *const Box, id: BoxId) void {
        if (!b.col_split) return p.outline(b.x, b.y, b.w, b.h, p.radiiOf(b), b.style);
        for (layout.columnPieces(p.l, id)) |pc| p.outline(b.x + pc.dx, b.y + pc.dy, pc.w, pc.h, .{ 0, 0, 0, 0 }, b.style);
    }

    /// A multicol container's column rules (CSS Multicol 1 §4.2): in the
    /// middle of each gap between two columns that both hold content,
    /// the columns' height, over the container's background and under
    /// its content. Dotted and dashed draw solid, as borders do.
    fn columnRules(p: *const Painter, b: *const Box, id: BoxId) void {
        const st = b.style;
        const w = st.columnRuleWidth();
        if (w <= 0) return;
        const c = st.column_rule_color orelse st.color;
        if (c.a <= 0) return;
        for (layout.columnRows(p.l, id)) |row| {
            var k: u32 = 1;
            while (k < row.count) : (k += 1) {
                const mid = b.x + row.dx + @as(f64, @floatFromInt(k)) * (row.col_w + row.gap) - row.gap / 2;
                p.fill(mid - w / 2, b.y + row.dy, w, row.h, c.word());
            }
        }
    }

    /// Narrow the canvas's clip to the box's padding box when its
    /// overflow says so (the caller restores the canvas).
    fn clipTo(p: *Painter, b: *const Box) void {
        if (b.kind == .root) return;
        // Per axis: `clip` on one axis leaves the other visible; any
        // other non-visible value makes both clip (CSS Overflow §3.1).
        const axes = layout.clipAxes(b.style);
        const clip_x = axes[0];
        const clip_y = axes[1];
        if (!clip_x and !clip_y) return;
        var x0 = b.x + b.border[3] - p.dx;
        var y0 = b.y + b.border[0] - p.scroll;
        var x1 = x0 + b.w - b.border[1] - b.border[3];
        var y1 = y0 + b.h - b.border[0] - b.border[2];
        if (layout.clipsAtEdge(b.style)) {
            // `overflow-clip-margin`: the clip reaches past the box it
            // names by the margin.
            switch (b.style.overflow_clip_box) {
                .padding_box => {},
                .border_box => {
                    x0 -= b.border[3];
                    y0 -= b.border[0];
                    x1 += b.border[1];
                    y1 += b.border[2];
                },
                .content_box => {
                    x0 += b.padding[3];
                    y0 += b.padding[0];
                    x1 -= b.padding[1];
                    y1 -= b.padding[2];
                },
            }
            const m = b.style.overflow_clip_margin;
            x0 -= m;
            y0 -= m;
            x1 += m;
            y1 += m;
        }
        if (clip_x) {
            p.canvas.clip_x0 = @max(p.canvas.clip_x0, px(@max(0, x0)));
            p.canvas.clip_x1 = @min(p.canvas.clip_x1, px(@max(0, x1)));
        }
        if (clip_y) {
            p.canvas.clip_y0 = @max(p.canvas.clip_y0, px(@max(0, y0)));
            p.canvas.clip_y1 = @min(p.canvas.clip_y1, px(@max(0, y1)));
        }
    }

    const Phase = enum { backgrounds, floats, inlines };

    /// Whether a block-level box paints as one unit at the backgrounds
    /// phase (a control, a picture): its content is not a flow.
    fn isAtomicBlock(p: *const Painter, b: *const Box) bool {
        const n = b.node orelse return false;
        if (controlOf(p.l.doc, n)) |_| if (!p.l.doc.isHtml(n, "button")) return true;
        if (p.l.doc.isHtml(n, "img") or p.l.doc.isHtml(n, "object") or (p.l.doc.get(n).namespace == .svg and std.mem.eql(u8, p.l.doc.get(n).name, "svg"))) {
            if (p.l.images) |imgs| if (imgs.get(n) != null) return true;
        }
        if (p.opts.frames != null and p.l.doc.isHtml(n, "iframe")) return true;
        return false;
    }

    /// One phase of a box's in-flow content: its block descendants'
    /// backgrounds, or the floats among them, or the lines.
    fn paintFlow(p: *Painter, id: BoxId, phase: Phase) Error!void {
        const b = p.l.get(id);
        for (b.children.items) |c| {
            if (p.culled(c)) continue;
            const cb = p.l.get(c);
            if (cb.isFloat()) {
                if (phase == .floats) try p.paintBox(c);
                continue;
            }
            if (cb.isOutOfFlow()) continue;
            if (!cb.isBlockLevel()) continue;
            if (cb.style.visibility != .visible or cb.style.opacity == 0 or cb.style.display == .none) continue;
            // A relatively positioned or sticky box — or a layer box — is
            // in the unit's positioned layer, painted whole after the flow.
            if (layerUnit(p.l, c)) continue;
            if (p.isAtomicBlock(cb)) {
                if (phase == .backgrounds) try p.paintBox(c);
                continue;
            }
            const saved_scroll = p.scroll;
            if (phase == .backgrounds and cb.kind != .anon_block) p.paintSelf(cb, c);
            const saved = p.canvas;
            p.clipTo(cb);
            if (layout.clipsOverflow(cb)) {
                // Its content is a unit of its own: scrolled, clipped,
                // with the positioned boxes it clips — painted whole at
                // the backgrounds phase, since nothing of it may escape
                // to interleave with what is around it.
                if (phase == .backgrounds) try p.paintClipped(c);
            } else {
                try p.paintFlow(c, phase);
            }
            p.canvas = saved;
            p.scroll = saved_scroll;
        }
        if (phase != .inlines) return;
        // Lines: inline backgrounds, then text and atomics in order — a
        // line wholly outside the clip band paints nothing (a band
        // repaint walks every box of the page).
        for (b.lines.items) |ln| {
            if (ln.y + ln.h - p.scroll <= @as(f64, @floatFromInt(p.canvas.clip_y0)) or ln.y - p.scroll >= @as(f64, @floatFromInt(p.canvas.clip_y1))) {
                if (!p.glyphsReach(ln)) continue;
            }
            // What a relatively positioned inline box holds paints with
            // it, in the layer (`paintInlineUnit`), not with the flow.
            for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
                const f = p.l.fragments.get(fi);
                if (f.kind == .inline_span and positionedInline(p.l, f.box) == null) p.inlineSpan(f.*);
            }
            for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
                const f = p.l.fragments.get(fi);
                if (f.kind != .text and f.kind != .marker and f.kind != .atomic) continue;
                if (positionedInline(p.l, f.box) != null) continue;
                switch (f.kind) {
                    .text, .marker => p.text(f.*),
                    .atomic => try p.paintBox(f.box),
                    else => {},
                }
            }
            for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
                const f = p.l.fragments.get(fi);
                if (f.kind == .inline_span and positionedInline(p.l, f.box) == null) p.outline(f.x, f.y, f.w, f.h, .{ 0, 0, 0, 0 }, p.l.get(f.box).style);
            }
        }
    }

    /// Whether a line outside the clip still reaches into it: a glyph
    /// can stand a font size past its line box (a tight line-height),
    /// and a band that missed it left a cut glyph behind (2026-12-15).
    fn glyphsReach(p: *const Painter, ln: layout.Line) bool {
        for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
            const f = p.l.fragments.get(fi);
            switch (f.kind) {
                .text, .marker => if (p.glyphRows(f.*)) return true,
                // An inline-block's content is its own and may stand past
                // the line (the portal's project links: an icon and two
                // lines of text in a box taller than its line; a band
                // below the line box left them unpainted, 2026-12-15).
                // Its ink says how far, else it is painted.
                .atomic => {
                    const ink = p.opts.ink orelse return true;
                    if (f.box >= ink.len) return true;
                    const c = p.canvas;
                    if (!cull.outside(ink[f.box], p.scroll, p.dx, c.clip_x0, c.clip_y0, @min(c.clip_x1, c.w), @min(c.clip_y1, c.h))) return true;
                },
                else => {},
            }
        }
        return false;
    }

    /// Whether a text fragment's glyphs may meet the clip's rows.
    fn glyphRows(p: *const Painter, f: layout.Fragment) bool {
        const fs = layout.glyphReach(p.l.get(f.box).style) - 2;
        const top = f.y - p.scroll;
        return top - fs < @as(f64, @floatFromInt(p.canvas.clip_y1)) and top + f.h + fs > @as(f64, @floatFromInt(p.canvas.clip_y0));
    }

    fn isHtmlOrBody(l: *const Layout, id: BoxId) bool {
        const b = l.get(id);
        const n = b.node orelse return false;
        return l.doc.isHtml(n, "html") or l.doc.isHtml(n, "body");
    }

    fn borders(p: *const Painter, b: *const Box) void {
        const sp_ = p.timed(.borders);
        defer sp_.end();
        const st = b.style;
        for (0..4) |side| {
            const w = b.border[side];
            if (w <= 0) continue;
            // A transparent border takes its room and paints nothing
            // (Acid2's picture frame, 2026-10-07).
            if (st.borderColor(side).a <= 0) continue;
            const c = borderShade(st.borderColor(side), st.border_style[side], side);
            switch (side) {
                0 => p.fillColor(b.x, b.y, b.w, w, c),
                1 => p.fillColor(b.x + b.w - w, b.y, w, b.h, c),
                2 => p.fillColor(b.x, b.y + b.h - w, b.w, w, c),
                else => p.fillColor(b.x, b.y, w, b.h, c),
            }
            if (st.border_style[side] == .double and w >= 3) {
                // A double border is two lines with a gap: paint the
                // middle third in the background (or white).
                const third = w / 3;
                const inner = st.background_color;
                const gap: u32 = if (inner.a > 0) inner.word() else 0xffffff;
                switch (side) {
                    0 => p.fill(b.x, b.y + third, b.w, third, gap),
                    1 => p.fill(b.x + b.w - w + third, b.y, third, b.h, gap),
                    2 => p.fill(b.x, b.y + b.h - w + third, b.w, third, gap),
                    else => p.fill(b.x + third, b.y, third, b.h, gap),
                }
            }
        }
    }

    /// Inset, outset, groove and ridge borders shade their sides; dotted
    /// and dashed paint solid (the pattern is stage 9's).
    fn borderShade(c: color.Color, bs: style.BorderStyle, side: usize) color.Color {
        const top_left = side == 0 or side == 3;
        const dark = switch (bs) {
            .inset, .groove => top_left,
            .outset, .ridge => !top_left,
            else => return c,
        };
        const f: f64 = if (dark) 0.5 else 1.0;
        const lighten = !dark and bs != .inset and bs != .outset;
        var out = c;
        out.r = if (lighten) @min(255, c.r + (255 - c.r) * 0.5) else c.r * f;
        out.g = if (lighten) @min(255, c.g + (255 - c.g) * 0.5) else c.g * f;
        out.b = if (lighten) @min(255, c.b + (255 - c.b) * 0.5) else c.b * f;
        return out;
    }

    /// A rect in a colour that may be translucent: an opaque one filled,
    /// another blended over what is there. A 10% white rule (Reddit's
    /// dividers, `#FFFFFF19`) was filled as solid white (2026-12-17).
    fn fillColor(p: *const Painter, x: f64, y: f64, w: f64, h: f64, c: color.Color) void {
        if (c.a <= 0) return;
        if (c.a >= 1) return p.fill(x, y, w, h, c.word());
        // On the pixels `fill` would cover, not antialiased across two.
        p.roundRect(@floor(x + 0.5), @floor(y + 0.5), @round(w), @round(h), .{ 0, 0, 0, 0 }, null, c);
    }

    /// An inline box's background and borders across one line.
    fn inlineSpan(p: *const Painter, f: layout.Fragment) void {
        const b = p.l.get(f.box);
        const st = b.style;
        p.fillColor(f.x, f.y, f.w, f.h, st.background_color);
        const opens = std.mem.indexOfScalar(u8, f.text, 'o') != null;
        const closes = std.mem.indexOfScalar(u8, f.text, 'c') != null;
        if (b.border[0] > 0) p.fillColor(f.x, f.y, f.w, b.border[0], st.borderColor(0));
        if (b.border[2] > 0) p.fillColor(f.x, f.y + f.h - b.border[2], f.w, b.border[2], st.borderColor(2));
        if (opens and b.border[3] > 0) p.fillColor(f.x, f.y, b.border[3], f.h, st.borderColor(3));
        if (closes and b.border[1] > 0) p.fillColor(f.x + f.w - b.border[1], f.y, b.border[1], f.h, st.borderColor(1));
    }

    fn bullet(p: *const Painter, f: layout.Fragment, st: *const style.Computed) bool {
        const kind = bulletKind(f.text) orelse return false;
        const size = @max(3, @round(st.font_size * 0.36));
        // Whole pixels: a small shape is crisper on the grid.
        // Half an em before the marker's end (where the text starts: at
        // its left in a right-to-left list).
        const x = if (f.level & 1 == 1) @round(@min(f.x + f.w - size, f.x + st.font_size * 0.5)) else @round(@max(f.x, f.x + f.w - st.font_size * 0.5 - size));
        const y = @round(f.baseline - st.font_size * 0.32 - size / 2);
        const r = size / 2;
        if (kind == 'r' or kind == 'v') {
            // A summary's disclosure triangle, as Chrome draws it: about
            // half an em, on the text's middle, half an em before it.
            const t = @round(st.font_size * 0.5);
            const tx = if (f.level & 1 == 1) f.x + f.w - t else f.x;
            const ty = @round(f.baseline - st.font_size * 0.36 - t / 2);
            if (kind == 'r') p.triangle(.{ tx, ty }, .{ tx + t * 0.87, ty + t / 2 }, .{ tx, ty + t }, st.color) else p.triangle(.{ tx, ty + t * 0.07 }, .{ tx + t, ty + t * 0.07 }, .{ tx + t / 2, ty + t * 0.94 }, st.color);
            return true;
        }
        switch (kind) {
            'd' => p.roundRect(x, y, size, size, .{ r, r, r, r }, null, st.color),
            'c' => p.roundRect(x, y, size, size, .{ r, r, r, r }, .{ x + 1, y + 1, size - 2, size - 2, r - 1, r - 1, r - 1, r - 1 }, st.color),
            else => p.roundRect(x, y, size, size, .{ 0, 0, 0, 0 }, null, st.color),
        }
        return true;
    }

    /// A box's corner radii in pixels (a percentage of its width),
    /// shrunk together when two would overlap along a side.
    fn radiiOf(p: *const Painter, b: *const Box) [4]f64 {
        _ = p;
        var r: [4]f64 = undefined;
        for (0..4) |i| r[i] = @max(0, switch (b.style.border_radius[i]) {
            .px => |x| x,
            .percent => |pc| b.w * pc / 100,
            .calc => |m| m.of(b.w),
        });
        const sums = [_]f64{ r[0] + r[1], r[1] + r[2], r[2] + r[3], r[3] + r[0] };
        const lens = [_]f64{ b.w, b.h, b.w, b.h };
        var f: f64 = 1;
        for (sums, lens) |sum, len| if (sum > len and sum > 0) {
            f = @min(f, len / sum);
        };
        for (&r) |*x| x.* *= f;
        return r;
    }

    /// How much of the pixel at (px_, py_) a rounded rect covers: exact
    /// inside, a one-pixel feather across a corner's arc. The arcs are
    /// asked first, also of a pixel whose centre is outside the rect: a
    /// box ending at a fractional x (Google's pill button at 1829.3) had
    /// its last, partly covered column filled at its whole height, a
    /// faint line beside the pill (2026-12-15).
    fn roundCover(x: f64, y: f64, w: f64, h: f64, r: [4]f64, px_: f64, py_: f64) f64 {
        const cx = px_ + 0.5;
        const cy = py_ + 0.5;
        const corners = [_][3]f64{ .{ x + r[0], y + r[0], r[0] }, .{ x + w - r[1], y + r[1], r[1] }, .{ x + w - r[2], y + h - r[2], r[2] }, .{ x + r[3], y + h - r[3], r[3] } };
        for (corners, 0..) |c, i| {
            if (c[2] <= 0) continue;
            const in_x = if (i == 0 or i == 3) cx < c[0] else cx > c[0];
            const in_y = if (i == 0 or i == 1) cy < c[1] else cy > c[1];
            if (in_x and in_y) {
                const d = @sqrt((cx - c[0]) * (cx - c[0]) + (cy - c[1]) * (cy - c[1])) - c[2];
                return std.math.clamp(0.5 - d, 0, 1);
            }
        }
        const ox = @min(1, @min(cx - x + 0.5, x + w - cx + 0.5));
        const oy = @min(1, @min(cy - y + 0.5, y + h - cy + 0.5));
        return @max(0, ox) * @max(0, oy);
    }

    /// A document rect's pixel rows and columns inside the canvas and its
    /// clip: [y0, y1) canvas rows, [x0, x1) columns.
    fn clipBounds(p: *const Painter, x: f64, y: f64, w: f64, h: f64) struct { x0: f64, x1: f64, y0: f64, y1: f64 } {
        return .{
            .y0 = @max(@as(f64, @floatFromInt(p.canvas.clip_y0)), @floor(y - p.scroll)),
            .y1 = @min(@as(f64, @floatFromInt(@min(p.canvas.h, p.canvas.clip_y1))), @ceil(y + h - p.scroll)),
            .x0 = @max(@as(f64, @floatFromInt(p.canvas.clip_x0)), @floor(x - p.dx)),
            .x1 = @min(@as(f64, @floatFromInt(@min(p.canvas.w, p.canvas.clip_x1))), @ceil(x + w - p.dx)),
        };
    }

    /// A filled triangle in page coordinates, its edges covered by a 4×4
    /// sample of each pixel.
    fn triangle(p: *const Painter, a: [2]f64, b: [2]f64, c_: [2]f64, c: color.Color) void {
        if (c.a <= 0) return;
        const minx = @min(a[0], @min(b[0], c_[0]));
        const miny = @min(a[1], @min(b[1], c_[1]));
        const maxx = @max(a[0], @max(b[0], c_[0]));
        const maxy = @max(a[1], @max(b[1], c_[1]));
        const cb = p.clipBounds(minx, miny, maxx - minx, maxy - miny);
        const edge = struct {
            fn f(p0: [2]f64, p1: [2]f64, x: f64, y: f64) f64 {
                return (p1[0] - p0[0]) * (y - p0[1]) - (p1[1] - p0[1]) * (x - p0[0]);
            }
        }.f;
        const area = edge(a, b, c_[0], c_[1]);
        if (area == 0) return;
        const word = c.word();
        var sy = cb.y0;
        while (sy < cb.y1) : (sy += 1) {
            var sx = cb.x0;
            while (sx < cb.x1) : (sx += 1) {
                var hits: u32 = 0;
                for (0..4) |j| for (0..4) |i| {
                    const qx = sx + p.dx + (@as(f64, @floatFromInt(i)) + 0.5) / 4;
                    const qy = sy + p.scroll + (@as(f64, @floatFromInt(j)) + 0.5) / 4;
                    const e0 = edge(a, b, qx, qy) * area;
                    const e1 = edge(b, c_, qx, qy) * area;
                    const e2 = edge(c_, a, qx, qy) * area;
                    if (e0 >= 0 and e1 >= 0 and e2 >= 0) hits += 1;
                };
                if (hits == 0) continue;
                p.canvas.blend(@intFromFloat(sx), @intFromFloat(sy), word, @intFromFloat(@round(@as(f64, @floatFromInt(hits)) / 16 * c.a * 255)));
            }
        }
    }

    /// Fill a rounded rect (minus `hole`, another, for a border ring).
    fn roundRect(p: *const Painter, x: f64, y: f64, w: f64, h: f64, r: [4]f64, hole: ?[8]f64, c: color.Color) void {
        const sp_ = p.timed(.rounded);
        defer sp_.end();
        if (w <= 0 or h <= 0 or c.a <= 0) return;
        const word = c.word();
        const alpha = c.a;
        const cb = p.clipBounds(x, y, w, h);
        const y0 = cb.y0;
        const y1 = cb.y1;
        const x0 = cb.x0;
        const x1 = cb.x1;
        // Rows clear of every corner are the rect's sides and its middle:
        // the middle is full coverage, so it is a run, not a pixel each
        // through the corner arithmetic (a feed card's ground was 30 us
        // of a 100 px step's band, 2026-12-18).
        const lx = x - p.dx;
        const ly = y - p.scroll;
        const top_band = ly + @max(r[0], r[1]);
        const bottom_band = ly + h - @max(r[2], r[3]);
        const full_x0 = @ceil(lx + 0.5);
        const full_x1 = @floor(lx + w - 0.5);
        const cov_full: u32 = @intFromFloat(@round(alpha * 255));
        var sy = y0;
        while (sy < y1) : (sy += 1) {
            const cy = sy + 0.5;
            if (hole == null and cy - ly + 0.5 >= 1 and ly + h - cy + 0.5 >= 1 and cy >= top_band and cy <= bottom_band and full_x1 > full_x0 + 1) {
                // Edges a pixel each; the run between at full coverage.
                const run0 = @max(x0, full_x0);
                const run1 = @min(x1, full_x1);
                var sx = x0;
                while (sx < x1) : (sx += 1) {
                    if (sx >= run0 and sx < run1) {
                        const ys: usize = @intFromFloat(sy);
                        if (cov_full >= 255) {
                            p.canvas.fillRect(@intFromFloat(run0), ys, @intFromFloat(run1 - run0), 1, word);
                        } else {
                            var xs = run0;
                            while (xs < run1) : (xs += 1) p.canvas.blend(@intFromFloat(xs), ys, word, cov_full);
                        }
                        sx = run1 - 1;
                        continue;
                    }
                    const cov = roundCover(lx, ly, w, h, r, sx, sy);
                    if (cov <= 0) continue;
                    p.canvas.blend(@intFromFloat(sx), @intFromFloat(sy), word, @intFromFloat(@round(@min(1, cov) * alpha * 255)));
                }
                continue;
            }
            // A ring's row through the hole's middle: where the hole
            // covers a pixel whole (inside its edges, clear of its
            // corners' bands) the ring covers none of it — those columns
            // are skipped, not each worked out to a coverage of 0 (a
            // bordered card's every pixel went through two `roundCover`s,
            // most of a scroll step's "rounded" on the saved feed).
            var skip0: f64 = 0;
            var skip1: f64 = 0;
            if (hole) |ho| {
                const hx = ho[0] - p.dx;
                const hy = ho[1] - p.scroll;
                const hcy = sy + 0.5;
                if (hcy - hy + 0.5 >= 1 and hy + ho[3] - hcy + 0.5 >= 1 and hcy >= hy + @max(ho[4], ho[5]) and hcy <= hy + ho[3] - @max(ho[6], ho[7])) {
                    skip0 = @ceil(hx + 0.5);
                    skip1 = @floor(hx + ho[2] - 0.5);
                }
            }
            var sx = x0;
            while (sx < x1) : (sx += 1) {
                if (sx >= skip0 and sx < skip1) {
                    sx = skip1 - 1;
                    continue;
                }
                var cov = roundCover(x - p.dx, y - p.scroll, w, h, r, sx, sy);
                if (hole) |ho| if (cov > 0) {
                    cov -= roundCover(ho[0] - p.dx, ho[1] - p.scroll, ho[2], ho[3], .{ ho[4], ho[5], ho[6], ho[7] }, sx, sy);
                };
                if (cov <= 0) continue;
                p.canvas.blend(@intFromFloat(sx), @intFromFloat(sy), word, @intFromFloat(@round(@min(1, cov) * alpha * 255)));
            }
        }
    }

    /// Borders around rounded corners: the ring between the border box
    /// and the padding box, one colour (the top's) all round.
    fn roundBorders(p: *const Painter, b: *const Box, r: [4]f64) void {
        const sp_ = p.timed(.rounded);
        defer sp_.end();
        const bw = b.border;
        if (bw[0] <= 0 and bw[1] <= 0 and bw[2] <= 0 and bw[3] <= 0) return;
        var side: usize = 0;
        while (side < 4 and bw[side] <= 0) side += 1;
        const c = b.style.borderColor(side);
        const inner_r = [4]f64{ @max(0, r[0] - @max(bw[0], bw[3])), @max(0, r[1] - @max(bw[0], bw[1])), @max(0, r[2] - @max(bw[2], bw[1])), @max(0, r[3] - @max(bw[2], bw[3])) };
        p.roundRect(b.x, b.y, b.w, b.h, r, .{ b.x + bw[3], b.y + bw[0], b.w - bw[1] - bw[3], b.h - bw[0] - bw[2], inner_r[0], inner_r[1], inner_r[2], inner_r[3] }, c);
    }

    /// The `background-image` layer: a picture placed in the padding box
    /// by `background-position` and `-size`, tiled by `-repeat`, clipped
    /// to the border box; or a linear gradient over it.
    /// Where a picture's tiles go in a box: the first tile's corner,
    /// the tile size, whether it repeats on each axis.
    const Tiles = struct { x: f64, y: f64, w: f64, h: f64, rep_x: bool, rep_y: bool };

    /// A layer's tiles (a background's or a mask's) in the padding box:
    /// sized by `size` from the picture's natural size, placed by
    /// `position`, started early enough to cover the border box when it
    /// repeats. Null when it has no size.
    fn tilesFor(area: Area, bm: layout.Bitmap, size: style.BackgroundSize, position: [2]style.LengthPercent, repeat: [2]bool) ?Tiles {
        const ax = area.x;
        const ay = area.y;
        const aw = area.w;
        const ah = area.h;
        if (aw <= 0 or ah <= 0 or bm.w == 0 or bm.h == 0) return null;
        const scale = style.px_scale / bm.density;
        const nw = @as(f64, @floatFromInt(bm.w)) * scale;
        const nh = @as(f64, @floatFromInt(bm.h)) * scale;
        var tw = nw;
        var th = nh;
        switch (size) {
            .auto => {},
            .cover, .contain => {
                const f = if (size == .cover) @max(aw / nw, ah / nh) else @min(aw / nw, ah / nh);
                tw = nw * f;
                th = nh * f;
            },
            .size => |sz| {
                const w_: ?f64 = switch (sz[0]) {
                    .px => |x| x,
                    .percent => |pc| aw * pc / 100,
                    .calc => |m| m.of(aw),
                    .auto => null,
                };
                const h_: ?f64 = switch (sz[1]) {
                    .px => |x| x,
                    .percent => |pc| ah * pc / 100,
                    .calc => |m| m.of(ah),
                    .auto => null,
                };
                if (w_ != null and h_ != null) {
                    tw = w_.?;
                    th = h_.?;
                } else if (w_) |ww| {
                    tw = ww;
                    th = ww * nh / nw;
                } else if (h_) |hh| {
                    th = hh;
                    tw = hh * nw / nh;
                }
            },
        }
        if (tw < 0.5 or th < 0.5) return null;
        const off_x = switch (position[0]) {
            .px => |x| x,
            .percent => |pc| (aw - tw) * pc / 100,
            .calc => |m| m.of(aw - tw),
        };
        const off_y = switch (position[1]) {
            .px => |x| x,
            .percent => |pc| (ah - th) * pc / 100,
            .calc => |m| m.of(ah - th),
        };
        var t: Tiles = .{ .x = ax + off_x, .y = ay + off_y, .w = tw, .h = th, .rep_x = repeat[0], .rep_y = repeat[1] };
        if (t.rep_x) t.x -= @ceil((t.x - ax) / tw) * tw;
        if (t.rep_y) t.y -= @ceil((t.y - ay) / th) * th;
        return t;
    }

    /// A painter clipped to a box's border box.
    fn clippedTo(p: *const Painter, b: *const Box) ?Painter {
        var q = p.*;
        q.canvas.clip_x0 = @max(q.canvas.clip_x0, px(@max(0, b.x - p.dx)));
        q.canvas.clip_x1 = @min(q.canvas.clip_x1, px(@max(0, b.x + b.w - p.dx)));
        q.canvas.clip_y0 = @max(q.canvas.clip_y0, px(@max(0, b.y - p.scroll)));
        q.canvas.clip_y1 = @min(q.canvas.clip_y1, px(@max(0, b.y + b.h - p.scroll)));
        if (q.canvas.clip_x1 <= q.canvas.clip_x0 or q.canvas.clip_y1 <= q.canvas.clip_y0) return null;
        return q;
    }

    /// The `background-image` layer: a picture placed in the padding box
    /// by `background-position` and `-size`, tiled by `-repeat`, clipped
    /// to the border box; or a linear gradient over it.
    fn backgroundImage(p: *const Painter, b: *const Box) void {
        const st = b.style;
        const area = p.backgroundArea(b);
        switch (st.background_image) {
            .none => return,
            .linear => |g| return p.gradient(area, b, g.angle, g.stops, g.repeating),
            .url => {},
        }
        const imgs = p.l.images orelse return;
        const bm = imgs.background(st.background_image.url, st.background_base) orelse return;
        const t = tilesFor(area, bm, st.background_size, st.background_position, st.background_repeat) orelse return;
        const q = p.clippedTo(b) orelse return;
        // Tiles from the area's origin, as far as the box reaches (an
        // area above the box — the viewport, scrolled — starts them
        // where they would land).
        var ty = t.y;
        var rows: usize = 0;
        while (ty < b.y + b.h and rows < 4096) : (rows += 1) {
            if (t.rep_y and ty + t.h <= b.y) {
                ty += t.h * @floor((b.y - ty) / t.h);
            }
            var tx = t.x;
            var cols: usize = 0;
            if (t.rep_x and tx + t.w <= b.x) tx += t.w * @floor((b.x - tx) / t.w);
            while (tx < b.x + b.w and cols < 4096) : (cols += 1) {
                q.bitmap(bm, tx, ty - p.scroll, t.w, t.h, 0, 0, @floatFromInt(bm.w), @floatFromInt(bm.h));
                if (!t.rep_x) break;
                tx += t.w;
            }
            if (!t.rep_y) break;
            ty += t.h;
        }
    }

    /// An element with a `mask-image`: its background colour shows
    /// through the mask's alpha (the icons a design system draws in
    /// `currentColor`). A mask that has not loaded shows nothing, as in
    /// browsers. True when the mask decided the background.
    fn maskedBackground(p: *const Painter, b: *const Box) bool {
        const st = b.style;
        if (st.mask_image != .url) return false;
        const imgs = p.l.images orelse return true;
        const bm = imgs.background(st.mask_image.url, st.mask_base) orelse return true;
        const c = st.background_color;
        if (c.a <= 0) return true;
        const t = tilesFor(.{ .x = b.x + b.border[3], .y = b.y + b.border[0], .w = b.w - b.border[1] - b.border[3], .h = b.h - b.border[0] - b.border[2] }, bm, st.mask_size, st.mask_position, st.mask_repeat) orelse return true;
        const q = p.clippedTo(b) orelse return true;
        const word = c.word();
        var ty = t.y;
        var rows: usize = 0;
        while (ty < b.y + b.h and rows < 4096) : (rows += 1) {
            var tx = t.x;
            var cols: usize = 0;
            while (tx < b.x + b.w and cols < 4096) : (cols += 1) {
                // The tile's pixels, each the mask's alpha at its centre.
                const x0 = @max(@as(f64, @floatFromInt(q.canvas.clip_x0)), @floor(tx - p.dx));
                const x1 = @min(@as(f64, @floatFromInt(q.canvas.clip_x1)), @ceil(tx + t.w - p.dx));
                const y0 = @max(@as(f64, @floatFromInt(q.canvas.clip_y0)), @floor(ty - p.scroll));
                const y1 = @min(@as(f64, @floatFromInt(@min(q.canvas.clip_y1, q.canvas.h))), @ceil(ty - p.scroll + t.h));
                var sy = y0;
                while (sy < y1) : (sy += 1) {
                    var sx = x0;
                    while (sx < x1) : (sx += 1) {
                        const u = (sx + p.dx + 0.5 - tx) / t.w * @as(f64, @floatFromInt(bm.w)) - 0.5;
                        const v = (sy + 0.5 - (ty - p.scroll)) / t.h * @as(f64, @floatFromInt(bm.h)) - 0.5;
                        const alpha = sampleAlpha(bm, u, v);
                        if (alpha <= 0) continue;
                        q.canvas.blend(@intFromFloat(sx), @intFromFloat(sy), word, @intFromFloat(@round(alpha * c.a * 255)));
                    }
                }
                if (!t.rep_x) break;
                tx += t.w;
            }
            if (!t.rep_y) break;
            ty += t.h;
        }
        return true;
    }

    /// A bitmap's alpha at source coordinates (pixel centres at .5),
    /// bilinear; 0 outside.
    fn sampleAlpha(bm: layout.Bitmap, u: f64, v: f64) f64 {
        const fw: f64 = @floatFromInt(bm.w);
        const fh: f64 = @floatFromInt(bm.h);
        if (u < -0.5 or v < -0.5 or u > fw - 0.5 or v > fh - 0.5) return 0;
        const uc = std.math.clamp(u, 0, fw - 1);
        const vc = std.math.clamp(v, 0, fh - 1);
        const x0: u32 = @intFromFloat(@floor(uc));
        const y0: u32 = @intFromFloat(@floor(vc));
        const x1 = @min(bm.w - 1, x0 + 1);
        const y1 = @min(bm.h - 1, y0 + 1);
        const ax = uc - @floor(uc);
        const ay = vc - @floor(vc);
        const at = struct {
            fn f(m: layout.Bitmap, x: u32, y: u32) f64 {
                return @as(f64, @floatFromInt(m.rgba[(@as(usize, y) * m.w + x) * 4 + 3])) / 255;
            }
        }.f;
        return at(bm, x0, y0) * (1 - ax) * (1 - ay) + at(bm, x1, y0) * ax * (1 - ay) + at(bm, x0, y1) * (1 - ax) * ay + at(bm, x1, y1) * ax * ay;
    }

    /// A linear gradient over the border box: the colour at each pixel
    /// from its projection on the gradient line (CSS's length for the
    /// angle), stops interpolated in straight sRGB.
    /// A linear gradient over `area`, painted inside the box `b`.
    fn gradient(p: *const Painter, area: Area, b: *const Box, angle: f64, stops: []const style.Stop, repeating: bool) void {
        const sp_ = p.timed(.gradients);
        defer sp_.end();
        if (stops.len == 0 or area.w <= 0 or area.h <= 0) return;
        const rad = angle * std.math.pi / 180;
        const dx = @sin(rad);
        const dy = -@cos(rad);
        const len = @abs(area.w * dx) + @abs(area.h * dy);
        if (len <= 0) return;
        // Stop positions as fractions, the unplaced spread between the
        // placed (CSS Images §3.5.1).
        var pos_buf: [32]f64 = undefined;
        const n = @min(stops.len, pos_buf.len);
        const pos = pos_buf[0..n];
        for (stops[0..n], 0..) |st, i| pos[i] = if (st.at) |at| switch (at) {
            .px => |x| x / len,
            .percent => |pc| pc / 100,
            .calc => |m| m.of(len) / len,
        } else -1;
        if (pos[0] < 0) pos[0] = 0;
        if (pos[n - 1] < 0) pos[n - 1] = 1;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            if (pos[i] >= 0) {
                pos[i] = @max(pos[i], pos[i - 1]);
                continue;
            }
            var j = i;
            while (pos[j] < 0) j += 1;
            const from = pos[i - 1];
            const to = @max(pos[j], from);
            for (i..j) |k| pos[k] = from + (to - from) * @as(f64, @floatFromInt(k - i + 1)) / @as(f64, @floatFromInt(j - i + 1));
            i = j;
        }
        const cxm = area.x + area.w / 2;
        const cym = area.y + area.h / 2;
        const cb = p.clipBounds(b.x, b.y, b.w, b.h);
        const y0 = cb.y0;
        const y1 = cb.y1;
        const x0 = cb.x0;
        const x1 = cb.x1;
        var sy = y0;
        while (sy < y1) : (sy += 1) {
            var sx = x0;
            while (sx < x1) : (sx += 1) {
                var t = ((sx + p.dx + 0.5 - cxm) * dx + (sy + 0.5 + p.scroll - cym) * dy) / len + 0.5;
                if (repeating and pos[n - 1] > pos[0]) {
                    const span = pos[n - 1] - pos[0];
                    t = pos[0] + @mod(t - pos[0], span);
                }
                var c = stops[0].color;
                if (t >= pos[n - 1]) {
                    c = stops[n - 1].color;
                } else if (t > pos[0]) {
                    var k: usize = 1;
                    while (k < n and pos[k] < t) k += 1;
                    const a0 = stops[k - 1].color;
                    const a1 = stops[@min(k, n - 1)].color;
                    const span = pos[@min(k, n - 1)] - pos[k - 1];
                    const f = if (span > 0) (t - pos[k - 1]) / span else 1;
                    c = .{ .r = a0.r + (a1.r - a0.r) * f, .g = a0.g + (a1.g - a0.g) * f, .b = a0.b + (a1.b - a0.b) * f, .a = a0.a + (a1.a - a0.a) * f };
                }
                if (c.a <= 0) continue;
                p.canvas.blend(@intFromFloat(sx), @intFromFloat(sy), c.word(), @intFromFloat(@round(@min(1, c.a) * 255)));
            }
        }
    }

    /// A picture into its box's content area, scaled to it — pixel for
    /// pixel at its own size, else bilinearly (a zoomed page scales
    /// every picture) — alpha blending over what is under it.
    fn picture(p: *const Painter, b: *const layout.Box, bm: layout.Bitmap) void {
        const x0f = b.x + b.border[3] + b.padding[3];
        const y0f = b.y + b.border[0] + b.padding[0] - p.scroll;
        const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
        const chh = b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
        if (cw <= 0 or chh <= 0 or bm.w == 0 or bm.h == 0) return;
        const bw: f64 = @floatFromInt(bm.w);
        const bh: f64 = @floatFromInt(bm.h);
        if (b.style.object_fit == .fill) return p.bitmap(bm, x0f, y0f, cw, chh, 0, 0, bw, bh);
        // `object-fit` (CSS Images 3 §5.5): the picture scaled by its
        // ratio to fit inside the box, to cover it, or at its own size,
        // centred (`object-position`'s initial value) and clipped to the
        // content box — what shows of it is the source rectangle drawn.
        const nat_w = bw / bm.density * style.px_scale;
        const nat_h = bh / bm.density * style.px_scale;
        const contain = @min(cw / nat_w, chh / nat_h);
        const scale: f64 = switch (b.style.object_fit) {
            .fill => unreachable,
            .contain => contain,
            .cover => @max(cw / nat_w, chh / nat_h),
            .none => 1,
            .scale_down => @min(1, contain),
        };
        const dw = nat_w * scale;
        const dh = nat_h * scale;
        const dx = x0f + (cw - dw) / 2;
        const dy = y0f + (chh - dh) / 2;
        const ix0 = @max(dx, x0f);
        const iy0 = @max(dy, y0f);
        const ix1 = @min(dx + dw, x0f + cw);
        const iy1 = @min(dy + dh, y0f + chh);
        if (ix1 <= ix0 or iy1 <= iy0) return;
        p.bitmap(bm, ix0, iy0, ix1 - ix0, iy1 - iy0, (ix0 - dx) / dw * bw, (iy0 - dy) / dh * bh, (ix1 - ix0) / dw * bw, (iy1 - iy0) / dh * bh);
    }

    /// The source rect (sx, sy, sw, sh) of a bitmap drawn into the
    /// screen rect (x, y, w, h), clipped by the canvas.
    fn bitmap(p: *const Painter, bm: layout.Bitmap, x: f64, y: f64, w: f64, h: f64, sx: f64, sy: f64, sw: f64, sh: f64) void {
        const sp_ = p.timed(.pictures);
        defer sp_.end();
        const dw: usize = px(w);
        const dh: usize = px(h);
        if (dw == 0 or dh == 0 or bm.w == 0 or bm.h == 0) return;
        const ox: i64 = @intFromFloat(@floor(x - p.dx + 0.5));
        const oy: i64 = @intFromFloat(@floor(y + 0.5));
        const exact = @abs(sw - w) < 0.01 and @abs(sh - h) < 0.01;
        const fx = sw / @as(f64, @floatFromInt(dw));
        const fy = sh / @as(f64, @floatFromInt(dh));
        const cx0: i64 = @intCast(p.canvas.clip_x0);
        const cx1: i64 = @intCast(@min(p.canvas.w, p.canvas.clip_x1));
        const cy0: i64 = @intCast(p.canvas.clip_y0);
        const cy1: i64 = @intCast(@min(p.canvas.h, p.canvas.clip_y1));
        // Only the rows and columns inside the clip are visited: a band
        // across a picture walked all of its pixels to skip most of them
        // (2026-12-18, the pinned fixture: 1.9 ms of a 100 px step).
        const yy0: usize = @intCast(std.math.clamp(cy0 - oy, 0, @as(i64, @intCast(dh))));
        const yy1: usize = @intCast(std.math.clamp(cy1 - oy, 0, @as(i64, @intCast(dh))));
        const xx0: usize = @intCast(std.math.clamp(cx0 - ox, 0, @as(i64, @intCast(dw))));
        const xx1: usize = @intCast(std.math.clamp(cx1 - ox, 0, @as(i64, @intCast(dw))));
        if (yy1 <= yy0 or xx1 <= xx0) return;
        if (!exact) if (p.keptPicture(bm, dw, dh, sx, sy, fx, fy)) |kept| {
            // Kept at its drawn size: its rows drawn as the resampling
            // below draws them, without the resampling.
            for (yy0..yy1) |yy| {
                const ty: usize = @intCast(oy + @as(i64, @intCast(yy)));
                const row = p.canvas.px + ty * p.canvas.w;
                const tx0: usize = @intCast(ox + @as(i64, @intCast(xx0)));
                for (kept[yy * dw ..][xx0..xx1], tx0..) |v, tx| {
                    const a = v >> 24;
                    if (a == 0) continue;
                    if (a >= 255 and p.canvas.offset_y == 0) row[tx] = p.canvas.solid(v & 0xffffff) else p.canvas.blend(tx, ty, v & 0xffffff, a);
                }
            }
            return;
        };
        if (!exact) if (p.opts.profile) |pr| {
            pr.scaled_px += (yy1 - yy0) * (xx1 - xx0);
        };
        const bwf: f64 = @floatFromInt(bm.w - 1);
        const bhf: f64 = @floatFromInt(bm.h - 1);
        // A scaled picture's columns: their taps and weights, the same
        // arithmetic per pixel as before, worked out once per column.
        const Col = PicCol;
        const cols: ?[]Col = if (!exact and xx1 - xx0 <= pic_cols.len) pic_cols[0 .. xx1 - xx0] else null;
        if (cols) |cs| for (cs, xx0..) |*c, xx| {
            c.* = colOf(bm, sx, fx, bwf, xx);
        };
        var yy = yy0;
        while (yy < yy1) : (yy += 1) {
            const ty: usize = @intCast(oy + @as(i64, @intCast(yy)));
            if (exact) {
                const iy: u32 = @intFromFloat(@min(bhf, sy + @as(f64, @floatFromInt(yy))));
                const row = p.canvas.px + ty * p.canvas.w;
                var xx = xx0;
                while (xx < xx1) : (xx += 1) {
                    const tx: usize = @intCast(ox + @as(i64, @intCast(xx)));
                    const ix: u32 = @intFromFloat(@min(bwf, sx + @as(f64, @floatFromInt(xx))));
                    const o = (@as(usize, iy) * bm.w + ix) * 4;
                    const a = bm.rgba[o + 3];
                    if (a == 0) continue;
                    const word = (@as(u32, bm.rgba[o]) << 16) | (@as(u32, bm.rgba[o + 1]) << 8) | bm.rgba[o + 2];
                    if (a == 255 and p.canvas.offset_y == 0) row[tx] = p.canvas.solid(word) else p.canvas.blend(tx, ty, word, a);
                }
                continue;
            }
            const v = std.math.clamp(sy + (@as(f64, @floatFromInt(yy)) + 0.5) * fy - 0.5, 0, bhf);
            const y_0: u32 = @intFromFloat(@floor(v));
            const y_1 = @min(bm.h - 1, y_0 + 1);
            const ay: u32 = @intFromFloat(@round((v - @floor(v)) * 256));
            const r0 = bm.rgba[@as(usize, y_0) * bm.w * 4 ..];
            const r1 = bm.rgba[@as(usize, y_1) * bm.w * 4 ..];
            const row = p.canvas.px + ty * p.canvas.w;
            var xx = xx0;
            while (xx < xx1) : (xx += 1) {
                const tx: usize = @intCast(ox + @as(i64, @intCast(xx)));
                const c: Col = if (cols) |cs| cs[xx - xx0] else colOf(bm, sx, fx, bwf, xx);
                const sv = sample(r0, r1, c, ay);
                const a = sv >> 24;
                if (a == 0) continue;
                const word = sv & 0xffffff;
                if (a >= 255 and p.canvas.offset_y == 0) row[tx] = p.canvas.solid(word) else p.canvas.blend(tx, ty, word, a);
            }
        }
    }

    /// One pixel of a scaled picture: the four source pixels around the
    /// sample point (rows `r0`, `r1`, column taps `c`, `ay` down), weighted
    /// by distance in 1/256ths (the weights sum to 65536), colour
    /// premultiplied so a transparent edge does not darken; the colour,
    /// with its coverage in the top byte (0: nothing to draw). Integers:
    /// the float taps were 14 ns a pixel, and a picture resampled across a
    /// band was most of a step.
    inline fn sample(r0: []const u8, r1: []const u8, c: PicCol, ay: u32) u32 {
        const w00 = (256 - c.ax) * (256 - ay);
        const w10 = c.ax * (256 - ay);
        const w01 = (256 - c.ax) * ay;
        const w11 = c.ax * ay;
        const o0 = @as(usize, c.x_0) * 4;
        const o1 = @as(usize, c.x_1) * 4;
        const a00: u32 = r0[o0 + 3];
        const a10: u32 = r0[o1 + 3];
        const a01: u32 = r1[o0 + 3];
        const a11: u32 = r1[o1 + 3];
        const asum = a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11;
        if (asum == 0) return 0;
        var word: u32 = 0;
        inline for (.{ 0, 1, 2 }) |k| {
            const csum: u64 = @as(u64, r0[o0 + k]) * a00 * w00 + @as(u64, r0[o1 + k]) * a10 * w10 + @as(u64, r1[o0 + k]) * a01 * w01 + @as(u64, r1[o1 + k]) * a11 * w11;
            const ch: u32 = @intCast(@min(255, (csum + asum / 2) / asum));
            word |= ch << (16 - 8 * k);
        }
        const a: u32 = @min(255, (asum + 32768) >> 16);
        return word | (a << 24);
    }

    /// A scaled picture at its drawn size, kept between paints in the kept
    /// surfaces (`Surfaces`, as a picture entry: good for as long as the
    /// picture's pixels are, whatever else changes): found by `picKey`,
    /// made whole the second time it is wanted (a scroll across it wants
    /// band after band), drawn by a copy of its rows. Null: not kept, and
    /// not to be (the caller resamples the part it wants).
    fn keptPicture(p: *const Painter, bm: layout.Bitmap, dw: usize, dh: usize, sx: f64, sy: f64, fx: f64, fy: f64) ?[]const u32 {
        const sf = p.opts.surfaces orelse return null;
        if (dw > pic_cols.len or dw * dh > layer_max_pixels or bm.w < 2 or bm.h < 2) return null;
        const key = picKey(bm, dw, dh, sx, sy, fx, fy);
        if (sf.find(Surfaces.picture_node, key)) |e| {
            sf.pic_hits += 1;
            return e.px;
        }
        if (!sf.wantedBefore(key)) return null;
        if (!sf.room(dw * dh)) return null;
        const out = sf.take(dw * dh);
        const bwf: f64 = @floatFromInt(bm.w - 1);
        const bhf: f64 = @floatFromInt(bm.h - 1);
        const cs = pic_cols[0..dw];
        for (cs, 0..) |*c, xx| c.* = colOf(bm, sx, fx, bwf, xx);
        for (0..dh) |yy| {
            const v = std.math.clamp(sy + (@as(f64, @floatFromInt(yy)) + 0.5) * fy - 0.5, 0, bhf);
            const y_0: u32 = @intFromFloat(@floor(v));
            const y_1 = @min(bm.h - 1, y_0 + 1);
            const ay: u32 = @intFromFloat(@round((v - @floor(v)) * 256));
            const r0 = bm.rgba[@as(usize, y_0) * bm.w * 4 ..];
            const r1 = bm.rgba[@as(usize, y_1) * bm.w * 4 ..];
            for (cs, out[yy * dw ..][0..dw]) |c, *o| o.* = sample(r0, r1, c, ay);
        }
        sf.entries[sf.n] = .{ .node = Surfaces.picture_node, .key = key, .x = 0, .y = 0, .w = dw, .h = dh, .px = out, .at = sf.top - out.len, .used = sf.epoch, .picture = true };
        sf.n += 1;
        sf.pic_made += 1;
        return out;
    }

    /// What a kept picture is: the source's pixels (where they are, their
    /// size, and a sample of them: a store that moved another picture of
    /// the same size into the same place is told apart), the drawn size
    /// and the source rect (as the step `fx`, `fy` per drawn pixel).
    fn picKey(bm: layout.Bitmap, dw: usize, dh: usize, sx: f64, sy: f64, fx: f64, fy: f64) u64 {
        var h = std.hash.Wyhash.init(0x7069_6373);
        h.update(std.mem.asBytes(&[_]usize{ @intFromPtr(bm.rgba.ptr), bm.rgba.len, bm.w, bm.h, dw, dh }));
        h.update(std.mem.asBytes(&[_]f64{ sx, sy, fx, fy }));
        const row = @min(@as(usize, bm.w) * 4, bm.rgba.len);
        const mid = (bm.rgba.len / 2) & ~@as(usize, 3);
        h.update(bm.rgba[0..row]);
        h.update(bm.rgba[bm.rgba.len - row ..]);
        h.update(bm.rgba[mid..][0..@min(row, bm.rgba.len - mid)]);
        return h.final();
    }

    /// A scaled picture's column `xx`: its two taps and the weight of the
    /// right one, in 1/256ths.
    const PicCol = struct { x_0: u32, x_1: u32, ax: u32 };
    /// The column table of the picture being drawn: a container-level
    /// buffer, not a local — a safe build fills a local `undefined`
    /// array with 0xAA on every call, 24 KB for each picture a band
    /// crossed. `bitmap` fills the prefix it uses before reading it and
    /// does not nest (a paint is single-threaded: the page domain's and
    /// the host tools').
    var pic_cols: [2048]PicCol = undefined;
    fn colOf(bm: layout.Bitmap, sx: f64, fx: f64, bwf: f64, xx: usize) PicCol {
        const u = std.math.clamp(sx + (@as(f64, @floatFromInt(xx)) + 0.5) * fx - 0.5, 0, bwf);
        const x_0: u32 = @intFromFloat(@floor(u));
        return .{ .x_0 = x_0, .x_1 = @min(bm.w - 1, x_0 + 1), .ax = @intFromFloat(@round((u - @floor(u)) * 256)) };
    }

    /// A 1px frame inside a rect.
    fn stroke(p: *const Painter, x: f64, y: f64, w: f64, h: f64, thick: f64, word: u32) void {
        p.fill(x, y, w, thick, word);
        p.fill(x, y + h - thick, w, thick, word);
        p.fill(x, y, thick, h, word);
        p.fill(x + w - thick, y, thick, h, word);
    }

    /// A translucent tint over a rect (a highlight), blending per pixel.
    fn tint(p: *const Painter, h: Highlight) void {
        const x0: usize = px(@max(0, h.x - p.dx));
        const y0f = h.y - p.scroll;
        if (y0f + h.h <= 0 or h.w <= 0 or h.h <= 0) return;
        const y0: usize = px(@max(0, y0f));
        const x1: usize = px(@max(0, h.x + h.w - p.dx));
        const y1: usize = px(@max(0, y0f + h.h));
        var y = y0;
        while (y < y1 and y < p.canvas.h) : (y += 1) {
            var x = x0;
            while (x < x1 and x < p.canvas.w) : (x += 1) p.canvas.blend(x, y, h.color, 110);
        }
    }

    /// The focus ring: around the focused element's box, or around each
    /// of its fragments when it is inline (a link).
    fn focusRing(p: *const Painter, node: NodeId) void {
        for (0..p.l.boxes.len) |i| {
            const b = p.l.boxes.get(i);
            if (b.node != node) continue;
            switch (b.kind) {
                .inline_box, .text => for (0..p.l.fragments.len) |fi| {
                    const f = p.l.fragments.get(fi);
                    if (f.dead) continue;
                    if (f.box == @as(BoxId, @intCast(i)) and f.kind == .inline_span) p.stroke(f.x - 2, f.y - 2, f.w + 4, f.h + 4, 2, p.opts.accent);
                },
                else => p.stroke(b.x - 2, b.y - 2, b.w + 4, b.h + 4, 2, p.opts.accent),
            }
        }
    }

    /// A form control, drawn by the page since no toolkit reaches in:
    /// its frame, its face, and the value or label it shows.
    fn control(p: *const Painter, b: *const layout.Box, node: NodeId, kind: Control) void {
        const doc = p.l.doc;
        const st = b.style;
        const font = layout.fontOf(st);
        const m = p.l.fonts.metrics(font);
        const white: u32 = 0xffffff;
        switch (kind) {
            .checkbox, .radio => {
                p.fill(b.x, b.y, b.w, b.h, white);
                p.stroke(b.x, b.y, b.w, b.h, 1, p.opts.frame);
                if (doc.isChecked(node)) p.fill(b.x + 3, b.y + 3, @max(1, b.w - 6), @max(1, b.h - 6), p.opts.accent);
                return;
            },
            else => {},
        }
        // A field or a button is a box first — its background and borders
        // as its style says (the UA sheet's, or the page's own) — with its
        // value or label set in its content box.
        if (st.background_color.a > 0) p.fill(b.x, b.y, b.w, b.h, st.background_color.word());
        p.borders(b);
        const cx = b.x + b.border[3] + b.padding[3];
        const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
        const cy = b.y + b.border[0] + b.padding[0];
        const ch = b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
        var value: []const u8 = switch (kind) {
            .textarea => doc.controlValue(node) orelse (doc.textContent(node, p.l.a) catch ""),
            .select => selectedOption(doc, node),
            .button => blk: {
                const v = doc.getAttr(node, "value") orelse "";
                break :blk if (v.len == 0) "Submit" else v;
            },
            else => doc.controlValue(node) orelse "",
        };
        var dots: [256]u8 = undefined;
        if (kind == .password) {
            const n = @min(value.len, dots.len);
            @memset(dots[0..n], '*');
            value = dots[0..n];
        }
        // The field being edited: its text scrolled so the caret is in
        // the box, its selection under the text, the caret after it.
        const caret: ?Caret = if (p.opts.caret) |c| (if (c.node == node and (kind == .text or kind == .password or kind == .textarea)) c else null) else null;
        // What does not fit is cut at the content box; the text sits on
        // its centre line (a textarea's from the top).
        var q = p.*;
        q.canvas.clip_x0 = @max(q.canvas.clip_x0, px(@max(0, cx - p.dx)));
        q.canvas.clip_x1 = @min(q.canvas.clip_x1, px(@max(0, cx + cw - p.dx)));
        const inner_h = m.ascent + m.descent;
        const baseline = if (kind == .textarea) cy + m.ascent else cy + (ch - inner_h) / 2 + m.ascent;
        const tx = if (kind == .button) cx + @max(0, (cw - p.l.fonts.advance(font, value)) / 2) else cx - (if (caret) |c| c.shift else 0);
        // Right-to-left or mixed text: the value as a bidi line.
        if (kind != .select and kind != .button) {
            const fdir = fieldDirection(st);
            if (fieldNeedsBidi(value, fdir)) return q.controlBidi(st, font, m, value, fdir, caret, cx, cw, baseline, inner_h, node, kind);
        }
        // Caret and selection x from the value's cluster stops (its
        // shaping as drawn), not prefixes shaped alone.
        var stop_buf: [field_stops]textrun.Stop = undefined;
        const stops: textrun.Stops = if (caret != null) p.l.fonts.stops(font, value[0..fieldCut(value)], &stop_buf) else .{ .list = &.{} };
        if (caret) |c| {
            const lo = @min(c.lo, value.len);
            const hi = @min(c.hi, value.len);
            if (hi > lo) q.fill(tx + stops.x(lo), baseline - m.ascent, stops.x(hi) - stops.x(lo), inner_h, c.color);
        }
        // An empty field shows its placeholder, greyed, placed by the
        // field's `text-align` (Reddit's search field centres it).
        if (value.len == 0 and (kind == .text or kind == .textarea or kind == .password)) if (doc.getAttr(node, "placeholder")) |ph| {
            const at = tx + placeholderShift(st, cw, p.l.fonts.advance(font, ph), false);
            // In its `::placeholder` colour when the page gives one (a
            // transparent one draws nothing), else the UA's grey.
            var pf = font;
            const pc = st.placeholder_color orelse color.Color.rgb(0x75, 0x75, 0x75);
            if (pc.a > 0) {
                pf.alpha = @intFromFloat(@round(@min(1, pc.a) * 255));
                p.l.fonts.draw(&q.canvas, pf, at - p.dx, baseline - p.scroll, ph, pc.word());
            }
        };
        if (value.len > 0) p.l.fonts.draw(&q.canvas, font, tx - p.dx, baseline - p.scroll, value, st.color.word());
        if (kind == .select) p.l.fonts.draw(&q.canvas, font, cx + cw - p.l.fonts.advance(font, "v") - p.dx, baseline - p.scroll, "v", p.opts.frame);
        // The caret: a bar the text's height and colour, one pixel at
        // 16 px, wider as the font grows (a zoomed page keeps its look).
        if (caret) |c| if (c.shown) {
            const at = tx + stops.x(@min(c.cursor, value.len));
            q.fill(at, baseline - m.ascent, @max(1, @round(st.font_size / 14)), inner_h, st.color.word());
        };
    }

    /// A field whose value needs the bidi algorithm (or reads right to
    /// left): set as one bidi line (`fieldVisual`), aligned by its
    /// paragraph's direction, each piece drawn in its own; the selection
    /// one rectangle per stretch, the caret where its bias puts it.
    noinline fn controlBidi(q: *const Painter, st: *const style.Computed, font: layout.Font, m: layout.FontMetrics, value: []const u8, fdir: bidi.Direction, caret: ?Caret, cx: f64, cw: f64, baseline: f64, inner_h: f64, node: NodeId, kind: Control) void {
        var cells: [field_stops]textrun.Cell = undefined;
        // An empty field shows its placeholder, greyed, set the same way.
        if (value.len == 0) if (q.l.doc.getAttr(node, "placeholder")) |ph| {
            _ = kind;
            const pv = fieldVisual(q.l.fonts, font, ph, fdir, &cells);
            const px0 = cx + placeholderShift(st, cw, pv.width, pv.rtl);
            const pcol = st.placeholder_color orelse color.Color.rgb(0x75, 0x75, 0x75);
            var j: usize = 0;
            while (pv.nextPiece(&j)) |pc| {
                if (pcol.a <= 0) break;
                var f = font;
                f.rtl = pc.rtl;
                f.alpha = @intFromFloat(@round(@min(1, pcol.a) * 255));
                q.l.fonts.draw(&q.canvas, f, px0 + pc.x - q.dx, baseline - q.scroll, ph[pc.start..pc.end], pcol.word());
            }
        };
        const v = fieldVisual(q.l.fonts, font, value, fdir, &cells);
        const tx = fieldOrigin(v, cx, cw) - (if (caret) |c| c.shift else 0);
        if (caret) |c| {
            var rects: [64][2]f32 = undefined;
            for (v.selection(@min(c.lo, c.hi), @max(c.lo, c.hi), &rects)) |r| q.fill(tx + r[0], baseline - m.ascent, r[1] - r[0], inner_h, c.color);
        }
        var i: usize = 0;
        while (v.nextPiece(&i)) |pc| {
            var f = font;
            f.rtl = pc.rtl;
            q.l.fonts.draw(&q.canvas, f, tx + pc.x - q.dx, baseline - q.scroll, value[pc.start..pc.end], st.color.word());
        }
        if (caret) |c| if (c.shown) {
            const at = tx + v.x(.{ .offset = @min(c.cursor, value.len), .bias = c.bias });
            q.fill(at, baseline - m.ascent, @max(1, @round(st.font_size / 14)), inner_h, st.color.word());
        };
    }

    fn text(p: *const Painter, f: layout.Fragment) void {
        const sp_ = p.timed(.text);
        defer sp_.end();
        const b = p.l.get(f.box);
        const st = b.style;
        var font = layout.fontOf(st);
        const word = st.color.word();
        if (f.text.len == 0) return;
        // A transparent colour draws nothing — the image-replacement
        // idiom (`color: transparent` over a sprite) — and a translucent
        // one blends (Wikipedia's app badges had their labels painted
        // black over them, 2026-12-15).
        if (st.color.a <= 0) return;
        font.alpha = @intFromFloat(@round(@min(1, st.color.a) * 255));
        // An odd bidi level reads right to left (layout cut the text at
        // level changes, so a fragment is one direction).
        font.rtl = f.level & 1 == 1;
        // Outside the clip: nothing to draw, and no glyph to rasterize
        // (canvas x is the layout's less `dx`).
        if (!p.glyphRows(f)) return;
        if (f.x - p.dx >= @as(f64, @floatFromInt(p.canvas.clip_x1)) or f.x - p.dx + f.w <= @as(f64, @floatFromInt(p.canvas.clip_x0))) return;
        // Text takes its box's visibility (a hidden header link inside a
        // visible heading).
        if (st.visibility != .visible) return;
        if (f.kind == .marker) if (p.bullet(f, st)) return;
        p.l.fonts.draw(&p.canvas, font, f.x - p.dx, f.baseline - p.scroll, f.text, word);
        // Decorations: one pixel lines, or thicker with the font.
        const thick = @max(1, @round(st.font_size / 16));
        if (st.text_decoration.underline) p.decoration(f.x, f.baseline + 1, f.w, thick, st.color);
        if (st.text_decoration.line_through) p.decoration(f.x, f.baseline - st.font_size * 0.3, f.w, thick, st.color);
        if (st.text_decoration.overline) p.decoration(f.x, f.y, f.w, thick, st.color);
    }

    /// A text decoration's line: solid on whole pixels, blended when the
    /// colour is translucent.
    fn decoration(p: *const Painter, x: f64, y: f64, w: f64, h: f64, c: color.Color) void {
        if (c.a >= 1) return p.fill(x, y, w, h, c.word());
        p.roundRect(@round(x), @round(y), @round(w), h, .{ 0, 0, 0, 0 }, null, c);
    }
};

/// A bullet marker painted as a shape (a disc, a circle, a square), as
/// browsers draw them — their glyphs are not in every face. False for a
/// counter, which is text.
fn bulletKind(text: []const u8) ?u8 {
    if (std.mem.startsWith(u8, text, "\u{2022}")) return 'd';
    if (std.mem.startsWith(u8, text, "\u{25e6}")) return 'c';
    if (std.mem.startsWith(u8, text, "\u{25aa}")) return 's';
    if (std.mem.startsWith(u8, text, "\u{25ba}")) return 'r';
    if (std.mem.startsWith(u8, text, "\u{25bc}")) return 'v';
    return null;
}

/// The kinds of control the painter draws itself.
pub const Control = enum { text, password, checkbox, radio, button, select, textarea };

/// The control an element is, if it is one (a hidden input is none).
pub fn controlOf(doc: *const Document, node: NodeId) ?Control {
    if (doc.isHtml(node, "textarea")) return .textarea;
    if (doc.isHtml(node, "select")) return .select;
    if (doc.isHtml(node, "button")) return .button;
    if (!doc.isHtml(node, "input")) return null;
    const t = doc.getAttr(node, "type") orelse "text";
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(t, "checkbox")) return .checkbox;
    if (eq(t, "radio")) return .radio;
    if (eq(t, "submit") or eq(t, "button") or eq(t, "reset")) return .button;
    if (eq(t, "password")) return .password;
    if (eq(t, "hidden")) return null;
    return .text;
}

/// What of a control the painter draws from the document rather than
/// from its box (its value, whether it is checked, its placeholder), as
/// a word; 0 for an element that is not a control. A pinned layer's key
/// (`scroll.pinKey`) holds it: a field typed into paints anew.
pub fn controlKey(doc: *const Document, node: NodeId) u64 {
    const kind = controlOf(doc, node) orelse return 0;
    var h = std.hash.Wyhash.init(@intFromEnum(kind) + 1);
    const value: []const u8 = switch (kind) {
        .select => selectedOption(doc, node),
        .button => doc.getAttr(node, "value") orelse "",
        else => doc.controlValue(node) orelse "",
    };
    h.update(value);
    h.update(&.{ @intFromBool(doc.isChecked(node)), 0 });
    h.update(doc.getAttr(node, "placeholder") orelse "");
    return h.final();
}

/// The text of a select's chosen option: the one marked `selected`,
/// else the first.
pub fn selectedOption(doc: *const Document, node: NodeId) []const u8 {
    var first: ?NodeId = null;
    var w = doc.walk(node);
    while (w.next()) |id| if (doc.isHtml(id, "option")) {
        if (first == null) first = id;
        if (doc.hasAttr(id, "selected")) return optionText(doc, id);
    };
    return if (first) |f| optionText(doc, f) else "";
}

fn optionText(doc: *const Document, id: NodeId) []const u8 {
    const c = doc.get(id).first_child orelse return doc.getAttr(id, "value") orelse "";
    const n = doc.get(c);
    return if (n.kind == .text) std.mem.trim(u8, n.text.items, " \t\r\n") else "";
}

// ------------------------------------------------------------------ tests

const html = @import("html.zig");
const dom = @import("dom.zig");
const url = @import("url.zig");
const image = @import("../image.zig");

/// Render a page into a fresh white canvas of `w`×`h` with the test fonts.
pub fn renderForTest(a: std.mem.Allocator, src: []const u8, w: usize, h: usize) ![]u32 {
    return renderForTestWith(a, src, w, h, .{});
}

pub const RenderOpts = struct {
    /// Pictures for the page's `img`/`object` and backgrounds (the test
    /// harness decodes `data:` URLs through `TestImages`).
    images: ?layout.Images = null,
    /// Scroll so the element with this id has its border box's top at
    /// the viewport's (`scrollIntoView`), before painting.
    scroll_to: ?[]const u8 = null,
    /// A directory the page's linked stylesheets are read from, by
    /// relative path (absolute `/fonts/…` and `/css/…` paths are not:
    /// the Ahem face is built into the test fonts).
    dir: ?std.Io.Dir = null,
};

/// Linked stylesheets read beside the page, for the WPT tests.
const DirLoader = struct {
    a: std.mem.Allocator,
    dir: std.Io.Dir,

    fn loader(d: *DirLoader) style.Loader {
        return .{ .ctx = @ptrCast(d), .fetch = fetch };
    }

    fn fetch(ctx: *anyopaque, href: []const u8, base: ?[]const u8) ?style.Loader.Loaded {
        const d: *DirLoader = @ptrCast(@alignCast(ctx));
        if (href.len == 0 or href[0] == '/' or std.mem.startsWith(u8, href, "http")) return null;
        const path = if (base) |b| (std.fs.path.join(d.a, &.{ std.fs.path.dirname(b) orelse ".", href }) catch return null) else href;
        const text = d.dir.readFileAlloc(std.testing.io, path, d.a, .limited(1 << 20)) catch return null;
        return .{ .text = text, .url = path };
    }
};

pub fn renderForTestWith(a: std.mem.Allocator, src: []const u8, w: usize, h: usize, opts: RenderOpts) ![]u32 {
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const sheets = if (opts.dir) |d| blk: {
        var dl: DirLoader = .{ .a = a, .dir = d };
        break :blk try style.collectDocumentSheetsLoading(a, doc, env, try style.parseSheet(a, style.ua_sheet, .user_agent, env), dl.loader());
    } else try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocumentWith(a, doc, styles, fixed.fonts(), opts.images, @floatFromInt(w), @floatFromInt(h));
    var scroll: f64 = 0;
    if (opts.scroll_to) |want| {
        var n: usize = 0;
        const target: ?dom.NodeId = while (n < doc.nodes.len) : (n += 1) {
            const nid: dom.NodeId = @intCast(n);
            if (doc.get(nid).kind == .element) if (doc.getAttr(nid, "id")) |v| if (std.mem.eql(u8, v, want)) break nid;
        } else null;
        if (target) |t| {
            var bi: usize = 0;
            while (bi < l.boxes.len) {
                const run = l.boxes.slice(bi);
                bi += run.len;
                for (run) |*b| if (b.node == t and b.kind != .text) {
                    // Whole pixels, as a browser scrolls.
                    scroll = @round(@max(0, @min(b.y, l.height - @as(f64, @floatFromInt(h)))));
                    break;
                };
            }
        }
    }
    const px = try a.alloc(u32, w * h);
    const canvas = Canvas.init(px.ptr, w, h);
    canvas.fillAll(0xffffff);
    try paintWith(l, &canvas, scroll, .{ .scratch = a });
    return px;
}

/// Pictures for a test page: `data:` URLs decoded (the `src` of an
/// `img`, the `data` of an `object`, a background's url), anything
/// else missing — an `object` naming a URL that is not a picture falls
/// back, as it would for a 404.
pub const TestImages = struct {
    a: std.mem.Allocator,
    doc: *const dom.Document,
    cache: std.ArrayList(Entry) = .empty,

    const Entry = struct { key: []const u8, bm: ?layout.Bitmap };

    pub fn images(t: *TestImages) layout.Images {
        return .{ .ctx = @ptrCast(t), .vtable = &.{ .get = get, .background = background } };
    }

    fn decode(t: *TestImages, href: []const u8) ?layout.Bitmap {
        for (t.cache.items) |e| if (std.mem.eql(u8, e.key, href)) return e.bm;
        const bm: ?layout.Bitmap = blk: {
            const data = (url.decodeData(t.a, href) catch null) orelse break :blk null;
            if (!std.mem.startsWith(u8, data.mime, "image/")) break :blk null;
            const img = image.decode(t.a, data.bytes) catch break :blk null;
            break :blk .{ .w = img.w, .h = img.h, .rgba = img.rgba };
        };
        t.cache.append(t.a, .{ .key = t.a.dupe(u8, href) catch return null, .bm = bm }) catch {};
        return bm;
    }

    fn get(ctx: *anyopaque, node: dom.NodeId) ?layout.Bitmap {
        const t: *TestImages = @ptrCast(@alignCast(ctx));
        const n = t.doc.get(node);
        if (n.kind != .element) return null;
        const attr = if (std.mem.eql(u8, n.name, "object")) "data" else "src";
        const href = t.doc.getAttr(node, attr) orelse return null;
        return t.decode(href);
    }

    fn background(ctx: *anyopaque, href: []const u8, base: ?[]const u8) ?layout.Bitmap {
        _ = base;
        const t: *TestImages = @ptrCast(@alignCast(ctx));
        return t.decode(href);
    }
};

const verbose = false;

fn reftestSize(src: []const u8) [2]usize {
    const key = "name=\"reftest-size\" content=\"";
    const at = std.mem.indexOf(u8, src, key) orelse return .{ 320, 240 };
    const rest = src[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse return .{ 320, 240 };
    const x = std.mem.indexOfScalar(u8, rest[0..end], 'x') orelse return .{ 320, 240 };
    const w = std.fmt.parseInt(usize, rest[0..x], 10) catch return .{ 320, 240 };
    const h = std.fmt.parseInt(usize, rest[x + 1 .. end], 10) catch return .{ 320, 240 };
    return .{ w, h };
}

test "paint: multicol rules between columns with content, a broken box's background per fragment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Three columns of 93.3 with 20px gaps; two items fill two of them,
    // so one rule, at 103.3 ± 2. The list's background is painted in
    // the two fragments it has, not across the gap between them.
    const src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='column-count:3;column-gap:20px;column-rule:4px solid #f00'><div style='height:20px'></div><div style='height:20px'></div></div>" ++
        "<div style='column-count:2;column-gap:20px'><div style='background:#00f;border-top:3px solid #0f0;border-bottom:3px solid #0f0'><div style='height:20px'></div><div style='height:20px'></div></div></div>";
    const px = try renderForTest(a, src, 320, 100);
    const at = struct {
        fn f(p: []const u32, x: usize, y: usize) u32 {
            return p[y * 320 + x] & 0xffffff;
        }
    }.f;
    try std.testing.expectEqual(@as(u32, 0xff0000), at(px, 103, 10));
    try std.testing.expectEqual(@as(u32, 0xffffff), at(px, 99, 10));
    try std.testing.expectEqual(@as(u32, 0xffffff), at(px, 216, 10));
    // The second container, 20px down: 46 of content over two columns
    // of 150 — the top border in the first, the bottom in the second.
    try std.testing.expectEqual(@as(u32, 0x00ff00), at(px, 10, 21));
    try std.testing.expectEqual(@as(u32, 0x0000ff), at(px, 10, 30));
    try std.testing.expectEqual(@as(u32, 0xffffff), at(px, 160, 30));
    try std.testing.expectEqual(@as(u32, 0x0000ff), at(px, 180, 21));
    try std.testing.expectEqual(@as(u32, 0x00ff00), at(px, 180, 21 + 21));
}

// The reftests: every `NAME.html` under tools/testdata/web/reftests
// beside its `NAME-ref.html` must paint the same pixels; the count is
// printed and asserted. A difference names its first pixel.
test "paint: a clipped repaint leaves the rows outside the clip alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "<!DOCTYPE html><body style='margin:0;background:#abcdef'><p style='margin:0;height:200px'>text</p><p>more text</p>";
    const w: usize = 120;
    const h: usize = 100;
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocument(a, doc, styles, fixed.fonts(), @floatFromInt(w), @floatFromInt(h));
    const px = try a.alloc(u32, w * h);
    var canvas = Canvas.init(px.ptr, w, h);
    canvas.fillAll(0x123456); // the rows a scroll moved into place
    canvas.clip_y0 = h / 2; // the band that came in
    try paint(l, &canvas, 0);
    for (px[0 .. w * (h / 2)]) |v| try std.testing.expectEqual(@as(u32, 0x123456), v);
    try std.testing.expectEqual(@as(u32, 0xabcdef), px[w * (h / 2) + 1]);
}

// Google's Sign in pill ended at x = 1829.3: its last column, a third
// covered, was filled at the pill's whole height, corners and all.
test "paint: a rounded box's partly covered last column keeps its corners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='margin-left:10.3px;width:40px;height:20px;border-radius:10px;background:#000'></div>";
    const w: usize = 80;
    const h: usize = 30;
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocument(a, doc, styles, fixed.fonts(), @floatFromInt(w), @floatFromInt(h));
    const px = try a.alloc(u32, w * h);
    var canvas = Canvas.init(px.ptr, w, h);
    try paint(l, &canvas, 0);
    // Column 50 holds the right edge (50.3); in the top and bottom rows
    // the arc is pixels away from it.
    try std.testing.expectEqual(@as(u32, 0xffffff), px[50] & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0xffffff), px[19 * w + 50] & 0xffffff);
    // Column 10 holds the left edge (10.3), the same.
    try std.testing.expectEqual(@as(u32, 0xffffff), px[10] & 0xffffff);
    // The middle row reaches it, partly.
    try std.testing.expect(px[10 * w + 50] & 0xffffff != 0xffffff);
}

/// Lay out and paint `src` into a `w`×`h` canvas: its pixels, and the
/// layout for finding boxes.
fn paintSource(a: std.mem.Allocator, src: []const u8, w: usize, h: usize) !struct { px: []u32, l: *Layout } {
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocument(a, doc, styles, fixed.fonts(), @floatFromInt(w), @floatFromInt(h));
    const px = try a.alloc(u32, w * h);
    var canvas = Canvas.init(px.ptr, w, h);
    canvas.fillAll(0xffffff);
    try paint(l, &canvas, 0);
    return .{ .px = px, .l = l };
}

// Wikipedia's portal (2026-12-15): "Read Wikipedia in your language" is
// an inline `position: relative; z-index: 1` button with a wide outline
// in the page's colour, centred on a rule that a later relatively
// positioned block draws. The rule crossed the button: a positioned
// inline painted with the flow, beneath the positioned blocks, and the
// outline was not drawn at all.
test "paint: a positioned inline paints in the layer, and its outline over what is under it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: usize = 200;
    const got = try paintSource(a, "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='text-align:center;height:24px;line-height:24px'><span id=b style='position:relative;z-index:1;background:#0000ff;color:#0000ff;padding:4px 0;outline:6px solid #00ff00'>XXXX</span></div><div style='position:relative;height:2px;background:#ff0000;margin-top:-13px'></div>", w, 40);
    const px = got.px;
    const l = got.l;
    // The span's box, from its fragment.
    var fx: f64 = 0;
    var fw: f64 = 0;
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.kind == .inline_span) {
            fx = f.x;
            fw = f.w;
        }
    }
    try std.testing.expect(fw > 20);
    const row: usize = 12; // the rule's top row
    const mid: usize = @intFromFloat(fx + fw / 2);
    const out: usize = @intFromFloat(fx - 3); // inside the outline band
    // The rule where nothing covers it, the button over it, and the
    // outline over it beside the button.
    try std.testing.expectEqual(@as(u32, 0xff0000), px[row * w + 2] & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0x0000ff), px[row * w + mid] & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0x00ff00), px[row * w + out] & 0xffffff);
}

// Reddit's header (2026-12-17): a fixed header with a z-index holds an
// absolutely placed search bar inside its in-flow, white-backed header;
// the bar belongs to the header's stacking context and paints over that
// background, not beneath it with the root's positioned boxes.
test "paint: an absolute box paints in its stacking context, above that context's backgrounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: usize = 100;
    const got = try paintSource(a, "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='position:fixed;top:0;left:0;right:0;z-index:4'><header style='background:#ffffff;height:40px'><div style='position:absolute;top:10px;left:0;right:0;height:20px;background:#0000ff'></div></header></div>", w, 50);
    try std.testing.expectEqual(@as(u32, 0x0000ff), got.px[20 * w + 50] & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0xffffff), got.px[5 * w + 50] & 0xffffff);
}

// Wikipedia's app badges (2026-12-15): `.app-badge a { color:
// transparent }` hides the label over the badge's sprite; the painter
// dropped the colour's alpha and drew it black.
test "paint: transparent text draws nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: usize = 100;
    const got = try paintSource(a, "<!DOCTYPE html><body style='margin:0;background:#fff;font-size:16px;line-height:20px'><p style='margin:0;color:transparent;text-decoration:underline'>XXXX</p><p style='margin:0;color:rgba(0,0,0,0.9)'>XXXX</p>", w, 40);
    for (got.px[0 .. 20 * w]) |v| try std.testing.expectEqual(@as(u32, 0xffffff), v & 0xffffff);
    var inked = false;
    for (got.px[20 * w .. 40 * w]) |v| inked = inked or v & 0xffffff != 0xffffff;
    try std.testing.expect(inked);
}

// Reddit's search field (2026-12-17): `text-align: center` on the input
// centres its placeholder; it was drawn at the start of the field.
test "paint: a field's placeholder is placed by its text-align" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: usize = 200;
    // The ink's columns, in the field's rows, for each alignment.
    const Ink = struct {
        fn span(px: []const u32, cols: usize, rows: [2]usize) [2]usize {
            var lo: usize = cols;
            var hi: usize = 0;
            for (rows[0]..rows[1]) |y| for (4..cols - 4) |x| if (px[y * cols + x] & 0xffffff != 0xffffff) {
                lo = @min(lo, x);
                hi = @max(hi, x);
            };
            return .{ lo, hi };
        }
    };
    const css = "<!DOCTYPE html><body style='margin:0;background:#fff'><input placeholder='XXXX' style='box-sizing:border-box;width:200px;height:30px;border:0;padding:0 10px;background:#fff;font-size:16px;text-align:";
    const left = try paintSource(a, css ++ "left'>", w, 30);
    const centre = try paintSource(a, css ++ "center'>", w, 30);
    const right = try paintSource(a, css ++ "right'>", w, 30);
    const l = Ink.span(left.px, w, .{ 2, 28 });
    const c = Ink.span(centre.px, w, .{ 2, 28 });
    const r = Ink.span(right.px, w, .{ 2, 28 });
    try std.testing.expect(l[0] >= 10 and l[0] < 14);
    try std.testing.expect(r[1] <= 190 and r[1] > 186);
    // Centred: as far from each side of the content box.
    const before: f64 = @as(f64, @floatFromInt(c[0])) - 10;
    const after: f64 = 190 - @as(f64, @floatFromInt(c[1]));
    try std.testing.expect(@abs(before - after) <= 3);
}

// Reddit's search field (2026-12-17): its textarea's placeholder is
// `color: transparent` (`::placeholder`), a centred copy drawn over it
// instead; moss knew no `::placeholder` and drew both.
test "paint: a field's placeholder takes its ::placeholder colour" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: usize = 120;
    const head = "<!DOCTYPE html><style>input { border: 0; padding: 0; width: 120px; height: 30px; background: #fff; font-size: 16px } .hide::placeholder { color: transparent } .red::-webkit-input-placeholder { color: rgb(255, 0, 0) }</style><body style='margin:0;background:#fff'>";
    const cases = [_]struct { cls: []const u8, ink: enum { none, red, grey } }{ .{ .cls = "hide", .ink = .none }, .{ .cls = "red", .ink = .red }, .{ .cls = "", .ink = .grey } };
    for (cases) |cs| {
        const got = try paintSource(a, try std.fmt.allocPrint(a, "{s}<input class='{s}' placeholder='XXXX'>", .{ head, cs.cls }), w, 30);
        var red = false;
        var grey = false;
        for (got.px[0 .. w * 30]) |v| {
            const c = v & 0xffffff;
            if (c == 0xffffff) continue;
            const r = c >> 16;
            const g = (c >> 8) & 0xff;
            if (r > g + 60) red = true else grey = true;
        }
        switch (cs.ink) {
            .none => try std.testing.expect(!red and !grey),
            .red => try std.testing.expect(red and !grey),
            .grey => try std.testing.expect(grey and !red),
        }
    }
}

// Reddit's gallery (2026-12-17): a tall photo at `width: 100%; height:
// 100%; object-fit: contain` in a fixed-height flex row. Its percentage
// height was taken as auto (the picture's ratio made it twice the row's
// height) and `object-fit` was not known (the picture filled the box).
test "paint: a picture's percentage height and its object-fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A 2×4 blue PNG: half as wide as it is tall.
    const png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAAECAIAAAArjXluAAAAFUlEQVR4nGNkYPjPwMDAxMDAgEEBABlzAQfPROfKAAAAAElFTkSuQmCC";
    const w: usize = 40;
    const h: usize = 50;
    const Case = struct { fit: []const u8, blue: []const [2]usize, white: []const [2]usize };
    const cases = [_]Case{
        // Inside the 40×40 box, centred: 20 wide, 40 tall.
        .{ .fit = "contain", .blue = &.{ .{ 20, 2 }, .{ 20, 38 }, .{ 11, 20 } }, .white = &.{ .{ 5, 20 }, .{ 35, 20 }, .{ 20, 45 } } },
        // Covering it, cut to it.
        .{ .fit = "cover", .blue = &.{ .{ 2, 2 }, .{ 37, 37 } }, .white = &.{.{ 20, 45 }} },
        // Stretched to it (the initial value).
        .{ .fit = "fill", .blue = &.{ .{ 2, 2 }, .{ 37, 37 } }, .white = &.{.{ 20, 45 }} },
    };
    for (cases) |cs| {
        const src = try std.fmt.allocPrint(a, "<!DOCTYPE html><body style='margin:0;background:#fff'><div style='display:flex;height:40px;width:40px'><img src='{s}' style='width:100%;height:100%;object-fit:{s}'></div>", .{ png, cs.fit });
        const doc = try html.parse(a, src, .{});
        var ti: TestImages = .{ .a = a, .doc = doc };
        const px_ = try renderForTestWith(a, src, w, h, .{ .images = ti.images() });
        for (cs.blue) |pt| try std.testing.expectEqual(@as(u32, 0x0000ff), px_[pt[1] * w + pt[0]] & 0xffffff);
        for (cs.white) |pt| try std.testing.expectEqual(@as(u32, 0xffffff), px_[pt[1] * w + pt[0]] & 0xffffff);
    }
}

test "paint: a scaled picture kept at its drawn size paints as it is resampled" {
    // Painted band by band with kept surfaces, as scroll steps paint it:
    // the second band that wants it keeps it whole, the rest draw from
    // that — every band the pixels a resampling draws, a dropped
    // surface (a relayout) keeping it, a decode's `dropAll` not.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAAECAIAAAArjXluAAAAFUlEQVR4nGNkYPjPwMDAxMDAgEEBABlzAQfPROfKAAAAAElFTkSuQmCC";
    const w: usize = 60;
    const h: usize = 90;
    const src = try std.fmt.allocPrint(a, "<!DOCTYPE html><body style='margin:0;background:#fff'><img src='{s}' style='display:block;margin:3px 5px;width:37px;height:61px;object-fit:cover;opacity:1'><img src='{s}' style='display:block;width:51px;height:13px'></body>", .{ png, png });
    const doc = try html.parse(a, src, .{});
    var ti: TestImages = .{ .a = a, .doc = doc };
    const env: style.Env = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocumentWith(a, doc, styles, fixed.fonts(), ti.images(), @floatFromInt(w), @floatFromInt(h));
    const want = try a.alloc(u32, w * h);
    var wc = Canvas.init(want.ptr, w, h);
    wc.fillAll(0xffffff);
    try paintWith(l, &wc, 0, .{});
    const region = try a.alloc(u32, 20_000);
    var sf: Surfaces = .{ .region = region };
    const got = try a.alloc(u32, w * h);
    for (0..4) |round| {
        if (round == 2) sf.drop();
        var c = Canvas.init(got.ptr, w, h);
        c.fillAll(0xffffff);
        var y: usize = 0;
        while (y < h) : (y += 7) {
            c.clip_y0 = y;
            c.clip_y1 = @min(h, y + 7);
            try paintWith(l, &c, 0, .{ .surfaces = &sf });
        }
        try std.testing.expectEqualSlices(u32, want, got);
    }
    try std.testing.expectEqual(@as(u64, 2), sf.pic_made);
    try std.testing.expect(sf.pic_hits > 20);
    sf.dropAll();
    try std.testing.expectEqual(@as(usize, 0), sf.n);
}

// A carousel's track scrolled across (2026-12-18): the slides move left
// by the box's `scroll_left` (a host's, set as a script's `scrollLeft`
// would), clipped to its rounded padding box; a blurred layer keeps its
// ink inside the box it spreads from by three deviations.
test "paint: a box scrolled across, and a blur's reach" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: usize = 200;
    const h: usize = 120;
    const src = "<!DOCTYPE html><body style='margin:0;background:#fff'><div id=t style='display:flex;overflow-x:auto;width:100px;height:40px;margin:10px;border-radius:10px'><div style='flex:0 0 100%;background:#ff0000'></div><div style='flex:0 0 100%;background:#00ff00'></div></div>" ++
        "<div style='width:40px;height:20px;margin:30px 0 0 60px;background:#000000;filter:blur(4px)'></div>";
    const doc = try html.parse(a, src, .{});
    const env: style.Env = .{ .width = @floatFromInt(w), .height = @floatFromInt(h) };
    const sheets = try style.collectDocumentSheets(a, doc, env);
    const styles = try a.create(style.Styles);
    styles.* = try style.compute(a, doc, sheets, env);
    var fixed: layout.FixedFonts = .{};
    const l = try layout.layoutDocument(a, doc, styles, fixed.fonts(), @floatFromInt(w), @floatFromInt(h));
    for (0..l.boxes.len) |i| {
        const b = l.boxes.get(i);
        if (b.node != null and doc.getAttr(b.node.?, "id") != null) {
            l.box(@intCast(i)).scroll_left = 100;
            l.has_scrolled = true;
        }
    }
    const px = try a.alloc(u32, w * h);
    var canvas = Canvas.init(px.ptr, w, h);
    canvas.fillAll(0xffffff);
    try paintWith(l, &canvas, 0, .{ .scratch = a });
    // The second slide where the first was; the rounded corner white.
    try std.testing.expectEqual(@as(u32, 0x00ff00), px[30 * w + 60] & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0xffffff), px[10 * w + 10] & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0xffffff), px[30 * w + 150] & 0xffffff);
    // The blurred box (60..100 x 80..100): dark at its centre, grey at
    // its edge, untouched three deviations out and past.
    const centre = px[90 * w + 80] & 0xff;
    const edge = px[90 * w + 60] & 0xff;
    try std.testing.expect(centre < 90);
    try std.testing.expect(edge > centre and edge < 200);
    try std.testing.expectEqual(@as(u32, 0xffffff), px[90 * w + 46] & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0xffffff), px[90 * w + 115] & 0xffffff);
}

test "paint: the reftests, counted" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = std.Io.Dir.cwd().openDir(io, "tools/testdata/web/reftests", .{ .iterate = true }) catch return error.SkipZigTest;
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".html") or std.mem.endsWith(u8, entry.name, "-ref.html")) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }
    sorted.stable([]const u8, names.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.f);
    var passed: usize = 0;
    for (names.items) |name| {
        const test_src = try dir.readFileAlloc(io, name, a, .limited(1 << 20));
        const ref_name = try std.mem.concat(a, u8, &.{ name[0 .. name.len - ".html".len], "-ref.html" });
        const ref_src = try dir.readFileAlloc(io, ref_name, a, .limited(1 << 20));
        // The reference may ask for a canvas (`<meta name="reftest-size"
        // content="WxH">`); the default is 320×240.
        const size = reftestSize(ref_src);
        const w = size[0];
        const h = size[1];
        const got = try renderForTest(a, test_src, w, h);
        const want = try renderForTest(a, ref_src, w, h);
        var diff: ?usize = null;
        for (got, want, 0..) |g, r, i| if (g != r) {
            diff = i;
            break;
        };
        if (diff == null) passed += 1 else if (verbose) {
            std.debug.print("--- {s}: first difference at ({d}, {d}): {x:0>6} vs {x:0>6}\n", .{ name, diff.? % w, diff.? / w, got[diff.?] & 0xffffff, want[diff.?] & 0xffffff });
            printBounds(got, want, w, h);
        }
    }
    std.debug.print("reftests: {d}/{d} agree\n", .{ passed, names.items.len });
    try std.testing.expectEqual(names.items.len, passed);
    try std.testing.expect(names.items.len >= 16);
}

// Acid2 (tools/fetch-acid2.sh into tools/testdata/acid2, ignored by git):
// the test scrolled to its "Hello World!" anchor on the 400×300 canvas
// of WPT's reftest wrapper, against the pixel-for-pixel CSS reference.
// The count of differing pixels is printed; both renders are written
// as PPMs under zig-out when they differ.
test "paint: Acid2 against its pixel reference" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dir = std.Io.Dir.cwd().openDir(io, "tools/testdata/acid2", .{}) catch {
        std.debug.print("acid2 (host): not fetched (tools/fetch-acid2.sh); skipped\n", .{});
        return error.SkipZigTest;
    };
    defer dir.close(io);
    const test_src = try dir.readFileAlloc(io, "test.html", a, .limited(1 << 20));
    const ref_src = try dir.readFileAlloc(io, "px-reference.html", a, .limited(1 << 20));
    const w: usize = 400;
    const h: usize = 300;
    // The pictures: the document is parsed once more for the image
    // source (the harness parses its own copy to render).
    const doc = try html.parse(a, test_src, .{});
    var ti: TestImages = .{ .a = a, .doc = doc };
    const got = try renderForTestWith(a, test_src, w, h, .{ .images = ti.images(), .scroll_to = "top" });
    const ref_doc = try html.parse(a, ref_src, .{});
    var ri: TestImages = .{ .a = a, .doc = ref_doc };
    const want = try renderForTestWith(a, ref_src, w, h, .{ .images = ri.images() });
    var differ: usize = 0;
    var first: ?usize = null;
    for (got, want, 0..) |g, r, i| if ((g & 0xffffff) != (r & 0xffffff)) {
        differ += 1;
        if (first == null) first = i;
    };
    if (differ == 0) {
        std.debug.print("acid2 (host): agrees with its reference\n", .{});
    } else {
        std.debug.print("acid2 (host): {d} of {d} pixels differ, first at ({d}, {d})\n", .{ differ, w * h, first.? % w, first.? / w });
        for ([_][]const u8{ "zig-out/acid2-got.ppm", "zig-out/acid2-want.ppm" }, [_][]const u32{ got, want }) |path, pix| {
            var ppm: std.ArrayList(u8) = .empty;
            try ppm.print(a, "P6\n{d} {d}\n255\n", .{ w, h });
            for (pix) |v| try ppm.appendSlice(a, &.{ @intCast((v >> 16) & 0xff), @intCast((v >> 8) & 0xff), @intCast(v & 0xff) });
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = ppm.items }) catch {};
        }
    }
    try std.testing.expectEqual(@as(usize, 0), differ);
}

// The WPT reftests (tools/fetch-wpt.sh into tools/testdata/wpt, ignored
// by git): every listed test rendered beside the reference its
// `rel=match` names on an 800×600 canvas with the Ahem face; a count per
// module is printed, never asserted — the number is the measurement.
// Tests with scripts, or a `reftest-wait`, are skipped.
test "paint: the WPT reftest subsets, counted" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var root = std.Io.Dir.cwd().openDir(io, "tools/testdata/wpt", .{ .iterate = true }) catch {
        std.debug.print("wpt: not fetched (tools/fetch-wpt.sh); skipped\n", .{});
        return error.SkipZigTest;
    };
    defer root.close(io);
    var mods: std.ArrayList([]const u8) = .empty;
    var it = root.iterate();
    while (try it.next(io)) |entry| if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, "css-")) try mods.append(a, try a.dupe(u8, entry.name));
    sorted.stable([]const u8, mods.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.f);
    for (mods.items) |mod| {
        var dir = try root.openDir(io, mod, .{ .iterate = true });
        defer dir.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var di = dir.iterate();
        while (try di.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".html") or std.mem.indexOf(u8, entry.name, "-ref") != null) continue;
            try names.append(a, try a.dupe(u8, entry.name));
        }
        sorted.stable([]const u8, names.items, {}, struct {
            fn f(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.f);
        var passed: usize = 0;
        var total: usize = 0;
        for (names.items) |name| {
            const test_src = try dir.readFileAlloc(io, name, a, .limited(1 << 20));
            if (std.mem.indexOf(u8, test_src, "<script") != null or std.mem.indexOf(u8, test_src, "reftest-wait") != null) continue;
            const ref_rel = matchRef(test_src) orelse continue;
            // The reference, relative to the test (`../reference/x` too).
            const ref_src = root.readFileAlloc(io, try std.fs.path.join(a, &.{ mod, ref_rel }), a, .limited(1 << 20)) catch continue;
            total += 1;
            const w: usize = 800;
            const h: usize = 600;
            const got = try renderForTestWith(a, test_src, w, h, .{ .dir = dir });
            const want = try renderForTestWith(a, ref_src, w, h, .{ .dir = dir });
            var diff: ?usize = null;
            for (got, want, 0..) |g, r, i| if ((g & 0xffffff) != (r & 0xffffff)) {
                diff = i;
                break;
            };
            if (diff == null) passed += 1 else if (verbose) {
                std.debug.print("--- wpt/{s}/{s}: first difference at ({d}, {d}): {x:0>6} vs {x:0>6}\n", .{ mod, name, diff.? % w, diff.? / w, got[diff.?] & 0xffffff, want[diff.?] & 0xffffff });
                printBounds(got, want, w, h);
            }
        }
        std.debug.print("wpt/{s}: {d}/{d} agree\n", .{ mod, passed, total });
    }
}

/// Where each render painted anything but white, as a bounding box.
fn printBounds(got: []const u32, want: []const u32, w: usize, h: usize) void {
    for ([_][]const u32{ got, want }, [_][]const u8{ "got", "want" }) |pix, label| {
        var x0: usize = w;
        var y0: usize = h;
        var x1: usize = 0;
        var y1: usize = 0;
        for (pix, 0..) |v, i| if (v & 0xffffff != 0xffffff) {
            x0 = @min(x0, i % w);
            x1 = @max(x1, i % w + 1);
            y0 = @min(y0, i / w);
            y1 = @max(y1, i / w + 1);
        };
        std.debug.print("    {s}: painted ({d},{d})-({d},{d})\n", .{ label, x0, y0, x1, y1 });
    }
}

/// The `rel=match` reference a WPT test names (the first).
fn matchRef(src: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, src, at, "<link")) |i| {
        const end = std.mem.indexOfScalarPos(u8, src, i, '>') orelse return null;
        const tag = src[i..end];
        at = end;
        if (std.mem.indexOf(u8, tag, "rel=\"match\"") == null and std.mem.indexOf(u8, tag, "rel=match") == null) continue;
        const hp = std.mem.indexOf(u8, tag, "href=") orelse continue;
        var v = tag[hp + 5 ..];
        if (v.len > 0 and v[0] == '"') {
            v = v[1..];
            const q = std.mem.indexOfScalar(u8, v, '"') orelse continue;
            return v[0..q];
        }
        const sp = std.mem.indexOfAny(u8, v, " \t\r\n/>") orelse v.len;
        return v[0..sp];
    }
    return null;
}

// A line with hundreds of inline boxes: the spans appended for them grow
// the fragment list while the line's own fragments are being read
// (Wikipedia's front page found the slice taken once pointing into the
// list's freed buffer).
test "paint: a line of many inline boxes survives the fragment list growing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "<body style='margin:0;width:4000px'><p>");
    for (0..400) |i| {
        var b: [32]u8 = undefined;
        try src.appendSlice(a, try std.fmt.bufPrint(&b, "<b><i>x{d}</i></b> ", .{i}));
    }
    try src.appendSlice(a, "</p></body>");
    _ = try renderForTest(a, src.items, 4096, 64);
}

test "paint: a right-to-left field sets its text at the right, the caret where its bias says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const w: usize = 200;
    const h: usize = 30;
    const src = "<body style='margin:0'><input dir=rtl value='אבג abc' style='width:150px;border:0;padding:0;margin:0;font-size:16px'>";
    const got = try paintSource(a, src, w, h);
    // Cells are 8 px: 7 of them, 56 px, flush with the box's right (150).
    var lo: usize = w;
    var hi: usize = 0;
    for (0..h) |y| for (0..w) |x| if (got.px[y * w + x] & 0xffffff != 0xffffff) {
        lo = @min(lo, x);
        hi = @max(hi, x);
    };
    try std.testing.expect(lo >= 94 and lo <= 96);
    try std.testing.expect(hi >= 147 and hi < 150);
    // The visual line: "abc" (level 2) at the left of the Hebrew.
    var cells: [32]textrun.Cell = undefined;
    const v = fieldVisual(got.l.fonts, .{ .size = 16 }, "אבג abc", .rtl, &cells);
    try std.testing.expect(v.rtl);
    try std.testing.expectEqual(@as(f32, 56), v.width);
    // The caret at the start (offset 0) is at the right; after "abc"
    // (the end) it is between the space and "abc"... at the left edge of
    // the line's logical end: abc's right edge.
    try std.testing.expectEqual(@as(f32, 56), v.x(.{ .offset = 0, .bias = .next }));
    try std.testing.expectEqual(@as(f32, 24), v.x(.{ .offset = 10, .bias = .prev }));
    // A selection of the space and "ab": two rectangles (the space by the
    // Hebrew, "ab" at the left).
    var rects: [4][2]f32 = undefined;
    const sel = v.selection(6, 9, &rects);
    try std.testing.expectEqual(@as(usize, 2), sel.len);
    try std.testing.expectEqual(@as(f32, 0), sel[0][0]);
    try std.testing.expectEqual(@as(f32, 16), sel[0][1]);
}
