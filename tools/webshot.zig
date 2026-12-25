//! webshot: render a real web page on the host with moss's engine —
//! the page domain's pipeline (parse, linked sheets, `@font-face`,
//! pictures, style, layout, paint) over the same system faces — into a
//! PPM, so a site that looks wrong in the Web app can be looked at in a
//! second instead of a boot. Resources are fetched with `curl` (sending
//! the page domain's User-Agent) into a cache directory, so a rerun is
//! offline and deterministic; delete the directory to refetch.
//!
//!   zig build webshot -- URL OUT.ppm [WIDTH] [HEIGHT] [ZOOM%]
//!
//! WIDTH is the viewport (1280), HEIGHT the canvas (the page's extent,
//! at most 6000), ZOOM the page zoom in percent (100). The cache is
//! zig-out/webshot-cache.
//!
//! WEBSHOT_SCRIPTS=1 runs the page's scripts first, as the page domain
//! would — the same engine over the same 16 MB cell heap and 32 MB
//! bookkeeping heap, the bindings' hooks answered from this pipeline
//! (a layout on demand for `getBoundingClientRect` and
//! `getComputedStyle`, scripts and requests from the cache) — and
//! settles the timers on a fake clock (WEBSHOT_SETTLE ms of page time,
//! 3000 by default) before laying out what the scripts left. Every
//! console line and script error prints, with the time each took: the
//! rough edges of a real site's JavaScript, found in a second.
//!
//! WEBSHOT_DARK=1 renders as the session's dark appearance does
//! (`prefers-color-scheme: dark`); WEBSHOT_VH sets the viewport's
//! height (800); WEBSHOT_CLICK=x,y (with scripts) clicks there once the
//! timers settle, as the page domain would, and settles them again.
//!
//! WEBSHOT_OPEN=CLASS adds the class to <body> before the sheets are
//! read (Wikipedia's portal's `lang-list-active`: the language list
//! open); WEBSHOT_FRAMES=CLASS adds it and runs the transitions it
//! starts frame by frame, each frame timed (styles, layout, a whole
//! paint, and the paint `web.damage` asks for, checked against the
//! whole one; WEBSHOT_TRACE=1 names each damaged box); WEBSHOT_FRESH=1
//! starts each scroll-bench mode with no glyph rasterized, and
//! WEBSHOT_GLYPH_KB sizes the glyph heap (the page's is 2048).
//!
//! The page's `Date` is the wall clock at the start (WEBSHOT_NOW=MS
//! sets it) plus the fake clock's page time.
//!
//! WEBSHOT_EVAL=EXPR (with scripts) prints an expression's value once
//! the timers settle; WEBSHOT_ALLOW_HOSTS and WEBSHOT_OFFLINE_HOSTS
//! (comma-separated) keep fetches to the cache for every host but the
//! allowed ones, or for the offline ones (see `mayFetch`);
//! WEBSHOT_OOMSITES=1 names the bookkeeping heap's holders at its first
//! refusal.
//!
//! WEBSHOT_GEOM=PATH writes every element's box as JSON for
//! `tools/webref`, which compares it with headless Chrome's;
//! WEBSHOT_CLICK=#id clicks that element's centre and WEBSHOT_CLICKS=N
//! clicks N times, settling after each.
//!
//! The page's intersection and resize observers are updated as the page
//! domain does after a layout or a scroll, here at most once per
//! WEBSHOT_FRAME_MS of page time (100) while some observer has a target
//! and the page changed; WEBSHOT_SCROLLTO=Y[,Y…] (with scripts) then
//! scrolls the viewport to each Y in turn and settles after each (an
//! infinite feed loading as it is scrolled), and the run says what the
//! updates cost.
//!
//! A script's layouts read the sheets as the page domain does
//! (`web.sheetcache`: parsed once, filtered by the keys the changes
//! brought); WEBSHOT_WHY=1 says each one's parts (sheets, styles,
//! layout) and what change made it, WEBSHOT_NOCACHE=1 reads every sheet
//! again each time (as the page did before 2026-12-17), and
//! WEBSHOT_CHECKCACHE=1 checks each layout from the kept sheets box for
//! box against one from sheets read afresh. The scroll bench names the
//! box that makes every step whole, when one does.
//!
//! A script's layouts restyle only what its changes can reach
//! (`web.invalidate`, `style.restyle`) and keep the layout when nothing
//! moves a box (`layout.restyleBoxes`), as the page domain does;
//! WEBSHOT_NOINC=1 restyles and lays out everything each time (as before
//! 2026-12-18), WEBSHOT_CHECKINC=1 checks every one node for node and box
//! for box against a cascade and a layout from scratch. WEBSHOT_PERF=1
//! times the scenarios of a page with a `perf` object
//! (tools/testdata/web/perf/heavy.html; `zig build perf`).
//! WEBSHOT_STREAM=N runs `perf.stream(N)`
//! (tools/testdata/web/perf/stream.html: a document streamed in as N
//! chunks, each read by a script) and says what its forced layouts cost.
//! WEBSHOT_LAYOUTMEM=1 says what a layout of the page as it stands is
//! made of, part by part (`layout.memCensus`), as a heap that frees, a
//! bump region and the page's arenas hold it. A whole restyle is laid
//! out from the layout before, as the page domain does;
//! WEBSHOT_WHOLESCRATCH=1 lays it out from scratch (as before
//! 2026-12-20).
//!
//! WEBSHOT_NATIVE_PROFILE=1 samples where the whole run's native code
//! spends its CPU time (`tools/nativeprof.zig`: 1,000 Hz, or
//! WEBSHOT_NATIVE_PROFILE_HZ; written to WEBSHOT_NATIVE_PROFILE_OUT or
//! native-profile.txt, read with `tools/nativeprof.py`; build with
//! `-Dframe-pointers` for whole stacks).
const std = @import("std");
const mosslib = @import("mosslib");
const nativeprof = @import("nativeprof.zig");
const web = mosslib.web;
const font = mosslib.font;
const ui = mosslib.ui;
const dom = web.dom;

const script = web.script;
const js = mosslib.js;

const default_cache_dir = "zig-out/webshot-cache";
/// WEBSHOT_CACHE: another cache directory (a local fixture's, kept apart
/// from the sites' cache; tools/webref --cache passes it).
fn cacheDir() []const u8 {
    return if (std.c.getenv("WEBSHOT_CACHE")) |v| std.mem.span(v) else default_cache_dir;
}
const user_agent = mosslib.web.agent.user_agent;

var io: std.Io = undefined;
var gpa: std.mem.Allocator = undefined;
var page_base: web.url.Url = undefined;

const Fetched = struct { body: []const u8, content_type: []const u8, url: []const u8, status: u32 };

/// A URL's body, from the cache or through curl (then cached).
fn fetch(url_text: []const u8) ?Fetched {
    if (web.url.decodeData(gpa, url_text) catch null) |d| return .{ .body = d.bytes, .content_type = d.mime, .url = url_text, .status = 200 };
    const cwd = std.Io.Dir.cwd();
    var h = std.hash.Fnv1a_64.init();
    h.update(url_text);
    const key = h.final();
    const body_path = std.fmt.allocPrint(gpa, "{s}/{x:0>16}.body", .{ cacheDir(), key }) catch return null;
    const meta_path = std.fmt.allocPrint(gpa, "{s}/{x:0>16}.meta", .{ cacheDir(), key }) catch return null;
    // A local file is read afresh: the cache's copy of an edited fixture
    // (`zig build perf`'s page) was served in its place.
    const local = std.ascii.startsWithIgnoreCase(url_text, "file:");
    if (!local) if (cwd.readFileAlloc(io, meta_path, gpa, .limited(1 << 16))) |meta| {
        const body = cwd.readFileAlloc(io, body_path, gpa, .limited(64 << 20)) catch return null;
        return parseMeta(meta, body);
    } else |_| {};
    if (!mayFetch(url_text)) {
        std.debug.print("webshot: not fetched (host not allowed, cache only): {s}\n", .{url_text});
        return null;
    }
    cwd.createDirPath(io, cacheDir()) catch {};
    const r = std.process.run(gpa, io, .{ .argv = &.{ "curl", "-sL", "--max-time", "30", "-A", user_agent, "-o", body_path, "-w", "%{http_code}\n%{content_type}\n%{url_effective}", url_text } }) catch return null;
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("webshot: fetch failed: {s}\n", .{url_text});
        return null;
    }
    cwd.writeFile(io, .{ .sub_path = meta_path, .data = r.stdout }) catch {};
    const body = cwd.readFileAlloc(io, body_path, gpa, .limited(64 << 20)) catch return null;
    std.debug.print("webshot: fetched {s} ({d} bytes)\n", .{ url_text, body.len });
    return parseMeta(r.stdout, body);
}

/// Whether a URL missing from the cache may go to the network.
/// WEBSHOT_ALLOW_HOSTS (comma-separated host names) lets only those
/// hosts through; WEBSHOT_OFFLINE_HOSTS (comma-separated host names or
/// `.suffix`es) keeps those hosts to the cache. A host that guards
/// itself against automated clients, or one a fixture must not reach,
/// is served from the cache or not at all.
fn mayFetch(url_text: []const u8) bool {
    const u = web.url.parse(gpa, url_text, null) catch return false;
    // A local file is never the network's.
    if (std.mem.eql(u8, u.scheme, "file")) return true;
    const host = u.hostname(gpa) catch return false;
    if (std.c.getenv("WEBSHOT_OFFLINE_HOSTS")) |z| {
        var it = std.mem.splitScalar(u8, std.mem.span(z), ',');
        while (it.next()) |h| {
            if (h.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(h, host)) return false;
            if (h[0] == '.' and (std.ascii.endsWithIgnoreCase(host, h) or std.ascii.eqlIgnoreCase(host, h[1..]))) return false;
        }
    }
    if (std.c.getenv("WEBSHOT_ALLOW_HOSTS")) |z| {
        var it = std.mem.splitScalar(u8, std.mem.span(z), ',');
        while (it.next()) |h| if (h.len != 0 and std.ascii.eqlIgnoreCase(h, host)) return true;
        return false;
    }
    return true;
}

fn parseMeta(meta: []const u8, body: []const u8) ?Fetched {
    var it = std.mem.splitScalar(u8, meta, '\n');
    const status = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch 0;
    const ct = it.next() orelse "";
    const u = it.next() orelse "";
    return .{ .body = body, .content_type = ct, .url = u, .status = status };
}

fn resolve(href: []const u8, base_text: ?[]const u8) ?[]const u8 {
    const b: web.url.Url = if (base_text) |t| (web.url.parse(gpa, t, null) catch page_base) else page_base;
    const u = web.url.resolve(gpa, href, &b) catch return null;
    return u.href(gpa) catch null;
}

fn sheetFetch(_: *anyopaque, href: []const u8, base_text: ?[]const u8) ?web.style.Loader.Loaded {
    const url_text = resolve(href, base_text) orelse return null;
    const f = fetch(url_text) orelse return null;
    if (f.status >= 400) return null;
    const text = web.encoding.decode(gpa, web.encoding.detect(f.body, f.content_type), f.body) catch return null;
    return .{ .text = text, .url = url_text };
}

var page_scratch: std.heap.FixedBufferAllocator = undefined;
var probe_fba: std.heap.FixedBufferAllocator = undefined;
var page_keep: std.heap.FixedBufferAllocator = undefined;
var scratch_peak: usize = 0;

fn keepSheet(_: *anyopaque, sheet: web.style.Sheet) web.style.Error!web.style.Sheet {
    scratch_peak = @max(scratch_peak, page_scratch.end_index);
    const kept = try web.style.cloneSheet(page_keep.allocator(), sheet);
    page_scratch.reset();
    return kept;
}

/// A picture element's pixels: its own (`bm`), or in page mode its slot
/// in the picture store (`pic`) and the URL it is fetched from again.
const Picture = struct { node: dom.NodeId, bm: ?web.layout.Bitmap, pic: ?usize = null, href: []const u8 = "" };
var pictures: std.ArrayList(Picture) = .empty;
const Background = struct { href: []const u8, bm: ?web.layout.Bitmap };
var backgrounds: std.ArrayList(Background) = .empty;
var zoom: f64 = 1;

fn imagesGet(_: *anyopaque, node: dom.NodeId) ?web.layout.Bitmap {
    for (pictures.items) |p| if (p.node == node) {
        if (p.pic) |i| return if (store) |*st| st.bitmap(i) else null;
        return p.bm;
    };
    return null;
}

/// Page mode's picture store: the page domain's (`web.picstore`, its
/// size and its policy — decoded at the size drawn, the view's size when
/// that is not known, kept or let go by nearness, refused ones waiting,
/// one in view halved only when the store holds nothing else), so what
/// the board logs about its pictures happens here too (2026-12-17).
/// WEBSHOT_PICTURE_SCROLL=Y[,Y...] runs the page's passes over the
/// pictures with the view at each Y in turn, as a scroll does.
var store: ?web.picstore.Store = null;
var store_pics: [512]web.picstore.Pic = undefined;
/// The page's sizes (user/webpage.zig): the store, the picture scratch,
/// and the decoder's working set beside a picture's pixels.
const store_bytes: usize = web.budget.picture_store;
const scratch_bytes: usize = web.budget.picture_scratch;
const picture_working: usize = 512 << 10;

fn storeName(_: ?*anyopaque, i: usize, buf: []u8) []const u8 {
    for (pictures.items) |p| if (p.pic == i) {
        const n = @min(p.href.len, buf.len);
        @memcpy(buf[0..n], p.href[0..n]);
        return buf[0..n];
    };
    return "a picture";
}

fn storeLog(_: ?*anyopaque, text: []const u8) void {
    std.debug.print("webshot: {s}\n", .{text});
}

fn boxContent(b: *const web.layout.Box) [2]u32 {
    const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
    const ch = b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
    if (cw < 1 or ch < 1) return .{ 0, 0 };
    return .{ @intFromFloat(@ceil(cw)), @intFromFloat(@ceil(ch)) };
}

/// One of the page's passes over its pictures (`loadPictures` in
/// user/webpage.zig): what is near the view (a screen above, two below)
/// and in it is marked first, then each wanted picture is fetched (or
/// taken from its kept file), decoded to cover its drawn size, and kept
/// — or reduced in view, or left to wait — with the page's log lines.
/// True when a picture's size became known (the layout wants redoing).
fn picturePass(l: *const web.layout.Layout, doc: *const dom.Document, scroll_y: f64, vw: usize, vh: usize) bool {
    const st = &(store orelse return false);
    const vhf: f64 = @floatFromInt(vh);
    const top = scroll_y - vhf;
    const bottom = scroll_y + 3 * vhf;
    st.begin();
    for (0..l.boxes.len) |bi| {
        const b = l.boxes.get(bi);
        if (b.kind == .text or b.y + b.h < top or b.y > bottom) continue;
        const node = b.node orelse continue;
        if (!doc.isHtml(node, "img")) continue;
        const in_view = b.y + b.h > scroll_y and b.y < scroll_y + vhf;
        for (pictures.items) |p| if (p.node == node) if (p.pic) |i| st.see(i, boxContent(b), in_view);
    }
    var sized = false;
    for (pictures.items) |p| {
        const i = p.pic orelse continue;
        if (!st.wanted(i)) {
            st.fitToDrawn(i);
            continue;
        }
        const first = st.pics[i].size == null;
        var scratch = std.heap.FixedBufferAllocator.init(picture_scratch.?.buffer);
        const sa = scratch.allocator();
        const kept_file = st.pics[i].file;
        const bytes = kept_file orelse blk: {
            const f = fetch(p.href) orelse {
                if (first) st.pics[i].state = .failed;
                continue;
            };
            break :blk sa.dupe(u8, f.body[0..@min(f.body.len, 2 << 20)]) catch continue;
        };
        const want = web.picstore.decodeWant(st.pics[i].drawn, .{ @intCast(vw), @intCast(vh) });
        const room = scratch.buffer.len - scratch.end_index;
        const budget = @min(room -| picture_working, st.capacity());
        const fit = mosslib.image.decodeCover(sa, bytes, budget, want[0], want[1]) catch |e| {
            std.debug.print("webshot: image not decoded ({s}): {s}\n", .{ @errorName(e), p.href });
            if (first) st.pics[i].state = .failed;
            continue;
        };
        const img = fit.img;
        if ((img.w < want[0] or img.h < want[1]) and fit.scale > 1)
            std.debug.print("webshot: picture reduced 1:{d}: {s} is {d}x{d}, drawn {d}x{d}, kept as {d}x{d}\n", .{ fit.scale, p.href, fit.src_w, fit.src_h, want[0], want[1], img.w, img.h });
        const bm: web.layout.Bitmap = .{ .w = img.w, .h = img.h, .rgba = img.rgba, .density = @as(f64, @floatFromInt(img.w)) / @as(f64, @floatFromInt(fit.src_w)) };
        const kept = web.picstore.keepFitting(st, i, bm, .{ @floatFromInt(fit.src_w), @floatFromInt(fit.src_h) }) orelse {
            std.debug.print("webshot: picture not kept yet: {s} {d}x{d} wants {d} KB; the store's {d} KB of {d} KB are pictures in view or near it; it waits until the store could hold it\n", .{ p.href, img.w, img.h, @as(usize, img.w) * img.h * 4 / 1024, st.used() / 1024, st.capacity() / 1024 });
            continue;
        };
        if (kept.k > 1) std.debug.print("webshot: picture reduced 1:{d} in view: {s} kept as {d}x{d}; the store's {d} KB of {d} KB are all pictures in view\n", .{ kept.k, p.href, kept.bm.w, kept.bm.h, st.used() / 1024, st.capacity() / 1024 });
        if (kept_file == null) st.keepFile(i, bytes);
        std.debug.print("webshot: picture {s}: {s} as {d}x{d} for {d}x{d} drawn\n", .{ if (first) "kept" else "back", p.href, kept.bm.w, kept.bm.h, st.pics[i].drawn[0], st.pics[i].drawn[1] });
        if (first) sized = true;
    }
    return sized;
}

fn imagesBackground(_: *anyopaque, url_text: []const u8, base: ?[]const u8) ?web.layout.Bitmap {
    const href = resolve(url_text, base) orelse return null;
    for (backgrounds.items) |b| if (std.mem.eql(u8, b.href, href)) return b.bm;
    return null;
}
const images_vtable: web.layout.Images.VTable = .{ .get = imagesGet, .background = imagesBackground };

/// Every allocation of the page-mode probe by size class (`WEBSHOT_PAGE`).
const Histo = struct { count: usize = 0, bytes: usize = 0, freed: usize = 0, resized: usize = 0, grown: usize = 0 };
var histo: [40]Histo = @splat(.{});
var histo_inner: std.mem.Allocator = undefined;
fn bucket(n: usize) usize {
    return if (n == 0) 0 else std.math.log2_int_ceil(usize, n) + 1;
}
fn histoAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const b = &histo[bucket(len)];
    b.count += 1;
    b.bytes += len;
    const p = histo_inner.rawAlloc(len, alignment, ra) orelse return null;
    if (meta_owners_used < meta_owners.len / 2) if (siteOf(ra)) |st| {
        st.live += len;
        st.count += 1;
        const o = ownerSlot(@intFromPtr(p));
        o.* = .{ .ptr = @intFromPtr(p), .site = st, .len = len };
    };
    return p;
}
fn histoResize(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
    const ok = histo_inner.rawResize(mem, alignment, new_len, ra);
    histo[bucket(mem.len)].resized += 1;
    if (ok and new_len > mem.len) histo[bucket(mem.len)].grown += 1;
    return ok;
}
fn histoRemap(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    const p = histo_inner.rawRemap(mem, alignment, new_len, ra);
    histo[bucket(mem.len)].resized += 1;
    if (p != null and new_len > mem.len) histo[bucket(mem.len)].grown += 1;
    return p;
}
fn histoFree(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
    histo[bucket(mem.len)].freed += 1;
    histo_inner.rawFree(mem, alignment, ra);
}
const histo_vtable: std.mem.Allocator.VTable = .{ .alloc = histoAlloc, .resize = histoResize, .remap = histoRemap, .free = histoFree };

/// The memory a paint's layers (opacity, transforms, clip paths,
/// filters) are drawn in, and the filtered surfaces it keeps between
/// paints: the page domain's picture scratch, split as the page splits
/// it (`user/webpage.zig` `paintOpts`, `web.budget.kept_surfaces`) and
/// reset per paint.
var paint_scratch: ?std.heap.FixedBufferAllocator = null;
var surfaces: web.paint.Surfaces = .{};
var paint_notes: web.paint.Notes = .{};

/// Options for a paint with the page's layer memory; `keep`: the
/// filtered surfaces of the paint before may be used (a scroll step),
/// else they are dropped first.
fn paintOptsWith(keep: bool) web.paint.Options {
    if (paint_scratch == null) {
        // WEBSHOT_KEPT_MB: the kept surfaces' room, for an experiment
        // (the page's is `web.budget.kept_surfaces`).
        const kept: usize = if (std.c.getenv("WEBSHOT_KEPT_MB")) |z| (std.fmt.parseInt(usize, std.mem.span(z), 10) catch 4) << 20 else web.budget.kept_surfaces;
        const region = gpa.alloc(u8, scratch_bytes - web.budget.kept_surfaces + kept) catch return .{};
        const split = scratch_bytes - web.budget.kept_surfaces;
        paint_scratch = std.heap.FixedBufferAllocator.init(region[0..split]);
        surfaces.region = @alignCast(std.mem.bytesAsSlice(u32, region[split..]));
    }
    paint_scratch.?.reset();
    if (!keep) surfaces.drop();
    return .{ .scratch = paint_scratch.?.allocator(), .surfaces = &surfaces, .notes = &paint_notes, .frames = if (frame_views.count() > 0) frame_views.painter() else null };
}

/// The page's frames (with scripts: a frame's document is the engine's),
/// laid out at their elements' boxes and painted in them, as the page
/// domain does (`web.frameview`): synced with the final layout.
var frame_views: web.frameview.Views = .{};

fn frameSheet(_: *anyopaque, _: u32, abs: []const u8, a: std.mem.Allocator) ?[]const u8 {
    const f = fetch(abs) orelse return null;
    if (f.status >= 400) return null;
    return web.encoding.decode(a, web.encoding.detect(f.body, f.content_type), f.body) catch null;
}

fn frameLog(_: *anyopaque, text: []const u8) void {
    std.debug.print("webshot: {s}\n", .{text});
}

/// A frame's pictures, as the page domain keeps them: by the frame's
/// document and node (`web.frameview.Host.images`, whose context is the
/// frame's view), each fetched once, resolved against the frame's own
/// URL; its backgrounds by document and URL.
const FramePic = struct { di: u32, node: dom.NodeId = 0, href: []const u8 = "", bm: ?web.layout.Bitmap };
var frame_pics: std.ArrayList(FramePic) = .empty;

fn framePicFetch(di: u32, rel: []const u8, base_text: ?[]const u8) ?web.layout.Bitmap {
    const b = web.url.parse(gpa, base_text orelse page.docBase(di), null) catch return null;
    const u = web.url.resolve(gpa, rel, &b) catch return null;
    const href = u.href(gpa) catch return null;
    const f = fetch(href) orelse return null;
    if (f.status >= 400) return null;
    const bm = decodePicture(f.body, href) orelse return null;
    std.debug.print("webshot: frame {d}'s picture {d}x{d} {s}\n", .{ di, bm.w, bm.h, href[0..@min(href.len, 120)] });
    return bm;
}

fn frameImagesGet(ctx: *anyopaque, node: dom.NodeId) ?web.layout.Bitmap {
    const v: *const web.frameview.View = @ptrCast(@alignCast(ctx));
    for (frame_pics.items) |p| if (p.di == v.di and p.href.len == 0 and p.node == node) return p.bm;
    const doc = page.docAt(v.di);
    const src = doc.getAttr(node, if (doc.isHtml(node, "object")) "data" else "src") orelse return null;
    const bm = framePicFetch(v.di, src, null);
    frame_pics.append(gpa, .{ .di = v.di, .node = node, .bm = bm }) catch {};
    return bm;
}

fn frameImagesBackground(ctx: *anyopaque, url_text: []const u8, base: ?[]const u8) ?web.layout.Bitmap {
    const v: *const web.frameview.View = @ptrCast(@alignCast(ctx));
    const key = std.fmt.allocPrint(gpa, "{s}|{s}", .{ base orelse "", url_text }) catch return null;
    for (frame_pics.items) |p| if (p.di == v.di and std.mem.eql(u8, p.href, key)) return p.bm;
    const bm = framePicFetch(v.di, url_text, base);
    frame_pics.append(gpa, .{ .di = v.di, .href = key, .bm = bm }) catch {};
    return bm;
}

const frame_images_vtable: web.layout.Images.VTable = .{ .get = frameImagesGet, .background = frameImagesBackground };

fn paintOpts() web.paint.Options {
    return paintOptsWith(false);
}

/// The page domain's picture scratch (`user/webpage.zig`, 8 MB, reset
/// per picture), which decodes under WEBSHOT_PAGE=1: a picture too big
/// for it fails here as it does there.
var picture_scratch: ?std.heap.FixedBufferAllocator = null;

/// A picture's pixels, as the page decodes them: SVG at the zoom.
fn decodePicture(bytes: []const u8, href: []const u8) ?web.layout.Bitmap {
    const pa = if (picture_scratch) |*ps| blk: {
        ps.reset();
        break :blk ps.allocator();
    } else gpa;
    if (mosslib.svg.sniff(bytes)) {
        const img = mosslib.svg.render(pa, bytes, zoom) catch |e| {
            std.debug.print("webshot: svg not drawn ({s}): {s}\n", .{ @errorName(e), href });
            return null;
        };
        return .{ .w = img.w, .h = img.h, .rgba = gpa.dupe(u8, img.rgba) catch return null, .density = zoom };
    }
    // In page mode the pixels kept fit the scratch beside the decoder's
    // working set, reduced as the page reduces them (an `img` goes
    // through the store, `picturePass`; this is for backgrounds).
    const budget: usize = if (picture_scratch) |ps| (ps.buffer.len - ps.end_index) -| (512 << 10) else std.math.maxInt(usize);
    const fit = mosslib.image.decodeFit(pa, bytes, budget) catch |e| {
        std.debug.print("webshot: image not decoded ({s}): {s}\n", .{ @errorName(e), href });
        return null;
    };
    const img = fit.img;
    if (fit.scale > 1) std.debug.print("webshot: picture reduced 1:{d}: {s} is {d}x{d}, kept as {d}x{d}\n", .{ fit.scale, href, fit.src_w, fit.src_h, img.w, img.h });
    return .{ .w = img.w, .h = img.h, .rgba = gpa.dupe(u8, img.rgba) catch return null, .density = @as(f64, @floatFromInt(img.w)) / @as(f64, @floatFromInt(fit.src_w)) };
}

pub fn main(init: std.process.Init) !u8 {
    io = init.io;
    // WEBSHOT_NATIVE_PROFILE=1: the native sampling profiler over the whole
    // run (tools/nativeprof.zig; _HZ, _OUT; build with -Dframe-pointers
    // for callers).
    const native = nativeprof.startFromEnv("WEBSHOT");
    defer if (native) nativeprof.stopFromEnv("WEBSHOT", init.gpa, io);
    web.layout.clock = clockNs;
    gpa = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    var args: std.ArrayList([]const u8) = .empty;
    var ait = std.process.Args.Iterator.init(init.minimal.args);
    while (ait.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));
    if (args.items.len < 3) {
        std.debug.print("usage: webshot URL OUT.ppm [WIDTH] [HEIGHT] [ZOOM%]\n", .{});
        return 2;
    }
    const url_arg = args.items[1];
    const out_path = args.items[2];
    const vw: usize = if (args.items.len > 3) try std.fmt.parseInt(usize, args.items[3], 10) else 1280;
    const max_h: usize = if (args.items.len > 4) try std.fmt.parseInt(usize, args.items[4], 10) else 6000;
    zoom = if (args.items.len > 5) @as(f64, @floatFromInt(try std.fmt.parseInt(usize, args.items[5], 10))) / 100 else 1;
    // WEBSHOT_VH: the viewport's height (800), what `vh` units and the
    // scroll bench measure against.
    const vh: usize = if (std.c.getenv("WEBSHOT_VH")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 800;

    // The system faces, as the host packs them for a page.
    var glyph_heap: [8 << 20]u8 = undefined;
    // WEBSHOT_GLYPH_KB: the glyph heap's size (the page domain's is 2 MB).
    const glyph_kb: usize = if (std.c.getenv("WEBSHOT_GLYPH_KB")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 8 << 10;
    var faces = web.fonts.FaceFonts.init(glyph_heap[0..@min(glyph_heap.len, glyph_kb << 10)]);
    for (system_faces, 0..) |path, i| {
        const bytes = cwd.readFileAlloc(io, path, gpa, .limited(32 << 20)) catch continue;
        faces.setSystem(i, font.Font.parse(bytes) catch null);
    }
    // The scripts' faces, on first use, as a page asks its host.
    faces.face_loader = scriptFace;
    // The named families' faces (Arimo for Arial, ...), likewise.
    faces.family_loader = familyFace;
    // The shaper's block, as the page domain maps it on first need;
    // WEBSHOT_NOSHAPE=1 leaves it out (every run unshaped, to compare).
    if (std.c.getenv("WEBSHOT_NOSHAPE") == null) faces.shaper_block = shaperBlock;

    const t0 = std.Io.Clock.awake.now(io);
    const doc_f = fetch(url_arg) orelse return 1;
    page_base = try web.url.parse(gpa, doc_f.url, null);
    const text = try web.encoding.decode(gpa, web.encoding.detect(doc_f.body, doc_f.content_type), doc_f.body);
    // WEBSHOT_PAGE=1: the DOM through a fixed region too, so its cost
    // shows (a list that doubles inside a bump allocator leaves its old
    // buffers behind).
    const page_mode = std.c.getenv("WEBSHOT_PAGE") != null;
    if (page_mode) {
        picture_scratch = std.heap.FixedBufferAllocator.init(try gpa.alloc(u8, scratch_bytes));
        store = web.picstore.Store.init(try gpa.alloc(u8, store_bytes), &store_pics);
        store.?.log = storeLog;
        store.?.name = storeName;
    }
    const region_mb: usize = if (std.c.getenv("WEBSHOT_REGION")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 24;
    var dom_fba = std.heap.FixedBufferAllocator.init(if (page_mode) try gpa.alloc(u8, region_mb << 20) else &[_]u8{});
    const scripts_on = std.c.getenv("WEBSHOT_SCRIPTS") != null;
    const doc = try web.html.parse(if (page_mode) dom_fba.allocator() else gpa, text, .{ .scripting = scripts_on });
    if (page_mode) {
        var text_bytes: usize = 0;
        var attr_bytes: usize = 0;
        var attrs_n: usize = 0;
        for (0..doc.nodes.len) |ni| {
            const n = doc.nodes.get(ni);
            text_bytes += n.text.capacity;
            attr_bytes += n.attrs.capacity * @sizeOf(web.dom.Attr);
            attrs_n += n.attrs.items.len;
        }
        std.debug.print("webshot: page memory: markup {d} KB, dom {d} KB for {d} nodes (node {d} B, list capacity {d} = {d} KB, text buffers {d} KB, attribute lists {d} KB for {d} attrs)\n", .{ text.len / 1024, dom_fba.end_index / 1024, doc.nodes.len, @sizeOf(web.dom.Node), doc.nodes.capacity(), doc.nodes.capacity() * @sizeOf(web.dom.Node) / 1024, text_bytes / 1024, attr_bytes / 1024, attrs_n });
    }
    web.style.px_scale = zoom;
    // WEBSHOT_DARK=1: the session's dark appearance, as the page domain
    // passes it (`prefers-color-scheme: dark`).
    const env: web.style.Env = .{ .width = @as(f64, @floatFromInt(vw)) / zoom, .height = @as(f64, @floatFromInt(vh)) / zoom, .dark = std.c.getenv("WEBSHOT_DARK") != null };
    const ua = try web.style.parseSheet(gpa, web.style.ua_sheet, .user_agent, env);
    if (scripts_on) try runPageScripts(doc, &ua, env, &faces, vw, vh);
    // WEBSHOT_OPEN=CLASS: the class added to <body> before the sheets
    // are read (the portal's language list, opened).
    if (std.c.getenv("WEBSHOT_OPEN")) |oz| {
        var w = doc.walk(dom.document_id);
        while (w.next()) |id| if (doc.isHtml(id, "body")) {
            try doc.setAttr(id, "class", try std.fmt.allocPrint(gpa, "{s} {s} ", .{ doc.getAttr(id, "class") orelse "", std.mem.span(oz) }));
            break;
        };
    }
    var dummy: u8 = 0;
    const loader: web.style.Loader = .{ .ctx = @ptrCast(&dummy), .fetch = sheetFetch };
    // WEBSHOT_PAGE=1: the page domain's memory — sheets parsed through a
    // scratch and kept (deep-copied) in the document arena, then the
    // cascade and layout in what the region leaves.
    const sheets = if (page_mode) blk: {
        page_scratch = std.heap.FixedBufferAllocator.init(try gpa.alloc(u8, 12 << 20));
        page_keep = std.heap.FixedBufferAllocator.init(try gpa.alloc(u8, 12 << 20));
        const keep: web.style.Keep = .{ .ctx = @ptrCast(&dummy), .a = page_keep.allocator(), .keep = keepSheet };
        const got = web.style.collectDocumentSheetsKept(page_scratch.allocator(), doc, env, ua, loader, keep) catch |e| {
            std.debug.print("webshot: page memory: {s} (scratch peak {d} KB, kept {d} KB)\n", .{ @errorName(e), scratch_peak / 1024, page_keep.end_index / 1024 });
            return 1;
        };
        std.debug.print("webshot: page memory: scratch peak {d} KB, kept {d} KB\n", .{ scratch_peak / 1024, page_keep.end_index / 1024 });
        break :blk got;
    } else try web.style.collectDocumentSheetsLoading(gpa, doc, env, ua, loader);

    // Web fonts, as the page loads them.
    for (sheets) |sheet| for (sheet.font_faces) |ff| {
        if (!ff.latin) continue;
        const href = resolve(ff.src, ff.base) orelse continue;
        const f = fetch(href) orelse continue;
        var out_len: usize = f.body.len;
        if (f.body.len >= 20 and (std.mem.eql(u8, f.body[0..4], "wOFF") or std.mem.eql(u8, f.body[0..4], "wOF2"))) out_len = std.mem.readInt(u32, f.body[16..20], .big);
        const out = try gpa.alloc(u8, @max(out_len, f.body.len));
        const sfnt = font.toSfnt(gpa, f.body, out) catch {
            std.debug.print("webshot: font-face unreadable: {s}\n", .{ff.family});
            continue;
        };
        const face = font.Font.parse(sfnt) catch continue;
        if (faces.addWebFaceAs(ff.family, face, ff.weight, ff.italic)) std.debug.print("webshot: font-face {s} {d}-{d}{s}\n", .{ ff.family, ff.weight[0], ff.weight[1], if (ff.italic) " italic" else "" });
    };

    const images: web.layout.Images = .{ .ctx = @ptrCast(&dummy), .vtable = &images_vtable };
    const t_sheets = std.Io.Clock.awake.now(io);
    if (page_mode) {
        // The cascade and layout in the page's 12 MB layout arena.
        // What the shared 24 MB region leaves after the kept sheets (the
        // DOM and the page's bytes live there too: this is optimistic).
        probe_fba = std.heap.FixedBufferAllocator.init(try gpa.alloc(u8, (region_mb << 20) - page_keep.end_index));
        var fba = &probe_fba;
        // Every allocation by size, to see what the layout arena holds.
        histo_inner = fba.allocator();
        const la: std.mem.Allocator = .{ .ptr = @ptrCast(&dummy), .vtable = &histo_vtable };
        const st = try la.create(web.style.Styles);
        st.* = web.style.compute(la, doc, sheets, env) catch |e| {
            std.debug.print("webshot: page memory: cascade {s} at {d} KB\n", .{ @errorName(e), fba.end_index / 1024 });
            return 1;
        };
        const after_style = fba.end_index;
        const pl = web.layout.layoutDocumentWith(la, doc, st, faces.fonts(), images, @floatFromInt(vw), @floatFromInt(vh)) catch |e| {
            std.debug.print("webshot: page memory: layout {s} (cascade {d} KB, at {d} KB)\n", .{ @errorName(e), after_style / 1024, fba.end_index / 1024 });
            return 1;
        };
        var kids_cap: usize = 0;
        var kids_n: usize = 0;
        var lines_cap: usize = 0;
        var lines_n: usize = 0;
        var dead_boxes: usize = 0;
        for (0..pl.boxes.len) |bi| {
            const b = pl.boxes.get(bi);
            kids_cap += b.children.capacity;
            kids_n += b.children.items.len;
            lines_cap += b.lines.capacity;
            lines_n += b.lines.items.len;
            if (b.style.display == .none) dead_boxes += 1;
        }
        var dead_frags: usize = 0;
        for (0..pl.fragments.len) |fi| if (pl.fragments.get(fi).dead) {
            dead_frags += 1;
        };
        for (histo, 0..) |h, i| if (h.count > 0) {
            std.debug.print("webshot: page memory: allocs <{d} B: {d} for {d} KB (freed {d}, resized {d}, grown in place {d})\n", .{ @as(usize, 1) << @intCast(i), h.count, h.bytes / 1024, h.freed, h.resized, h.grown });
        };
        std.debug.print("webshot: page memory: children lists {d} KB capacity for {d} entries, line lists {d} KB capacity for {d} lines (line {d} B), dead fragments {d}, display-none boxes {d}\n", .{ kids_cap * 4 / 1024, kids_n, lines_cap * @sizeOf(web.layout.Line) / 1024, lines_n, @sizeOf(web.layout.Line), dead_frags, dead_boxes });
        // The dozen callers holding the most of the layout arena.
        var shown: usize = 0;
        while (shown < 12) : (shown += 1) {
            var best: ?*Site = null;
            for (&meta_sites) |*site| if (site.ra != 0 and site.live > 0 and (best == null or site.live > best.?.live)) {
                best = site;
            };
            const bs = best orelse break;
            std.debug.print("webshot: page memory: {d} KB live in {d} blocks from:\n", .{ bs.live / 1024, bs.count });
            dumpSite(bs);
            bs.live = 0;
        }
        std.debug.print("webshot: page memory: {d} inline layouts made {d} lines, {d} into lists without room; scratch peak {d} KB, {d} fallbacks to the arena\n", .{ web.layout.stat_inline_layouts, web.layout.stat_lines, web.layout.stat_line_growth, web.layout.stat_scratch_peak / 1024, web.layout.stat_scratch_fallbacks });
        std.debug.print("webshot: page memory: cascade {d} KB ({d} computed styles of {d} B), layout {d} KB ({d} boxes of {d} B, capacity {d}; {d} fragments of {d} B, capacity {d})\n", .{ after_style / 1024, st.computed.len, @sizeOf(web.style.Computed), (fba.end_index - after_style) / 1024, pl.boxes.len, @sizeOf(web.layout.Box), pl.boxes.capacity(), pl.fragments.len, @sizeOf(web.layout.Fragment), pl.fragments.capacity() });
    }
    var styles = try gpa.create(web.style.Styles);
    styles.* = try web.style.compute(gpa, doc, sheets, env);
    const t_style = std.Io.Clock.awake.now(io);
    var l = try web.layout.layoutDocumentWith(gpa, doc, styles, faces.fonts(), images, @floatFromInt(vw), @floatFromInt(vh));
    applyElementScrolls(l);
    const t_layout = std.Io.Clock.awake.now(io);
    std.debug.print("webshot: to sheets {d} ms, style {d} ms, layout {d} ms\n", .{ @divTrunc(t0.durationTo(t_sheets).nanoseconds, std.time.ns_per_ms), @divTrunc(t_sheets.durationTo(t_style).nanoseconds, std.time.ns_per_ms), @divTrunc(t_style.durationTo(t_layout).nanoseconds, std.time.ns_per_ms) });

    // Every picture the layout has a box for, then a relayout.
    for (0..l.boxes.len) |bi| {
        const b = l.boxes.get(bi);
        const node = b.node orelse continue;
        if (b.kind != .text and doc.get(node).namespace == .svg and std.mem.eql(u8, doc.get(node).name, "svg")) {
            const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
            const chh = b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
            if (cw < 1 or chh < 1) continue;
            var markup: std.ArrayList(u8) = .empty;
            try web.html.serializeSvgPicture(gpa, doc, node, &markup);
            if (std.c.getenv("WEBSHOT_SVG")) |needle| if (std.mem.indexOf(u8, markup.items, std.mem.span(needle)) != null)
                std.debug.print("webshot: svg {d:.1}x{d:.1}: {s}\n", .{ cw, chh, markup.items });
            const c = b.style.color;
            const fill: ?[4]f64 = if (b.style.fill) |f| switch (f) {
                .none => .{ 0, 0, 0, 0 },
                .current => .{ c.r, c.g, c.b, c.a },
                .color => |fc| .{ fc.r, fc.g, fc.b, fc.a },
            } else null;
            const img = mosslib.svg.renderSize(gpa, markup.items, @intFromFloat(@round(cw)), @intFromFloat(@round(chh)), .{ c.r, c.g, c.b, c.a }, fill) catch continue;
            try pictures.append(gpa, .{ .node = node, .bm = .{ .w = img.w, .h = img.h, .rgba = img.rgba, .density = @as(f64, @floatFromInt(img.w)) / cw * zoom } });
            continue;
        }
        if (!doc.isHtml(node, "img")) continue;
        if (imagesGet(undefined, node) != null) continue;
        if (store) |*st| {
            // Page mode: a slot in the store; the passes below load it.
            const src = doc.getAttr(node, "src") orelse continue;
            const href = resolve(src, null) orelse continue;
            const i = st.add(.img) orelse continue;
            try pictures.append(gpa, .{ .node = node, .bm = null, .pic = i, .href = href });
            continue;
        }
        var bm: ?web.layout.Bitmap = null;
        defer pictures.append(gpa, .{ .node = node, .bm = bm }) catch {};
        const src = doc.getAttr(node, "src") orelse continue;
        const href = resolve(src, null) orelse continue;
        const f = fetch(href) orelse continue;
        bm = decodePicture(f.body, href) orelse continue;
        std.debug.print("webshot: image {d}x{d} {s}\n", .{ bm.?.w, bm.?.h, href });
    }
    // Every background picture a box asks for.
    for (0..l.boxes.len) |bi| {
        const b = l.boxes.get(bi);
        for ([_]struct { img: web.style.BackgroundImage, base: ?[]const u8 }{ .{ .img = b.style.background_image, .base = b.style.background_base }, .{ .img = b.style.mask_image, .base = b.style.mask_base } }) |layer| {
            if (b.kind == .text or layer.img != .url) continue;
            const href = resolve(layer.img.url, layer.base) orelse continue;
            var known = false;
            for (backgrounds.items) |k| if (std.mem.eql(u8, k.href, href)) {
                known = true;
            };
            if (known) continue;
            const f = fetch(href) orelse continue;
            const bm = decodePicture(f.body, href);
            try backgrounds.append(gpa, .{ .href = href, .bm = bm });
            if (bm) |x| std.debug.print("webshot: background {d}x{d} {s}\n", .{ x.w, x.h, href[0..@min(href.len, 120)] });
        }
    }
    styles = try gpa.create(web.style.Styles);
    styles.* = try web.style.compute(gpa, doc, sheets, env);
    l = try web.layout.layoutDocumentWith(gpa, doc, styles, faces.fonts(), images, @floatFromInt(vw), @floatFromInt(vh));
    applyElementScrolls(l);
    // Page mode: the page's passes over its pictures, at the top and then
    // wherever WEBSHOT_PICTURE_SCROLL puts the view, each laid out again
    // when a picture's size became known (as the page's `idle` does).
    if (store != null) {
        var ys: std.ArrayList(f64) = .empty;
        try ys.append(gpa, 0);
        if (std.c.getenv("WEBSHOT_PICTURE_SCROLL")) |sz| {
            var it = std.mem.tokenizeScalar(u8, std.mem.span(sz), ',');
            while (it.next()) |t| try ys.append(gpa, std.fmt.parseFloat(f64, t) catch continue);
        }
        try ys.append(gpa, 0);
        for (ys.items) |y| {
            std.debug.print("webshot: pictures with the view at {d}\n", .{y});
            var round: usize = 0;
            while (round < 3) : (round += 1) {
                const sized = picturePass(l, doc, y, vw, vh);
                // Laid out again: a size known now, or kept smaller than drawn.
                l = try web.layout.layoutDocumentWith(gpa, doc, styles, faces.fonts(), images, @floatFromInt(vw), @floatFromInt(vh));
                applyElementScrolls(l);
                if (!sized) break;
            }
            const st = &store.?;
            var in_view: usize = 0;
            var kept: usize = 0;
            var below: usize = 0;
            for (st.pics[0..st.n]) |pc| {
                if (pc.in_view) in_view += 1;
                if (pc.pixels) |bm| {
                    kept += 1;
                    if (pc.in_view and pc.drawn[0] > 0 and (bm.w < pc.drawn[0] or bm.h < pc.drawn[1]) and @as(f64, @floatFromInt(bm.w)) < (pc.size orelse [2]f64{ 0, 0 })[0]) below += 1;
                }
            }
            std.debug.print("webshot: the store: {d} KB of {d} KB, {d} pictures kept, {d} in view, {d} in view below their drawn size, {d} compactions\n", .{ st.used() / 1024, st.capacity() / 1024, kept, in_view, below, st.compactions });
        }
    }

    if (std.c.getenv("WEBSHOT_DUMP")) |needle_z| {
        // Every box whose element's id or class holds the needle, with
        // its subtree three deep.
        const needle = std.mem.span(needle_z);
        for (0..l.boxes.len) |i| {
            const b = l.boxes.get(i);
            const node = b.node orelse continue;
            const idv = doc.getAttr(node, "id") orelse "";
            const cls = doc.getAttr(node, "class") orelse "";
            if (std.mem.indexOf(u8, idv, needle) == null and std.mem.indexOf(u8, cls, needle) == null) continue;
            dumpBox(doc, l, @intCast(i), 0);
        }
    }
    if (std.c.getenv("WEBSHOT_BOX")) |bz| {
        const bi = std.fmt.parseInt(u32, std.mem.span(bz), 10) catch 0;
        var q: ?u32 = bi;
        while (q) |qq| : (q = l.get(qq).parent) dumpBox(doc, l, qq, 3);
    }
    if (std.c.getenv("WEBSHOT_AT")) |at_z| {
        // Every box holding the point, outermost first.
        const at = std.mem.span(at_z);
        const comma = std.mem.indexOfScalar(u8, at, ',') orelse 0;
        const px_ = std.fmt.parseFloat(f64, at[0..comma]) catch 0;
        const py_ = std.fmt.parseFloat(f64, at[comma + 1 ..]) catch 0;
        for (0..l.boxes.len) |i| {
            const b = l.boxes.get(i);
            if (b.kind == .text or px_ < b.x or py_ < b.y or px_ >= b.x + b.w or py_ >= b.y + b.h) continue;
            dumpBox(doc, l, @intCast(i), 3);
        }
    }
    if (std.c.getenv("WEBSHOT_SUB")) |sb| {
        const id = std.fmt.parseInt(u32, std.mem.span(sb), 10) catch 0;
        dumpBox(doc, l, id, 0);
    }
    if (std.c.getenv("WEBSHOT_TABLE")) |tb| {
        const id = std.fmt.parseInt(u32, std.mem.span(tb), 10) catch 0;
        try web.layout.debugTableColumns(l, id);
    }
    if (std.c.getenv("WEBSHOT_FRAG")) |needle_z| {
        const needle = std.mem.span(needle_z);
        for (0..l.fragments.len) |i| {
            const f = l.fragments.get(i);
            if (std.mem.indexOf(u8, f.text, needle) == null) continue;
            std.debug.print("frag {d}: box {d} dead={} at {d:.1},{d:.1} text \"{s}\" chain:", .{ i, f.box, f.dead, f.x, f.y, f.text });
            var q: ?u32 = f.box;
            while (q) |qq| : (q = l.get(qq).parent) {
                const bq = l.get(qq);
                std.debug.print(" {d}:{s}{s}", .{ qq, @tagName(bq.kind), if (bq.node) |n| doc.get(n).name else "" });
            }
            std.debug.print("\n", .{});
        }
        // which boxes' lines reach each frag
        for (0..l.boxes.len) |bi| for (l.boxes.get(bi).lines.items) |ln| {
            for (ln.first_frag..ln.first_frag + ln.frag_count) |fi| {
                if (std.mem.indexOf(u8, l.fragments.get(fi).text, needle) != null) std.debug.print("  box {d} line reaches frag {d}\n", .{ bi, fi });
            }
        };
    }
    // The frames, laid out in their boxes (scripts on: the engine holds
    // their documents).
    if (scripts_on and page.live_frames > 0) {
        const fs = frame_views.sync(&page, l, 0, .{ .ctx = @ptrCast(&dummy), .alloc = gpa, .fonts = faces.fonts(), .ua = ua, .env = env, .scale = zoom, .sheet = frameSheet, .log = frameLog, .images = &frame_images_vtable });
        std.debug.print("webshot: frames: {d} shown, {d} laid out, {d} out of memory\n", .{ frame_views.count(), fs.laid_out, fs.failed });
    }
    // WEBSHOT_GEOM=PATH: every element's box as JSON, the shape
    // `tools/webref` takes from headless Chrome, to compare the two.
    if (std.c.getenv("WEBSHOT_GEOM")) |gp| try writeGeom(doc, styles, l, vw, vh, std.mem.span(gp));
    const extent: usize = @intFromFloat(@max(1, l.get(l.root).h));
    const h = @min(max_h, @max(extent, vh));
    const px = try gpa.alloc(u32, vw * h);
    const canvas = ui.Canvas.init(px.ptr, vw, h);
    canvas.fillAll(0xffffff);
    const t_p0 = std.Io.Clock.awake.now(io);
    try web.paint.paintWith(l, &canvas, 0, paintOpts());
    std.debug.print("webshot: paint {d} us\n", .{@divTrunc(t_p0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_us)});
    if (paint_notes.filters_dropped > 0) std.debug.print("webshot: {d} filters painted without their effect (the largest layer {d} px; at most {d})\n", .{ paint_notes.filters_dropped, paint_notes.dropped_pixels, web.paint.layer_max_pixels });
    // WEBSHOT_LAYERS=1: what the page's boxes ask of the painter — the
    // layers by why (opacity, transform, clip-path, filter, backdrop),
    // with their area, the boxes that clip with rounded corners, the
    // rounded boxes, the pictures — the numbers a fixture must match to
    // predict the page's paint.
    if (std.c.getenv("WEBSHOT_LAYERS") != null) {
        var n_op: usize = 0;
        var n_tf: usize = 0;
        var n_cp: usize = 0;
        var n_fl: usize = 0;
        var n_bd: usize = 0;
        var a_layers: f64 = 0;
        var n_rclip: usize = 0;
        var n_round: usize = 0;
        var n_clip: usize = 0;
        var n_pos: usize = 0;
        var n_z: usize = 0;
        var n_boxes: usize = 0;
        var i: web.layout.BoxId = 0;
        while (i < l.boxes.len) : (i += 1) {
            const b = l.get(i);
            if (b.kind == .text) continue;
            n_boxes += 1;
            const st = b.style;
            if (web.layout.isLayerBox(b)) {
                a_layers += b.w * b.h;
                if (st.opacity > 0 and st.opacity < 1) n_op += 1;
                if (st.transform_fns.len > 0) n_tf += 1;
                if (st.clip_path != .none) n_cp += 1;
                if (st.filter.len > 0) n_fl += 1;
                if (st.backdrop_filter.len > 0) n_bd += 1;
            }
            const rounded = for (st.border_radius) |r| {
                if (switch (r) {
                    .px => |x| x > 0,
                    .percent => |pc| pc > 0,
                    .calc => true,
                }) break true;
            } else false;
            if (web.layout.clipsOverflow(b)) {
                n_clip += 1;
                if (rounded) n_rclip += 1;
            }
            if (rounded) n_round += 1;
            if (st.position != .static) n_pos += 1;
            if (st.z_index != null) n_z += 1;
        }
        std.debug.print("webshot: layers: {d} boxes; layer boxes: {d} translucent, {d} transformed, {d} clip-path, {d} filtered, {d} backdrop ({d} px in all); {d} clip their overflow ({d} with rounded corners); {d} rounded; {d} positioned, {d} with a z-index; {d} absolutes\n", .{ n_boxes, n_op, n_tf, n_cp, n_fl, n_bd, @as(u64, @intFromFloat(a_layers)), n_clip, n_rclip, n_round, n_pos, n_z, l.absolutes.items.len });
    }
    // WEBSHOT_RELAYOUT=N: the page laid out and painted N more times
    // (a resize's relayout, an animation's frames), the mean timed.
    if (std.c.getenv("WEBSHOT_RELAYOUT")) |rz| {
        const n = std.fmt.parseInt(usize, std.mem.span(rz), 10) catch 1;
        const t_r0 = std.Io.Clock.awake.now(io);
        for (0..n) |_| {
            const l2 = try web.layout.layoutDocumentWith(gpa, doc, styles, faces.fonts(), images, @floatFromInt(vw), @floatFromInt(vh));
            canvas.fillAll(0xffffff);
            try web.paint.paint(l2, &canvas, 0);
        }
        std.debug.print("webshot: relayout+paint x{d}: {d} us each\n", .{ n, @divTrunc(t_r0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_us * @as(i96, @intCast(n))) });
    }
    if (faces.shaper_state == .ready) {
        const sh = &faces.shaper;
        const total = sh.hits + sh.misses;
        std.debug.print("webshot: shaped runs: {d} from the cache, {d} shaped ({d}% hits), cache cleared {d}x, holding {d} runs\n", .{ sh.hits, sh.misses, if (total == 0) 0 else sh.hits * 100 / total, sh.clears - 1, sh.n_entries });
    }
    // WEBSHOT_SCROLLBENCH=1: the page's scroll steps (with the paint's
    // profile) and the window's moves ahead of a busy page, on the final
    // layout with its pictures (`zig build perf`'s pinned fixture).
    if (std.c.getenv("WEBSHOT_SCROLLBENCH") != null) {
        // WEBSHOT_BENCH_REPEAT=N: the 100 px pass N times more first (for
        // the native profiler's samples to be the steps').
        const reps = if (std.c.getenv("WEBSHOT_BENCH_REPEAT")) |rz| std.fmt.parseInt(usize, std.mem.span(rz), 10) catch 0 else 0;
        for (0..reps) |_| scrollBenchN(l, &faces, vw, vh, 100, 20) catch {};
        scrollBenchN(l, &faces, vw, vh, 100, 20) catch |e| std.debug.print("webshot: perf: scroll bench: {s}\n", .{@errorName(e)});
        scrollBenchN(l, &faces, vw, vh, 300, 10) catch {};
        scrollBusyBench(l, vw, vh) catch |e| std.debug.print("webshot: perf: busy bench: {s}\n", .{@errorName(e)});
    }
    // WEBSHOT_TICKBENCH=FN (with scripts): a scroll whose steps each
    // follow WEBSHOT_TICK_PER (3) calls of the page's FN(n), each laid
    // out and painted (`tickBench`), as the page did and as it does now.
    if (std.c.getenv("WEBSHOT_TICKBENCH")) |tz| if (script_ctx) |c| {
        const per = if (std.c.getenv("WEBSHOT_TICK_PER")) |z| std.fmt.parseInt(usize, std.mem.span(z), 10) catch 3 else 3;
        const n_steps = if (std.c.getenv("WEBSHOT_TICK_STEPS")) |z| std.fmt.parseInt(usize, std.mem.span(z), 10) catch 20 else 20;
        for ([_]TickMode{ .before, .kept }) |mode| tickBench(c, std.mem.span(tz), per, n_steps, 100, mode) catch |e| std.debug.print("webshot: perf: tick bench: {s}\n", .{@errorName(e)});
    };
    // WEBSHOT_SCROLL=N: paint the viewport again scrolled to N, timed.
    if (std.c.getenv("WEBSHOT_SCROLL")) |sc| {
        const at = std.fmt.parseFloat(f64, std.mem.span(sc)) catch 0;
        const vpx = try gpa.alloc(u32, vw * vh);
        var vc = ui.Canvas.init(vpx.ptr, vw, vh);
        const t1 = std.Io.Clock.awake.now(io);
        vc.fillAll(0xffffff);
        try web.paint.paint(l, &vc, at);
        const t2 = std.Io.Clock.awake.now(io);
        vc.clip_y0 = vh - 100;
        vc.fillRect(0, vh - 100, vw, 100, 0xffffff);
        try web.paint.paint(l, &vc, at + 100);
        const t3 = std.Io.Clock.awake.now(io);
        std.debug.print("webshot: viewport paint at {d}: {d} ms; a 100-row band: {d} ms\n", .{ at, @divTrunc(t1.durationTo(t2).nanoseconds, std.time.ns_per_ms), @divTrunc(t2.durationTo(t3).nanoseconds, std.time.ns_per_ms) });
        // The scrolled viewport with its band, beside the page: what a
        // band repaint on the target would show.
        var spm: std.ArrayList(u8) = .empty;
        try spm.print(gpa, "P6\n{d} {d}\n255\n", .{ vw, vh });
        for (vpx) |q| try spm.appendSlice(gpa, &.{ @truncate(q >> 16), @truncate(q >> 8), @truncate(q) });
        const scroll_path = try std.fmt.allocPrint(gpa, "{s}.scroll.ppm", .{out_path});
        try cwd.writeFile(io, .{ .sub_path = scroll_path, .data = spm.items });
    }
    // WEBSHOT_STEPS=N: the page scrolled through, N rows a step, the
    // way the page domain shows each step: whole (as it did whenever a
    // fixed or sticky box existed) and banded (`web.scroll`), each step
    // timed, then the last banded frame checked against a whole paint.
    if (std.c.getenv("WEBSHOT_STEPS")) |sz| try scrollBench(l, &faces, vw, vh, try std.fmt.parseFloat(f64, std.mem.span(sz)));
    // WEBSHOT_FRAMES=CLASS: the class toggled on <body> (as the portal's
    // button does), and the transitions it starts run frame by frame as
    // the page domain runs them, each frame's cascade, layout and paint
    // timed.
    if (std.c.getenv("WEBSHOT_FRAMES")) |fz| try framesBench(doc, sheets, env, faces.fonts(), images, vw, vh, std.mem.span(fz));
    const ms = @divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms);
    std.debug.print("webshot: {s}: {d} nodes, extent {d}px, {d} ms\n", .{ doc_f.url, doc.nodes.len, extent, ms });
    if (faces.missing.distinct > 0) {
        var sb: [512]u8 = undefined;
        std.debug.print("webshot: {d} characters had no glyph ({s})\n", .{ faces.missing.distinct, faces.missing.scripts(&sb) });
    }

    var ppm: std.ArrayList(u8) = .empty;
    try ppm.print(gpa, "P6\n{d} {d}\n255\n", .{ vw, h });
    try ppm.ensureUnusedCapacity(gpa, vw * h * 3);
    for (px) |p| ppm.appendSliceAssumeCapacity(&.{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) });
    try cwd.writeFile(io, .{ .sub_path = out_path, .data = ppm.items });
    return 0;
}

// ------------------------------------------------------------ frames

fn usNow(t: std.Io.Timestamp) i64 {
    return @intCast(@divTrunc(t.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_us));
}

fn traceDamage(id: u32, why: u8, r: web.damage.Rect) void {
    if (r.y0 < 902) std.debug.print("webshot: damage box {d} why {d}: {d:.0},{d:.0}..{d:.0},{d:.0}\n", .{ id, why, r.x0, r.y0, r.x1, r.y1 });
}

fn framesBench(doc: *dom.Document, sheets_then: []const web.style.Sheet, env: web.style.Env, fonts: web.layout.Fonts, images: web.layout.Images, vw: usize, vh: usize, class: []const u8) !void {
    const Clock = std.Io.Clock;
    var body: dom.NodeId = 0;
    var w = doc.walk(dom.document_id);
    while (w.next()) |id| if (doc.isHtml(id, "body")) {
        body = id;
        break;
    };
    const was = doc.getAttr(body, "class") orelse "";
    const off = try gpa.dupe(u8, was);
    const on = try std.fmt.allocPrint(gpa, "{s} {s} ", .{ was, class });
    // The sheets read with the class there: a rule for a class no
    // element had is dropped at reading (`style.Wanted`).
    try doc.setAttr(body, "class", on);
    var dummy: u8 = 0;
    const loader: web.style.Loader = .{ .ctx = @ptrCast(&dummy), .fetch = sheetFetch };
    const ua = try web.style.parseSheet(gpa, web.style.ua_sheet, .user_agent, env);
    const sheets = try web.style.collectDocumentSheetsLoading(gpa, doc, env, ua, loader);
    std.debug.print("webshot: frames: {d} sheets then, {d} now\n", .{ sheets_then.len, sheets.len });
    try doc.setAttr(body, "class", off);
    const px = try gpa.alloc(u32, vw * vh);
    const canvas = ui.Canvas.init(px.ptr, vw, vh);
    var engine: web.animate.Engine = .{};
    const old = try gpa.create(web.style.Styles);
    old.* = try web.style.compute(gpa, doc, sheets, env);
    engine.snapshot(doc, old);
    try doc.setAttr(body, "class", on);
    const t0 = Clock.awake.now(io);
    const base = try gpa.create(web.style.Styles);
    base.* = try web.style.compute(gpa, doc, sheets, env);
    const cascade_us = usNow(t0);
    engine.onRestyle(gpa, doc, sheets, base, 0);
    std.debug.print("webshot: frames: the class restyle {d} us; running={}\n", .{ cascade_us, engine.running() });
    // Each frame both ways: painted whole, as the page domain did until
    // 2026-12-15, and painted where `web.damage` says it changed over the
    // frame before — checked against the whole paint pixel for pixel.
    const shown = try gpa.alloc(u32, vw * vh);
    const next = try gpa.alloc(u32, vw * vh);
    if (std.c.getenv("WEBSHOT_TRACE") != null) web.damage.trace = traceDamage;
    var prev: ?*web.layout.Layout = null;
    var prev_ink: []const web.cull.Ink = &.{};
    var now: f64 = 0;
    var n: usize = 0;
    var tot = [4]i64{ 0, 0, 0, 0 };
    var px_total: usize = 0;
    var unseen: usize = 0;
    var differ: usize = 0;
    while (n < 200) : (n += 1) {
        const ta = Clock.awake.now(io);
        const st = try gpa.create(web.style.Styles);
        st.* = try base.dupe(gpa);
        const more = try engine.apply(gpa, doc, sheets, st, env, now);
        const tb = Clock.awake.now(io);
        const l = try web.layout.layoutDocumentWith(gpa, doc, st, fonts, images, @floatFromInt(vw), @floatFromInt(vh));
        const ink = try web.cull.compute(gpa, l);
        const tc = Clock.awake.now(io);
        canvas.fillAll(0xffffff);
        try web.paint.paint(l, &canvas, 0);
        const td = Clock.awake.now(io);
        var painted: usize = vw * vh;
        if (prev) |pl| {
            const snap = try web.damage.snapshot(gpa, pl, prev_ink);
            var rs: web.damage.Rects = .{};
            const f: web.scroll.Frame = .{ .dst = next.ptr, .src = shown.ptr, .w = vw, .h = vh };
            const r = if (web.damage.between(snap, l, ink, &rs, false, .{})) |rects| try web.scroll.paintRects(l, f, 0, rects, .{ .ink = ink }) else try web.scroll.paintWhole(l, f, 0, .{ .ink = ink });
            painted = r.pixels;
            if (r.pixels == 0 and !r.whole) {
                unseen += 1;
                @memcpy(next, shown);
            }
        } else _ = try web.scroll.paintWhole(l, .{ .dst = next.ptr, .src = next.ptr, .w = vw, .h = vh }, 0, .{ .ink = ink });
        const damage_us = usNow(td);
        @memcpy(shown, next);
        for (shown, px) |g, wv| if (g != wv) {
            differ += 1;
        };
        prev = l;
        prev_ink = ink;
        px_total += painted;
        const us = [4]i64{ @intCast(@divTrunc(ta.durationTo(tb).nanoseconds, 1000)), @intCast(@divTrunc(tb.durationTo(tc).nanoseconds, 1000)), @intCast(@divTrunc(tc.durationTo(td).nanoseconds, 1000)), damage_us };
        for (&tot, us) |*t, u| t.* += u;
        std.debug.print("webshot: frame {d} at {d} ms: styles {d} us, layout {d} us, paint whole {d} us, damaged {d} us ({d} px); extent {d:.0}\n", .{ n, now, us[0], us[1], us[2], us[3], painted, l.get(l.root).h });
        if (!more) break;
        now += 40;
    }
    n += 1;
    const ni: i64 = @intCast(n);
    std.debug.print("webshot: frames: {d} frames, a frame: styles {d} us, layout {d} us, paint whole {d} us, damaged {d} us ({d} px a frame, {d} frames painted nothing); {d} pixels differ from whole paints\n", .{ n, @divTrunc(tot[0], ni), @divTrunc(tot[1], ni), @divTrunc(tot[2], ni), @divTrunc(tot[3], ni), px_total / n, unseen, differ });
}

// ------------------------------------------------------------ scrolling

/// A step of the scroll bench already said to differ (`WEBSHOT_DIFF`).
var diff_said = false;

fn scrollBench(l: *web.layout.Layout, faces: *web.fonts.FaceFonts, vw: usize, vh: usize, step: f64) !void {
    const Clock = std.Io.Clock;
    const max_y = @max(0, @floor(l.get(l.root).h - @as(f64, @floatFromInt(vh))));
    const bufs = [2][]u32{ try gpa.alloc(u32, vw * vh), try gpa.alloc(u32, vw * vh) };
    const want = try gpa.alloc(u32, vw * vh);
    const tc = Clock.awake.now(io);
    const pins = try web.scroll.Pins.collect(gpa, l);
    const collect_us = @divTrunc(tc.durationTo(Clock.awake.now(io)).nanoseconds, std.time.ns_per_us);
    std.debug.print("webshot: scroll bench {d}x{d}, extent {d}, {d} px a step; {d} boxes, {d} fragments; pins: {d} fixed, {d} sticky, whole={}, {d} scrollers (collected in {d} us); layout says fixed={} sticky={}\n", .{ vw, vh, l.get(l.root).h, step, l.boxes.len, l.fragments.len, pins.fixed.len, pins.sticky.len, pins.whole, pins.scrollers.len, collect_us, l.has_fixed, l.has_sticky });
    // A hit test at the viewport's centre: what a wheel paid before it
    // knew whether any scroll container was under the pointer.
    const th = Clock.awake.now(io);
    _ = web.layout.hitTest(l, @floatFromInt(vw / 2), @as(f64, @floatFromInt(vh / 2)) + 1000, 1000);
    const hit_us = @divTrunc(th.durationTo(Clock.awake.now(io)).nanoseconds, std.time.ns_per_us);
    const ts = Clock.awake.now(io);
    _ = pins.scrollerAt(l, @floatFromInt(vw / 2), @floatFromInt(vh / 2), 1000);
    const at_us = @divTrunc(ts.durationTo(Clock.awake.now(io)).nanoseconds, std.time.ns_per_us);
    std.debug.print("webshot: a hit test {d} us; the scrollers' check {d} us\n", .{ hit_us, at_us });
    if (pins.whole_box) |wb| {
        const bx = l.get(wb);
        var nb: [96]u8 = undefined;
        std.debug.print("webshot: every step whole ({s}) because of box {d} {s}: transform {any}\n", .{ @tagName(pins.whole_why), wb, if (bx.node) |nd| script.describeNode(l.doc, nd, &nb) else "(anonymous)", bx.style.transform_fns });
    }
    for (pins.fixed, 0..) |pin, i| std.debug.print("webshot: fixed pin {d}: box {d} at {d:.0},{d:.0}..{d:.0},{d:.0}, keeps: {s}\n", .{ i, pin.box, pin.left, pin.top, pin.right, pin.bottom, @tagName(pin.why) });
    for (pins.sticky, 0..) |pin, i| std.debug.print("webshot: sticky pin {d}: box {d} at {d:.0},{d:.0}..{d:.0},{d:.0}, keeps: {s}\n", .{ i, pin.box, pin.left, pin.top, pin.right, pin.bottom, @tagName(pin.why) });
    for ([_][]const web.scroll.Pins.Pin{ pins.fixed, pins.sticky }) |list| for (list) |pin| if (pin.blocked_by) |bb| {
        const bx = l.get(bb);
        const node_name = if (bx.node) |nd| l.doc.get(nd).name else "(anonymous)";
        const cls = if (bx.node) |nd| (l.doc.getAttr(nd, "class") orelse "") else "";
        std.debug.print("webshot: pin {d} not alone: box {d} <{s} class=\"{s}\"> at {d:.0},{d:.0} {d:.0}x{d:.0}\n", .{ pin.box, bb, node_name, cls, bx.x, bx.y, bx.w, bx.h });
    };
    // Round one's banding, for comparison: no inks, nothing kept.
    var plain = pins;
    plain.ink = &.{};
    var plain_fixed = try gpa.dupe(web.scroll.Pins.Pin, pins.fixed);
    var plain_sticky = try gpa.dupe(web.scroll.Pins.Pin, pins.sticky);
    for (plain_fixed) |*pin| pin.keep = null;
    for (plain_sticky) |*pin| pin.keep = null;
    plain.fixed = plain_fixed;
    plain.sticky = plain_sticky;
    _ = &plain_fixed;
    _ = &plain_sticky;
    // Every mode paints layers with the page's memory; `banded` keeps the
    // filtered surfaces from step to step as the page does, and
    // `banded_fresh` makes them again each step (what keeping saves).
    const Mode = enum { whole, round_one, banded, banded_fresh };
    for ([_]Mode{ .whole, .round_one, .banded, .banded_fresh }) |mode| {
        const hits0 = surfaces.hits;
        const made0 = surfaces.made;
        // WEBSHOT_FRESH=1: each mode starts with no glyph rasterized, as
        // a page's first scroll through new text does.
        if (std.c.getenv("WEBSHOT_FRESH") != null) faces.dropCache();
        const glyphs0 = web.fonts.rasterized;
        const drops0 = web.fonts.dropped;
        var y: f64 = 0;
        var shown: usize = 0;
        _ = try web.scroll.paintWhole(l, .{ .dst = bufs[0].ptr, .src = bufs[0].ptr, .w = vw, .h = vh }, 0, paintOpts());
        var n: usize = 0;
        var total_us: i64 = 0;
        var worst_us: i64 = 0;
        var pixels: usize = 0;
        var rects: usize = 0;
        var wholes: usize = 0;
        var visits: usize = 0;
        var kept: usize = 0;
        var moved: usize = 0;
        while (y < max_y) {
            const ny = @min(max_y, y + step);
            const dst = shown ^ 1;
            const f: web.scroll.Frame = .{ .dst = bufs[dst].ptr, .src = bufs[shown].ptr, .w = vw, .h = vh };
            const t = Clock.awake.now(io);
            var o = paintOptsWith(mode == .banded);
            o.visits = &visits;
            if (mode == .banded_fresh) o.surfaces = null;
            const r = switch (mode) {
                .whole => try web.scroll.paintWhole(l, f, ny, o),
                .round_one => try web.scroll.scrollTo(l, &plain, f, y, ny, o),
                .banded, .banded_fresh => try web.scroll.scrollTo(l, &pins, f, y, ny, o),
            };
            const us: i64 = @intCast(@divTrunc(t.durationTo(Clock.awake.now(io)).nanoseconds, std.time.ns_per_us));
            total_us += us;
            worst_us = @max(worst_us, us);
            pixels += r.pixels;
            rects += r.rects;
            kept += r.kept;
            moved += r.moved;
            if (r.whole) wholes += 1;
            n += 1;
            shown = dst;
            y = ny;
            // WEBSHOT_DIFF=PATH: every step checked against a whole paint
            // at the same place; the first that differs is said (where,
            // which step) and written to PATH.MODE.ppm: the banded frame, the whole
            // one, and the differing pixels in red, side by side.
            if (mode != .whole and !diff_said) if (std.c.getenv("WEBSHOT_DIFF")) |dp| {
                var wo = paintOptsWith(true);
                wo.surfaces = null;
                _ = try web.scroll.paintWhole(l, .{ .dst = want.ptr, .src = want.ptr, .w = vw, .h = vh }, y, wo);
                var nd: usize = 0;
                var bx0: usize = vw;
                var by0: usize = vh;
                var bx1: usize = 0;
                var by1: usize = 0;
                for (bufs[shown], want, 0..) |g, w, i| if (g != w) {
                    nd += 1;
                    bx0 = @min(bx0, i % vw);
                    bx1 = @max(bx1, i % vw + 1);
                    by0 = @min(by0, i / vw);
                    by1 = @max(by1, i / vw + 1);
                };
                if (nd > 0) {
                    diff_said = true;
                    std.debug.print("webshot: {s}: step {d} ({d} px at {d}) first differs: {d} pixels in {d},{d}..{d},{d} (r={d} rects, whole={})\n", .{ @tagName(mode), n, step, y, nd, bx0, by0, bx1, by1, r.rects, r.whole });
                    var out: std.ArrayList(u8) = .empty;
                    try out.print(gpa, "P6\n{d} {d}\n255\n", .{ vw * 3, vh });
                    for (0..vh) |row| for (0..3) |panel| for (0..vw) |col| {
                        const i = row * vw + col;
                        const q: u32 = switch (panel) {
                            0 => bufs[shown][i],
                            1 => want[i],
                            else => if (bufs[shown][i] != want[i]) 0xff0000 else (want[i] >> 2) & 0x3f3f3f,
                        };
                        try out.appendSlice(gpa, &.{ @truncate(q >> 16), @truncate(q >> 8), @truncate(q) });
                    };
                    const dpath = try std.fmt.allocPrint(gpa, "{s}.{s}.ppm", .{ std.mem.span(dp), @tagName(mode) });
                    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dpath, .data = out.items });
                }
            };
        }
        diff_said = false;
        if (n == 0) return;
        std.debug.print("webshot: {s}: {d} steps, {d} us a step on average, worst {d} us; {d} pixels painted in {d} rects a step, {d} moved, {d} boxes entered a step, {d} px kept a step, {d} painted whole; {d} glyphs rasterized, the cache started over {d} times; filtered surfaces: {d} composited from kept ones, {d} made\n", .{ @tagName(mode), n, @divTrunc(total_us, @as(i64, @intCast(n))), worst_us, pixels / n, rects / n, moved / n, visits / n, kept / n, wholes, web.fonts.rasterized - glyphs0, web.fonts.dropped - drops0, surfaces.hits - hits0, surfaces.made - made0 });
        if (mode != .whole) {
            _ = try web.scroll.paintWhole(l, .{ .dst = want.ptr, .src = want.ptr, .w = vw, .h = vh }, y, paintOpts());
            var diff: usize = 0;
            for (bufs[shown], want) |g, w| if (g != w) {
                diff += 1;
            };
            std.debug.print("webshot: the last {s} frame differs from a whole paint in {d} pixels\n", .{ @tagName(mode), diff });
        }
    }
}

/// WEBSHOT_PERF=1 (with scripts, on tools/testdata/web/perf/heavy.html or
/// a page with a `perf` object like it): what the load's forced layouts
/// cost, then each scenario's forced layout timed — a script's change
/// (`perf.NAME()`, which ends in a read of a size), the pointer moving
/// from one feed item to the next — and a 20-step scroll, each step
/// said. Each scenario is run three times and the median said.
fn perfScenarios(c: *ScriptCtx) void {
    std.debug.print("webshot: perf: the load's forced layouts: {d} in {d} ms (sheets {d}, styles {d}, layout {d}); {d} from scratch, {d} laid out again, {d} kept, {d} with nothing to do; {d} of {d} boxes laid out ({d} subtrees copied){s}\n", .{ c.layouts, @divTrunc(c.sheets_us + c.style_us + c.layout_us, 1000), @divTrunc(c.sheets_us, 1000), @divTrunc(c.style_us, 1000), @divTrunc(c.layout_us, 1000), c.inc.full, c.inc.relaid, c.inc.kept, c.inc.nothing, c.inc.laid_boxes, c.inc.all_boxes, c.inc.reused, describeFallbacks(c) });
    const scen = [_]struct { name: []const u8, js: []const u8 }{
        .{ .name = "a class on a leaf (a colour)", .js = "perf.leaf()" },
        .{ .name = "a class on a leaf (its padding)", .js = "perf.leafWide()" },
        .{ .name = "a class on <html>", .js = "perf.root()" },
        .{ .name = "a <script> into <head>", .js = "perf.headScript()" },
        .{ .name = "one item appended to a list of 500", .js = "perf.append()" },
        .{ .name = "an attribute no rule names", .js = "perf.attr()" },
        .{ .name = "a text edit in one paragraph", .js = "perf.text()" },
        .{ .name = "display: none toggled on a card", .js = "perf.hideCard()" },
        .{ .name = "a flex item growing", .js = "perf.flexGrow()" },
    };
    for (scen) |s| {
        var times: [3]u64 = undefined;
        for (&times) |*t| {
            c.last = .{};
            const out = page.evalText(s.js, gpa) orelse "(did not compile)";
            if (std.mem.startsWith(u8, out, "error") or std.mem.startsWith(u8, out, "(did")) std.debug.print("webshot: perf: {s}: {s}\n", .{ s.js, out });
            t.* = c.last.us;
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        sayPerf(c, s.name, times[1]);
    }
    // The pointer from one feed item to the next.
    var times: [3]u64 = undefined;
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        var buf_a: [16]u8 = undefined;
        var buf_b: [16]u8 = undefined;
        const was = elementById(c.doc, std.fmt.bufPrint(&buf_a, "item-{d}", .{10 + k}) catch unreachable);
        const now = elementById(c.doc, std.fmt.bufPrint(&buf_b, "item-{d}", .{11 + k}) catch unreachable);
        c.doc.hovered = now;
        c.extra = .{ .kind = .hover, .node = now orelse 0, .child = was orelse 0 };
        c.last = .{};
        c.layoutNow();
        times[k] = c.last.us;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    sayPerf(c, "the pointer moving from one feed item to the next", times[1]);
    // A picture's size arriving mid-feed (the page domain lays out again
    // when its pictures come: `inc.layout`).
    if (elementById(c.doc, "pic-62")) |pic| {
        const sizes = [_][2]u32{ .{ 400, 300 }, .{ 400, 200 }, .{ 400, 300 } };
        for (sizes, 0..) |sz, i| {
            const px = gpa.alloc(u8, @as(usize, sz[0]) * sz[1] * 4) catch break;
            @memset(px, 0x80);
            const bm: web.layout.Bitmap = .{ .w = sz[0], .h = sz[1], .rgba = px };
            for (pictures.items) |*pp| {
                if (pp.node == pic) {
                    pp.bm = bm;
                    break;
                }
            } else pictures.append(gpa, .{ .node = pic, .bm = bm }) catch break;
            c.force_layout = true;
            c.last = .{};
            c.layoutNow();
            times[i] = c.last.us;
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        sayPerf(c, "a picture's size arriving mid-page", times[1]);
    }
    const l = c.layout orelse return;
    scrollBenchN(l, c.faces, c.vw, c.vh, 100, 20) catch {};
    scrollBusyBench(l, c.vw, c.vh) catch {};
}

/// WEBSHOT_STREAM=N (with scripts, on tools/testdata/web/perf/stream.html
/// or a page with a `perf.stream(n)`): a document streamed in as N chunks,
/// each inserted and its inline script reading the layout at once — what
/// the forced layouts cost in all and how they went (`zig build perf`).
fn streamScenario(c: *ScriptCtx, n_text: []const u8) void {
    const n = std.fmt.parseInt(usize, n_text, 10) catch 50;
    const before = c.*;
    const t0 = clockNs();
    var buf: [48]u8 = undefined;
    const out = page.evalText(std.fmt.bufPrint(&buf, "perf.stream({d})", .{n}) catch "perf.stream(50)", gpa) orelse "(did not compile)";
    const ms = (clockNs() - t0) / std.time.ns_per_ms;
    std.debug.print("webshot: stream: {d} chunks in {d} ms ({s} elements): {d} forced layouts, sheets {d} ms, styles {d}, layout {d}; {d} from scratch, {d} laid out again, {d} kept, {d} with nothing to do; restyled {d} of {d} elements; {d} of {d} boxes laid out\n", .{ n, ms, out, c.layouts - before.layouts, @divTrunc(c.sheets_us - before.sheets_us, 1000), @divTrunc(c.style_us - before.style_us, 1000), @divTrunc(c.layout_us - before.layout_us, 1000), c.inc.full - before.inc.full, c.inc.relaid - before.inc.relaid, c.inc.kept - before.inc.kept, c.inc.nothing - before.inc.nothing, c.inc.cascaded - before.inc.cascaded, c.inc.total - before.inc.total, c.inc.laid_boxes - before.inc.laid_boxes, c.inc.all_boxes - before.inc.all_boxes });
}

/// An allocator that counts what is live and what was ever asked, over
/// the tool's own (a layout's memory measured as a freeing heap sees it).
const Counting = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    freed: [512]struct { ra: usize = 0, bytes: usize = 0 } = @splat(.{}),
    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vt };
    }
    const vt: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    fn alloc(ctx: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(n, al, ra) orelse return null;
        self.live += n;
        self.peak = @max(self.peak, self.live);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(m, al, n, ra)) return false;
        self.live = self.live - m.len + n;
        self.peak = @max(self.peak, self.live);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(m, al, n, ra) orelse return null;
        self.live = self.live - m.len + n;
        self.peak = @max(self.peak, self.live);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, al, ra);
        self.live -= m.len;
        // Who gives bytes back: in a bump region those are left behind.
        var i = (ra >> 2) % self.freed.len;
        while (self.freed[i].ra != 0 and self.freed[i].ra != ra) i = (i + 1) % self.freed.len;
        self.freed[i].ra = ra;
        self.freed[i].bytes += m.len;
    }
};

/// A bump region as the page domain's layout stack is: only the newest
/// block frees or grows (`user/webpage.zig`'s `layoutAlloc`).
const Bump = struct {
    buf: []u8,
    top: usize = 0,
    fn allocator(self: *Bump) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vt };
    }
    const vt: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    fn alloc(ctx: *anyopaque, n: usize, al: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *Bump = @ptrCast(@alignCast(ctx));
        const start = al.forward(@intFromPtr(self.buf.ptr) + self.top) - @intFromPtr(self.buf.ptr);
        if (start + n > self.buf.len) return null;
        self.top = start + n;
        return self.buf[start..].ptr;
    }
    fn resize(ctx: *anyopaque, m: []u8, _: std.mem.Alignment, n: usize, _: usize) bool {
        const self: *Bump = @ptrCast(@alignCast(ctx));
        const start = @intFromPtr(m.ptr) - @intFromPtr(self.buf.ptr);
        if (start + m.len != self.top) return n <= m.len;
        if (start + n > self.buf.len) return false;
        self.top = start + n;
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, m, al, n, ra)) m.ptr else null;
    }
    fn free(ctx: *anyopaque, m: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Bump = @ptrCast(@alignCast(ctx));
        const start = @intFromPtr(m.ptr) - @intFromPtr(self.buf.ptr);
        if (start + m.len == self.top) self.top = start;
    }
};

/// WEBSHOT_LAYOUTMEM=1: what a layout of the page as it stands is made
/// of — laid out from scratch in a bump arena (as the page domain's
/// stack and arenas hold one) and in a heap that frees, then again from
/// that layout with nothing changed (an incremental layout that copies
/// every box) — each part's bytes, a box's share of each, and the
/// boxes by kind.
fn layoutMemory(c: *ScriptCtx) void {
    // The page as it stands: what the scripts changed since the last
    // layout laid out first, and styles for every node.
    c.layoutNow();
    var st = c.styles orelse return;
    if (st.computed.len != c.doc.nodes.len) {
        const fresh = gpa.create(web.style.Styles) catch return;
        fresh.* = web.style.computeWith(gpa, c.doc, c.cascade orelse return, c.env) catch return;
        st = fresh;
    }
    var dummy: u8 = 0;
    const images: web.layout.Images = .{ .ctx = @ptrCast(&dummy), .vtable = &images_vtable };
    const vw: f64 = @floatFromInt(c.vw);
    const vh: f64 = @floatFromInt(c.vh);
    // A heap that frees: what stays live is what the layout holds.
    var heap: Counting = .{ .child = gpa };
    const t0 = clockNs();
    const lh = web.layout.layoutDocumentWith(heap.allocator(), c.doc, st, c.faces.fonts(), images, vw, vh) catch return;
    const t_heap = clockNs() - t0;
    // A bump region, as the page domain's layout stack.
    const buf_a = gpa.alloc(u8, 1 << 30) catch return;
    defer gpa.free(buf_a);
    var bump_a: Bump = .{ .buf = buf_a };
    const t1 = clockNs();
    const la = web.layout.layoutDocumentWith(bump_a.allocator(), c.doc, st, c.faces.fonts(), images, vw, vh) catch return;
    const t_a = clockNs() - t1;
    // From it, nothing changed: every box copied.
    const buf_b = gpa.alloc(u8, 1 << 30) catch return;
    defer gpa.free(buf_b);
    var bump_b: Bump = .{ .buf = buf_b };
    const t2 = clockNs();
    const lb = web.layout.layoutDocumentFrom(bump_b.allocator(), c.doc, st, c.faces.fonts(), images, vw, vh, la) catch return;
    const t_b = clockNs() - t2;
    // The page's incremental layouts: an arena over its layout heap.
    const buf_c = gpa.alignedAlloc(u8, .@"16", 1 << 30) catch return;
    defer gpa.free(buf_c);
    var hc = mosslib.heapalloc.Allocator.init(buf_c);
    var ar_c = mosslib.bumparena.BumpArena.init(hc.allocator());
    _ = web.layout.layoutDocumentFrom(ar_c.allocator(), c.doc, st, c.faces.fonts(), images, vw, vh, la) catch return;
    std.debug.print("webshot: layoutmem: from the layout before, an arena over a layout heap (the page's A and B): {d} KB of the heap, the arena's capacity {d} KB\n", .{ hc.live / 1024, ar_c.queryCapacity() / 1024 });
    var fb: [300]u8 = undefined;
    std.debug.print("webshot: layoutmem: {d} nodes; from scratch {d} ms, again from it {d} ms ({s})\n", .{ c.doc.nodes.len, t_a / 1_000_000, t_b / 1_000_000, web.layout.firstDifference(lb, lh, &fb) orelse "the same box for box" });
    _ = t_heap;
    inline for (.{ .{ "from scratch, a heap that frees", lh, heap.live, heap.peak }, .{ "from scratch, a bump region", la, bump_a.top, bump_a.top }, .{ "from the layout before, a bump region", lb, bump_b.top, bump_b.top } }) |row| {
        const l = row[1];
        const m = web.layout.memCensus(l);
        const n = @max(1, m.box_count);
        const held: usize = row[2];
        std.debug.print("webshot: layoutmem: {s}: {d} KB held (peak {d}), {d} boxes, {d} B a box: box structs {d}, children {d}, lines {d} ({d} lines), fragments {d} ({d}), widths {d}, records {d} ({d}), matching {d}, lists+scratch {d} KB, the rest {d}\n", .{ row[0], held / 1024, @as(usize, row[3]) / 1024, m.box_count, held / n, m.boxes / n, m.children / n, m.lines / n, m.line_count, m.fragments / n, m.fragment_count, m.widths / n, m.entries / n, m.entry_count, m.matching / n, m.lists / 1024, (held -| m.total()) / n });
    }
    var tops: [8]usize = @splat(0);
    for (&tops) |*t| {
        var best: ?usize = null;
        for (heap.freed, 0..) |f, i| if (f.bytes > 0 and std.mem.indexOfScalar(usize, &tops, i + 1) == null and (best == null or f.bytes > heap.freed[best.?].bytes)) {
            best = i;
        };
        if (best) |b| {
            t.* = b + 1;
            std.debug.print("webshot: layoutmem: freed by 0x{x}: {d} KB\n", .{ heap.freed[b].ra, heap.freed[b].bytes / 1024 });
        }
    }
    const m = web.layout.memCensus(lh);
    var kb: [300]u8 = undefined;
    var w: std.Io.Writer = .fixed(&kb);
    for (std.enums.values(web.layout.Kind), m.kinds) |k, n| w.print("{s} {d}, ", .{ @tagName(k), n }) catch {};
    std.debug.print("webshot: layoutmem: boxes by kind: {s}white-space-only text {d}, blocks never placed {d}, boxes no walk reaches {d}; Box {d} B, Line {d}, Fragment {d}, Entry {d}\n", .{ w.buffered(), m.blank_text, m.never_placed, m.unreachable_boxes, @sizeOf(web.layout.Box), @sizeOf(web.layout.Line), @sizeOf(web.layout.Fragment), @sizeOf(web.layout.Entry) });
}

fn sayPerf(c: *const ScriptCtx, name: []const u8, us: u64) void {
    const r = c.last;
    var wb: [96]u8 = undefined;
    const widest: []const u8 = if (r.widest > 0) std.fmt.bufPrint(&wb, "; the widest laid out again: {s}, {d} boxes", .{ r.widest_why.describe(), r.widest }) catch "" else "";
    if (r.whole) {
        std.debug.print("webshot: perf: {s}: {d} us (styles {d}, layout {d}); restyled whole ({s}), {s}, {d} of {d} boxes laid out ({d} subtrees copied{s})\n", .{ name, us, r.style_us, r.layout_us, r.why, r.how, r.boxes, r.of, r.reused, widest });
    } else std.debug.print("webshot: perf: {s}: {d} us (styles {d}, layout {d}); restyled {d} of {d} elements (broadest: {s}), {s}, {d} of {d} boxes laid out ({d} subtrees copied{s})\n", .{ name, us, r.style_us, r.layout_us, r.cascaded, r.total, r.why, r.how, r.boxes, r.of, r.reused, widest });
    if (r.boxes > 0) if (c.layout) |l| {
        var ib: [240]u8 = undefined;
        std.debug.print("webshot: perf:   the last: {s}\n", .{web.layout.describeInc(l, &ib)});
    };
}

/// The incremental layouts' fallbacks so far, by why, and the widest.
fn describeFallbacks(c: *const ScriptCtx) []const u8 {
    const S = struct {
        var buf: [400]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.buf);
    for (std.enums.values(web.layout.Fallback), c.inc.fallbacks) |f, n| if (n > 0 and f != .none) {
        w.print("; {s} {d}", .{ f.describe(), n }) catch break;
    };
    if (c.inc.widest > 0) w.print("; the widest laid out again: {s}, {d} boxes", .{ c.inc.widest_why.describe(), c.inc.widest }) catch {};
    return w.buffered();
}

/// A paint profile in one line: each kind's time a step (`div` steps,
/// `per_us` ticks a microsecond), its calls, the pictures' resampled
/// pixels.
fn describeProfile(pr: *const web.paint.Profile, div: usize, per_us: u64) []const u8 {
    const S = struct {
        var buf: [640]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.buf);
    const d: u64 = @max(1, div);
    for (std.enums.values(web.paint.Profile.Cat)) |cat| {
        const k = @intFromEnum(cat);
        w.print("{s} {d} ({d}), ", .{ @tagName(cat), pr.ticks[k] / per_us / d, pr.calls[k] / d }) catch break;
    }
    w.print("pictures resampled {d} px, {d} layers of {d} px", .{ pr.scaled_px / d, pr.layer_n / d, pr.layer_px / d }) catch {};
    return w.buffered();
}

fn clockNs() u64 {
    return @intCast(@max(0, std.Io.Clock.awake.now(io).nanoseconds));
}

/// `n` scroll steps of `step` px from the top, as the page domain's
/// `scrollBy` makes each (`user/webpage.zig`): the viewport's band
/// (`scroll.scrollTo`, with the page's layer scratch, kept surfaces and
/// inks), the frame's pinned layers moved or built, then the tile's
/// sides — each part timed, the paint's profile split, and each step's
/// viewport checked against a whole paint. Until 2026-12-19 this bench
/// painted the band alone with no layer scratch (no translucent layer
/// and no rounded clip was ever drawn) and predicted a twelfth of what
/// the board measured.
fn scrollBenchN(l: *web.layout.Layout, faces: *web.fonts.FaceFonts, vw: usize, vh: usize, step: f64, n: usize) !void {
    _ = faces;
    const Clock = std.Io.Clock;
    const us = struct {
        fn since(t: std.Io.Timestamp) i64 {
            return @intCast(@divTrunc(t.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_us));
        }
    };
    const bound_rows = 1920 * 1200 / vw;
    const m: usize = @min(@min(vh / 2, (1 << 20) / (2 * vw)), if (bound_rows > vh) (bound_rows - vh) / 2 else 0);
    const arows: usize = @min(vh, bound_rows / 2);
    const th = vh + 2 * m;
    const bufs = [2][]u32{ try gpa.alloc(u32, vw * th), try gpa.alloc(u32, vw * th) };
    const atlas = [2][]u32{ try gpa.alloc(u32, vw * arows), try gpa.alloc(u32, vw * arows) };
    const want = try gpa.alloc(u32, vw * vh);
    const pins = try web.scroll.Pins.collect(gpa, l);
    const extent = l.get(l.root).h;
    const ground: u32 = (web.paint.rootBackground(l) orelse 0xffffff) & 0xffffff;
    var o: web.scroll.Overdraw = .{ .m = m };
    const inks: ?[]const web.cull.Ink = if (pins.ink.len > 0) pins.ink else null;
    // The frame the scroll starts from, with its layers and sides.
    var fopts = paintOptsWith(false);
    fopts.ink = inks;
    _ = try web.scroll.paintWhole(l, .{ .dst = bufs[0].ptr + m * vw, .src = bufs[0].ptr + m * vw, .w = vw, .h = vh, .ground = ground }, 0, fopts);
    var built: web.scroll.Built = .{};
    web.scroll.layersOf(l, &pins, vw, vh, m, 0, &built, vw, arows);
    fopts = paintOptsWith(true);
    fopts.ink = inks;
    try web.scroll.paintLayers(l, &built, bufs[0].ptr + m * vw, vw, vh, 0, web.scroll.Atlas.single(atlas[0].ptr, vw, arows), ground, fopts);
    fopts = paintOptsWith(true);
    fopts.ink = inks;
    fopts.skip = built.skip();
    _ = try o.fill(l, bufs[0].ptr, vw, vh, 0, extent, ground, fopts);
    var shown: usize = 0;
    var y: f64 = 0;
    const max_y = @max(0, @floor(extent - @as(f64, @floatFromInt(vh))));
    var total_us: i64 = 0;
    var band_us: i64 = 0;
    var pin_us: i64 = 0;
    var side_us: i64 = 0;
    var painted: usize = 0;
    var moved: usize = 0;
    var side_px: usize = 0;
    var pin_px: usize = 0;
    var differ: usize = 0;
    var i: usize = 0;
    var sprof: web.paint.Profile = .{ .clock = clockNs };
    while (i < n and y < max_y) : (i += 1) {
        const ny = @min(max_y, y + step);
        const dst = shown ^ 1;
        surfaces.newStep();
        const t = Clock.awake.now(io);
        var opts = paintOptsWith(true);
        opts.ink = inks;
        opts.profile = &sprof;
        const r = try web.scroll.scrollTo(l, &pins, .{ .dst = bufs[dst].ptr + m * vw, .src = bufs[shown].ptr + m * vw, .w = vw, .h = vh, .ground = ground }, y, ny, opts);
        const t_band = us.since(t);
        // The frame's pinned layers: moved from the shown frame's atlas,
        // else built afresh (`stepLayers`).
        const t_pin = Clock.awake.now(io);
        const psp = web.paint.Profile.begin(&sprof, .pinned);
        var nb: web.scroll.Built = .{};
        web.scroll.layersOf(l, &pins, vw, vh, m, ny, &nb, vw, arows);
        var lopts = paintOptsWith(true);
        lopts.ink = inks;
        lopts.profile = &sprof;
        const prior_built = built;
        built = nb;
        try web.scroll.buildLayers(l, &built, bufs[dst].ptr + m * vw, vw, vh, ny, web.scroll.Atlas.single(atlas[dst].ptr, vw, arows), ground, lopts, .{ .prior = .{ .built = &prior_built, .atlas = web.scroll.Atlas.single(atlas[shown].ptr, vw, arows) }, .same_layout = true });
        pin_px += built.painted;
        psp.end();
        const t_pins = us.since(t_pin);
        // The tile's sides: the rows the viewport left, and the side it
        // goes toward.
        const t_side = Clock.awake.now(io);
        const ssp = web.paint.Profile.begin(&sprof, .sides);
        var sopts = paintOptsWith(true);
        sopts.ink = inks;
        sopts.skip = built.skip();
        sopts.profile = &sprof;
        side_px += try o.step(l, bufs[dst].ptr, bufs[shown].ptr, vw, vh, y, ny, ground, sopts);
        side_px += try o.fillSide(l, bufs[dst].ptr, vw, vh, ny, extent, ground, sopts, ny > y);
        ssp.end();
        const t_sides = us.since(t_side);
        const step_us = t_band + t_pins + t_sides;
        total_us += step_us;
        band_us += t_band;
        pin_us += t_pins;
        side_us += t_sides;
        painted += r.pixels;
        moved += r.moved;
        shown = dst;
        y = ny;
        // The check: a whole paint, with no kept surfaces (dropping them
        // would make the next step render its filters afresh).
        var wopts = paintOptsWith(true);
        wopts.ink = inks;
        wopts.surfaces = null;
        _ = try web.scroll.paintWhole(l, .{ .dst = want.ptr, .src = want.ptr, .w = vw, .h = vh, .ground = ground }, y, wopts);
        var d: usize = 0;
        for (bufs[shown][m * vw .. (m + vh) * vw], want) |g, w| if (g != w) {
            d += 1;
        };
        if (d > 0) differ += 1;
        std.debug.print("webshot: perf: scroll step {d} to {d}: {d} us (band {d}, pinned layers {d}, sides {d}), {d} px painted in {d} rects, {d} moved, {d} kept{s}{s}{s}\n", .{ i + 1, @as(u64, @intFromFloat(y)), step_us, t_band, t_pins, t_sides, r.pixels, r.rects, r.moved, r.kept, if (r.whole) ", whole: " else "", if (r.whole) @tagName(r.why) else "", if (d > 0) ", DIFFERS from a whole paint" else "" });
    }
    if (i == 0) return;
    const ni: i64 = @intCast(i);
    std.debug.print("webshot: perf: a {d}-step scroll of {d} px steps: {d} us a step (the band {d}, pinned layers {d} for {d} px, the sides {d} for {d} px), {d} px painted and {d} moved a step of {d}; {d} steps differ from a whole paint\n", .{ i, step, @divTrunc(total_us, ni), @divTrunc(band_us, ni), @divTrunc(pin_us, ni), pin_px / i, @divTrunc(side_us, ni), side_px / i, painted / i, moved / i, vw * vh, differ });
    const named: i64 = @intCast(sprof.total() / 1000);
    std.debug.print("webshot: perf: its paint a step, us: {s}; the walk {d}; kept surfaces so far: {d} made, {d} composited\n", .{ describeProfile(&sprof, i, 1000), @divTrunc(@max(0, total_us - named), ni), surfaces.made, surfaces.hits });
}

/// Scrolling while the page is busy: the window moves the page's tile
/// (`web.scroll.Overdraw`) at once, three notches of 100 px, eased, and
/// the page catches up when its task ends — a band into the viewport and
/// one into the tile's side, then the side's missing rows filled. Timed
/// as each side does it; the viewport the window showed is checked
/// against the page's frame at the same place.
fn scrollBusyBench(l: *web.layout.Layout, vw: usize, vh: usize) !void {
    const Clock = std.Io.Clock;
    const us = struct {
        fn since(t: std.Io.Timestamp) i64 {
            return @intCast(@divTrunc(t.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_us));
        }
    };
    // The window's sizes (`shared.web.tileRows`, `layerRows`): one shared
    // buffer is a 1920x1200 scanout's pages at most.
    const bound_rows = 1920 * 1200 / vw;
    const m: usize = @min(@min(vh / 2, (1 << 20) / (2 * vw)), if (bound_rows > vh) (bound_rows - vh) / 2 else 0);
    const arows: usize = @min(vh, bound_rows / 2);
    const th = vh + 2 * m;
    const bufs = [2][]u32{ try gpa.alloc(u32, vw * th), try gpa.alloc(u32, vw * th) };
    const atlas = [2][]u32{ try gpa.alloc(u32, vw * arows), try gpa.alloc(u32, vw * arows) };
    const pins = try web.scroll.Pins.collect(gpa, l);
    const extent = l.get(l.root).h;
    const ground: u32 = (web.paint.rootBackground(l) orelse 0xffffff) & 0xffffff;
    var o: web.scroll.Overdraw = .{ .m = m };
    const t_frame = Clock.awake.now(io);
    _ = try web.scroll.paintWhole(l, .{ .dst = bufs[0].ptr + m * vw, .src = bufs[0].ptr + m * vw, .w = vw, .h = vh, .ground = ground }, 0, .{});
    const frame_us = us.since(t_frame);
    // The frame's pinned layers, then the sides without them.
    var built: web.scroll.Built = .{};
    const t_lay = Clock.awake.now(io);
    web.scroll.layersOf(l, &pins, vw, vh, m, 0, &built, vw, arows);
    try web.scroll.paintLayers(l, &built, bufs[0].ptr + m * vw, vw, vh, 0, web.scroll.Atlas.single(atlas[0].ptr, vw, arows), ground, .{ .ink = pins.ink });
    const lay_us = us.since(t_lay);
    const t_fill0 = Clock.awake.now(io);
    _ = try o.fill(l, bufs[0].ptr, vw, vh, 0, extent, ground, .{ .skip = built.skip(), .ink = pins.ink });
    const fill0_us = us.since(t_fill0);
    // The window: the viewport shown d rows on, composed with the layers
    // held (as `guipage.blit` does).
    const shown = try gpa.alloc(u32, vw * vh);
    const d: usize = @min(200, o.below -| 1);
    const layers: []const web.scroll.Layer = if (built.state == .valid) built.slice() else &.{};
    const comp: web.scroll.Compose = .{ .tile = bufs[0].ptr, .w = vw, .h = vh, .m = m, .above = o.above, .below = o.below, .ground = ground, .s0 = 0, .S = @floatFromInt(d), .layers = layers, .atlas = web.scroll.Atlas.single(atlas[0].ptr, vw, arows), .origins = built.origins[0..built.n_origins] };
    const t_move = Clock.awake.now(io);
    for (0..vh) |row| comp.row(row, shown[row * vw ..][0..vw]);
    const move_us = us.since(t_move);
    // The page, when its task is done: the step it was asked for, its
    // layers and sides with it.
    const t_step = Clock.awake.now(io);
    const fd: web.scroll.Frame = .{ .dst = bufs[1].ptr + m * vw, .src = bufs[0].ptr + m * vw, .w = vw, .h = vh, .ground = ground };
    const r = try web.scroll.scrollTo(l, &pins, fd, 0, @floatFromInt(d), .{});
    const step_us = us.since(t_step);
    const t_lstep = Clock.awake.now(io);
    var built2: web.scroll.Built = .{};
    web.scroll.layersOf(l, &pins, vw, vh, m, @floatFromInt(d), &built2, vw, arows);
    // Moved from the frame's (as the page's step does), else afresh.
    try web.scroll.buildLayers(l, &built2, bufs[1].ptr + m * vw, vw, vh, @floatFromInt(d), web.scroll.Atlas.single(atlas[1].ptr, vw, arows), ground, .{ .ink = pins.ink }, .{ .prior = .{ .built = &built, .atlas = web.scroll.Atlas.single(atlas[0].ptr, vw, arows) }, .same_layout = true });
    const lstep_us = us.since(t_lstep);
    const side_px = try o.step(l, bufs[1].ptr, bufs[0].ptr, vw, vh, 0, @floatFromInt(d), ground, .{ .skip = built2.skip(), .ink = pins.ink });
    var differ: usize = 0;
    for (shown, bufs[1][m * vw .. (m + vh) * vw]) |a, b| {
        inline for (.{ 16, 8, 0 }) |sh| {
            const x = @as(i32, @intCast((a >> sh) & 0xff)) - @as(i32, @intCast((b >> sh) & 0xff));
            if (@abs(x) > 3) {
                differ += 1;
                break;
            }
        }
    }
    std.debug.print("webshot: perf: scroll while busy: a tile of {d} rows each way, an atlas of {d} rows; the frame painted in {d} us, its {d} pinned layers ({s}{s}{s}) in {d} us ({d} px), its sides in {d} us; the window composed a move of {d} px in {d} us; the page's step {d} us ({d} px), its layers moved in {d} us ({d} px painted), its sides {d} px; {d} px of what the window composed differ from the page's own frame there\n", .{ m, arows, frame_us, built.n, @tagName(built.state), if (built.why.len > 0) ": " else "", built.why, lay_us, built.painted, fill0_us, d, move_us, step_us, r.pixels, lstep_us, built2.painted, side_px, differ });
}

/// The page's scripts (`runPageScripts`), kept for the benches that lay
/// out again after the pictures (WEBSHOT_TICKBENCH).
var script_ctx: ?*ScriptCtx = null;

/// Whether a frame (`view`, `vw` x `vh`) is what a whole paint at `y`
/// makes, pixel for pixel (`want` its scratch).
fn tickFrameRight(l: *const web.layout.Layout, ink: []const web.cull.Ink, view: []const u32, want: []u32, vw: usize, vh: usize, y: f64, ground: u32) !bool {
    var wo = paintOptsWith(true);
    wo.ink = ink;
    wo.surfaces = null;
    _ = try web.scroll.paintWhole(l, .{ .dst = want.ptr, .src = want.ptr, .w = vw, .h = vh, .ground = ground }, y, wo);
    return std.mem.eql(u32, view, want);
}

/// How a tick bench builds a step's pinned layers: as the page did until
/// 2026-12-20 (moved only when the layout is the one they were painted
/// from, else every translucent layer painted twice, over black and over
/// white, with all that is under each and a check of all of it), or kept
/// by what they hold (`buildLayers` with the layers before: a pin whose
/// content key is the same is copied, what is under each moved but where
/// the page's damage crosses it, one paint over a clear canvas for what
/// changed).
const TickMode = enum { before, kept };

/// WEBSHOT_TICKBENCH=JS (with scripts; tools/testdata/web/perf/ticking.html):
/// a scroll of `steps` steps of `step` px where, between every two, the
/// page's timers run `per` times — `JS` with `%d` the tick's number,
/// each laid out again (`ScriptCtx.layoutNow`, incrementally as the page
/// domain does) and painted where it changed (`web.damage`, else whole),
/// a frame each, as the page's loop shows them — and then the step: the
/// band (`scroll.scrollTo`), the pinned layers, the tile's sides. Each
/// part timed as the board's `that scroll's step, us` line says it; every
/// step's frame checked against a whole paint pixel for pixel, and its
/// layers against layers painted afresh at that place (the same pixels,
/// piece by piece).
fn tickBench(c: *ScriptCtx, js_fmt: []const u8, per: usize, steps: usize, step: f64, mode: TickMode) !void {
    const Clock = std.Io.Clock;
    const us = struct {
        fn since(t: std.Io.Timestamp) i64 {
            return @intCast(@divTrunc(t.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_us));
        }
    };
    c.force_layout = true;
    c.layoutNow();
    c.force_layout = false;
    var l = c.layout orelse return;
    const vw = c.vw;
    const vh = c.vh;
    var pins = try web.scroll.Pins.collect(gpa, l);
    const bound_rows = 1920 * 1200 / vw;
    const m: usize = @min(@min(vh / 2, (1 << 20) / (2 * vw)), if (bound_rows > vh) (bound_rows - vh) / 2 else 0);
    // The atlas: before, one buffer of both halves (600 rows a half at
    // 1920 wide); now as many rows as two views in segments of a buffer
    // each (`shared.web.layerRows`: 1,792 at 1920x902).
    const seg_rows = (2250 * 4096 / (4 * 2 * vw)) / 32 * 32;
    const arows: usize = if (std.c.getenv("WEBSHOT_TICK_AROWS")) |z| std.fmt.parseInt(usize, std.mem.span(z), 10) catch 600 else switch (mode) {
        .before => @min(vh, bound_rows / 2),
        .kept => @min(2 * vh, 4 * seg_rows) / 32 * 32,
    };
    const th = vh + 2 * m;
    const bufs = [2][]u32{ try gpa.alloc(u32, vw * th), try gpa.alloc(u32, vw * th) };
    const atl = [2][]u32{ try gpa.alloc(u32, vw * arows), try gpa.alloc(u32, vw * arows) };
    const fresh_atlas = try gpa.alloc(u32, vw * arows);
    const atlas = [2]web.scroll.Atlas{ web.scroll.Atlas.single(atl[0].ptr, vw, arows), web.scroll.Atlas.single(atl[1].ptr, vw, arows) };
    const want = try gpa.alloc(u32, vw * vh);
    var ground: u32 = (web.paint.rootBackground(l) orelse 0xffffff) & 0xffffff;
    var o: web.scroll.Overdraw = .{ .m = m };
    var opts = paintOptsWith(false);
    opts.ink = pins.ink;
    _ = try web.scroll.paintWhole(l, .{ .dst = bufs[0].ptr + m * vw, .src = bufs[0].ptr + m * vw, .w = vw, .h = vh, .ground = ground }, 0, opts);
    var held: web.scroll.Built = .{};
    web.scroll.layersOf(l, &pins, vw, vh, m, 0, &held, vw, arows);
    opts = paintOptsWith(true);
    opts.ink = pins.ink;
    try web.scroll.buildLayers(l, &held, bufs[0].ptr + m * vw, vw, vh, 0, atlas[0], ground, opts, .{ .once = mode == .kept });
    var held_half: usize = 0;
    {
        var nb: [160]u8 = undefined;
        for (held.fates[0..held.n_fates], 0..) |f, k| {
            const b = l.get(f.box);
            const desc = if (b.node) |nd| script.describeNode(l.doc, nd, &nb) else "(anonymous)";
            std.debug.print("webshot: tick: pinned {d} of {d}, {s} {d}x{d}: {s}{s}{s}\n", .{ k + 1, held.n_fates, desc, f.w, f.h, @tagName(f.what), if (f.why.len > 0) ": " else "", f.why });
        }
        // What the page would ask of the window for them (`makeLayers`).
        const need = web.scroll.atlasRowsOf(held.slice(), vw);
        std.debug.print("webshot: tick: the held layers pack into {d} rows a half (the page asks {d}: {d} KB for both halves)\n", .{ need, need + need / 4, (need + need / 4 + 31) / 32 * 32 * vw * 8 / 1024 });
    }
    opts = paintOptsWith(true);
    opts.ink = pins.ink;
    opts.skip = held.skip();
    _ = try o.fill(l, bufs[0].ptr, vw, vh, 0, l.get(l.root).h, ground, opts);
    var shown: usize = 0;
    var y: f64 = 0;
    // What changed since the held layers were painted (the page's
    // damage paints), for what is under them.
    var dmg: std.ArrayList(web.damage.Rect) = .empty;
    var dmg_whole = false;
    var tprof: web.paint.Profile = .{ .clock = clockNs };
    if (std.c.getenv("WEBSHOT_TICK_WHY") != null) web.damage.trace = struct {
        fn t(id: u32, why: u8, r: web.damage.Rect) void {
            if (why == 7 or why == 9) std.debug.print("webshot: tick: damage whole at box {d}: {d} ({d},{d},{d},{d})\n", .{ id, why, r.x0, r.y0, r.x1, r.y1 });
        }
    }.t;
    var tick: usize = 0;
    var t_total: i64 = 0;
    var t_band: i64 = 0;
    var t_pins: i64 = 0;
    var t_sides: i64 = 0;
    var t_frames: i64 = 0;
    var frames: usize = 0;
    var frames_whole: usize = 0;
    var frames_differ: usize = 0;
    var lay_px: usize = 0;
    var kept_pins: usize = 0;
    var painted_pins: usize = 0;
    var twice: usize = 0;
    var under_kept: usize = 0;
    var under_painted: usize = 0;
    var differ: usize = 0;
    var lay_differ: usize = 0;
    var not_valid: usize = 0;
    var i: usize = 0;
    while (i < steps) : (i += 1) {
        // The timers: each a change, a layout, a frame where it changed.
        for (0..per) |_| {
            tick += 1;
            const snap = try web.damage.snapshot(gpa, l, pins.ink);
            var jb: [256]u8 = undefined;
            const js_text = try std.fmt.bufPrint(&jb, "{s}({d})", .{ js_fmt, tick });
            _ = page.evalText(js_text, gpa);
            c.layoutNow();
            l = c.layout orelse return;
            pins = try web.scroll.Pins.collect(gpa, l);
            ground = (web.paint.rootBackground(l) orelse 0xffffff) & 0xffffff;
            var rs: web.damage.Rects = .{};
            const t_f = Clock.awake.now(io);
            const dst = shown ^ 1;
            var fo = paintOptsWith(false);
            fo.ink = pins.ink;
            const frame: web.scroll.Frame = .{ .dst = bufs[dst].ptr + m * vw, .src = bufs[shown].ptr + m * vw, .w = vw, .h = vh, .ground = ground };
            var under: web.damage.Rects = .{};
            var hb: [web.scroll.max_layers]web.layout.BoxId = undefined;
            if (web.damage.between(snap, l, pins.ink, &rs, false, .{ .scroll_y = y, .held = web.scroll.heldBoxes(l, &pins, &held, &hb), .under = &under })) |rects| {
                const r = try web.scroll.paintRects(l, frame, y, rects, fo);
                for (under.items[0..under.n]) |rc| try dmg.append(gpa, rc);
                o.cut(y, vh, rects);
                if (r.pixels == 0 and !r.whole) {
                    // Nothing on the screen changed: the frame shown
                    // stays (and must be right).
                    t_frames += us.since(t_f);
                    if (!try tickFrameRight(l, pins.ink, bufs[shown][m * vw .. (m + vh) * vw], want, vw, vh, y, ground)) frames_differ += 1;
                    continue;
                }
                if (r.whole) {
                    frames_whole += 1;
                    if (std.c.getenv("WEBSHOT_TICK_WHY") != null) std.debug.print("webshot: tick: frame whole: {s}, {d} rects\n", .{ @tagName(r.why), rects.len });
                }
                o.copyValid(bufs[dst].ptr, bufs[shown].ptr, vw, vh);
            } else {
                _ = try web.scroll.paintWhole(l, frame, y, fo);
                frames_whole += 1;
                if (std.c.getenv("WEBSHOT_TICK_WHY") != null) std.debug.print("webshot: tick: frame whole: the damage cannot say\n", .{});
                dmg_whole = true;
                o.above = 0;
                o.below = 0;
            }
            shown = dst;
            frames += 1;
            t_frames += us.since(t_f);
            // The frame shown between steps, against a whole paint.
            if (!try tickFrameRight(l, pins.ink, bufs[shown][m * vw .. (m + vh) * vw], want, vw, vh, y, ground)) frames_differ += 1;
        }
        // The step.
        const max_y = @max(0, @floor(l.get(l.root).h - @as(f64, @floatFromInt(vh))));
        const ny = @min(max_y, y + step);
        if (ny == y) break;
        const dst = shown ^ 1;
        surfaces.newStep();
        const t0 = Clock.awake.now(io);
        var so = paintOptsWith(true);
        so.ink = pins.ink;
        so.profile = &tprof;
        const r = try web.scroll.scrollTo(l, &pins, .{ .dst = bufs[dst].ptr + m * vw, .src = bufs[shown].ptr + m * vw, .w = vw, .h = vh, .ground = ground }, y, ny, so);
        _ = r;
        const tb = us.since(t0);
        const t1 = Clock.awake.now(io);
        const psp = web.paint.Profile.begin(&tprof, .pinned);
        var nb: web.scroll.Built = .{};
        web.scroll.layersOf(l, &pins, vw, vh, m, ny, &nb, vw, arows);
        var lo = paintOptsWith(true);
        lo.ink = pins.ink;
        // Not profiled by kind: the page's `stepLayers` is not, so its
        // "pinned layers" is the whole of their paint.
        switch (mode) {
            // Every step after a relayout: afresh, each layer twice.
            .before => try web.scroll.buildLayers(l, &nb, bufs[dst].ptr + m * vw, vw, vh, ny, atlas[dst], ground, lo, .{ .once = false }),
            .kept => try web.scroll.buildLayers(l, &nb, bufs[dst].ptr + m * vw, vw, vh, ny, atlas[dst], ground, lo, .{ .prior = .{ .built = &held, .atlas = atlas[held_half], .damage = dmg.items, .whole = dmg_whole }, .same_layout = per == 0 }),
        }
        psp.end();
        const tp = us.since(t1);
        if (nb.state != .valid) not_valid += 1;
        lay_px += nb.painted;
        kept_pins += nb.pins_kept;
        painted_pins += nb.pins_painted;
        twice += nb.twice;
        under_kept += nb.under_kept;
        under_painted += nb.under_painted;
        const t2 = Clock.awake.now(io);
        const ssp = web.paint.Profile.begin(&tprof, .sides);
        var sides_o = paintOptsWith(true);
        sides_o.ink = pins.ink;
        sides_o.skip = nb.skip();
        sides_o.profile = &tprof;
        _ = try o.step(l, bufs[dst].ptr, bufs[shown].ptr, vw, vh, y, ny, ground, sides_o);
        _ = try o.fillSide(l, bufs[dst].ptr, vw, vh, ny, l.get(l.root).h, ground, sides_o, ny > y);
        ssp.end();
        const ts = us.since(t2);
        t_band += tb;
        t_pins += tp;
        t_sides += ts;
        t_total += tb + tp + ts;
        if (nb.state == .valid) {
            held = nb;
            held_half = dst;
            dmg.clearRetainingCapacity();
            dmg_whole = false;
        }
        shown = dst;
        y = ny;
        // The frame, against a whole paint at this place.
        var wo = paintOptsWith(true);
        wo.ink = pins.ink;
        wo.surfaces = null;
        _ = try web.scroll.paintWhole(l, .{ .dst = want.ptr, .src = want.ptr, .w = vw, .h = vh, .ground = ground }, y, wo);
        var d: usize = 0;
        for (bufs[shown][m * vw .. (m + vh) * vw], want) |g, w| if (g != w) {
            d += 1;
        };
        if (d > 0) differ += 1;
        // The layers, against layers painted afresh here.
        if (nb.state == .valid) {
            var fb: web.scroll.Built = .{};
            web.scroll.layersOf(l, &pins, vw, vh, m, y, &fb, vw, arows);
            var fo = paintOptsWith(true);
            fo.ink = pins.ink;
            try web.scroll.buildLayers(l, &fb, bufs[shown].ptr + m * vw, vw, vh, y, web.scroll.Atlas.single(fresh_atlas.ptr, vw, arows), ground, fo, .{ .once = mode == .kept });
            var bad = false;
            for (fb.slice(), 0..) |ly, li| for (0..ly.pieces()) |piece| for (0..ly.pieceRows(piece)) |q| {
                const p0 = web.scroll.stripRow(fb.slice(), fb.origins[0..fb.n_origins], li, piece, q);
                const p1 = web.scroll.stripRow(nb.slice(), nb.origins[0..nb.n_origins], li, piece, q);
                if (!std.mem.eql(u32, fresh_atlas[p0[1] * vw + p0[0] ..][0..ly.w], atlas[dst].at(p1)[0..ly.w])) bad = true;
            };
            if (bad) lay_differ += 1;
        }
    }
    if (i == 0) return;
    const n: i64 = @intCast(i);
    const nu: usize = i;
    const T = web.paint.Profile.Cat;
    const per_us = struct {
        fn of(p: web.paint.Profile, cat: T, k: u64) u64 {
            return p.ticks[@intFromEnum(cat)] / 1000 / k;
        }
    };
    var paint_above: u64 = 0;
    for ([_]T{ .text, .pictures, .rounded, .gradients, .layers, .filters, .fills, .borders }) |cat| paint_above += per_us.of(tprof, cat, nu);
    std.debug.print("webshot: perf: tick ({s}, \"{s}\" {d} a step): {d} steps of {d} px, {d} frames between them ({d} whole) in {d} us each; a step {d} us: the band {d}, pinned layers {d}, the tile's sides {d}\n", .{ @tagName(mode), js_fmt, per, i, step, frames, frames_whole, if (frames > 0) @divTrunc(t_frames, @as(i64, @intCast(frames))) else 0, @divTrunc(t_total, n), @divTrunc(t_band, n), @divTrunc(t_pins, n), @divTrunc(t_sides, n) });
    std.debug.print("webshot: perf: tick ({s}): that scroll's step, us: the paint above {d}, gathering {d}, rows moved {d}, pinned layers {d}, the tile's sides {d}; the walk {d}\n", .{ @tagName(mode), paint_above, per_us.of(tprof, .gather, nu), per_us.of(tprof, .moves, nu), per_us.of(tprof, .pinned, nu), per_us.of(tprof, .sides, nu), @as(u64, @intCast(@max(0, @divTrunc(t_total, n)))) -| (tprof.total() / 1000 / nu) });
    std.debug.print("webshot: perf: tick ({s}): pinned layers a step: {d} px painted; translucent pins {d} kept, {d} painted ({d} twice); under them {d} px kept, {d} px painted; {d} steps' layers not held; {d} of {d} steps' frames differ from a whole paint ({d} of {d} frames between them), {d} steps' layers from layers painted afresh; pictures resampled {d} px a step\n", .{ @tagName(mode), lay_px / nu, kept_pins, painted_pins, twice, under_kept / nu, under_painted / nu, not_valid, differ, i, frames_differ, frames, lay_differ, tprof.scaled_px / nu });
}

// ------------------------------------------------------------ scripts

/// The page domain's script memory, sized as there (`user/webpage.zig`):
/// a site that runs out here runs out on the target.
var js_region: []align(16) u8 = &.{};
var js_meta_buf: []align(16) u8 = &.{};
var js_meta: mosslib.heapalloc.Allocator = undefined;

/// The bookkeeping heap's live bytes by request size (WEBSHOT_VERBOSE):
/// what a site's scripts keep there.
const MetaHisto = struct { count: usize = 0, bytes: usize = 0, live_count: usize = 0, live_bytes: usize = 0 };
var meta_histo: [40]MetaHisto = @splat(.{});
fn metaBucket(n: usize) usize {
    return @min(39, if (n == 0) 0 else std.math.log2_int_ceil(usize, n));
}
/// Live bytes by the callers that asked — the four frames above the
/// allocator, since the nearest is often the standard library's own
/// `rawAlloc` — for the top consumers to be named.
const site_frames = 4;
const Site = struct { ra: usize = 0, ras: [site_frames]usize = @splat(0), live: usize = 0, count: usize = 0 };
var meta_sites: [1 << 16]Site = @splat(.{});
var meta_unattributed: usize = 0;
/// The return addresses of the frames above the caller's, by the frame
/// pointer chain (kept in every build mode this tool uses).
fn captureFrames(out: []usize) void {
    @memset(out, 0);
    var fp: usize = @frameAddress();
    var n: usize = 0;
    var skip: usize = 1; // this function's own frame
    while (n < out.len and fp != 0) {
        const prev: usize = @as(*const usize, @ptrFromInt(fp)).*;
        const ra: usize = @as(*const usize, @ptrFromInt(fp + @sizeOf(usize))).*;
        if (ra == 0) break;
        if (skip > 0) {
            skip -= 1;
        } else {
            out[n] = ra;
            n += 1;
        }
        if (prev <= fp) break;
        fp = prev;
    }
}
fn siteOf(_: usize) ?*Site {
    var ras: [site_frames]usize = undefined;
    captureFrames(&ras);
    const key: usize = @truncate(std.hash.Wyhash.hash(0, std.mem.asBytes(&ras)) | 1);
    var i: usize = (key >> 4) % meta_sites.len;
    var n: usize = 0;
    while (n < meta_sites.len) : (n += 1) {
        const s = &meta_sites[i];
        if (s.ra == key) return s;
        if (s.ra == 0) {
            s.ra = key;
            s.ras = ras;
            return s;
        }
        i = (i + 1) % meta_sites.len;
    }
    return null;
}
fn dumpSite(s: *const Site) void {
    var n: usize = 0;
    while (n < site_frames and s.ras[n] != 0) n += 1;
    var addrs: [site_frames]usize = s.ras;
    const st: std.debug.StackTrace = .{ .return_addresses = addrs[0..n], .skipped = .none };
    std.debug.dumpStackTrace(&st);
}
/// The site a block came from, kept in a side table keyed by address
/// (the allocator's blocks have no room for it).
const Owner = struct { ptr: usize = 0, site: ?*Site = null, len: usize = 0 };
var meta_owners: [1 << 22]Owner = @splat(.{});
var meta_owners_used: usize = 0;
fn ownerSlot(ptr: usize) *Owner {
    var i: usize = (ptr >> 4) % meta_owners.len;
    while (meta_owners[i].ptr != 0 and meta_owners[i].ptr != ptr) i = (i + 1) % meta_owners.len;
    if (meta_owners[i].ptr == 0) meta_owners_used += 1;
    return &meta_owners[i];
}
var oom_sites_shown = false;
var meta_refusals: usize = 0;

/// The `n` allocation sites holding the most of the bookkeeping heap,
/// each named by its frames; the census goes on counting after.
fn dumpTopSites(n: usize) void {
    var done: [32]*Site = undefined;
    var shown: usize = 0;
    while (shown < @min(n, done.len)) : (shown += 1) {
        var best: ?*Site = null;
        for (&meta_sites) |*s| {
            if (s.ra == 0 or s.live == 0) continue;
            if (std.mem.indexOfScalar(*Site, done[0..shown], s) != null) continue;
            if (best == null or s.live > best.?.live) best = s;
        }
        const b = best orelse break;
        done[shown] = b;
        std.debug.print("webshot: scripts: meta site {d} KB live in {d} blocks from:\n", .{ b.live / 1024, b.count });
        dumpSite(b);
    }
}

fn metaAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const b = &meta_histo[metaBucket(len)];
    b.count += 1;
    b.bytes += len;
    b.live_count += 1;
    b.live_bytes += len;
    const p = js_meta.allocator().rawAlloc(len, alignment, ra) orelse {
        // The compile's arena asks again with smaller chunks: said for
        // the first few refusals, then counted.
        meta_refusals += 1;
        if (meta_refusals <= 4 or std.math.isPowerOfTwo(meta_refusals)) std.debug.print("webshot: scripts: meta refused {d} bytes (refusal {d}; live {d} KB, top {d} KB of {d})\n", .{ len, meta_refusals, js_meta.live / 1024, js_meta.top / 1024, js_meta_buf.len / 1024 });
        // WEBSHOT_OOMSITES=1: who holds the heap at the first refusal.
        if (std.c.getenv("WEBSHOT_OOMSITES") != null and !oom_sites_shown) {
            oom_sites_shown = true;
            dumpTopSites(12);
            std.debug.print("webshot: scripts: the refused allocation, from:\n", .{});
            std.debug.dumpCurrentStackTrace(.{});
        }
        return null;
    };
    if (meta_owners_used < meta_owners.len / 2) {
        if (siteOf(ra)) |s| {
            s.live += len;
            s.count += 1;
            const o = ownerSlot(@intFromPtr(p));
            o.* = .{ .ptr = @intFromPtr(p), .site = s, .len = len };
        } else meta_unattributed += len;
    } else meta_unattributed += len;
    return p;
}
fn metaForget(ptr: [*]u8) void {
    const o = ownerSlot(@intFromPtr(ptr));
    if (o.ptr == 0) return;
    if (o.site) |s| s.live -= o.len;
    o.site = null;
    // Kept as a tombstone (the probe never clears); a re-used address
    // takes the slot again.
    o.len = 0;
}
fn metaTrack(ptr: [*]u8, new_len: usize) void {
    const o = ownerSlot(@intFromPtr(ptr));
    if (o.ptr == 0) return;
    if (o.site) |s| s.live = s.live - o.len + new_len;
    o.len = new_len;
}
fn metaResize(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
    const ok = js_meta.allocator().rawResize(mem, alignment, new_len, ra);
    if (ok) {
        metaTrack(mem.ptr, new_len);
        const ob = &meta_histo[metaBucket(mem.len)];
        ob.live_count -= 1;
        ob.live_bytes -= mem.len;
        const nb = &meta_histo[metaBucket(new_len)];
        nb.live_count += 1;
        nb.live_bytes += new_len;
    }
    return ok;
}
fn metaRemap(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    const p = js_meta.allocator().rawRemap(mem, alignment, new_len, ra) orelse return null;
    metaTrack(mem.ptr, new_len);
    const ob = &meta_histo[metaBucket(mem.len)];
    ob.live_count -= 1;
    ob.live_bytes -= mem.len;
    const nb = &meta_histo[metaBucket(new_len)];
    nb.live_count += 1;
    nb.live_bytes += new_len;
    return p;
}
fn metaFree(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
    const b = &meta_histo[metaBucket(mem.len)];
    b.live_count -= 1;
    b.live_bytes -= mem.len;
    metaForget(mem.ptr);
    js_meta.allocator().rawFree(mem, alignment, ra);
}
const meta_vtable: std.mem.Allocator.VTable = .{ .alloc = metaAlloc, .resize = metaResize, .remap = metaRemap, .free = metaFree };
var meta_dummy: u8 = 0;
fn metaAllocator() std.mem.Allocator {
    return .{ .ptr = @ptrCast(&meta_dummy), .vtable = &meta_vtable };
}
var vm: js.vm.Vm = undefined;
var page: script.Page = undefined;
var fake_now: f64 = 0;

/// What the bindings' hooks lay out against: the current document,
/// re-cascaded and re-laid-out when a script changed it and asks.
const ScriptCtx = struct {
    doc: *dom.Document,
    ua: *const web.style.Sheet,
    env: web.style.Env,
    faces: *web.fonts.FaceFonts,
    vw: usize,
    vh: usize,
    styles: ?*web.style.Styles = null,
    layout: ?*web.layout.Layout = null,
    layouts: usize = 0,
    layout_ms: i64 = 0,
    /// The layouts' parts, in microseconds: reading the sheets, the
    /// cascade, the layout.
    sheets_us: i64 = 0,
    style_us: i64 = 0,
    layout_us: i64 = 0,
    sheet_cache: web.sheetcache.Cache,
    requests: usize = 0,
    errors: usize = 0,
    lines: usize = 0,
    /// The viewport's scroll (CSS pixels), and whether it moved since the
    /// observers were last updated.
    scroll_y: f64 = 0,
    scrolled: bool = false,
    obs_updates: usize = 0,
    obs_us: i64 = 0,
    obs_worst_us: i64 = 0,
    /// The cascade the styles were computed with (its rules bucketed and
    /// what its selectors depend on), and the sheet cache's generation it
    /// was built for: a restyle from them while the sheets stand.
    cascade: ?*web.style.Cascade = null,
    deps: web.invalidate.Deps = .{},
    cascade_gen: u32 = 0,
    sheet_list: web.invalidate.SheetList = .{},
    /// How the layouts went: from scratch, restyled and laid out again,
    /// restyled and kept (its boxes given the new styles), or nothing to
    /// do at all; and the elements restyled of those in the tree.
    inc: struct { full: usize = 0, relaid: usize = 0, kept: usize = 0, nothing: usize = 0, cascaded: usize = 0, total: usize = 0, checked: usize = 0, mismatched: usize = 0, laid_boxes: usize = 0, all_boxes: usize = 0, reused: usize = 0, fallbacks: [std.enums.values(web.layout.Fallback).len]usize = @splat(0), widest: usize = 0, widest_why: web.layout.Fallback = .none } = .{},
    /// The host's own reason to lay out again whatever the styles say (a
    /// picture's size arrived: WEBSHOT_PERF's case).
    force_layout: bool = false,

    /// A change the host makes itself (the element under the pointer),
    /// restyled with the scripts' at the next layout.
    extra: ?web.invalidate.Change = null,
    /// The last layout: its time (sheets, styles and layout), how it went
    /// and what it restyled and laid out (0 boxes: the layout was kept).
    last: struct { us: u64 = 0, style_us: u64 = 0, layout_us: u64 = 0, how: []const u8 = "", why: []const u8 = "", whole: bool = true, cascaded: usize = 0, total: usize = 0, boxes: usize = 0, of: usize = 0, reused: usize = 0, widest: usize = 0, widest_why: web.layout.Fallback = .none } = .{},
    merged: [script.max_invals + 1]web.invalidate.Change = undefined,

    fn changesNow(c: *ScriptCtx, took: bool) ?[]const web.invalidate.Change {
        const theirs: []const web.invalidate.Change = if (took) (page.takenChanges() orelse return null) else &.{};
        const e = c.extra orelse return theirs;
        @memcpy(c.merged[0..theirs.len], theirs);
        c.merged[theirs.len] = e;
        return c.merged[0 .. theirs.len + 1];
    }

    fn layoutNow(c: *ScriptCtx) void {
        const took = page.takeDirty();
        const dirty = took or c.extra != null or c.force_layout;
        if (dirty or c.layout == null) {
            defer c.extra = null;
            const sheets_dirty = page.takeSheetsDirty();
            const t1 = std.Io.Clock.awake.now(io);
            var dummy: u8 = 0;
            const loader: web.style.Loader = .{ .ctx = @ptrCast(&dummy), .fetch = sheetFetch };
            // The sheets as the page domain keeps them (`web.sheetcache`):
            // parsed once, filtered by the keys the changes brought;
            // WEBSHOT_NOCACHE=1 reads them all again each time, as the
            // page did before 2026-12-17 (to compare).
            const roots = page.takeKeyRoots();
            const nocache = std.c.getenv("WEBSHOT_NOCACHE") != null;
            const sheets = if (nocache)
                web.style.collectDocumentSheetsLoading(gpa, c.doc, c.env, c.ua.*, loader) catch return
            else
                c.sheet_cache.collect(gpa, c.doc, c.env, c.ua.*, loader, if (roots) |r| .{ .roots = r } else .all, sheets_dirty, null) catch return;
            const t2 = std.Io.Clock.awake.now(io);
            const images: web.layout.Images = .{ .ctx = @ptrCast(&dummy), .vtable = &images_vtable };
            // A restyle of what changed (`web.invalidate`, `style.restyle`)
            // while the sheets stand; WEBSHOT_NOINC=1 restyles and lays out
            // everything every time (as before 2026-12-18).
            const old_styles = c.styles;
            // The layout before, for the next to be made from
            // (`layout.layoutDocumentFrom`) — when the styles are
            // restyled from the ones it was made with, as the page domain
            // does (a whole restyle starts over there: its old styles are
            // gone); WEBSHOT_NOINC=1 and WEBSHOT_NOLAYINC=1 lay out from
            // scratch.
            const prev_layout: ?*web.layout.Layout = if (std.c.getenv("WEBSHOT_NOLAYINC") != null) null else c.layout;
            var plan: web.invalidate.Plan = .{ .full = true, .why = "the first" };
            var marks: []u8 = &.{};
            if (old_styles != null and c.layout != null and !nocache and std.c.getenv("WEBSHOT_NOINC") == null and c.cascade != null) {
                marks = gpa.alloc(u8, c.doc.nodes.len) catch return;
                @memset(marks, 0);
                // A new list of sheets: what it can restyle, against the
                // list the styles were made with, by the new list's rules.
                var diff: ?web.invalidate.SheetDiff = null;
                if (c.cascade_gen != c.sheet_cache.gen) {
                    diff = .{ .old = c.sheet_list, .new = sheets, .new_serials = c.sheet_cache.serials, .appeared = c.sheet_cache.appeared.items, .roots = roots };
                    c.rebuildCascade(sheets) catch return;
                }
                plan = web.invalidate.mark(&c.deps, c.doc, old_styles.?, c.changesNow(took), diff, marks);
            }
            const st = gpa.create(web.style.Styles) catch return;
            var changed: std.ArrayList(dom.NodeId) = .empty;
            var rs: web.style.RestyleStats = .{};
            if (plan.full) {
                if (c.cascade == null or c.cascade_gen != c.sheet_cache.gen or nocache) c.rebuildCascade(sheets) catch return;
                st.* = web.style.computeWith(gpa, c.doc, c.cascade.?, c.env) catch return;
            } else {
                st.* = web.style.restyle(gpa, c.doc, c.cascade.?, c.env, old_styles.?, marks, &changed, &rs) catch return;
                c.inc.cascaded += rs.cascaded;
                c.inc.total += rs.total;
            }
            const t3 = std.Io.Clock.awake.now(io);
            // The layout: again unless nothing that moves a box changed;
            // then the boxes take their new styles where they changed.
            var how: []const u8 = "laid out from scratch";
            var l: *web.layout.Layout = undefined;
            const moved: ?dom.NodeId = if (plan.full) null else web.invalidate.layoutChange(c.doc, old_styles.?, st, changed.items);
            const forced = c.force_layout;
            c.force_layout = false;
            if (!plan.full and !plan.layout and !plan.laysOut(st) and moved == null and !forced) {
                l = c.layout.?;
                const kept = if (changed.items.len == 0) blk: {
                    l.styles = st;
                    break :blk true;
                } else web.layout.restyleBoxes(l, old_styles.?, st) catch return;
                if (kept) {
                    how = if (changed.items.len == 0) "nothing to lay out" else "kept, its boxes restyled";
                    if (changed.items.len == 0) c.inc.nothing += 1 else c.inc.kept += 1;
                } else {
                    l = web.layout.layoutDocumentFrom(gpa, c.doc, st, c.faces.fonts(), images, @floatFromInt(c.vw), @floatFromInt(c.vh), prev_layout) catch return;
                    how = "laid out again (boxes not restyled in place)";
                    c.inc.relaid += 1;
                }
            } else {
                // A whole restyle is laid out from the layout before, as the
                // page domain does since 2026-12-20 (its styles made in a
                // fresh overlay); WEBSHOT_WHOLESCRATCH=1 lays it out from
                // scratch, as before, and WEBSHOT_NOINC=1 everything.
                const scratch_whole = plan.full and (nocache or std.c.getenv("WEBSHOT_NOINC") != null or std.c.getenv("WEBSHOT_WHOLESCRATCH") != null);
                const from: ?*web.layout.Layout = if (scratch_whole) null else prev_layout;
                l = web.layout.layoutDocumentFrom(gpa, c.doc, st, c.faces.fonts(), images, @floatFromInt(c.vw), @floatFromInt(c.vh), from) catch return;
                if (plan.full and from == null) c.inc.full += 1 else if (plan.full) {
                    c.inc.relaid += 1;
                    how = "a whole restyle, laid out from the layout before";
                } else {
                    c.inc.relaid += 1;
                    how = if (forced) "a picture's size arrived" else if (plan.layout) plan.layout_why else if (moved != null) "a style that moves a box" else "elements inserted where they show";
                }
            }
            const laid_now = l != c.layout;
            if (laid_now) {
                const s = &l.inc;
                c.inc.laid_boxes += l.boxes.len - s.reused_boxes;
                c.inc.all_boxes += l.boxes.len;
                c.inc.reused += s.reused;
                for (&c.inc.fallbacks, s.fallbacks) |*t, n| t.* += n;
                if (s.widest > c.inc.widest) {
                    c.inc.widest = s.widest;
                    c.inc.widest_why = s.widest_why;
                }
            }
            const t4 = std.Io.Clock.awake.now(io);
            // WEBSHOT_CHECKINC=1: the styles and the layout checked node for
            // node and box for box against ones made from scratch.
            if (std.c.getenv("WEBSHOT_CHECKINC") != null) c.checkAgainstFresh(sheets, st, l, images);
            // WEBSHOT_CHECKCACHE=1: the layout from the kept sheets
            // checked box by box against one from sheets read afresh.
            if (std.c.getenv("WEBSHOT_CHECKCACHE") != null) {
                const fresh = web.style.collectDocumentSheetsLoading(gpa, c.doc, c.env, c.ua.*, loader) catch return;
                const st2 = gpa.create(web.style.Styles) catch return;
                st2.* = web.style.compute(gpa, c.doc, fresh, c.env) catch return;
                const lb = web.layout.layoutDocumentWith(gpa, c.doc, st2, c.faces.fonts(), images, @floatFromInt(c.vw), @floatFromInt(c.vh)) catch return;
                var fb: [400]u8 = undefined;
                const d = web.layout.firstDifference(l, lb, &fb);
                std.debug.print("webshot: layout {d}: from kept sheets, {s}\n", .{ c.layouts + 1, d orelse "the same box for box as from fresh sheets" });
            }
            c.sheets_us += @intCast(@divTrunc(t1.durationTo(t2).nanoseconds, 1000));
            c.style_us += @intCast(@divTrunc(t2.durationTo(t3).nanoseconds, 1000));
            c.layout_us += @intCast(@divTrunc(t3.durationTo(t4).nanoseconds, 1000));
            // WEBSHOT_WHY=1: each layout's cause, as the page domain logs it.
            if (std.c.getenv("WEBSHOT_WHY") != null) {
                var wb: [320]u8 = undefined;
                var sb: [160]u8 = undefined;
                std.debug.print("webshot: layout {d} at {d} ms: sheets {d} us ({s}), style {d} us, layout {d} us; dirtied by {s}\n", .{ c.layouts + 1, @as(u64, @intFromFloat(fake_now)), @divTrunc(t1.durationTo(t2).nanoseconds, 1000), c.sheet_cache.last.describe(sheets_dirty, &sb), @divTrunc(t2.durationTo(t3).nanoseconds, 1000), @divTrunc(t3.durationTo(t4).nanoseconds, 1000), if (took) page.describeTaken(&wb) else if (c.extra != null) "the element under the pointer" else "nothing (the first)" });
                if (plan.full) {
                    std.debug.print("webshot:   restyled whole ({s}); laid out from scratch\n", .{plan.why});
                } else std.debug.print("webshot:   restyled {d} of {d} elements ({d} changed; {d} of {d} changes asked nothing; broadest {s}{s}{s}; the highest subtree at depth {d} for {s}); {s}\n", .{ rs.cascaded, rs.total, rs.changed, plan.inert, plan.changes, @tagName(plan.broadest), if (plan.why.len > 0) ": " else "", plan.why, plan.top_depth, plan.top_why, how });
                if (laid_now) {
                    var ib: [200]u8 = undefined;
                    std.debug.print("webshot:   {s}\n", .{web.layout.describeInc(l, &ib)});
                }
            }
            c.last = .{ .us = @intCast(@divTrunc(t1.durationTo(t4).nanoseconds, 1000)), .style_us = @intCast(@divTrunc(t2.durationTo(t3).nanoseconds, 1000)), .layout_us = @intCast(@divTrunc(t3.durationTo(t4).nanoseconds, 1000)), .how = how, .why = if (plan.full) plan.why else if (plan.top_why.len > 0) plan.top_why else plan.why, .whole = plan.full, .cascaded = rs.cascaded, .total = rs.total, .boxes = if (laid_now) l.boxes.len - l.inc.reused_boxes else 0, .of = l.boxes.len, .reused = if (laid_now) l.inc.reused else 0, .widest = if (laid_now) l.inc.widest else 0, .widest_why = if (laid_now) l.inc.widest_why else .none };
            c.styles = st;
            c.layout = l;
            applyElementScrolls(l);
            c.layouts += 1;
            c.layout_ms += @intCast(@divTrunc(t1.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms));
            // A page that reads its layout after every change pays a
            // layout for each: said as it goes, so a long run is legible.
            if (c.layouts % 50 == 0) std.debug.print("webshot: scripts: {d} layouts for script reads so far ({d} ms; page time {d} ms)\n", .{ c.layouts, c.layout_ms, @as(u64, @intFromFloat(fake_now)) });
        }
    }

    fn rebuildCascade(c: *ScriptCtx, sheets: []const web.style.Sheet) !void {
        const cas = try gpa.create(web.style.Cascade);
        cas.* = try web.style.Cascade.of(gpa, sheets);
        c.cascade = cas;
        c.deps = try web.invalidate.Deps.build(gpa, sheets);
        c.cascade_gen = c.sheet_cache.gen;
        c.sheet_list = try web.invalidate.SheetList.of(gpa, sheets, c.sheet_cache.serials);
    }

    /// The incremental result against a cascade and a layout from
    /// scratch: the first node or box that differs, said with both
    /// values (`WEBSHOT_CHECKINC`).
    fn checkAgainstFresh(c: *ScriptCtx, sheets: []const web.style.Sheet, st: *const web.style.Styles, l: *const web.layout.Layout, images: web.layout.Images) void {
        const fresh = gpa.create(web.style.Styles) catch return;
        fresh.* = web.style.compute(gpa, c.doc, sheets, c.env) catch return;
        c.inc.checked += 1;
        var w = c.doc.flatWalk(dom.document_id);
        while (w.next()) |id| {
            if (id == dom.document_id) continue;
            var bad = !web.style.computedEql(st.get(id), fresh.get(id));
            for ([_]web.style.PseudoElement{ .before, .after }) |pe| {
                const x = st.pseudoOf(id, pe);
                const y = fresh.pseudoOf(id, pe);
                if ((x == null) != (y == null) or (x != null and !web.style.computedEql(x.?, y.?))) bad = true;
            }
            if (bad) {
                var nb: [120]u8 = undefined;
                const a = st.get(id);
                const b = fresh.get(id);
                std.debug.print("webshot: layout {d}: INCREMENTAL MISMATCH: the style of node {d} {s}: display {s} against {s}, colour {d},{d},{d} against {d},{d},{d}, width {any} against {any}\n", .{ c.layouts + 1, id, script.describeNode(c.doc, id, &nb), @tagName(a.display), @tagName(b.display), a.color.r, a.color.g, a.color.b, b.color.r, b.color.g, b.color.b, a.width, b.width });
                c.inc.mismatched += 1;
                return;
            }
        }
        const lb = web.layout.layoutDocumentWith(gpa, c.doc, fresh, c.faces.fonts(), images, @floatFromInt(c.vw), @floatFromInt(c.vh)) catch return;
        var fb: [400]u8 = undefined;
        if (web.layout.firstDifference(l, lb, &fb)) |d| {
            std.debug.print("webshot: layout {d}: INCREMENTAL MISMATCH: {s}\n", .{ c.layouts + 1, d });
            c.inc.mismatched += 1;
        }
    }
};

fn ctxOf(ctx: *anyopaque) *ScriptCtx {
    return @ptrCast(@alignCast(ctx));
}

fn scriptLog(ctx: *anyopaque, level: script.Level, text: []const u8) void {
    const c = ctxOf(ctx);
    c.lines += 1;
    if (level == .err) c.errors += 1;
    std.debug.print("webshot: script {s} [meta {d} KB, heap {d} KB]: {s}\n", .{ switch (level) {
        .log => "console",
        .warn => "warn",
        .err => "error",
    }, js_meta.live / 1024, vm.heap.live_bytes / 1024, text[0..@min(text.len, 400)] });
}

fn scriptFetch(_: *anyopaque, abs_url: []const u8) ?[]const u8 {
    const f = fetch(abs_url) orelse return null;
    if (f.status >= 400) return null;
    return web.encoding.decode(gpa, web.encoding.detect(f.body, f.content_type), f.body) catch null;
}

fn scriptRequest(ctx: *anyopaque, a: std.mem.Allocator, abs_url: []const u8, post: bool, body: []const u8, origin: []const u8, out: *script.Response) bool {
    _ = post;
    _ = body;
    _ = origin;
    ctxOf(ctx).requests += 1;
    const f = fetch(abs_url) orelse {
        out.refused = "network";
        return false;
    };
    out.status = @intCast(@min(f.status, 999));
    out.url = a.dupe(u8, f.url) catch return false;
    out.content_type = a.dupe(u8, f.content_type) catch return false;
    out.body = a.dupe(u8, f.body) catch return false;
    return true;
}

fn scriptRect(ctx: *anyopaque, id: dom.NodeId) ?[4]f64 {
    const c = ctxOf(ctx);
    c.layoutNow();
    const l = c.layout orelse return null;
    var have = false;
    var r: [4]f64 = .{ 0, 0, 0, 0 };
    for (0..l.boxes.len) |i| {
        const b = l.boxes.get(i);
        if (b.node != id) continue;
        switch (b.kind) {
            .inline_box, .text => {
                for (0..l.fragments.len) |fi| {
                    const f = l.fragments.get(fi);
                    if (f.dead or f.box != @as(web.layout.BoxId, @intCast(i))) continue;
                    r = if (have) union4(r, .{ f.x, f.y, f.w, f.h }) else .{ f.x, f.y, f.w, f.h };
                    have = true;
                }
                if (web.layout.hoistedRect(l, @intCast(i))) |h| {
                    r = if (have) union4(r, h) else h;
                    have = true;
                }
            },
            else => {
                r = if (have) union4(r, .{ b.x, b.y, b.w, b.h }) else .{ b.x, b.y, b.w, b.h };
                have = true;
            },
        }
    }
    if (!have) return null;
    // Through any transform, and moved by the scroll containers it is
    // in (their own offsets, a sticky box's), as `getBoundingClientRect`
    // gives it.
    for (0..l.boxes.len) |i| if (l.boxes.get(i).node == id) {
        var t = web.layout.transformedRect(l, @intCast(i), r);
        t[0] += web.layout.flowOffsetX(l, @intCast(i));
        t[1] += web.layout.flowOffset(l, @intCast(i), c.scroll_y * zoom);
        return t;
    };
    return r;
}

fn union4(a: [4]f64, b: [4]f64) [4]f64 {
    const x0 = @min(a[0], b[0]);
    const y0 = @min(a[1], b[1]);
    const x1 = @max(a[0] + a[2], b[0] + b[2]);
    const y1 = @max(a[1] + a[3], b[1] + b[3]);
    return .{ x0, y0, x1 - x0, y1 - y0 };
}

/// The containers a script scrolled (`scrollLeft`, `scrollTop`,
/// `scrollTo`, `scrollIntoView`), as the page domain keeps them
/// (`user/webpage.zig` `ContainerScroll`), set on each layout's boxes.
var el_scrolls: [64]struct { node: dom.NodeId, at: [2]f64 } = undefined;
var n_el_scrolls: usize = 0;

fn applyElementScrolls(l: *web.layout.Layout) void {
    for (el_scrolls[0..n_el_scrolls]) |*s| {
        const bid = principalBox(l, s.node) orelse continue;
        s.at[0] = @min(s.at[0], web.layout.scrollMaxX(l, bid));
        s.at[1] = @min(s.at[1], web.layout.scrollMax(l, bid));
        l.box(bid).scroll_left = s.at[0];
        l.box(bid).scroll_top = s.at[1];
        if (s.at[0] > 0 or s.at[1] > 0) l.has_scrolled = true;
    }
}

fn principalBox(l: *const web.layout.Layout, node: dom.NodeId) ?web.layout.BoxId {
    for (0..l.boxes.len) |i| {
        const b = l.boxes.get(i);
        if (b.node == node and b.kind != .text and b.kind != .inline_box and b.laid_out) return @intCast(i);
    }
    return null;
}

fn elementScrollAxis(ctx: *anyopaque, id: dom.NodeId, set: ?f64, axis: u1) f64 {
    const c = ctxOf(ctx);
    var at: ?*[2]f64 = null;
    for (el_scrolls[0..n_el_scrolls]) |*s| if (s.node == id) {
        at = &s.at;
    };
    if (set) |v| {
        c.layoutNow();
        const l = c.layout orelse return 0;
        const bid = principalBox(l, id) orelse return 0;
        if (!web.layout.scrollsOn(l.get(bid), axis, false)) return 0;
        if (at == null) {
            if (n_el_scrolls == el_scrolls.len) return 0;
            el_scrolls[n_el_scrolls] = .{ .node = id, .at = .{ 0, 0 } };
            at = &el_scrolls[n_el_scrolls].at;
            n_el_scrolls += 1;
        }
        const max = if (axis == 0) web.layout.scrollMaxX(l, bid) else web.layout.scrollMax(l, bid);
        at.?[axis] = @floor(@min(max, @max(0, web.layout.snapScroll(l, bid, axis, at.?[axis], v * zoom, 0))));
        applyElementScrolls(l);
    }
    return if (at) |a| a[axis] / zoom else 0;
}

fn scriptElementScroll(ctx: *anyopaque, id: dom.NodeId, set: ?f64) f64 {
    return elementScrollAxis(ctx, id, set, 1);
}

fn scriptElementScrollX(ctx: *anyopaque, id: dom.NodeId, set: ?f64) f64 {
    return elementScrollAxis(ctx, id, set, 0);
}

fn scriptScrollSize(ctx: *anyopaque, id: dom.NodeId) ?[2]f64 {
    const c = ctxOf(ctx);
    c.layoutNow();
    const l = c.layout orelse return null;
    const bid = principalBox(l, id) orelse return null;
    if (!web.layout.clipsOverflow(l.get(bid))) return null;
    return .{ web.layout.scrollExtentX(l, bid) / zoom, web.layout.scrollExtent(l, bid) / zoom };
}

/// Where the observed elements' boxes are in the current layout.
var box_cache: web.boxes.Cache = .{};

fn scriptBoxes(ctx: *anyopaque, q: []const script.BoxQuery, out: []script.BoxAnswer) void {
    const c = ctxOf(ctx);
    c.layoutNow();
    const l = c.layout orelse return;
    box_cache.answer(gpa, l, c.layouts, .{ .scroll_y = c.scroll_y * zoom, .scale = zoom, .width = @as(f64, @floatFromInt(c.vw)) / zoom, .height = @as(f64, @floatFromInt(c.vh)) / zoom }, q, out);
}

/// A rendering opportunity for the observers, as the page domain makes
/// one after a command that laid out or scrolled: taken when an observer
/// has a target and the page changed, scrolled or asked. True when taken.
fn observerFrame(c: *ScriptCtx) bool {
    if (!page.observing()) return false;
    if (!page.observersWanted() and !page.dirty and !c.scrolled) return false;
    c.scrolled = false;
    c.layoutNow();
    const t0 = std.Io.Clock.awake.now(io);
    page.updateObservers();
    const us: i64 = @intCast(@divTrunc(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_us));
    c.obs_updates += 1;
    c.obs_us += us;
    c.obs_worst_us = @max(c.obs_worst_us, us);
    return true;
}

/// Run the timers on the fake clock until `end` (page time) or the page
/// is quiet, with a rendering opportunity for the observers at most once
/// per `frame_ms`.
fn settleTo(c: *ScriptCtx, end: f64, max_ticks: usize, ticks: *usize, frame_ms: f64) void {
    var next_frame: f64 = fake_now;
    while (true) : (ticks.* += 1) {
        if (fake_now >= next_frame or page.nextDue() == null) {
            if (observerFrame(c)) next_frame = fake_now + frame_ms;
        }
        const due = page.nextDue() orelse break;
        const at = @max(fake_now + 1, due);
        if (at > end or ticks.* > max_ticks) break;
        fake_now = at;
        _ = page.runDue(at);
    }
}

/// A picture's natural size, as the page domain answers it
/// (`scriptNatural`): the store's, or the decoded bitmap's.
fn scriptNatural(_: *anyopaque, id: dom.NodeId) ?[2]f64 {
    for (pictures.items) |p| if (p.node == id) {
        if (p.pic) |i| return if (store) |*st| st.pics[i].size else null;
        const bm = p.bm orelse return null;
        return bm.size orelse .{ @as(f64, @floatFromInt(bm.w)) / bm.density, @as(f64, @floatFromInt(bm.h)) / bm.density };
    };
    return null;
}

fn scriptComputed(ctx: *anyopaque, id: dom.NodeId, name: []const u8, buf: []u8) ?[]const u8 {
    const c = ctxOf(ctx);
    c.layoutNow();
    const st = c.styles orelse return null;
    if (id >= st.computed.len) return null;
    return web.style.propertyText(st.get(id), name, buf);
}

fn scriptComputedPseudo(ctx: *anyopaque, id: dom.NodeId, pe: u8, name: []const u8, buf: []u8) ?[]const u8 {
    const c = ctxOf(ctx);
    c.layoutNow();
    const st = c.styles orelse return null;
    if (id >= st.computed.len) return null;
    return web.style.pseudoPropertyText(st, id, @enumFromInt(pe), name, buf);
}

fn scriptNavigate(_: *anyopaque, abs_url: []const u8) void {
    std.debug.print("webshot: script navigates to {s} (not followed)\n", .{abs_url});
}

fn scriptScratch(_: *anyopaque) std.mem.Allocator {
    return gpa;
}

/// Each script element's fetch, compile and run, as the page domain logs
/// them (in the host's milliseconds).
fn scriptRan(_: *anyopaque, name: []const u8, t: script.ScriptTimes) void {
    std.debug.print("webshot: script {s} ({d} KB): fetch {d} ms, compile {d}, run {d}\n", .{ name[0..@min(name.len, 100)], t.bytes / 1024, t.fetch_ms, t.compile_ms, t.run_ms });
    // WEBSHOT_PROFILE: the script's own profile when it took long
    // enough (WEBSHOT_PROFILE_MS, 20 by default).
    if (prof) |*p| if (t.compile_ms + t.run_ms >= prof_ms) {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        p.report(&vm, &aw.writer, .window, 12) catch {};
        std.debug.print("{s}", .{aw.written()});
    };
}

/// `WEBSHOT_PROFILE=1`: the engine's profiler over the load (per script
/// in `scriptRan`, the whole load at the end).
var prof: ?js.profile.Profiler = null;
var prof_ms: u64 = 20;

fn profClock() u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

/// The wall clock for the page host's setup line (the page's own clock is faked).
fn hostClock() u64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn scriptNow() f64 {
    return fake_now;
}

/// The page's time of day (`Date`): the wall clock when the run began
/// (or WEBSHOT_NOW, Unix milliseconds, for a run that must be the same
/// tomorrow) plus the fake clock's page time.
var wall_start: f64 = 0;
fn scriptWall() f64 {
    return wall_start + fake_now;
}

/// Run the document's scripts and settle their timers, as the page
/// domain does after parsing, then report.
fn runPageScripts(doc: *dom.Document, ua: *const web.style.Sheet, env: web.style.Env, faces: *web.fonts.FaceFonts, vw: usize, vh: usize) !void {
    const settle_ms: f64 = if (std.c.getenv("WEBSHOT_SETTLE")) |v| @floatFromInt(try std.fmt.parseInt(u32, std.mem.span(v), 10)) else 3000;
    // On the heap and kept: the page keeps a pointer to it, and the tick
    // bench (WEBSHOT_TICKBENCH) lays out with it after the pictures.
    const ctx = try gpa.create(ScriptCtx);
    ctx.* = .{ .doc = doc, .ua = ua, .env = env, .faces = faces, .vw = vw, .vh = vh, .sheet_cache = web.sheetcache.Cache.init(gpa) };
    script_ctx = ctx;
    // WEBSHOT_META_MB / WEBSHOT_HEAP_MB: the bookkeeping and cell heaps'
    // sizes (the page's: 32 and 16).
    const meta_mb: usize = if (std.c.getenv("WEBSHOT_META_MB")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 32;
    const heap_mb: usize = if (std.c.getenv("WEBSHOT_HEAP_MB")) |v| try std.fmt.parseInt(usize, std.mem.span(v), 10) else 24;
    js_meta_buf = try gpa.alignedAlloc(u8, .@"16", meta_mb << 20);
    js_region = try gpa.alignedAlloc(u8, .@"16", heap_mb << 20);
    js_meta = mosslib.heapalloc.Allocator.init(js_meta_buf);
    const meta = metaAllocator();
    // A budget (backward jumps and calls), so a script that never ends
    // names itself instead of running the tool forever: `WEBSHOT_BUDGET`
    // in millions, 300 by default.
    const steps_mb: u64 = if (std.c.getenv("WEBSHOT_BUDGET")) |v| std.fmt.parseInt(u64, std.mem.span(v), 10) catch 300 else 300;
    defer vm.step_limit = std.math.maxInt(u64);
    vm.initWith(js_region, meta, .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = js_meta_buf.len / 8 }) catch {
        std.debug.print("webshot: the script engine did not fit its heap\n", .{});
        return;
    };
    vm.host_now = scriptNow;
    vm.host_wall = scriptWall;
    wall_start = if (std.c.getenv("WEBSHOT_NOW")) |v| try std.fmt.parseFloat(f64, std.mem.span(v)) else @floatFromInt(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    // WEBSHOT_NOSCAN=1: the collector without the native-stack scan (to
    // see what the scan keeps alive; unsafe under natives).
    if (std.c.getenv("WEBSHOT_NOSCAN") != null) vm.heap.stack_hi = 0;
    vm.step_limit = steps_mb * 1_000_000;
    if (std.c.getenv("WEBSHOT_PROFILE") != null) {
        const us: u64 = if (std.c.getenv("WEBSHOT_PROFILE_US")) |v| std.fmt.parseInt(u64, std.mem.span(v), 10) catch 100 else 100;
        if (std.c.getenv("WEBSHOT_PROFILE_MS")) |v| prof_ms = std.fmt.parseInt(u64, std.mem.span(v), 10) catch 20;
        prof = js.profile.Profiler.init(gpa, profClock, us * 1000);
        prof.?.count_ics = std.c.getenv("WEBSHOT_PROFILE_ICS") != null;
        js.interp.count_ics = prof.?.count_ics;
        js.interp.slow_dispatch = prof.?.count_ics;
        prof.?.attach(&vm);
    }
    defer if (prof) |*p| {
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        std.debug.print("webshot: the whole load's profile:\n", .{});
        p.report(&vm, &aw.writer, .all, 30) catch {};
        std.debug.print("{s}", .{aw.written()});
        js.profile.Profiler.detach(&vm);
        p.deinit();
        prof = null;
    };
    page.init(&vm, doc, meta, .{ .ctx = @ptrCast(ctx), .log = scriptLog, .fetch = scriptFetch, .rect = scriptRect, .natural = scriptNatural, .computed = scriptComputed, .computed_pseudo = scriptComputedPseudo, .boxes = scriptBoxes, .request = scriptRequest, .navigate = scriptNavigate, .element_scroll = scriptElementScroll, .element_scroll_x = scriptElementScrollX, .scroll_size = scriptScrollSize, .ua_sheet = ua, .scratch = scriptScratch, .clock = hostClock, .ran = scriptRan }) catch {
        std.debug.print("webshot: the bindings did not fit\n", .{});
        return;
    };
    page.verbose = std.c.getenv("WEBSHOT_VERBOSE") != null;
    page.setViewport(@intCast(vw), @intCast(vh));
    const href = try page_base.href(gpa);
    try page.setUrl(href);
    if (std.c.getenv("WEBSHOT_PROBE") != null) {
        var k: usize = 0;
        while (k < 5) : (k += 1) {
            const a0 = std.Io.Clock.awake.now(io);
            page.runSource("var __p = 1;", "probe");
            const a1 = std.Io.Clock.awake.now(io);
            std.debug.print("webshot: probe compile+run {d} us\n", .{@divTrunc(a0.durationTo(a1).nanoseconds, 1000)});
        }
    }
    const t0 = std.Io.Clock.awake.now(io);
    // As the page domain runs them: the parser-blocking scripts before
    // the first paint, then each task of the load (a deferred, async or
    // module script, DOMContentLoaded, load) with input between.
    page.beginScripts();
    const t_blocking = std.Io.Clock.awake.now(io);
    var load_tasks: usize = 0;
    var longest_ms: i96 = 0;
    var longest_name: []const u8 = "";
    while (true) {
        const a = std.Io.Clock.awake.now(io);
        if (!page.runLoadTask()) break;
        load_tasks += 1;
        const ms = @divTrunc(a.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms);
        if (ms > longest_ms) {
            longest_ms = ms;
            longest_name = page.last_task_name;
        }
    }
    const t_run = std.Io.Clock.awake.now(io);
    std.debug.print("webshot: scripts before the first paint (parser-blocking) {d} ms; then {d} load tasks in {d} ms, the longest {d} ms ({s})\n", .{ @divTrunc(t0.durationTo(t_blocking).nanoseconds, std.time.ns_per_ms), load_tasks, @divTrunc(t_blocking.durationTo(t_run).nanoseconds, std.time.ns_per_ms), longest_ms, longest_name });
    // The clock is ours: jump to each due time, as the drill does,
    // until the page is quiet or the settle budget is spent.
    var ticks: usize = 0;
    var last_report: f64 = 0;
    const frame_ms: f64 = if (std.c.getenv("WEBSHOT_FRAME_MS")) |v| @floatFromInt(std.fmt.parseInt(u32, std.mem.span(v), 10) catch 100) else 100;
    var next_frame: f64 = 0;
    // WEBSHOT_TASKS=1: the settle one task a turn, each timed (the
    // longest the page would not look at its input).
    const per_task = std.c.getenv("WEBSHOT_TASKS") != null;
    var settle_tasks: usize = 0;
    var settle_long: usize = 0;
    var settle_longest: i96 = 0;
    var settle_longest_name: []const u8 = "";
    defer if (per_task) std.debug.print("webshot: settle: {d} tasks, {d} of 50 ms or more, the longest {d} ms ({s})\n", .{ settle_tasks, settle_long, settle_longest, settle_longest_name });
    while (true) : (ticks += 1) {
        // The observers' rendering opportunity (see `observerFrame`).
        if (fake_now >= next_frame or page.nextDue() == null) {
            if (observerFrame(ctx)) next_frame = fake_now + frame_ms;
        }
        const due = page.nextDue() orelse break;
        const at = @max(fake_now + 1, due);
        if (at > settle_ms or ticks > 20_000) break;
        fake_now = at;
        if (per_task) {
            // One task a turn, as the page domain's loop takes them with
            // its input between (its budget cuts after the first here,
            // where the clock stands still); each timed.
            const a = std.Io.Clock.awake.now(io);
            _ = page.runDueUntil(at, at);
            const ms = @divTrunc(a.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms);
            settle_tasks += 1;
            if (ms >= 50) settle_long += 1;
            if (ms > settle_longest) {
                settle_longest = ms;
                settle_longest_name = page.last_task_name;
            }
        } else _ = page.runDue(at);
        if (fake_now - last_report >= 1000) {
            last_report = fake_now;
            std.debug.print("webshot: scripts: {d} ms of page time, {d} timers pending, heap {d} KB, meta {d} KB\n", .{ @as(u64, @intFromFloat(fake_now)), page.pendingTimers(), vm.heap.live_bytes / 1024, js_meta.live / 1024 });
        }
    }
    // WEBSHOT_CLICK=x,y: then a click there, as the page domain gives
    // one (the element `hitTest` finds, the script's `click` event), and
    // the timers settled again for as long.
    if (std.c.getenv("WEBSHOT_CLICK")) |cz| {
        const at = std.mem.span(cz);
        const comma = std.mem.indexOfScalar(u8, at, ',') orelse 0;
        // WEBSHOT_CLICKS=N: the click N times, each after the last settled
        // (twice: the portal's list opened and closed again).
        const clicks: usize = if (std.c.getenv("WEBSHOT_CLICKS")) |v| std.fmt.parseInt(usize, std.mem.span(v), 10) catch 1 else 1;
        for (0..clicks) |_| {
            var cx = std.fmt.parseFloat(f64, at[0..comma]) catch 0;
            var cy = std.fmt.parseFloat(f64, at[comma + 1 ..]) catch 0;
            ctx.layout = null;
            ctx.layoutNow();
            // WEBSHOT_CLICK=#id: at the centre of that element's box, where
            // `tools/webref` has Chrome's pointer press (the hit test still
            // decides what is clicked).
            if (at.len > 1 and at[0] == '#') if (elementById(doc, at[1..])) |el| if (scriptRect(@ptrCast(ctx), el)) |r| {
                cx = r[0] + r[2] / 2;
                cy = r[1] + r[3] / 2;
            };
            if (ctx.layout) |cl| if (web.layout.hitTest(cl, cx, cy, 0)) |hit| {
                const n = doc.get(hit);
                std.debug.print("webshot: click at {d},{d} hits <{s} class=\"{s}\" id=\"{s}\">\n", .{ cx, cy, n.name, doc.getAttr(hit, "class") orelse "", doc.getAttr(hit, "id") orelse "" });
                const go_on = page.click(hit);
                std.debug.print("webshot: click default {s}\n", .{if (go_on) "goes on" else "prevented"});
                settleTo(ctx, fake_now + settle_ms, 40_000, &ticks, frame_ms);
            } else std.debug.print("webshot: click at {d},{d} hits nothing\n", .{ cx, cy });
        }
    }
    // WEBSHOT_SCROLLTO=Y[,Y…]: the viewport scrolled to each Y in turn,
    // the timers settled after each (what an infinite feed loads).
    if (std.c.getenv("WEBSHOT_SCROLLTO")) |sz| {
        var it = std.mem.tokenizeScalar(u8, std.mem.span(sz), ',');
        while (it.next()) |ys| {
            const y = std.fmt.parseFloat(f64, ys) catch continue;
            ctx.scroll_y = y;
            ctx.scrolled = true;
            page.setScroll(0, y);
            settleTo(ctx, fake_now + settle_ms, ticks + 20_000, &ticks, frame_ms);
            std.debug.print("webshot: scrolled to {d}: {d} nodes, {d} observed targets\n", .{ y, doc.nodes.len, page.obs.targets });
        }
    }
    // WEBSHOT_IDLE_S=N: the page left alone N seconds of page time, its
    // timers, animation frames and observers running as the page
    // domain's would, the heaps said every tenth of the way (the board's
    // document heap doubled in a minute of this with no node added).
    if (std.c.getenv("WEBSHOT_IDLE_S")) |iz| {
        const secs = std.fmt.parseInt(usize, std.mem.span(iz), 10) catch 0;
        const step: f64 = @as(f64, @floatFromInt(secs)) * 100;
        var k: usize = 0;
        while (k < 10) : (k += 1) {
            settleTo(ctx, fake_now + step, ticks + 200_000, &ticks, frame_ms);
            var rb: [600]u8 = undefined;
            std.debug.print("webshot: idle {d} ms: {d} nodes, {d} layouts, sheet cache {d} KB, cells {d} KB live, bookkeeping {s}\n", .{ @as(usize, @intFromFloat(step)) * (k + 1), doc.nodes.len, ctx.layouts, ctx.sheet_cache.bytes() / 1024, vm.heap.live_bytes / 1024, js_meta.report(&rb) });
        }
    }
    if (ctx.obs_updates > 0) std.debug.print("webshot: observers: {d} updates for {d} targets, {d} us each (worst {d}), {d} passes over the boxes in {d} layouts\n", .{ ctx.obs_updates, page.obs.targets, @divTrunc(ctx.obs_us, @as(i64, @intCast(ctx.obs_updates))), ctx.obs_worst_us, box_cache.passes, ctx.layouts });
    // WEBSHOT_EVAL=EXPR: what the page's scripts concluded, asked once
    // they have settled (an expression, its value printed as text).
    if (std.c.getenv("WEBSHOT_PERF") != null) perfScenarios(ctx);
    if (std.c.getenv("WEBSHOT_STREAM")) |n| streamScenario(ctx, std.mem.span(n));
    if (std.c.getenv("WEBSHOT_LAYOUTMEM") != null) layoutMemory(ctx);
    if (std.c.getenv("WEBSHOT_EVAL")) |ez| {
        const out = page.evalText(std.mem.span(ez), gpa) orelse std.fmt.allocPrint(gpa, "(did not compile: {s})", .{js.compiler.last_error}) catch "(did not compile)";
        std.debug.print("webshot: eval: {s}\n", .{out});
    }
    // WEBSHOT_CENSUS=1: what the cell heap holds, by kind (`Vm.census`),
    // and per node of the document in its tree.
    if (std.c.getenv("WEBSHOT_CENSUS") != null) {
        const csus = try gpa.create(js.heap.Census);
        defer gpa.destroy(csus);
        vm.census(csus);
        defer csus.deinit();
        var in_tree: usize = 0;
        var id: u32 = 0;
        while (id < doc.nodes.len) : (id += 1) {
            if (!doc.get(id).flags.freed and doc.isConnected(id)) in_tree += 1;
        }
        std.debug.print("webshot: census: {d} nodes in the tree; {d} cells, {d} bytes of cells a node\n", .{ in_tree, csus.total_cells / @max(in_tree, 1), csus.total_bytes / @max(in_tree, 1) });
        csus.lines(30, @as(u8, 0), struct {
            fn say(_: u8, text: []const u8) void {
                std.debug.print("webshot: {s}\n", .{text});
            }
        }.say);
    }
    const t_settle = std.Io.Clock.awake.now(io);
    var rbuf: [1024]u8 = undefined;
    std.debug.print("webshot: scripts: meta {s}; cell heap {s}\n", .{ js_meta.report(&rbuf), if (vm.heap.exhausted) "EXHAUSTED" else "fit" });
    std.debug.print("webshot: scripts: {d} documents in the page (frames and made ones live in the bookkeeping heap)\n", .{page.docs.items.len});
    const cs = js.compiler.stats;
    std.debug.print("webshot: scripts: {d} functions compiled with their scripts, {d} left as stubs, {d} stubs compiled on call ({d} KB of source parsed again); not stubs because: {d} methods or class parts, {d} dynamic, {d} in parameter defaults, {d} arrows with super, {d} called at once\n", .{ cs.eager, cs.stubs, cs.lazy_compiles, cs.lazy_source_bytes / 1024, cs.not_normal, cs.dynamic, cs.in_params, cs.super_arrow, cs.called_at_once });
    std.debug.print("webshot: scripts: the code cache: {d} scripts compiled again were copies, {d} compiled, {d} kept ({d} KB of text)\n", .{ vm.code_cache.hits, vm.code_cache.misses, vm.code_cache.entries.items.len, vm.code_cache.bytes / 1024 });
    {
        const b = js.bytecode.Source.block_stats;
        std.debug.print("webshot: scripts: the lazy compiles' block cache: {d} reads found their block, {d} unpacked it; {d} functions spanned blocks\n", .{ b.hits, b.misses, b.spans });
    }
    const ps = js.parser.stats;
    std.debug.print("webshot: scripts: the parser dropped {d} bodies and kept {d} called at once, {d} dynamic, {d} arrows with super\n", .{ ps.dropped, ps.kept_called, ps.kept_dynamic, ps.kept_super });
    if (page.verbose) {
        for (meta_histo, 0..) |h, i| if (h.live_bytes > 0) {
            std.debug.print("webshot: scripts: meta live <{d} B: {d} blocks, {d} KB ({d} allocations in all)\n", .{ @as(usize, 1) << @intCast(i), h.live_count, h.live_bytes / 1024, h.count });
        };
        // The dozen callers holding the most, each named by its source line.
        std.debug.print("webshot: scripts: meta {d} KB allocated without a site (table full)\n", .{meta_unattributed / 1024});
        dumpTopSites(16);
    }
    if (ctx.layouts > 0) {
        const nl: i64 = @intCast(ctx.layouts);
        std.debug.print("webshot: scripts: a layout for script reads: sheets {d} us, style {d} us, layout {d} us\n", .{ @divTrunc(ctx.sheets_us, nl), @divTrunc(ctx.style_us, nl), @divTrunc(ctx.layout_us, nl) });
        const ic = ctx.inc;
        std.debug.print("webshot: scripts: the layouts: {d} from scratch, {d} restyled and laid out again, {d} restyled and kept, {d} with nothing to do; the restyles cascaded {d} of {d} elements; all of them {d} ms (sheets {d}, styles {d}, layout {d})\n", .{ ic.full, ic.relaid, ic.kept, ic.nothing, ic.cascaded, ic.total, @divTrunc(ctx.sheets_us + ctx.style_us + ctx.layout_us, 1000), @divTrunc(ctx.sheets_us, 1000), @divTrunc(ctx.style_us, 1000), @divTrunc(ctx.layout_us, 1000) });
        std.debug.print("webshot: scripts: the layouts made: {d} of {d} boxes laid out, {d} subtrees copied from the layout before{s}\n", .{ ic.laid_boxes, ic.all_boxes, ic.reused, describeFallbacks(ctx) });
        if (ic.checked > 0) std.debug.print("webshot: scripts: checked against a cascade and layout from scratch: {d} layouts, {d} mismatched\n", .{ ic.checked, ic.mismatched });
    }
    std.debug.print("webshot: scripts: {d} scripts ran in {d} ms, {d} errors; settled {d} ticks to {d} ms of page time in {d} ms wall ({d} timers left); {d} layouts for script reads ({d} ms); {d} requests; heap {d} KB of {d}, meta {d} KB of {d}\n", .{ page.scripts_run, @divTrunc(t0.durationTo(t_run).nanoseconds, std.time.ns_per_ms), page.script_errors, ticks, @as(u64, @intFromFloat(fake_now)), @divTrunc(t_run.durationTo(t_settle).nanoseconds, std.time.ns_per_ms), page.pendingTimers(), ctx.layouts, ctx.layout_ms, ctx.requests, vm.heap.live_bytes / 1024, js_region.len / 1024, js_meta.live / 1024, js_meta_buf.len / 1024 });
}

// ------------------------------------------------------------ geometry

/// The first element in tree order whose `id` is `want`.
fn elementById(doc: *const dom.Document, want: []const u8) ?dom.NodeId {
    var stack: std.ArrayList(dom.NodeId) = .empty;
    stack.append(gpa, 0) catch return null;
    while (stack.pop()) |n| {
        const node = doc.get(n);
        if (node.kind == .element) if (doc.getAttr(n, "id")) |v| if (std.mem.eql(u8, v, want)) return n;
        // Children pushed last first, so the walk is in tree order.
        var c = node.last_child;
        while (c) |cc| : (c = doc.get(cc).prev) stack.append(gpa, cc) catch return null;
    }
    return null;
}

/// Elements `tools/webref` leaves out on both sides: what never has a
/// box, and the inside of an `svg` (a picture here, a tree there).
fn geomSkips(name: []const u8) bool {
    for ([_][]const u8{ "head", "script", "style", "link", "meta", "title", "base", "noscript", "template" }) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

fn geomLP(lp: web.style.LengthPercent, of: f64) f64 {
    return switch (lp) {
        .px => |x| x,
        .percent => |pc| of * pc / 100,
        .calc => |c| c.of(of),
    };
}

fn jsonStr(out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(gpa, '"');
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(gpa, "\\\""),
        '\\' => try out.appendSlice(gpa, "\\\\"),
        0...0x1f => try out.print(gpa, "\\u{x:0>4}", .{ch}),
        else => try out.append(gpa, ch),
    };
    try out.append(gpa, '"');
}

/// Every element's border box in page coordinates, with its computed
/// display, position and font size, and for an element holding text
/// directly, that text and the tops of the lines it landed on — one
/// JSON object per element, keyed by a path built the same way in
/// `tools/webref-geom.js` (a `tag#id` anchors it; otherwise the
/// parent's path, `>`, the tag and its index among same-tag siblings).
fn writeGeom(doc: *const dom.Document, styles: *const web.style.Styles, l: *const web.layout.Layout, vw: usize, vh: usize, path: []const u8) !void {
    const n_nodes = doc.nodes.len;
    // Boxes by node, and fragments by box, as linked lists.
    const none = std.math.maxInt(u32);
    const first_box = try gpa.alloc(u32, n_nodes);
    @memset(first_box, none);
    const next_box = try gpa.alloc(u32, l.boxes.len);
    var bi: usize = l.boxes.len;
    while (bi > 0) {
        bi -= 1;
        const b = l.boxes.get(bi);
        next_box[bi] = none;
        const nd = b.node orelse continue;
        if (nd >= n_nodes) continue;
        next_box[bi] = first_box[nd];
        first_box[nd] = @intCast(bi);
    }
    const first_frag = try gpa.alloc(u32, l.boxes.len);
    @memset(first_frag, none);
    const next_frag = try gpa.alloc(u32, l.fragments.len);
    var fi: usize = l.fragments.len;
    while (fi > 0) {
        fi -= 1;
        const f = l.fragments.get(fi);
        next_frag[fi] = none;
        if (f.dead or f.box >= l.boxes.len) continue;
        next_frag[fi] = first_frag[f.box];
        first_frag[f.box] = @intCast(fi);
    }

    var out: std.ArrayList(u8) = .empty;
    const root = l.get(l.root);
    try out.print(gpa, "{{\"engine\":\"moss\",\"viewport\":[{d},{d}],\"doc\":[{d:.2},{d:.2}],\"elements\":[\n", .{ vw, vh, root.w, root.h });
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    var paths = try gpa.alloc(?[]const u8, n_nodes);
    @memset(paths, null);
    var count: usize = 0;
    const cap = 20000;

    // Tree order from the document node.
    var stack: std.ArrayList(dom.NodeId) = .empty;
    try stack.append(gpa, 0);
    while (stack.pop()) |n| {
        const node = doc.get(n);
        if (node.kind == .element) {
            if (node.namespace == .html and geomSkips(node.name)) continue;
            // The path: an id anchors it, else parent > tag:k.
            const idv = doc.getAttr(n, "id") orelse "";
            var p: []const u8 = undefined;
            if (idv.len > 0) {
                p = try std.fmt.allocPrint(gpa, "{s}#{s}", .{ node.name, idv });
            } else {
                var k: usize = 1;
                var s = node.prev;
                while (s) |ss| : (s = doc.get(ss).prev) {
                    const sn = doc.get(ss);
                    if (sn.kind == .element and std.mem.eql(u8, sn.name, node.name)) k += 1;
                }
                const pp: []const u8 = if (node.parent) |par| (if (par < n_nodes) paths[par] orelse "" else "") else "";
                p = if (pp.len == 0) try gpa.dupe(u8, node.name) else try std.fmt.allocPrint(gpa, "{s}>{s}:{d}", .{ pp, node.name, k });
            }
            const gop = try seen.getOrPut(gpa, p);
            if (gop.found_existing) {
                gop.value_ptr.* += 1;
                p = try std.fmt.allocPrint(gpa, "{s}~{d}", .{ p, gop.value_ptr.* });
            } else gop.value_ptr.* = 1;
            paths[n] = p;

            if (count < cap) {
                if (count > 0) try out.appendSlice(gpa, ",\n");
                count += 1;
                try out.appendSlice(gpa, "{\"path\":");
                try jsonStr(&out, p);
                try out.appendSlice(gpa, ",\"tag\":");
                try jsonStr(&out, node.name);
                if (idv.len > 0) {
                    try out.appendSlice(gpa, ",\"id\":");
                    try jsonStr(&out, idv);
                }
                if (doc.getAttr(n, "class")) |c| {
                    try out.appendSlice(gpa, ",\"cls\":");
                    try jsonStr(&out, c[0..@min(c.len, 120)]);
                }
                if (node.parent) |par| if (par < n_nodes) if (paths[par]) |pp| {
                    try out.appendSlice(gpa, ",\"parent\":");
                    try jsonStr(&out, pp);
                };
                // The border box: a block-level or atomic box whole, an
                // inline's own fragments (one a line).
                var have = false;
                var r: [4]f64 = .{ 0, 0, 0, 0 };
                var bx = first_box[n];
                while (bx != none) : (bx = next_box[bx]) {
                    const b = l.get(bx);
                    switch (b.kind) {
                        .text, .marker => {},
                        .inline_box => {
                            var q = first_frag[bx];
                            while (q != none) : (q = next_frag[q]) {
                                const f = l.fragments.get(q);
                                r = if (have) union4(r, .{ f.x, f.y, f.w, f.h }) else .{ f.x, f.y, f.w, f.h };
                                have = true;
                            }
                            // An inline broken by blocks holds them too.
                            if (web.layout.hoistedRect(l, bx)) |h| {
                                r = if (have) union4(r, h) else h;
                                have = true;
                            }
                        },
                        else => {
                            r = if (have) union4(r, .{ b.x, b.y, b.w, b.h }) else .{ b.x, b.y, b.w, b.h };
                            have = true;
                        },
                    }
                }
                // As the screen shows it, through any transform (as
                // Chrome's `getBoundingClientRect` gives it).
                if (have) {
                    r = web.layout.transformedRect(l, first_box[n], r);
                    r[0] += web.layout.flowOffsetX(l, first_box[n]);
                    r[1] += web.layout.flowOffset(l, first_box[n], 0);
                }
                if (have) try out.print(gpa, ",\"rect\":[{d:.2},{d:.2},{d:.2},{d:.2}]", .{ r[0], r[1], r[2], r[3] });
                if (n < styles.computed.len) {
                    const st = styles.get(n);
                    var dbuf: [32]u8 = undefined;
                    const dn = @tagName(st.display);
                    for (dn, 0..) |ch, i| dbuf[i] = if (ch == '_') '-' else ch;
                    try out.print(gpa, ",\"display\":\"{s}\",\"position\":\"{s}\",\"fs\":{d:.2}", .{ dbuf[0..dn.len], @tagName(st.position), st.font_size });
                    // The transform as a matrix without its origin (what
                    // Chrome's computed `transform` says), when not none —
                    // and only for an element with a box: Chrome resolves
                    // an unrendered element's transform to `none` (the
                    // portal's hidden banner, `display: none` above it,
                    // read as scale(.5) and a 180° turn here, 2026-12-15).
                    if (st.has_transform and first_box[n] != none) {
                        const bw = if (have) r[2] else 0;
                        const bh = if (have) r[3] else 0;
                        var m: [6]f64 = .{ 1, 0, 0, 1, geomLP(st.translate[0], bw), geomLP(st.translate[1], bh) };
                        for (st.transform_fns) |f| {
                            const fm: [6]f64 = switch (f) {
                                .translate => |t| .{ 1, 0, 0, 1, geomLP(t[0], bw), geomLP(t[1], bh) },
                                .scale => |s| .{ s[0], 0, 0, s[1], 0, 0 },
                                .rotate => |deg| .{ @cos(deg * std.math.pi / 180), @sin(deg * std.math.pi / 180), -@sin(deg * std.math.pi / 180), @cos(deg * std.math.pi / 180), 0, 0 },
                                .skew => |sk| .{ 1, @tan(sk[1] * std.math.pi / 180), @tan(sk[0] * std.math.pi / 180), 1, 0, 0 },
                                .matrix => |mm| mm,
                            };
                            m = .{ m[0] * fm[0] + m[2] * fm[1], m[1] * fm[0] + m[3] * fm[1], m[0] * fm[2] + m[2] * fm[3], m[1] * fm[2] + m[3] * fm[3], m[0] * fm[4] + m[2] * fm[5] + m[4], m[1] * fm[4] + m[3] * fm[5] + m[5] };
                        }
                        try out.print(gpa, ",\"tf\":[{d:.4},{d:.4},{d:.4},{d:.4},{d:.2},{d:.2}]", .{ m[0], m[1], m[2], m[3], m[4], m[5] });
                    }
                }
                // Text held directly, and the tops of its lines.
                var text: std.ArrayList(u8) = .empty;
                var tops: std.ArrayList(f64) = .empty;
                var c = node.first_child;
                while (c) |cc| : (c = doc.get(cc).next) {
                    const cn = doc.get(cc);
                    if (cn.kind != .text) continue;
                    var space = text.items.len > 0;
                    for (cn.text.items) |ch| {
                        if (std.ascii.isWhitespace(ch)) {
                            space = text.items.len > 0;
                        } else if (text.items.len < 80) {
                            if (space) try text.append(gpa, ' ');
                            space = false;
                            try text.append(gpa, ch);
                        }
                    }
                    var tb = if (cc < n_nodes) first_box[cc] else none;
                    while (tb != none) : (tb = next_box[tb]) {
                        var q = first_frag[tb];
                        while (q != none) : (q = next_frag[q]) {
                            const f = l.fragments.get(q);
                            if (f.w > 0 and tops.items.len < 200) try tops.append(gpa, f.y);
                        }
                    }
                }
                if (text.items.len > 0) {
                    // Cut at a character boundary, not inside one.
                    var end = text.items.len;
                    var lead = end;
                    while (lead > 0 and (text.items[lead - 1] & 0xc0) == 0x80) lead -= 1;
                    if (lead > 0 and text.items[lead - 1] >= 0xc0) {
                        const want: usize = std.unicode.utf8ByteSequenceLength(text.items[lead - 1]) catch 1;
                        if (end - (lead - 1) < want) end = lead - 1;
                    }
                    try out.appendSlice(gpa, ",\"text\":");
                    try jsonStr(&out, text.items[0..end]);
                    try out.appendSlice(gpa, ",\"tops\":[");
                    for (tops.items, 0..) |t, i| try out.print(gpa, "{s}{d:.1}", .{ if (i > 0) "," else "", t });
                    try out.append(gpa, ']');
                }
                try out.append(gpa, '}');
            }
            // An svg's inside is a picture here.
            if (node.namespace == .svg) continue;
        }
        var c = node.last_child;
        while (c) |cc| : (c = doc.get(cc).prev) try stack.append(gpa, cc);
    }
    try out.appendSlice(gpa, "\n]}\n");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
    std.debug.print("webshot: geometry of {d} elements to {s}\n", .{ count, path });
}

fn dumpBox(doc: *const dom.Document, l: *const web.layout.Layout, id: u32, depth: usize) void {
    const b = l.get(id);
    const st = b.style;
    var ind: [16]u8 = @splat(' ');
    const name = if (b.node) |n| (if (doc.get(n).kind == .element) doc.get(n).name else "#text") else "-";
    const cls = if (b.node) |n| (doc.getAttr(n, "class") orelse doc.getAttr(n, "id") orelse "") else "";
    std.debug.print("{s}[{d}] {s} {s}.{s} at {d:.1},{d:.1} {d:.1}x{d:.1} disp={s} pos={s} order={d} w={any} h={any} minw={any} maxw={any} ws={s} m={any} text=\"{s}\"\n", .{ ind[0..@min(16, depth * 2)], id, @tagName(b.kind), name, cls[0..@min(cls.len, 40)], b.x, b.y, b.w, b.h, @tagName(st.display), @tagName(st.position), st.order, st.width, st.height, st.min_width, st.max_width, @tagName(st.white_space), b.margin, b.text[0..@min(b.text.len, 48)] });
    if (depth >= 3) return;
    for (b.children.items) |c| dumpBox(doc, l, c, depth + 1);
}

fn shaperBlock(len: usize) ?[]u8 {
    return gpa.alignedAlloc(u8, .@"16", len) catch null;
}

fn scriptFace(f: mosslib.script.Face) ?[]const u8 {
    const path = std.fmt.allocPrint(gpa, "assets/fonts/{s}", .{f.file()}) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch null;
}

fn familyFace(f: web.families.Face) ?[]const u8 {
    var nb: [32]u8 = undefined;
    const path = std.fmt.allocPrint(gpa, "assets/fonts/{s}", .{f.file(&nb)}) catch return null;
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch null;
}

const system_faces = [_][]const u8{
    "assets/fonts/IBMPlexSans.ttf",
    "assets/fonts/IBMPlexMono-Regular.ttf",
    "assets/fonts/DroidSansFallbackFull.ttf",
};
