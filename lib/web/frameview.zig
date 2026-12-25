//! Frames that show (DESIGN, "Frames laid out, painted and handed
//! input"): an `<iframe>`'s document — its own document, origin and realm
//! in the page's engine (`script.Page`) — styled and laid out at the
//! element's content box, with its own viewport (media queries, viewport
//! units, `position: fixed`) and its own scroll, painted into its
//! parent's picture where the element's content box is (`paint.Frames`),
//! and hit-tested through, so the host can hand the user's input to the
//! frame's document alone.
//!
//! The host (the page domain, `webshot`, the tests) owns everything
//! outside: the memory the layouts live in, the fonts, how a frame's
//! sheet is fetched (as the frame's document: `script.Page.slotOf`),
//! when to sync and what to repaint. This module keeps one `View` per
//! frame that has a box: its styles and layout in an arena of its own
//! over the host's allocator, bounded by `frame_budget`; a frame whose
//! document changed is laid out again whole (frames are small; the
//! page's incremental machinery is the page's), and a frame whose
//! element's size changed likewise. A frame with no box (`display:
//! none`, an element not rendered) has no view: its document lives and
//! its scripts run, nothing is laid out for it.
//!
//! Security: the views are read by the host's painter only; nothing here
//! hands a frame's pixels or boxes to any script. A script asks the
//! geometry of its own document's nodes alone (the host's hooks answer
//! for `Page.cur`), and the page's canvas has no readback (`getContext`
//! answers null).
const std = @import("std");
const dom = @import("dom.zig");
const style = @import("style.zig");
const layout = @import("layout.zig");
const paint = @import("paint.zig");
const script = @import("script.zig");
const url = @import("url.zig");
const ui = @import("../ui.zig");

const NodeId = dom.NodeId;
const Layout = layout.Layout;
const Canvas = ui.Canvas;

/// How deep frames nest and are still laid out: the page's frames are 1,
/// theirs 2, and so on. A frame deeper than this runs and is not shown
/// (its box paints empty), said once a page.
pub const max_depth = 4;
/// Frames shown at once (the host's frame slots are 14; `srcdoc` and
/// `about:blank` frames take none).
pub const max_views = 24;
/// What one frame's styles, sheets and layout may hold: a frame whose
/// layout needs more is painted empty, said with what it reached. A
/// small frame holds about 3.5 MB (2 MB of it the layout's scratch,
/// `layout.scratch_size`), an embedded post of 3,000 nodes with its
/// sheets about 6 (DESIGN's per-box and per-style costs).
pub const frame_budget: usize = 16 << 20;
/// What all of them may hold together.
pub const total_budget: usize = 48 << 20;

pub const Host = struct {
    ctx: *anyopaque,
    /// Where the views' arenas take their memory.
    alloc: std.mem.Allocator,
    fonts: layout.Fonts,
    /// The user-agent sheet (parsed once by the host).
    ua: style.Sheet,
    /// The environment the page is styled in (its appearance); each
    /// frame's viewport replaces the sizes.
    env: style.Env,
    /// Device pixels per CSS pixel (`style.px_scale`, the page zoom).
    scale: f64 = 1,
    /// A linked sheet of frame document `di`, fetched as that document
    /// (its slot: the host's record of the frame decides what may be
    /// sent), into `a`; null when there is none or it cannot be fetched.
    /// Null hook: a frame's linked sheets are not read.
    sheet: ?*const fn (ctx: *anyopaque, di: u32, abs_url: []const u8, a: std.mem.Allocator) ?[]const u8 = null,
    /// A line for the host's log.
    log: ?*const fn (ctx: *anyopaque, text: []const u8) void = null,
    /// A frame's pictures, as its layout and paint ask for them
    /// (`layout.Images`, whose context is the frame's `View`: its `di`
    /// says whose node a number is). Null: a frame's pictures are boxes
    /// of their attribute size, empty.
    images: ?*const layout.Images.VTable = null,
    /// The fonts frame view `v`'s text is set in (the system's and its
    /// own `@font-face` faces, never another document's). Null: `fonts`.
    fonts_for: ?*const fn (ctx: *anyopaque, v: *View) layout.Fonts = null,
    /// Frame `di`'s sheets were read: the host loads the faces their
    /// `@font-face` rules declare (fetched as the frame), before its
    /// layout. Null: a frame's faces are not loaded.
    faces: ?*const fn (ctx: *anyopaque, di: u32, sheets: []const style.Sheet) void = null,
};

/// Scroll containers kept per frame (their offsets survive its layouts).
pub const max_scrolls = 16;
pub const Scroll = struct { node: NodeId, top: f64 = 0, left: f64 = 0 };

/// A counting allocator over the host's: refuses past its limit (the
/// frame's budget) and past the views' total.
const Limited = struct {
    child: std.mem.Allocator,
    used: usize = 0,
    limit: usize = frame_budget,
    total: *usize,
    peak: usize = 0,

    fn allocator(l: *Limited) std.mem.Allocator {
        return .{ .ptr = l, .vtable = &vtable };
    }
    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    fn room(l: *const Limited, n: usize) bool {
        return l.used + n <= l.limit and l.total.* + n <= total_budget;
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (!l.room(len)) return null;
        const p = l.child.rawAlloc(len, al, ra) orelse return null;
        l.used += len;
        l.total.* += len;
        l.peak = @max(l.peak, l.used);
        return p;
    }
    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and !l.room(new_len - mem.len)) return false;
        if (!l.child.rawResize(mem, al, new_len, ra)) return false;
        l.account(mem.len, new_len);
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        if (new_len > mem.len and !l.room(new_len - mem.len)) return null;
        const p = l.child.rawRemap(mem, al, new_len, ra) orelse return null;
        l.account(mem.len, new_len);
        return p;
    }
    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const l: *Limited = @ptrCast(@alignCast(ctx));
        l.child.rawFree(mem, al, ra);
        l.account(mem.len, 0);
    }
    fn account(l: *Limited, old: usize, new: usize) void {
        if (new >= old) {
            l.used += new - old;
            l.total.* += new - old;
        } else {
            l.used -|= old - new;
            l.total.* -|= old - new;
        }
        l.peak = @max(l.peak, l.used);
    }
};

/// One frame shown: where its viewport is, what it holds.
pub const View = struct {
    used: bool = false,
    /// The frame's document (`script.Page.docs`), its parent's, and the
    /// parent's `Document` (what a layout names: `Layout.doc`), its
    /// element there, how deep it is (the page's frames: 1).
    di: u32 = 0,
    parent: u32 = 0,
    parent_doc: ?*const dom.Document = null,
    node: NodeId = 0,
    depth: u8 = 1,
    /// Its viewport, device pixels: the element's content box.
    w: f64 = 0,
    h: f64 = 0,
    /// Where that box is in the parent's document as `layout.hitTest`
    /// takes coordinates (a fixed box's place plus the parent's scroll),
    /// and the parent's scroll when it was found.
    x: f64 = 0,
    y: f64 = 0,
    /// Its element is in a fixed subtree of its parent's layout: it stays
    /// where it is in the parent's viewport whatever the parent's scroll,
    /// `fixed_y` being its place there (`y` less the parent's scroll when
    /// it was found; `x` is the viewport's already).
    fixed: bool = false,
    fixed_y: f64 = 0,
    /// Its own scroll (device pixels), down and across.
    scroll_y: f64 = 0,
    scroll_x: f64 = 0,
    /// Its scroll containers' offsets (`overflow: auto` boxes inside it),
    /// by node, set on their boxes after each of its layouts.
    scrolls: [max_scrolls]Scroll = undefined,
    n_scrolls: usize = 0,
    /// How far its document reaches across (device pixels), found at its
    /// layout.
    extent_x: f64 = 0,
    /// It holds a scroll container that can scroll (the window must give
    /// a wheel over it to the page even when the frame itself does not
    /// scroll).
    scrollers: bool = false,
    limited: Limited = undefined,
    arena: std.heap.ArenaAllocator = undefined,
    styles: ?*style.Styles = null,
    l: ?*Layout = null,
    /// Its document changed, or its size, since it was laid out.
    stale: bool = true,
    /// Its last layout ran out of its budget: painted empty until its
    /// document or size changes.
    failed: bool = false,
    /// Seen by the sync in progress.
    seen: bool = false,
    /// Laid out or scrolled since the host last took the damage.
    dirty: bool = false,
    /// Laid out (for the log and the tests).
    layouts: u32 = 0,
    /// Its sheets have `:hover`, `:active` or `:focus` rules: the element
    /// under the pointer matters to its styles.
    interactive: bool = false,

    /// The frame's document's height (device pixels), its scroll's reach.
    pub fn extent(v: *const View) f64 {
        const l = v.l orelse return 0;
        return @max(v.h, l.get(l.root).h);
    }
    pub fn maxScroll(v: *const View) f64 {
        return @max(0, v.extent() - v.h);
    }
    pub fn maxScrollX(v: *const View) f64 {
        return @max(0, @round(v.extent_x - v.w));
    }

    /// The kept offset of scroll container `node` ([top, left]).
    pub fn containerScroll(v: *const View, node: NodeId) [2]f64 {
        for (v.scrolls[0..v.n_scrolls]) |s| if (s.node == node) return .{ s.top, s.left };
        return .{ 0, 0 };
    }

    fn scrollEntry(v: *View, node: NodeId) ?*Scroll {
        for (v.scrolls[0..v.n_scrolls]) |*s| if (s.node == node) return s;
        if (v.n_scrolls == max_scrolls) return null;
        v.scrolls[v.n_scrolls] = .{ .node = node };
        v.n_scrolls += 1;
        return &v.scrolls[v.n_scrolls - 1];
    }

    /// Every kept container offset set on its box, clamped to what this
    /// layout allows (the page's `applyContainerScrolls`, for a frame).
    fn applyScrolls(v: *View) void {
        const l = v.l orelse return;
        l.has_scrolled = false;
        for (v.scrolls[0..v.n_scrolls]) |*s| {
            const bid = boxOf(l, s.node) orelse continue;
            s.top = @min(s.top, layout.scrollMax(l, bid));
            s.left = @min(s.left, layout.scrollMaxX(l, bid));
            l.box(bid).scroll_top = s.top;
            l.box(bid).scroll_left = s.left;
            if (s.top > 0 or s.left > 0) l.has_scrolled = true;
        }
    }
};

/// The principal box of element `node` in `l`, if laid out.
pub fn boxOf(l: *const Layout, node: NodeId) ?layout.BoxId {
    var bi: usize = 0;
    while (bi < l.boxes.len) {
        const run = l.boxes.slice(bi);
        const base = bi;
        bi += run.len;
        for (run, 0..) |*b, k| if (b.node == node and b.kind != .text and b.kind != .inline_box and b.laid_out) return @intCast(base + k);
    }
    return null;
}

/// Where a point lands: document `di` (0: the page's own), the node
/// there (null: the viewport), and the point in that document's viewport
/// (device pixels).
pub const Hit = struct { di: u32 = 0, node: ?NodeId = null, x: f64 = 0, y: f64 = 0, view: ?*View = null };

pub const Views = struct {
    list: [max_views]View = [_]View{.{}} ** max_views,
    /// Bytes the views' arenas hold now, together.
    total: usize = 0,
    /// The host's focus inside a frame (its caret and ring are painted
    /// in that frame's document, not the page's).
    focus_di: u32 = 0,
    focus: ?NodeId = null,
    caret: ?paint.Caret = null,
    /// Said once a page: a frame nested too deep, too many frames.
    said_deep: bool = false,
    said_many: bool = false,
    /// The host took the views' memory back (`dropAll` under pressure):
    /// no frame is laid out until `release`.
    held: bool = false,
    /// The page's own scroll as the host last said it (`sync`, `hit`, or
    /// set when it scrolls): where a frame fixed in the page's viewport
    /// is in its document.
    root_scroll: f64 = 0,

    /// The painter's hook (`paint.Options.frames`).
    pub fn painter(vs: *Views) paint.Frames {
        return .{ .ctx = vs, .paint = paintFrame };
    }

    pub fn find(vs: *Views, parent_doc: *const dom.Document, node: NodeId) ?*View {
        for (&vs.list) |*v| if (v.used and v.parent_doc == parent_doc and v.node == node) return v;
        return null;
    }

    pub fn ofDoc(vs: *Views, di: u32) ?*View {
        if (di == 0) return null;
        for (&vs.list) |*v| if (v.used and v.di == di) return v;
        return null;
    }

    pub fn count(vs: *const Views) usize {
        var n: usize = 0;
        for (vs.list) |v| n += @intFromBool(v.used);
        return n;
    }

    fn drop(vs: *Views, v: *View) void {
        _ = vs;
        if (!v.used) return;
        v.arena.deinit();
        v.* = .{};
    }

    /// Every view let go (a new document, or the host's memory wanted
    /// back): `hold` keeps them from being made again until `release`.
    pub fn dropAll(vs: *Views, hold: bool) void {
        for (&vs.list) |*v| vs.drop(v);
        vs.total = 0;
        vs.held = hold;
        vs.focus_di = 0;
        vs.focus = null;
        vs.caret = null;
    }

    pub fn release(vs: *Views) void {
        vs.held = false;
        vs.said_deep = false;
        vs.said_many = false;
    }

    /// What a sync did.
    pub const Synced = struct {
        laid_out: u32 = 0,
        /// Views made or let go (the parent's picture changes where they were).
        made: u32 = 0,
        dropped: u32 = 0,
        failed: u32 = 0,
    };

    /// Bring the views up to date with the page's layout `root` (its
    /// scroll `root_scroll`): every frame element with a box gets a view
    /// at its content box, laid out again when its document changed
    /// (`script.Page.takeFrameChanged`) or its size did, then its own
    /// frames likewise; views whose element has no box any more go. The
    /// frames' windows hear their sizes (`setFrameViewport`).
    pub fn sync(vs: *Views, page: *script.Page, root: *const Layout, root_scroll: f64, host: Host) Synced {
        var out: Synced = .{};
        vs.root_scroll = root_scroll;
        for (&vs.list) |*v| v.seen = false;
        if (!vs.held and page.live_frames > 0) vs.walk(page, 0, root, root_scroll, 1, host, &out);
        for (&vs.list) |*v| if (v.used and !v.seen) {
            vs.drop(v);
            out.dropped += 1;
        };
        // A frame with no box is told it was looked at (its observers
        // see nothing in view).
        page.framesUnlaidLook();
        return out;
    }

    fn walk(vs: *Views, page: *script.Page, parent: u32, l: *const Layout, scroll_y: f64, depth: u8, host: Host, out: *Synced) void {
        var bi: usize = 0;
        while (bi < l.boxes.len) {
            const run = l.boxes.slice(bi);
            const base = bi;
            bi += run.len;
            for (run, 0..) |*b, k| {
                const node = b.node orelse continue;
                if (b.kind == .text or b.kind == .inline_box or !b.laid_out) continue;
                if (b.style.display == .none or !l.doc.isHtml(node, "iframe")) continue;
                const di = page.frameOf(parent, node) orelse continue;
                const id: layout.BoxId = @intCast(base + k);
                if (depth > max_depth) {
                    if (!vs.said_deep) {
                        vs.said_deep = true;
                        say(host, "frames: a frame nested deeper than {d} runs and is not shown", .{max_depth});
                    }
                    continue;
                }
                const v = vs.ofDoc(di) orelse blk: {
                    const slot = for (&vs.list) |*s| {
                        if (!s.used) break s;
                    } else {
                        if (!vs.said_many) {
                            vs.said_many = true;
                            say(host, "frames: more than {d} frames shown at once; the rest are empty", .{max_views});
                        }
                        continue;
                    };
                    slot.* = .{ .used = true, .di = di };
                    slot.limited = .{ .child = host.alloc, .total = &vs.total };
                    slot.arena = std.heap.ArenaAllocator.init(slot.limited.allocator());
                    out.made += 1;
                    break :blk slot;
                };
                v.seen = true;
                v.parent = parent;
                v.parent_doc = l.doc;
                v.node = node;
                v.depth = depth;
                const cw = @round(@max(0, b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3]));
                const ch = @round(@max(0, b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2]));
                v.x = @round(b.x + b.border[3] + b.padding[3] + layout.flowOffsetX(l, id));
                v.fixed = layout.inFixed(l, id);
                v.y = @round(b.y + b.border[0] + b.padding[0] + layout.flowOffset(l, id, scroll_y) + (if (v.fixed) scroll_y else 0));
                v.fixed_y = v.y - scroll_y;
                if (cw != v.w or ch != v.h) {
                    v.w = cw;
                    v.h = ch;
                    v.stale = true;
                    v.failed = false;
                    const s = if (host.scale > 0) host.scale else 1;
                    page.setFrameViewport(di, @intFromFloat(@round(cw / s)), @intFromFloat(@round(ch / s)));
                }
                if (page.takeFrameChanged(di)) {
                    v.stale = true;
                    v.failed = false;
                }
                if (v.stale and !v.failed) {
                    vs.layOut(page, v, host);
                    out.laid_out += 1;
                    if (v.failed) out.failed += 1;
                }
                if (v.l) |fl| vs.walk(page, di, fl, v.scroll_y, depth + 1, host, out);
            }
        }
    }

    /// Lay view `v`'s document out at its size, from nothing, in its own
    /// arena: its sheets (the user agent's, then its own `<style>`s and
    /// links fetched as it), the cascade for its viewport, the layout. Out
    /// of its budget: nothing, said, and painted empty.
    fn layOut(vs: *Views, page: *script.Page, v: *View, host: Host) void {
        _ = vs;
        v.stale = false;
        v.dirty = true;
        v.styles = null;
        v.l = null;
        _ = v.arena.reset(.free_all);
        v.limited.peak = 0;
        if (v.w <= 0 or v.h <= 0) return;
        const a = v.arena.allocator();
        const s = if (host.scale > 0) host.scale else 1;
        var env = host.env;
        env.width = v.w / s;
        env.height = v.h / s;
        const doc = page.docAt(v.di);
        var lctx: SheetCtx = .{ .host = host, .di = v.di, .base = page.docBase(v.di), .a = a };
        const loader: ?style.Loader = if (host.sheet != null) .{ .ctx = @ptrCast(&lctx), .fetch = SheetCtx.fetch } else null;
        const saved_scale = style.px_scale;
        style.px_scale = s;
        defer style.px_scale = saved_scale;
        // A layout that fails leaves itself as the one in progress (for a
        // page's out-of-memory line): never a frame's, whose arena goes.
        defer layout.in_progress = null;
        const made = blk: {
            const sheets = style.collectDocumentSheetsLoading(a, doc, env, host.ua, loader) catch break :blk false;
            if (host.faces) |f| f(host.ctx, v.di, sheets);
            const st = a.create(style.Styles) catch break :blk false;
            st.* = style.compute(a, doc, sheets, env) catch break :blk false;
            const fonts = if (host.fonts_for) |f| f(host.ctx, v) else host.fonts;
            const images: ?layout.Images = if (host.images) |vt| .{ .ctx = @ptrCast(v), .vtable = vt } else null;
            const fl = layout.layoutDocumentWith(a, doc, st, fonts, images, v.w, v.h) catch break :blk false;
            v.interactive = style.sheetsInteractive(sheets);
            v.styles = st;
            v.l = fl;
            break :blk true;
        };
        v.layouts += 1;
        if (!made) {
            const peak = v.limited.peak;
            _ = v.arena.reset(.free_all);
            v.styles = null;
            v.l = null;
            v.failed = true;
            var ub: [160]u8 = undefined;
            const u = page.docUrl(v.di);
            say(host, "frames: {s} is painted empty: its layout ran out of memory at {d} KB (a frame may hold {d} KB, the frames {d} KB together)", .{ std.fmt.bufPrint(&ub, "{s}", .{u[0..@min(u.len, 120)]}) catch "a frame", peak / 1024, frame_budget / 1024, total_budget / 1024 });
            return;
        }
        v.applyScrolls();
        v.extent_x = if (v.l) |fl| layout.scrollExtentX(fl, fl.root) else 0;
        v.scrollers = false;
        if (v.l) |fl| {
            var bi: usize = 0;
            while (bi < fl.boxes.len and !v.scrollers) : (bi += 1) {
                const b = fl.get(@intCast(bi));
                if (b.laid_out and layout.isScrollContainer(b) and layout.scrollMax(fl, @intCast(bi)) > 0) v.scrollers = true;
            }
        }
        v.scroll_y = std.math.clamp(v.scroll_y, 0, v.maxScroll());
        v.scroll_x = std.math.clamp(v.scroll_x, 0, v.maxScrollX());
        // Its window's observers look at the next turn (the page's own
        // update after each of its layouts likewise).
        page.frameLaidOut(v.di);
    }

    /// Where view `v`'s content box is in its parent's layout, as
    /// `layout.hitTest` takes coordinates there: a fixed one moves with
    /// the parent's scroll (it stays in the parent's viewport).
    fn placeX(vs: *Views, v: *const View) f64 {
        if (!v.fixed) return v.x;
        return v.x + vs.parentScroll(v)[0];
    }
    fn placeY(vs: *Views, v: *const View) f64 {
        if (!v.fixed) return v.y;
        return v.fixed_y + vs.parentScroll(v)[1];
    }
    /// The scroll ([across, down]) of the document holding `v`'s element.
    fn parentScroll(vs: *Views, v: *const View) [2]f64 {
        if (v.parent == 0) return .{ 0, vs.root_scroll };
        const p = vs.ofDoc(v.parent) orelse return .{ 0, 0 };
        return .{ p.scroll_x, p.scroll_y };
    }

    /// Take the damage the views made since the last take: each view laid
    /// out or scrolled, as a rectangle of the page's document (clipped to
    /// the frames around it); false when there are more than `out` holds.
    pub fn takeDamage(vs: *Views, out: [][4]f64, n_out: *usize) bool {
        n_out.* = 0;
        var ok = true;
        for (&vs.list) |*v| if (v.used and v.dirty) {
            v.dirty = false;
            const r = vs.rootRect(v) orelse continue;
            if (n_out.* == out.len) {
                ok = false;
                continue;
            }
            out[n_out.*] = r;
            n_out.* += 1;
        };
        return ok;
    }

    /// View `v`'s viewport as a rectangle of the page's own document,
    /// through the frames around it (each moves it by its place and its
    /// scroll and clips it to its viewport); null when nothing of it
    /// shows.
    pub fn rootRect(vs: *Views, v: *const View) ?[4]f64 {
        var x0 = vs.placeX(v);
        var y0 = vs.placeY(v);
        var x1 = x0 + v.w;
        var y1 = y0 + v.h;
        var cur = v;
        var guard: usize = 0;
        while (cur.parent != 0) : (guard += 1) {
            if (guard > max_depth) return null;
            const p = vs.ofDoc(cur.parent) orelse return null;
            const px = vs.placeX(p);
            const py = vs.placeY(p);
            x0 = @max(0, x0 - p.scroll_x) + px;
            x1 = @min(p.w, x1 - p.scroll_x) + px;
            y0 = @max(0, y0 - p.scroll_y) + py;
            y1 = @min(p.h, y1 - p.scroll_y) + py;
            cur = p;
        }
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ x0, y0, x1 - x0, y1 - y0 };
    }

    /// View `v`'s viewport's top left in the page's own document, through
    /// the frames around it (unclipped): where its (0, 0) is drawn, less
    /// the page's scroll.
    pub fn origin(vs: *Views, v: *const View) [2]f64 {
        var x = vs.placeX(v);
        var y = vs.placeY(v);
        var cur = v;
        var guard: usize = 0;
        while (cur.parent != 0 and guard <= max_depth) : (guard += 1) {
            const p = vs.ofDoc(cur.parent) orelse break;
            x += vs.placeX(p) - p.scroll_x;
            y += vs.placeY(p) - p.scroll_y;
            cur = p;
        }
        return .{ x, y };
    }

    /// Whether view `v`'s element is fixed in the page's viewport (it or
    /// a frame around it): the window is told so, and its place is the
    /// viewport's whatever the page's scroll.
    pub fn pinned(vs: *Views, v: *const View) bool {
        var cur = v;
        var guard: usize = 0;
        while (guard <= max_depth) : (guard += 1) {
            if (cur.parent == 0) return cur.fixed;
            cur = vs.ofDoc(cur.parent) orelse return false;
        }
        return false;
    }

    /// Where the page's viewport point (`x`, `y`: device pixels, `y` with
    /// the page's scroll added, as `layout.hitTest` takes it) lands,
    /// through every frame it falls in: the innermost document and node,
    /// and the point in that document's viewport.
    pub fn hit(vs: *Views, root: *const Layout, root_scroll: f64, x: f64, y: f64) Hit {
        vs.root_scroll = root_scroll;
        var out: Hit = .{ .di = 0, .x = x, .y = y - root_scroll };
        var l = root;
        var sx = x;
        var sy = y;
        var scroll = root_scroll;
        var scroll_x: f64 = 0;
        var guard: usize = 0;
        while (guard <= max_depth) : (guard += 1) {
            const node = layout.hitTestScrolled(l, sx, sy, scroll_x, scroll) orelse {
                out.node = null;
                return out;
            };
            out.node = node;
            if (!l.doc.isHtml(node, "iframe")) return out;
            const v = vs.find(l.doc, node) orelse return out;
            const fl = v.l orelse return out;
            // On its border or padding: the element itself.
            const px = vs.placeX(v);
            const py = vs.placeY(v);
            if (sx < px or sx >= px + v.w or sy < py or sy >= py + v.h) return out;
            const vx = sx - px;
            const vy = sy - py;
            out = .{ .di = v.di, .node = null, .x = vx, .y = vy, .view = v };
            l = fl;
            sx = vx + v.scroll_x;
            sy = vy + v.scroll_y;
            scroll = v.scroll_y;
            scroll_x = v.scroll_x;
        }
        return out;
    }

    /// Scroll frame view `v` by `dy` (device pixels), within its reach;
    /// the part it could not take (to chain to its parent). The frame's
    /// window hears its new offset.
    pub fn scrollBy(vs: *Views, page: *script.Page, v: *View, dy: f64, scale: f64) f64 {
        _ = vs;
        const was = v.scroll_y;
        v.scroll_y = std.math.clamp(@round(v.scroll_y + dy), 0, v.maxScroll());
        if (v.scroll_y != was) {
            v.dirty = true;
            const s = if (scale > 0) scale else 1;
            page.setFrameScroll(v.di, v.scroll_x / s, v.scroll_y / s);
        }
        return dy - (v.scroll_y - was);
    }

    /// Scroll frame view `v` across by `dx` (device pixels), within its
    /// reach; what it could not take.
    pub fn scrollByX(vs: *Views, page: *script.Page, v: *View, dx: f64, scale: f64) f64 {
        _ = vs;
        const was = v.scroll_x;
        v.scroll_x = std.math.clamp(@round(v.scroll_x + dx), 0, v.maxScrollX());
        if (v.scroll_x != was) {
            v.dirty = true;
            const s = if (scale > 0) scale else 1;
            page.setFrameScroll(v.di, v.scroll_x / s, v.scroll_y / s);
        }
        return dx - (v.scroll_x - was);
    }

    /// Frame `di` scrolled to (`x`, `y`) (device pixels) by its own script.
    pub fn scrollTo(vs: *Views, page: *script.Page, di: u32, x: f64, y: f64, scale: f64) void {
        const v = vs.ofDoc(di) orelse return;
        _ = vs.scrollByX(page, v, x - v.scroll_x, scale);
        _ = vs.scrollBy(page, v, y - v.scroll_y, scale);
    }

    /// The wheel over node `at` of frame view `v` (null: its viewport):
    /// the innermost scroll container around it that can move that way
    /// takes it (its `scroll` event owed, `script.Page.frameElementScrolled`),
    /// else the frame's viewport; what neither could take is returned, to
    /// chain to the frame around it.
    pub fn wheel(vs: *Views, page: *script.Page, v: *View, at: ?NodeId, dy: f64, scale: f64) f64 {
        if (v.l) |l| if (at) |start| {
            const doc = l.doc;
            var cur: ?NodeId = start;
            while (cur) |n| : (cur = doc.flatParent(n)) {
                const bid = boxOf(l, n) orelse continue;
                const b = l.get(bid);
                if (!layout.isScrollContainer(b)) continue;
                const max = layout.scrollMax(l, bid);
                if (max <= 0) continue;
                const top = v.containerScroll(n)[0];
                const want = @floor(@min(max, @max(0, layout.snapScroll(l, bid, 1, top, top + dy, dy))));
                if (want == top) continue; // at its end: the wheel goes on up
                if (vs.setContainer(page, v, n, 1, want)) return 0;
            }
        };
        return vs.scrollBy(page, v, dy, scale);
    }

    /// Scroll container `node` of frame view `v` set to `value` on `axis`
    /// (0 across, 1 down: device pixels, clamped to its reach) — by the
    /// wheel or its script's `scrollTop`/`scrollLeft`. True when it moved:
    /// its box is damage, its `scroll` event owed.
    pub fn setContainer(vs: *Views, page: *script.Page, v: *View, node: NodeId, axis: u1, value: f64) bool {
        _ = vs;
        const l = v.l orelse return false;
        const bid = boxOf(l, node) orelse return false;
        const max = if (axis == 1) layout.scrollMax(l, bid) else layout.scrollMaxX(l, bid);
        const want = @floor(std.math.clamp(value, 0, @max(0, max)));
        const e = v.scrollEntry(node) orelse return false;
        const was = if (axis == 1) e.top else e.left;
        if (want == was) return false;
        if (axis == 1) e.top = want else e.left = want;
        v.applyScrolls();
        v.dirty = true;
        page.frameElementScrolled(v.di, node);
        // Its observers look again (what is in view moved).
        page.frameLaidOut(v.di);
        return true;
    }
};

fn say(host: Host, comptime fmt: []const u8, args: anytype) void {
    const f = host.log orelse return;
    var buf: [320]u8 = undefined;
    f(host.ctx, std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// A frame's linked sheets: resolved against the frame's own URL (or the
/// sheet that imports them) and fetched through the host as the frame.
const SheetCtx = struct {
    host: Host,
    di: u32,
    base: []const u8,
    a: std.mem.Allocator,

    fn fetch(ctx: *anyopaque, href: []const u8, base: ?[]const u8) ?style.Loader.Loaded {
        const c: *SheetCtx = @ptrCast(@alignCast(ctx));
        const f = c.host.sheet orelse return null;
        const b = url.parse(c.a, base orelse c.base, null) catch return null;
        const u = url.resolve(c.a, href, &b) catch return null;
        const abs = u.href(c.a) catch return null;
        const text = f(c.host.ctx, c.di, abs, c.a) orelse return null;
        return .{ .text = text, .url = abs };
    }
};

/// The painter's hook: the frame element `node` of `parent` holds,
/// painted into the content box at canvas (`x`, `y`), `w` by `h`, as its
/// own document — its root background if it has one (else transparent:
/// what is behind the element shows), its fixed boxes in its viewport,
/// scrolled by its own scroll — with the focus and caret when the host's
/// focus is in it. The kept filtered surfaces, the ink and the skip list
/// are the page's (keyed by its nodes) and are not passed down.
fn paintFrame(ctx: *anyopaque, parent: *const Layout, node: NodeId, canvas: *const Canvas, x: f64, y: f64, w: f64, h: f64, opts: paint.Options) paint.Error!void {
    const vs: *Views = @ptrCast(@alignCast(ctx));
    _ = w;
    _ = h;
    const v = vs.find(parent.doc, node) orelse return;
    const l = v.l orelse return;
    var o: paint.Options = .{
        .scratch = opts.scratch,
        .accent = opts.accent,
        .frame = opts.frame,
        .face = opts.face,
        .notes = opts.notes,
        .profile = opts.profile,
        .frames = opts.frames,
        .view_top = y,
        .dx = -x,
        .scroll_x = v.scroll_x,
    };
    if (vs.focus_di == v.di) {
        o.focus = vs.focus;
        o.caret = vs.caret;
    }
    try paint.paintWith(l, canvas, v.scroll_y - y, o);
}

// ---------------------------------------------------------------- tests

const html = @import("html.zig");
const js = @import("../js.zig");

fn byId(doc: *const dom.Document, want: []const u8) ?NodeId {
    var w = doc.walk(dom.document_id);
    while (w.next()) |n| if (doc.get(n).kind == .element) if (doc.getAttr(n, "id")) |v| if (std.mem.eql(u8, v, want)) return n;
    return null;
}

/// A page with frames, as a host has it: the engine over the markup, the
/// frames' documents from `docs` (by URL), the page laid out, the views
/// synced, painted into a canvas.
const TestFrames = struct {
    arena: std.heap.ArenaAllocator,
    region: []u8,
    vm: *js.vm.Vm,
    doc: *dom.Document,
    page: script.Page,
    docs: []const [2][]const u8,
    ua: style.Sheet,
    fixed: layout.FixedFonts = .{},
    views: Views = .{},
    l: ?*Layout = null,
    styles: ?*style.Styles = null,
    lines: std.ArrayList(u8) = .empty,
    w: usize,
    h: usize,
    px: []u32 = &.{},
    lay: std.heap.ArenaAllocator,
    frame_mem: std.heap.ArenaAllocator,
    scroll: f64 = 0,

    fn open(markup: []const u8, docs: []const [2][]const u8, w: usize, h: usize) !*TestFrames {
        const ta = std.testing.allocator;
        const t = try ta.create(TestFrames);
        t.* = .{ .arena = std.heap.ArenaAllocator.init(ta), .region = undefined, .vm = undefined, .doc = undefined, .page = undefined, .docs = docs, .ua = undefined, .w = w, .h = h, .lay = std.heap.ArenaAllocator.init(ta), .frame_mem = std.heap.ArenaAllocator.init(ta) };
        const a = t.arena.allocator();
        t.region = try ta.alloc(u8, 24 << 20);
        t.vm = try ta.create(js.vm.Vm);
        try t.vm.init(t.region, ta);
        t.doc = try html.parse(a, markup, .{ .scripting = true });
        t.ua = try style.parseSheet(a, style.ua_sheet, .user_agent, .{ .width = @floatFromInt(w), .height = @floatFromInt(h) });
        n_pics = 0;
        n_slots = 0;
        try t.page.init(t.vm, t.doc, ta, .{ .ctx = t, .log = log, .fetch = fetch, .frame_load = frameLoad, .rect = rect, .hit = hitHook, .ua_sheet = &t.ua, .frames = true, .scroll = scrollHook, .natural = natural, .picture_state = pictureState, .element_scroll = elementScroll });
        try t.page.setUrl("http://top.test/page.html");
        t.page.log_caught = false;
        t.page.setViewport(@intCast(w), @intCast(h));
        t.page.runScripts();
        t.settle(200);
        return t;
    }

    fn close(t: *TestFrames) void {
        const ta = std.testing.allocator;
        t.views.dropAll(false);
        t.page.deinit();
        t.vm.deinit();
        ta.destroy(t.vm);
        ta.free(t.region);
        t.lines.deinit(ta);
        if (t.px.len > 0) ta.free(t.px);
        t.lay.deinit();
        t.frame_mem.deinit();
        t.arena.deinit();
        ta.destroy(t);
    }

    fn settle(t: *TestFrames, ms: f64) void {
        var k: f64 = 0;
        while (k < ms) : (k += 10) {
            t.page.fake_now += 10;
            _ = t.page.runDue(t.page.fake_now);
        }
    }

    fn log(ctx: *anyopaque, _: script.Level, text: []const u8) void {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        t.lines.appendSlice(std.testing.allocator, text) catch {};
        t.lines.append(std.testing.allocator, '\n') catch {};
    }
    fn fetch(ctx: *anyopaque, abs: []const u8) ?[]const u8 {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        for (t.docs) |d| if (std.mem.eql(u8, d[0], abs)) return d[1];
        return null;
    }
    /// The host's frame navigation: a document from `docs`, refused (as
    /// framing would) when its markup is "REFUSE".
    fn frameLoad(ctx: *anyopaque, a: std.mem.Allocator, abs: []const u8, _: u4, _: u4, _: u3, out: *script.Response) bool {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        // What each navigation posted ("GET" for none), in order.
        t.lines.appendSlice(std.testing.allocator, "nav ") catch {};
        t.lines.appendSlice(std.testing.allocator, abs) catch {};
        t.lines.appendSlice(std.testing.allocator, if (t.page.frame_nav_body) |b| b else " GET") catch {};
        t.lines.append(std.testing.allocator, '\n') catch {};
        for (t.docs) |d| if (std.mem.eql(u8, d[0], abs)) {
            if (std.mem.eql(u8, d[1], "REFUSE")) {
                out.refused = "framing";
                return false;
            }
            out.* = .{ .status = 200, .url = a.dupe(u8, abs) catch return false, .content_type = "text/html", .body = d[1] };
            return true;
        };
        out.refused = "not found";
        return false;
    }
    fn hitHook(ctx: *anyopaque, x: f64, y: f64) ?NodeId {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        if (t.page.cur == 0) return layout.hitTest(t.l orelse return null, x, y + t.scroll, t.scroll);
        const v = t.views.ofDoc(t.page.cur) orelse return null;
        return layout.hitTestScrolled(v.l orelse return null, x + v.scroll_x, y + v.scroll_y, v.scroll_x, v.scroll_y);
    }
    fn scrollHook(ctx: *anyopaque, x: f64, y: f64) void {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        if (t.page.cur != 0) t.views.scrollTo(&t.page, t.page.cur, x, y, 1);
    }
    /// `getBoundingClientRect` for the current document: a frame's node
    /// from its view's layout, in its viewport.
    fn rect(ctx: *anyopaque, id: NodeId) ?[4]f64 {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        const di = t.page.cur;
        const pair: struct { l: *const Layout, scroll: f64, scroll_x: f64 = 0 } = if (di == 0) .{ .l = t.l orelse return null, .scroll = t.scroll } else blk: {
            const v = t.views.ofDoc(di) orelse return null;
            break :blk .{ .l = v.l orelse return null, .scroll = v.scroll_y, .scroll_x = v.scroll_x };
        };
        var bi: usize = 0;
        while (bi < pair.l.boxes.len) : (bi += 1) {
            const b = pair.l.get(@intCast(bi));
            if (b.node == id and b.kind != .text) return .{ b.x - pair.scroll_x, b.y - pair.scroll, b.w, b.h };
        }
        return null;
    }

    fn host(t: *TestFrames) Host {
        return .{ .ctx = t, .alloc = t.frame_mem.allocator(), .fonts = t.fixed.fonts(), .ua = t.ua, .env = .{ .width = @floatFromInt(t.w), .height = @floatFromInt(t.h) }, .log = hostLog, .images = &frame_pic_vtable };
    }

    // The host's pictures, as the page domain keeps them: by document and
    // node (a frame's node numbers are its own), each asked for as its
    // document (`slots`: what `page.slotOf` said for each fetch). A URL
    // ending `red.png` is a red picture, `green.png` green, anything else
    // fails.
    const TestPic = struct { di: u32, node: NodeId, px: [4]u8 = .{ 0, 0, 0, 255 }, ok: bool };
    var pics: [16]TestPic = undefined;
    var n_pics: usize = 0;
    var slots: [16]u4 = undefined;
    var n_slots: usize = 0;

    fn picOf(di: u32, node: NodeId) ?*TestPic {
        for (pics[0..n_pics]) |*p| if (p.di == di and p.node == node) return p;
        return null;
    }
    fn frameGet(ctx: *anyopaque, node: NodeId) ?layout.Bitmap {
        const v: *const View = @ptrCast(@alignCast(ctx));
        const p = picOf(v.di, node) orelse return null;
        if (!p.ok) return null;
        return .{ .w = 1, .h = 1, .rgba = &p.px, .density = 1.0 / 4.0 };
    }
    const frame_pic_vtable: layout.Images.VTable = .{ .get = frameGet };
    fn pageGet(_: *anyopaque, node: NodeId) ?layout.Bitmap {
        const p = picOf(0, node) orelse return null;
        if (!p.ok) return null;
        return .{ .w = 1, .h = 1, .rgba = &p.px, .density = 1.0 / 4.0 };
    }
    const page_pic_vtable: layout.Images.VTable = .{ .get = pageGet };

    /// One pass over the pictures of the page and of every frame shown:
    /// each `img` not known yet fetched as its document, decoded (or not),
    /// its element told (`pictureSettled`), its frame laid out again.
    fn loadPictures(t: *TestFrames) void {
        t.picturesIn(0, t.l.?);
        for (&t.views.list) |*v| if (v.used) if (v.l) |fl| t.picturesIn(v.di, fl);
    }
    fn picturesIn(t: *TestFrames, di: u32, l: *const Layout) void {
        for (0..l.boxes.len) |bi| {
            const b = l.boxes.get(bi);
            const node = b.node orelse continue;
            if (b.kind == .text or !l.doc.isHtml(node, "img") or picOf(di, node) != null) continue;
            const src = l.doc.getAttr(node, "src") orelse continue;
            if (n_slots < slots.len) {
                slots[n_slots] = t.page.slotOf(di);
                n_slots += 1;
            }
            const red = std.mem.endsWith(u8, src, "red.png");
            const green = std.mem.endsWith(u8, src, "green.png");
            pics[n_pics] = .{ .di = di, .node = node, .ok = red or green, .px = if (red) .{ 255, 0, 0, 255 } else .{ 0, 255, 0, 255 } };
            n_pics += 1;
            t.page.pictureSettled(di, node, red or green);
            if (di != 0) t.page.markFrameChanged(di);
        }
    }
    fn natural(ctx: *anyopaque, id: NodeId) ?[2]f64 {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        const p = picOf(t.page.cur, id) orelse return null;
        return if (p.ok) .{ 4, 4 } else null;
    }
    fn pictureState(ctx: *anyopaque, id: NodeId) script.PictureState {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        const p = picOf(t.page.cur, id) orelse return .pending;
        return if (p.ok) .loaded else .failed;
    }
    /// A frame's script's `scrollTop`: its view's container.
    fn elementScroll(ctx: *anyopaque, id: NodeId, set: ?f64) f64 {
        const t: *TestFrames = @ptrCast(@alignCast(ctx));
        const v = t.views.ofDoc(t.page.cur) orelse return 0;
        if (set) |s| _ = t.views.setContainer(&t.page, v, id, 1, s);
        return v.containerScroll(id)[0];
    }
    fn hostLog(ctx: *anyopaque, text: []const u8) void {
        log(ctx, .log, text);
    }

    /// Style, lay out and paint the page and its frames.
    fn render(t: *TestFrames) !Views.Synced {
        _ = t.page.takeDirty();
        _ = t.lay.reset(.free_all);
        const a = t.lay.allocator();
        const env: style.Env = .{ .width = @floatFromInt(t.w), .height = @floatFromInt(t.h) };
        const sheets = try style.collectDocumentSheetsWith(a, t.doc, env, t.ua);
        const st = try a.create(style.Styles);
        st.* = try style.compute(a, t.doc, sheets, env);
        t.styles = st;
        t.l =try layout.layoutDocumentWith(a, t.doc, st, t.fixed.fonts(), .{ .ctx = @ptrCast(t), .vtable = &page_pic_vtable }, @floatFromInt(t.w), @floatFromInt(t.h));
        const s = t.views.sync(&t.page, t.l.?, t.scroll, t.host());
        try t.paintAll();
        return s;
    }

    fn paintAll(t: *TestFrames) !void {
        const ta = std.testing.allocator;
        if (t.px.len == 0) t.px = try ta.alloc(u32, t.w * t.h);
        const c = Canvas.init(t.px.ptr, t.w, t.h);
        c.fillAll(0xffffff);
        try paint.paintWith(t.l.?, &c, t.scroll, .{ .scratch = t.lay.allocator(), .frames = t.views.painter() });
    }

    fn at(t: *const TestFrames, x: usize, y: usize) u32 {
        return t.px[y * t.w + x] & 0xffffff;
    }

    fn eval(t: *TestFrames, src: []const u8) ![]const u8 {
        return t.page.evalText(src, std.testing.allocator) orelse error.NoValue;
    }
};



test "frameview: a frame's document is laid out at its box and painted in it, clipped" {
    // The frame at (20, 30) with a 2 px border: its viewport is 200x100
    // at (22, 32). Its body is green, a 300 px wide red bar overflows
    // its right edge (clipped there), and the page around it is white.
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f style="position:absolute;left:20px;top:30px;width:200px;height:100px;border:2px solid black" src="http://top.test/f.html"></iframe></body>
    , &.{.{ "http://top.test/f.html", "<body style='margin:0;background:#00ff00'><div style='width:300px;height:10px;background:#ff0000'></div><p id=p style='position:fixed;bottom:0;left:0;margin:0;width:20px;height:20px;background:#0000ff'></p></body>" }}, 320, 200);
    defer t.close();
    const s = try t.render();
    try std.testing.expectEqual(@as(u32, 1), s.laid_out);
    // The border, the frame's red bar, its green body, the page outside.
    try std.testing.expectEqual(@as(u32, 0x000000), t.at(20, 31));
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(25, 35));
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(221, 35));
    try std.testing.expectEqual(@as(u32, 0x000000), t.at(222, 35)); // the right border, not the bar
    try std.testing.expectEqual(@as(u32, 0xffffff), t.at(230, 35)); // clipped
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(100, 80));
    // Its fixed box at its own viewport's bottom left (the page's would be 200 - 20).
    try std.testing.expectEqual(@as(u32, 0x0000ff), t.at(25, 128));
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(25, 110));
    // Its window's size is its box's.
    const out = try t.eval("var w = document.getElementById('f').contentWindow; [w.innerWidth, w.innerHeight].join('x')");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("200x100", out);
}

test "frameview: the default size, attributes, percentages and a transparent frame" {
    const t = try TestFrames.open(
        \\<body style="margin:0;background:#ffff00"><iframe id=a style="border:0" srcdoc="<p>x</p>"></iframe><div style="width:400px"><iframe id=b width=50 height=40 style="border:0;display:block" srcdoc="<body style='background:#0000ff'>"></iframe><iframe id=c style="border:0;display:block;width:50%;height:20px" srcdoc="<b>"></iframe></div></body>
    , &.{}, 640, 400);
    defer t.close();
    _ = try t.render();
    const out = try t.eval(
        \\['a','b','c'].map(function (i) { var w = document.getElementById(i).contentWindow; return w.innerWidth + 'x' + w.innerHeight; }).join(' ')
    );
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("300x150 50x40 200x20", out);
    // A frame whose document sets no background shows the page through it.
    try std.testing.expectEqual(@as(u32, 0xffff00), t.at(150, 140));
    // One that does is painted.
    try std.testing.expectEqual(@as(u32, 0x0000ff), t.at(10, 160));
}

test "frameview: a display:none frame runs and has no layout; a frame shown later gets one" {
    const t = try TestFrames.open(
        \\<body><iframe id=f style="display:none" srcdoc="<script>parent.ran = 1</script>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    const s = try t.render();
    try std.testing.expectEqual(@as(u32, 0), s.laid_out);
    try std.testing.expectEqual(@as(usize, 0), t.views.count());
    const out = try t.eval("String(window.ran)");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("1", out);
    const o2 = try t.eval("document.getElementById('f').style.display = 'block'; 1");
    std.testing.allocator.free(o2);
    const s2 = try t.render();
    try std.testing.expectEqual(@as(u32, 1), s2.laid_out);
    try std.testing.expectEqual(@as(usize, 1), t.views.count());
}

test "frameview: a change inside a frame lays out the frame alone and damages its box" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><div style="height:50px"></div><iframe id=f style="border:0;width:100px;height:60px" srcdoc="<body style='margin:0'><div id=d style='height:10px;background:#ff0000'></div><script>setTimeout(function () { document.getElementById('d').style.background = '#00ff00'; }, 1000)</script>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    var rs: [8][4]f64 = undefined;
    var n: usize = 0;
    _ = t.views.takeDamage(&rs, &n);
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(5, 55));
    t.settle(1000);
    // The page's document did not change; the frame's did.
    try std.testing.expect(!t.page.takeDirty());
    try std.testing.expect(t.page.takeFramesDirty());
    const s = t.views.sync(&t.page, t.l.?, 0, t.host());
    try std.testing.expectEqual(@as(u32, 1), s.laid_out);
    try std.testing.expect(t.views.takeDamage(&rs, &n));
    try std.testing.expectEqual(@as(usize, 1), n);
    // The frame's box in the page: 100x60 at (0, 50) — the iframe is inline,
    // on the line after the 50 px block.
    try std.testing.expectEqual(@as(f64, 100), rs[0][2]);
    try std.testing.expectEqual(@as(f64, 60), rs[0][3]);
    try std.testing.expectEqual(@as(f64, 0), rs[0][0]);
    try t.paintAll();
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(5, @intFromFloat(rs[0][1] + 5)));
    // Nothing changed since: nothing laid out.
    const s2 = t.views.sync(&t.page, t.l.?, 0, t.host());
    try std.testing.expectEqual(@as(u32, 0), s2.laid_out);
}

test "frameview: a frame resized by the parent is laid out at its new size and hears resize" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f style="border:0;width:100px;height:60px" srcdoc="<script>var n = 0; addEventListener('resize', function () { n++; parent.sizes = (parent.sizes || '') + innerWidth + 'x' + innerHeight + ' '; })</script>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    const o = try t.eval("document.getElementById('f').style.width = '150px'; 1");
    std.testing.allocator.free(o);
    const s = try t.render();
    try std.testing.expectEqual(@as(u32, 1), s.laid_out);
    try std.testing.expectEqual(@as(f64, 150), t.views.ofDoc(1).?.w);
    t.settle(50);
    const out = try t.eval("String(window.sizes)");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("150x60 ", out);
}

test "frameview: nested frames are laid out and painted, to the depth bound" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe style="border:0;width:200px;height:150px" src="http://a.test/1.html"></iframe></body>
    , &.{
        .{ "http://a.test/1.html", "<body style='margin:0'><iframe style='border:0;width:100px;height:100px;margin-left:10px' src='2.html'></iframe></body>" },
        .{ "http://a.test/2.html", "<body style='margin:0;background:#ff00ff'><iframe style='border:0;width:50px;height:50px' src='3.html'></iframe></body>" },
        .{ "http://a.test/3.html", "<body style='margin:0;background:#00ffff'><iframe style='margin-left:30px' src='4.html'></iframe></body>" },
        .{ "http://a.test/4.html", "<body style='margin:0;background:#808080'><iframe src='5.html'></iframe></body>" },
        .{ "http://a.test/5.html", "<body style='margin:0;background:#ff8000'></body>" },
    }, 320, 200);
    defer t.close();
    _ = try t.render();
    // 2.html's magenta at the second frame's place, clipped to 100x100.
    try std.testing.expectEqual(@as(u32, 0xff00ff), t.at(12, 95));
    try std.testing.expectEqual(@as(u32, 0xffffff), t.at(5, 5));
    // 3.html's cyan inside it.
    try std.testing.expectEqual(@as(u32, 0x00ffff), t.at(12, 5));
    try std.testing.expectEqual(@as(usize, max_depth), t.views.count());
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "nested deeper than") != null);
}

test "frameview: hit testing lands in the frame's document, and a click there is the frame's alone" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><script>var heard = []; addEventListener('click', function () { heard.push('page'); }, true); addEventListener('message', function (e) { heard.push('msg:' + e.data); });</script><iframe id=f style="border:0;position:absolute;left:50px;top:40px;width:200px;height:100px" src="http://other.test/b.html"></iframe></body>
    , &.{.{ "http://other.test/b.html", "<body style='margin:0'><button id=b style='width:80px;height:30px'>Go</button><script>document.getElementById('b').addEventListener('click', function () { parent.postMessage('clicked', '*'); });</script></body>" }}, 320, 200);
    defer t.close();
    _ = try t.render();
    const h = t.views.hit(t.l.?, 0, 60, 50);
    try std.testing.expectEqual(@as(u32, 1), h.di);
    try std.testing.expectEqual(@as(f64, 10), h.x);
    try std.testing.expectEqual(@as(f64, 10), h.y);
    const node = h.node orelse return error.NoHit;
    try std.testing.expect(t.page.docAt(1).isHtml(node, "button"));
    // Outside the frame: the page.
    try std.testing.expectEqual(@as(u32, 0), t.views.hit(t.l.?, 0, 10, 10).di);
    t.page.inputTo(h.di);
    _ = t.page.click(node);
    t.page.inputTo(0);
    t.settle(50);
    const out = try t.eval("heard.join(',')");
    defer std.testing.allocator.free(out);
    // The page's own capturing listener heard nothing of the frame's click.
    try std.testing.expectEqualStrings("msg:clicked", out);
}

test "frameview: getBoundingClientRect, innerWidth and elementFromPoint in a frame are the frame's" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><div style="height:70px"></div><iframe id=f style="border:0;width:120px;height:80px" srcdoc="<body style='margin:0'><div id=d style='margin-top:15px;height:5px'></div>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    const out = try t.eval(
        \\var w = document.getElementById('f').contentWindow; var r = w.document.getElementById('d').getBoundingClientRect(); [r.top, r.height, w.innerWidth, w.matchMedia('(max-width: 130px)').matches, matchMedia('(max-width: 130px)').matches, w.document.elementFromPoint(5, 17).id, document.elementFromPoint(5, 80).id, document.elementFromPoint(5, 500)].join(',')
    );
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("15,5,120,true,false,d,f,", out);
}

test "frameview: a frame that runs out of its budget is painted empty and said; the page is not hurt" {
    const t = try TestFrames.open(
        \\<body style="margin:0;background:#ffff00"><iframe style="border:0" srcdoc="<body style='background:#ff0000'>x"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    t.views.total = total_budget; // as if the other frames held it all
    _ = try t.render();
    try std.testing.expectEqual(@as(u32, 0xffff00), t.at(20, 20));
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "is painted empty: its layout ran out of memory") != null);
}

test "frameview: a scrollable frame scrolls by the wheel and chains what it cannot take" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f style="border:0;width:100px;height:50px" srcdoc="<body style='margin:0'><div style='height:30px;background:#ff0000'></div><div style='height:100px;background:#0000ff'></div><script>addEventListener('scroll', function () { parent.scrolled = scrollY; })</script>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(5, 5));
    const v = t.views.ofDoc(1).?;
    try std.testing.expectEqual(@as(f64, 80), v.maxScroll());
    try std.testing.expectEqual(@as(f64, 0), t.views.scrollBy(&t.page, v, 40, 1));
    try t.paintAll();
    try std.testing.expectEqual(@as(u32, 0x0000ff), t.at(5, 5));
    // 40 more asked, 40 taken, 30 left for the page.
    try std.testing.expectEqual(@as(f64, 30), t.views.scrollBy(&t.page, v, 70, 1));
    t.settle(30);
    const out = try t.eval("String(window.scrolled)");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("80", out);
}

test "frameview: a frame's intersection and resize observers measure against its own viewport" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f style="border:0;width:100px;height:50px" srcdoc="<body style='margin:0'><div id=a style='height:20px'></div><div style='height:100px'></div><div id=b style='height:20px'></div><script>var got = []; var io = new IntersectionObserver(function (es) { es.forEach(function (e) { got.push(e.target.id + ':' + e.isIntersecting); }); parent.seen = got.join(' '); }); io.observe(document.getElementById('a')); io.observe(document.getElementById('b')); new ResizeObserver(function (es) { parent.sized = es[0].contentRect.width + 'x' + es[0].contentRect.height; }).observe(document.getElementById('a'));</script>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    t.settle(30);
    const o1 = try t.eval("window.seen + ' / ' + window.sized");
    defer std.testing.allocator.free(o1);
    try std.testing.expectEqualStrings("a:true b:false / 100x20", o1);
    // Scrolled to its end: b comes into view, a leaves.
    _ = t.views.scrollBy(&t.page, t.views.ofDoc(1).?, 200, 1);
    t.settle(30);
    const o2 = try t.eval("window.seen");
    defer std.testing.allocator.free(o2);
    try std.testing.expectEqualStrings("a:true b:false a:false b:true", o2);
}

test "frameview: a refused frame is painted empty and said; a sandboxed one is painted and runs nothing" {
    const t = try TestFrames.open(
        \\<body style="margin:0;background:#ffff00"><iframe id=r style="border:0;display:block;width:100px;height:50px" src="http://deny.test/x.html"></iframe><iframe id=s sandbox style="border:0;display:block;width:100px;height:50px" src="http://other.test/s.html"></iframe></body>
    , &.{
        .{ "http://deny.test/x.html", "REFUSE" },
        .{ "http://other.test/s.html", "<body style='margin:0;background:#00ff00'><script>parent.leaked = 1; document.body.style.background = '#ff0000';</script>" },
    }, 320, 200);
    defer t.close();
    _ = try t.render();
    // The refused frame: its parent's background through an empty
    // document of an opaque origin, and the log says why.
    try std.testing.expectEqual(@as(u32, 0xffff00), t.at(10, 10));
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "frame: http://deny.test/x.html not shown: framing") != null);
    // The sandboxed frame (no allow-scripts): laid out and painted as its
    // markup says, its script not run.
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(10, 60));
    const out = try t.eval("String(window.leaked) + ' ' + document.getElementById('s').contentDocument");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("undefined null", out);
}

test "frameview: a frame's pictures are its own: asked as the frame, painted in it, its load, error, naturalWidth, complete and decode()" {
    // The page's picture is red, the frame's green; the frame is of
    // another origin, so it reports by message. Its node numbers are its
    // own: the host's pictures are kept by document and node.
    const t = try TestFrames.open(
        \\<body style="margin:0"><img id=pi src="http://top.test/red.png" style="display:block;width:20px;height:20px"><iframe id=f style="border:0;display:block;width:100px;height:60px" src="http://other.test/f.html"></iframe><script>var got = []; addEventListener('message', function (e) { got.push(e.data); });</script></body>
    , &.{.{ "http://other.test/f.html", "<body style='margin:0'><img id=a src='green.png' style='display:block;width:30px;height:20px'><img id=b src='missing.png'><script>var a = document.getElementById('a'), b = document.getElementById('b'), out = []; a.onload = function () { out.push('a:load:' + a.naturalWidth + ':' + a.complete); }; b.onerror = function () { out.push('b:error:' + b.naturalWidth + ':' + b.complete); parent.postMessage(out.join(' '), '*'); }; out.push('before:' + a.complete); a.decode().then(function () { out.push('decoded'); }); document.createElement('img').decode().catch(function (e) { out.push(e.name); });</script>" }}, 200, 120);
    defer t.close();
    _ = try t.render();
    t.loadPictures();
    t.settle(50);
    _ = try t.render();
    // The page's picture red, the frame's green at its box in the frame
    // (the frame at y 20).
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(5, 5));
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(5, 25));
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(29, 39));
    try std.testing.expectEqual(@as(u32, 0xffffff), t.at(31, 25));
    // The frame's pictures were asked for as the frame (its slot, not
    // the page's 0).
    var frame_asked: usize = 0;
    for (TestFrames.slots[0..TestFrames.n_slots]) |s| frame_asked += @intFromBool(s == t.page.slotOf(1));
    try std.testing.expectEqual(@as(usize, 2), frame_asked);
    try std.testing.expect(t.page.slotOf(1) != 0);
    const out = try t.eval("got.join('|')");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("before:false EncodingError a:load:4:true decoded b:error:0:true", out);
}

test "frameview: a scroll container in a frame scrolls by the wheel and by its script, and chains to the frame at its end" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f style="border:0;width:120px;height:60px" srcdoc="<body style='margin:0'><div id=s style='overflow:auto;height:40px;width:80px'><div style='height:30px;background:#ff0000'></div><div style='height:100px;background:#0000ff'></div></div><div style='height:200px;background:#00ff00'></div><script>var n = 0; document.getElementById('s').addEventListener('scroll', function () { n++; parent.seen = n + ':' + this.scrollTop; });</script>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(5, 5));
    const v = t.views.ofDoc(1).?;
    try std.testing.expect(v.scrollers);
    const h = t.views.hit(t.l.?, 0, 5, 5);
    try std.testing.expectEqual(@as(u32, 1), h.di);
    // The wheel over the container: it takes all of it.
    try std.testing.expectEqual(@as(f64, 0), t.views.wheel(&t.page, v, h.node, 40, 1));
    try std.testing.expectEqual(@as(f64, 0), v.scroll_y);
    try std.testing.expectEqual(@as(f64, 40), v.containerScroll(byId(t.page.docAt(1), "s").?)[0]);
    try t.paintAll();
    try std.testing.expectEqual(@as(u32, 0x0000ff), t.at(5, 5));
    t.settle(30);
    const o1 = try t.eval("String(window.seen) + ' ' + document.getElementById('f').contentDocument.getElementById('s').scrollTop");
    defer std.testing.allocator.free(o1);
    try std.testing.expectEqualStrings("1:40 40", o1);
    // Its script sets it back; the paint follows.
    const o2 = try t.eval("document.getElementById('f').contentDocument.getElementById('s').scrollTop = 0; 1");
    std.testing.allocator.free(o2);
    try t.paintAll();
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(5, 5));
    // At its end the rest goes to the frame's own scroll (90 is the
    // container's reach).
    try std.testing.expectEqual(@as(f64, 0), t.views.wheel(&t.page, v, h.node, 90, 1));
    try std.testing.expectEqual(@as(f64, 0), t.views.wheel(&t.page, v, h.node, 30, 1));
    try std.testing.expectEqual(@as(f64, 30), v.scroll_y);
}

test "frameview: a frame scrolls across by its script; its fixed box holds on both axes, its sticky box against its own viewport" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f style="border:0;position:absolute;left:10px;top:10px;width:100px;height:50px" srcdoc="<body style='margin:0;width:300px'><div style='position:sticky;top:0;height:10px;background:#ff00ff'></div><div style='display:flex'><div style='width:150px;height:300px;background:#ff0000'></div><div id=bl style='width:150px;height:300px;background:#0000ff'></div></div><div id=fx style='position:fixed;right:0;bottom:0;width:10px;height:10px;background:#00ff00'></div>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    const v = t.views.ofDoc(1).?;
    try std.testing.expectEqual(@as(f64, 200), v.maxScrollX());
    try std.testing.expectEqual(@as(u32, 0xff0000), t.at(15, 30));
    // Its script scrolls it 150 across and 100 down.
    const o = try t.eval("var w = document.getElementById('f').contentWindow; w.scrollTo(150, 100); [w.scrollX, w.scrollY].join(',')");
    defer std.testing.allocator.free(o);
    try std.testing.expectEqualStrings("150,100", o);
    try t.paintAll();
    // The blue half at its left now; the sticky bar at its top; the
    // fixed box at its bottom right, where it was.
    try std.testing.expectEqual(@as(u32, 0x0000ff), t.at(15, 30));
    try std.testing.expectEqual(@as(u32, 0xff00ff), t.at(15, 12));
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(105, 55));
    // The hit test agrees: the blue half under the frame's left.
    const h = t.views.hit(t.l.?, 0, 15, 40);
    try std.testing.expectEqual(@as(u32, 1), h.di);
    try std.testing.expectEqual(byId(t.page.docAt(1), "bl"), h.node);
    try std.testing.expectEqual(@as(?NodeId, null), byId(t.page.docAt(1), "nothing"));
}

test "frameview: a frame's intersection observer hears each threshold its target's ratio crosses" {
    // The target is 40 px tall, from 60 in a 100 px frame (60..100: all
    // in view); each 20 px scroll down moves it up; then it leaves.
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f style="border:0;width:100px;height:100px" srcdoc="<body style='margin:0'><div style='height:120px'></div><div id=a style='height:40px'></div><div style='height:400px'></div><script>var got = []; new IntersectionObserver(function (es) { es.forEach(function (e) { got.push(Math.round(e.intersectionRatio * 100) + (e.isIntersecting ? '' : 'x')); }); parent.seen = got.join(' '); }, { threshold: [0, 0.5, 1] }).observe(document.getElementById('a')); try { new IntersectionObserver(function () {}, { threshold: 2 }); } catch (e) { parent.bad = e.name; }</script>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    t.settle(30);
    const v = t.views.ofDoc(1).?;
    // 120..160 below a 100 px view: out. Then 40 px down: 80..100 shows
    // half; 20 more: all of it; 110 more: gone above.
    for ([_]f64{ 40, 20, 110 }) |dy| {
        _ = t.views.scrollBy(&t.page, v, dy, 1);
        t.settle(30);
    }
    const out = try t.eval("window.seen + ' ' + window.bad");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("0x 50 100 0x RangeError", out);
}

test "frameview: a lazy frame waits for its host to see it, and the page's load does not wait for it" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><script>var heard = []; addEventListener('load', function () { heard.push('page'); });</script><iframe id=e src="http://other.test/eager.html" onload="heard.push('eager')"></iframe><iframe id=l loading=lazy src="http://other.test/lazy.html" onload="heard.push('lazy')"></iframe></body>
    , &.{
        .{ "http://other.test/eager.html", "<p>eager</p>" },
        .{ "http://other.test/lazy.html", "<p>lazy</p>" },
    }, 320, 200);
    defer t.close();
    try std.testing.expectEqual(@as(usize, 1), t.page.lazy_frames.items.len);
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "nav http://other.test/lazy.html") == null);
    const o1 = try t.eval("heard.join(' ')");
    defer std.testing.allocator.free(o1);
    try std.testing.expectEqualStrings("eager page", o1);
    // The host saw it near its view.
    const lf = t.page.lazy_frames.items[0];
    t.page.releaseLazyFrame(lf.doc, lf.id);
    t.settle(30);
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "nav http://other.test/lazy.html GET") != null);
    const o2 = try t.eval("heard.join(' ')");
    defer std.testing.allocator.free(o2);
    try std.testing.expectEqualStrings("eager page lazy", o2);
    try std.testing.expectEqual(@as(usize, 0), t.page.lazy_frames.items.len);
}

test "frameview: a frame's POST navigation carries its body to the host, and its own frames load without it" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><iframe id=f src="http://other.test/form.html"></iframe></body>
    , &.{
        .{ "http://other.test/form.html", "<form method=post action=done.html><input name=word value=moss></form>" },
        .{ "http://other.test/done.html", "<p>posted</p><iframe src='inner.html'></iframe>" },
        .{ "http://other.test/inner.html", "<p>inner</p>" },
    }, 320, 200);
    defer t.close();
    t.page.navigateFramePost(1, "http://other.test/done.html", "word=moss");
    t.settle(50);
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "nav http://other.test/form.html GET\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "nav http://other.test/done.htmlword=moss\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, t.lines.items, "nav http://other.test/inner.html GET\n") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), t.page.frame_nav_body);
}

test "frameview: a fixed iframe stays at its place in the page's viewport whatever the page's scroll" {
    const t = try TestFrames.open(
        \\<body style="margin:0"><div style="height:2000px"></div><iframe id=f style="border:0;position:fixed;left:20px;top:30px;width:100px;height:50px" srcdoc="<body style='margin:0;background:#00ff00'><button id=b style='width:50px;height:20px'>x</button>"></iframe></body>
    , &.{}, 320, 200);
    defer t.close();
    _ = try t.render();
    const v = t.views.ofDoc(1).?;
    try std.testing.expect(v.fixed);
    try std.testing.expect(t.views.pinned(v));
    // The page scrolled 500 since the frame was synced: the frame is
    // still at (20, 30) in the viewport, (20, 530) in the document.
    const h = t.views.hit(t.l.?, 500, 25, 535);
    try std.testing.expectEqual(@as(u32, 1), h.di);
    try std.testing.expectEqual(@as(f64, 5), h.x);
    try std.testing.expectEqual(@as(f64, 5), h.y);
    const r = t.views.rootRect(v).?;
    try std.testing.expectEqual(@as(f64, 530), r[1]);
    // Painted there at that scroll.
    t.scroll = 500;
    try t.paintAll();
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(110, 70));
    // As a pinned layer (what an asynchronous scroll holds above the
    // scrolling content): the iframe's subtree alone paints the frame's
    // document, the same pixels as the whole paint.
    const whole = try std.testing.allocator.dupe(u32, t.px);
    defer std.testing.allocator.free(whole);
    const c = Canvas.init(t.px.ptr, t.w, t.h);
    c.fillAll(0xffffff);
    const bid = boxOf(t.l.?, byId(t.doc, "f").?).?;
    try paint.paintPinned(t.l.?, &c, t.scroll, .{ .scratch = t.lay.allocator(), .frames = t.views.painter() }, bid);
    var differ: usize = 0;
    for (20..120) |x| for (30..80) |y| {
        differ += @intFromBool(whole[y * t.w + x] != t.px[y * t.w + x]);
    };
    try std.testing.expectEqual(@as(usize, 0), differ);
    try std.testing.expectEqual(@as(u32, 0x00ff00), t.at(110, 70));
}
