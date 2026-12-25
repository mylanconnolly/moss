//! The page domain: the one place untrusted web content runs. Spawned
//! by a host with a single capability — a badged calling end of the
//! host's channel — it asks the host for its data buffer, its viewport
//! pixels and the fonts it may rasterize, then serves the host's
//! commands one `next` at a time: load a URL (bytes come through the
//! host, the broker that owns the network), scroll, the pointer, a
//! dump of the document. Every byte it reads is parsed here, laid out
//! here, painted here into the buffer the host granted, and the host
//! learns what changed by the events the page calls back with. It
//! holds no filesystem, no network, no font service; when its arena
//! runs out the page says so and dies, and the host sees a dead client.
const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const usys = @import("usys.zig");
const textkeys = @import("textkeys.zig");
const pagenet = @import("pagenet.zig");
const web = mosslib.web;
const font = mosslib.font;
const ui = mosslib.ui;
const wire = shared.web;
const dom = web.dom;
const js = mosslib.js;
const script = web.script;

/// The domain's native stack: 1 MB, the most an image may ask for
/// (kernel/domain.zig's `max_user_stack_pages`). The script engine's
/// recursive passes are held to it (`scriptStackFloor`).
const stack_pages = 256;

comptime {
    asm (usys.imageHeaderStack("webpage", stack_pages));
}

pub const panic = std.debug.FullPanic(uPanic);

/// The panic line carries the faulting address and a walk up the frame
/// chain (each aarch64 frame is [fp, lr]); symbolize against the build's
/// `webpage.elf` with `nm -n` / `objdump -d -l` (HACKING.md).
fn uPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    var line: [240]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: panic: {s} (at 0x{x})", .{ msg, ret_addr orelse 0 }) catch "webpage: panic");
    lastWord(std.fmt.bufPrint(&line, "a fault in the page's engine ({s})", .{msg[0..@min(msg.len, 120)]}) catch "a fault in the page's engine");
    var fp: usize = @frameAddress();
    var depth: usize = 0;
    while (fp != 0 and depth < 12) : (depth += 1) {
        const frame: *const [2]usize = @ptrFromInt(fp);
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "  frame {d}: 0x{x}", .{ depth, frame[1] }) catch "?");
        if (frame[0] <= fp) break;
        fp = frame[0];
    }
    usys.exit(255);
}

var glog: u64 = 0;
var host: u64 = 0;

// ---------------------------------------------------------------- memory

/// The page's memory for a document: two regions (DESIGN, "A page's
/// memory map").
///
/// The document region is the document heap and nothing else: the bytes
/// fetched, the tree, its strings, the sheets parsed and kept for it, and
/// what the user changes in it — reset on every navigation. It is a heap
/// that frees (every block coalescing — `lib/heapalloc`), not a bump
/// arena: a text set again, an attribute list regrown, give their bytes
/// back (the BBC's CSS-in-JS rewrote one style element's text 1,382
/// times, 2026-09-28).
///
/// The layout region holds what is made from the document and made again:
/// from the top, the layout stack (sheets being parsed, the whole
/// cascade's styles and the box tree, reset whole on every whole
/// relayout); from the bottom, the layout heap — the incremental
/// layouts' two arenas, the restyles' overlay and the damage snapshots,
/// each large, each rebuilt again and again. Until 2026-12-18 those lived
/// in the document heap, and an idle heavy page "doubled" its document
/// with no node added: the overlay filling to its limit and a restyle
/// past it, a second layout beside the first, a snapshot a frame — and
/// the holes they left between the document's own blocks were the
/// fragmentation that ran it out (the board: 16.5 MB free in 21 blocks,
/// the largest 5.9 MB).
///
/// Every large region of the page is reserved (`usys.reserved`): the
/// image declares it, spawn charges none of it, and each commits as it
/// grows and gives back at a navigation (DESIGN, "Committed memory"). A
/// refused commit is the region's out of memory: the document heap's
/// and the layout's as they always were (`relieve`, a layout made whole,
/// `outOfMemory`), the script heaps' a script's error, the pictures' a
/// picture not decoded. Each region's map of what is committed beside it.
const Region = mosslib.commit.Region;
var region: [web.budget.document]u8 align(4096) linksection(usys.reserved) = undefined;
var region_bits: [Region.bitsFor(web.budget.document)]u64 = undefined;
var doc_reg: Region = undefined;
var doc_heap: mosslib.heapalloc.Allocator = undefined;
var layout_region: [web.budget.layout]u8 align(4096) linksection(usys.reserved) = undefined;
var layout_bits: [Region.bitsFor(web.budget.layout)]u64 = undefined;
var lay_reg: Region = undefined;
/// The layout heap is [0, hi) of the layout region and grows up from 0;
/// the layout stack [hi, len) grows down.
var lay_heap: mosslib.heapalloc.Allocator = undefined;
var reg_hi: usize = layout_region.len;

/// The layout stack's new bottom; the layout heap ends where it starts.
fn setHi(hi: usize) void {
    reg_hi = hi;
    lay_heap.region.len = hi;
    stack_low = @min(stack_low, hi);
    heap_high = @max(heap_high, lay_heap.top);
}

/// How far the layout heap and the stack have reached since the region
/// started over: the pages between stay mapped once touched (a page has
/// no way to give them back), so their sum is what the page holds of
/// the machine for its layouts (said at each navigation).
var heap_high: usize = 0;
var stack_low: usize = std.math.maxInt(usize);

fn regionOffset(p: [*]u8) usize {
    return @intFromPtr(p) - @intFromPtr(&layout_region);
}

/// Who holds a heap's blocks (`Census`): a caller's return address, or
/// an owner that names itself — the large, rebuilt things a census by
/// address showed only as the allocator's own frames (the board's
/// "site 0x462570 holds 6032 KB in 1 block, asked for 71,310,045 KB").
pub const Owner = enum(u8) {
    none = 0,
    sheet_cache,
    layout_a,
    layout_b,
    restyles,
    snapshot,
    fetched,
    frames,
    pub fn name(o: Owner) []const u8 {
        return switch (o) {
            .none => "?",
            .sheet_cache => "the sheet cache's kept parses",
            .layout_a => "incremental layout A",
            .layout_b => "incremental layout B",
            .restyles => "the restyles' overlay",
            .snapshot => "damage snapshots",
            .fetched => "fetched bodies",
            .frames => "the frames' styles and layouts",
        };
    }
};

/// A heap's census: the bytes each holder holds now and how much it ever
/// asked for, printed when the heap runs out (and on `memory low`). Each
/// block carries its site's number in the heap's header
/// (`heapalloc.setTag`), so a free gives the bytes back to the site that
/// took them. A named owner's site is its name; any other is the caller's
/// return address (symbolized with addr2line on the host).
const Census = struct {
    heap: *mosslib.heapalloc.Allocator,
    label: []const u8,
    sites: [1024]Site = @splat(.{}),

    const Site = struct { ra: usize = 0, live: usize = 0, blocks: usize = 0, asked: usize = 0, shown: bool = false };

    fn note(c: *Census, p: [*]u8, len: usize, who: usize) void {
        var i: usize = (who >> 2) % c.sites.len;
        var n: usize = 0;
        while (n < c.sites.len) : (n += 1) {
            const s = &c.sites[i];
            if (s.ra == who or s.ra == 0) {
                s.ra = who;
                s.live += len;
                s.blocks += 1;
                s.asked += len;
                mosslib.heapalloc.setTag(p, @intCast(i + 1));
                return;
            }
            i = (i + 1) % c.sites.len;
        }
    }

    fn resized(c: *Census, p: [*]u8, old_len: usize, new_len: usize) void {
        const tag = mosslib.heapalloc.tagOf(p);
        if (tag == 0) return;
        const s = &c.sites[tag - 1];
        s.live = s.live -| old_len + new_len;
        if (new_len > old_len) s.asked += new_len - old_len;
    }

    fn freed(c: *Census, mem: []u8) void {
        const tag = mosslib.heapalloc.tagOf(mem.ptr);
        if (tag == 0) return;
        const s = &c.sites[tag - 1];
        s.live -|= mem.len;
        s.blocks -|= 1;
    }

    fn reset(c: *Census) void {
        c.sites = @splat(.{});
    }

    /// What an owner holds now.
    fn heldBy(c: *const Census, o: Owner) usize {
        for (c.sites) |s| if (s.ra == @intFromEnum(o)) return s.live;
        return 0;
    }

    fn print(c: *Census) void {
        var line: [400]u8 = undefined;
        var rep: [300]u8 = undefined;
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: {s} heap: {s}", .{ c.label, c.heap.report(&rep) }) catch "");
        for (&c.sites) |*s| s.shown = false;
        var shown: usize = 0;
        while (shown < 16) : (shown += 1) {
            var best: ?*Site = null;
            for (&c.sites) |*s| if (s.ra != 0 and !s.shown and s.live > 0 and (best == null or s.live > best.?.live)) {
                best = s;
            };
            const b = best orelse break;
            b.shown = true;
            if (b.ra < 256) {
                const o: Owner = @enumFromInt(b.ra);
                _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: {s} heap: {s} holds {d} KB in {d} blocks (asked for {d} KB in all)", .{ c.label, o.name(), b.live / 1024, b.blocks, b.asked / 1024 }) catch "");
            } else _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: {s} site 0x{x}: holds {d} KB in {d} blocks (asked for {d} KB in all)", .{ c.label, b.ra, b.live / 1024, b.blocks, b.asked / 1024 }) catch "");
        }
    }
};
var doc_census: Census = .{ .heap = &doc_heap, .label = "document" };
var lay_census: Census = .{ .heap = &lay_heap, .label = "layout" };

/// An allocator over one of the two heaps, counted in its census under
/// `owner` (or the caller's address for `.none`). The `ptr` is one of
/// `heap_owners`.
const HeapOwner = struct { heap: *mosslib.heapalloc.Allocator, census: *Census, owner: Owner };
var heap_owners = blk: {
    var t: [2][std.meta.fields(Owner).len]HeapOwner = undefined;
    for (std.meta.fields(Owner), 0..) |f, i| {
        t[0][i] = .{ .heap = &doc_heap, .census = &doc_census, .owner = @enumFromInt(f.value) };
        t[1][i] = .{ .heap = &lay_heap, .census = &lay_census, .owner = @enumFromInt(f.value) };
    }
    break :blk t;
};
const owned_vtable: std.mem.Allocator.VTable = .{ .alloc = ownedAlloc, .resize = ownedResize, .remap = ownedRemap, .free = ownedFree };

/// The document heap, for `owner`.
fn docOwned(owner: Owner) std.mem.Allocator {
    return .{ .ptr = @ptrCast(&heap_owners[0][@intFromEnum(owner)]), .vtable = &owned_vtable };
}
/// The layout heap, for `owner`.
fn layOwned(owner: Owner) std.mem.Allocator {
    return .{ .ptr = @ptrCast(&heap_owners[1][@intFromEnum(owner)]), .vtable = &owned_vtable };
}

fn ownedAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    const h: *HeapOwner = @ptrCast(@alignCast(ctx));
    const p = h.heap.allocator().rawAlloc(len, alignment, ra) orelse (if (relieve(h, len)) h.heap.allocator().rawAlloc(len, alignment, ra) else null) orelse return null;
    h.census.note(p, len, if (h.owner == .none) ra else @intFromEnum(h.owner));
    return p;
}

fn ownedResize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
    const h: *HeapOwner = @ptrCast(@alignCast(ctx));
    if (!h.heap.allocator().rawResize(mem, alignment, new_len, ra)) return false;
    h.census.resized(mem.ptr, mem.len, new_len);
    return true;
}

fn ownedRemap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
    const h: *HeapOwner = @ptrCast(@alignCast(ctx));
    // The heap's remap is its resize: in place or not at all (the
    // caller then allocates, copies and frees through this table).
    const p = h.heap.allocator().rawRemap(mem, alignment, new_len, ra) orelse return null;
    h.census.resized(p, mem.len, new_len);
    return p;
}

fn ownedFree(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
    const h: *HeapOwner = @ptrCast(@alignCast(ctx));
    h.census.freed(mem);
    h.heap.allocator().rawFree(mem, alignment, ra);
}

/// A heap that cannot serve a block: give back what can be made again,
/// each step said, and let the caller try once more (true when anything
/// went). Never what the caller may be holding: only what the page keeps
/// between frames to save work — the kept damage snapshot. (The sheet
/// cache frees an entry no collection uses as it collects; the layouts
/// and the overlay are in use until a whole relayout, which the page
/// falls back to when an incremental one runs out.)
var relieving = false;
fn relieve(h: *HeapOwner, len: usize) bool {
    if (relieving) return false;
    relieving = true;
    defer relieving = false;
    var any = false;
    var line: [200]u8 = undefined;
    if (kept_snap) |k| {
        const bytes = k.bytes();
        k.deinit(layOwned(.snapshot));
        kept_snap = null;
        any = true;
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: memory low ({s} heap, {d} KB wanted): dropped the kept damage snapshot ({d} KB)", .{ h.census.label, len / 1024, bytes / 1024 }) catch "webpage: memory low: dropped the kept snapshot");
    }
    // The frames' layouts are made again from their documents: under
    // pressure they go, and stay gone (painted empty) until the next
    // document, said — the page's own layout comes first.
    if (frames.total > 0 and h.owner != .frames) {
        const bytes = frames.total;
        frames.dropAll(true);
        frame_dmg_all = true;
        any = true;
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: memory low ({s} heap, {d} KB wanted): dropped the frames' layouts ({d} KB); frames are painted empty until the next document", .{ h.census.label, len / 1024, bytes / 1024 }) catch "webpage: memory low: dropped the frames' layouts");
    }
    // A commit refused (the page's budget, not the heap's room): the
    // slack the other regions hold past what they use goes back, so the
    // budget is spent on what is used.
    if (h.heap.backing) |b| if (b.last_refusal != null) {
        const given = giveBackSlack();
        b.last_refusal = null;
        if (given > 0) {
            any = true;
            _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: memory low ({s} heap, {d} KB wanted, a commit refused): the regions gave back {d} KB they held unused", .{ h.census.label, len / 1024, given / 1024 }) catch "webpage: memory low: slack given back");
        }
    };
    if (!any) _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: memory low ({s} heap, {d} KB wanted): nothing kept could go", .{ h.census.label, len / 1024 }) catch "webpage: memory low");
    return any;
}

/// What the page's regions hold committed now, and the most each held
/// (DESIGN, "Committed memory"): with the image, the stack and the few
/// MB of statics spawn charged, what its account is charged.
fn sayCommitted(when: []const u8) void {
    var line: [300]u8 = undefined;
    const regs = [_]*const Region{ &doc_reg, &lay_reg, &js_reg, &js_meta_reg, &picture_reg, &scratch_reg };
    var now: usize = 0;
    var peak: usize = 0;
    var calls: [3]u64 = @splat(0);
    for (regs) |r| {
        now += r.committed;
        peak += r.peak;
        calls[0] += r.commits;
        calls[1] += r.decommits;
        calls[2] += r.refusals;
    }
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: committed {s}: {d} KB (document {d}, layout {d}, cells {d}, bookkeeping {d}, pictures {d}, scratch {d}); the regions' peaks {d} KB; {d} commits, {d} decommits, {d} refused since the page started", .{ when, now / 1024, doc_reg.committed / 1024, lay_reg.committed / 1024, js_reg.committed / 1024, js_meta_reg.committed / 1024, picture_reg.committed / 1024, scratch_reg.committed / 1024, peak / 1024, calls[0], calls[1], calls[2] }) catch "webpage: committed");
}

/// What every region holds committed past what it uses (its step ahead,
/// a collection's slack, the free blocks' insides) given back: when the
/// page's budget refused a commit somewhere. Returns the bytes.
fn giveBackSlack() usize {
    var n: usize = 0;
    // The script heap's dead cells first: a task that failed for memory
    // leaves what it made committed until a collection (which gives it
    // back, `Heap.giveBack`). Safe here as in the cell heap's own rescue:
    // the collector reads the native stack, so whatever a native holds
    // is kept; not while a compile holds collections off.
    if (scripts_up and vm.heap.hold == 0 and vm.heap.stack_hi != 0) {
        const before = js_reg.committed;
        vm.heap.collect();
        n += before -| js_reg.committed;
    }
    n += doc_heap.trim(0);
    n += lay_reg.trimKeep(lay_heap.top, reg_hi, 0);
    n += lay_heap.trim(0);
    if (scripts_up) {
        n += js_meta.trim(0);
        n += js_reg.trimKeep(vm.heap.top, vm.heap.ltop, 0);
    }
    if (kept_surfaces.n == 0) n += scratch_reg.trimKeep(picture_scratch_fba.end, picture_scratch.len, 0);
    n += picture_reg.trimKeep(pstore.top, picture_heap.len, 0);
    return n;
}

const layout_vtable: std.mem.Allocator.VTable = .{ .alloc = layoutAlloc, .resize = layoutResize, .remap = layoutRemap, .free = layoutFree };

fn layoutAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const base = @intFromPtr(&layout_region);
    if (len > reg_hi) return null;
    const start = alignment.backward(base + reg_hi - len) - base;
    if (start < lay_heap.top) return null;
    if (!stackCommit(start)) return null;
    setHi(start);
    return layout_region[start..].ptr;
}

/// The layout stack's pages down to `start`, committed: refused, the
/// slack the page's regions hold goes back first and it is asked again
/// (as `relieve` does for the heaps).
fn stackCommit(start: usize) bool {
    lay_reg.ensureHigh(start) catch {
        if (giveBackSlack() == 0) return false;
        lay_reg.ensureHigh(start) catch return false;
    };
    return true;
}

fn layoutResize(_: *anyopaque, mem: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
    // Growing downward cannot keep the address: only shrinking holds.
    return new_len <= mem.len;
}

/// The most recent allocation grows by moving down, so the arena stays
/// dense — what a bump allocator growing upward does in place. Without
/// it every list growth was a fresh block and a dead one: the cascade
/// of a 1.2 MB article, 2 MB on the host, was 29 MB here (2026-09-24).
fn layoutRemap(_: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (new_len <= mem.len) return mem.ptr;
    const base = @intFromPtr(&layout_region);
    const start = regionOffset(mem.ptr);
    if (start != reg_hi or new_len > reg_hi + mem.len) return null;
    const new_start = alignment.backward(base + reg_hi + mem.len - new_len) - base;
    if (new_start < lay_heap.top) return null;
    if (!stackCommit(new_start)) return null;
    std.mem.copyForwards(u8, layout_region[new_start .. new_start + mem.len], layout_region[start .. start + mem.len]);
    setHi(new_start);
    return layout_region[new_start..].ptr;
}

fn layoutFree(_: *anyopaque, mem: []u8, _: std.mem.Alignment, _: usize) void {
    const start = regionOffset(mem.ptr);
    if (start == reg_hi) setHi(start + mem.len);
}

fn layoutArena() std.mem.Allocator {
    return .{ .ptr = @ptrCast(&layout_region), .vtable = &layout_vtable };
}

/// The incremental layout's memory (DESIGN, "Layout that costs what
/// moved"): a layout made from the one before (`layout.layoutDocumentFrom`)
/// needs that one alive until it is built, and the layout stack cannot
/// free what lies under a newer allocation. So an incremental layout is
/// built in an arena over the document heap, which frees: two take
/// turns, the new one built while the old one is read, the old one
/// given back after (and the layout stack under `style_mark` with it,
/// when the old layout lived there). `lay_cur` says which holds the
/// layout on the screen (null: the stack); `layout_bytes` what that
/// layout took, for the room the next one needs.
var lay_arenas: [2]?mosslib.bumparena.BumpArena = .{ null, null };
var lay_cur: ?u1 = null;
var layout_bytes: usize = 0;
/// How the incremental layouts went since the page loaded: made from the
/// layout before, laid out whole for want of room or out of memory
/// partway (each then laid out whole in the stack).
var inc_layout: struct { made: u64 = 0, no_room: u64 = 0, oom: u64 = 0 } = .{};
var no_room_said_ms: u64 = 0;

fn freeLayoutArenas() void {
    for (&lay_arenas) |*la| if (la.*) |*x| {
        x.deinit();
        la.* = null;
    };
    lay_cur = null;
}

/// The layout's memory now: the stack's and the layout heap's.
fn layoutKB() usize {
    return (layout_region.len - reg_hi + lay_heap.live) / 1024;
}

fn docKB() usize {
    return doc_heap.live / 1024;
}

fn arenasBytes() usize {
    var n: usize = 0;
    for (lay_arenas) |la| if (la) |x| {
        n += x.queryCapacity();
    };
    return n;
}

/// The restyles' memory: the overlay and a cascade made for new sheets.
fn restylesBytes() usize {
    var n: usize = 0;
    if (overlay) |o| n += o.queryCapacity();
    if (cascade_arena) |c| n += c.queryCapacity();
    for (style_lists) |sl| if (sl) |o| {
        n += o.queryCapacity();
    };
    return n;
}

/// The damage snapshots kept: the last frame's and the one a script's
/// layouts owe.
fn snapshotsBytes() usize {
    var n: usize = 0;
    if (kept_snap) |k| n += k.bytes();
    if (owed_snap) |s| n += s.bytes();
    return n;
}

fn resetLayout() void {
    dropKeptSnapshot();
    freeLayoutArenas();
    setHi(layout_region.len);
    style_mark = 0;
    web.layout.in_progress = null; // a failed layout's struct lived here
    // What lived there is gone with it (the styles pointer outlived a
    // reset on the load path and the animation engine's snapshot read
    // the poisoned arena, 2026-10-07).
    page.layout = null;
    page.pins = .{};
    page.styles = null;
    page.base_styles = null;
    // The cascade lived there; the restyles since, in the overlay.
    cascade = null;
    deps = .{};
    sheet_list = .{};
    styled_env = null;
    freeOverlay();
}

fn resetDocument() void {
    doc_heap.resetBacked(0);
    doc_census.reset();
}

/// The layout heap starts over with the stack: called once nothing in
/// either is alive (a navigation).
fn resetLayoutHeap() void {
    heap_high = @max(heap_high, lay_heap.top);
    if (heap_high > 0) {
        var line: [160]u8 = undefined;
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: the layout region reached: the heap {d} KB, the stack {d} KB, of {d} KB", .{ heap_high / 1024, (layout_region.len -| @min(stack_low, layout_region.len)) / 1024, layout_region.len / 1024 }) catch "webpage: the layout region reached");
    }
    // Nothing in the region is alive: every page of it goes back.
    std.debug.assert(reg_hi == layout_region.len);
    lay_heap.resetBacked(0);
    lay_census.reset();
}
/// The script engine: the cells' heap and its bookkeeping (shapes,
/// atoms, compiled code, the wrapper table), both reset per navigation
/// — a document's scripts die with the document.
var js_region: [web.budget.script_cells]u8 align(4096) linksection(usys.reserved) = undefined;
var js_bits: [Region.bitsFor(web.budget.script_cells)]u64 = undefined;
var js_reg: Region = undefined;
/// `web.budget.script_bookkeeping` (DESIGN, "A page's memory, sized for
/// the web"): a compile's scratch comes from here too (3 to 21 bytes a
/// source byte at its peak), beside what the page's scripts keep (shapes,
/// atoms, code, the documents they make: 20 MB on a site's front page).
/// 32 MB ran out compiling on the board.
var js_meta_buf: [web.budget.script_bookkeeping]u8 align(4096) linksection(usys.reserved) = undefined;
var js_meta_bits: [Region.bitsFor(web.budget.script_bookkeeping)]u64 = undefined;
var js_meta_reg: Region = undefined;
var js_meta: mosslib.heapalloc.Allocator = undefined;

/// After each collection: the bookkeeping heap gives back what the
/// sweep's finalizers freed, past a slack of an eighth of what it holds
/// (the cell heap gives back its own, `Heap.giveBack`).
fn metaAfterCollect(_: *js.heap.Heap) void {
    _ = js_meta.trim(@max(4 << 20, js_meta.live / 8));
}
var vm: js.vm.Vm = undefined;
var scripts: script.Page = undefined;
var scripts_up = false;
/// The engine's profiler over the page's scripts (DESIGN, "The engine's
/// profiler"): a sample a millisecond, read by the cycle counter.
var prof: js.profile.Profiler = undefined;

fn profClock() u64 {
    return usys.cycles() * 1000 / @max(usys.cycleHz() / 1_000_000, 1);
}
/// Scripts run by default; the host may turn them off per site (`scripting`).
var scripting = true;

fn scriptLog(_: *anyopaque, level: script.Level, text: []const u8) void {
    var line: [1200]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: {s}: {s}", .{ switch (level) {
        .log => "console",
        .warn => "console warn",
        .err => "console error",
    }, text }) catch "webpage: console: (a line too long to log)");
    // A script that ran out says which heap and what is in it: the
    // cells' live bytes, and the bookkeeping heap's top, live bytes and
    // free blocks by size with the largest (a compile needs its scratch
    // in chunks of up to 64 KB and its source copy in one piece). The
    // budget's arithmetic is DESIGN's "A page's memory, sized".
    if (level == .err and std.mem.indexOf(u8, text, "out of memory") != null) {
        var rep: [400]u8 = undefined;
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: the script heaps: cells {d} KB live of {d} KB; bookkeeping {s}", .{ vm.heap.live_bytes / 1024, vm.heap.region.len / 1024, js_meta.report(&rep) }) catch "webpage: the script heaps (a line too long to log)");
    }
}

/// Where the page's time goes, in microseconds, as running totals:
/// the work a script's reads force, its storage and requests, and each
/// relayout's parts. A span's share is the difference of two snapshots
/// (`Costs.since`) — a script's, a click's — so one log line says where
/// its milliseconds went.
const Costs = struct {
    relayouts: u64 = 0,
    sheets_us: u64 = 0,
    style_us: u64 = 0,
    layout_us: u64 = 0,
    paint_us: u64 = 0,
    /// Decoding pictures.
    pictures_us: u64 = 0,
    /// Relayouts a script's read forced (`getBoundingClientRect`,
    /// `getComputedStyle`, offsets) and what they cost in all.
    forced: u64 = 0,
    forced_us: u64 = 0,
    storage: u64 = 0,
    storage_us: u64 = 0,
    requests: u64 = 0,
    request_us: u64 = 0,
    /// What the restyles did: elements cascaded of those in the tree,
    /// boxes laid out of the boxes in the layouts made (the rest copied
    /// from the layout before, in so many subtrees), layouts kept (their
    /// boxes restyled in place), and restyles of everything.
    cascaded: u64 = 0,
    elements: u64 = 0,
    boxes: u64 = 0,
    boxes_of: u64 = 0,
    copied: u64 = 0,
    kept: u64 = 0,
    whole_styles: u64 = 0,

    fn since(now: Costs, then: Costs) Costs {
        var d: Costs = .{};
        inline for (std.meta.fields(Costs)) |f| @field(d, f.name) = @field(now, f.name) -| @field(then, f.name);
        return d;
    }
};
var costs: Costs = .{};
/// The totals when the last script element finished (`scriptRan`).
var costs_at_script: Costs = .{};

/// One line for a script element that took 10 ms or more — of fetching,
/// compiling or running, and of that the relayouts its reads forced, its
/// storage and its requests: a load's "scripts N ms" did not say which
/// (Wikipedia's portal, 750 ms of them on the board, 2026-12-15).
fn scriptRan(_: *anyopaque, name: []const u8, t: script.ScriptTimes) void {
    const d = costs.since(costs_at_script);
    costs_at_script = costs;
    const worst_us = worst_forced_us;
    worst_forced_us = 0;
    const widest = widest_fallback;
    widest_fallback = .{};
    if (t.fetch_ms + t.compile_ms + t.run_ms < 10) return;
    const base = if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name[i + 1 ..] else name;
    var line: [400]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: script {s} ({d} KB): fetch {d} ms, compile {d}, run {d}; in it {d} forced layouts ({d} ms), {d} storage calls ({d} ms), {d} requests ({d} ms)", .{ base[0..@min(base.len, 80)], t.bytes / 1024, t.fetch_ms, t.compile_ms, t.run_ms, d.forced, d.forced_us / 1000, d.storage, d.storage_us / 1000, d.requests, d.request_us / 1000 }) catch "webpage: script ran");
    // Where its time went, by the engine's profiler (`profile: …`): the
    // top functions by self time and the top native categories.
    if (t.compile_ms + t.run_ms >= 50) {
        _ = usys.log(glog, prof.summary(&vm, &line, .window, .functions));
        _ = usys.log(glog, prof.summary(&vm, &line, .window, .natives));
    }
    // Where the forced layouts' time went, what they restyled and laid
    // out, and what made the costliest: "5 forced layouts (2398 ms)" was
    // all the board said (2026-12-17).
    // And of the boxes, how many were laid out and how many copied from
    // the layout before, and the widest subtree that was as before and
    // was laid out again anyway (`layout.Fallback`).
    var wb: [80]u8 = undefined;
    const wide: []const u8 = if (widest.boxes > 0) std.fmt.bufPrint(&wb, "; the widest laid out again: {s}, {d} boxes", .{ widest.why.describe(), widest.boxes }) catch "" else "";
    var whyb: [300]u8 = undefined;
    const whys = whole_whys.describe(&whyb);
    whole_whys = .{};
    // (The counts are over the restyles in the span — a layout's boxes
    // counted once each layout — not one layout's: "87565 of 123509
    // boxes" was read as a page of 123,509 boxes, 2026-12-20.)
    // Three lines: the kernel takes 256 bytes of one, and the board's
    // single line lost its reasons and most of its costliest cause.
    if (d.forced == 0) return;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: its forced layouts: {d} relayouts, sheets {d} ms, styles {d}, layout {d}; restyled {d} of {d} elements in all ({d} whole), {d} kept their layout, {d} of {d} boxes laid out in all ({d} subtrees copied)", .{ d.relayouts, d.sheets_us / 1000, d.style_us / 1000, d.layout_us / 1000, d.cascaded, d.elements, d.whole_styles, d.kept, d.boxes, d.boxes_of, d.copied }) catch "webpage: its forced layouts");
    if (whys.len > 0 or wide.len > 0) _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: of its forced layouts{s}{s}", .{ whys, wide }) catch "webpage: of its forced layouts");
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: the costliest forced layout ({d} ms) for {s}", .{ worst_us / 1000, worst_forced_buf[0..worst_forced_len] }) catch "webpage: the costliest forced layout");
}

/// What the last restyle did, said after its cause: "restyled 12 of
/// 2,300 elements (broadest: …), kept the layout" — for the costliest
/// forced layout's line.
fn describeRestyle(buf: []u8) []const u8 {
    const r = last_restyle;
    if (r.whole) return std.fmt.bufPrint(buf, "; restyled whole ({s}), {d} boxes laid out", .{ r.why[0..@min(r.why.len, 70)], r.boxes }) catch buf[0..0];
    if (r.kept) return std.fmt.bufPrint(buf, "; restyled {d} of {d} elements (broadest: {s}), the layout kept", .{ r.cascaded, r.total, r.why[0..@min(r.why.len, 60)] }) catch buf[0..0];
    return std.fmt.bufPrint(buf, "; restyled {d} of {d} elements (broadest: {s}), {d} of {d} boxes laid out ({d} subtrees copied)", .{ r.cascaded, r.total, r.why[0..@min(r.why.len, 60)], r.boxes, r.of, r.copied }) catch buf[0..0];
}

/// A restyle's account in the running totals (`Costs`).
fn countRestyle() void {
    const r = last_restyle;
    costs.cascaded += r.cascaded;
    costs.elements += r.total;
    costs.boxes += r.boxes;
    costs.boxes_of += r.of;
    costs.copied += r.copied;
    if (r.kept) costs.kept += 1;
    if (r.whole) {
        costs.whole_styles += 1;
        whole_whys.note(r.why);
    }
}

/// Why the restyles since the last script element's line were whole,
/// the first few reasons with their counts: the board's "(24 whole)" did
/// not say (2026-12-20).
var whole_whys: struct {
    whys: [4][]const u8 = @splat(""),
    counts: [4]u32 = @splat(0),
    other: u32 = 0,

    fn note(w: *@This(), why: []const u8) void {
        for (&w.whys, &w.counts) |*y, *n| {
            if (n.* == 0) {
                y.* = why;
                n.* = 1;
                return;
            }
            if (std.mem.eql(u8, y.*, why)) {
                n.* += 1;
                return;
            }
        }
        w.other += 1;
    }

    fn describe(w: *const @This(), buf: []u8) []const u8 {
        var out: std.Io.Writer = .fixed(buf);
        for (w.whys, w.counts) |y, n| if (n > 0) out.print("; {d} whole for {s}", .{ n, y[0..@min(y.len, 60)] }) catch break;
        if (w.other > 0) out.print("; {d} for other reasons", .{w.other}) catch {};
        return out.buffered();
    }
} = .{};

/// A relayout a script's read forced: timed as one.
fn forcedRelayout() void {
    const t = usys.cycles();
    restyleFor(sheetsStale(), .later, .{ .changes = scripts.takenChanges() });
    costs.forced += 1;
    const us = usSince(t);
    costs.forced_us += us;
    // The costliest one a script element's run forced, what made it and
    // what it did, for its line (`scriptRan`).
    if (us >= worst_forced_us) {
        worst_forced_us = us;
        var rb: [160]u8 = undefined;
        const said = describeRestyle(&rb);
        const n = @min(cause_len, worst_forced_buf.len - said.len);
        @memcpy(worst_forced_buf[0..n], cause_buf[0..n]);
        @memcpy(worst_forced_buf[n..][0..said.len], said);
        worst_forced_len = n + said.len;
    }
}

var worst_forced_us: u64 = 0;
var worst_forced_buf: [360]u8 = undefined;
var worst_forced_len: usize = 0;

/// What the next request is for (`Sec-Fetch-Dest`), set around a fetch.
var next_dest: wire.Dest = .empty;

/// Which of the page's documents a request is for, as the engine says
/// (the realm a script runs in: a frame's, or the page's), and what for:
/// the `off` word's high half (`wire.Req`). The host answers for that
/// document only as it recorded it.
fn reqNow() wire.Req {
    return .{ .doc = if (force_req_doc) |d| d else if (scripts_up) scripts.requestDoc() else 0, .dest = next_dest };
}

/// Set around a request made for a frame's document by the page itself
/// (its linked sheet): the frame's slot, whatever realm runs.
var force_req_doc: ?u4 = null;

fn scriptFetch(_: *anyopaque, abs_url: []const u8) ?[]const u8 {
    next_dest = .script;
    defer next_dest = .empty;
    const body = fetchResource(abs_url, 4 << 20);
    // One line per script, with the arena's fill: the BBC's page filled
    // its 40 MB document arena with 2 MB of document on the device
    // (2026-09-28), and this is where the rest was to be found.
    var line: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: script {d} KB fetched (document {d} KB, layout {d} KB); {s}", .{ if (body) |b| b.len / 1024 else 0, docKB(), layoutKB(), abs_url[0..@min(abs_url.len, 120)] }) catch "webpage: script fetched");
    return body;
}

/// A fetched script's body, compiled: its bytes go back to the heap.
fn scriptRelease(_: *anyopaque, body: []const u8) void {
    arena().free(body);
}

/// A reclaim: the nodes this side holds by id stay.
fn scriptRoots(_: *anyopaque, p: *script.Page) void {
    if (page.focus) |id| p.markRoot(id);
    if (page.pressed) |id| p.markRoot(id);
}

/// A node's slot was reclaimed: its picture, if any, goes with it (the
/// id will name another node).
fn scriptSwept(_: *anyopaque, id: dom.NodeId) void {
    sweptIn(0, id);
}

/// A frame's node reclaimed: its picture goes (the node's number is the
/// next node's of that document).
fn scriptSweptFrame(_: *anyopaque, di: u32, id: dom.NodeId) void {
    sweptIn(di, id);
}

fn sweptIn(di: u32, id: dom.NodeId) void {
    var i: usize = 0;
    while (i < page.n_pictures) {
        if (page.pictures[i].node == id and page.pictures[i].di == di) {
            const pic = page.pictures[i].pic;
            page.pictures[i] = page.pictures[page.n_pictures - 1];
            page.n_pictures -= 1;
            dropPic(pic);
        } else i += 1;
    }
}

/// Between tasks: when the document heap has grown past the mark, the
/// detached nodes go back (`Page.reclaim`), and the next mark is twice
/// what stayed live. A page that re-renders on a timer (the BBC's
/// CSS-in-JS, React trees) holds only what it shows.
var reclaim_at: usize = 8 << 20;
/// The same for the bookkeeping heap, where a frame's documents and the
/// ones a script makes live (they are swept too since 2026-12-18).
var reclaim_meta_at: usize = 8 << 20;
fn maybeReclaim() void {
    if (!scripts_up or (doc_heap.live < reclaim_at and js_meta.live < reclaim_meta_at)) return;
    const before = doc_heap.live;
    const nodes_before = if (page.doc) |d| d.nodes.len else 0;
    const freed = scripts.reclaim();
    reclaim_at = @max(8 << 20, doc_heap.live * 2);
    reclaim_meta_at = @max(8 << 20, js_meta.live * 2);
    var line: [512]u8 = undefined;
    var rep: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: reclaimed {d} of {d} nodes: document {d} KB to {d} KB; script heap {d} KB, bookkeeping {s}", .{ freed, nodes_before, before / 1024, doc_heap.live / 1024, vm.heap.live_bytes / 1024, js_meta.report(&rep) }) catch "webpage: reclaimed");
}

fn scriptNow() f64 {
    return @floatFromInt(usys.nowMs());
}

var wall_unknown_said = false;

/// The time of day for the page's `Date`: the system's wall clock
/// (`clock_get`, no authority). The timers above run on milliseconds
/// since boot, which as a date is January 1970: every post on a site's
/// front page was "58 yr." old (2026-12-17). Before anyone has set the
/// clock there is no time of day to give; the page then counts from
/// 1970 as before, and says so once.
fn scriptWall() f64 {
    if (usys.wallMs()) |ms| return @floatFromInt(ms);
    if (!wall_unknown_said) {
        wall_unknown_said = true;
        _ = usys.warn(glog, "webpage: the wall clock is not set; the page's dates count from 1970");
    }
    return @floatFromInt(usys.nowMs());
}

fn scriptClock() u64 {
    return usys.nowMs();
}

fn scriptNsClock() u64 {
    return usys.cycles() * 1000 / @max(usys.cycleHz() / 1_000_000, 1);
}

/// A script asks where an element is: the layout is brought up to date
/// first (a browser flushes layout on such a read), then the box in CSS
/// pixels relative to the viewport.
fn scriptRect(_: *anyopaque, id: dom.NodeId) ?[4]f64 {
    if (scriptsDirty()) forcedRelayout();
    if (scripts.cur != 0) return frameRect(scripts.cur, id);
    const r = nodeRect(id) orelse return null;
    const s = zoomScale();
    return .{ r[0] / s, (r[1] - page.scroll_y) / s, r[2] / s, r[3] / s };
}

/// `elementFromPoint`: the current document's layout hit at a viewport
/// point (CSS pixels) — a frame's own when a frame's script asks.
fn scriptHit(_: *anyopaque, x: f64, y: f64) ?dom.NodeId {
    if (scriptsDirty()) forcedRelayout();
    const s = zoomScale();
    if (scripts.cur != 0) {
        frameLayoutNow(scripts.cur);
        const v = frames.ofDoc(scripts.cur) orelse return null;
        const l = v.l orelse return null;
        return web.layout.hitTestScrolled(l, x * s + v.scroll_x, y * s + v.scroll_y, v.scroll_x, v.scroll_y);
    }
    const l = page.layout orelse return null;
    return web.layout.hitTest(l, x * s, y * s + page.scroll_y, page.scroll_y);
}

/// The bindings' heavy scratch: the layout region's top, a stack the
/// native pops before it returns (nothing lays out in between).
fn scriptScratch(_: *anyopaque) std.mem.Allocator {
    return layoutArena();
}

/// A picture's natural size, from the store (`naturalWidth`): no restyle
/// or layout; null while none is decoded for it (not yet, broken, or
/// just inserted), which reads as 0.
fn scriptNatural(_: *anyopaque, id: dom.NodeId) ?[2]f64 {
    const p = pictureIn(scripts.cur, id) orelse return null;
    return pstore.pics[p.pic].size;
}

/// Where the host is with a picture of the current document (its
/// `complete`): unknown until a pass near the view takes it.
fn scriptPictureState(_: *anyopaque, id: dom.NodeId) script.PictureState {
    const p = pictureIn(scripts.cur, id) orelse return .unknown;
    return switch (pstore.pics[p.pic].state) {
        .pending => .pending,
        .loaded => .loaded,
        .failed => .failed,
    };
}

fn scriptComputed(_: *anyopaque, id: dom.NodeId, name: []const u8, buf: []u8) ?[]const u8 {
    if (scriptsDirty()) forcedRelayout();
    const styles = if (scripts.cur != 0) (frameStyles(scripts.cur) orelse return null) else page.styles orelse return null;
    if (id >= styles.computed.len) return null;
    return web.style.propertyText(styles.get(id), name, buf);
}

fn scriptComputedPseudo(_: *anyopaque, id: dom.NodeId, pe: u8, name: []const u8, buf: []u8) ?[]const u8 {
    if (scriptsDirty()) forcedRelayout();
    const styles = if (scripts.cur != 0) (frameStyles(scripts.cur) orelse return null) else page.styles orelse return null;
    if (id >= styles.computed.len) return null;
    return web.style.pseudoPropertyText(styles, id, @enumFromInt(pe), name, buf);
}

// ------------------------------------------- requests that do not block

/// The page's requests at its host that it does not wait for (`pagenet`):
/// a script's own, and the subresources started early.
var net_page: pagenet.Net = .{ .cb = .{ .call = call, .data = netData, .alloc = arena, .deliver = netDeliver, .log = netLog } };
var net_reqs: [pagenet.max_reqs]pagenet.Req = undefined;
/// A synchronous XMLHttpRequest's arrivals come inside its script.
var net_nested = false;

fn netData() []u8 {
    return data[0..data_len];
}

fn netLog(text: []const u8) void {
    _ = usys.log(glog, text);
}

fn netDeliver(js_id: u32, d: pagenet.Delivery) void {
    if (!scripts_up) return;
    const sd: script.NetDelivery = switch (d) {
        .head => |h| .{ .head = .{ .status = h.status, .url = h.url, .ct = h.ct, .redirected = h.redirected, .headers = h.headers, .@"opaque" = h.@"opaque" } },
        .chunk => |c| .{ .chunk = c },
        .end => |e| .{ .end = e },
    };
    scripts.netDeliver(js_id, sd, net_nested);
}

/// The host's news (`fetches`, in answer to `poll` or `next`): each
/// request it names taken once, a script's delivered as a task; then
/// what a delivery asked for (a timer, a navigation).
fn netNews(mask: u64) void {
    const t0 = usys.nowMs();
    net_page.pump(mask, web.eventloop.frame_ms);
    if (!scripts_up) return;
    const ms = usys.nowMs() - t0;
    if (ms > 0) noteTask("network answers", ms);
    maybeReclaim();
    scheduleWake();
    runPendingNavigation();
}

/// A subresource the page will ask for soon: its fetch starts now, at
/// `prio`, beside the others (a `whole` request found by its URL when
/// `fetchResourceInto` asks). Nothing for a URL started already, one
/// that is not fetched (`data:`), or a host that makes requests whole.
fn prefetch(url_text: []const u8, prio: web.netqueue.Priority, image: bool) void {
    if (!std.ascii.startsWithIgnoreCase(url_text, "http:") and !std.ascii.startsWithIgnoreCase(url_text, "https:")) return;
    if (net_page.findWhole(url_text, reqNow().doc) != null) return;
    net_page.next_req = reqNow();
    _ = net_page.start(url_text, false, "", "", "", .whole, prio, 4 << 20, image, 0);
}

fn scriptPrefetch(_: *anyopaque, abs_url: []const u8, prio: u3) void {
    next_dest = .script;
    defer next_dest = .empty;
    prefetch(abs_url, std.enums.fromInt(web.netqueue.Priority, prio) orelse .rest, false);
}

/// Whether `fetchResource(abs_url)` would not wait on the network: true
/// unless what was started early for it is still on its way.
fn scriptReady(_: *anyopaque, abs_url: []const u8) bool {
    const h = net_page.findWhole(abs_url, reqNow().doc) orelse return true;
    return net_page.ended(h);
}

fn scriptStart(_: *anyopaque, url_text: []const u8, post: bool, body: []const u8, origin: []const u8, headers: []const u8, keepalive: bool, detached: bool, creds: script.Creds, no_cors: bool) ?u32 {
    costs.requests += 1;
    net_page.next_req = reqNow();
    net_page.next_no_cors = no_cors;
    defer net_page.next_no_cors = false;
    const h = net_page.start(url_text, post, body, origin, headers, if (detached) .detached else .stream, if (detached) .rest else .fetch, 0, false, @intFromEnum(creds)) orelse return null;
    if (net_page.get(h)) |r| r.keepalive = keepalive;
    return h;
}

fn scriptAbort(_: *anyopaque, id: u32) void {
    net_page.drop(id, false);
}

fn scriptWait(_: *anyopaque, id: u32) void {
    const t = usys.cycles();
    defer costs.request_us += usSince(t);
    net_nested = true;
    defer net_nested = false;
    net_page.waitStream(id);
}

fn scriptNote(_: *anyopaque, id: u32, what: []const u8) void {
    if (std.mem.startsWith(u8, what, "read:")) net_page.note(id, what[5..]) else net_page.sayAbout(id, what);
}

/// A script's request: the resource whole through the host's broker,
/// any status (a 404 is an answer, not a refusal), capped at 4 MB.
fn scriptRequest(_: *anyopaque, a: std.mem.Allocator, url_text: []const u8, post: bool, body: []const u8, origin: []const u8, out: *script.Response) bool {
    const t = usys.cycles();
    const t_ms = usys.nowMs();
    costs.requests += 1;
    defer costs.request_us += usSince(t);
    defer sayWholeRequest(url_text, post, out, t_ms);
    switch (openUrlFrom(url_text, post, body, origin)) {
        .ok => |st| out.status = @intCast(@min(st, 999)),
        .refused => |code| {
            out.refused = @tagName(code);
            return false;
        },
    }
    out.url = a.dupe(u8, res_url[0..res_url_len]) catch return false;
    out.content_type = a.dupe(u8, res_type[0..res_type_len]) catch return false;
    var bytes: std.ArrayList(u8) = .empty;
    while (true) {
        const chunk = switch (call(.{ .read = .{ .max = data_len } })) {
            .chunk => |c| c,
            else => {
                out.refused = "protocol";
                return false;
            },
        };
        const n = @min(chunk.len, data_len);
        if (bytes.items.len + n > (4 << 20)) {
            _ = call(.cancel);
            out.refused = "too_large";
            return false;
        }
        bytes.appendSlice(a, data[0..n]) catch {
            _ = call(.cancel);
            out.refused = "memory";
            return false;
        };
        switch (std.enums.fromInt(wire.ChunkEnd, chunk.done) orelse .failed) {
            .more => {},
            .done => {
                out.body = bytes.items;
                return true;
            },
            .failed => {
                out.refused = "the body was cut short";
                return false;
            },
        }
    }
}

/// A frame's navigation (`Host.frame_load`): slot `slot`'s document,
/// from document `parent`, opened as a frame navigation and read whole
/// (a document's cap). The host records what it admitted; a refusal
/// says why (`framing`: the document forbids being framed here).
fn scriptFrameLoad(_: *anyopaque, a: std.mem.Allocator, url_text: []const u8, parent: u4, slot: u4, policy: u3, out: *script.Response) bool {
    const t = usys.cycles();
    costs.requests += 1;
    defer costs.request_us += usSince(t);
    const t_ms = usys.nowMs();
    // A frame's form posted: the navigation carries its body (the host
    // opens it as a POST from the frame's parent, as it records frames).
    const post_body = scripts.frame_nav_body;
    switch (openUrlReq(url_text, post_body != null, post_body orelse "", "", 0, .{ .doc = parent, .target = slot, .policy = policy, .frame_nav = true })) {
        .ok => |st| out.status = @intCast(@min(st, 999)),
        .refused => |code| {
            out.refused = @tagName(code);
            var line: [400]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: frame {d}: {s} refused: {s} in {d} ms", .{ slot, pagenet.urlNoQuery(url_text), out.refused, usys.nowMs() -| t_ms }) catch "webpage: frame refused");
            return false;
        },
    }
    out.url = a.dupe(u8, res_url[0..res_url_len]) catch return false;
    out.content_type = a.dupe(u8, res_type[0..res_type_len]) catch return false;
    var bytes: std.ArrayList(u8) = .empty;
    while (true) {
        const chunk = switch (call(.{ .read = .{ .max = data_len } })) {
            .chunk => |c| c,
            else => {
                out.refused = "protocol";
                return false;
            },
        };
        const n = @min(chunk.len, data_len);
        if (bytes.items.len + n > (8 << 20)) {
            _ = call(.cancel);
            out.refused = "too_large";
            return false;
        }
        bytes.appendSlice(a, data[0..n]) catch {
            _ = call(.cancel);
            out.refused = "memory";
            return false;
        };
        switch (std.enums.fromInt(wire.ChunkEnd, chunk.done) orelse .failed) {
            .more => {},
            .done => break,
            .failed => {
                out.refused = "the body was cut short";
                return false;
            },
        }
    }
    out.body = bytes.items;
    var line: [400]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: frame {d}: {s} \u{2192} {d} {s} {d} KB in {d} ms", .{ slot, pagenet.urlNoQuery(out.url), out.status, mimeOf(out.content_type), (out.body.len + 1023) / 1024, usys.nowMs() -| t_ms }) catch "webpage: frame loaded");
    return true;
}

/// The fetch line for a script's request made whole (a host that serves
/// no request without waiting): the same words as `pagenet.Net.say`.
fn sayWholeRequest(url_text: []const u8, post: bool, out: *const script.Response, t0: u64) void {
    var line: [400]u8 = undefined;
    const u = pagenet.urlNoQuery(url_text);
    const text = if (out.refused.len > 0)
        std.fmt.bufPrint(&line, "webpage: fetch {s} {s} failed: {s} in {d} ms (made whole: the page waited)", .{ if (post) "POST" else "GET", u, out.refused, usys.nowMs() -| t0 }) catch "webpage: fetch failed"
    else
        std.fmt.bufPrint(&line, "webpage: fetch {s} {s} \u{2192} {d} {s} {d} KB in {d} ms (made whole: the page waited)", .{ if (post) "POST" else "GET", u, out.status, mimeOf(out.content_type), (out.body.len + 1023) / 1024, usys.nowMs() -| t0 }) catch "webpage: fetch";
    _ = usys.log(glog, text);
}

/// A script's navigation is taken once the script is done: a page
/// cannot tear its own document down under a running script.
var nav_pending = false;
var nav_url: [2048]u8 = undefined;
var nav_len: usize = 0;
/// The same for a form a script submits and a link a script clicks
/// (`requestSubmit()`, `submit()`, `a.click()`): the load they ask for
/// waits here, with its method and body. Taken at once it replaced the
/// document and the script engine under the script that asked, whose
/// frames then unwound into the new page's engine (2026-12-17: a
/// site's entry page that submits a form from a promise job faulted
/// with "integer overflow" once the page it led to had loaded).
var nav_post = false;
var nav_body: [16 * 1024]u8 = undefined;
var nav_body_len: usize = 0;
/// Set while a script's own submit or click is being carried out.
var from_script = false;

fn scriptNavigate(_: *anyopaque, abs_url: []const u8) void {
    nav_len = @min(abs_url.len, nav_url.len);
    @memcpy(nav_url[0..nav_len], abs_url[0..nav_len]);
    nav_post = false;
    nav_pending = true;
}

fn runPendingNavigation() void {
    if (!nav_pending) return;
    nav_pending = false;
    var line: [1024]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: script navigates to {s}", .{nav_url[0..@min(nav_len, 180)]}) catch "webpage: script navigates");
    const post = nav_post;
    nav_post = false;
    if (!post and scripts_up and scripts.followFragment(nav_url[0..nav_len])) {
        afterScript();
        return;
    }
    load(nav_url[0..nav_len], post, if (post) nav_body[0..nav_body_len] else "");
}

/// A load that a form or a link asks for: at once from the user's own
/// click or key, after the running script from a script's.
fn go(target: []const u8, post: bool, body: []const u8) void {
    if (!from_script) return load(target, post, body);
    if (target.len > nav_url.len or body.len > nav_body.len) {
        _ = usys.warn(glog, "webpage: a script's submit is too long to carry; dropped");
        return;
    }
    nav_len = target.len;
    @memcpy(nav_url[0..nav_len], target);
    nav_post = post;
    nav_body_len = body.len;
    @memcpy(nav_body[0..body.len], body);
    nav_pending = true;
}

/// The document's URL or title changed under script: the host's chrome
/// follows (the address bar, the tab's title). A URL says how it came
/// (an entry pushed, rewritten or stepped to) and where in the
/// document's entries the page is: the window's history is built of
/// them, and none of them is a load.
fn scriptChanged(_: *anyopaque, what: script.Changed, text: []const u8) void {
    switch (what) {
        .url => {
            page.url_len = @min(text.len, page.url_buf.len);
            @memcpy(page.url_buf[0..page.url_len], text[0..page.url_len]);
            const kind: wire.UrlKind = switch (scripts.url_change) {
                .push => .push,
                .replace => .replace,
                .traverse => .traverse,
            };
            const n = @min(page.url().len, data_len);
            @memcpy(data[0..n], page.url()[0..n]);
            event(.url, n, wire.packUrlKind(kind, scripts.history_index));
        },
        .title => eventText(.title, text),
    }
}

fn scriptSubmit(_: *anyopaque, form: dom.NodeId) void {
    if (scripts.cur != 0) return frameSubmitOf(scripts.cur, form, null);
    const was = from_script;
    from_script = true;
    defer from_script = was;
    submitFormOf(form, null);
}

fn scriptActivate(_: *anyopaque, id: dom.NodeId) void {
    const was = from_script;
    from_script = true;
    defer from_script = was;
    activateIn(scripts.cur, id, false);
}

/// A value longer than one data buffer, read back by pieces: the
/// page's own copy, kept for the next long value.
var long_value: std.ArrayList(u8) = .empty;

/// `localStorage`, `sessionStorage` and `document.cookie`: the host
/// keeps them, for the origin of the document it served this page; one
/// call per operation, and a value longer than the data buffer goes by
/// pieces (`set_more`, `get_from`).
fn scriptStorage(_: *anyopaque, op: script.StorageOp, session: bool, k: []const u8, v: []const u8, buf: []u8) script.StorageResult {
    const t_call = usys.cycles();
    costs.storage += 1;
    defer costs.storage_us += usSince(t_call);
    const wop: wire.StorageOp = switch (op) {
        .get => .get,
        .set => .set,
        .remove => .remove,
        .clear => .clear,
        .key_at => .key_at,
        .length => .length,
        .usage => .usage,
        .cookie_get => .cookie_get,
        .cookie_set => .cookie_set,
        .cookie_enabled => .cookie_enabled,
    };
    const flag: u64 = (if (session) wire.storage_session else 0) | (@as(u64, reqNow().doc) << wire.storage_frame_shift);
    if (k.len > data_len) return .quota;
    var key_len: u64 = k.len;
    var val: []const u8 = v;
    if (op == .key_at) {
        key_len = std.fmt.parseInt(u64, k, 10) catch return .none;
    } else {
        // A long value goes ahead in pieces the host holds until the
        // `set` that ends it.
        while (k.len + val.len > data_len) {
            const n = data_len;
            @memcpy(data[0..n], val[0..n]);
            switch (call(.{ .storage = .{ .op = @intFromEnum(wire.StorageOp.set_more) | flag, .key_len = 0, .value_len = n } })) {
                .ok => val = val[n..],
                else => return .quota,
            }
        }
        @memcpy(data[0..k.len], k);
        @memcpy(data[k.len .. k.len + val.len], val);
    }
    switch (call(.{ .storage = .{ .op = @intFromEnum(wop) | flag, .key_len = key_len, .value_len = val.len } })) {
        .ok => return .ok,
        .none => return .none,
        .text => |t| {
            const n = @min(@min(t.len, data_len), buf.len);
            @memcpy(buf[0..n], data[0..n]);
            return .{ .text = buf[0..n] };
        },
        // A value longer than the buffer: its length, then its pieces.
        .count => |c| if (op != .get) return .{ .count = @intCast(@min(c.n, std.math.maxInt(u32))) } else {
            const total: usize = @intCast(@min(c.n, web.sitestore.quota));
            long_value.resize(js_meta.allocator(), total) catch return .none;
            var at: usize = 0;
            while (at < total) {
                @memcpy(data[0..k.len], k);
                switch (call(.{ .storage = .{ .op = @intFromEnum(wire.StorageOp.get_from) | flag, .key_len = k.len, .value_len = at } })) {
                    .text => |t| {
                        const n = @min(@min(t.len, data_len), total - at);
                        if (n == 0) break;
                        @memcpy(long_value.items[at .. at + n], data[0..n]);
                        at += n;
                    },
                    else => break,
                }
            }
            return .{ .text = long_value.items[0..at] };
        },
        .refused => |r| return if (r.code == @intFromEnum(wire.RefuseCode.quota)) .quota else .none,
        else => return .none,
    }
}

fn scriptScroll(_: *anyopaque, x: f64, y: f64) void {
    if (scripts.cur != 0) {
        // A frame's own `scrollTo`: its view moves (across too), its box
        // is damage.
        frameLayoutNow(scripts.cur);
        frames.scrollTo(&scripts, scripts.cur, x * zoomScale(), y * zoomScale(), zoomScale());
        takeFrameDamage();
        return;
    }
    if (scrollTo(y * zoomScale())) paintAll();
    if (scripts_up) scripts.setScroll(0, page.scroll_y / zoomScale());
}

/// Whether a document can run any script at all: a script element (in
/// any namespace), an event-handler attribute, a `javascript:` URL, or
/// a frame (whose own document may hold any of those). A page without
/// them never needs the engine, and bringing it up — the VM, 91
/// interfaces, the window's natives, a 47 KB prelude — was the whole
/// "scripts" phase of a script-less page's load (160 ms of 630 on the
/// fixture's front page, 2026-10-09).
fn needsScripts(doc: *dom.Document) bool {
    var w = doc.walk(dom.document_id);
    while (w.next()) |id| {
        const n = doc.get(id);
        if (n.kind != .element) continue;
        const tag = n.name;
        if (std.mem.eql(u8, tag, "script") or std.mem.eql(u8, tag, "iframe") or std.mem.eql(u8, tag, "frame") or std.mem.eql(u8, tag, "object") or std.mem.eql(u8, tag, "embed")) return true;
        for (n.attrs.items) |at| {
            if (at.name.len > 2 and at.name[0] == 'o' and at.name[1] == 'n') return true;
            const v = std.mem.trimStart(u8, at.value, " \t\r\n\x0c");
            if (v.len >= 11 and std.ascii.eqlIgnoreCase(v[0..11], "javascript:")) return true;
        }
    }
    return false;
}

/// Bring the engine up for the current document and run its scripts.
fn runScripts(doc: *dom.Document) void {
    if (!scripting) return;
    if (!needsScripts(doc)) {
        _ = usys.log(glog, "webpage: no scripts in the document; the engine stays down");
        return;
    }
    // Both heaps start over with nothing committed: the last
    // document's scripts gave back all they had.
    js_meta.resetBacked(0);
    _ = js_reg.reset(0);
    long_value = .empty; // its memory was the old heap's
    // A page's scripts get a shallower stack than the runner's: 64K
    // values and 4,000 frames (the defaults cost 4 MB of the 8 here).
    vm.initWith(&js_region, js_meta.allocator(), .{ .stack_values = 1 << 16, .max_frames = 4000, .meta_stride = js_meta_buf.len / 8, .backing = &js_reg }) catch {
        _ = usys.warn(glog, "webpage: the script engine did not fit its heap");
        return;
    };
    // The collector reads the native stack for cells a native holds in
    // a local, up to this bound. The engine's own default is the frame
    // that set it up, which is only right if every later entry runs
    // below it: this one is set up deep inside a load, and a timer or a
    // job entered from the serve loop runs in frames above that. A map
    // callback then collected the array `Array.prototype.map` was
    // filling (2026-12-17, a fault at 0x12 on a site's front page; worse
    // once a script's navigation loaded the next page from inside the
    // last one's load). The top of the domain's own frame is above all
    // of them.
    vm.heap.stack_hi = stack_top;
    vm.heap.stack_lo = scriptStackFloor();
    // The collections' time, for the load's account (`sayWallTime`).
    vm.heap.gc_clock = profClock;
    vm.heap.after_collect = metaAfterCollect;
    // A new engine counts from nought (it is made after `load_t0`).
    load_gcs = 0;
    load_gc_ns = 0;
    // The engine's profiler, a sample a millisecond: a slow script's
    // top functions and natives on one line (`scriptRan`).
    prof = js.profile.Profiler.init(js_meta.allocator(), profClock, 1_000_000);
    prof.attach(&vm);
    vm.host_now = scriptNow;
    vm.host_wall = scriptWall;
    scripts_up = true;
    // The bindings cascade a frame's document themselves (the page lays
    // out only its own): they need the user-agent sheet, parsed once.
    _ = uaSheet(env());
    scripts.init(&vm, doc, js_meta.allocator(), .{ .ctx = @ptrCast(&page), .log = scriptLog, .fetch = scriptFetch, .release = scriptRelease, .roots = scriptRoots, .swept = scriptSwept, .swept_frame = scriptSweptFrame, .picture_state = scriptPictureState, .rect = scriptRect, .natural = scriptNatural, .computed = scriptComputed, .computed_pseudo = scriptComputedPseudo, .scroll = scriptScroll, .element_scroll = scriptElementScroll, .element_scroll_x = scriptElementScrollX, .scroll_size = scriptScrollSize, .boxes = scriptBoxes, .request = scriptRequest, .frame_load = scriptFrameLoad, .start = scriptStart, .abort = scriptAbort, .wait = scriptWait, .note = scriptNote, .prefetch = scriptPrefetch, .ready = scriptReady, .storage = scriptStorage, .navigate = scriptNavigate, .changed = scriptChanged, .submit = scriptSubmit, .activate = scriptActivate, .focused = scriptFocused, .ran = scriptRan, .ua_sheet = &ua_sheet.?, .scratch = scriptScratch, .clock = scriptClock, .ns_clock = scriptNsClock, .hit = scriptHit, .frames = true }) catch {
        _ = usys.warn(glog, "webpage: the bindings did not fit");
        return;
    };
    scripts.setViewport(@intCast(vw), @intCast(vh));
    scripts.setUrl(page.url()) catch {};
    costs_at_script = costs;
    // The parser-blocking scripts only: the deferred, async and module
    // ones, DOMContentLoaded and load are tasks of the serve loop's
    // (`continueLoad`), with input and frames between them.
    scripts.beginScripts();
    scheduleWake();
}

fn stopScripts() void {
    // The frames' views die with the documents they show.
    frames.dropAll(false);
    frames.release();
    frame_dmg_n = 0;
    frame_dmg_all = false;
    focus_di = 0;
    press_di = 0;
    press_frame_node = null;
    hover_di = 0;
    if (!scripts_up) return;
    js.profile.Profiler.detach(&vm);
    prof.deinit();
    scripts.deinit();
    vm.deinit();
    scripts_up = false;
    // The engine's memory goes back with it.
    js_meta.resetBacked(0);
    _ = js_reg.reset(0);
}

/// After a script ran: if it changed the document, lay out and paint
/// again; and if a timer is pending, ask the host for the wake.
fn afterScript() void {
    if (!scripts_up) return;
    // The sheets are asked (`sheets_kept`: parsed only when a script
    // added one, filtered again only for a key a dropped rule waits for)
    // and the change painted where the layout says it shows — whole
    // when it shows where no box says (`dirty_unseen`).
    // A frame's change alone lays that frame out and paints its box
    // (`refreshFrames`).
    const frames_changed = scripts.takeFramesDirty();
    if (scriptsDirty()) {
        relayoutChanged();
        // A restyle that found nothing to lay out did not sync the frames.
        if (frames_changed) refreshFrames();
    } else if (paint_owed) {
        // A read forced a layout and nothing changed after it: the
        // paint it put off, where it differs from the screen.
        if (frames_changed) syncFrames();
        paintOwed();
    } else if (frames_changed) refreshFrames();
    scheduleWake();
    // A listener added since may cancel a wheel or take a key: the
    // window hears it (when it changed).
    sayScrolling();
    runPendingNavigation();
}

/// A relayout for a change the scripts made (its cause in `cause`):
/// painted where it shows. A relayout during a scroll says so on the
/// scroll's line (`sayScrollStats`).
fn relayoutChanged() void {
    noteScrollCause(cause());
    restyleFor(sheetsStale(), .damage, .{ .changes = scripts.takenChanges() });
}

fn noteScrollCause(text: []const u8) void {
    if (scroll_stats.steps == 0 or scroll_cause_len > 0) return;
    scroll_cause_len = @min(text.len, scroll_cause_buf.len);
    @memcpy(scroll_cause_buf[0..scroll_cause_len], text[0..scroll_cause_len]);
}

/// A layout or a scroll since the observers were last updated: the
/// serve loop's turn ends with their update (`renderObservers`), once
/// however many layouts and scroll steps the command made.
var observers_owed = false;
/// Where the observed elements' boxes are in the current layout (in the
/// layout arena, so gone with it; `costs.relayouts` names the layout).
var box_cache: web.boxes.Cache = .{};
/// Relayouts that kept the layout, its boxes only restyled (a colour on
/// hover): the boxes did not move, so the observers' places stand.
var kept_layouts: u64 = 0;
/// What the observer updates cost, said on the `idle` after them.
var obs_stats: struct { updates: u64 = 0, us: u64 = 0, worst_us: u64 = 0, targets: u64 = 0, passes: u64 = 0, after_us: u64 = 0, forced_us: u64 = 0 } = .{};

/// The observers ask where their targets are: from the layout as it is
/// (laid out first only when a script changed the document since, as for
/// `getBoundingClientRect` — which within the update happens only after
/// a resize observer's callback did).
fn scriptBoxes(_: *anyopaque, q: []const script.BoxQuery, out: []script.BoxAnswer) void {
    if (scriptsDirty()) forcedRelayout();
    const l = page.layout orelse return;
    const s = zoomScale();
    box_cache.answer(layoutArena(), l, costs.relayouts - kept_layouts, .{ .scroll_y = page.scroll_y, .scale = s, .width = @as(f64, @floatFromInt(vw)) / s, .height = @as(f64, @floatFromInt(vh)) / s }, q, out);
}

/// A rendering opportunity's observer step (HTML's "update the
/// rendering"): the resize observers' loop and the intersection
/// observations, over the layout the command just made or scrolled.
/// What a resize observer's callback changed is laid out and painted
/// here; an intersection observer's entries go to a task (a wake).
fn renderObservers() void {
    observers_owed = false;
    if (!scripts_up or !scripts.observing()) return;
    const t = usys.cycles();
    const passes = box_cache.passes;
    const forced_before = costs.forced_us;
    scripts.updateObservers();
    const t_after = usys.cycles();
    // What a callback changed, laid out and painted in this frame.
    if (scriptsDirty()) relayoutChanged() else if (paint_owed) paintOwed();
    observers_owed = false;
    const us = usSince(t);
    obs_stats.updates += 1;
    obs_stats.us += us;
    obs_stats.worst_us = @max(obs_stats.worst_us, us);
    obs_stats.targets = scripts.obs.targets;
    obs_stats.passes += box_cache.passes - passes;
    obs_stats.after_us += usSince(t_after);
    obs_stats.forced_us += costs.forced_us -| forced_before;
    scheduleWake();
    runPendingNavigation();
}

fn sayObserverStats() void {
    const st = obs_stats;
    obs_stats = .{};
    if (st.updates == 0) return;
    var line: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: observers updated {d} times for {d} targets: {d} us each (worst {d}); {d} passes over the boxes, the layouts callbacks' reads forced {d} us, what callbacks changed laid out and painted {d} us", .{ st.updates, st.targets, st.us / st.updates, st.worst_us, st.passes, st.forced_us, st.after_us }) catch "webpage: observers updated");
}

/// The document's sheets, each source parsed once and filtered by what
/// the document has (`web.sheetcache`): in the document heap, gone with
/// it. Every relayout a change made asks it, and it answers the list it
/// has at once unless a sheet changed or a key a dropped rule waits for
/// appeared (Wikipedia's portal adds `lang-list-active` to the body when
/// its button is clicked, and the rule that opens the list had been
/// dropped at load, 2026-12-15). Each asking re-read and re-parsed every
/// sheet before: 27 ms of a 62 ms forced layout on Reddit's front page
/// on the host, about half of the 270-480 ms one cost on the board
/// (2026-12-17).
var sheets_kept: ?web.sheetcache.Cache = null;

/// What a change of the document asks of the sheets: a relayout reads
/// them through `sheets_kept`, which costs nothing when nothing they
/// depend on changed.
fn sheetsStale() bool {
    return true;
}

/// Whether a script changed the document since the last ask: its
/// account (`script.Change`) is kept for the log (`cause`), and whether
/// some change paints where no box says so (`dirty_unseen`), which a
/// damage paint cannot show.
fn scriptsDirty() bool {
    if (!scripts_up or !scripts.takeDirty()) return false;
    if (scripts.taken_unseen) {
        dirty_unseen = true;
        paint_epoch +%= 1;
    }
    var buf: [200]u8 = undefined;
    noteCause(scripts.describeTaken(&buf));
    return true;
}

/// A change since the screen was last painted from the layout shows
/// where no box or style says so: the next paint is whole.
var dirty_unseen = false;

/// What made the last relayout, for the log; and the first relayout's
/// cause during a scroll (`sayScrollStats`).
var cause_buf: [200]u8 = undefined;
var cause_len: usize = 0;
var scroll_cause_buf: [200]u8 = undefined;
var scroll_cause_len: usize = 0;

fn noteCause(text: []const u8) void {
    cause_len = @min(text.len, cause_buf.len);
    @memcpy(cause_buf[0..cause_len], text[0..cause_len]);
}

fn cause() []const u8 {
    return cause_buf[0..cause_len];
}

/// The page cannot wait on a clock and its host at once, so the host
/// keeps the clock: tell it when the next timer or frame is due.
fn scheduleWake() void {
    const now: f64 = @floatFromInt(usys.nowMs());
    var due: ?f64 = if (scripts_up) scripts.nextTaskDue() else null;
    // Animation frames: the next rendering opportunity.
    if (scripts_up and scripts.framesWanted()) due = @min(due orelse std.math.inf(f64), @as(f64, @floatFromInt(loop.last_render_ms + web.eventloop.frame_ms)));
    // A running transition or animation wants the next frame.
    if (anim.running()) due = @min(due orelse std.math.inf(f64), now + web.animate.frame_ms);
    // Idle callbacks, once their next period may start.
    if (scripts_up and scripts.idle_wanted) due = @min(due orelse std.math.inf(f64), @as(f64, @floatFromInt(idle_not_before)));
    // A caret blinks: the field's next turn.
    if (has_pixels and focusedField() != null) due = @min(due orelse std.math.inf(f64), @as(f64, @floatFromInt(caret_turned_ms + blink_ms)));
    const at = due orelse return;
    const delay: u64 = if (at > now) @intFromFloat(at - now) else 0;
    event(.wake, delay, 0);
}

/// The window's Back or Forward over this document's own entries:
/// `popstate` and no load, as a browser does. A page with no entry there
/// (its scripts are off, or it is a new document since the window
/// counted) says so and does nothing: the window's history is out of
/// step, and loading something in its place would hide that.
fn traverse(delta: i64) void {
    const moved = scripts_up and (scripts.traverse(delta) catch false);
    if (!moved) {
        var line: [160]u8 = undefined;
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: no entry {d} away in this document's history; nothing done", .{delta}) catch "webpage: no such entry in the document's history");
        return;
    }
    afterScript();
}

/// The host's `tick`: run what is due, then what follows from it.
fn tick() void {
    relayouts_at_tick = costs.relayouts;
    if (scripts_up and !scripts.loadTasksLeft()) {
        const t0 = usys.nowMs();
        _ = scripts.runDueUntil(@floatFromInt(t0), @floatFromInt(t0 + web.eventloop.frame_ms));
        noteTask(scripts.last_task_name, usys.nowMs() - t0);
        maybeReclaim();
        afterScript();
    }
    // A frame of what animates: this moment's values over the styles
    // the cascade gave (a script that changed the document restyled
    // above, and that applied this moment's values already).
    if (anim.running()) {
        if (run_stats.began_ms == 0) run_stats.began_ms = usys.nowMs();
        if (costs.relayouts == relayouts_at_tick) animFrame() else run_stats.restyles += 1;
        if (!anim.running()) sayRun();
    } else if (run_stats.frames > 0) sayRun();
    // The caret's turn: shown or hidden for the next half second.
    if (has_pixels) if (focusedField()) |id| {
        const now = usys.nowMs();
        if (now >= caret_turned_ms + blink_ms) {
            caret_on = !caret_on;
            caret_turned_ms = now;
            paintField(id);
        }
    };
    scheduleWake();
}

/// The relayouts done when this tick began: one since is a restyle the
/// tick's scripts made, which applied the animations' values already.
var relayouts_at_tick: u64 = 0;

/// Rasterized glyphs, kept across navigations.
var glyph_heap: [web.budget.glyphs]u8 = undefined;
/// The user-agent stylesheet, parsed once.
var ua_heap: [web.budget.ua_sheet]u8 = undefined;
var ua_sheet: ?web.style.Sheet = null;
/// The pictures (`web.picstore`): the decoded pixels of those at or
/// near the view, at the size they are drawn, and the files they came
/// from while there is room, in one store of `max_picture_bytes`; the
/// pictures far from the view let go when it is full, and decoded again
/// when they come back. A picture's file and its decoder's working
/// memory pass through the scratch, reset per picture, so a site's
/// images cannot outgrow the document's arena (Wikipedia's front page
/// did, 2026-09-18).
var picture_heap: [max_picture_bytes]u8 align(4096) linksection(usys.reserved) = undefined;
var picture_bits: [Region.bitsFor(max_picture_bytes)]u64 = undefined;
var picture_reg: Region = undefined;
var picture_pics: [max_pictures + max_backgrounds]web.picstore.Pic = undefined;
var pstore: web.picstore.Store = undefined;
/// The background pictures' URLs, for the page.
var bg_href_heap: [64 << 10]u8 = undefined;
var bg_href_fba: std.heap.FixedBufferAllocator = undefined;
var picture_scratch: [web.budget.picture_scratch]u8 align(4096) linksection(usys.reserved) = undefined;
var scratch_bits: [Region.bitsFor(web.budget.picture_scratch)]u64 = undefined;
var scratch_reg: Region = undefined;
/// A bump allocator over the scratch, committing as it goes.
var picture_scratch_fba: mosslib.commit.Bump = undefined;
/// Between pictures the scratch is a paint's: its layers in the bottom,
/// and in the top `web.budget.kept_surfaces` the filtered surfaces kept
/// from one paint to the next (`web.paint.Surfaces`), good while only
/// the scroll changes; a picture's decode takes the whole scratch back.
var kept_surfaces: web.paint.Surfaces = .{};
var paint_notes: web.paint.Notes = .{};
var paint_notes_said: u32 = 0;

/// The picture scratch for a picture's file and decoder: all of it, the
/// kept surfaces let go.
fn pictureScratch() std.mem.Allocator {
    kept_surfaces.dropAll();
    picture_scratch_fba = mosslib.commit.Bump.init(&scratch_reg, picture_scratch.len);
    return picture_scratch_fba.allocator();
}

/// What the page is doing, for the out-of-memory line.
var phase: []const u8 = "loading";

/// The page's last word to its host before it exits (once: a panic in
/// the saying of it must not recurse): the window shows it where the
/// page was.
var said_last = false;
fn lastWord(why: []const u8) void {
    if (said_last or host == 0 or data_len == 0) return;
    said_last = true;
    const n = @min(why.len, data_len);
    @memcpy(data[0..n], why[0..n]);
    _ = usys.callTyped(wire.PageReq, wire.HostResp, host, .{ .event = .{ .kind = @intFromEnum(wire.Event.ended), .a = n, .b = 0 } }, 0);
}

fn outOfMemory() noreturn {
    var line: [256]u8 = undefined;
    // The node count and the scripts run say whether the page is big
    // or its scripts churned the document (the arena never frees:
    // the BBC filled 40 MB on the device with 2 MB of document on the
    // host, 2026-09-28).
    _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: out of memory while {s} (document {d} KB of {d} KB; layout {d} KB of {d} KB, the stack {d} KB of it; viewport {d}x{d} at {d}%; {d} nodes, {d} scripts run)", .{ phase, docKB(), region.len / 1024, layoutKB(), layout_region.len / 1024, (layout_region.len - reg_hi) / 1024, vw, vh, zoom_pct, if (page.doc) |d| d.nodes.len else 0, scripts.scripts_run }) catch "webpage: out of memory");
    doc_census.print();
    lay_census.print();
    // How far a layout got: the counts say whether the page is big or
    // the layout is wasteful.
    if (web.layout.in_progress) |l| {
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: the layout so far: {d} boxes, {d} fragments, {d} nodes", .{ l.boxes.len, l.fragments.len, l.doc.nodes.len }) catch "webpage: layout so far");
    }
    lastWord(std.fmt.bufPrint(&line, "the page ran out of memory while {s}", .{phase}) catch "the page ran out of memory");
    usys.exit(137);
}

// ------------------------------------------------------------ the host

var data: [*]u8 = undefined;
var data_len: usize = 0;
var px: [*]u32 = undefined;
var has_pixels = false;
/// The second buffer, when the host gives one (`attach_back`): a paint
/// goes into the buffer the window is not showing, and the commit names
/// it. The window blits the shown buffer whenever it re-renders, and a
/// repaint in progress in the one buffer there was showed as a white
/// flash — its first stroke is the white fill — on every click that
/// refocused (2026-10-09).
var back: [*]u32 = undefined;
var has_back = false;
/// Which buffer the window shows: 0 is `px`, 1 is `back`.
var front: u32 = 0;

/// The rows above and below the viewport in each buffer (the host's
/// `pixels.over`): `px` and `back` point at the viewport's first row,
/// `over` rows into the buffer, and every paint of the viewport is as it
/// was; `tileOf` is the buffer's top. See `web.scroll.Overdraw`.
var over: usize = 0;
var overdraw: web.scroll.Overdraw = .{};

fn tileOf(view: [*]u32) [*]u32 {
    return view - over * vw;
}

/// Map a pixel buffer the host gave: the viewport's first row, or null.
fn mapPixels(cap: u64, pp: anytype) ?[*]u32 {
    const pm = usys.shmMap(cap);
    _ = usys.capDrop(cap);
    if (pm.err != .ok) return null;
    if (pp.w * (pp.h + 2 * pp.over) * 4 > pm.data[1] * 4096) {
        _ = usys.shmUnmap(pm.data[0]);
        return null;
    }
    const base: [*]u32 = @ptrFromInt(pm.data[0]);
    return base + pp.over * pp.w;
}

/// The buffer the window shows now.
fn shownBuffer() [*]u32 {
    return if (front == 1) back else px;
}

/// Where a paint draws: the buffer the window is not showing, or the
/// one buffer there is.
fn paintTarget() [*]u32 {
    if (!has_back) return px;
    return if (front == 0) back else px;
}

/// Take the second buffer after `px`; without one the page paints in
/// place.
/// The pinned layers' atlas (`attach_layers`): `lay_rows` rows a half in
/// `lay_n` segments (`wire.layerSegRowsOf`), each a buffer holding that
/// segment of both halves — half 0 for the frames in `px`, half 1 for
/// those in `back`; none without a tile or when the window had no room.
var lay_segs: [wire.layer_segs_max][*]u32 = undefined;
var lay_n: usize = 0;
var lay_rows: usize = 0;
/// The rows last asked for (an atlas is asked again only for more), and
/// whether the window gave none (then pinned boxes move with the page
/// until the page's size changes).
var lay_asked_rows: usize = 0;
var lay_refused = false;
/// The shown frame's pinned layers, and what the next commit's are.
var pinned: web.scroll.Built = .{};
var layers_fresh = false;
/// The last layers that held (`held_ok`), in atlas half `held_half`: the
/// next frame's are made from them (`web.scroll.buildLayers`' prior) —
/// a translucent layer whose content key is the same is copied, what is
/// under each moved — with what the damage paints since changed
/// (`lay_dmg`; `lay_dmg_whole`: a whole paint, anything may have).
var held_layers: web.scroll.Built = .{};
var held_half: usize = 0;
var held_ok = false;
/// The relayouts counted when they were made (`costs.relayouts`): while it
/// stands, their content keys are the layout's (`Build.same_layout`).
var held_gen: u64 = std.math.maxInt(u64);
var lay_dmg: [64]web.damage.Rect = undefined;
var lay_dmg_n: usize = 0;
var lay_dmg_whole = false;
/// Changes that paint with no box saying so (a picture arrived, a script
/// changed what is drawn without a box: `dirty_unseen`): a layer's key
/// holds it, so a pin is painted again after one.
var paint_epoch: u64 = 0;

/// A frame painted where the document changed (`rs`, document rects) or
/// whole (`null`): what is under the held layers may differ there.
fn layerDamage(rs: ?[]const web.damage.Rect) void {
    const list = rs orelse {
        lay_dmg_whole = true;
        return;
    };
    for (list) |r| {
        if (lay_dmg_n == lay_dmg.len) {
            lay_dmg_whole = true;
            return;
        }
        lay_dmg[lay_dmg_n] = r;
        lay_dmg_n += 1;
    }
}

/// A scroll step's layers, into the frame being painted (`makeLayers`:
/// what is the same as the last layers' kept, the rest painted).
fn stepLayers() void {
    makeLayers(paintTarget());
}
var lay_stats: struct { builds: u64 = 0, px: u64 = 0, us: u64 = 0, worst_us: u64 = 0, pins_kept: u64 = 0, pins_painted: u64 = 0, twice: u64 = 0, under_kept: u64 = 0, under_painted: u64 = 0, said_sig: u64 = 0 } = .{};

/// Let the atlas's segments go (the window keeps its own until it makes
/// another).
fn dropAtlas() void {
    for (lay_segs[0..lay_n]) |s| _ = usys.shmUnmap(@intFromPtr(s));
    lay_n = 0;
    lay_rows = 0;
    held_ok = false;
}

/// Ask the window for an atlas of at least `rows` rows a half and map
/// each of its segments; none when it gives none (said by the window).
fn attachLayers(rows: usize) void {
    dropAtlas();
    lay_asked_rows = rows;
    if (over == 0) return;
    var segs: [wire.layer_segs_max][*]u32 = undefined;
    var n: usize = 1;
    var total: u32 = 0;
    var k: usize = 0;
    while (k < n) : (k += 1) {
        const r = callCap(.{ .attach_layers = .{ .rows = rows, .seg = k } });
        const ok = switch (r.rep) {
            .pixels => |lp| blk: {
                if (r.cap == 0) break :blk false;
                const m = usys.shmMap(r.cap);
                _ = usys.capDrop(r.cap);
                if (m.err != .ok) break :blk false;
                if (k == 0) {
                    total = @intCast(@min(lp.h, std.math.maxInt(u32)));
                    n = wire.layerSegs(@intCast(vw), total);
                    if (lp.w != vw or lp.over != wire.layerSegRows(@intCast(vw)) or n == 0 or n > wire.layer_segs_max) {
                        _ = usys.shmUnmap(m.data[0]);
                        break :blk false;
                    }
                }
                const sr: u64 = wire.layerSegRowsOf(@intCast(vw), total, k);
                if (lp.h != total or vw * sr * 2 * 4 > m.data[1] * 4096) {
                    _ = usys.shmUnmap(m.data[0]);
                    break :blk false;
                }
                segs[k] = @ptrFromInt(m.data[0]);
                break :blk true;
            },
            else => blk: {
                if (r.cap != 0) _ = usys.capDrop(r.cap);
                break :blk false;
            },
        };
        if (!ok) {
            for (segs[0..k]) |s| _ = usys.shmUnmap(@intFromPtr(s));
            lay_refused = true;
            return;
        }
    }
    lay_segs = segs;
    lay_n = n;
    lay_rows = total;
}

fn halfOf(view: [*]u32) usize {
    return if (has_back and view == back) 1 else 0;
}

/// Atlas half `half`.
fn atlasHalf(half: usize) web.scroll.Atlas {
    var a: web.scroll.Atlas = .{ .n_segs = lay_n, .seg_rows = wire.layerSegRows(@intCast(vw)), .w = vw, .rows = lay_rows };
    for (0..lay_n) |k| {
        const sr: usize = wire.layerSegRowsOf(@intCast(vw), @intCast(lay_rows), k);
        a.segs[k] = lay_segs[k] + half * vw * sr;
    }
    return a;
}

/// The pinned layers of the frame in `view` at the page's offset, into
/// its atlas half (`web.scroll.buildLayers`: kept from the last layers
/// where they are the same, the rest painted, checked against the
/// frame); the atlas asked for, or for more, as they need it; without
/// one, pinned boxes move with the page.
fn makeLayers(view: [*]u32) void {
    const l = page.layout orelse return;
    // What they would take of the largest atlas the window makes.
    const most: usize = if (lay_refused) lay_rows else wire.layerRows(@intCast(vw), @intCast(vh), std.math.maxInt(u32));
    web.scroll.layersOf(l, &page.pins, vw, vh, over, page.scroll_y, &pinned, vw, most);
    const need = web.scroll.atlasRowsOf(pinned.slice(), vw);
    // Opaque boxes held in place need no atlas; anything else asks for it,
    // and for more when it needs more (a quarter more than it needs, so a
    // box that grows a little is not a new atlas).
    if (pinned.state == .stale and need > lay_rows and need > lay_asked_rows and !lay_refused) attachLayers(need + need / 4);
    if (most != lay_rows) web.scroll.layersOf(l, &page.pins, vw, vh, over, page.scroll_y, &pinned, vw, lay_rows);
    var need_atlas = false;
    for (pinned.slice()) |ly| need_atlas = need_atlas or ly.pieces() > 0;
    if (pinned.state == .stale) {
        if (need_atlas and lay_n == 0) {
            pinned.state = .smear;
            pinned.why = "the window gave no atlas for pinned layers";
            return sayLayers();
        }
        const half = halfOf(view);
        const atlas = if (need_atlas) atlasHalf(half) else web.scroll.Atlas.single(&no_atlas, vw, 0);
        const t0 = usys.cycles();
        var opts = paintOptsWith(true);
        opts.visits = null;
        opts.highlights = &.{};
        const prior: ?web.scroll.Prior = if (held_ok and need_atlas) .{ .built = &held_layers, .atlas = atlasHalf(held_half), .damage = lay_dmg[0..lay_dmg_n], .whole = lay_dmg_whole } else null;
        web.scroll.buildLayers(l, &pinned, view, vw, vh, page.scroll_y, atlas, pageGround(), opts, .{ .epoch = paint_epoch, .prior = prior, .same_layout = held_gen == costs.relayouts }) catch outOfMemory();
        const us = usSince(t0);
        lay_stats.builds += 1;
        lay_stats.px += pinned.painted;
        lay_stats.us += us;
        lay_stats.worst_us = @max(lay_stats.worst_us, us);
        lay_stats.pins_kept += pinned.pins_kept;
        lay_stats.pins_painted += pinned.pins_painted;
        lay_stats.twice += pinned.twice;
        lay_stats.under_kept += pinned.under_kept;
        lay_stats.under_painted += pinned.under_painted;
        // These are what the next are made from; layers that did not hold
        // in the half the last ones are in leave nothing to make them from.
        if (pinned.state == .valid and need_atlas) {
            held_layers = pinned;
            held_half = half;
            held_ok = true;
            held_gen = costs.relayouts;
            lay_dmg_n = 0;
            lay_dmg_whole = false;
        } else if (half == held_half) held_ok = false;
    }
    sayLayers();
}

var no_atlas: [1]u32 = .{0};
/// What became of each pinned box (held translucent in the atlas, held
/// opaque in place, or moving with the page and why), said once a
/// document and again when it changes; and a frame's layers that could
/// not be held apart.
fn sayLayers() void {
    const sig = pinned.signature();
    if (sig == lay_stats.said_sig) return;
    lay_stats.said_sig = sig;
    if (pinned.state == .smear and pinned.n_fates == 0) {
        logLine("webpage: pinned boxes move with the page while the window is ahead of it: ", pinned.why);
        return;
    }
    const l = page.layout orelse return;
    var line: [256]u8 = undefined;
    for (pinned.fates[0..pinned.n_fates], 0..) |f, k| {
        var nb: [96]u8 = undefined;
        const b = l.get(f.box);
        const desc = if (b.node) |n| script.describeNode(l.doc, n, &nb) else "(anonymous)";
        const what: []const u8 = switch (f.what) {
            .alpha => "held (translucent, a layer)",
            .in_place => "held (opaque, in place)",
            .moves => "moves with the page: ",
        };
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: pinned {d} of {d}, {s} {d}x{d}: {s}{s}{s}", .{ k + 1, pinned.n_fates, desc, f.w, f.h, what, f.why, if (pinned.state == .smear) " (all move: the layers are not the frame)" else "" }) catch "webpage: pinned");
    }
}

/// The layers of the frame about to be committed (`now`: of the frame
/// shown), for the window.
fn sendLayers(now: bool) void {
    if (!has_pixels or over == 0) return;
    const n = if (pinned.state == .valid) pinned.n else 0;
    for (pinned.layers[0..n], 0..) |ly, i| {
        if ((i + 1) * wire.layer_bytes > data_len) break;
        wire.packLayer(.{ .x = ly.x, .y = ly.y, .w = ly.w, .h = ly.h, .lo = ly.lo, .hi = ly.hi, .in_place = ly.kind == .in_place, .under_h = ly.under_h }, data[i * wire.layer_bytes ..][0..wire.layer_bytes]);
    }
    event(.layers, n * wire.layer_bytes, @as(u64, @intFromEnum(pinned.state)) | (@as(u64, @intFromBool(now)) << 63));
}

/// Pinned boxes the frame has (the layers say which of them hold):
/// the scrolling content and the tile's sides are painted without them.
fn hasPins() bool {
    return page.pins.fixed.len + page.pins.sticky.len > 0;
}

fn attachBack() void {
    has_back = false;
    front = 0;
    const b = callCap(.attach_back);
    switch (b.rep) {
        .pixels => |bb| if (b.cap != 0) {
            if (bb.w != vw or bb.h != vh or bb.over != over) {
                _ = usys.capDrop(b.cap);
            } else if (mapPixels(b.cap, bb)) |v| {
                back = v;
                has_back = true;
            }
        },
        else => if (b.cap != 0) {
            _ = usys.capDrop(b.cap);
        },
    }
}
var vw: usize = 0;
var vh: usize = 0;

fn call(req: wire.PageReq) wire.HostResp {
    return switch (usys.callTyped(wire.PageReq, wire.HostResp, host, req, 0)) {
        .ok => |rep| rep,
        .err => |e| {
            var line: [96]u8 = undefined;
            _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: host call failed: {s}", .{@tagName(e)}) catch "webpage: host call failed");
            usys.exit(0); // the host is gone: so are we
        },
    };
}

fn callCap(req: wire.PageReq) struct { rep: wire.HostResp, cap: u64 } {
    return switch (usys.callTypedCap(wire.PageReq, wire.HostResp, host, req, 0)) {
        .ok => |ok| .{ .rep = ok.rep, .cap = ok.cap },
        .err => usys.exit(0),
    };
}

fn event(kind: wire.Event, a: u64, b: u64) void {
    // News for the app in the middle of a scroll (each runs the app's
    // script and draws its window again): counted for the gesture's line.
    if (scroll_stats.steps > 0 and appNews(kind)) scroll_stats.events += 1;
    _ = call(.{ .event = .{ .kind = @intFromEnum(kind), .a = a, .b = b } });
}

/// Whether the window hands this event to its app's script (which
/// then draws the window again): a commit, a wake, the extent and a
/// request for idle are the window's own business. The scroll line's
/// "events to the app" counted them all, so the portal's transition
/// frames — an extent and a wake each — read as app news (2026-12-15).
fn appNews(kind: wire.Event) bool {
    return switch (kind) {
        .commit, .want_idle, .wake, .extent, .tile, .scrolling, .layers => false,
        else => true,
    };
}

fn eventText(kind: wire.Event, text: []const u8) void {
    const n = @min(text.len, data_len);
    @memcpy(data[0..n], text[0..n]);
    event(kind, n, 0);
}

/// Once a page domain, before anything is painted: what a solid fill
/// and a half-transparent fill of the real viewport cost a pixel, in
/// the log (DESIGN "Measuring the machine: bench"). The buffer is shared
/// with the host and mapped cached, as the page's own memory is; a
/// figure several times the board's `bench: pixels fill50-8M-own` would
/// say otherwise.
fn viewportSelfTest() void {
    const n = @as(usize, vw) * vh;
    if (n == 0) return;
    const view = px[0..n];
    const t0 = usys.cycles();
    @memset(view, 0xffffffff);
    const fill_us = usSince(t0);
    const t1 = usys.cycles();
    mosslib.perfloops.blendFill(view, 0xffffffff, 128);
    const blend_us = usSince(t1);
    var line: [128]u8 = undefined;
    const f = fill_us * 1_000_000 / n;
    const b = blend_us * 1_000_000 / n;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: perf viewport {d}x{d}: fill {d}.{d:0>3} ns/px, fill 50% {d}.{d:0>3} ns/px", .{ vw, vh, f / 1000, f % 1000, b / 1000, b % 1000 }) catch "webpage: perf viewport");
}

fn attach() void {
    const d = callCap(.attach_data);
    if (d.rep != .data_buf or d.cap == 0) {
        _ = usys.warn(glog, "webpage: no data buffer from the host");
        usys.exit(3);
    }
    const dm = usys.shmMap(d.cap);
    _ = usys.capDrop(d.cap);
    if (dm.err != .ok) usys.exit(3);
    data = @ptrFromInt(dm.data[0]);
    data_len = dm.data[1] * 4096;

    const p = callCap(.attach_pixels);
    switch (p.rep) {
        .pixels => |pp| {
            if (p.cap == 0) usys.exit(4);
            px = mapPixels(p.cap, pp) orelse usys.exit(4);
            has_pixels = true;
            vw = pp.w;
            vh = pp.h;
            over = pp.over;
            overdraw = .{ .m = over };
            attachBack();
            lay_asked_rows = 0;
            lay_refused = false;
            viewportSelfTest();
        },
        else => {
            // Headless: a nominal viewport to lay out for, no pixels.
            if (p.cap != 0) _ = usys.capDrop(p.cap);
            vw = 1024;
            vh = 768;
        },
    }

    const f = callCap(.attach_fonts);
    switch (f.rep) {
        .fonts => |ff| {
            if (f.cap != 0) {
                const fm = usys.shmMap(f.cap);
                _ = usys.capDrop(f.cap);
                if (fm.err == .ok) {
                    const pack = @as([*]const u8, @ptrFromInt(fm.data[0]))[0..@min(ff.len, fm.data[1] * 4096)];
                    loadPack(pack);
                }
            }
        },
        else => if (f.cap != 0) {
            _ = usys.capDrop(f.cap);
        },
    }
}

// ------------------------------------------------------------- fonts

/// Text for layout and paint: the faces the host packed (sans first,
/// mono second, then fallbacks for the scripts those lack) plus the
/// page's own `@font-face` faces, over `lib/web/fonts`; without any,
/// fixed cells, so a headless page still lays out.
const max_web_faces = web.fonts.max_web;

fn loadPack(pack: []const u8) void {
    for (0..web.fonts.max_system) |i| {
        const bytes = wire.FontPack.file(pack, i) orelse continue;
        page_fonts.setSystem(i, font.Font.parse(bytes) catch null);
    }
}

/// A script's face, the first time the page's text needs it: the host
/// maps it for every page that asks (read once, from the assets tier).
/// The mapping lasts the page domain's life, as the faces do.
fn loadScriptFace(face: mosslib.script.Face) ?[]const u8 {
    const f = callCap(.{ .attach_face = .{ .face = @intFromEnum(face) } });
    if (f.cap == 0) return null;
    defer _ = usys.capDrop(f.cap);
    const len = switch (f.rep) {
        .fonts => |ff| ff.len,
        else => return null,
    };
    const m = usys.shmMap(f.cap);
    if (m.err != .ok) return null;
    return @as([*]const u8, @ptrFromInt(m.data[0]))[0..@min(len, m.data[1] * 4096)];
}

/// A named family's face (Arimo for Arial, and the rest), the first
/// time a style asks for it: mapped from the host as a script's face.
fn loadFamilyFace(face: web.families.Face) ?[]const u8 {
    const f = callCap(.{ .attach_family = .{ .face = face.index() } });
    if (f.cap == 0) return null;
    defer _ = usys.capDrop(f.cap);
    const len = switch (f.rep) {
        .fonts => |ff| ff.len,
        else => return null,
    };
    const m = usys.shmMap(f.cap);
    if (m.err != .ok) {
        // Out of mapping windows or memory: the page's list goes on.
        var nb: [32]u8 = undefined;
        var line: [96]u8 = undefined;
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: could not map {s}", .{face.file(&nb)}) catch "webpage: could not map a family's face");
        return null;
    }
    return @as([*]const u8, @ptrFromInt(m.data[0]))[0..@min(len, m.data[1] * 4096)];
}

/// What the page drew as boxes, said once a load is laid out: the
/// characters no face had, or whose script is not shaped yet, by script
/// (a board log then says what a page still lacks).
fn sayMissingGlyphs() void {
    const m = &page_fonts.missing;
    if (m.distinct == 0) return;
    var sb: [160]u8 = undefined;
    var line: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: {d} characters had no glyph ({s}) in {s}", .{ m.distinct, m.scripts(&sb), page.url()[0..@min(page.url().len, 80)] }) catch "webpage: characters had no glyph");
}

fn webFaceUsed(name: []const u8) void {
    logLine("webpage: web face in use: ", name);
}

var page_fonts: web.fonts.FaceFonts = undefined;

// ------------------------------------------------------------- the page

const max_highlights = 256;
/// Pictures a page knows: a feed scrolled far has hundreds, each keeping
/// its size (the store keeps the pixels of those near the view).
const max_pictures = 512;
/// The picture store (`web.budget.picture_store`): the decoded pixels of
/// the pictures in view and near it at the size they are drawn, and
/// their files. A 4K view covered edge to edge is 3840x2160x4 = 31.6 MB,
/// and the rest is for the pictures near it. The page's budget is
/// DESIGN's "A page's memory, sized for the web".
const max_picture_bytes: usize = web.budget.picture_store;
/// What a decoder holds beside the pixels it keeps: a PNG's inflate
/// window (64 KB), its input buffer, two rows of samples and a row of
/// sums (16 bytes a pixel for an 8,000-pixel-wide 16-bit picture).
const picture_working: usize = 512 << 10;

/// An element's picture: its slot in the store (`pstore`), and whose
/// element it is — `di` 0 the page's own document, else a frame's
/// (`script.Page.docs`): a frame's node numbers are its document's, so a
/// picture is known by both, never by its node alone.
const Picture = struct { node: dom.NodeId, pic: usize, di: u32 = 0 };

/// What the frames' pictures may take of the page's tables and store
/// (DESIGN, "Pictures in frames"): each frame document at most
/// `max_frame_pictures` elements' pictures and `max_frame_backgrounds`
/// background pictures, all frames together half of each table (the
/// page's own keep the other half), and a frame's kept pixels at most
/// `frame_store_share` of the store — the rest is let go by nearness to
/// the view like the page's, the frames' and the page's in one pass.
const max_frame_pictures = 64;
const max_frame_backgrounds = 8;
const frame_store_share: usize = web.budget.picture_store / 4;

/// A `background-image` picture, by the URL it resolved to; `url` and
/// `base` are the slices the style held when it was last looked up (a
/// relayout keeps them, so the lookup is by identity first).
const max_backgrounds = 64;
const Background = struct {
    /// In `bg_href_heap` (a `data:` URL can be long).
    href: []const u8 = "",
    url_ptr: usize = 0,
    url_len: usize = 0,
    base_ptr: usize = 0,
    /// Its slot in the store, once it was asked for.
    pic: ?usize = null,
    /// The document whose sheets asked for it (0: the page's): a frame's
    /// background is fetched as the frame and kept as its own, never
    /// shared with the page's or another frame's of the same URL.
    di: u32 = 0,
};

const max_scrolls = 32;
const ContainerScroll = struct { node: dom.NodeId, top: f64, left: f64 = 0 };

/// CSS transitions and animations: the engine keeps the ends of what
/// runs; the page keeps the clock (the host's ticks) and restyles each
/// frame while anything runs.
var anim: web.animate.Engine = .{};

const Page = struct {
    doc: ?*dom.Document = null,
    sheets: []const web.style.Sheet = &.{},
    styles: ?*web.style.Styles = null,
    /// The cascade's own values, before the animation engine's (the
    /// engine holds the next restyle against these, never against what
    /// it animated — a transition restarted from its shown value every
    /// frame converged and never arrived, 2026-10-07).
    base_styles: ?*web.style.Styles = null,
    layout: ?*web.layout.Layout = null,
    /// What does not move with a scroll in this layout (fixed and
    /// sticky boxes), and the scroll containers that can take a wheel:
    /// found once per layout, read on every scroll step.
    pins: web.scroll.Pins = .{},
    base: ?web.url.Url = null,
    scroll_y: f64 = 0,
    extent: f64 = 0,
    /// Scroll containers' offsets, by node: kept across layouts and set
    /// on their boxes after each (`applyContainerScrolls`).
    scrolls: [max_scrolls]ContainerScroll = undefined,
    n_scrolls: usize = 0,
    /// Where the pointer last was (viewport pixels): a wheel goes to the
    /// scroll container under it.
    ptr_x: u64 = 0,
    ptr_y: u64 = 0,
    /// A sheet's selectors depend on `:hover`/`:active`/`:focus`: a
    /// change of those restyles the document.
    interactive: bool = false,
    url_buf: [2048]u8 = undefined,
    url_len: usize = 0,
    type_buf: [256]u8 = undefined,
    type_len: usize = 0,
    hover_buf: [2048]u8 = undefined,
    hover_len: usize = 0,
    pressed: ?dom.NodeId = null,
    press_x: u64 = 0,
    press_y: u64 = 0,
    /// The focused element (a link or a control), keyboard-driven.
    focus: ?dom.NodeId = null,
    /// A drag's selection: fragment indices, ends inclusive.
    sel_from: ?usize = null,
    sel_to: ?usize = null,
    dragging: bool = false,
    /// Find: the needle, its matches as highlights, and the one shown.
    find_buf: [256]u8 = undefined,
    find_len: usize = 0,
    matches: [max_highlights]web.paint.Highlight = undefined,
    n_matches: usize = 0,
    match_index: usize = 0,
    /// The pictures fetched and decoded so far (or refused), by node.
    pictures: [max_pictures]Picture = undefined,
    n_pictures: usize = 0,
    backgrounds: [max_backgrounds]Background = undefined,
    n_backgrounds: usize = 0,
    fonts_loaded: bool = false,

    fn url(p: *const Page) []const u8 {
        return p.url_buf[0..p.url_len];
    }
    fn findText(p: *const Page) []const u8 {
        return p.find_buf[0..p.find_len];
    }
};

var page: Page = .{};
/// Page zoom in percent (CSS pixels to device pixels), and the
/// session's appearance: kept across navigations.
var zoom_pct: u64 = 100;
var theme_flags: u64 = 0;

fn arena() std.mem.Allocator {
    return docOwned(.none);
}

fn uaSheet(e: web.style.Env) web.style.Sheet {
    if (ua_sheet) |s| return s;
    var fba = std.heap.FixedBufferAllocator.init(&ua_heap);
    ua_sheet = web.style.parseSheet(fba.allocator(), web.style.ua_sheet, .user_agent, e) catch outOfMemory();
    return ua_sheet.?;
}

/// Device pixels per CSS pixel: the page zoom (the host seeds it from
/// the user's scale, so "100%" reads like the rest of the desktop).
fn zoomScale() f64 {
    return @as(f64, @floatFromInt(@max(25, zoom_pct))) / 100;
}

/// The viewport as media queries and viewport units see it: in CSS
/// pixels.
fn env() web.style.Env {
    return .{
        .width = @as(f64, @floatFromInt(vw)) / zoomScale(),
        .height = @as(f64, @floatFromInt(vh)) / zoomScale(),
        .dark = theme_flags & wire.ThemeFlags.dark != 0,
        .high_contrast = theme_flags & wire.ThemeFlags.high_contrast != 0,
    };
}

// ----------------------------------------------------------- fetching

/// What `open` answered: the resource's status and, in the page's own
/// buffers, its final URL and content type.
const Opened = union(enum) { ok: u64, refused: wire.RefuseCode };

/// What the last `open` answered with: the resource's final URL and
/// its content type (a document's become the page's; a picture's or
/// font's are just read).
var res_url: [8 << 10]u8 = undefined;
var res_url_len: usize = 0;
var res_type: [256]u8 = undefined;
var res_type_len: usize = 0;

fn openUrl(url_text: []const u8, post: bool, body: []const u8) Opened {
    return openUrlFlags(url_text, post, body, "", if (fetching_picture) wire.open_image else 0);
}

/// Set around a picture's fetch: the open says so (`wire.open_image`).
var fetching_picture = false;

fn fetchPicture(a: std.mem.Allocator, url_text: []const u8, max: usize) ?[]u8 {
    fetching_picture = true;
    defer fetching_picture = false;
    return fetchResourceInto(a, url_text, max);
}

/// `openUrl` for a navigation: a look (`wire.open_look`), so a file
/// that is not a document is opened whatever its size, to be offered
/// as a download and never read here.
fn openNav(url_text: []const u8, post: bool, body: []const u8) Opened {
    return openUrlFlags(url_text, post, body, "", wire.open_look);
}

/// `openUrl` with the page's origin, for a script's cross-origin
/// request (the broker does the CORS check).
fn openUrlFrom(url_text: []const u8, post: bool, body: []const u8, origin: []const u8) Opened {
    return openUrlFlags(url_text, post, body, origin, wire.open_cors);
}

fn openUrlFlags(url_text: []const u8, post: bool, body: []const u8, origin: []const u8, extra: u64) Opened {
    return openUrlReq(url_text, post, body, origin, extra, reqNow());
}

fn openUrlReq(url_text: []const u8, post: bool, body: []const u8, origin: []const u8, extra: u64, req: wire.Req) Opened {
    if (url_text.len + body.len + origin.len > data_len or body.len > 0xffffff or origin.len > 0xffff) return .{ .refused = .bad_url };
    @memcpy(data[0..url_text.len], url_text);
    @memcpy(data[url_text.len .. url_text.len + body.len], body);
    @memcpy(data[url_text.len + body.len .. url_text.len + body.len + origin.len], origin);
    const flags: u64 = (if (post) @as(u64, 1) else 0) | extra | (@as(u64, body.len) << 8) | (@as(u64, origin.len) << 32);
    const opened = switch (call(.{ .open = .{ .off = req.put(0), .len = url_text.len, .flags = flags } })) {
        .opened => |o| o,
        .refused => |r| return .{ .refused = std.enums.fromInt(wire.RefuseCode, r.code) orelse .protocol },
        else => return .{ .refused = .protocol },
    };
    res_url_len = @min(opened.url_len, res_url.len);
    @memcpy(res_url[0..res_url_len], data[0..res_url_len]);
    res_type_len = @min(opened.type_len, res_type.len);
    @memcpy(res_type[0..res_type_len], data[opened.url_len .. opened.url_len + res_type_len]);
    return .{ .ok = opened.status };
}

/// A resource of the page (a picture, a font) fetched whole into the
/// document's arena: its bytes, or null when refused, failed or too big.
fn fetchResource(url_text: []const u8, max: usize) ?[]u8 {
    return fetchResourceInto(arena(), url_text, max);
}

/// Set around a fetch that must not wait for a resource started early
/// and still on its way (a load's picture pass, which decodes what is in
/// and comes back for the rest): `fetch_pending` says it was so.
var fetch_no_wait = false;
var fetch_pending = false;

/// A resource through the host, whole, into `a` (up to `max` bytes); a
/// `data:` URL is decoded here, with no host involved. One started early
/// (`prefetch`) is taken when it is in, waited for (it alone) when not.
fn fetchResourceInto(a: std.mem.Allocator, url_text: []const u8, max: usize) ?[]u8 {
    if (web.url.decodeData(a, url_text) catch null) |d| {
        if (d.bytes.len > max) return null;
        res_type_len = @min(d.mime.len, res_type.len);
        @memcpy(res_type[0..res_type_len], d.mime[0..res_type_len]);
        return @constCast(d.bytes);
    }
    if (net_page.findWhole(url_text, reqNow().doc)) |h| {
        if (fetch_no_wait and !net_page.ended(h)) {
            fetch_pending = true;
            return null;
        }
        switch (net_page.waitWhole(h)) {
            .got => |w| {
                defer net_page.done(h);
                res_type_len = @min(w.ct.len, res_type.len);
                @memcpy(res_type[0..res_type_len], w.ct[0..res_type_len]);
                res_url_len = @min(w.url.len, res_url.len);
                @memcpy(res_url[0..res_url_len], w.url[0..res_url_len]);
                if (w.status >= 400 or w.body.len > max) {
                    arena().free(w.body);
                    return null;
                }
                if (a.ptr == arena().ptr and a.vtable == arena().vtable) return w.body;
                defer arena().free(w.body);
                return a.dupe(u8, w.body) catch null;
            },
            .failed => return null,
            .not_started => {},
        }
    }
    switch (openUrl(url_text, false, "")) {
        .ok => |st| if (st >= 400) {
            _ = call(.cancel);
            return null;
        },
        .refused => return null,
    }
    var body: std.ArrayList(u8) = .empty;
    while (true) {
        const chunk = switch (call(.{ .read = .{ .max = data_len } })) {
            .chunk => |c| c,
            else => return null,
        };
        const n = @min(chunk.len, data_len);
        if (body.items.len + n > max) {
            _ = call(.cancel);
            return null;
        }
        body.appendSlice(a, data[0..n]) catch {
            // Too big for where it was to go: skipped, never fatal.
            _ = call(.cancel);
            return null;
        };
        switch (std.enums.fromInt(wire.ChunkEnd, chunk.done) orelse .failed) {
            .more => {},
            .done => {
                // The list's slack goes back: in the document arena it
                // would stay for the page's life, up to as much again.
                body.shrinkAndFree(a, body.items.len);
                return body.items;
            },
            .failed => return null,
        }
    }
}

/// The whole body of the open resource into the arena, or why not.
const Read = union(enum) { body: []u8, refused: wire.RefuseCode };

fn readAll() Read {
    var body: std.ArrayList(u8) = .empty;
    while (true) {
        const chunk = switch (call(.{ .read = .{ .max = data_len } })) {
            .chunk => |c| c,
            else => return .{ .refused = .protocol },
        };
        const n = @min(chunk.len, data_len);
        if (body.items.len + n > wire.max_resource) {
            _ = call(.cancel);
            return .{ .refused = .too_large };
        }
        body.appendSlice(arena(), data[0..n]) catch outOfMemory();
        switch (std.enums.fromInt(wire.ChunkEnd, chunk.done) orelse .failed) {
            .more => {},
            .done => break,
            .failed => return .{ .refused = .protocol },
        }
    }
    return .{ .body = body.items };
}

fn mimeOf(ct: []const u8) []const u8 {
    return std.mem.trim(u8, if (std.mem.indexOfScalar(u8, ct, ';')) |i| ct[0..i] else ct, " ");
}

/// A document this page can show: HTML, or text it wraps (the rule
/// the broker shares, `wire.isDocumentType`).
fn renderable(mime: []const u8) bool {
    return wire.isDocumentType(mime);
}

/// The document's markup from what arrived: HTML as it is, plain text
/// wrapped in `<pre>`.
fn markupOf(body: []const u8) []const u8 {
    const ct = page.type_buf[0..page.type_len];
    const mime = mimeOf(ct);
    const enc = web.encoding.detect(body, ct);
    const text = web.encoding.decode(arena(), enc, body) catch outOfMemory();
    if (mime.len == 0 or std.ascii.eqlIgnoreCase(mime, "text/html") or std.ascii.eqlIgnoreCase(mime, "application/xhtml+xml")) return text;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(arena(), "<!DOCTYPE html><pre style=\"white-space:pre-wrap;word-wrap:break-word\">") catch outOfMemory();
    for (text) |ch| switch (ch) {
        '&' => out.appendSlice(arena(), "&amp;") catch outOfMemory(),
        '<' => out.appendSlice(arena(), "&lt;") catch outOfMemory(),
        else => out.append(arena(), ch) catch outOfMemory(),
    };
    out.appendSlice(arena(), "</pre>") catch outOfMemory();
    return out.items;
}

var url_keep: [2048]u8 = undefined;
var body_keep: [8192]u8 = undefined;

/// Navigate: open first — a resource that is not a document is left
/// unread and reported as a download, the page shown staying as it is
/// — then the old page goes and the new one is read and presented.
fn load(url_text: []const u8, post: bool, body_text: []const u8) void {
    {
        var line: [1024]u8 = undefined;
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: loading {s}", .{url_text[0..@min(url_text.len, 180)]}) catch "webpage: loading");
    }
    const n = @min(url_text.len, url_keep.len);
    @memcpy(url_keep[0..n], url_text[0..n]);
    const target = url_keep[0..n];
    const bn = @min(body_text.len, body_keep.len);
    @memcpy(body_keep[0..bn], body_text[0..bn]);
    const body = body_keep[0..bn];
    // A scroll of the page going away is over: its line now, and the
    // pointer's moves are the new page's at once.
    sayScrollStats();
    hover_stale = false;
    event(.load, @intFromEnum(wire.LoadState.loading), 0);
    load_t0 = usys.nowMs();
    load_gcs = if (scripts_up) vm.heap.collections else 0;
    load_gc_ns = if (scripts_up) vm.heap.gc_ns else 0;
    const status: u64 = switch (openNav(target, post, body)) {
        .ok => |st| st,
        .refused => |code| {
            fresh();
            @memcpy(page.url_buf[0..n], target);
            page.url_len = n;
            showError(code);
            return;
        },
    };
    if (status < 400 and !renderable(mimeOf(res_type[0..res_type_len]))) {
        _ = call(.cancel);
        // The download's URL and type, for the host; this page stays.
        @memcpy(data[0..res_url_len], res_url[0..res_url_len]);
        @memcpy(data[res_url_len .. res_url_len + res_type_len], res_type[0..res_type_len]);
        event(.download, res_url_len, res_type_len);
        event(.load, @intFromEnum(wire.LoadState.done), 0);
        return;
    }
    fresh();
    page.url_len = res_url_len;
    @memcpy(page.url_buf[0..res_url_len], res_url[0..res_url_len]);
    page.type_len = res_type_len;
    @memcpy(page.type_buf[0..res_type_len], res_type[0..res_type_len]);
    const got = switch (readAll()) {
        .body => |b| b,
        .refused => |code| {
            showError(code);
            return;
        },
    };
    fetch_ms = usys.nowMs() - load_t0;
    if (status >= 400) {
        showStatus(status);
        return;
    }
    present(markupOf(got), 0);
    runPendingNavigation();
}

/// The last load's timings, for the log line `present` writes.
var load_t0: u64 = 0;
/// The collections' count and time when the load began (`sayWallTime`).
var load_gcs: usize = 0;
var load_gc_ns: u64 = 0;
var fetch_ms: u64 = 0;

/// Everything of the old page goes.
fn fresh() void {
    // Its requests at the host first (their records are in the document
    // heap): a script's `keepalive` ones go on there, unread.
    net_page.dropAll();
    pic_wait_mark = null;
    // In the document heap, which goes now.
    kept_snap = null;
    stopScripts();
    ld = .{};
    pinned = .{};
    held_ok = false;
    lay_stats.said_sig = 0;
    picture_shown = false;
    idle_not_before = 0;
    scrolling_said = 0;
    overdraw.above = 0;
    overdraw.below = 0;
    extent_sent = std.math.maxInt(u64);
    run_stats = .{};
    nav_pending = false;
    page = .{};
    sheets_kept = null; // the document heap it lived in is reset below
    owed_snap = null;
    overlay = null; // in the layout heap, reset below
    lay_arenas = .{ null, null }; // and these
    lay_cur = null;
    dirty_unseen = false;
    n_damage_nodes = 0;
    field_node = null;
    field_drag = false;
    last_click = null;
    anim.reset();
    resetDocument();
    resetLayout();
    resetLayoutHeap();
    pstore.reset();
    // The scratch's pages go too (a paint or a decode commits them again).
    kept_surfaces.dropAll();
    _ = scratch_reg.reset(0);
    bg_href_fba.reset();
    store_full_at = null;
    frame_share_said = false;
    n_sheet_cache = 0;
    page_fonts.forgetWebFaces();
    // The frames' faces went with the document heap.
    n_frame_faces = 0;
}

fn showError(code: wire.RefuseCode) void {
    var buf: [2560]u8 = undefined;
    const markup = std.fmt.bufPrint(&buf, "<!DOCTYPE html><title>Cannot open</title><h1>Cannot open the page</h1><p>{s}: <code>{s}</code></p>", .{ @tagName(code), page.url() }) catch "<p>Cannot open the page</p>";
    present(markup, @intFromEnum(code));
}

fn showStatus(status: u64) void {
    var line: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: the server answered {d} for the {d}-byte {s}", .{ status, page.url().len, page.url()[0..@min(page.url().len, 180)] }) catch "webpage: the server answered an error");
    var buf: [2560]u8 = undefined;
    const markup = std.fmt.bufPrint(&buf, "<!DOCTYPE html><title>{d}</title><h1>{d}</h1><p>The server answered {d} for <code>{s}</code>.</p>", .{ status, status, status, page.url() }) catch "<p>The server refused</p>";
    present(markup, status);
}

/// Parse, style, lay out and paint markup; `failure` is 0 for a page
/// that loaded, else the code or status the load event reports.
fn present(markup: []const u8, failure: u64) void {
    const a = arena();
    phase = "parsing the document";
    const t_parse = usys.nowMs();
    const doc = web.html.parse(a, markup, .{ .scripting = scripting and failure == 0 }) catch outOfMemory();
    const t_parsed = usys.nowMs();
    page.doc = doc;
    page.base = web.url.parse(a, page.url(), null) catch null;
    eventText(.url, page.url());
    if (failure == 0) preload(doc);
    // Scripts run before the first layout, as the parser would have run
    // them: what they build is what is laid out.
    phase = "running its scripts";
    if (failure == 0) runScripts(doc);
    const t_scripts = usys.nowMs();
    var title: []const u8 = "";
    var w = doc.walk(dom.document_id);
    while (w.next()) |id| if (doc.isHtml(id, "title")) {
        title = doc.textContent(id, a) catch outOfMemory();
        break;
    };
    eventText(.title, std.mem.trim(u8, title, " \t\r\n"));
    phase = "collecting its style sheets";
    // The sheets block the first paint (every sheet the parser made, in
    // the head or the body: see `ld`); web fonts, pictures and the
    // deferred scripts do not.
    // A script's read may have laid the page out already, sheets and
    // all (the portal's did, and its sheets were read twice): again
    // only when a script changed what they say or need since.
    page.sheets = collectSheets(doc);
    page.interactive = web.style.sheetsInteractive(page.sheets);
    const reread = !sheets_kept.?.last.reused;
    const t_sheets = usys.nowMs();
    phase = "laying it out";
    // And the layout that read forced is the page as it is, unless
    // something changed after it: then only its paint is owed.
    if (paint_owed and page.layout != null and !reread and !scriptsDirty()) {
        last_layout_ms = 0;
        paintAll();
    } else relayout(false);
    const t_laid = usys.nowMs();
    // The moments the first commit marked are kept (`commitAll`).
    const first_paint = ld.first_paint_ms;
    const contentful = ld.contentful_ms;
    ld = .{
        .active = true,
        .active_at = usys.nowMs(),
        .failure = failure,
        .fonts = true,
        .pictures_in_view = true,
        .pictures_near = true,
        .t_parse = t_parsed - t_parse,
        .t_scripts = t_scripts - t_parsed,
        .t_sheets = t_sheets - t_scripts,
        .t_layout = last_layout_ms,
        .t_paint = last_paint_ms,
        .nodes = doc.nodes.len,
        .first_paint_ms = first_paint,
        .contentful_ms = contentful,
    };
    if (ld.first_paint_ms == null and has_pixels) ld.first_paint_ms = t_laid -| load_t0;
    // What the window shows now: the page as parsed, styled and laid
    // out, before its pictures, fonts and deferred scripts.
    if (failure == 0) {
        var line: [256]u8 = undefined;
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: first paint at {d} ms: fetch {d}, parse {d}, parser-blocking scripts {d}, sheets {d}, style+layout {d}, paint {d}; {d} load tasks, pictures and fonts follow", .{ t_laid -| load_t0, fetch_ms, ld.t_parse, ld.t_scripts, ld.t_sheets, ld.t_layout, ld.t_paint, if (scripts_up) scripts.load_list.items.len + 2 else 0 }) catch "webpage: first paint");
    }
    phase = "loading it";
    // A page loaded inside a task of the last one's load (a script's
    // navigation) has its own load now; the serve loop carries it on.
}

/// The document's load after its first paint, as the serve loop's work
/// (`web.eventloop`): web fonts, pictures in the view, the deferred
/// scripts one task each, then the pictures near it. Until 2026-12-18
/// a navigation was one call: the window saw nothing until the scripts
/// that HTML defers had run, and took no input until every picture was
/// in (a site on the board: 3.7 s to a first frame, 16 s to a scroll).
///
/// What blocks the first paint (HTML §4.2.4.1 "render-blocking"; "the
/// end", §13.2.7): the parser-blocking scripts — run on the whole
/// parsed document here, so one in the body blocks the paint of what is
/// above it too, where a browser could paint that first — and every
/// sheet the parser made, `<link rel=stylesheet>` and `<style>`, with
/// their imports. HTML makes only those in the head render-blocking (a
/// document allows render-blocking elements until its body is parsed);
/// a sheet in the body blocks here as it does the content after it in
/// the big engines. Fonts (`font-display: auto` paints a fallback after
/// a block period; this paints it at once), pictures, `defer`, `async`
/// and module scripts do not.
const Load = struct {
    active: bool = false,
    failure: u64 = 0,
    fonts: bool = false,
    pictures_in_view: bool = false,
    pictures_near: bool = false,
    t_parse: u64 = 0,
    t_scripts: u64 = 0,
    t_sheets: u64 = 0,
    t_layout: u64 = 0,
    t_paint: u64 = 0,
    t_fonts: u64 = 0,
    t_pictures: u64 = 0,
    t_load_tasks: u64 = 0,
    nodes: usize = 0,
    /// Since `load_t0`: the first frame committed, the first with text or
    /// a picture in it, and the first turn with the load's scripts done
    /// and no task due — the page takes input at once from then.
    first_paint_ms: ?u64 = null,
    contentful_ms: ?u64 = null,
    interactive_ms: ?u64 = null,
    /// The load's tasks and slices: how many, the longest and what it
    /// was — the longest the page did not look at its input.
    tasks: u64 = 0,
    longest_ms: u64 = 0,
    longest_buf: [48]u8 = undefined,
    longest_len: usize = 0,
    long_said: u32 = 0,
    /// When the load's first paint was done and the loop took it over
    /// (ms since boot), and where its time went from then.
    active_at: u64 = 0,
    spent: Spent = .{},
    cmd_parts: CmdParts = .{},
};
var ld: Load = .{};

/// The load's wall time after its first paint, by what the serve loop's
/// turns did, in ms (the phases of the "loaded in" line are parts of
/// these: the load tasks are scripts', the later layouts the renders').
/// The board's line said "loaded in 44142 ms" over phases summing to a
/// second (2026-12-19).
const Spent = struct {
    /// Waiting for the host: nothing to do but wait for its news (a
    /// request's answer, input, a tick).
    waiting: u64 = 0,
    /// The host's commands and news taken (input, answers delivered to
    /// the page and the work they set off).
    commands: u64 = 0,
    /// Load tasks: the document's scripts in turn, DOMContentLoaded, load.
    load_tasks: u64 = 0,
    /// Timers, events and the other tasks due.
    tasks: u64 = 0,
    /// Animation frames and the restyles, layouts and paints after.
    renders: u64 = 0,
    fonts_pictures: u64 = 0,
    idle: u64 = 0,
    observers: u64 = 0,
    overdraw: u64 = 0,
    /// The loop's own work between (the requests' upkeep, a reclaim
    /// after a task).
    rest: u64 = 0,
};

/// What the host's commands and answers did, in microseconds, so the
/// load's "its commands and answers" sums (the board's 53 s of them on a
/// soft navigation said nothing more, 2026-12-20): parsing markup a
/// script handed over (`innerHTML`, `createContextualFragment`, …), the
/// scripts themselves (what the profiler saw run, less the layouts and
/// parses inside them), style (with the sheets), layout, paint, decoding
/// pictures, taking bodies from the host, and the rest.
const CmdParts = struct {
    parse: u64 = 0,
    script: u64 = 0,
    style: u64 = 0,
    layout: u64 = 0,
    paint: u64 = 0,
    pictures: u64 = 0,
    taking: u64 = 0,
    all: u64 = 0,
};

const PartsAt = struct { costs: Costs, parse_ns: u64, js_ns: u64, take_us: u64, cycles: u64 };

fn partsNow() PartsAt {
    return .{
        .costs = costs,
        .parse_ns = if (scripts_up) scripts.parse_ns else 0,
        .js_ns = if (scripts_up) prof.sampled_ns else 0,
        .take_us = net_page.take_us,
        .cycles = usys.cycles(),
    };
}

fn partsSince(t0: PartsAt) void {
    if (!ld.active) return;
    const d = costs.since(t0.costs);
    const p = &ld.cmd_parts;
    const parse_us = ((if (scripts_up) scripts.parse_ns else 0) -| t0.parse_ns) / 1000;
    const js_us = ((if (scripts_up) prof.sampled_ns else 0) -| t0.js_ns) / 1000;
    p.parse += parse_us;
    // The profiler's time in scripts holds the layouts their reads forced
    // and the markup they parsed: counted where they belong.
    p.script += js_us -| (d.forced_us + parse_us);
    p.style += d.sheets_us + d.style_us;
    p.layout += d.layout_us;
    p.paint += d.paint_us;
    p.pictures += d.pictures_us;
    p.taking += net_page.take_us -| t0.take_us;
    p.all += usSince(t0.cycles);
}

fn spend(acc: *u64, t0: u64) void {
    // A turn the load's account began in counts from its start (the
    // navigation's command paints first and goes on).
    if (ld.active) acc.* += usys.nowMs() -| @max(t0, ld.active_at);
}

/// A picture is on the screen (for the first contentful paint).
var picture_shown = false;

/// One step of the load's work, within the frame's budget.
fn continueLoad(act: web.eventloop.Action) void {
    const t0 = usys.nowMs();
    const deadline = t0 + web.eventloop.frame_ms;
    switch (act) {
        .fonts => {
            phase = "loading its web fonts";
            ld.fonts = false;
            const before = page_fonts.n_web;
            loadFontFaces();
            // The text was set in a fallback face: set again in the page's.
            if (page_fonts.n_web != before) {
                noteCause("web fonts arrived");
                relayout(false);
            }
            ld.t_fonts += usys.nowMs() - t0;
        },
        .pictures => {
            phase = "loading its pictures";
            // The load's passes take the pictures that are in and come
            // back for the rest as they arrive (`picturesMayGo`).
            fetch_no_wait = true;
            pics_pending = false;
            defer fetch_no_wait = false;
            const completions = net_page.completions;
            if (ld.pictures_in_view) {
                ld.pictures_in_view = loadPicturesBy(std.math.maxInt(usize), .in_view, deadline) or pics_pending;
            } else {
                ld.pictures_near = loadPicturesBy(std.math.maxInt(usize), .near, deadline) or pics_pending;
            }
            pic_wait_mark = if (pics_pending and !pics_progressed) completions else null;
            ld.t_pictures += usys.nowMs() - t0;
        },
        else => {},
    }
    noteTask(if (act == .fonts) "web fonts" else "pictures", usys.nowMs() - t0);
    // (Before the load may end here: its time is the load's account's.)
    spend(&ld.spent.fonts_pictures, t0);
    finishLoadIfDone();
}

/// The picture pass skipped pictures still on their way (`fetch_pending`)
/// and decoded none: it waits for the next request to end (`completions`
/// past this mark) before it walks the boxes again.
var pic_wait_mark: ?u64 = null;
var pics_pending = false;
var pics_progressed = false;

fn picturesMayGo() bool {
    const m = pic_wait_mark orelse return true;
    return m != net_page.completions;
}

/// A task or a slice ran for `ms`: the longest is the load's worst wait
/// for input, and one past a quarter of a second is said as it happens.
fn noteTask(name: []const u8, ms: u64) void {
    if (!ld.active and ld.interactive_ms != null) {
        if (ms >= long_task_ms and ld.long_said < 40) sayLongTask(name, ms);
        return;
    }
    ld.tasks += 1;
    if (ms > ld.longest_ms) {
        ld.longest_ms = ms;
        ld.longest_len = @min(name.len, ld.longest_buf.len);
        @memcpy(ld.longest_buf[0..ld.longest_len], name[0..ld.longest_len]);
    }
    if (ms >= long_task_ms and ld.long_said < 40) sayLongTask(name, ms);
}

/// A task this long kept the page from its input: said, with what it was.
const long_task_ms: u64 = 250;

fn sayLongTask(name: []const u8, ms: u64) void {
    ld.long_said += 1;
    var line: [200]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: a long task: {s}, {d} ms without input", .{ name, ms }) catch "webpage: a long task");
}

/// The load is over when its fonts, pictures and tasks are: its line,
/// and `done` to the host.
fn finishLoadIfDone() void {
    if (!ld.active) return;
    if (ld.fonts or ld.pictures_in_view or ld.pictures_near) return;
    if (scripts_up and scripts.loadTasksLeft()) return;
    ld.active = false;
    phase = "editing it";
    const doc = page.doc orelse return;
    if (ld.failure == 0) {
        var line: [400]u8 = undefined;
        // (The script heaps: the cells live after the last collection and
        // the bookkeeping heap's live bytes — the line said the second as
        // "script heap" until 2026-12-19.)
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: loaded in {d} ms: fetch {d}, parse {d}, scripts {d} (then {d} in tasks), sheets {d}, fonts {d}, style+layout {d}, paint {d}, pictures {d} ({d} nodes; document {d} KB, layout {d} KB of {d}; {d} scripts, {d} errors, script cells {d} KB of {d}, bookkeeping {d} KB)", .{ usys.nowMs() - load_t0, fetch_ms, ld.t_parse, ld.t_scripts, ld.t_load_tasks, ld.t_sheets, ld.t_fonts, ld.t_layout, ld.t_paint, ld.t_pictures, doc.nodes.len, docKB(), layoutKB(), (region.len + layout_region.len) / 1024, if (scripts_up) scripts.scripts_run else 0, if (scripts_up) scripts.script_errors else 0, if (scripts_up) vm.heap.live_bytes / 1024 else 0, js_region.len / 1024, if (scripts_up) js_meta.live / 1024 else 0 }) catch "webpage: loaded");
        sayWallTime();
        sayMissingGlyphs();
    }
    sayCommitted("loaded");
    sayLoadTimes();
    event(.load, @intFromEnum(if (ld.failure == 0) wire.LoadState.done else wire.LoadState.failed), ld.failure);
}

/// The navigation's moments, in one line: when the window first had a
/// frame, a frame with content, and a page that answers at once.
/// The load's wall time in one line that sums to the "loaded in" figure:
/// up to the first paint (the phases: fetch, parse, the parser-blocking
/// scripts, sheets, the first layout and paint), then what the serve
/// loop did (`Spent`); and of all of it, how much was collecting (inside
/// the scripts' parts).
fn sayWallTime() void {
    const sp = ld.spent;
    const gcs = if (scripts_up) vm.heap.collections -| load_gcs else 0;
    const gc_ms = if (scripts_up) (vm.heap.gc_ns -| load_gc_ns) / 1_000_000 else 0;
    // (Two lines: a log line past ~250 bytes is cut in the drills' logs.)
    var line: [300]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: the load's {d} ms: to the first paint {d}; then waiting for the host {d}, its commands and answers {d}, load tasks {d}, timers and events {d}", .{ usys.nowMs() -| load_t0, ld.active_at -| load_t0, sp.waiting, sp.commands, sp.load_tasks, sp.tasks }) catch "webpage: the load's time");
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: and frames and renders {d}, fonts and pictures {d}, idle callbacks {d}, observers {d}, overdraw {d}, between turns {d}; collecting {d} ms in {d} collections (in the scripts' parts)", .{ sp.renders, sp.fonts_pictures, sp.idle, sp.observers, sp.overdraw, sp.rest, gc_ms, gcs }) catch "webpage: the load's time");
    // Of the commands and answers: their parts, and what is left.
    const cp = ld.cmd_parts;
    const named = cp.parse + cp.script + cp.style + cp.layout + cp.paint + cp.pictures + cp.taking;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: of its commands and answers' {d} ms: parse {d}, script {d}, style {d}, layout {d}, paint {d}, pictures {d}, taking bodies {d}, other {d}", .{ cp.all / 1000, cp.parse / 1000, cp.script / 1000, cp.style / 1000, cp.layout / 1000, cp.paint / 1000, cp.pictures / 1000, cp.taking / 1000, (cp.all -| named) / 1000 }) catch "webpage: the commands' parts");
}

fn sayLoadTimes() void {
    if (ld.failure != 0) return;
    var line: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: first paint at {d} ms, first contentful paint at {d} ms, interactive at {d} ms; the load ran {d} tasks, the longest {d} ms ({s})", .{ ld.first_paint_ms orelse 0, ld.contentful_ms orelse 0, ld.interactive_ms orelse 0, ld.tasks, ld.longest_ms, ld.longest_buf[0..ld.longest_len] }) catch "webpage: load times");
}

/// The sheets' `@font-face` rules: each face fetched through the host,
/// normalised to SFNT (WOFF and WOFF2 decompress into the arena) and
/// parsed by `lib/font` into a face the layout picks by family.
/// Not inlined: WOFF's inflate holds a 64 KB window, and inlined into
/// `present` it sat on the stack under every script's parse.
noinline fn loadFontFaces() void {
    if (page.fonts_loaded) return;
    page.fonts_loaded = true;
    const base = &(page.base orelse return);
    var loaded: usize = 0;
    // Every face starts at once, then each is taken in turn (`prefetch`):
    // a page's six faces cost the slowest one's time, not their sum.
    {
        var started: usize = 0;
        for (page.sheets) |sheet| for (sheet.font_faces) |ff| {
            if (started == max_web_faces) break;
            if (!ff.latin) continue; // a subset this page's Latin never uses
            var ubuf: [8 << 10]u8 = undefined;
            var ufba = std.heap.FixedBufferAllocator.init(&ubuf);
            const face_base: web.url.Url = if (ff.base) |b| (web.url.parse(ufba.allocator(), b, null) catch base.*) else base.*;
            const u = web.url.resolve(ufba.allocator(), ff.src, &face_base) catch continue;
            prefetch(u.href(ufba.allocator()) catch continue, .blocking, false);
            started += 1;
        };
    }
    for (page.sheets) |sheet| for (sheet.font_faces) |ff| {
        if (loaded == max_web_faces) return;
        if (!ff.latin) continue;
        // A face declared by a fetched sheet resolves against that sheet.
        const face_base: web.url.Url = if (ff.base) |b| (web.url.parse(arena(), b, null) catch base.*) else base.*;
        const u = web.url.resolve(arena(), ff.src, &face_base) catch continue;
        const href = u.href(arena()) catch outOfMemory();
        const bytes = fetchResource(href, 4 << 20) orelse {
            logLine("webpage: font-face not loaded: ", ff.family);
            continue;
        };
        // WOFF and WOFF2 state the SFNT's size at the same place.
        var out_len: usize = bytes.len;
        if (bytes.len >= 20 and (std.mem.eql(u8, bytes[0..4], "wOFF") or std.mem.eql(u8, bytes[0..4], "wOF2"))) out_len = @min(4 << 20, std.mem.readInt(u32, bytes[16..20], .big));
        const out = arena().alloc(u8, @max(out_len, bytes.len)) catch outOfMemory();
        const sfnt = font.toSfnt(arena(), bytes, out) catch {
            logLine("webpage: font-face unreadable: ", ff.family);
            continue;
        };
        const face = font.Font.parse(sfnt) catch {
            logLine("webpage: font-face unreadable: ", ff.family);
            continue;
        };
        if (page_fonts.addWebFaceAs(ff.family, face, ff.weight, ff.italic)) {
            loaded += 1;
            logLine("webpage: font-face loaded: ", ff.family);
        }
    };
}

// ------------------------------------------------------- linked sheets

/// A linked sheet's text, fetched through the host once per page: the
/// cascade is collected again on a theme change and must not pay the
/// network twice. Reset with the document.
const max_sheets = 32;
const max_sheet_bytes = 1 << 20;
const CachedSheet = struct { url: []const u8, text: []const u8 };
var sheet_cache: [max_sheets]CachedSheet = undefined;
var n_sheet_cache: usize = 0;

fn sheetFetch(_: *anyopaque, href: []const u8, base_text: ?[]const u8) ?web.style.Loader.Loaded {
    const a = arena();
    const page_base = &(page.base orelse return null);
    // The URL worked out on the stack: every reading of the sheets asks
    // again, and each asking left its URL in the document heap.
    var ubuf: [8 << 10]u8 = undefined;
    var ufba = std.heap.FixedBufferAllocator.init(&ubuf);
    const ua = ufba.allocator();
    const rel_base: web.url.Url = if (base_text) |b| (web.url.parse(ua, b, null) catch page_base.*) else page_base.*;
    const u = web.url.resolve(ua, href, &rel_base) catch return null;
    const url_found = u.href(ua) catch return null;
    for (sheet_cache[0..n_sheet_cache]) |c| if (std.mem.eql(u8, c.url, url_found)) return .{ .text = c.text, .url = c.url };
    if (n_sheet_cache == max_sheets) return null;
    const url_text = a.dupe(u8, url_found) catch return null;
    next_dest = .style;
    const fetched = fetchResourceInto(a, url_text, max_sheet_bytes);
    next_dest = .empty;
    const bytes = fetched orelse {
        logLine("webpage: sheet not loaded: ", url_text);
        return null;
    };
    const text = web.encoding.decode(a, web.encoding.detect(bytes, res_type[0..res_type_len]), bytes) catch return null;
    sheet_cache[n_sheet_cache] = .{ .url = url_text, .text = text };
    n_sheet_cache += 1;
    logLine("webpage: sheet loaded: ", url_text);
    return .{ .text = text, .url = url_text };
}

/// The document's sheets, parsed through the layout arena — empty here,
/// reset by the relayout that follows — and kept as deep copies in the
/// document arena: a parse holds ten times what it keeps.
fn collectSheets(doc: *dom.Document) []const web.style.Sheet {
    // A sheet no source uses any more is freed as the list is made: a
    // page that changes its sheets as it runs (a component library
    // adopting one per shadow root, a style element rewritten) kept
    // every generation once, and Reddit's front page held 32 MB of
    // document heap at 9,900 nodes when it ran out (the board,
    // 2026-12-17).
    if (sheets_kept == null) sheets_kept = web.sheetcache.Cache.init(docOwned(.sheet_cache));
    const sk = &sheets_kept.?;
    // The keys a change may have brought: only the subtrees the scripts
    // touched (all of it when they touched too many to list).
    key_roots = if (!scripts_up) &.{} else scripts.takeKeyRoots();
    const changed: web.sheetcache.Changed = if (!scripts_up) .none else if (key_roots) |r| .{ .roots = r } else .all;
    const sources_changed = scripts_up and scripts.takeSheetsDirty();
    // The list as it was: the layout in the arena stays.
    if (sk.stands(doc, env(), uaSheet(env()), changed, sources_changed) catch outOfMemory()) return sk.sheets;
    // Each parse in the layout arena below what is there (the styles
    // and layout a restyle may start from), given back after each piece
    // is kept.
    // Little room below them: the layout goes first, as it did before
    // restyles could start from it (a whole restyle follows).
    if (reg_hi - lay_heap.top < 8 << 20) resetLayout();
    parse_mark = reg_hi;
    prefetchSheets(doc);
    const kept = sk.collect(layoutArena(), doc, env(), uaSheet(env()), sheetLoader(), .none, sources_changed, backToParseMark) catch outOfMemory();
    sayKept(sources_changed);
    backToParseMark();
    return kept;
}

/// The linked sheets not read yet start at once (a script inserted
/// several), before the cascade reads them one after another.
fn prefetchSheets(doc: *dom.Document) void {
    const base = &(page.base orelse return);
    var w = doc.walk(dom.document_id);
    while (w.next()) |id| {
        if (!isStylesheetLink(doc, id)) continue;
        const href = doc.getAttr(id, "href") orelse continue;
        var ubuf: [8 << 10]u8 = undefined;
        var ufba = std.heap.FixedBufferAllocator.init(&ubuf);
        const u = web.url.resolve(ufba.allocator(), href, base) catch continue;
        const abs = u.href(ufba.allocator()) catch continue;
        var cached = false;
        for (sheet_cache[0..n_sheet_cache]) |c| if (std.mem.eql(u8, c.url, abs)) {
            cached = true;
        };
        if (!cached) prefetch(abs, .blocking, false);
    }
}

fn isStylesheetLink(doc: *const dom.Document, id: dom.NodeId) bool {
    if (!doc.isHtml(id, "link")) return false;
    const rel = doc.getAttr(id, "rel") orelse return false;
    var it = std.mem.tokenizeAny(u8, rel, " \t\r\n\x0c");
    while (it.next()) |t| if (std.ascii.eqlIgnoreCase(t, "stylesheet")) return true;
    return false;
}

/// The preload scanner, as this page can have one (HTML §13.2.2's
/// "speculative HTML parsing" lets a browser fetch ahead while a
/// parser-blocking script holds the parser). Here the document is parsed
/// whole before any script runs (`present`), so there is no unparsed
/// rest to scan ahead in; the equivalent is to start, the moment the
/// parse is done and before the first script runs, every subresource
/// the parsed document names, most urgent first: the sheets and the
/// parser-blocking scripts (they block the first paint), then the
/// deferred, async and module scripts and the `preload`s, then the first
/// pictures. A parser-blocking script then waits for its own bytes only,
/// the others coming meanwhile. What scripts insert later starts as they
/// insert it (`Host.prefetch`).
fn preload(doc: *dom.Document) void {
    const base = &(page.base orelse return);
    const max_pictures_early = 12;
    var pictures: usize = 0;
    for (0..3) |pass| {
        var w = doc.walk(dom.document_id);
        while (w.next()) |id| {
            const n = doc.get(id);
            if (n.kind != .element) continue;
            var href: ?[]const u8 = null;
            var prio: web.netqueue.Priority = .rest;
            var image = false;
            var module = false;
            if (isStylesheetLink(doc, id)) {
                if (pass != 0) continue;
                href = doc.getAttr(id, "href");
                prio = .blocking;
            } else if (doc.isHtml(id, "link")) {
                if (pass != 1) continue;
                const rel = doc.getAttr(id, "rel") orelse continue;
                if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, rel, " "), "preload") and !std.ascii.eqlIgnoreCase(std.mem.trim(u8, rel, " "), "modulepreload")) continue;
                const as = doc.getAttr(id, "as") orelse "";
                if (std.ascii.eqlIgnoreCase(as, "image")) image = true else if (!std.ascii.eqlIgnoreCase(as, "script") and !std.ascii.eqlIgnoreCase(as, "style") and !std.ascii.eqlIgnoreCase(as, "font") and !std.ascii.eqlIgnoreCase(rel, "modulepreload")) continue;
                href = doc.getAttr(id, "href");
                prio = if (image) .picture_near else .fetch;
            } else if (doc.isHtml(id, "script")) {
                if (!scripting) continue;
                const src = doc.getAttr(id, "src") orelse continue;
                if (doc.getAttr(id, "nomodule") != null) continue;
                const ty = std.mem.trim(u8, doc.getAttr(id, "type") orelse "", " \t\r\n");
                module = std.ascii.eqlIgnoreCase(ty, "module");
                if (!module and ty.len > 0 and std.ascii.indexOfIgnoreCase(ty, "javascript") == null and std.ascii.indexOfIgnoreCase(ty, "ecmascript") == null) continue;
                const blocking = !module and doc.getAttr(id, "async") == null and doc.getAttr(id, "defer") == null;
                if (pass != @as(usize, if (blocking) 0 else 1)) continue;
                href = src;
                prio = if (blocking) .blocking else .fetch;
            } else if (doc.isHtml(id, "img")) {
                if (pass != 2 or pictures == max_pictures_early) continue;
                const src = doc.getAttr(id, "src") orelse continue;
                if (doc.getAttr(id, "loading")) |l| if (std.ascii.eqlIgnoreCase(l, "lazy")) continue;
                href = src;
                prio = .picture_near;
                image = true;
                pictures += 1;
            } else continue;
            const h = href orelse continue;
            var ubuf: [8 << 10]u8 = undefined;
            var ufba = std.heap.FixedBufferAllocator.init(&ubuf);
            const u = web.url.resolve(ufba.allocator(), h, base) catch continue;
            // A module is fetched by its URL without its fragment.
            const abs = (if (module) u.serialize(ufba.allocator(), true) else u.href(ufba.allocator())) catch continue;
            prefetch(abs, prio, image);
        }
    }
}

/// The subtrees the changes the last reading of the sheets took put keys
/// into (null: too many to list); valid until the scripts change more.
var key_roots: ?[]const dom.NodeId = &.{};
/// Where the layout arena stood when the sheets began to be parsed.
var parse_mark: usize = 0;
fn backToParseMark() void {
    setHi(parse_mark);
}

/// A reading of the sheets that parsed anything (the first, a new
/// component's sheet), said.
fn sayKept(changed: bool) void {
    const r = sheets_kept.?.last;
    if (r.parsed == 0) return;
    var rb: [200]u8 = undefined;
    var line: [256]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: sheets: {s}; {d} KB kept", .{ r.describe(changed, &rb), sheets_kept.?.bytes() / 1024 }) catch "webpage: sheets read");
}

fn sheetLoader() web.style.Loader {
    return .{ .ctx = @ptrCast(&sheet_cache), .fetch = sheetFetch };
}

fn logLine(prefix: []const u8, text: []const u8) void {
    var line: [160]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "{s}{s}", .{ prefix, text[0..@min(text.len, 100)] }) catch prefix);
}

fn pictureOf(node: dom.NodeId) ?*Picture {
    return pictureIn(0, node);
}

/// The picture of element `node` of document `di` (0: the page's).
fn pictureIn(di: u32, node: dom.NodeId) ?*Picture {
    for (page.pictures[0..page.n_pictures]) |*p| if (p.node == node and p.di == di) return p;
    return null;
}

/// Whether document `di` may have another element's picture (a frame's
/// within its share: `max_frame_pictures`, the frames half the table).
fn pictureRoom(di: u32) bool {
    if (page.n_pictures == max_pictures) return false;
    if (di == 0) return true;
    var mine: usize = 0;
    var frames_n: usize = 0;
    for (page.pictures[0..page.n_pictures]) |p| if (p.di != 0) {
        frames_n += 1;
        if (p.di == di) mine += 1;
    };
    return mine < max_frame_pictures and frames_n < max_pictures / 2;
}

/// The pixels frame `di`'s pictures keep in the store now, but picture
/// `except`'s.
fn framePixelBytes(di: u32, except: usize) usize {
    var n: usize = 0;
    for (page.pictures[0..page.n_pictures]) |p| if (p.di == di and p.pic != except) if (pstore.pics[p.pic].pixels) |bm| {
        n += bm.rgba.len;
    };
    for (page.backgrounds[0..page.n_backgrounds]) |bg| if (bg.di == di) if (bg.pic) |i| if (i != except) if (pstore.pics[i].pixels) |bm| {
        n += bm.rgba.len;
    };
    return n;
}

/// Whether frame `di` may keep `len` more bytes of pixels for picture
/// `i` (its share of the store, `frame_store_share`); said once a page.
fn frameShareAllows(di: u32, i: usize, len: usize) bool {
    if (di == 0) return true;
    if (framePixelBytes(di, i) + len <= frame_store_share) return true;
    if (!frame_share_said) {
        frame_share_said = true;
        var line: [200]u8 = undefined;
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: frame {d}'s pictures would hold more than its {d} KB of the picture store: the rest wait until its own are let go", .{ di, frame_store_share / 1024 }) catch "webpage: a frame's pictures past its share");
    }
    return false;
}
var frame_share_said = false;

/// The pictures and backgrounds of frame documents that went (a frame
/// navigated or removed, the scripts stopped): their slots and pixels
/// given back.
fn releaseFramePictures() void {
    var i: usize = 0;
    while (i < page.n_pictures) {
        const p = page.pictures[i];
        if (p.di != 0 and !(scripts_up and scripts.liveFrame(p.di))) {
            page.pictures[i] = page.pictures[page.n_pictures - 1];
            page.n_pictures -= 1;
            dropPic(p.pic);
        } else i += 1;
    }
    i = 0;
    while (i < page.n_backgrounds) {
        const bg = page.backgrounds[i];
        if (bg.di != 0 and !(scripts_up and scripts.liveFrame(bg.di))) {
            page.backgrounds[i] = page.backgrounds[page.n_backgrounds - 1];
            page.n_backgrounds -= 1;
            if (bg.pic) |pi| dropPic(pi);
        } else i += 1;
    }
}

/// A picture decoded: its pixels (in the scratch) and its size in CSS
/// pixels at zoom 1, which the layout keeps whatever the store does.
const Decoded = struct { bm: web.layout.Bitmap, size: [2]f64 };

/// A picture's pixels from its file: SVG rasterized at the zoom (so it
/// paints pixel for pixel; its density says so), anything else decoded
/// to cover `want`, the device pixels its box is drawn at (0: not known
/// yet — a picture's first decode, before its box has its size).
/// A failure says which picture, at what size, and how much of the
/// picture scratch it had used: Wikipedia's sprite failed on the board
/// as "svg not drawn: OutOfMemory" and nothing more (2026-12-15).
fn decodePicture(scratch: std.mem.Allocator, bytes: []const u8, href: []const u8, want: [2]u32) ?Decoded {
    const t_dec = usys.cycles();
    defer costs.pictures_us += usSince(t_dec);
    var line: [320]u8 = undefined;
    if (mosslib.svg.sniff(bytes)) {
        var size: [2]usize = .{ 0, 0 };
        const img = mosslib.svg.renderSized(scratch, bytes, zoomScale(), &size) catch |e| {
            _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: svg not drawn ({s}): {s} at {d}x{d} px (zoom {d}%; {d} KB of the {d} KB picture scratch used, {d} KB of file)", .{ @errorName(e), href[0..@min(href.len, 120)], size[0], size[1], zoom_pct, picture_scratch_fba.end / 1024, picture_scratch.len / 1024, bytes.len / 1024 }) catch "webpage: svg not drawn");
            return null;
        };
        const z = zoomScale();
        return .{ .bm = .{ .w = img.w, .h = img.h, .rgba = img.rgba, .density = z }, .size = .{ @as(f64, @floatFromInt(img.w)) / z, @as(f64, @floatFromInt(img.h)) / z } };
    }
    // The pixels kept are the size the picture is drawn at (a 640 by 640
    // photograph drawn 140 by 78 is kept 160 by 160), and at most what
    // the scratch has left beside the decoder's working set and what the
    // whole store holds: a bigger picture is reduced as it is decoded
    // and drawn at its own size (its density). A 683 KB PNG did not
    // decode in the 6 MB scratch on the board: the decoder held the
    // whole inflated image beside the whole frame (2026-12-17).
    const room = picture_scratch.len - picture_scratch_fba.end;
    const budget = @min(room -| picture_working, pstore.capacity());
    // Drawn at a size not known yet (no `width` and `height`, no CSS
    // size): at most what covers the view, never the file's size beyond
    // it (a 4000x3000 photograph is kept 2000x1500 under a 1920x902 view
    // until its box says how small it is drawn).
    const cover = web.picstore.decodeWant(want, .{ @intCast(vw), @intCast(vh) });
    const fit = mosslib.image.decodeCover(scratch, bytes, budget, cover[0], cover[1]) catch |e| {
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: image not decoded ({s}): {s} ({d} KB of the {d} KB picture scratch used, {d} KB of file)", .{ @errorName(e), href[0..@min(href.len, 120)], picture_scratch_fba.end / 1024, picture_scratch.len / 1024, bytes.len / 1024 }) catch "webpage: image not decoded");
        return null;
    };
    const img = fit.img;
    // Smaller than it is drawn (or, drawn at a size not known yet, than
    // its file): the budget's doing, and said.
    const short = if (want[0] > 0 and want[1] > 0) img.w < want[0] or img.h < want[1] else fit.scale > 1;
    if (short) {
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: picture reduced 1:{d}: {s} is {d}x{d}, drawn {d}x{d}, kept as {d}x{d} ({d} KB of pixels allowed: {d} KB of scratch free)", .{ fit.scale, href[0..@min(href.len, 120)], fit.src_w, fit.src_h, want[0], want[1], img.w, img.h, budget / 1024, room / 1024 }) catch "webpage: picture reduced");
    }
    return .{ .bm = .{ .w = img.w, .h = img.h, .rgba = img.rgba, .density = @as(f64, @floatFromInt(img.w)) / @as(f64, @floatFromInt(fit.src_w)) }, .size = .{ @floatFromInt(fit.src_w), @floatFromInt(fit.src_h) } };
}

/// The view moved or was laid out again since the store last refused a
/// picture near it (null: it has not): until then the pictures near the
/// view that are not in it are not decoded again only to be refused.
var store_full_at: ?[2]f64 = null;

fn viewKey() [2]f64 {
    return .{ page.scroll_y, @floatFromInt(costs.relayouts) };
}

/// Keep a decoded picture's pixels in the store (`web.picstore`), which
/// lets go of pictures far from the view to make room. A picture in
/// view the store cannot hold whole (it holds only pictures in view) is
/// kept reduced, and says so; one near the view that does not fit
/// waits for the view to move.
fn keepPixels(i: usize, d: Decoded, href: []const u8) bool {
    var line: [320]u8 = undefined;
    const kept = web.picstore.keepFitting(&pstore, i, d.bm, d.size) orelse {
        if (!pstore.pics[i].in_view) {
            store_full_at = viewKey();
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: picture not kept yet: {s} {d}x{d} wants {d} KB; the store's {d} KB of {d} KB are pictures in view or near it; it waits until the store could hold it", .{ href[0..@min(href.len, 120)], d.bm.w, d.bm.h, @as(usize, d.bm.w) * d.bm.h * 4 / 1024, pstore.used() / 1024, pstore.capacity() / 1024 }) catch "webpage: picture not kept yet");
        }
        return false;
    };
    if (kept.k > 1) _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: picture reduced 1:{d} in view: {s} kept as {d}x{d}; the store's {d} KB of {d} KB are all pictures in view", .{ kept.k, href[0..@min(href.len, 120)], kept.bm.w, kept.bm.h, pstore.used() / 1024, pstore.capacity() / 1024 }) catch "webpage: picture reduced in view");
    return true;
}

/// What the store's lines call picture `i`: its URL, or what it is.
fn storeName(_: ?*anyopaque, i: usize, buf: []u8) []const u8 {
    for (page.backgrounds[0..page.n_backgrounds]) |*bg| if (bg.pic) |b| if (b == i) {
        return std.fmt.bufPrint(buf, "{s}", .{bg.href[0..@min(bg.href.len, buf.len)]}) catch "a background";
    };
    const page_doc = page.doc orelse return "a picture";
    for (page.pictures[0..page.n_pictures]) |*p| if (p.pic == i) {
        const doc = if (p.di == 0) page_doc else if (scripts_up and scripts.liveFrame(p.di)) scripts.docAt(p.di) else return "a frame's picture";
        const src = doc.getAttr(p.node, "src") orelse doc.getAttr(p.node, "data") orelse return "an inline svg";
        return std.fmt.bufPrint(buf, "{s}", .{src[0..@min(src.len, buf.len)]}) catch "a picture";
    };
    return "a picture";
}

fn storeLog(_: ?*anyopaque, text: []const u8) void {
    var line: [600]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: {s}", .{text}) catch "webpage: picture let go");
}

/// A picture's slot in the store goes (its node went): the last slot
/// takes its place, and whoever named that one names this.
fn dropPic(i: usize) void {
    const last = pstore.n - 1;
    pstore.remove(i);
    for (page.pictures[0..page.n_pictures]) |*p| if (p.pic == last) {
        p.pic = i;
    };
    for (page.backgrounds[0..page.n_backgrounds]) |*bg| if (bg.pic) |b| if (b == last) {
        bg.pic = i;
    };
}

/// A background url resolved against its sheet (or the page).
fn backgroundHref(a: std.mem.Allocator, url_text: []const u8, base_text: ?[]const u8) ?[]const u8 {
    const page_base = &(page.base orelse return null);
    const b: web.url.Url = if (base_text) |bt| (web.url.parse(a, bt, null) catch page_base.*) else page_base.*;
    const u = web.url.resolve(a, url_text, &b) catch return null;
    return u.href(a) catch null;
}

/// A background url of document `di`, resolved against its sheet, else
/// the document's own URL (a frame's, never the page's).
fn backgroundHrefIn(a: std.mem.Allocator, di: u32, url_text: []const u8, base_text: ?[]const u8) ?[]const u8 {
    if (di == 0) return backgroundHref(a, url_text, base_text);
    if (!scripts_up or !scripts.liveFrame(di)) return null;
    const b = web.url.parse(a, base_text orelse scripts.docBase(di), null) catch return null;
    const u = web.url.resolve(a, url_text, &b) catch return null;
    return u.href(a) catch null;
}

/// Pictures fetched on one `idle`: enough to keep the serve loop
/// answering a scroll between them; the page asks for another idle
/// while more remain.
const idle_picture_budget: usize = 4;

/// A box's content size in device pixels: what a picture in it is
/// drawn at.
fn contentSize(b: *const web.layout.Box) [2]u32 {
    const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
    const ch = b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
    if (cw < 1 or ch < 1) return .{ 0, 0 };
    return .{ @intFromFloat(@ceil(cw)), @intFromFloat(@ceil(ch)) };
}

/// The pictures near the viewport (a screen above and two below) —
/// `img` boxes', inline `svg`s' and `background-image`s' — fetched and
/// decoded lazily, at most `budget` of them, at the size they are drawn;
/// those the store let go decoded again when they come back near, from
/// the file it kept or a fetch. A relayout follows when a picture's
/// size became known, a repaint when only pixels came back, and a
/// `want_idle` event when the budget ran out with more to fetch.
fn loadPictures(budget: usize) void {
    if (loadPicturesBy(budget, .all, null)) event(.want_idle, 0, 0);
}

/// Which of the pictures near the view a pass takes: those in it (a
/// load's first), those around it, or both (an `idle`'s).
const PicturePass = enum { all, in_view, near };

/// Fetch and decode up to `budget` pictures of the pass, and none more
/// once `deadline` (ms) has passed and one was: a load decodes a frame's
/// worth a turn of the serve loop and looks for input between (it took
/// every picture in four viewports in one stretch until 2026-12-18:
/// 1.7 s without input on the board). True when some remain.
fn loadPicturesBy(budget: usize, pass: PicturePass, deadline: ?u64) bool {
    var st: PassState = .{ .budget = budget, .pass = pass, .deadline = deadline };
    var rounds: usize = 0;
    pics_progressed = false;
    while (rounds < 3) : (rounds += 1) {
        const l = page.layout orelse return false;
        const doc = page.doc orelse return false;
        const base = &(page.base orelse return false);
        const vhf: f64 = @floatFromInt(vh);
        const pd: PicDoc = .{ .l = l, .doc = doc, .base = base, .top = page.scroll_y - vhf, .bottom = page.scroll_y + 3 * vhf, .view_top = page.scroll_y, .view_bottom = page.scroll_y + vhf };
        // The frames near the view, each with its own viewport: their
        // pictures are taken in the same pass, so none of the page's is
        // let go for a frame's it would want, nor the other way round.
        releaseFrameResources();
        var fbases: [web.frameview.max_views]web.url.Url = undefined;
        var fds: [web.frameview.max_views]PicDoc = undefined;
        var ubuf: [web.frameview.max_views * 512]u8 = undefined;
        var ufba = std.heap.FixedBufferAllocator.init(&ubuf);
        const n_fd = framePicDocs(&fds, &fbases, ufba.allocator());
        // Every picture of the pass not in yet starts now, nearest the
        // view first (`prefetch`); the decodes below take each in turn.
        if (rounds == 0) {
            prefetchPictures(pd, pass);
            for (fds[0..n_fd]) |f| prefetchPictures(f, pass);
        }
        // First what is near the view and what is in it, before any
        // load: no load lets go of a picture this pass will want.
        pstore.begin();
        seePictures(pd);
        for (fds[0..n_fd]) |f| seePictures(f);
        st.full = if (store_full_at) |k| k[0] == viewKey()[0] and k[1] == viewKey()[1] else false;
        st.sized = 0;
        st.returned = 0;
        st.frames_touched = false;
        if (loadPicturesOf(pd, &st)) for (fds[0..n_fd]) |f| if (!loadPicturesOf(f, &st)) break;
        // A frame whose picture arrived: laid out again (its size is
        // known now) or painted (its pixels came back), its box damage.
        if (st.frames_touched and st.sized == 0) {
            if (st.returned > 0) {
                syncFrames();
                paintAll();
            } else refreshFrames();
            return st.more;
        }
        // Pixels back for a picture whose size was known change no box:
        // a repaint shows them.
        if (st.sized == 0) {
            if (st.returned > 0) paintAll();
            return st.more;
        }
        // Laid out again (their sizes are known now) and painted where
        // the layout moved and where the pictures are: during a scroll
        // through Reddit's feed each picture batch was a whole relayout
        // and a whole paint between steps (2026-12-17). (The frames
        // touched are synced by the page's layout.)
        noteCause("pictures arrived");
        noteScrollCause("pictures arrived");
        restyleFor(false, if (st.returned > 0) .whole else .damage, .{ .changes = &.{}, .layout = true });
        if (st.more) return true;
    }
    return st.more;
}

/// One document's pictures as a pass sees them: the page's own (`di` 0)
/// or a frame's — its view's layout, its URL, its own viewport (what is
/// near and in view is measured against the frame's scroll and size,
/// as lazy loading in a frame is), and whether any of it is on the
/// screen at all.
const PicDoc = struct {
    di: u32 = 0,
    l: *const web.layout.Layout,
    doc: *const dom.Document,
    base: *const web.url.Url,
    /// What is near (a screen above, two below) and what is in view, in
    /// the layout's own coordinates.
    top: f64,
    bottom: f64,
    view_top: f64,
    view_bottom: f64,

    fn inView(pd: *const PicDoc, b: *const web.layout.Box) bool {
        return b.y + b.h > pd.view_top and b.y < pd.view_bottom;
    }
    fn near(pd: *const PicDoc, b: *const web.layout.Box) bool {
        return !(b.y + b.h < pd.top or b.y > pd.bottom);
    }
};

/// What a pass has done so far, across its documents.
const PassState = struct {
    budget: usize,
    pass: PicturePass,
    deadline: ?u64,
    full: bool = false,
    fetched: usize = 0,
    more: bool = false,
    /// The page's own pictures whose size became known, or whose pixels
    /// came back; a frame's picture of either kind.
    sized: usize = 0,
    returned: usize = 0,
    frames_touched: bool = false,
};

/// The frames shown near the page's view, as documents a pass takes:
/// each frame's near range a screen of its own above and two below its
/// scroll, what is in view the part of its viewport the page's view
/// shows (a frame half on the screen has half a view). A frame not near
/// the page's view is not taken (its pictures wait, as the page's below
/// the fold do).
fn framePicDocs(out: []PicDoc, bases: []web.url.Url, a: std.mem.Allocator) usize {
    if (!scripts_up or frames.count() == 0) return 0;
    var n: usize = 0;
    const vhf: f64 = @floatFromInt(vh);
    frames.root_scroll = page.scroll_y;
    for (&frames.list) |*v| {
        if (!v.used or n == out.len) continue;
        const fl = v.l orelse continue;
        if (!scripts.liveFrame(v.di)) continue;
        const r = frames.rootRect(v) orelse continue;
        // Near the page's view at all?
        if (r[1] + r[3] < page.scroll_y - vhf or r[1] > page.scroll_y + 3 * vhf) continue;
        const o = frames.origin(v);
        // The page's view in the frame's own coordinates, cut to the part
        // of the frame that shows.
        const shown_top = @max(page.scroll_y, r[1]);
        const shown_bottom = @min(page.scroll_y + vhf, r[1] + r[3]);
        var view_top = shown_top - o[1] + v.scroll_y;
        var view_bottom = shown_bottom - o[1] + v.scroll_y;
        if (view_bottom <= view_top) {
            view_top = 0;
            view_bottom = 0;
        }
        bases[n] = web.url.parse(a, scripts.docBase(v.di), null) catch continue;
        out[n] = .{ .di = v.di, .l = fl, .doc = scripts.docAt(v.di), .base = &bases[n], .top = v.scroll_y - v.h, .bottom = v.scroll_y + 3 * v.h, .view_top = view_top, .view_bottom = view_bottom };
        n += 1;
    }
    return n;
}

/// A pass's first look at a document: its pictures near the view (and
/// in it) said to the store before anything is loaded.
fn seePictures(pd: PicDoc) void {
    const l = pd.l;
    for (0..l.boxes.len) |bi| {
        const b = l.boxes.get(bi);
        if (b.kind == .text or !pd.near(b)) continue;
        const in_view = pd.inView(b);
        if (b.style.background_image == .url) if (findBackgroundIn(pd.di, b.style.background_image.url, b.style.background_base)) |bg| if (bg.pic) |i| pstore.see(i, .{ 0, 0 }, in_view);
        if (b.style.mask_image == .url) if (findBackgroundIn(pd.di, b.style.mask_image.url, b.style.mask_base)) |bg| if (bg.pic) |i| pstore.see(i, .{ 0, 0 }, in_view);
        const node = b.node orelse continue;
        if (pictureIn(pd.di, node)) |p| pstore.see(p.pic, contentSize(b), in_view);
    }
}

/// Fetch and decode the pictures of one document a pass takes, within
/// its budget; false when the budget or the deadline stopped it.
fn loadPicturesOf(pd: PicDoc, st: *PassState) bool {
    const l = pd.l;
    const doc = pd.doc;
    for (0..l.boxes.len) |bi| {
        const b = l.boxes.get(bi);
        if (!pd.near(b)) continue;
        const in_view_box = pd.inView(b);
        if (st.pass == .in_view and !in_view_box) continue;
        if (st.pass == .near and in_view_box) continue;
        if (st.fetched >= st.budget or (st.fetched > 0 and st.deadline != null and usys.nowMs() >= st.deadline.?)) {
            st.more = true;
            return false;
        }
        if (b.kind != .text and b.style.background_image == .url) {
            if (loadBackground(pd.di, b.style.background_image.url, b.style.background_base, st.full)) {
                pictureBack(pd.di, st);
                st.fetched += 1;
            }
        }
        if (b.kind != .text and b.style.mask_image == .url) {
            if (loadBackground(pd.di, b.style.mask_image.url, b.style.mask_base, st.full)) {
                pictureBack(pd.di, st);
                st.fetched += 1;
            }
        }
        const node = b.node orelse continue;
        if (b.kind != .text and doc.get(node).namespace == .svg and std.mem.eql(u8, doc.get(node).name, "svg")) {
            if (pictureIn(pd.di, node)) |p| {
                if (pstore.wanted(p.pic) and !(st.full and !pstore.pics[p.pic].in_view) and renderSvg(p.pic, doc, node, b)) pictureBack(pd.di, st);
            } else if (pictureRoom(pd.di)) {
                const i = pstore.add(.svg) orelse continue;
                page.pictures[page.n_pictures] = .{ .node = node, .pic = i, .di = pd.di };
                page.n_pictures += 1;
                pstore.see(i, contentSize(b), in_view_box);
                if (renderSvg(i, doc, node, b)) pictureSized(pd.di, node, st);
            }
            continue;
        }
        // An `<object>` whose data is a picture is one; one whose
        // data is not (or does not load) shows its fallback content.
        const is_object = doc.isHtml(node, "object");
        if (!doc.isHtml(node, "img") and !is_object) continue;
        if (pictureIn(pd.di, node)) |p| {
            if (!pstore.wanted(p.pic)) {
                pstore.fitToDrawn(p.pic);
                continue;
            }
            if (st.full and !pstore.pics[p.pic].in_view) continue;
            st.fetched += 1;
            if (decodeImage(p.pic, pd, node, is_object)) pictureBack(pd.di, st);
            continue;
        }
        if (!pictureRoom(pd.di)) continue;
        const i = pstore.add(.img) orelse continue;
        page.pictures[page.n_pictures] = .{ .node = node, .pic = i, .di = pd.di };
        page.n_pictures += 1;
        // A box laid out before its picture is known has the size
        // its attributes or its style give it (else it is 0 by 0):
        // the first decode is at that size, not the file's (a 720x480
        // picture drawn 300x200 asked 1350 KB on the board).
        pstore.see(i, contentSize(b), in_view_box);
        st.fetched += 1;
        if (decodeImage(i, pd, node, is_object)) pictureSized(pd.di, node, st);
    }
    return true;
}

/// Pixels came back (or a background arrived) for document `di`: the
/// page's are a repaint, a frame's its box's.
fn pictureBack(di: u32, st: *PassState) void {
    if (di == 0) {
        st.returned += 1;
        return;
    }
    st.frames_touched = true;
    if (frames.ofDoc(di)) |v| v.dirty = true;
}

/// A picture's size became known in document `di`: the page's is laid
/// out again and painted at its box (`pictureArrived`), a frame is laid
/// out again.
fn pictureSized(di: u32, node: dom.NodeId, st: *PassState) void {
    if (di == 0) {
        st.sized += 1;
        pictureArrived(node);
        return;
    }
    picture_shown = true;
    st.frames_touched = true;
    if (scripts_up) scripts.markFrameChanged(di);
}

/// The pictures a pass will take, started side by side: those in the
/// view at `picture_view`, the rest at `picture_near` (the host's order,
/// `netqueue`), at most `max_started` a pass — a frame's asked for as
/// the frame (`force_req_doc`: the host answers by its record of it).
fn prefetchPictures(pd: PicDoc, pass: PicturePass) void {
    const max_started = 24;
    var started: usize = 0;
    const l = pd.l;
    const doc = pd.doc;
    if (pd.di != 0) force_req_doc = scripts.slotOf(pd.di);
    defer force_req_doc = null;
    for (0..2) |round| {
        for (0..l.boxes.len) |bi| {
            if (started == max_started) return;
            const b = l.boxes.get(bi);
            if (b.kind == .text or !pd.near(b)) continue;
            const in_view = pd.inView(b);
            if (pass == .in_view and !in_view) continue;
            if (pass == .near and in_view) continue;
            // The view's first, then the rest.
            if ((round == 0) != in_view) continue;
            const prio: web.netqueue.Priority = if (in_view) .picture_view else .picture_near;
            var ubuf: [8 << 10]u8 = undefined;
            var ufba = std.heap.FixedBufferAllocator.init(&ubuf);
            if (b.style.background_image == .url and findBackgroundIn(pd.di, b.style.background_image.url, b.style.background_base) == null) {
                if (backgroundHrefIn(ufba.allocator(), pd.di, b.style.background_image.url, b.style.background_base)) |href| {
                    prefetch(href, prio, true);
                    started += 1;
                }
                ufba.reset();
            }
            const node = b.node orelse continue;
            const is_object = doc.isHtml(node, "object");
            if (!doc.isHtml(node, "img") and !is_object) continue;
            if (pictureIn(pd.di, node)) |p| if (pstore.pics[p.pic].file != null or pstore.pics[p.pic].state == .failed or !pstore.wanted(p.pic)) continue;
            const src = doc.getAttr(node, if (is_object) "data" else "src") orelse continue;
            const u = web.url.resolve(ufba.allocator(), src, pd.base) catch continue;
            prefetch(u.href(ufba.allocator()) catch continue, prio, true);
            started += 1;
        }
    }
}

/// A picture arrived for `node`: the next damage paint paints its box.
fn pictureArrived(node: dom.NodeId) void {
    picture_shown = true;
    paint_epoch +%= 1;
    if (n_damage_nodes == damage_nodes.len) {
        // More than are kept apart: the next paint is whole.
        dirty_unseen = true;
        return;
    }
    damage_nodes[n_damage_nodes] = node;
    n_damage_nodes += 1;
}

/// Fetch (or take the store's kept file) and decode picture `i`, an
/// `img` or a picture `object` of document `pd`, at the size it is
/// drawn; true when its pixels are kept. A first failure marks it failed
/// (it keeps its placeholder); a picture decoded before keeps its size
/// whatever happens. Its first decode, or its first failure, is its
/// element's `load` or `error` (`script.Page.pictureSettled`). A frame's
/// picture is fetched as the frame (`force_req_doc`: its origin, its
/// cookies, its referrer, its CORS, by the host's record of it), and
/// kept within the frame's share of the store.
fn decodeImage(i: usize, pd: PicDoc, node: dom.NodeId, is_object: bool) bool {
    const p = &pstore.pics[i];
    const first = p.size == null;
    const doc = pd.doc;
    const src = doc.getAttr(node, if (is_object) "data" else "src") orelse return failedAt(i, first, pd.di, node);
    if (pd.di != 0 and p.drawn[0] > 0 and !frameShareAllows(pd.di, i, @as(usize, p.drawn[0]) * p.drawn[1] * 4)) return false;
    // The file and the decoder's working memory in the scratch, reset
    // per picture; the pixels (and the file, while there is room) are
    // kept in the store.
    const scratch = pictureScratch();
    const u = web.url.resolve(scratch, src, pd.base) catch return failedAt(i, first, pd.di, node);
    const href = u.href(scratch) catch return failedAt(i, first, pd.di, node);
    const kept_file = p.file;
    fetch_pending = false;
    if (pd.di != 0) force_req_doc = scripts.slotOf(pd.di);
    const fetched = if (kept_file == null) fetchPicture(scratch, href, 2 << 20) else null;
    force_req_doc = null;
    const bytes = kept_file orelse (fetched orelse {
        // Still on its way: the pass comes back for it.
        if (fetch_pending) {
            pics_pending = true;
            return false;
        }
        return failedAt(i, first, pd.di, node);
    });
    pics_progressed = true;
    // The size it is drawn at, its first time too when its box has one
    // before the picture is known (`width` and `height`, a CSS size).
    const d = decodePicture(scratch, bytes, href, p.drawn) orelse return failedAt(i, first, pd.di, node);
    if (pd.di != 0 and !frameShareAllows(pd.di, i, d.bm.rgba.len)) return false;
    if (!keepPixels(i, d, href)) return false;
    if (kept_file == null) pstore.keepFile(i, bytes);
    var line: [240]u8 = undefined;
    if (first) {
        if (scripts_up) scripts.pictureSettled(pd.di, node, true);
        if (pd.di != 0) {
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: image in frame {d} {s} {d}x{d}", .{ pd.di, src[0..@min(src.len, 120)], d.bm.w, d.bm.h }) catch "webpage: image in a frame");
        } else _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: image {s} {d}x{d}", .{ src[0..@min(src.len, 120)], d.bm.w, d.bm.h }) catch "webpage: image");
    } else {
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: picture back: {s} as {d}x{d} for {d}x{d} drawn ({s})", .{ src[0..@min(src.len, 120)], d.bm.w, d.bm.h, p.drawn[0], p.drawn[1], if (kept_file != null) "from its kept file" else "fetched again" }) catch "webpage: picture back");
    }
    return true;
}

/// A picture that never decoded and cannot: it keeps its placeholder.
/// (One that did keeps its size, and is tried again when next near.)
fn failed(i: usize, first: bool) bool {
    if (first) pstore.pics[i].state = .failed;
    return false;
}

/// `failed` for an element's picture: its first failure is its `error`.
fn failedAt(i: usize, first: bool, di: u32, node: dom.NodeId) bool {
    if (first and pstore.pics[i].state != .failed and scripts_up) scripts.pictureSettled(di, node, false);
    return failed(i, first);
}

/// The fill page CSS gives an inline `<svg>`, as the renderer takes it.
fn svgFill(st: *const web.style.Computed) ?[4]f64 {
    const f = st.fill orelse return null;
    return switch (f) {
        .none => .{ 0, 0, 0, 0 },
        .current => .{ st.color.r, st.color.g, st.color.b, st.color.a },
        .color => |c| .{ c.r, c.g, c.b, c.a },
    };
}

/// An inline `<svg>`, picture `i`: its own markup drawn at its box's
/// content size in its element's colour (for `currentColor`). True when
/// drawn and kept; drawn again from the document when the store let it
/// go and it comes back near the view.
fn renderSvg(i: usize, doc: *const dom.Document, node: dom.NodeId, b: *const web.layout.Box) bool {
    const first = pstore.pics[i].size == null;
    const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
    const ch = b.h - b.border[0] - b.border[2] - b.padding[0] - b.padding[2];
    if (cw < 1 or ch < 1) return failed(i, first);
    const scratch = pictureScratch();
    var markup: std.ArrayList(u8) = .empty;
    web.html.serializeSvgPicture(scratch, doc, node, &markup) catch return failed(i, first);
    const c = b.style.color;
    const w: usize = @intFromFloat(@round(cw));
    const h: usize = @intFromFloat(@round(ch));
    const img = mosslib.svg.renderSize(scratch, markup.items, w, h, .{ c.r, c.g, c.b, c.a }, svgFill(b.style)) catch |e| {
        logLine("webpage: inline svg not drawn: ", @errorName(e));
        return failed(i, first);
    };
    // Its density makes its size in CSS pixels the box's: a relayout
    // keeps the box as it was.
    const z = zoomScale();
    const density = @as(f64, @floatFromInt(img.w)) / cw * z;
    const d: Decoded = .{ .bm = .{ .w = img.w, .h = img.h, .rgba = img.rgba, .density = density }, .size = .{ @as(f64, @floatFromInt(img.w)) / density, @as(f64, @floatFromInt(img.h)) / density } };
    return keepPixels(i, d, "an inline svg");
}

/// Whether document `di` may have another background picture (a
/// frame's within its share, the frames half the table).
fn backgroundRoom(di: u32) bool {
    if (page.n_backgrounds == max_backgrounds) return false;
    if (di == 0) return true;
    var mine: usize = 0;
    var frames_n: usize = 0;
    for (page.backgrounds[0..page.n_backgrounds]) |bg| if (bg.di != 0) {
        frames_n += 1;
        if (bg.di == di) mine += 1;
    };
    return mine < max_frame_backgrounds and frames_n < max_backgrounds / 2;
}

/// Fetch and decode one background picture of document `di` unless it
/// is known and kept; true when its pixels arrived (new, or back after
/// the store let them go). `full`: the store refused a picture since the
/// view last moved, so one not in view waits. A frame's is fetched as
/// the frame and kept as its own.
fn loadBackground(di: u32, url_text: []const u8, base_text: ?[]const u8, full: bool) bool {
    if (findBackgroundIn(di, url_text, base_text)) |bg| return reloadBackground(bg, full);
    const scratch = pictureScratch();
    const href = backgroundHrefIn(scratch, di, url_text, base_text) orelse return false;
    for (page.backgrounds[0..page.n_backgrounds]) |*bg| if (bg.di == di and std.mem.eql(u8, bg.href, href)) {
        // The same picture under another spelling (or sheet).
        bg.url_ptr = @intFromPtr(url_text.ptr);
        bg.url_len = url_text.len;
        bg.base_ptr = if (base_text) |bt| @intFromPtr(bt.ptr) else 0;
        return reloadBackground(bg, full);
    };
    if (!backgroundRoom(di)) return false;
    const slot = &page.backgrounds[page.n_backgrounds];
    slot.* = .{ .di = di };
    slot.href = bg_href_fba.allocator().dupe(u8, href) catch return false;
    slot.url_ptr = @intFromPtr(url_text.ptr);
    slot.url_len = url_text.len;
    slot.base_ptr = if (base_text) |bt| @intFromPtr(bt.ptr) else 0;
    page.n_backgrounds += 1;
    const i = pstore.add(.background) orelse return false;
    slot.pic = i;
    pstore.see(i, .{ 0, 0 }, false);
    fetch_pending = false;
    if (di != 0) force_req_doc = scripts.slotOf(di);
    const fetched = fetchPicture(scratch, href, 2 << 20);
    force_req_doc = null;
    const bytes = fetched orelse {
        // Still on its way: the pass comes back for it.
        if (fetch_pending) {
            pics_pending = true;
            return false;
        }
        pstore.pics[i].state = .failed;
        return false;
    };
    pics_progressed = true;
    const d = decodePicture(scratch, bytes, href, .{ 0, 0 }) orelse {
        pstore.pics[i].state = .failed;
        return false;
    };
    if (di != 0 and !frameShareAllows(di, i, d.bm.rgba.len)) return false;
    if (!keepPixels(i, d, href)) return false;
    pstore.keepFile(i, bytes);
    logLine("webpage: background ", href[0..@min(href.len, 100)]);
    return true;
}

/// A known background the store let go, near the view again: decoded
/// again from its kept file, or fetched (a frame's as the frame).
fn reloadBackground(bg: *Background, full: bool) bool {
    const i = bg.pic orelse return false;
    if (!pstore.wanted(i)) return false;
    if (full and !pstore.pics[i].in_view) return false;
    const scratch = pictureScratch();
    const kept_file = pstore.pics[i].file;
    fetch_pending = false;
    if (bg.di != 0) force_req_doc = scripts.slotOf(bg.di);
    const fetched = if (kept_file == null) fetchPicture(scratch, bg.href, 2 << 20) else null;
    force_req_doc = null;
    const bytes = kept_file orelse (fetched orelse {
        if (fetch_pending) pics_pending = true;
        return false;
    });
    pics_progressed = true;
    const d = decodePicture(scratch, bytes, bg.href, .{ 0, 0 }) orelse return false;
    if (bg.di != 0 and !frameShareAllows(bg.di, i, d.bm.rgba.len)) return false;
    if (!keepPixels(i, d, bg.href)) return false;
    if (kept_file == null) pstore.keepFile(i, bytes);
    return true;
}

fn findBackground(url_text: []const u8, base_text: ?[]const u8) ?*Background {
    return findBackgroundIn(0, url_text, base_text);
}

/// Document `di`'s background picture for a url as its style holds it
/// (by the slices' identity: a relayout keeps them).
fn findBackgroundIn(di: u32, url_text: []const u8, base_text: ?[]const u8) ?*Background {
    const bp: usize = if (base_text) |bt| @intFromPtr(bt.ptr) else 0;
    for (page.backgrounds[0..page.n_backgrounds]) |*bg| {
        if (bg.di == di and bg.url_ptr == @intFromPtr(url_text.ptr) and bg.url_len == url_text.len and bg.base_ptr == bp) return bg;
    }
    return null;
}

fn imagesBackground(_: *anyopaque, url_text: []const u8, base_text: ?[]const u8) ?web.layout.Bitmap {
    return backgroundIn(0, url_text, base_text);
}

/// What the layout and paint get for a background of document `di`.
fn backgroundIn(di: u32, url_text: []const u8, base_text: ?[]const u8) ?web.layout.Bitmap {
    const bg = findBackgroundIn(di, url_text, base_text) orelse blk: {
        // The sheets were read again (a theme or zoom change, a frame's
        // layout): the same url is a new slice. Matched by what it
        // resolves to, and rebound so the next lookup is by identity.
        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const href = backgroundHrefIn(fba.allocator(), di, url_text, base_text) orelse return null;
        for (page.backgrounds[0..page.n_backgrounds]) |*b| if (b.di == di and std.mem.eql(u8, b.href, href)) {
            b.url_ptr = @intFromPtr(url_text.ptr);
            b.url_len = url_text.len;
            b.base_ptr = if (base_text) |bt| @intFromPtr(bt.ptr) else 0;
            break :blk b;
        };
        return null;
    };
    // A background changes no box: one the store let go paints nothing
    // until it is back.
    const i = bg.pic orelse return null;
    return pstore.pics[i].pixels;
}

fn imagesGet(_: *anyopaque, node: dom.NodeId) ?web.layout.Bitmap {
    const p = pictureOf(node) orelse return null;
    return pstore.bitmap(p.pic);
}

const images_vtable: web.layout.Images.VTable = .{ .get = imagesGet, .background = imagesBackground };

fn imagesProvider() web.layout.Images {
    return .{ .ctx = @ptrCast(&page), .vtable = &images_vtable };
}

/// A frame's pictures, as its layout and paint ask (`frameview.Host
/// .images`): the context is the frame's view, whose document decides
/// which pictures a node number means.
fn frameImagesGet(ctx: *anyopaque, node: dom.NodeId) ?web.layout.Bitmap {
    const v: *const web.frameview.View = @ptrCast(@alignCast(ctx));
    const p = pictureIn(v.di, node) orelse return null;
    return pstore.bitmap(p.pic);
}

fn frameImagesBackground(ctx: *anyopaque, url_text: []const u8, base_text: ?[]const u8) ?web.layout.Bitmap {
    const v: *const web.frameview.View = @ptrCast(@alignCast(ctx));
    return backgroundIn(v.di, url_text, base_text);
}

const frame_images_vtable: web.layout.Images.VTable = .{ .get = frameImagesGet, .background = frameImagesBackground };

/// Style, lay out and paint the parsed document for the viewport as it
/// is now, in the layout arena, reset whole first. `recollect` re-reads
/// the document's sheets too (the appearance changed, so `@media` may
/// decide differently).
fn relayout(recollect: bool) void {
    restyle(recollect, .whole);
}

/// How a restyle's new layout reaches the screen: painted whole, painted
/// where it differs from the layout before (`web.damage`), or not yet —
/// a layout a script's read forced is for the script, and the paint
/// waits for the task's end (`paint_owed`).
const Show = enum { whole, damage, later };

/// A forced layout was not painted: the task's end paints.
var paint_owed = false;

/// A restyle whose cause changed no document content — the element
/// under the pointer or pressed changed, so `:hover` or `:active` may
/// match differently — painted only where the boxes' places or their
/// painted styles changed (`web.damage`): a press on Wikipedia's
/// portal button repainted the 1920x902 viewport twice, for a
/// button's background (2026-12-15).
fn restyleState(kind: web.invalidate.Change.Kind, now: ?dom.NodeId, was: ?dom.NodeId) void {
    noteCause("the element under the pointer or pressed changed (:hover, :active)");
    noteScrollCause(cause());
    // The elements whose state changed and what their state's rules
    // reach (`web.invalidate`): a hover moving from one feed item to the
    // next restyled the whole page (2026-12-17).
    const one = [_]web.invalidate.Change{.{ .kind = kind, .node = now orelse 0, .child = was orelse 0 }};
    restyleFor(false, .damage, .{ .changes = &one });
}

/// The changes an incremental restyle is for, with what the scripts
/// changed and the host has not taken yet (their records join, so the
/// styles never fall behind the document).
var merged_changes: [script.max_invals + 8]web.invalidate.Change = undefined;
fn withScriptChanges(own: ?[]const web.invalidate.Change) ?[]const web.invalidate.Change {
    const mine = own orelse return null;
    if (!scripts_up or !scripts.dirty) return mine;
    if (mine.len > merged_changes.len) return null;
    // Copied first: `mine` may be the scripts' last taken list, which
    // taking theirs writes over.
    std.mem.copyForwards(web.invalidate.Change, merged_changes[0..mine.len], mine);
    _ = scriptsDirty();
    const theirs = scripts.takenChanges() orelse return null;
    if (mine.len + theirs.len > merged_changes.len) return null;
    @memcpy(merged_changes[mine.len..][0..theirs.len], theirs);
    return merged_changes[0 .. mine.len + theirs.len];
}

fn restyle(recollect: bool, show_in: Show) void {
    restyleFor(recollect, show_in, null);
}

/// What an incremental restyle is for: the changes since the styles on
/// the screen (null: too many to list, restyle everything), and whether
/// the layout must be made again whatever the styles say (pictures came
/// and their boxes take their sizes).
const Inc = struct { changes: ?[]const web.invalidate.Change, layout: bool = false };

/// The cascade the base styles were made with (its rules bucketed),
/// what its selectors depend on, and the list of sheets it was built
/// from (the sheet cache's generation then): an incremental restyle
/// uses them while the list stands and builds them again (in `overlay`)
/// when it changes. In the layout arena with the base styles after a
/// whole restyle; gone with it.
var cascade: ?*web.style.Cascade = null;
var deps: web.invalidate.Deps = .{};
var cascade_gen: u32 = 0;
var sheet_list: web.invalidate.SheetList = .{};
/// What the restyles since the last whole one made: their styles, a new
/// cascade when the sheets changed. Over the document heap; freed when
/// the layout arena is reset (a whole restyle), and a whole restyle is
/// made instead once it holds `overlay_max`.
var overlay: ?mosslib.bumparena.BumpArena = null;
const overlay_max = 4 << 20;
/// The viewport and zoom the base styles were made for: another means a
/// whole restyle.
var styled_env: ?web.style.Env = null;
var styled_scale: f64 = 0;

fn freeOverlay() void {
    if (overlay) |*o| o.deinit();
    overlay = null;
    for (&style_lists) |*sl| if (sl.*) |*o| {
        o.deinit();
        sl.* = null;
    };
    if (cascade_arena) |*c| c.deinit();
    cascade_arena = null;
}

/// The incremental restyles' per-node lists (a style pointer a node, the
/// generated boxes' map), made whole each restyle: the current base
/// styles' and the restyle before's (the styles the layout on the screen
/// was made with share its map until this restyle's layout stands). Apart
/// from the overlay, which they filled at 8 bytes a node a restyle: a
/// streamed page of 60,000 nodes restyled whole every thirteenth chunk
/// for "the restyles' memory is full" (2026-12-20).
var style_lists: [2]?mosslib.bumparena.BumpArena = .{ null, null };

/// Restyles that found the overlay full and made it again whole (the
/// layout still made from the one before).
var restyle_compactions: u64 = 0;

/// The cascade an incremental restyle made for a new list of sheets, and
/// what goes with it (`deps`, `sheet_list`): replaced by the next one,
/// freed with the overlay.
var cascade_arena: ?mosslib.bumparena.BumpArena = null;

/// The last restyle, for the log: how many elements it cascaded of how
/// many, how many boxes it laid out (0: the layout was kept, its boxes
/// given their new styles), and the broadest fallback it took.
var last_restyle: struct { cascaded: usize = 0, total: usize = 0, boxes: usize = 0, of: usize = 0, copied: usize = 0, kept: bool = false, whole: bool = true, why: []const u8 = "" } = .{};

fn restyleFor(recollect: bool, show_in: Show, inc: ?Inc) void {
    const doc = page.doc orelse return;
    // A change that paints where no box says so: whole.
    const show: Show = if (show_in == .damage and dirty_unseen) .whole else show_in;
    // What is on the screen, for the damage paint: the layout now — or,
    // when a script's reads laid the page out since it was painted, the
    // one painted, kept when the first of those layouts was made
    // (`owed_snap`).
    var snap: ?web.damage.Snapshot = null;
    switch (show) {
        .damage => snap = if (paint_owed) takeOwed() else takeSnapshot(),
        .later => if (!paint_owed and owed_snap == null) {
            owed_snap = takeSnapshot();
        },
        .whole => {},
    }
    // What the cascade gave the elements with transitions, before the
    // arena goes.
    if (page.base_styles) |old| anim.snapshot(doc, old);
    // What the scripts changed and the host has not taken joins the
    // changes (and their sheets are read).
    const scripts_pending = inc != null and scripts_up and scripts.dirty;
    const changes_in: ?[]const web.invalidate.Change = if (inc) |i| withScriptChanges(i.changes) else null;
    if (recollect or scripts_pending) {
        const t_sheets = usys.cycles();
        page.sheets = collectSheets(doc);
        page.interactive = web.style.sheetsInteractive(page.sheets);
        costs.sheets_us += usSince(t_sheets);
    }
    web.style.px_scale = zoomScale();
    last_restyle.why = if (inc == null) "the page as a whole (a load, a resize, a zoom)" else if (changes_in == null) "too many changes to list" else "nothing to restyle from";
    if (inc) |i| if (restyleIncremental(doc, .{ .changes = changes_in, .layout = i.layout }, show, snap)) {
        if (web_check) checkAgainstFresh(doc);
        countRestyle();
        return;
    };
    const a = layoutArena();
    resetLayout();
    page.layout = null;
    page.styles = null;
    const t_layout = usys.nowMs();
    const t_style = usys.cycles();
    // The cascade for the restyles that follow: built here, with the
    // base styles, and kept with them.
    const cas = a.create(web.style.Cascade) catch outOfMemory();
    cas.* = web.style.Cascade.of(a, page.sheets) catch outOfMemory();
    cascade = cas;
    deps = web.invalidate.Deps.build(a, page.sheets) catch outOfMemory();
    if (sheets_kept) |*sk| {
        cascade_gen = sk.gen;
        sheet_list = web.invalidate.SheetList.of(a, page.sheets, sk.serials) catch outOfMemory();
    }
    styled_env = env();
    styled_scale = web.style.px_scale;
    const base = a.create(web.style.Styles) catch outOfMemory();
    base.* = web.style.computeWith(a, doc, cas, env()) catch outOfMemory();
    // Transitions start from the change; animations from their names;
    // then this frame's values go into a copy the layout reads.
    const now_ms: f64 = @floatFromInt(usys.nowMs());
    anim.onRestyle(a, doc, page.sheets, base, now_ms);
    page.base_styles = base;
    // Everything above stays for the animation frames that follow
    // (`animFrame`): the cascade's styles and what a retargeted
    // transition started from.
    style_mark = reg_hi;
    const styles = animated(base, now_ms);
    costs.style_us += usSince(t_style);
    last_restyle = .{ .whole = true, .why = last_restyle.why, .total = doc.nodes.len, .cascaded = doc.nodes.len };
    layoutAndShow(styles, snap, show == .later);
    countLayout();
    countRestyle();
    last_layout_ms = usys.nowMs() - t_layout -| last_paint_ms;
    // A transition or animation a restyle started wants its frames.
    if (anim.running()) scheduleWake();
}

/// `-Dweb-check`: every incremental restyle's styles and the layout it
/// kept or made, against a cascade and a layout from scratch, in the
/// layout arena below what is there (given back after); the first node
/// or box that differs is logged with both values.
const web_check = @import("webopts").check;
var check_stats: struct { compared: u64 = 0, mismatched: u64 = 0, skipped: u64 = 0, next_ms: u64 = 0 } = .{};

/// A check costs a cascade and a layout from scratch — 600 ms a time
/// under TCG on the browser drill's loaded page — so a page that changes
/// faster than that (a card every 300 ms, a timer task every 250) fell
/// behind for good and never finished loading under `-Dweb-check`
/// (2026-12-19). A check is skipped (and counted) until three times what
/// the last one took has passed: the checks take at most a quarter of
/// the page's time, every change on a quiet page is still checked, and a
/// busy page is checked at intervals.
fn checkAgainstFresh(doc: *dom.Document) void {
    const now = usys.nowMs();
    if (now < check_stats.next_ms) {
        check_stats.skipped += 1;
        return;
    }
    defer check_stats.next_ms = usys.nowMs() + 3 * (usys.nowMs() -| now);
    checkNow(doc);
}

fn checkNow(doc: *dom.Document) void {
    const base = page.base_styles orelse return;
    const l = page.layout orelse return;
    if (anim.running()) return; // the layout's values are not the cascade's
    const mark = reg_hi;
    defer setHi(mark);
    const a = layoutArena();
    const from_scratch = a.create(web.style.Styles) catch return;
    from_scratch.* = web.style.compute(a, doc, page.sheets, env()) catch return;
    check_stats.compared += 1;
    var line: [400]u8 = undefined;
    var w = doc.flatWalk(dom.document_id);
    while (w.next()) |id| {
        if (id == dom.document_id) continue;
        if (!web.style.computedEql(base.get(id), from_scratch.get(id))) {
            check_stats.mismatched += 1;
            var nb: [100]u8 = undefined;
            _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: INCREMENTAL MISMATCH: the style of {s}: display {s} against {s}", .{ script.describeNode(doc, id, &nb), @tagName(base.get(id).display), @tagName(from_scratch.get(id).display) }) catch "webpage: INCREMENTAL MISMATCH");
            return;
        }
    }
    const lb = web.layout.layoutDocumentWith(a, doc, from_scratch, page_fonts.fonts(), imagesProvider(), @floatFromInt(vw), @floatFromInt(vh)) catch return;
    var fb: [300]u8 = undefined;
    if (web.layout.firstDifference(l, lb, &fb)) |d| {
        check_stats.mismatched += 1;
        _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: INCREMENTAL MISMATCH: {s}", .{d}) catch "webpage: INCREMENTAL MISMATCH");
    }
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: restyle check: {d} compared with a cascade and layout from scratch, {d} mismatched, {d} skipped while the last one's time ran", .{ check_stats.compared, check_stats.mismatched, check_stats.skipped }) catch "webpage: restyle check");
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: restyle check: {d} layouts made from the one before ({d} laid out whole for want of room, {d} out of memory partway); {d} restyles made the overlay again", .{ inc_layout.made, inc_layout.no_room, inc_layout.oom, restyle_compactions }) catch "webpage: restyle check");
}

/// A restyle of what `inc` changed (`web.invalidate`, `style.restyle`)
/// from the base styles on the screen, its styles in `overlay`; the
/// layout made again only when a change can move a box, else kept with
/// its boxes given their new styles. False when it cannot be made that
/// way (nothing to start from, the environment changed, the overlay is
/// full, a change asks for everything): the caller restyles whole. The
/// snapshot is consumed when true.
fn restyleIncremental(doc: *dom.Document, inc: Inc, show: Show, snap_in: ?web.damage.Snapshot) bool {
    var snap = snap_in;
    const old = page.base_styles orelse return false;
    const old_styles = page.styles orelse return false;
    const l = page.layout orelse return false;
    if (cascade == null or style_mark == 0) return false;
    if (styled_env == null or !std.meta.eql(styled_env.?, env()) or styled_scale != web.style.px_scale) return false;
    // What the restyles keep grows with each: the bound grows with the
    // document (a fixed 4 MB held two restyles of a 75,000-node page).
    // Past it the styles are made again whole into a fresh overlay and the
    // layout is still made from the one before (`compacting`): until
    // 2026-12-20 a full overlay was a whole restyle and a layout from
    // scratch, every thirteenth chunk of a streamed page.
    const overlay_full = if (overlay) |o| o.queryCapacity() > @max(overlay_max, doc.nodes.len * 96) else false;
    if (overlay == null) overlay = mosslib.bumparena.BumpArena.init(layOwned(.restyles));
    // The pass's own scratch, given back when it is done.
    var pass = mosslib.bumparena.BumpArena.init(layOwned(.restyles));
    defer pass.deinit();
    const t_layout = usys.nowMs();
    const t_style = usys.cycles();
    const marks = pass.allocator().alloc(u8, doc.nodes.len) catch outOfMemory();
    @memset(marks, 0);
    // A new list of sheets: what it can restyle, by its own rules. The
    // cascade made for it replaces the last one made here, whose memory
    // goes once this restyle is done (each chunk of a streamed page
    // brings a sheet: a cascade each in the restyles' memory filled it).
    var diff: ?web.invalidate.SheetDiff = null;
    const sk = &sheets_kept.?;
    var retired: ?mosslib.bumparena.BumpArena = null;
    defer if (retired) |*r| r.deinit();
    if (cascade_gen != sk.gen) {
        diff = .{ .old = sheet_list, .new = page.sheets, .new_serials = sk.serials, .appeared = sk.appeared.items, .roots = key_roots };
        retired = cascade_arena;
        cascade_arena = mosslib.bumparena.BumpArena.init(layOwned(.restyles));
        const ca = cascade_arena.?.allocator();
        const cas = ca.create(web.style.Cascade) catch outOfMemory();
        cas.* = web.style.Cascade.of(ca, page.sheets) catch outOfMemory();
        cascade = cas;
        deps = web.invalidate.Deps.build(ca, page.sheets) catch outOfMemory();
        cascade_gen = sk.gen;
        sheet_list = web.invalidate.SheetList.of(ca, page.sheets, sk.serials) catch outOfMemory();
    }
    const plan = web.invalidate.mark(&deps, doc, old, inc.changes, diff, marks);
    // A change that asks for everything (a sheet that left, one with
    // faces or keyframes, more changes than the log holds) is a whole
    // cascade, made the same way: into a fresh overlay, the layout from
    // the one before. Until 2026-12-20 it was a whole restyle in the
    // stack, which drops the layout before with the styles it was made
    // from, and so a layout from scratch (the board's post page: 24 in
    // one script's span). The faces a sheet names are loaded with the
    // page, not here, so no measurement changes under equal styles.
    const compacting = overlay_full or plan.full;
    // The old overlay stays until the layout made from the one before
    // stands (its boxes point into it), then goes.
    var old_overlay: ?mosslib.bumparena.BumpArena = null;
    defer if (old_overlay) |*o| o.deinit();
    if (compacting) {
        old_overlay = overlay;
        overlay = mosslib.bumparena.BumpArena.init(layOwned(.restyles));
    }
    const oa = overlay.?.allocator();
    var changed: std.ArrayList(dom.NodeId) = .empty;
    var rs: web.style.RestyleStats = .{};
    const base = oa.create(web.style.Styles) catch outOfMemory();
    if (compacting) {
        // Every style made again (equal by value where nothing changed, so
        // the layout copies what it can); `changed` is not needed: the
        // layout is made again, every box taking a style from here.
        base.* = web.style.computeWith(oa, doc, cascade.?, env()) catch {
            overlay.?.deinit();
            overlay = old_overlay;
            old_overlay = null;
            last_restyle.why = if (plan.full) plan.why else "the restyles' memory is full";
            costs.style_us += usSince(t_style);
            return false;
        };
        rs = .{ .cascaded = doc.nodes.len, .total = doc.nodes.len };
        if (overlay_full and !plan.full) {
            restyle_compactions += 1;
            var line: [200]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: the restyles' memory was full ({d} KB): the styles made again whole ({d} KB), the layout still made from the one before; {d} times so far", .{ old_overlay.?.queryCapacity() / 1024, overlay.?.queryCapacity() / 1024, restyle_compactions }) catch "webpage: the restyles' memory made again");
        }
    } else {
        // The per-node lists (`style_lists`): the ones of two restyles
        // back go now; this one's are made apart from the overlay.
        if (style_lists[1]) |*o| o.deinit();
        style_lists[1] = null;
        var lists = mosslib.bumparena.BumpArena.init(layOwned(.restyles));
        base.* = web.style.restyleInto(oa, lists.allocator(), pass.allocator(), doc, cascade.?, env(), old, marks, &changed, &rs) catch outOfMemory();
        if (lists.queryCapacity() == 0) lists.deinit() else {
            style_lists[1] = style_lists[0];
            style_lists[0] = lists;
        }
    }
    const now_ms: f64 = @floatFromInt(usys.nowMs());
    const was_running = anim.running();
    anim.onRestyle(oa, doc, page.sheets, base, now_ms);
    page.base_styles = base;
    last_restyle = .{ .whole = plan.full, .cascaded = rs.cascaded, .total = rs.total, .why = if (plan.full) plan.why else if (compacting) "the restyles' memory made again" else if (plan.top_why.len > 0) plan.top_why else plan.why };
    // The layout stands unless a change can move a box (or something
    // animates: its values are not the cascade's), or the overlay was made
    // again (every box takes its new style).
    const moves = compacting or inc.layout or plan.layout or plan.laysOut(base) or was_running or anim.running() or
        web.invalidate.layoutChange(doc, old, base, changed.items) != null;
    if (!moves) {
        const styles = animated(base, now_ms);
        const kept = if (changed.items.len == 0) blk: {
            l.styles = styles;
            break :blk true;
        } else web.layout.restyleBoxes(l, old_styles, styles) catch outOfMemory();
        costs.style_us += usSince(t_style);
        if (kept) {
            last_restyle.kept = true;
            last_restyle.boxes = 0;
            page.layout = l;
            page.pins = web.scroll.Pins.collect(layoutArena(), l) catch outOfMemory();
            applyContainerScrolls();
            syncFrames();
            if (page.find_len > 0) collectMatches();
            costs.relayouts += 1;
            // The boxes are where they were: the observers' places stand.
            kept_layouts += 1;
            if (show == .later) {
                paint_owed = true;
                if (owed_snap != null and owed_scroll_y == null) owed_scroll_y = page.scroll_y;
                if (snap) |s| s.deinit(layOwned(.snapshot));
                return true;
            }
            paint_owed = false;
            const t_paint = usys.cycles();
            defer costs.paint_us += usSince(t_paint);
            if (snap) |sn| {
                snap = null;
                if (showDamage(l, sn)) return true;
            }
            paintAll();
            return true;
        }
    } else costs.style_us += usSince(t_style);
    // Laid out again over the base styles, from the layout on the screen
    // where it can be (`relayoutFrom`); else what lay below them (the old
    // layout, its animated styles) goes and it is laid out whole.
    dropKeptSnapshot();
    if (!relayoutFrom(base, now_ms, snap, show == .later)) {
        freeLayoutArenas();
        setHi(style_mark);
        web.layout.in_progress = null;
        page.layout = null;
        page.pins = .{};
        page.styles = null;
        const t2 = usys.cycles();
        const styles = animated(base, now_ms);
        costs.style_us += usSince(t2);
        layoutAndShow(styles, snap, show == .later);
    }
    countLayout();
    last_layout_ms = usys.nowMs() - t_layout -| last_paint_ms;
    if (anim.running()) scheduleWake();
    return true;
}

/// The layout just made, in the restyle's account: the boxes it laid
/// out (those it copied from the layout before are not), of how many,
/// and its widest fallback.
fn countLayout() void {
    const nl = page.layout orelse return;
    last_restyle.boxes = nl.boxes.len - nl.inc.reused_boxes;
    last_restyle.of = nl.boxes.len;
    last_restyle.copied = nl.inc.reused;
    if (nl.inc.widest > widest_fallback.boxes) widest_fallback = .{ .boxes = nl.inc.widest, .why = nl.inc.widest_why };
}

/// The widest subtree laid out again though it was as before, since the
/// last script element's line (`scriptRan`).
var widest_fallback: struct { boxes: u32 = 0, why: web.layout.Fallback = .none } = .{};

/// Lay out again from the layout on the screen (`layout.layoutDocumentFrom`)
/// in the arena it does not live in (`lay_arenas`), and show it. With no
/// room for a second layout beside it, the layout on the screen goes
/// first and this one is made from scratch in the layout heap, whose
/// holes an arena's chunks fill (the stack, where a layout from scratch
/// went before, ends at the heap's top: a heap whose top a snapshot held
/// high left the stack 22 MB and the streamed page died there,
/// 2026-12-20). False when it cannot be done — no layout, out of memory
/// partway — (the caller lays out whole in the stack). The layout before
/// and what lay with it in the stack under `style_mark` go once the new
/// one stands.
fn relayoutFrom(base: *const web.style.Styles, now_ms: f64, snap: ?web.damage.Snapshot, later: bool) bool {
    var prev: ?*web.layout.Layout = page.layout orelse return false;
    const doc = page.doc orelse return false;
    // Room for a second layout the size of the first, and its scratch:
    // above the layout heap's top, and in the holes below it that hold
    // whole chunks of the arena (a layout freed under a snapshot made
    // after it left its room below the top, uncounted until 2026-12-20).
    const piece = mosslib.bumparena.BumpArena.default_chunk + 64;
    var room = (reg_hi - lay_heap.top) + lay_heap.freeInPieces(piece);
    // The new layout is about the old one's size (an eighth more, and its
    // scratch); a kept or owed damage snapshot is a cache of what is on
    // the screen (a paint by damage instead of whole), worth less than a
    // layout made from the one before: they go first when that makes the
    // room (each a sixth of a layout's bytes, 2026-12-20).
    const need = layout_bytes + layout_bytes / 8 + (4 << 20);
    // And when the heap's holes cannot hold the new layout, so that it
    // would reach past the heap's top into pages never touched: a page
    // keeps every page it touched, and on the drill's 512 MB machine the
    // streamed page's layouts and a snapshot beside them reached the
    // whole region and left the next page no frame (2026-12-20).
    const holes = lay_heap.freeInPieces(piece);
    if ((room < need and room + snapshotsBytes() >= need) or (holes < need and layout_bytes >= 8 << 20)) {
        dropKeptSnapshot();
        dropOwed();
        room = (reg_hi - lay_heap.top) + lay_heap.freeInPieces(piece);
    }
    if (room < need) {
        inc_layout.no_room += 1;
        // Said at most every ten seconds: the board could not tell this
        // from a change that asks for everything. And what holds the
        // region: the stack (the whole cascade's styles, a layout made
        // whole), the heap's blocks (the incremental layouts, the
        // restyles' memory, the damage snapshots).
        const now = usys.nowMs();
        if (now -| no_room_said_ms >= 10_000) {
            no_room_said_ms = now;
            var line: [300]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: laid out whole: no room for a second layout ({d} KB a layout, {d} KB free; the stack {d} KB, the layout heap's blocks {d} KB: layouts {d}, restyles {d}, snapshots {d}; {d} times so far)", .{ layout_bytes / 1024, room / 1024, (layout_region.len - reg_hi) / 1024, lay_heap.live / 1024, arenasBytes() / 1024, restylesBytes() / 1024, snapshotsBytes() / 1024, inc_layout.no_room }) catch "webpage: laid out whole: no room");
        }
        dropLayout();
        prev = null;
    }
    const idx: u1 = if (lay_cur) |c| c ^ 1 else 0;
    lay_arenas[idx] = mosslib.bumparena.BumpArena.init(layOwned(if (idx == 0) .layout_a else .layout_b));
    const ar = &lay_arenas[idx].?;
    const a = ar.allocator();
    const t_layout = usys.cycles();
    const Built = struct { styles: *web.style.Styles, l: *web.layout.Layout, pins: web.scroll.Pins };
    const built: ?Built = blk: {
        const styles = a.create(web.style.Styles) catch break :blk null;
        styles.* = base.dupe(a) catch break :blk null;
        _ = anim.apply(a, doc, page.sheets, styles, env(), now_ms) catch break :blk null;
        const l = web.layout.layoutDocumentFrom(a, doc, styles, page_fonts.fonts(), imagesProvider(), @floatFromInt(vw), @floatFromInt(vh), prev) catch break :blk null;
        const pins = web.scroll.Pins.collect(a, l) catch break :blk null;
        break :blk .{ .styles = styles, .l = l, .pins = pins };
    };
    const b = built orelse {
        web.layout.in_progress = null;
        ar.deinit();
        lay_arenas[idx] = null;
        if (prev != null) inc_layout.oom += 1;
        return false;
    };
    // The new one stands: the old one goes, and the stack's leavings.
    if (lay_cur) |c| if (lay_arenas[c]) |*old| {
        old.deinit();
        lay_arenas[c] = null;
    };
    setHi(style_mark);
    lay_cur = idx;
    page.styles = b.styles;
    layout_bytes = ar.queryCapacity();
    if (prev != null) inc_layout.made += 1;
    showLayout(b.l, b.pins, snap, later, t_layout);
    return true;
}

/// The layout on the screen and what was made with it go (the layout
/// arenas, the stack below the cascade's mark): a layout from scratch
/// follows.
fn dropLayout() void {
    freeLayoutArenas();
    setHi(style_mark);
    web.layout.in_progress = null;
    page.layout = null;
    page.pins = .{};
    page.styles = null;
}

/// A layout from scratch in the layout heap (a layout arena): false when
/// the heap has no room for it (nothing is kept then).
fn layoutInHeap(styles: *const web.style.Styles, snap: ?web.damage.Snapshot, later: bool, t_layout: u64) bool {
    const doc = page.doc.?;
    freeLayoutArenas();
    lay_arenas[0] = mosslib.bumparena.BumpArena.init(layOwned(.layout_a));
    const ar = &lay_arenas[0].?;
    const a = ar.allocator();
    const made: ?struct { l: *web.layout.Layout, pins: web.scroll.Pins } = blk: {
        const l = web.layout.layoutDocumentWith(a, doc, styles, page_fonts.fonts(), imagesProvider(), @floatFromInt(vw), @floatFromInt(vh)) catch break :blk null;
        const pins = web.scroll.Pins.collect(a, l) catch break :blk null;
        break :blk .{ .l = l, .pins = pins };
    };
    const m = made orelse {
        web.layout.in_progress = null;
        ar.deinit();
        lay_arenas[0] = null;
        return false;
    };
    lay_cur = 0;
    layout_bytes = ar.queryCapacity();
    showLayout(m.l, m.pins, snap, later, t_layout);
    return true;
}
/// Where the layout arena stood once the last restyle's cascade was
/// done: an animation frame starts over from there. 0: no restyle yet.
var style_mark: usize = 0;

/// This moment's animated values over the cascade's, in a copy the
/// layout reads.
fn animated(base: *const web.style.Styles, now_ms: f64) *web.style.Styles {
    const a = layoutArena();
    const styles = a.create(web.style.Styles) catch outOfMemory();
    styles.* = base.dupe(a) catch outOfMemory();
    _ = anim.apply(a, page.doc.?, page.sheets, styles, env(), now_ms) catch outOfMemory();
    page.styles = styles;
    return styles;
}

/// The layout as it is, for `web.damage.between` once it is laid out
/// again; in the document heap, which frees.
fn takeSnapshot() ?web.damage.Snapshot {
    if (kept_snap) |k| {
        kept_snap = null;
        return k;
    }
    const l = page.layout orelse return null;
    if (!has_pixels) return null;
    return web.damage.snapshot(layOwned(.snapshot), l, page.pins.ink) catch null;
}

/// The last damage paint's comparison left the layout on the screen in
/// a snapshot: the next frame starts from it instead of hashing every
/// box's style again. In the document heap; gone with any other layout.
var kept_snap: ?web.damage.Snapshot = null;

fn dropKeptSnapshot() void {
    if (kept_snap) |k| k.deinit(layOwned(.snapshot));
    kept_snap = null;
}

/// The layout on the screen when a script's read first laid the page
/// out without painting it (`paint_owed`): the task's end compares the
/// layout it ends with against this, so a script that reads layout, then
/// changes a class, paints the class's box and not the viewport. In the
/// document heap.
var owed_snap: ?web.damage.Snapshot = null;

fn takeOwed() ?web.damage.Snapshot {
    const s = owed_snap;
    owed_snap = null;
    return s;
}

fn dropOwed() void {
    if (owed_snap) |s| s.deinit(layOwned(.snapshot));
    owed_snap = null;
}

/// The paint a script's forced layouts put off, at the task's end:
/// where the layout differs from the one on the screen, when that can
/// be said, else whole.
fn paintOwed() void {
    const was_y = owed_scroll_y;
    owed_scroll_y = null;
    const l = page.layout orelse return paintAll();
    const sn = takeOwed() orelse return paintAll();
    if (dirty_unseen or (was_y != null and was_y.? != page.scroll_y)) {
        sn.deinit(layOwned(.snapshot));
        return paintAll();
    }
    if (!showDamage(l, sn)) paintAll();
}

/// Where the page was scrolled when the owed paint's first layout was
/// made: a layout that moved it (a shorter page) is painted whole.
var owed_scroll_y: ?f64 = null;

/// The nodes whose pictures arrived since the layout on the screen was
/// painted: a picture paints without any box changing (the damage
/// comparison cannot see it), so their boxes are painted too.
var damage_nodes: [16]dom.NodeId = undefined;
var n_damage_nodes: usize = 0;

/// Paint `l` where it differs from the layout `sn` describes (on the
/// screen as it is), and where `damage_nodes` are: false when that
/// cannot be said (the caller paints whole). `sn` is kept for the next
/// comparison or freed.
fn showDamage(l: *web.layout.Layout, sn_in: web.damage.Snapshot) bool {
    var sn: ?web.damage.Snapshot = sn_in;
    defer if (sn) |s| s.deinit(layOwned(.snapshot));
    if (!has_pixels or dirty_unseen) return false;
    var rs: web.damage.Rects = .{};
    // What changed but inside the held pinned layers' boxes, apart: what
    // is under those layers (painted without them) changed only there.
    var under: web.damage.Rects = .{};
    var hb: [web.scroll.max_layers]web.layout.BoxId = undefined;
    const held_boxes = if (held_ok) web.scroll.heldBoxes(l, &page.pins, &held_layers, &hb) else &.{};
    _ = web.damage.between(sn.?, l, page.pins.ink, &rs, true, .{ .scroll_y = page.scroll_y, .held = held_boxes, .under = &under }) orelse return false;
    for (damage_nodes[0..n_damage_nodes]) |node| {
        const bid = boxOfNode(l, node) orelse continue;
        const b = l.get(bid);
        if (!rs.add(.{ .x0 = b.x, .y0 = b.y, .x1 = b.x + b.w, .y1 = b.y + b.h })) return false;
        _ = under.add(.{ .x0 = b.x, .y0 = b.y, .x1 = b.x + b.w, .y1 = b.y + b.h });
    }
    n_damage_nodes = 0;
    // The frames laid out or scrolled since: their boxes.
    if (frame_dmg_all) return false;
    for (frame_dmg[0..frame_dmg_n]) |r| {
        if (!rs.add(r)) return false;
        _ = under.add(r);
    }
    frame_dmg_n = 0;
    paint_owed = false;
    layerDamage(under.items[0..under.n]);
    // What changed outside the viewport is not in the tile's sides any
    // more: they stop where the first change is.
    const above_was = overdraw.above;
    const below_was = overdraw.below;
    overdraw.cut(page.scroll_y, vh, rs.items[0..rs.n]);
    const sides_cut = overdraw.above != above_was or overdraw.below != below_was;
    // The snapshot is this layout's now.
    kept_snap = sn;
    sn = null;
    const t0 = usys.nowMs();
    const frame: web.scroll.Frame = .{ .dst = paintTarget(), .src = shownBuffer(), .w = vw, .h = vh };
    web.fonts.rasterized = 0;
    const r = web.scroll.paintRects(l, frame, page.scroll_y, rs.items[0..rs.n], paintOpts()) catch outOfMemory();
    last_glyphs = web.fonts.rasterized;
    last_paint_ms = usys.nowMs() - t0;
    shown_stats.pixels += r.pixels;
    if (r.whole) shown_stats.whole += 1;
    // Nothing on the screen changed: the frame shown is right (and the
    // window hears at once if the tile's sides were cut).
    if (r.pixels == 0 and !r.whole) {
        shown_stats.unseen += 1;
        if (sides_cut) sendTile(true);
        return true;
    }
    if (r.whole) {
        overdraw.above = 0;
        overdraw.below = 0;
        over_fresh = true;
    }
    commitAll();
    return true;
}

/// Lay out with `styles` and show it: painted where it changed against
/// `snap` when there is one and it can say, else whole. The snapshot is
/// this one's to keep (for the next frame) or free.
fn layoutAndShow(styles: *const web.style.Styles, snap: ?web.damage.Snapshot, later: bool) void {
    const doc = page.doc.?;
    const a = layoutArena();
    const t_layout = usys.cycles();
    // In the layout heap first, where the layouts made from one another
    // live: the region's pages stay mapped once touched, and a layout in
    // the stack's top as well as two in the heap's bottom touched it all
    // (the drill's 512 MB machine had no frame left after the streamed
    // page, 2026-12-20). The stack is the fallback.
    if (layoutInHeap(styles, snap, later, t_layout)) return;
    const l = web.layout.layoutDocumentWith(a, doc, styles, page_fonts.fonts(), imagesProvider(), @floatFromInt(vw), @floatFromInt(vh)) catch outOfMemory();
    const pins = web.scroll.Pins.collect(a, l) catch outOfMemory();
    // In the stack under `style_mark`: what the next layout made from it
    // needs room for beside it.
    layout_bytes = style_mark -| reg_hi;
    showLayout(l, pins, snap, later, t_layout);
}

/// A layout just made, on the screen: its pins, its scrolled containers,
/// the extent, the find's matches; painted where it changed against
/// `snap` (consumed) when there is one and it can say, else whole, or
/// later (a script's forced layout).
fn showLayout(l: *web.layout.Layout, pins: web.scroll.Pins, snap_in: ?web.damage.Snapshot, later: bool, t_layout: u64) void {
    var snap = snap_in;
    defer if (snap) |sn| sn.deinit(layOwned(.snapshot));
    page.layout = l;
    page.pins = pins;
    applyContainerScrolls();
    page.extent = l.get(l.root).h;
    syncFrames();
    const max_y = @max(0, page.extent - @as(f64, @floatFromInt(vh)));
    const scroll_before = page.scroll_y;
    page.scroll_y = @min(page.scroll_y, max_y);
    frames.root_scroll = page.scroll_y;
    // The window wants the extent when it changes, not every layout.
    const extent_px: u64 = @intFromFloat(@max(0, page.extent));
    if (extent_px != extent_sent) {
        extent_sent = extent_px;
        event(.extent, extent_px, 0);
    }
    if (page.find_len > 0) collectMatches();
    sayScrolling();
    costs.layout_us += usSince(t_layout);
    costs.relayouts += 1;
    if (later) {
        paint_owed = true;
        if (owed_snap != null and owed_scroll_y == null) owed_scroll_y = scroll_before;
        return;
    }
    paint_owed = false;
    const t_paint = usys.cycles();
    defer costs.paint_us += usSince(t_paint);
    if (snap) |sn| {
        snap = null;
        if (page.scroll_y == scroll_before and showDamage(l, sn)) return;
    }
    paintAll();
}

/// The extent last told the window.
var extent_sent: u64 = std.math.maxInt(u64);

/// What the relayouts since the last read of it painted: pixels in all,
/// how many painted whole, and how many changed nothing on the screen
/// (a frame of a list growing below the viewport).
var shown_stats: struct { pixels: u64 = 0, whole: u64 = 0, unseen: u64 = 0 } = .{};

/// A frame of what animates: nothing the cascade reads changed, so its
/// styles stay (the arena back to `style_mark`) and only this moment's
/// values go over them; laid out, and painted where that changed. A
/// frame was a whole restyle, layout and paint — on the portal's
/// 9,600 px page with its list opening, the cascade was a third of it
/// and the paint another, every frame, for an edge moving below the
/// viewport (2026-12-15).
fn animFrame() void {
    const base = page.base_styles orelse return relayout(false);
    if (page.layout == null or style_mark == 0) return relayout(false);
    const t = usys.cycles();
    const before = costs;
    const shown_before = shown_stats;
    const snap_now = takeSnapshot();
    const snap = if (paint_owed) blk: {
        if (snap_now) |sn| sn.deinit(layOwned(.snapshot));
        break :blk null;
    } else snap_now;
    const now_ms: f64 = @floatFromInt(usys.nowMs());
    // From the frame before where it can be (`relayoutFrom`): what
    // animates moves, the rest is copied.
    if (!relayoutFrom(base, now_ms, snap, false)) {
        freeLayoutArenas();
        setHi(style_mark);
        web.layout.in_progress = null;
        page.layout = null;
        page.pins = .{};
        page.styles = null;
        const t_style = usys.cycles();
        const styles = animated(base, now_ms);
        costs.style_us += usSince(t_style);
        layoutAndShow(styles, snap, false);
    }
    const d = costs.since(before);
    run_stats.frames += 1;
    run_stats.style_us += d.style_us;
    run_stats.layout_us += d.layout_us;
    run_stats.paint_us += d.paint_us;
    run_stats.pixels += shown_stats.pixels - shown_before.pixels;
    run_stats.unseen += shown_stats.unseen - shown_before.unseen;
    run_stats.whole += shown_stats.whole - shown_before.whole;
    run_stats.worst_us = @max(run_stats.worst_us, usSince(t));
}

/// A run of animation frames, said in one line when nothing runs any
/// more (`sayRun`): how many, what one cost (the cascade's share, the
/// layout's, the paint's) and what they painted.
const RunStats = struct {
    began_ms: u64 = 0,
    frames: u64 = 0,
    style_us: u64 = 0,
    layout_us: u64 = 0,
    paint_us: u64 = 0,
    worst_us: u64 = 0,
    pixels: u64 = 0,
    whole: u64 = 0,
    unseen: u64 = 0,
    /// Whole restyles inside the run (a script's change, a hover).
    restyles: u64 = 0,
};
var run_stats: RunStats = .{};

fn sayRun() void {
    const st = run_stats;
    run_stats = .{};
    if (st.frames == 0) return;
    var line: [320]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: animation ran {d} ms in {d} frames at {d}x{d}: a frame {d} us (worst {d}; styles {d}, layout {d}, paint {d}), {d} px painted a frame, {d} whole, {d} showed nothing new; {d} restyles in it", .{ usys.nowMs() -| st.began_ms, st.frames, vw, vh, (st.style_us + st.layout_us + st.paint_us) / st.frames, st.worst_us, st.style_us / st.frames, st.layout_us / st.frames, st.paint_us / st.frames, st.pixels / st.frames, st.whole, st.unseen, st.restyles }) catch "webpage: animation ran");
}

/// The last relayout's layout time and the last paint's, for the log.
var last_layout_ms: u64 = 0;
var last_paint_ms: u64 = 0;

/// The host's viewport changed: let the old pixels go, take the new
/// buffer (none when hidden), and lay out for it.
fn resize(w: u64, h: u64) void {
    if (has_pixels) {
        _ = usys.shmUnmap(@intFromPtr(tileOf(px)));
        has_pixels = false;
    }
    if (has_back) {
        _ = usys.shmUnmap(@intFromPtr(tileOf(back)));
        has_back = false;
    }
    dropAtlas();
    pinned = .{};
    over = 0;
    overdraw = .{};
    front = 0;
    // Hidden (a tab not shown): no pixels, and the page keeps the size it
    // had — its layout, `innerHeight` and its observers' geometry stay
    // what they were, and nothing is laid out for a size nobody sees.
    // (It had been laid out again at 1024x768 on every hide, and again
    // at its real size on every show: two whole layouts a tab switch.)
    // A page that never had a size lays out at 1024x768 until it is shown.
    if (w == 0 or h == 0) {
        if (vw > 0 and vh > 0) return;
        vw = 1024;
        vh = 768;
        if (scripts_up) scripts.setViewport(@intCast(vw), @intCast(vh));
        relayout(false);
        return;
    }
    vw = @intCast(w);
    vh = @intCast(h);
    const p = callCap(.attach_pixels);
    switch (p.rep) {
        .pixels => |pp| if (p.cap != 0) {
            if (mapPixels(p.cap, pp)) |v| {
                px = v;
                has_pixels = true;
                vw = @intCast(pp.w);
                vh = @intCast(pp.h);
                over = @intCast(pp.over);
                overdraw = .{ .m = over };
                attachBack();
                lay_asked_rows = 0;
                lay_refused = false;
            }
        },
        else => if (p.cap != 0) {
            _ = usys.capDrop(p.cap);
        },
    }
    // The script hears the size it is laid out at (and a change owes the
    // window a `resize` at the page's next turn).
    if (scripts_up) scripts.setViewport(@intCast(vw), @intCast(vh));
    relayout(false);
}

// ------------------------------------------------------------ painting

var paint_highlights: [max_highlights + 64]web.paint.Highlight = undefined;

fn paintAll() void {
    // Whatever was owed is painted now, and the screen is the layout.
    layerDamage(null);
    if (dirty_unseen) paint_epoch +%= 1;
    paint_owed = false;
    dropOwed();
    owed_scroll_y = null;
    dirty_unseen = false;
    n_damage_nodes = 0;
    frame_dmg_n = 0;
    frame_dmg_all = false;
    const l = page.layout orelse return;
    if (!has_pixels) return;
    shown_stats.pixels += vw * vh;
    shown_stats.whole += 1;
    const t_paint = usys.nowMs();
    defer last_paint_ms = usys.nowMs() - t_paint;
    const canvas = ui.Canvas.init(paintTarget(), vw, vh);
    // White unless the page says otherwise: a page that knows nothing
    // of dark mode keeps black text, so the session's theme reaches it
    // only as `prefers-color-scheme`, never as a canvas it did not ask for.
    canvas.fillAll(0xffffff);
    web.fonts.rasterized = 0;
    web.paint.paintWith(l, &canvas, page.scroll_y, paintOpts()) catch outOfMemory();
    last_glyphs = web.fonts.rasterized;
    // The document may have changed anywhere: the tile's sides are owed.
    overdraw.above = 0;
    overdraw.below = 0;
    over_fresh = true;
    commitAll();
}

/// The element under the pointer changed: `:hover` may match
/// differently, so the document restyles when a sheet cares.
fn hoverChanged(now: ?dom.NodeId) void {
    const doc = page.doc orelse return;
    if (doc.hovered == now) return;
    const was = doc.hovered;
    doc.hovered = now;
    if (page.interactive and stateMatters(doc, was, now)) restyleState(.hover, now, was);
}

fn activeChanged(now: ?dom.NodeId) void {
    const doc = page.doc orelse return;
    if (doc.active == now) return;
    const was = doc.active;
    doc.active = now;
    if (page.interactive and stateMatters(doc, was, now)) restyleState(.active, now, was);
}

/// Whether any `:hover` or `:active` rule can match differently now the
/// state moved from `was` to `now`: the elements whose state changed
/// are those two and their ancestors (`web.style.stateMatters`). Most
/// moves across a page change no rule's match, and each was a restyle
/// and layout of the whole page (on the board, of the order of 100 ms
/// on Wikipedia's main page, 2026-12-15).
fn stateMatters(doc: *const dom.Document, was: ?dom.NodeId, now: ?dom.NodeId) bool {
    var chain: [256]dom.NodeId = undefined;
    var n: usize = 0;
    for ([_]?dom.NodeId{ was, now }) |start| {
        var q = start;
        while (q) |id| : (q = doc.flatParent(id)) {
            if (n == chain.len) return true;
            chain[n] = id;
            n += 1;
        }
    }
    return web.style.stateMatters(page.sheets, doc, chain[0..n]);
}

/// A wheel: the innermost scroll container under the pointer takes it
/// while it can move that way; else the page scrolls.
fn scrollWheel(dy: f64, shown: bool) void {
    if (frames.count() > 0) {
        const h = frameHit(page.ptr_x, page.ptr_y);
        if (h.di != 0) return frameWheel(h, dy, shown);
    }
    // A page's `wheel` listeners hear it first; one that is not passive
    // may cancel it, unless the window already showed it (an
    // asynchronous scroll: UI Events §5.1.2's wheel is cancelable only
    // while the scroll waits for it).
    if (scripts_up and scripts.wheel_listeners > 0) {
        const target = hitNode(page.ptr_x, page.ptr_y);
        const scroll_on = scripts.wheel(target, page.ptr_x, page.ptr_y, dy / zoomScale(), !shown);
        afterScript();
        if (!scroll_on) {
            _ = usys.log(glog, "webpage: a wheel listener cancelled the scroll");
            return;
        }
    }
    const t_hit = usys.cycles();
    // The hit test walks every fragment (a seventh of a step's time on
    // a long page): only when a container that can scroll is under the
    // pointer may the wheel be anyone's but the page's.
    const over_scroller = if (page.layout) |l| page.pins.scrollerAt(l, @floatFromInt(page.ptr_x), @floatFromInt(page.ptr_y), page.scroll_y) else false;
    if (over_scroller) if (hitNode(page.ptr_x, page.ptr_y)) |hit| if (pageContainerWheel(hit, dy, t_hit)) return;
    scroll_stats.hit_us += usSince(t_hit);
    scrollBy(dy);
}

/// What a frame's wheel left (`frameWheel`): the page's scroll containers
/// around the frame's element `at` first, then the page.
fn pageWheel(at: ?dom.NodeId, dy: f64) void {
    if (at) |n| if (pageContainerWheel(n, dy, usys.cycles())) return;
    scrollBy(dy);
}

/// The innermost of the page's scroll containers around `hit` that can
/// move the wheel's way takes it: true when one did.
fn pageContainerWheel(hit: dom.NodeId, dy: f64, t_hit: u64) bool {
    const l = page.layout orelse return false;
    const doc = page.doc orelse return false;
    var cur: ?dom.NodeId = hit;
    while (cur) |n| : (cur = doc.flatParent(n)) {
        const bid = boxOfNode(l, n) orelse continue;
        const b = l.get(bid);
        if (!web.layout.isScrollContainer(b)) continue;
        const max = web.layout.scrollMax(l, bid);
        if (max <= 0) continue;
        const top = containerScroll(n);
        // A snapping container steps to its next snap position the
        // way the wheel went (CSS Scroll Snap 1 §6).
        const want = @floor(@min(max, @max(0, web.layout.snapScroll(l, bid, 1, top, top + dy, dy))));
        if (want == top) continue; // at its end: the wheel goes on up
        scroll_stats.hit_us += usSince(t_hit);
        setContainerScroll(n, want);
        // Its `scroll` event at the page's next turn.
        if (scripts_up) scripts.elementScrolled(n);
        applyContainerScrolls();
        paintAll();
        return true;
    }
    return false;
}

/// The box of an element (its principal one), if laid out.
fn boxOfNode(l: *const web.layout.Layout, node: dom.NodeId) ?web.layout.BoxId {
    var bi: usize = 0;
    while (bi < l.boxes.len) {
        const run = l.boxes.slice(bi);
        const base = bi;
        bi += run.len;
        for (run, 0..) |*b, k| if (b.node == node and b.kind != .text and b.kind != .inline_box and b.laid_out) return @intCast(base + k);
    }
    return null;
}

fn containerScroll(node: dom.NodeId) f64 {
    for (page.scrolls[0..page.n_scrolls]) |s| if (s.node == node) return s.top;
    return 0;
}

fn containerScrollX(node: dom.NodeId) f64 {
    for (page.scrolls[0..page.n_scrolls]) |s| if (s.node == node) return s.left;
    return 0;
}

fn setContainerScroll(node: dom.NodeId, top: f64) void {
    const s = containerEntry(node) orelse return;
    s.top = top;
}

fn setContainerScrollX(node: dom.NodeId, left: f64) void {
    const s = containerEntry(node) orelse return;
    s.left = left;
}

fn containerEntry(node: dom.NodeId) ?*ContainerScroll {
    for (page.scrolls[0..page.n_scrolls]) |*s| if (s.node == node) return s;
    if (page.n_scrolls == max_scrolls) return null;
    page.scrolls[page.n_scrolls] = .{ .node = node, .top = 0 };
    page.n_scrolls += 1;
    return &page.scrolls[page.n_scrolls - 1];
}

/// Set every kept container offset on its box, clamped to what the
/// layout of the moment allows.
fn applyContainerScrolls() void {
    const l = page.layout orelse return;
    observers_owed = true;
    l.has_scrolled = false;
    for (page.scrolls[0..page.n_scrolls]) |*s| {
        const bid = boxOfNode(l, s.node) orelse continue;
        const max = web.layout.scrollMax(l, bid);
        s.top = @min(s.top, max);
        s.left = @min(s.left, web.layout.scrollMaxX(l, bid));
        l.box(bid).scroll_top = s.top;
        l.box(bid).scroll_left = s.left;
        if (s.top > 0 or s.left > 0) l.has_scrolled = true;
    }
}

/// A script's `element.scrollTop`: read, or set and repaint — on any
/// scroll container, `overflow: hidden` included (CSS Overflow 3 §3),
/// snapped to its snap positions (CSS Scroll Snap 1 §5.2: a
/// programmatic scroll is snapped as a user's is).
fn scriptElementScroll(_: *anyopaque, id: dom.NodeId, set: ?f64) f64 {
    if (scripts.cur != 0) return frameElementScroll(scripts.cur, id, 1, set);
    if (set) |v| {
        const l = page.layout orelse return 0;
        const bid = boxOfNode(l, id) orelse return 0;
        if (!web.layout.scrollsOn(l.get(bid), 1, false)) return 0;
        const from = containerScroll(id);
        const want = @floor(@min(web.layout.scrollMax(l, bid), @max(0, web.layout.snapScroll(l, bid, 1, from, v, 0))));
        if (want != from) {
            setContainerScroll(id, want);
            applyContainerScrolls();
            paintAll();
        }
    }
    return containerScroll(id);
}

/// `element.scrollLeft`: the same across.
fn scriptElementScrollX(_: *anyopaque, id: dom.NodeId, set: ?f64) f64 {
    if (scripts.cur != 0) return frameElementScroll(scripts.cur, id, 0, set);
    if (set) |v| {
        const l = page.layout orelse return 0;
        const bid = boxOfNode(l, id) orelse return 0;
        if (!web.layout.scrollsOn(l.get(bid), 0, false)) return 0;
        const from = containerScrollX(id);
        const want = @floor(@min(web.layout.scrollMaxX(l, bid), @max(0, web.layout.snapScroll(l, bid, 0, from, v, 0))));
        if (want != from) {
            setContainerScrollX(id, want);
            applyContainerScrolls();
            paintAll();
        }
    }
    return containerScrollX(id);
}

/// `scrollWidth` and `scrollHeight` of a scroll container: its padding
/// box and what overflows it.
fn scriptScrollSize(_: *anyopaque, id: dom.NodeId) ?[2]f64 {
    if (scriptsDirty()) forcedRelayout();
    const l = if (scripts.cur != 0) blk: {
        frameLayoutNow(scripts.cur);
        const v = frames.ofDoc(scripts.cur) orelse return null;
        break :blk v.l orelse return null;
    } else page.layout orelse return null;
    const bid = boxOfNode(l, id) orelse return null;
    const b = l.get(bid);
    if (!web.layout.clipsOverflow(b)) return null;
    const s = zoomScale();
    return .{ web.layout.scrollExtentX(l, bid) / s, web.layout.scrollExtent(l, bid) / s };
}

/// A frame's script reads or sets a scroll container's `scrollTop`
/// (`axis` 1) or `scrollLeft` (0), CSS pixels: the frame's own layout
/// (laid out first when its document changed), snapped as the page's
/// are; a change is its box's damage and its `scroll` event.
fn frameElementScroll(di: u32, id: dom.NodeId, axis: u1, set: ?f64) f64 {
    frameLayoutNow(di);
    const v = frames.ofDoc(di) orelse return 0;
    const s = zoomScale();
    if (set) |want_css| {
        const l = v.l orelse return 0;
        const bid = boxOfNode(l, id) orelse return 0;
        if (!web.layout.scrollsOn(l.get(bid), axis, false)) return 0;
        const from = v.containerScroll(id)[1 - @as(usize, axis)];
        const want = web.layout.snapScroll(l, bid, axis, from, want_css * s, 0);
        if (frames.setContainer(&scripts, v, id, axis, want)) {
            takeFrameDamage();
            paintFrameDamage();
        }
    }
    return v.containerScroll(id)[1 - @as(usize, axis)] / s;
}

/// What a paint gets: the highlights, the focus, and the pictures'
/// scratch as the layers' memory (pictures are fetched between paints,
/// never during one, so the scratch is free then).
fn paintOpts() web.paint.Options {
    return paintOptsWith(false);
}

/// `keep`: a scroll step, which may composite from the filtered surfaces
/// the paint before kept; any other paint may follow a change to what
/// they show, and lets them go.
fn paintOptsWith(keep: bool) web.paint.Options {
    const split = picture_scratch.len - web.budget.kept_surfaces;
    if (kept_surfaces.region.len == 0) {
        kept_surfaces.region = @alignCast(std.mem.bytesAsSlice(u32, picture_scratch[split..]));
        kept_surfaces.backing = &scratch_reg;
        kept_surfaces.backing_off = split;
    }
    if (!keep) kept_surfaces.drop();
    picture_scratch_fba = mosslib.commit.Bump.init(&scratch_reg, split);
    noteFilters();
    frames.caret = if (focus_di != 0) caretOpts() else null;
    return .{ .highlights = highlightsNow(), .focus = if (focus_di == 0) page.focus else null, .caret = if (focus_di == 0) caretOpts() else null, .scratch = picture_scratch_fba.allocator(), .ink = if (page.pins.ink.len > 0) page.pins.ink else null, .surfaces = &kept_surfaces, .notes = &paint_notes, .frames = if (frames.count() > 0) frames.painter() else null };
}

// ------------------------------------------------------------- frames
//
// An `<iframe>`'s document is laid out and painted at its element's
// content box (`web.frameview`, DESIGN "Frames laid out, painted and
// handed input"): its styles and layout in the layout heap
// (`Owner.frames`), each frame within its budget; painted as part of the
// page's content (in the tile, under the pinned layers like any box), so
// a frame's change is a damage rectangle — its box — of the page's.

var frames: web.frameview.Views = .{};
/// The frames' boxes painted since the last paint took them (document
/// rectangles of the page's), and whether more changed than fit.
var frame_dmg: [16]web.damage.Rect = undefined;
var frame_dmg_n: usize = 0;
var frame_dmg_all = false;
/// The document the user's focus is in: 0, the page's own; a frame's,
/// its element then the page's focus (`page.focus`) and the focused
/// element inside it `frames.focus`.
var focus_di: u32 = 0;
var frame_stats: struct { layouts: u64 = 0, us: u64 = 0, worst_us: u64 = 0 } = .{};

/// What the frames' layouts cost since the last idle, said there: how
/// many, their time, what they hold.
fn sayFrameStats() void {
    const st = frame_stats;
    frame_stats = .{};
    if (st.layouts == 0) return;
    var line: [240]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: frames: {d} shown, {d} layouts of them in {d} us (worst sync {d} us); their styles and layouts hold {d} KB", .{ frames.count(), st.layouts, st.us, st.worst_us, frames.total / 1024 }) catch "webpage: frames laid out");
}

fn frameHost() web.frameview.Host {
    return .{ .ctx = @ptrCast(&page), .alloc = layOwned(.frames), .fonts = page_fonts.fonts(), .ua = uaSheet(env()), .env = env(), .scale = zoomScale(), .sheet = frameSheet, .log = frameLog, .images = &frame_images_vtable, .fonts_for = frameFonts, .faces = frameFaces };
}

/// Each view's fonts: the page's faces, its own document's web faces
/// matched by name (`web.fonts.FaceFonts.ForDoc`), kept per view slot as
/// long as the layout made with them.
var frame_fonts: [web.frameview.max_views]web.fonts.FaceFonts.ForDoc = undefined;

fn frameFonts(_: *anyopaque, v: *web.frameview.View) web.layout.Fonts {
    const k = (@intFromPtr(v) - @intFromPtr(&frames.list[0])) / @sizeOf(web.frameview.View);
    frame_fonts[k] = .{ .ff = &page_fonts, .doc = v.di };
    return frame_fonts[k].fonts();
}

/// The web faces frames loaded (or failed to): by document and URL, so a
/// frame's relayout does not fetch them again; their bytes in the
/// document heap until the frame's document goes
/// (`releaseFrameResources`). At most `max_frame_faces` a frame, and the
/// page's eight faces in all (`web.fonts.max_web`) shared with the page,
/// whose own load first.
const max_frame_faces = 4;
const FrameFace = struct { di: u32, key: u64, bytes: []u8 = &.{}, sfnt: []u8 = &.{} };
var frame_faces: [16]FrameFace = undefined;
var n_frame_faces: usize = 0;

/// Frame `di`'s sheets were read: the faces their `@font-face` rules
/// declare, fetched as the frame (its slot: the host's record of it) and
/// added as the frame's own.
fn frameFaces(_: *anyopaque, di: u32, sheets: []const web.style.Sheet) void {
    if (!scripts_up or !scripts.liveFrame(di)) return;
    var mine: usize = 0;
    for (frame_faces[0..n_frame_faces]) |f| mine += @intFromBool(f.di == di);
    for (sheets) |sheet| for (sheet.font_faces) |ff| {
        if (!ff.latin) continue;
        if (mine >= max_frame_faces or n_frame_faces == frame_faces.len or page_fonts.n_web == web.fonts.max_web) return;
        var ubuf: [8 << 10]u8 = undefined;
        var ufba = std.heap.FixedBufferAllocator.init(&ubuf);
        const ua = ufba.allocator();
        const b = web.url.parse(ua, ff.base orelse scripts.docBase(di), null) catch continue;
        const u = web.url.resolve(ua, ff.src, &b) catch continue;
        const href = u.href(ua) catch continue;
        var h = std.hash.Wyhash.init(di);
        h.update(href);
        h.update(ff.family);
        h.update(std.mem.asBytes(&ff.weight));
        h.update(&.{@intFromBool(ff.italic)});
        const fkey = h.final();
        var known = false;
        for (frame_faces[0..n_frame_faces]) |f| known = known or (f.di == di and f.key == fkey);
        if (known) continue;
        const slot = &frame_faces[n_frame_faces];
        slot.* = .{ .di = di, .key = fkey };
        n_frame_faces += 1;
        mine += 1;
        force_req_doc = scripts.slotOf(di);
        next_dest = .font;
        const fetched = fetchResource(href, 4 << 20);
        force_req_doc = null;
        next_dest = .empty;
        const bytes = fetched orelse {
            logLine("webpage: a frame's font-face not loaded: ", ff.family);
            continue;
        };
        slot.bytes = bytes;
        var out_len: usize = bytes.len;
        if (bytes.len >= 20 and (std.mem.eql(u8, bytes[0..4], "wOFF") or std.mem.eql(u8, bytes[0..4], "wOF2"))) out_len = @min(4 << 20, std.mem.readInt(u32, bytes[16..20], .big));
        const out = arena().alloc(u8, @max(out_len, bytes.len)) catch continue;
        slot.sfnt = out;
        const sfnt = font.toSfnt(arena(), bytes, out) catch {
            logLine("webpage: a frame's font-face unreadable: ", ff.family);
            continue;
        };
        const face = font.Font.parse(sfnt) catch {
            logLine("webpage: a frame's font-face unreadable: ", ff.family);
            continue;
        };
        if (page_fonts.addWebFaceFor(di, ff.family, face, ff.weight, ff.italic)) {
            var line: [200]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: font-face loaded in frame {d}: {s}", .{ di, ff.family[0..@min(ff.family.len, 60)] }) catch "webpage: a frame's font-face loaded");
        }
    };
}

/// What frames whose documents went held — their pictures, their
/// backgrounds, their faces — given back.
fn releaseFrameResources() void {
    releaseFramePictures();
    var i: usize = 0;
    while (i < n_frame_faces) {
        const f = frame_faces[i];
        if (!(scripts_up and scripts.liveFrame(f.di))) {
            page_fonts.forgetWebFacesOf(f.di);
            if (f.sfnt.len > 0) arena().free(f.sfnt);
            if (f.bytes.len > 0) arena().free(f.bytes);
            frame_faces[i] = frame_faces[n_frame_faces - 1];
            n_frame_faces -= 1;
        } else i += 1;
    }
}

fn frameLog(_: *anyopaque, text: []const u8) void {
    logLine("webpage: ", text);
}

/// A frame's linked sheet, fetched as the frame's document (its slot:
/// the host answers for the frame it navigated, with that frame's
/// cookies and Fetch Metadata), into the frame's arena.
fn frameSheet(_: *anyopaque, di: u32, abs: []const u8, a: std.mem.Allocator) ?[]const u8 {
    if (!scripts_up) return null;
    force_req_doc = scripts.slotOf(di);
    defer force_req_doc = null;
    next_dest = .style;
    defer next_dest = .empty;
    const bytes = fetchResourceInto(a, abs, max_sheet_bytes) orelse {
        logLine("webpage: a frame's sheet not loaded: ", abs);
        return null;
    };
    return web.encoding.decode(a, web.encoding.detect(bytes, res_type[0..res_type_len]), bytes) catch null;
}

/// The frames brought up to the page's layout: each laid out again when
/// its document or its size changed, its box noted as damage.
fn syncFrames() void {
    releaseLazyFrames();
    if (!scripts_up or scripts.live_frames == 0) {
        if (frames.count() > 0) {
            frames.dropAll(false);
            frame_dmg_all = true;
        }
        return;
    }
    const l = page.layout orelse return;
    const t = usys.cycles();
    const s = frames.sync(&scripts, l, page.scroll_y, frameHost());
    if (s.laid_out > 0) {
        const us = usSince(t);
        frame_stats.layouts += s.laid_out;
        frame_stats.us += us;
        frame_stats.worst_us = @max(frame_stats.worst_us, us);
    }
    // A frame navigated or removed: what its document held goes.
    if (scripts.frames_torn != frames_torn_seen or s.made > 0) {
        frames_torn_seen = scripts.frames_torn;
        releaseFrameResources();
    }
    takeFrameDamage();
    // A frame laid out with pictures near its view not asked for yet (it
    // came after the load's picture passes): an idle takes them.
    if (s.laid_out > 0 and framesWantPictures()) event(.want_idle, 0, 0);
}

/// `loading=lazy` frames (`script.Page.lazy_frames`) whose element is
/// near the view — a screen above to two below, the page's for its own
/// frames, a frame's for its frames — are released to load at the next
/// turn. Asked after each layout and each scroll of the page.
fn releaseLazyFrames() void {
    if (!scripts_up or scripts.lazy_frames.items.len == 0) return;
    var released = false;
    var i: usize = 0;
    while (i < scripts.lazy_frames.items.len) {
        const lf = scripts.lazy_frames.items[i];
        if (lazyFrameNear(lf.doc, lf.id)) {
            var line: [160]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: a lazy frame of document {d} came near the view: it loads", .{lf.doc}) catch "webpage: a lazy frame loads");
            scripts.releaseLazyFrame(lf.doc, lf.id);
            released = true;
            continue;
        }
        i += 1;
    }
    if (released) scheduleWake();
}

fn lazyFrameNear(di: u32, id: dom.NodeId) bool {
    if (di == 0) {
        const l = page.layout orelse return false;
        const bid = boxOfNode(l, id) orelse return false;
        const b = l.get(bid);
        const vhf: f64 = @floatFromInt(vh);
        const y = b.y + (if (web.layout.inFixed(l, bid)) page.scroll_y else 0);
        return y + b.h >= page.scroll_y - vhf and y <= page.scroll_y + 2 * vhf;
    }
    const v = frames.ofDoc(di) orelse return false;
    const l = v.l orelse return false;
    const bid = boxOfNode(l, id) orelse return false;
    const b = l.get(bid);
    frames.root_scroll = page.scroll_y;
    const r = frames.rootRect(v) orelse return false;
    const vhf: f64 = @floatFromInt(vh);
    if (r[1] + r[3] < page.scroll_y - vhf or r[1] > page.scroll_y + 2 * vhf) return false;
    return b.y + b.h >= v.scroll_y - v.h and b.y <= v.scroll_y + 2 * v.h;
}

/// Whether a frame near the page's view has a picture near its own view
/// that no pass has taken yet.
fn framesWantPictures() bool {
    const vhf: f64 = @floatFromInt(vh);
    frames.root_scroll = page.scroll_y;
    for (&frames.list) |*v| {
        if (!v.used) continue;
        const l = v.l orelse continue;
        const r = frames.rootRect(v) orelse continue;
        if (r[1] + r[3] < page.scroll_y - vhf or r[1] > page.scroll_y + 3 * vhf) continue;
        const doc = l.doc;
        for (0..l.boxes.len) |bi| {
            const b = l.boxes.get(bi);
            if (b.kind == .text or b.y + b.h < v.scroll_y - v.h or b.y > v.scroll_y + 3 * v.h) continue;
            if (b.style.background_image == .url and !knownBackground(v.di, b.style.background_image.url, b.style.background_base)) return true;
            const node = b.node orelse continue;
            if ((doc.isHtml(node, "img") or doc.isHtml(node, "object")) and pictureIn(v.di, node) == null) return true;
        }
    }
    return false;
}

/// Whether document `di` asked for this background before (by its
/// slices, or what they resolve to: a frame's layout makes new ones).
fn knownBackground(di: u32, url_text: []const u8, base_text: ?[]const u8) bool {
    if (findBackgroundIn(di, url_text, base_text) != null) return true;
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const href = backgroundHrefIn(fba.allocator(), di, url_text, base_text) orelse return true;
    for (page.backgrounds[0..page.n_backgrounds]) |bg| if (bg.di == di and std.mem.eql(u8, bg.href, href)) return true;
    return false;
}
var frames_torn_seen: u32 = 0;

// ------------------------------------------------- frames: input
//
// A point over a frame is the frame's (`frameview.Views.hit`): its press,
// release, click, hover, wheel and the keys after it go to the frame's
// document alone (`script.Page.inputTo`), its links and forms act in the
// frame (navigating it, never the page, but for `target=_top` by the
// user's own click, which a sandbox may refuse), and the page hears only
// that its frame element took the focus.

/// The frame a press began in (0: none) and the node pressed there.
var press_di: u32 = 0;
var press_frame_node: ?dom.NodeId = null;
/// The frame whose element the pointer was last over, and the element
/// under it there (its `:hover`).
var hover_di: u32 = 0;

/// The document the focus is in, its layout, its focused element.
fn fdoc() ?*dom.Document {
    if (focus_di == 0) return page.doc;
    if (!scripts_up or !scripts.liveFrame(focus_di)) return null;
    return scripts.docAt(focus_di);
}
fn flay() ?*const web.layout.Layout {
    if (focus_di == 0) return page.layout;
    const v = frames.ofDoc(focus_di) orelse return null;
    return v.l;
}
fn ffocus() ?dom.NodeId {
    // The frame the focus was in went (navigated, removed): the focus is
    // its element's, in the page.
    if (focus_di != 0 and !(scripts_up and scripts.liveFrame(focus_di))) {
        focus_di = 0;
        frames.focus_di = 0;
        frames.focus = null;
        field_node = null;
        if (scripts_up) scripts.inputTo(0);
    }
    return if (focus_di == 0) page.focus else frames.focus;
}
/// Where the focus document's viewport is in the page's (device pixels):
/// its top left, and its scroll.
fn focusOrigin() [2]f64 {
    if (focus_di == 0) return .{ 0, 0 };
    const v = frames.ofDoc(focus_di) orelse return .{ 0, 0 };
    const o = frames.origin(v);
    return .{ o[0], o[1] - page.scroll_y };
}
fn focusScroll() f64 {
    if (focus_di == 0) return page.scroll_y;
    const v = frames.ofDoc(focus_di) orelse return 0;
    return v.scroll_y;
}

/// Where a viewport point lands through the frames.
fn frameHit(x: u64, y: u64) web.frameview.Hit {
    const l = page.layout orelse return .{};
    if (frames.count() == 0) return .{ .node = hitNode(x, y) };
    return frames.hit(l, page.scroll_y, @floatFromInt(x), @as(f64, @floatFromInt(y)) + page.scroll_y);
}

/// The page's own element at a viewport point (a frame's element when the
/// point is in a frame).
fn frameElementAt(x: u64, y: u64) ?dom.NodeId {
    return hitNode(x, y);
}

/// The pointer is over `h` in a frame: its document's hovered element
/// (restyled when its sheets care), and the one it left let go.
fn frameHover(h: web.frameview.Hit) void {
    if (!scripts_up) return;
    if (hover_di != 0 and hover_di != h.di and scripts.liveFrame(hover_di)) {
        const d = scripts.docAt(hover_di);
        if (d.hovered != null) {
            d.hovered = null;
            if (frames.ofDoc(hover_di)) |v| if (v.interactive) scripts.markFrameChanged(hover_di);
        }
    }
    hover_di = h.di;
    if (h.di == 0 or !scripts.liveFrame(h.di)) {
        if (scripts_up and scripts.takeFramesDirty()) refreshFrames();
        return;
    }
    const d = scripts.docAt(h.di);
    if (d.hovered != h.node) {
        d.hovered = h.node;
        if (frames.ofDoc(h.di)) |v| if (v.interactive) scripts.markFrameChanged(h.di);
    }
    if (scripts.takeFramesDirty()) refreshFrames();
}

/// The link `start` is in, in frame `di`: its URL resolved against the
/// frame's document, and its `target`.
const FrameLink = struct { href: []const u8, target: []const u8 };
fn frameLink(di: u32, start: dom.NodeId) ?FrameLink {
    if (!scripts.liveFrame(di)) return null;
    const doc = scripts.docAt(di);
    var id = start;
    while (true) {
        if (doc.isHtml(id, "a") or doc.isHtml(id, "area")) if (doc.getAttr(id, "href")) |href| {
            // Worked out on the stack, kept in one buffer: a hover asks on
            // every move, and the document heap would keep each answer.
            var ubuf: [16 << 10]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&ubuf);
            const ua = fba.allocator();
            const base = web.url.parse(ua, scripts.docBase(di), null) catch return null;
            const u = web.url.resolve(ua, href, &base) catch return null;
            const abs = u.href(ua) catch return null;
            if (abs.len > frame_link_buf.len) return null;
            @memcpy(frame_link_buf[0..abs.len], abs);
            return .{ .href = frame_link_buf[0..abs.len], .target = doc.getAttr(id, "target") orelse "" };
        };
        id = doc.flatParent(id) orelse return null;
    }
}
var frame_link_buf: [8 << 10]u8 = undefined;
fn frameLinkOf(di: u32, start: dom.NodeId) ?[]const u8 {
    const l = frameLink(di, start) orelse return null;
    return l.href;
}

/// A script of frame `di` reads its geometry: the frame laid out first
/// when its document changed since.
fn frameLayoutNow(di: u32) void {
    if (scripts.takeFramesDirty()) syncFrames();
    _ = di;
}

/// `getBoundingClientRect` of a frame's node: from the frame's layout, in
/// its viewport, CSS pixels.
fn frameRect(di: u32, id: dom.NodeId) ?[4]f64 {
    frameLayoutNow(di);
    const v = frames.ofDoc(di) orelse return null;
    const l = v.l orelse return null;
    const r = nodeRectIn(l, id, v.scroll_y) orelse return null;
    const s = zoomScale();
    // Across, what scrolls moves with the frame's scroll; a fixed box
    // stays.
    const fixed = if (boxOfNode(l, id)) |bid| web.layout.inFixed(l, bid) else false;
    const sx = if (fixed) 0 else v.scroll_x;
    return .{ (r[0] - sx) / s, (r[1] - v.scroll_y) / s, r[2] / s, r[3] / s };
}

fn frameStyles(di: u32) ?*const web.style.Styles {
    frameLayoutNow(di);
    const v = frames.ofDoc(di) orelse return null;
    return v.styles;
}

/// The focus leaves the frame it was in (a press or Tab into the page's
/// own document): the frame's focused element blurs in its document.
fn leaveFrameFocus() void {
    if (focus_di == 0) return;
    const was = focus_di;
    focus_di = 0;
    frames.focus_di = 0;
    frames.focus = null;
    field_node = null;
    if (scripts_up and scripts.liveFrame(was)) {
        scripts.inputTo(was);
        scripts.moveFocus(null);
        scripts.inputTo(0);
        scripts.markFrameChanged(was);
    }
    if (scripts_up) scripts.inputTo(0);
}

/// The focus goes to `target` (null: the frame's viewport) in frame
/// `di`: in each document above it, the element of the frame below takes
/// the focus (its `focus` event, the only thing the page hears), the
/// frame's own focus moves to `target`, and the keys go there.
fn focusFrame(di: u32, target: ?dom.NodeId, select_all: bool) void {
    if (!scripts_up or !scripts.liveFrame(di)) return;
    if (focus_di != di) {
        if (focus_di != 0 and scripts.liveFrame(focus_di)) {
            scripts.inputTo(focus_di);
            scripts.moveFocus(null);
            scripts.markFrameChanged(focus_di);
        }
        // The chain of frame elements, from the page's down.
        var chain: [web.frameview.max_depth + 1]FocusStop = undefined;
        var n: usize = 0;
        var cur = di;
        while (cur != 0 and n < chain.len) : (n += 1) {
            const v = frames.ofDoc(cur) orelse break;
            chain[n] = .{ .di = v.parent, .node = v.node };
            cur = v.parent;
        }
        var k = n;
        while (k > 0) {
            k -= 1;
            const c = chain[k];
            if (scripts.focusedIn(c.di) == c.node) continue;
            scripts.inputTo(c.di);
            scripts.moveFocus(c.node);
            if (c.di == 0) page.focus = c.node;
        }
    }
    focus_di = di;
    frames.focus_di = di;
    scripts.inputTo(di);
    if (scripts.focusedIn(di) != target) scripts.moveFocus(target);
    frames.focus = scripts.focusedIn(di);
    scripts.markFrameChanged(di);
    showFrameFocus(frames.focus, select_all);
    afterScript();
}

/// The focus is on `target` in the focus frame: the field's editor, the
/// window's focus event (its rect where it shows), the frame painted.
fn showFrameFocus(target: ?dom.NodeId, select_all: bool) void {
    field_node = null;
    var name: []const u8 = "";
    var rect: u64 = 0;
    if (target) |id| {
        if (fieldKind(id) != null) {
            fieldSync(id);
            if (select_all) field.apply(.select_all);
            caret_on = true;
            caret_turned_ms = usys.nowMs();
        }
        if (fdoc()) |doc| {
            name = kindName(doc, id);
            if (doc.getAttr(id, "name")) |nm| name = nm;
        }
        if (flay()) |l| if (nodeRectIn(l, id, focusScroll())) |r| {
            const o = focusOrigin();
            const vx = o[0] + r[0];
            const vy = o[1] + r[1] - focusScroll();
            rect = wire.packRect(@intFromFloat(@max(0, vx)), @intFromFloat(@max(0, vy)), @intFromFloat(@max(0, r[2])), @intFromFloat(@max(0, r[3])));
            var line: [160]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: focus {s} in frame {d} at {d},{d} size {d}x{d}", .{ name, focus_di, @as(i64, @intFromFloat(vx)), @as(i64, @intFromFloat(vy)), @as(i64, @intFromFloat(r[2])), @as(i64, @intFromFloat(r[3])) }) catch "webpage: focus");
        };
    }
    const n = @min(name.len, data_len);
    @memcpy(data[0..n], name[0..n]);
    event(.focus, n, rect);
    // The page's own ring went, the frame's came: both repainted.
    if (scripts_up and scripts.takeFramesDirty()) syncFrames();
    paintAll();
    scheduleWake();
}

/// A press in frame `h.di`: the frame's element and then what takes the
/// focus there get it, a field its caret; the release decides the click.
fn framePress(h: web.frameview.Hit, x: u64, _: u64) void {
    press_di = h.di;
    press_frame_node = h.node;
    page.pressed = null;
    page.dragging = false;
    const had = page.sel_from != null;
    page.sel_from = null;
    page.sel_to = null;
    if (had) paintAll();
    const doc = scripts.docAt(h.di);
    // `:active` in the frame's document while the press lasts (restyled
    // when its sheets care), as `:hover` is.
    if (doc.active != h.node) {
        doc.active = h.node;
        if (frames.ofDoc(h.di)) |v| if (v.interactive) scripts.markFrameChanged(h.di);
    }
    var target: ?dom.NodeId = h.node;
    while (target) |t| : (target = doc.flatParent(t)) if (isFocusable(doc, t)) break;
    focusFrame(h.di, target, false);
    if (focus_di == h.di) if (target) |t| if (fieldKind(t) != null) fieldPress(t, x);
}

/// The release of a press that began in a frame: on the element pressed,
/// a click in the frame's document (its count for a double click), then
/// what the element does, in the frame.
fn frameRelease(x: u64, y: u64) void {
    const di = press_di;
    const was = press_frame_node;
    press_di = 0;
    press_frame_node = null;
    field_drag = false;
    if (!scripts_up or !scripts.liveFrame(di)) return;
    const pressed_doc = scripts.docAt(di);
    if (pressed_doc.active != null) {
        pressed_doc.active = null;
        if (frames.ofDoc(di)) |v| if (v.interactive) {
            scripts.markFrameChanged(di);
            refreshFrames();
        };
    }
    const h = frameHit(x, y);
    const node = h.node orelse return;
    if (h.di != di or was == null or was.? != node) return;
    const t_ms = usys.nowMs();
    const count: u32 = if (last_click == node and last_click_di == di and t_ms -| last_click_ms < multi_click_ms) last_click_count + 1 else 1;
    last_click = node;
    last_click_di = di;
    last_click_ms = t_ms;
    last_click_count = count;
    var nb: [96]u8 = undefined;
    var line: [200]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: click in frame {d} on {s}", .{ di, describe(scripts.docAt(di), node, &nb) }) catch "webpage: click in a frame");
    scripts.inputTo(di);
    const go_on = scripts.clickCounted(node, count);
    scripts.inputTo(focus_di);
    afterScript();
    if (!go_on or !scripts.liveFrame(di)) return;
    const doc = scripts.docAt(di);
    var target: ?dom.NodeId = node;
    while (target) |t| : (target = doc.flatParent(t)) if (isFocusable(doc, t)) break;
    if (target) |t| frameActivate(di, t, false);
    if (count == 2 and scripts.liveFrame(di)) {
        scripts.inputTo(di);
        _ = scripts.dblclick(node);
        scripts.inputTo(focus_di);
        afterScript();
    }
}
var last_click_di: u32 = 0;

/// What a control or link of frame `di` does: a link navigates the frame
/// (or the page, `target=_top`, unless the frame's sandbox forbids it); a
/// box toggles (the page's scripts did, for a click); a select steps; a
/// submit button and Enter in a field submit the frame's form.
fn frameActivate(di: u32, id: dom.NodeId, from_keyboard: bool) void {
    if (!scripts.liveFrame(di)) return;
    if (frameLink(di, id)) |lk| return followFrameLink(di, lk);
    const doc = scripts.docAt(di);
    const kind = web.paint.controlOf(doc, id) orelse return;
    switch (kind) {
        .checkbox, .radio => if (from_keyboard) {
            scripts.inputTo(di);
            _ = scripts.click(id);
            scripts.inputTo(focus_di);
            afterScript();
        },
        .select => {
            var first: ?dom.NodeId = null;
            var chosen: ?dom.NodeId = null;
            var next: ?dom.NodeId = null;
            var take_next = false;
            var w = doc.walk(id);
            while (w.next()) |o| if (doc.isHtml(o, "option")) {
                if (first == null) first = o;
                if (take_next and next == null) next = o;
                if (doc.hasAttr(o, "selected")) {
                    chosen = o;
                    take_next = true;
                }
            };
            if (chosen) |c| doc.removeAttr(c, "selected");
            const pick = next orelse first orelse return;
            doc.setAttr(pick, "selected", "") catch outOfMemory();
            scripts.markFrameChanged(di);
            scripts.inputTo(di);
            scripts.fireChange(id);
            scripts.inputTo(focus_di);
            afterScript();
        },
        .button => {
            const t = doc.getAttr(id, "type") orelse "submit";
            if (std.ascii.eqlIgnoreCase(t, "reset") or std.ascii.eqlIgnoreCase(t, "button")) return;
            frameSubmit(di, id);
        },
        .text, .password => if (from_keyboard) frameSubmit(di, id),
        .textarea => {},
    }
}

/// A link followed in frame `di` by the user.
fn followFrameLink(di: u32, lk: FrameLink) void {
    const sb = scripts.sandboxOf(di);
    var line: [400]u8 = undefined;
    if (std.ascii.startsWithIgnoreCase(lk.href, "javascript:")) {
        _ = usys.log(glog, "webpage: a frame's javascript: link is not followed");
        return;
    }
    const t = lk.target;
    if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "_self")) {
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: frame {d} navigates to {s}", .{ di, lk.href[0..@min(lk.href.len, 200)] }) catch "webpage: a frame navigates");
        scripts.navigateFrame(di, lk.href);
        scheduleWake();
        return;
    }
    if (std.ascii.eqlIgnoreCase(t, "_parent") and scripts.parentOf(di) != 0) {
        scripts.navigateFrame(scripts.parentOf(di), lk.href);
        scheduleWake();
        return;
    }
    if (std.ascii.eqlIgnoreCase(t, "_top") or std.ascii.eqlIgnoreCase(t, "_parent")) {
        // The user's own click: a frame may navigate the page (HTML
        // §7.4.2.2's allowed-by-sandboxing check), unless sandboxed
        // without allow-top-navigation.
        if (sb.on and !sb.top_nav) {
            _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: a sandboxed frame (no allow-top-navigation) may not navigate the page to {s}", .{lk.href[0..@min(lk.href.len, 200)]}) catch "webpage: a sandboxed frame may not navigate the page");
            return;
        }
        go(lk.href, false, "");
        return;
    }
    // `_blank` or a name: a window of its own, which this browser does
    // not open from a page (no popups); a sandbox without allow-popups
    // would refuse it anyway.
    _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: a frame's link to a new window ({s}) is not opened: {s}", .{ t[0..@min(t.len, 40)], if (sb.on and !sb.popups) "the frame's sandbox has no allow-popups" else "no page opens windows here" }) catch "webpage: a frame's popup is not opened");
}

/// The user submitted a form of frame `di` (a button, Enter): the sandbox
/// asked, `submit` heard in the frame, then the frame navigated.
fn frameSubmit(di: u32, from: dom.NodeId) void {
    const doc = scripts.docAt(di);
    var form: ?dom.NodeId = null;
    var id: ?dom.NodeId = from;
    while (id) |i| : (id = doc.get(i).parent) if (doc.isHtml(i, "form")) {
        form = i;
        break;
    };
    const f = form orelse return;
    if (!frameFormsAllowed(di)) return;
    scripts.inputTo(di);
    const go_on = scripts.fireSubmit(f);
    scripts.inputTo(focus_di);
    afterScript();
    if (!go_on or !scripts.liveFrame(di)) return;
    frameSubmitOf(di, f, from);
}

fn frameFormsAllowed(di: u32) bool {
    const sb = scripts.sandboxOf(di);
    if (sb.on and !sb.forms) {
        _ = usys.warn(glog, "webpage: a sandboxed frame's form (no allow-forms) is not submitted");
        return false;
    }
    return true;
}

/// Form `f` of frame `di` submitted: a GET navigates the frame (or the
/// page, for `target=_top`), resolved against the frame's URL. A POST
/// from a frame is not sent (a frame's navigation carries no body yet).
fn frameSubmitOf(di: u32, f: dom.NodeId, submitter: ?dom.NodeId) void {
    if (!scripts_up or !scripts.liveFrame(di)) return;
    if (!frameFormsAllowed(di)) return;
    const doc = scripts.docAt(di);
    const query = formQuery(doc, f, submitter);
    const post = std.ascii.eqlIgnoreCase(doc.getAttr(f, "method") orelse "get", "post");
    const base = web.url.parse(arena(), scripts.docBase(di), null) catch return;
    var action = web.url.resolve(arena(), doc.getAttr(f, "action") orelse "", &base) catch return;
    var line: [400]u8 = undefined;
    if (post) {
        // Form-urlencoded, as the page's own (no multipart here either):
        // the frame navigated with the body, or the page for `_top`
        // (the user's own submission, which a sandbox may refuse).
        action.fragment = null;
        const to = action.href(arena()) catch outOfMemory();
        const tgt = doc.getAttr(f, "target") orelse "";
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: frame {d}'s form submits POST ({d} bytes) to {s}", .{ di, query.items.len, to[0..@min(to.len, 200)] }) catch "webpage: a frame's form posts");
        if (tgt.len == 0 or std.ascii.eqlIgnoreCase(tgt, "_self")) {
            scripts.navigateFramePost(di, to, query.items);
            scheduleWake();
        } else if (std.ascii.eqlIgnoreCase(tgt, "_parent") and scripts.parentOf(di) != 0) {
            scripts.navigateFramePost(scripts.parentOf(di), to, query.items);
            scheduleWake();
        } else if (std.ascii.eqlIgnoreCase(tgt, "_top") or std.ascii.eqlIgnoreCase(tgt, "_parent")) {
            const sb = scripts.sandboxOf(di);
            if (sb.on and !sb.top_nav) {
                _ = usys.warn(glog, "webpage: a sandboxed frame (no allow-top-navigation) may not post the page away");
                return;
            }
            go(to, true, query.items);
        } else {
            _ = usys.warn(glog, "webpage: a frame's form to a new window is not posted: no page opens windows here");
        }
        return;
    }
    action.query = query.items;
    action.fragment = null;
    const target = action.href(arena()) catch outOfMemory();
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: frame {d}'s form submits GET to {s}", .{ di, target[0..@min(target.len, 200)] }) catch "webpage: a frame's form submits");
    followFrameLink(di, .{ .href = target, .target = doc.getAttr(f, "target") orelse "" });
}

/// The wheel over frame `h.di`: its listeners hear it first (in its
/// document), then the frame scrolls and what it cannot take goes to the
/// frame around it, and at last to the page (scroll chaining).
fn frameWheel(h: web.frameview.Hit, dy: f64, shown: bool) void {
    if (scripts_up and scripts.wheel_listeners > 0 and scripts.liveFrame(h.di)) {
        scripts.inputTo(h.di);
        const on = scripts.wheel(h.node, @intFromFloat(@max(0, h.x)), @intFromFloat(@max(0, h.y)), dy / zoomScale(), !shown);
        scripts.inputTo(focus_di);
        afterScript();
        if (!on) {
            _ = usys.log(glog, "webpage: a frame's wheel listener cancelled the scroll");
            return;
        }
    }
    // The scroll container under the pointer in the frame first, then the
    // frame; what they cannot take goes to the containers around the
    // frame's element in the frame above, and so on to the page's.
    var left = dy;
    var v_opt = frames.ofDoc(h.di);
    var at: ?dom.NodeId = h.node;
    var page_at: ?dom.NodeId = null;
    var guard: usize = 0;
    while (v_opt) |v| : (guard += 1) {
        if (guard > web.frameview.max_depth or left == 0) break;
        left = frames.wheel(&scripts, v, at, left, zoomScale());
        at = v.node;
        if (v.parent == 0) page_at = v.node;
        v_opt = if (v.parent == 0) null else frames.ofDoc(v.parent);
    }
    if (left != dy) {
        takeFrameDamage();
        paintFrameDamage();
        scheduleWake();
    }
    if (left != 0) pageWheel(page_at, left);
}

fn takeFrameDamage() void {
    var rs: [16][4]f64 = undefined;
    var n: usize = 0;
    if (!frames.takeDamage(&rs, &n)) frame_dmg_all = true;
    if (n == 0) return;
    // A frame scrolled or laid out: its lazy frames may be near now.
    releaseLazyFrames();
    // What a frame shows may be in a pinned layer's box: the layers are
    // painted again — only when a damaged frame crosses one (a frame in
    // the scrolling content is the layers' damage below them, which
    // `layerDamage` carries; the pinned layers' own pixels stand).
    if (framesCrossPins(rs[0..n])) paint_epoch +%= 1;
    for (rs[0..n]) |r| {
        if (frame_dmg_n == frame_dmg.len) {
            frame_dmg_all = true;
            return;
        }
        frame_dmg[frame_dmg_n] = .{ .x0 = r[0], .y0 = r[1], .x1 = r[0] + r[2], .y1 = r[1] + r[3] };
        frame_dmg_n += 1;
    }
}

/// Whether any of the frames' damage rectangles (the page's document
/// coordinates) crosses a pinned subtree's rows and columns: a fixed
/// one where it is in the viewport now, a sticky one anywhere across its
/// columns (where it sticks moves with the scroll).
fn framesCrossPins(rs: []const [4]f64) bool {
    const pins = page.pins;
    for (rs) |r| {
        for (pins.fixed) |p| {
            if (r[0] < p.right and r[0] + r[2] > p.left and r[1] < p.bottom + page.scroll_y and r[1] + r[3] > p.top + page.scroll_y) return true;
        }
        for (pins.sticky) |p| {
            if (r[0] < p.right and r[0] + r[2] > p.left) return true;
        }
    }
    return false;
}

/// A frame's document changed and the page's did not: the frame laid out
/// again and its box painted, nothing else.
fn refreshFrames() void {
    syncFrames();
    paintFrameDamage();
}

/// The frames' damage painted now (their boxes in the page's picture).
fn paintFrameDamage() void {
    if (frame_dmg_n == 0 and !frame_dmg_all) return;
    const l = page.layout orelse return;
    if (!has_pixels or paint_owed) return; // the owed paint takes it
    if (frame_dmg_all) return paintAll();
    const rects = frame_dmg[0..frame_dmg_n];
    layerDamage(rects);
    overdraw.cut(page.scroll_y, vh, rects);
    const frame: web.scroll.Frame = .{ .dst = paintTarget(), .src = shownBuffer(), .w = vw, .h = vh };
    const t0 = usys.nowMs();
    const r = web.scroll.paintRects(l, frame, page.scroll_y, rects, paintOpts()) catch outOfMemory();
    frame_dmg_n = 0;
    last_paint_ms = usys.nowMs() - t0;
    shown_stats.pixels += r.pixels;
    if (r.whole) {
        shown_stats.whole += 1;
        overdraw.above = 0;
        overdraw.below = 0;
        over_fresh = true;
    }
    if (r.pixels == 0 and !r.whole) return;
    commitAll();
}

/// A filter painted without its effect (a layer past the painter's
/// largest, or no room in the scratch): said once a page, with the
/// largest layer refused.
fn noteFilters() void {
    if (paint_notes.filters_dropped == 0 or paint_notes_said != 0) return;
    paint_notes_said = paint_notes.filters_dropped;
    var line: [200]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&line, "webpage: a filter painted without its effect ({d} so far; a layer of {d} px, the most a layer has is {d})", .{ paint_notes.filters_dropped, paint_notes.dropped_pixels, web.paint.layer_max_pixels }) catch "webpage: a filter painted without its effect");
}

/// What scrolling cost since the input last went quiet, said once on
/// the `idle` that follows (one line a gesture): steps, the time from
/// each command's arrival to its commit, the part spent finding whether
/// a scroll container under the pointer takes the wheel, the part
/// painting, and how much was painted.
const ScrollStats = struct {
    steps: u64 = 0,
    dy: i64 = 0,
    total_us: u64 = 0,
    worst_us: u64 = 0,
    hit_us: u64 = 0,
    paint_us: u64 = 0,
    pixels: u64 = 0,
    rects: u64 = 0,
    whole: u64 = 0,
    /// Of those painted whole, the steps of a viewport or more, and of
    /// three quarters of one (folded notches): the rest the layout forced.
    whole_jump: u64 = 0,
    whole_most: u64 = 0,
    /// The distance both ways (`dy` is the net), the boxes the painter
    /// entered, the pixels pinned boxes kept, the app's events sent and
    /// the pointer moves held back for the idle.
    dist: u64 = 0,
    visits: u64 = 0,
    kept: u64 = 0,
    /// Pixels the steps moved from the frame shown instead of painting.
    moved: u64 = 0,
    events: u64 = 0,
    moves_held: u64 = 0,
    /// The steps' commits: the call to the host that shows the frame
    /// (it waits while the host is busy), and the worst one.
    commit_us: u64 = 0,
    worst_commit_us: u64 = 0,
    /// Animation frames and other relayouts the page ran between steps
    /// (a transition running under a scroll).
    relayouts: u64 = 0,
    /// The worst step's own numbers.
    worst_px: u64 = 0,
    worst_dy: u64 = 0,
    worst_why: web.scroll.Whole = .no,
    /// Pixels painted into the tile's sides by the steps (the rows the
    /// viewport left).
    over_px: u64 = 0,
    /// The steps' pinned layers: their time and pixels (each layer over
    /// black and white, and what is under it).
    layer_us: u64 = 0,
    layer_px: u64 = 0,
};
var scroll_stats: ScrollStats = .{};
/// The steps' paint, by kind of work (said with each scroll's lines).
var step_prof: web.paint.Profile = .{ .clock = usys.cycles };
/// When the command being served arrived (cycles; 0: none timed): its
/// commit carries the microseconds since, for the window's log.
var cmd_began: u64 = 0;

fn usSince(c: u64) u64 {
    const hz = @max(usys.cycleHz() / 1_000_000, 1);
    return (usys.cycles() -| c) / hz;
}

/// A command served: if it scrolled the page, its time is a step's.
fn timedStep(steps_before: u64) void {
    const us = usSince(cmd_began);
    cmd_began = 0;
    if (scroll_stats.steps == steps_before) return;
    scroll_stats.total_us += us;
    if (us >= scroll_stats.worst_us) {
        scroll_stats.worst_us = us;
        scroll_stats.worst_px = last_step.px;
        scroll_stats.worst_dy = last_step.dy;
        scroll_stats.worst_why = last_step.why;
    }
}

/// The last scroll step's paint, for the worst step's numbers.
var last_step: struct { px: u64 = 0, dy: u64 = 0, why: web.scroll.Whole = .no } = .{};

fn sayScrollStats() void {
    const st = scroll_stats;
    scroll_stats = .{};
    if (st.steps == 0) return;
    var line: [256]u8 = undefined;
    // `whole (J a view or more)`: J of them were a step of a viewport or
    // more, or one whose every pixel needed painting (until 2026-12-18
    // "by size" counted three quarters of the view as a reason to paint
    // it all, and a 500 px step over Reddit's pinned header and columns
    // always was: nothing moved). The rest the layout forced. "moved":
    // the pixels the step took from the frame shown, not painting them.
    // Two lines: a log line is at most 256 bytes.
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: scrolled {d} px in {d} steps at {d}x{d}: {d} us a step (worst {d}; hit {d}, paint {d}); a step painted {d} px in {d} rects ({d} boxes), moved {d}, kept {d}; {d} whole ({d} a view or more)", .{ st.dy, st.steps, vw, vh, st.total_us / st.steps, st.worst_us, st.hit_us / st.steps, st.paint_us / st.steps, st.pixels / st.steps, st.rects / st.steps, st.visits / st.steps, st.moved / st.steps, st.kept / st.steps, st.whole, st.whole_jump + st.whole_most }) catch "webpage: scrolled");
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: that scroll moved {d} px both ways; its worst step painted {d} px for {d} px (whole: {s}); commits {d} us a step (worst {d}); {d} relayouts between steps; {d} events to the app, {d} pointer moves held", .{ st.dist, st.worst_px, st.worst_dy, @tagName(st.worst_why), st.commit_us / st.steps, st.worst_commit_us, costs.relayouts -| st.relayouts, st.events, st.moves_held }) catch "webpage: that scroll");
    // The tile's sides: what the steps painted into them, and what the
    // loop filled in since the last scroll's line.
    if (over > 0) {
        const os = over_stats;
        over_stats = .{};
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: that scroll's tile: {d} rows each way; the steps painted {d} px a step into its sides; {d} fills painted {d} px in {d} us", .{ over, st.over_px / st.steps, os.fills, os.px, os.us }) catch "webpage: that scroll's tile");
        const lst = lay_stats;
        lay_stats = .{ .said_sig = lay_stats.said_sig };
        // Each build's translucent layers kept (their content the same)
        // or painted (`twice`: over black and white, for their alpha), and
        // the rows under them kept (moved) or painted.
        if (lst.builds > 0) {
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: that scroll's pinned layers ({s}, {d} of them, an atlas of {d} rows a half): {d} us a step, {d} px painted; {d} built in {d} us (worst {d})", .{ @tagName(pinned.state), pinned.n, lay_rows, st.layer_us / st.steps, st.layer_px / st.steps, lst.builds, lst.us, lst.worst_us }) catch "webpage: that scroll's pinned layers");
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: that scroll's layers built: translucent ones {d} kept, {d} painted ({d} twice); under them {d} px kept, {d} px painted", .{ lst.pins_kept, lst.pins_painted, lst.twice, lst.under_kept, lst.under_painted }) catch "webpage: that scroll's layers built");
        }
    }
    {
        // Where a step's paint went (`web.paint.Profile`), a step's share.
        const pr = step_prof;
        step_prof = .{ .clock = usys.cycles };
        const hz = @max(usys.cycleHz() / 1_000_000, 1);
        const n: u64 = @max(1, st.steps);
        const T = web.paint.Profile.Cat;
        const us = struct {
            fn of(p_: web.paint.Profile, c: T, hz_: u64, n_: u64) u64 {
                return p_.ticks[@intFromEnum(c)] / hz_ / n_;
            }
        };
        // Each kind exclusive (`Profile`): they add up, and the walk is
        // what is left of the step less its commit. Two lines (a log
        // line is at most 256 bytes).
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: that scroll's paint a step, us: text {d}, pictures {d} ({d} px resampled), rounded {d}, gradients {d}, layers {d} ({d} of {d} px), filters {d}, fills {d}, borders {d}", .{ us.of(pr, .text, hz, n), us.of(pr, .pictures, hz, n), pr.scaled_px / n, us.of(pr, .rounded, hz, n), us.of(pr, .gradients, hz, n), us.of(pr, .layers, hz, n), pr.layer_n / n, pr.layer_px / n, us.of(pr, .filters, hz, n), us.of(pr, .fills, hz, n), us.of(pr, .borders, hz, n) }) catch "webpage: that scroll's paint");
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: that scroll's step, us: the paint above, gathering {d}, rows moved {d}, pinned layers {d}, the tile's sides {d}, the commit {d}; the walk {d}", .{ us.of(pr, .gather, hz, n), us.of(pr, .moves, hz, n), us.of(pr, .pinned, hz, n), us.of(pr, .sides, hz, n), st.commit_us / n, (st.paint_us -| st.commit_us -| pr.total() / hz) / n }) catch "webpage: that scroll's step");
    }
    // What made the first relayout between its steps, and which box
    // makes every step whole: "whole: layout" and a count of relayouts
    // left the board's Reddit scroll to guesses (2026-12-17).
    if (scroll_cause_len > 0) _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: that scroll's first relayout: {s}", .{scroll_cause_buf[0..scroll_cause_len]}) catch "webpage: that scroll's first relayout");
    if (st.worst_why == .layout) if (page.layout) |l| if (page.pins.whole_box) |wb| {
        var nb: [96]u8 = undefined;
        const b = l.get(wb);
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: every step whole for {s} of box {d} {s}", .{ @tagName(page.pins.whole_why), wb, if (b.node) |n| script.describeNode(l.doc, n, &nb) else "(anonymous)" }) catch "webpage: every step whole");
    };
}

/// Scroll: the pixels already painted move by the distance, and only
/// the band that came into view is painted, with where a fixed or
/// sticky box was and is (a whole viewport a wheel notch was 50 ms
/// under emulation, and the pictures it fetched 700; until 2026-12-15
/// any fixed or sticky box on the page made every step a whole paint).
/// Pictures wait for `idle`.
fn scrollBy(dy: f64) void {
    const before = page.scroll_y;
    if (!scrollTo(page.scroll_y + dy)) return;
    if (scripts_up) scripts.setScroll(0, page.scroll_y / zoomScale());
    const moved: i64 = @intFromFloat(@round(page.scroll_y - before));
    if (scroll_stats.steps == 0) {
        scroll_stats.relayouts = costs.relayouts;
        scroll_cause_len = 0;
    }
    scroll_stats.steps += 1;
    scroll_stats.dy += moved;
    scroll_stats.dist += @abs(moved);
    last_step = .{ .dy = @abs(moved) };
    const t_paint = usys.cycles();
    defer {
        scroll_stats.paint_us += usSince(t_paint);
    }
    const l = page.layout orelse return;
    if (!has_pixels) return;
    // The shown frame's rows move into the one painted (the same buffer
    // when there is only one), and only what they cannot be right for
    // is painted: the band that came into view, and where a fixed or
    // sticky box was and is (lib/web/scroll.zig).
    const t0 = usys.nowMs();
    web.fonts.rasterized = 0;
    // What the steps before used of the kept surfaces may make room for
    // what this one wants (`paint.Surfaces.room`).
    kept_surfaces.newStep();
    const frame: web.scroll.Frame = .{ .dst = paintTarget(), .src = shownBuffer(), .w = vw, .h = vh };
    var visits: usize = 0;
    var opts = paintOptsWith(true);
    opts.visits = &visits;
    opts.profile = &step_prof;
    const r = web.scroll.scrollTo(l, &page.pins, frame, before, page.scroll_y, opts) catch outOfMemory();
    // The tile's sides: kept as they move, the rows the viewport left
    // painted into them (in place with one buffer: the window is told
    // first that they are not to be shown).
    if (over > 0) {
        if (!has_back) sendTile(true);
        // The new frame's pinned layers: what the window holds still
        // when it next moves ahead of the page.
        if (hasPins()) {
            const t_l = usys.cycles();
            const psp = web.paint.Profile.begin(&step_prof, .pinned);
            defer psp.end();
            stepLayers();
            scroll_stats.layer_us += usSince(t_l);
            scroll_stats.layer_px += pinned.painted;
            layers_fresh = true;
        }
        var oopts = paintOptsWith(true);
        oopts.visits = null;
        oopts.skip = pinned.skip();
        oopts.profile = &step_prof;
        const ssp = web.paint.Profile.begin(&step_prof, .sides);
        defer ssp.end();
        scroll_stats.over_px += overdraw.step(l, tileOf(paintTarget()), tileOf(shownBuffer()), vw, vh, before, page.scroll_y, pageGround(), oopts) catch outOfMemory();
        // The side the scroll goes toward, filled in this frame: the
        // window moves into it at the next notch, and the loop's fill
        // waits for the input to stop (the board's sides were empty for
        // whole flings, 2026-12-18).
        scroll_stats.over_px += overdraw.fillSide(l, tileOf(paintTarget()), vw, vh, page.scroll_y, page.extent, pageGround(), oopts, page.scroll_y > before) catch outOfMemory();
        over_fresh = true;
    }
    last_glyphs = web.fonts.rasterized;
    last_paint_ms = usys.nowMs() - t0;
    scroll_stats.pixels += r.pixels;
    scroll_stats.rects += r.rects;
    scroll_stats.visits += visits;
    scroll_stats.kept += r.kept;
    scroll_stats.moved += r.moved;
    last_step.px = r.pixels;
    last_step.why = r.why;
    if (r.whole) scroll_stats.whole += 1;
    if (r.why == .jump) scroll_stats.whole_jump += 1;
    if (r.why == .most) scroll_stats.whole_most += 1;
    const t_commit = usys.cycles();
    commitAll();
    const commit_us = usSince(t_commit);
    scroll_stats.commit_us += commit_us;
    scroll_stats.worst_commit_us = @max(scroll_stats.worst_commit_us, commit_us);
    if (last_paint_ms > 40) {
        var line: [192]u8 = undefined;
        _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: scroll repaint {d} ms ({d} px of {d} in {d} rects, {d} boxes entered, a step of {d} px, whole: {s}; {d} glyphs rasterized, commit {d} ms)", .{ last_paint_ms, r.pixels, vw * vh, r.rects, visits, last_step.dy, @tagName(r.why), last_glyphs, last_commit_ms }) catch "webpage: scroll");
    }
}

/// The frame being committed made its own tile sides (a scroll step, a
/// whole paint): nothing to copy from the shown one.
var over_fresh = false;
var commits_made: u64 = 0;

/// The last scroll command of the window's the page took (its serial),
/// said back with every tile: the window shows its own scrolls past it.
var scroll_serial: u32 = 0;

/// The page's ground, for the window to show past the tile: the root's
/// background, else the body's, else white.
fn pageGround() u32 {
    const l = page.layout orelse return 0xffffff;
    return (web.paint.rootBackground(l) orelse 0xffffff) & 0xffffff;
}

/// The tile of the frame about to be committed (`now`: of the frame
/// shown, at once — its sides changed without a new frame).
fn sendTile(now: bool) void {
    // No tile (a page relayed to another node, whose rows ship as the
    // viewport's): the window never scrolls without it.
    if (!has_pixels or over == 0) return;
    const w = wire.packTile(.{ .y = @intFromFloat(@max(0, page.scroll_y)), .serial = scroll_serial, .above = @intCast(overdraw.above), .below = @intCast(overdraw.below), .ground = pageGround(), .now = now });
    event(.tile, w[0], w[1]);
}

/// Paint what the tile's sides miss, into the frame shown (the window
/// shows none of those rows until told), and say so: the loop's
/// `overdraw`, before a task and before it waits.
fn fillOverdraw() void {
    const l = page.layout orelse return;
    if (!has_pixels or over == 0) return;
    const t0 = usys.cycles();
    // The shown frame's layers first (the sides are painted without
    // the boxes they hold), into its own atlas half: the window uses
    // none of it until told.
    var layers_built = false;
    if (pinned.state == .stale or (hasPins() and pinned.state == .none)) {
        makeLayers(shownBuffer());
        layers_built = true;
    }
    var opts = paintOptsWith(true);
    opts.visits = null;
    opts.skip = pinned.skip();
    const px_n = overdraw.fill(l, tileOf(shownBuffer()), vw, vh, page.scroll_y, page.extent, pageGround(), opts) catch outOfMemory();
    if (layers_built) sendLayers(true);
    over_stats.fills += 1;
    over_stats.px += px_n;
    over_stats.us += usSince(t0);
    sendTile(true);
}

var over_stats: struct { fills: u64 = 0, px: u64 = 0, us: u64 = 0 } = .{};

/// What the window must know to scroll without the page: the scroll
/// containers a wheel may be for, and whether a listener may cancel a
/// wheel or take a key. Said when it changes (each layout asks).
fn sayScrolling() void {
    if (!has_pixels or over == 0) return;
    const l = page.layout orelse return;
    var n: usize = 0;
    var h: u64 = 0xcbf29ce484222325;
    for (page.pins.scrollers) |id| {
        if ((n + 1) * 16 > data_len or n == 16) break;
        const b = l.get(id);
        const fixed = web.layout.inFixed(l, id);
        const top = b.y + web.layout.flowOffset(l, id, page.scroll_y);
        const w = wire.packScroller(.{ .x = @intFromFloat(@max(0, b.x)), .y = @intFromFloat(@max(0, top)), .w = @intFromFloat(@max(0, @min(65535, b.w))), .h = @intFromFloat(@max(0, @min(4e9, b.h))), .fixed = fixed });
        std.mem.writeInt(u64, data[n * 16 ..][0..8], w[0], .little);
        std.mem.writeInt(u64, data[n * 16 + 8 ..][0..8], w[1], .little);
        h = (h ^ w[0]) *% 0x100000001b3;
        h = (h ^ w[1]) *% 0x100000001b3;
        n += 1;
    }
    // A frame that scrolls, or holds a scroll container, is one: a wheel
    // over it is the page's to give the frame. A frame fixed in the
    // page's viewport is said at its place there (`fixed`), as a fixed
    // container is.
    frames.root_scroll = page.scroll_y;
    for (&frames.list) |*v| {
        if (!v.used or (v.maxScroll() <= 0 and !v.scrollers)) continue;
        if ((n + 1) * 16 > data_len or n == 16) break;
        const r = frames.rootRect(v) orelse continue;
        const fixed = frames.pinned(v);
        const y = if (fixed) r[1] - page.scroll_y else r[1];
        const w = wire.packScroller(.{ .x = @intFromFloat(@max(0, r[0])), .y = @intFromFloat(@max(0, y)), .w = @intFromFloat(@max(0, @min(65535, r[2]))), .h = @intFromFloat(@max(0, @min(4e9, r[3]))), .fixed = fixed });
        std.mem.writeInt(u64, data[n * 16 ..][0..8], w[0], .little);
        std.mem.writeInt(u64, data[n * 16 + 8 ..][0..8], w[1], .little);
        h = (h ^ w[0]) *% 0x100000001b3;
        h = (h ^ w[1]) *% 0x100000001b3;
        n += 1;
    }
    var flags: u64 = 0;
    if (scripts_up and scripts.wheel_cancelable > 0) flags |= 1;
    if (scripts_up and (scripts.key_listeners > 0 or scripts.windowKeyHandler())) flags |= 2;
    h = (h ^ flags) *% 0x100000001b3;
    h = (h ^ n) *% 0x100000001b3;
    if (h == scrolling_said) return;
    scrolling_said = h;
    event(.scrolling, n * 16, flags);
}
var scrolling_said: u64 = 0;

/// What the last paint cost in glyph rasterizations and in the commit
/// round trip to the host, for the log.
var last_glyphs: usize = 0;
var last_commit_ms: u64 = 0;

fn commitAll() void {
    const t = usys.nowMs();
    // A frame painted in the other buffer keeps the sides the shown one
    // has, unless it made its own (a scroll step, a whole paint).
    if (over > 0 and has_back and !over_fresh) overdraw.copyValid(tileOf(paintTarget()), tileOf(shownBuffer()), vw, vh);
    over_fresh = false;
    // A frame not made by a scroll step owes its layers (the loop's
    // `overdraw` paints them); the window holds pinned content where it
    // is meanwhile.
    if (!layers_fresh) pinned = .{ .state = if (!hasPins() or over == 0) .none else if (lay_n == 0 and lay_refused) .smear else .stale };
    layers_fresh = false;
    if (has_pixels) sendLayers(false);
    if (has_pixels) sendTile(false);
    // The frame just painted is the one to show; the next paint goes
    // into the other buffer.
    if (has_back) front ^= 1;
    const work: u32 = if (cmd_began != 0) @intCast(@min(usSince(cmd_began), std.math.maxInt(u32))) else 0;
    event(.commit, shared.packPair(front, work), shared.packPair(@intCast(vw), @intCast(vh)));
    commits_made += 1;
    last_commit_ms = usys.nowMs() - t;
    if (ld.first_paint_ms == null) ld.first_paint_ms = t -| load_t0;
    if (ld.contentful_ms == null) if (page.layout) |l| {
        // Contentful (Paint Timing §4): text or a picture painted.
        if (l.fragments.len > 0 or picture_shown) ld.contentful_ms = t -| load_t0;
    };
}

fn highlightsNow() []const web.paint.Highlight {
    var n: usize = 0;
    for (page.matches[0..page.n_matches], 0..) |m, i| {
        paint_highlights[n] = m;
        paint_highlights[n].color = if (i == page.match_index) 0xff9a00 else 0xffe066;
        n += 1;
    }
    n += selectionHighlights(paint_highlights[n..]);
    return paint_highlights[0..n];
}

fn scrollTo(y_in: f64) bool {
    // Whole pixels: a scroll moves rows, and a band painted at a
    // fraction would sit a row off the rows it joins.
    const max_y = @floor(@max(0, page.extent - @as(f64, @floatFromInt(vh))));
    const y = @floor(@min(max_y, @max(0, y_in)));
    if (y == page.scroll_y) return false;
    page.scroll_y = y;
    frames.root_scroll = y;
    releaseLazyFrames();
    observers_owed = true;
    return true;
}

// ------------------------------------------------------- geometry help

/// The element's rect in document pixels: its box, or the union of its
/// fragments for an inline one.
fn nodeRect(id: dom.NodeId) ?[4]f64 {
    const l = page.layout orelse return null;
    return nodeRectIn(l, id, page.scroll_y);
}

/// `nodeRect` in layout `l` scrolled by `scroll_y` (a frame's).
fn nodeRectIn(l: *const web.layout.Layout, id: dom.NodeId, scroll_y: f64) ?[4]f64 {
    var have = false;
    var r: [4]f64 = .{ 0, 0, 0, 0 };
    for (0..l.boxes.len) |i| {
        const b = l.boxes.get(i);
        if (b.node != id) continue;
        switch (b.kind) {
            .inline_box, .text => {
                for (0..l.fragments.len) |fi| {
                    const f = l.fragments.get(fi);
                    if (f.dead) continue;
                    if (f.box != @as(web.layout.BoxId, @intCast(i))) continue;
                    r = if (have) union4(r, .{ f.x, f.y, f.w, f.h }) else .{ f.x, f.y, f.w, f.h };
                    have = true;
                }
                // An inline broken by blocks holds them too.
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
        t[1] += web.layout.flowOffset(l, @intCast(i), scroll_y);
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

fn hitNode(x: u64, y: u64) ?dom.NodeId {
    const l = page.layout orelse return null;
    return web.layout.hitTest(l, @floatFromInt(x), @as(f64, @floatFromInt(y)) + page.scroll_y, page.scroll_y);
}

/// The text fragment under a viewport point, else the nearest by line.
fn hitFragment(x: u64, y: u64) ?usize {
    const l = page.layout orelse return null;
    const fx: f64 = @floatFromInt(x);
    const fy = @as(f64, @floatFromInt(y)) + page.scroll_y;
    var best: ?usize = null;
    var best_d: f64 = 1e18;
    for (0..l.fragments.len) |i| {
        const f = l.fragments.get(i);
        if (f.dead) continue;
        if (f.kind != .text or l.get(f.box).generated) continue;
        const dx = if (fx < f.x) f.x - fx else if (fx > f.x + f.w) fx - (f.x + f.w) else 0;
        const dy = if (fy < f.y) f.y - fy else if (fy > f.y + f.h) fy - (f.y + f.h) else 0;
        const d = dy * 1000 + dx;
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

fn linkOf(start: dom.NodeId) ?[]const u8 {
    const doc = page.doc orelse return null;
    var id = start;
    while (true) {
        if (doc.isHtml(id, "a")) if (doc.getAttr(id, "href")) |href| {
            const base = &(page.base orelse return null);
            const u = web.url.resolve(arena(), href, base) catch return null;
            return u.href(arena()) catch outOfMemory();
        };
        // Up the flat tree: a link in a shadow tree wraps what a slot
        // shows there.
        id = doc.flatParent(id) orelse return null;
    }
}

fn linkAt(x: u64, y: u64) ?[]const u8 {
    return linkOf(hitNode(x, y) orelse return null);
}

// ------------------------------------------------------------- focus

fn isFocusable(doc: *const dom.Document, id: dom.NodeId) bool {
    if (doc.get(id).kind != .element) return false;
    if (doc.isHtml(id, "a")) return doc.hasAttr(id, "href");
    return web.paint.controlOf(doc, id) != null;
}

fn kindName(doc: *const dom.Document, id: dom.NodeId) []const u8 {
    if (doc.isHtml(id, "a")) return "link";
    return if (web.paint.controlOf(doc, id)) |k| @tagName(k) else "element";
}

/// Move focus to the next (or previous) focusable in document order,
/// wrapping around.
fn moveFocus(backwards: bool) void {
    const doc = page.doc orelse return;
    // In document order, a frame's focusables where its element is (HTML
    // §6.6.3's sequential navigation goes into a frame's document and out).
    var list: [512]FocusStop = undefined;
    var n: usize = 0;
    focusStops(doc, 0, page.layout, &list, &n, 0);
    if (n == 0) return;
    var at: ?usize = null;
    if (ffocus()) |f| for (list[0..n], 0..) |s, i| if (s.node == f and s.di == focus_di) {
        at = i;
    };
    const next = if (at) |i| (if (backwards) (i + n - 1) % n else (i + 1) % n) else (if (backwards) n - 1 else 0);
    const s = list[next];
    if (s.di == 0) {
        leaveFrameFocus();
        setFocus(s.node, true);
    } else focusFrame(s.di, s.node, true);
}

const FocusStop = struct { di: u32, node: dom.NodeId };

/// The focusable elements of document `di` that have a box in its layout
/// `l`, in tree order, a shown frame's own where its element is.
fn focusStops(doc: *const dom.Document, di: u32, l: ?*const web.layout.Layout, list: []FocusStop, n: *usize, depth: u32) void {
    const lay = l orelse return;
    var w = doc.walk(dom.document_id);
    while (w.next()) |id| {
        if (n.* == list.len) return;
        if (doc.get(id).kind != .element) continue;
        if (doc.isHtml(id, "iframe") and scripts_up and depth < web.frameview.max_depth) {
            if (frames.find(doc, id)) |v| if (v.l) |fl| {
                focusStops(scripts.docAt(v.di), v.di, fl, list, n, depth + 1);
                continue;
            };
        }
        if (isFocusable(doc, id) and nodeRectIn(lay, id, 0) != null) {
            list[n.*] = .{ .di = di, .node = id };
            n.* += 1;
        }
    }
}

/// Focus moves to `target` (none: away). A field reached by the
/// keyboard has its text selected, as browsers do; one clicked gets
/// its caret from the pointer (`fieldPress`).
/// The user moved the focus (a press, Tab): the chrome follows, and the
/// page's scripts hear blur and focus (`moveFocus`); a listener that
/// moves it again is `scriptFocused`.
fn setFocus(target: ?dom.NodeId, select_all: bool) void {
    showFocus(target, select_all);
    if (scripts_up) {
        scripts.moveFocus(target);
        afterScript();
    }
}

/// A script moved the focus (`el.focus()`, `el.blur()`): the page has
/// fired its events; the caret and the window follow.
fn scriptFocused(_: *anyopaque, id: ?dom.NodeId) void {
    if (scripts.cur != 0) {
        // A frame's script moved its own focus: shown when the user's
        // focus is in that frame.
        if (scripts.cur != focus_di) return;
        frames.focus = id;
        showFrameFocus(id, false);
        return;
    }
    // The page's script moved the focus: out of any frame.
    if (focus_di != 0) {
        focus_di = 0;
        frames.focus_di = 0;
        frames.focus = null;
        scripts.inputTo(0);
    }
    showFocus(id, false);
}

/// The focus is on `target` now: the field's editor, the scroll that
/// keeps it in view, the window's focus event.
fn showFocus(target: ?dom.NodeId, select_all: bool) void {
    page.focus = target;
    const doc = page.doc orelse return;
    var name: []const u8 = "";
    var rect: u64 = 0;
    field_node = null;
    if (target) |id| {
        if (fieldKind(id) != null) {
            fieldSync(id);
            if (select_all) field.apply(.select_all);
            caret_on = true;
            caret_turned_ms = usys.nowMs();
        }
        name = kindName(doc, id);
        if (doc.getAttr(id, "name")) |nm| name = nm;
        if (nodeRect(id)) |r| {
            // Keep it in view.
            if (r[1] + r[3] > page.scroll_y + @as(f64, @floatFromInt(vh))) _ = scrollTo(r[1] + r[3] - @as(f64, @floatFromInt(vh)) + 8);
            if (r[1] < page.scroll_y) _ = scrollTo(r[1] - 8);
            const vy = r[1] - page.scroll_y;
            rect = wire.packRect(@intFromFloat(@max(0, r[0])), @intFromFloat(@max(0, vy)), @intFromFloat(@max(0, r[2])), @intFromFloat(@max(0, r[3])));
            var line: [160]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: focus {s} at {d},{d} size {d}x{d}", .{ name, @as(i64, @intFromFloat(r[0])), @as(i64, @intFromFloat(vy)), @as(i64, @intFromFloat(r[2])), @as(i64, @intFromFloat(r[3])) }) catch "webpage: focus");
        }
    }
    const n = @min(name.len, data_len);
    @memcpy(data[0..n], name[0..n]);
    event(.focus, n, rect);
    paintAll();
    scheduleWake();
}

// -------------------------------------------------------------- forms

fn setValue(id: dom.NodeId, value: []const u8) void {
    const doc = fdoc() orelse return;
    if (focus_di != 0) scripts.markFrameChanged(focus_di);
    // The control's own value (it keeps a copy); its `value` attribute
    // stays the default a script may rewrite.
    doc.setControlValue(id, value) catch outOfMemory();
}

// ------------------------------------------------------------- fields
//
// A text control is edited by the chrome's rules (lib/ui/text.zig: the
// caret and the selection, the word and line motions, the Emacs kill
// ring, undo) with the chrome's key table (user/textkeys.zig), so
// Ctrl-W kills a word here as in the address bar. Before 2026-10-09 a
// field appended bytes and took Backspace, and showed no caret.

/// The field being edited: the focused text control's value, seeded
/// from the DOM when the focus lands and written back after every edit.
/// 2 KB: a query, a message, a comment.
const FieldEditor = ui.text.EditorOf(2048);
var field: FieldEditor = .{};
/// The node the editor's text belongs to (none: no field is edited).
var field_node: ?dom.NodeId = null;
/// How far the field's text is scrolled left, in pixels, so the caret
/// stays in its box (the painter draws where this says).
var field_shift: f64 = 0;
/// The caret blinks: shown or hidden now, and when it last turned.
var caret_on: bool = true;
var caret_turned_ms: u64 = 0;
const blink_ms: u64 = 530;
/// A drag in the field moves the selection's end with the pointer.
var field_drag: bool = false;
/// Clicks in a row on one field: a second selects the word, a third
/// the line.
/// The last click the page's scripts heard, for a double click's count
/// (`clickCounted`, `dblclick`).
var last_click: ?dom.NodeId = null;
var last_click_ms: u64 = 0;
var last_click_count: u32 = 0;
var click_ms: u64 = 0;
var click_node: ?dom.NodeId = null;
var click_count: u32 = 0;
const multi_click_ms: u64 = 450;
/// A password's text as painted: dots.
const field_dots: [256]u8 = @splat('*');

/// The control, if `id` is a text control (a field, a password, a
/// textarea).
fn fieldKind(id: dom.NodeId) ?web.paint.Control {
    const doc = fdoc() orelse return null;
    if (id >= doc.nodes.len) return null;
    const k = web.paint.controlOf(doc, id) orelse return null;
    return if (k == .text or k == .password or k == .textarea) k else null;
}

/// The focused element, if it is a field.
fn focusedField() ?dom.NodeId {
    const f = ffocus() orelse return null;
    if (fieldKind(f) == null) return null;
    return f;
}

/// The field's value as the DOM has it.
fn fieldValue(id: dom.NodeId) []const u8 {
    const doc = fdoc() orelse return "";
    return doc.controlValue(id) orelse (if (doc.isHtml(id, "textarea")) (doc.textContent(id, arena()) catch "") else "");
}

/// Bring the editor to the field: seeded from the DOM when the field is
/// new to it or a script changed the value behind it (the caret goes
/// to the end then).
fn fieldSync(id: dom.NodeId) void {
    const value = fieldValue(id);
    if (field_node == id and std.mem.eql(u8, value, field.buf[0..field.len])) return;
    const kind = fieldKind(id) orelse return;
    field = .{ .multiline = kind == .textarea };
    field.seed(value);
    field_node = id;
    field_shift = 0;
    // The caret steps the clusters the field's font draws (a password's
    // dots are each their own).
    if (kind != .password) field.clusters = .{ .ctx = @ptrCast(&field_node), .stops = fieldClusterStops };
    // Left and Right move on screen across right-to-left text.
    if (kind != .password) field.visual = .{ .ctx = @ptrCast(&field_node), .line = fieldVisualLine };
}

/// The focused field's text as a bidi line (`paint.fieldVisual`).
fn fieldVisualLine(_: *anyopaque, text: []const u8, out: []mosslib.textrun.Cell) mosslib.textrun.Visual {
    const l = flay() orelse return .{ .cells = out[0..0] };
    const id = field_node orelse return .{ .cells = out[0..0] };
    const bid = boxOfNode(l, id) orelse return .{ .cells = out[0..0] };
    const st = l.get(bid).style;
    const dir = web.paint.fieldDirection(st);
    if (!web.paint.fieldNeedsBidi(text, dir)) return .{ .cells = out[0..0], .len = text.len };
    return web.paint.fieldVisual(l.fonts, web.layout.fontOf(st), text, dir, out);
}

/// The focused field's editor's cluster steps: its font's stops.
fn fieldClusterStops(_: *anyopaque, text: []const u8, out: []mosslib.textrun.Stop) []const mosslib.textrun.Stop {
    const l = flay() orelse return out[0..0];
    const id = field_node orelse return out[0..0];
    const bid = boxOfNode(l, id) orelse return out[0..0];
    return l.fonts.stops(web.layout.fontOf(l.get(bid).style), text, out).list;
}

/// The cluster stops of the focused field's text as painted.
fn fieldStops(l: *const web.layout.Layout, fnt: web.layout.Font, out: []mosslib.textrun.Stop) mosslib.textrun.Stops {
    const shown = fieldShown();
    return l.fonts.stops(fnt, shown[0..web.paint.fieldCut(shown)], out);
}

/// The field's text as painted (a password's is dots).
fn fieldShown() []const u8 {
    const id = field_node orelse return "";
    if (fieldKind(id) == .password) return field_dots[0..@min(field.len, field_dots.len)];
    return field.buf[0..field.len];
}

/// Write the editor's text back into the DOM when it changed, and tell
/// the page's scripts (`input`).
fn fieldCommit(id: dom.NodeId) void {
    if (std.mem.eql(u8, fieldValue(id), field.buf[0..field.len])) return;
    setValue(id, field.buf[0..field.len]);
    if (scripts_up) {
        if (input_kind) |kind| scripts.fireTextInput(id, input_text[0..input_text_len], kind) else scripts.fireInput(id);
        afterScript();
    }
}

/// After an edit or a caret move: the caret shows solid again, the
/// field is painted, and the blink is rescheduled.
fn fieldChanged(id: dom.NodeId) void {
    caret_on = true;
    caret_turned_ms = usys.nowMs();
    fieldCommit(id);
    paintField(id);
    scheduleWake();
}

/// A key in the focused field. True when the field took it: Enter
/// submits (a textarea takes a newline), Copy and Cut send the selection
/// to the window for the clipboard (never a password's), the rest is
/// the editor's table.
fn fieldKey(id: dom.NodeId, ch: u8, cp: u21) bool {
    fieldSync(id);
    click_node = null; // a key between clicks: the next click is a first
    if (ch == '\n') {
        if (field.multiline) {
            field.paste("\n");
            fieldChanged(id);
        } else {
            // Enter commits the field (`change`), then submits its form.
            if (scripts_up) {
                scripts.commitField(id);
                afterScript();
            }
            activateIn(focus_di, id, true);
        }
        return true;
    }
    if (textkeys.isClipboardKey(ch)) {
        if (textkeys.isPasteKey(ch)) return true; // the window sends `paste` with the text
        if (field.low() == field.high() or fieldKind(id) == .password) return true;
        const n = @min(field.high() - field.low(), data_len);
        @memcpy(data[0..n], field.buf[field.low()..][0..n]);
        event(.selection, n, 1);
        if (textkeys.isCutKey(ch)) {
            field.apply(.backspace);
            fieldChanged(id);
        }
        return true;
    }
    const cmd = textkeys.textCommand(ch, cp) orelse return false;
    field.apply(cmd);
    fieldChanged(id);
    return true;
}

/// The window's paste: its clipboard's text into the focused field.
fn pasteText(text: []const u8) void {
    const id = focusedField() orelse return;
    fieldSync(id);
    field.paste(text);
    fieldChanged(id);
}

/// A press in a field: it takes the focus, and the caret goes to the
/// code-point boundary nearest the pointer; a second click in a row
/// selects the word there, a third the line; a drag from the first
/// extends the selection.
fn fieldPress(id: dom.NodeId, x: u64) void {
    if (focus_di == 0 and page.focus != id) setFocus(id, false);
    fieldSync(id);
    const now = usys.nowMs();
    click_count = if (click_node == id and now - click_ms < multi_click_ms) click_count + 1 else 1;
    click_node = id;
    click_ms = now;
    const pos = fieldPosAt(id, x);
    switch (click_count) {
        1 => field.moveCaret(pos, false),
        2 => field.selectWordAt(pos.offset),
        else => field.selectLine(),
    }
    field_drag = click_count == 1;
    fieldChanged(id);
}

/// Where in the field's value a viewport x falls: the caret nearest to
/// it, measured with the field's font — on a bidi line, the display edge
/// nearest and the caret drawn there (its bias says which side of a
/// direction boundary).
fn fieldPosAt(id: dom.NodeId, x_view: u64) mosslib.textrun.Caret {
    const end: mosslib.textrun.Caret = .{ .offset = field.len, .bias = .prev };
    const l = flay() orelse return end;
    // In a frame: from its viewport's left.
    const x: u64 = if (focus_di == 0) x_view else @intFromFloat(@max(0, @as(f64, @floatFromInt(x_view)) - focusOrigin()[0]));
    const bid = boxOfNode(l, id) orelse return end;
    const b = l.get(bid);
    const fnt = web.layout.fontOf(b.style);
    const cx = b.x + b.border[3] + b.padding[3];
    const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
    const shown = fieldShown();
    const dir = web.paint.fieldDirection(b.style);
    if (fieldKind(id) != .password and web.paint.fieldNeedsBidi(shown, dir)) return fieldBidiHit(l, fnt, shown, dir, cx, cw, @floatFromInt(x));
    const target = @as(f64, @floatFromInt(x)) - cx + field_shift;
    // The nearest cluster stop of the value as painted.
    var st: [web.paint.field_stops]mosslib.textrun.Stop = undefined;
    return .{ .offset = fieldStops(l, fnt, &st).hit(@floatCast(target)) };
}

noinline fn fieldBidiHit(l: *const web.layout.Layout, fnt: web.layout.Font, shown: []const u8, dir: mosslib.bidi.Direction, cx: f64, cw: f64, x: f64) mosslib.textrun.Caret {
    var cells: [web.paint.field_stops]mosslib.textrun.Cell = undefined;
    const v = web.paint.fieldVisual(l.fonts, fnt, shown, dir, &cells);
    const origin = web.paint.fieldOrigin(v, cx, cw) - field_shift;
    return v.hit(@floatCast(x - origin));
}

/// The caret's x from the field's content box left, on a bidi line, and
/// the shift that keeps it inside (a right-to-left line scrolls the
/// other way: its shift is never above 0).
noinline fn fieldBidiCaret(l: *const web.layout.Layout, fnt: web.layout.Font, shown: []const u8, dir: mosslib.bidi.Direction, cx: f64, cw: f64) void {
    var cells: [web.paint.field_stops]mosslib.textrun.Cell = undefined;
    const v = web.paint.fieldVisual(l.fonts, fnt, shown, dir, &cells);
    const bar: f64 = 2;
    const at = web.paint.fieldOrigin(v, cx, cw) - field_shift + v.x(.{ .offset = field.cursor, .bias = field.bias });
    if (at > cx + cw - bar) field_shift += at - (cx + cw - bar);
    if (at < cx) field_shift -= cx - at;
    field_shift = if (v.rtl) @min(0, field_shift) else @max(0, field_shift);
}

/// The painter's view of the editor, for the focused field — with its
/// text scrolled so the caret is in the box.
fn caretOpts() ?web.paint.Caret {
    const id = focusedField() orelse return null;
    if (field_node != id) return null;
    if (flay()) |l| if (boxOfNode(l, id)) |bid| {
        const b = l.get(bid);
        const fnt = web.layout.fontOf(b.style);
        const cw = b.w - b.border[1] - b.border[3] - b.padding[1] - b.padding[3];
        const shown = fieldShown();
        const dir = web.paint.fieldDirection(b.style);
        if (fieldKind(id) != .password and web.paint.fieldNeedsBidi(shown, dir)) {
            fieldBidiCaret(l, fnt, shown, dir, b.x + b.border[3] + b.padding[3], cw);
        } else {
            var st: [web.paint.field_stops]mosslib.textrun.Stop = undefined;
            const at: f64 = fieldStops(l, fnt, &st).x(field.cursor);
            const bar: f64 = 2;
            if (at - field_shift > cw - bar) field_shift = at - (cw - bar);
            if (at - field_shift < 0) field_shift = at;
            field_shift = @max(0, field_shift);
        }
    };
    return .{ .node = id, .lo = field.low(), .hi = field.high(), .cursor = field.cursor, .bias = field.bias, .shift = field_shift, .shown = caret_on };
}

/// Paint the field's box in place: into the frame the window shows,
/// which a caret's blink may do (no white fill precedes it, and a blit
/// landing mid-way shows a bar half-drawn for one frame at worst). The
/// other buffer would cost a copy of the whole frame every half second.
fn paintField(id: dom.NodeId) void {
    const l = page.layout orelse return;
    if (!has_pixels) return;
    const fl = flay() orelse return;
    const bid = boxOfNode(fl, id) orelse return paintAll();
    const b = fl.get(bid);
    // In a frame: where its viewport is, and only inside it.
    const o = focusOrigin();
    const y0 = o[1] + b.y - focusScroll();
    const bx = o[0] + b.x;
    var x0 = @max(0, @floor(bx - 2));
    var x1 = @min(@as(f64, @floatFromInt(vw)), @ceil(bx + b.w + 2));
    var ry0 = @max(0, @floor(y0 - 2));
    var ry1 = @min(@as(f64, @floatFromInt(vh)), @ceil(y0 + b.h + 2));
    if (focus_di != 0) if (frames.ofDoc(focus_di)) |v| if (frames.rootRect(v)) |rr| {
        x0 = @max(x0, @floor(rr[0]));
        x1 = @min(x1, @ceil(rr[0] + rr[2]));
        ry0 = @max(ry0, @floor(rr[1] - page.scroll_y));
        ry1 = @min(ry1, @ceil(rr[1] + rr[3] - page.scroll_y));
    };
    if (x1 <= x0 or ry1 <= ry0) return;
    const t_paint = usys.nowMs();
    defer last_paint_ms = usys.nowMs() - t_paint;
    var canvas = ui.Canvas.init(shownBuffer(), vw, vh);
    canvas.clip_x0 = @intFromFloat(x0);
    canvas.clip_x1 = @intFromFloat(x1);
    canvas.clip_y0 = @intFromFloat(ry0);
    canvas.clip_y1 = @intFromFloat(ry1);
    canvas.fillRect(canvas.clip_x0, canvas.clip_y0, canvas.clip_x1 - canvas.clip_x0, canvas.clip_y1 - canvas.clip_y0, 0xffffff);
    web.paint.paintWith(l, &canvas, page.scroll_y, paintOpts()) catch outOfMemory();
    // The shown frame again, as it is now: no flip.
    event(.commit, shared.packPair(front, 0), shared.packPair(@intCast(vw), @intCast(vh)));
}

fn toggle(id: dom.NodeId) void {
    toggleRaw(id);
    if (scripts_up) {
        scripts.fireChange(id);
        afterScript();
    }
}

fn toggleRaw(id: dom.NodeId) void {
    const doc = page.doc orelse return;
    const kind = web.paint.controlOf(doc, id) orelse return;
    switch (kind) {
        .checkbox => doc.setChecked(id, !doc.isChecked(id)),
        .radio => {
            // One of a name: the others of the group let go.
            const name = doc.getAttr(id, "name") orelse "";
            var w = doc.walk(dom.document_id);
            while (w.next()) |o| if (o != id and doc.isHtml(o, "input") and std.mem.eql(u8, doc.getAttr(o, "name") orelse "", name)) doc.setChecked(o, false);
            doc.setChecked(id, true);
        },
        .select => {
            // Cycle the chosen option (no popup here).
            var first: ?dom.NodeId = null;
            var chosen: ?dom.NodeId = null;
            var next: ?dom.NodeId = null;
            var take_next = false;
            var w = doc.walk(id);
            while (w.next()) |o| if (doc.isHtml(o, "option")) {
                if (first == null) first = o;
                if (take_next and next == null) next = o;
                if (doc.hasAttr(o, "selected")) {
                    chosen = o;
                    take_next = true;
                }
            };
            if (chosen) |c| doc.removeAttr(c, "selected");
            const pick = next orelse first orelse return;
            doc.setAttr(pick, "selected", "") catch outOfMemory();
        },
        else => return,
    }
    relayout(false);
}

fn urlEncode(out: *std.ArrayList(u8), s: []const u8) void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            out.append(arena(), c) catch outOfMemory();
        } else if (c == ' ') {
            out.append(arena(), '+') catch outOfMemory();
        } else {
            out.print(arena(), "%{X:0>2}", .{c}) catch outOfMemory();
        }
    }
}

fn addPair(out: *std.ArrayList(u8), name: []const u8, value: []const u8) void {
    if (out.items.len > 0) out.append(arena(), '&') catch outOfMemory();
    urlEncode(out, name);
    out.append(arena(), '=') catch outOfMemory();
    urlEncode(out, value);
}

/// Submit the form holding `from` (the activated control): its
/// successful controls form-urlencoded, sent with the form's method to
/// its action.
fn submitForm(from: dom.NodeId) void {
    const doc = page.doc orelse return;
    var form: ?dom.NodeId = null;
    var id: ?dom.NodeId = from;
    while (id) |i| : (id = doc.get(i).parent) if (doc.isHtml(i, "form")) {
        form = i;
        break;
    };
    const f = form orelse return;
    // The script sees `submit` first; a listener may prevent it.
    if (scripts_up) {
        const go_on = scripts.fireSubmit(f);
        afterScript();
        if (!go_on) return;
    }
    submitFormOf(f, from);
}

/// Submit form `f`: its successful controls form-urlencoded, sent with
/// the form's method to its action. `submitter` is the button that did
/// it (its name and value count), null for a script's `submit()`.
fn submitFormOf(f: dom.NodeId, submitter: ?dom.NodeId) void {
    const doc = page.doc orelse return;
    const query = formQuery(doc, f, submitter);
    const method = doc.getAttr(f, "method") orelse "get";
    const post = std.ascii.eqlIgnoreCase(method, "post");
    const base = &(page.base orelse return);
    const action_text = doc.getAttr(f, "action") orelse "";
    var action = web.url.resolve(arena(), action_text, base) catch return;
    if (!post) {
        action.query = query.items;
        action.fragment = null;
    }
    const target = action.href(arena()) catch outOfMemory();
    var line: [1024]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: form submits {s} to {s}", .{ if (post) "POST" else "GET", target[0..@min(target.len, 180)] }) catch "webpage: form submits");
    go(target, post, if (post) query.items else "");
}

/// Form `f`'s successful controls in document `doc`, form-urlencoded
/// (`submitter`, the button that did it, counts).
fn formQuery(doc: *const dom.Document, f: dom.NodeId, submitter: ?dom.NodeId) std.ArrayList(u8) {
    var query: std.ArrayList(u8) = .empty;
    var w = doc.walk(f);
    while (w.next()) |c| {
        const name = doc.getAttr(c, "name") orelse continue;
        if (name.len == 0) continue;
        if (doc.isHtml(c, "input")) {
            const t = doc.getAttr(c, "type") orelse "text";
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(t, "checkbox") or eq(t, "radio")) {
                if (doc.isChecked(c)) addPair(&query, name, doc.getAttr(c, "value") orelse "on");
            } else if (eq(t, "submit") or eq(t, "button") or eq(t, "reset")) {
                if (submitter == c) addPair(&query, name, doc.getAttr(c, "value") orelse "");
            } else addPair(&query, name, doc.controlValue(c) orelse "");
        } else if (doc.isHtml(c, "textarea")) {
            addPair(&query, name, doc.controlValue(c) orelse (doc.textContent(c, arena()) catch ""));
        } else if (doc.isHtml(c, "select")) {
            var chosen: ?dom.NodeId = null;
            var first: ?dom.NodeId = null;
            var ow = doc.walk(c);
            while (ow.next()) |o| if (doc.isHtml(o, "option")) {
                if (first == null) first = o;
                if (doc.hasAttr(o, "selected")) chosen = o;
            };
            if (chosen orelse first) |o| addPair(&query, name, doc.getAttr(o, "value") orelse web.paint.selectedOption(doc, c));
        } else if (doc.isHtml(c, "button") and submitter == c) {
            addPair(&query, name, doc.getAttr(c, "value") orelse "");
        }
    }
    return query;
}

/// A control or link of document `di` activated (0: the page's own).
fn activateIn(di: u32, id: dom.NodeId, from_keyboard: bool) void {
    if (di == 0) return activate(id, from_keyboard);
    frameActivate(di, id, from_keyboard);
}

/// A control or link activated (a click, Enter, Space).
fn activate(id: dom.NodeId, from_keyboard: bool) void {
    const doc = page.doc orelse return;
    if (linkOf(id)) |link| {
        {
            var line: [1024]u8 = undefined;
            _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: link activated: {s}", .{link[0..@min(link.len, 180)]}) catch "webpage: link activated");
        }
        // A fragment of this document is the page's to follow: its URL,
        // its history entry, `popstate` and `hashchange` — not a load
        // (a TodoMVC filter link reloaded the app and lost its list).
        // (A script's `a.click()` waits for the script to end:
        // `runPendingNavigation` asks the same.)
        if (scripts_up and !from_script and scripts.followFragment(link)) {
            afterScript();
            return;
        }
        go(link, false, "");
        return;
    }
    const kind = web.paint.controlOf(doc, id) orelse return;
    switch (kind) {
        // With scripts a box is the page's to toggle (`Page.click`
        // toggles it before its listeners hear the click); a key's
        // activation is a click.
        .checkbox, .radio => if (!scripts_up) toggleRaw(id) else if (from_keyboard) {
            _ = scripts.click(id);
            afterScript();
        },
        .select => toggle(id),
        .button => {
            const t = doc.getAttr(id, "type") orelse (if (doc.isHtml(id, "button")) "submit" else "submit");
            if (std.ascii.eqlIgnoreCase(t, "reset") or std.ascii.eqlIgnoreCase(t, "button")) return;
            submitForm(id);
        },
        .text, .password => if (from_keyboard) submitForm(id),
        .textarea => {},
    }
}

/// The page's key codes (`shared.keyboard`'s above 127) as the DOM
/// names them; a plain byte is the library's.
fn keyInfo(ch: u8) script.KeyInfo {
    const kb = shared.keyboard;
    return switch (ch) {
        kb.back_tab => script.keyNamed("Tab", 9, true),
        kb.up => script.keyNamed("ArrowUp", 38, false),
        kb.down => script.keyNamed("ArrowDown", 40, false),
        kb.left => script.keyNamed("ArrowLeft", 37, false),
        kb.right => script.keyNamed("ArrowRight", 39, false),
        kb.home => script.keyNamed("Home", 36, false),
        kb.end => script.keyNamed("End", 35, false),
        kb.delete => script.keyNamed("Delete", 46, false),
        0x1e => script.keyNamed("PageUp", 33, false),
        0x1f => script.keyNamed("PageDown", 34, false),
        else => script.keyFromByte(ch),
    };
}

fn key(ch: u8, cp: u21) void {
    if (page.doc == null) return;
    // The script sees the key first: a listener that prevents the
    // default keeps it from typing, moving focus or scrolling.
    if (scripts_up) {
        const go_on = scripts.fireKey(ffocus(), keyInfo(ch));
        afterScript();
        if (!go_on) return;
    }
    keyDefault(ch, cp);
}

/// Each physical key's press word while it is down (by its evdev code),
/// so its keyup says what its keydown said and a release whose press
/// this page never had (the key that moved the focus here) is no keyup.
var held: [web.keys.max_code]u64 = @splat(0);

// The web library reads the word without the seat's module: what it
// decodes and names must be what the seat packs.
comptime {
    const S = shared.keyboard.keymap;
    const W = web.keys;
    const sample = (S.Event{ .cp = 0xe9, .action = S.action.left, .code = 300, .mods = .{ .shift = true, .level3 = true, .num = true }, .phase = .repeat, .dead_pending = true, .composed = true }).pack();
    const read_back = W.Event.unpack(sample);
    if (read_back.cp != 0xe9 or read_back.action != S.action.left or read_back.code != 300 or !read_back.mods.shift or !read_back.mods.level3 or !read_back.mods.num or read_back.mods.ctrl or read_back.phase != .repeat or !read_back.dead_pending or !read_back.composed) @compileError("lib/web/keys.zig reads the key event word otherwise than lib/keymap.zig packs it");
    for (.{ "back_tab", "home", "end", "delete", "up", "down", "left", "right", "doc_home", "doc_end", "page_up", "page_down" }) |n| {
        if (@field(W.action, n) != @field(S.action, n)) @compileError("lib/web/keys.zig's action " ++ n ++ " is not the seat's");
    }
    for (.{ "esc", "backspace", "tab", "enter", "lctrl", "lshift", "rshift", "lalt", "space", "caps", "num", "scroll", "kp_enter", "rctrl", "ralt", "lmeta", "rmeta", "menu" }) |n| {
        if (@field(W.code, n) != @field(S.code, n)) @compileError("lib/web/keys.zig's key " ++ n ++ " is not the seat's");
    }
}

/// A key from a window that has the whole key event word (every window
/// on a seat with a keyboard service): UI Events' order. keydown on a
/// press and on each repeat (`repeat` true), keypress for a key that
/// types a character, then for text in a field `beforeinput` (prevented:
/// nothing is put in) and, once the value changed, `input` with the
/// text as `data`; keyup when the key comes up. A modifier alone and a
/// dead key still pending are keydown and keyup only. A password field
/// is the page's own, and gets the same events. `isComposing` is always
/// false: no input method composes here yet.
fn keyWord(ch: u8, cp: u21, w: u64) void {
    if (w == 0) return key(ch, cp);
    if (page.doc == null) return;
    const e = shared.keyboard.Event.unpack(w);
    const at: usize = e.code;
    if (at >= held.len) return key(ch, cp);
    var buf: web.keys.KeyText = undefined;
    if (e.phase == .release) {
        const press = held[at];
        if (press == 0) return;
        held[at] = 0;
        if (scripts_up) {
            scripts.fireKeyUp(ffocus(), web.keys.releaseOf(press, w, &buf));
            afterScript();
        }
        return;
    }
    if (e.phase == .press or held[at] == 0) held[at] = w;
    const k = web.keys.fromWord(w, &buf);
    if (scripts_up) {
        const go_on = scripts.fireKeyDown(ffocus(), k);
        afterScript();
        if (!go_on) return;
    }
    if (ch == 0 and cp == 0) return; // a modifier alone, a dead key pending
    if (e.text() != null) if (ffocus()) |f| if (fieldKind(f) != null and scripts_up) {
        if (!scripts.fireBeforeInput(f, k.key, "insertText")) {
            afterScript();
            return;
        }
        afterScript();
        // The `input` that follows the edit carries the text.
        input_text_len = @min(k.key.len, input_text.len);
        @memcpy(input_text[0..input_text_len], k.key[0..input_text_len]);
        input_kind = "insertText";
    };
    keyDefault(ch, cp);
    input_kind = null;
}

/// What the next `input` says it was (`fieldCommit`): set by a typed
/// character for the edit it makes, null for any other edit (a plain
/// `input`, as before).
var input_kind: ?[]const u8 = null;
var input_text: [4]u8 = undefined;
var input_text_len: usize = 0;

/// What a key does when the page's scripts let it.
fn keyDefault(ch: u8, cp: u21) void {
    const kb = shared.keyboard;
    switch (ch) {
        '\t' => return moveFocus(false),
        kb.back_tab => return moveFocus(true),
        else => {},
    }
    if (ffocus()) |f| {
        if (fieldKind(f) != null) {
            if (fieldKey(f, ch, cp)) return;
        } else if (ch == '\n' or ch == ' ') {
            activateIn(focus_di, f, true);
            return;
        }
    }
    // Focus in a frame that scrolls: the frame takes the scrolling keys
    // first, what it cannot take goes to the page.
    if (focus_di != 0) if (frames.ofDoc(focus_di)) |v| if (v.maxScrollX() > 0 and (ch == kb.left or ch == kb.right)) {
        // Across: the frame's viewport (the page has no scroll across).
        _ = frames.scrollByX(&scripts, v, if (ch == kb.left) -40 else 40, zoomScale());
        takeFrameDamage();
        paintFrameDamage();
        return;
    };
    if (focus_di != 0) if (frames.ofDoc(focus_di)) |v| if (v.maxScroll() > 0) {
        const fh = v.h;
        const want: ?f64 = switch (ch) {
            kb.up => -40,
            kb.down => 40,
            0x1e => -fh * 0.9,
            0x1f, ' ' => fh * 0.9,
            kb.home => -v.scroll_y,
            kb.end => v.maxScroll() - v.scroll_y,
            else => null,
        };
        if (want) |d| {
            const left = frames.scrollBy(&scripts, v, d, zoomScale());
            takeFrameDamage();
            paintFrameDamage();
            if (left == 0 or ch == kb.home or ch == kb.end) return;
            return scrollBy(left);
        }
    };
    switch (ch) {
        kb.up => scrollBy(-40),
        kb.down => scrollBy(40),
        0x1e => scrollBy(-@as(f64, @floatFromInt(vh)) * 0.9),
        0x1f => scrollBy(@as(f64, @floatFromInt(vh)) * 0.9),
        kb.home => if (scrollTo(0)) paintAll(),
        kb.end => if (scrollTo(page.extent)) paintAll(),
        ' ' => scrollBy(@as(f64, @floatFromInt(vh)) * 0.9),
        else => {},
    }
}

// ---------------------------------------------------------- selection

fn selectionHighlights(out: []web.paint.Highlight) usize {
    const l = page.layout orelse return 0;
    const from = page.sel_from orelse return 0;
    const to = page.sel_to orelse return 0;
    const lo = @min(from, to);
    const hi = @max(from, to);
    var n: usize = 0;
    var i = lo;
    while (i <= hi and i < l.fragments.len and n < out.len) : (i += 1) {
        const f = l.fragments.get(i);
        if (f.kind != .text or f.dead or l.get(f.box).generated) continue;
        out[n] = .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h, .color = 0x3b82f6 };
        n += 1;
    }
    return n;
}

/// The selected text: the fragments between the ends, a space between
/// fragments on one line and a newline across lines.
fn selectionText(out: []u8) usize {
    const l = page.layout orelse return 0;
    const from = page.sel_from orelse return 0;
    const to = page.sel_to orelse return 0;
    const lo = @min(from, to);
    const hi = @max(from, to);
    var n: usize = 0;
    var last_y: ?f64 = null;
    var i = lo;
    while (i <= hi and i < l.fragments.len) : (i += 1) {
        const f = l.fragments.get(i);
        if (f.kind != .text or f.dead or l.get(f.box).generated) continue;
        if (last_y) |ly| {
            const sep: u8 = if (f.y != ly) '\n' else ' ';
            if (n < out.len) {
                out[n] = sep;
                n += 1;
            }
        }
        const take = @min(f.text.len, out.len - n);
        @memcpy(out[n .. n + take], f.text[0..take]);
        n += take;
        last_y = f.y;
    }
    return n;
}

/// A pointer move held back in a scroll: the `idle` after it looks.
var hover_stale = false;

/// What the pointer is over: the hovered element (a restyle when a
/// sheet cares) and the link, told to the app only when it changed.
fn hoverAt(x: u64, y: u64) void {
    const h = frameHit(x, y);
    // Over a frame: the page's hovered element is the frame's element,
    // the frame's own is what is under the pointer in it.
    hoverChanged(if (h.di != 0) frameElementAt(x, y) else h.node);
    frameHover(h);
    const link = (if (h.di != 0) (if (h.node) |n| frameLinkOf(h.di, n) else null) else linkAt(x, y)) orelse "";
    if (std.mem.eql(u8, link, page.hover_buf[0..page.hover_len])) return;
    page.hover_len = @min(link.len, page.hover_buf.len);
    @memcpy(page.hover_buf[0..page.hover_len], link[0..page.hover_len]);
    eventText(.hover, page.hover_buf[0..page.hover_len]);
}

/// What the last press's `:active` restyle cost, for the click's line.
var press_us: u64 = 0;

/// One line a click that reached the page's scripts or took 20 ms or
/// more: the press and the release (each a restyle when the sheets have
/// `:active` rules), the script's listeners (with the storage calls and
/// layouts they made), the restyle the change needed, and the focus and
/// what the element does; and whether it started an animation, whose own
/// line follows when it ends. Wikipedia's portal's language button felt
/// "comically slow" on the board and nothing said where (2026-12-15).
/// An element for the log: `<tag #id>`.
fn describe(doc: *const dom.Document, id: dom.NodeId, buf: []u8) []const u8 {
    const n = doc.get(id);
    const tag = if (n.kind == .element) n.name else "#text";
    const idv: ?[]const u8 = if (n.kind == .element) doc.getAttr(id, "id") else null;
    const idt: []const u8 = idv orelse "";
    const hash: []const u8 = if (idv != null) " #" else "";
    return std.fmt.bufPrint(buf, "<{s}{s}{s}>", .{ tag[0..@min(tag.len, 32)], hash, idt[0..@min(idt.len, 40)] }) catch "<?>";
}

fn sayClick(name: []const u8, release_us: u64, script_us: u64, c0: Costs, t0: u64, running_before: bool) void {
    const total = usSince(t0);
    const d = costs.since(c0);
    if (!scripts_up and total + press_us + release_us < 20_000) return;
    var line: [360]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: click on {s}: press {d} us, release {d}, script {d} ({d} storage calls {d} us, {d} forced layouts {d} us), then {d} us: {d} restyles (sheets {d}, styles {d}, layout {d}, paint {d}); {s}", .{ name[0..@min(name.len, 60)], press_us, release_us, script_us, d.storage, d.storage_us, d.forced, d.forced_us, total -| script_us, d.relayouts, d.sheets_us, d.style_us, d.layout_us, d.paint_us, if (anim.running() and !running_before) "an animation began" else "nothing animates" }) catch "webpage: click");
    press_us = 0;
}

fn pointer(kind: wire.PointerKind, x: u64, y: u64) void {
    page.ptr_x = x;
    page.ptr_y = y;
    // A press that began in a frame is the frame's to the release.
    if (press_di != 0 and kind == .up) return frameRelease(x, y);
    if (press_di != 0 and kind == .move) {
        if (field_drag) if (focusedField()) |id| {
            const pos = fieldPosAt(id, x).offset;
            if (pos != field.cursor) {
                field.move(pos, true);
                fieldChanged(id);
            }
        };
        return;
    }
    if (kind == .down and frames.count() > 0) {
        const h = frameHit(x, y);
        if (h.di != 0) return framePress(h, x, y);
    }
    switch (kind) {
        .move => {
            if (field_drag) {
                if (focusedField()) |id| {
                    const pos = fieldPosAt(id, x).offset;
                    if (pos != field.cursor) {
                        field.move(pos, true);
                        fieldChanged(id);
                    }
                }
                return;
            }
            if (page.dragging) {
                const dx = @as(i64, @intCast(x)) - @as(i64, @intCast(page.press_x));
                const dy = @as(i64, @intCast(y)) - @as(i64, @intCast(page.press_y));
                if (@abs(dx) + @abs(dy) > 3) if (hitFragment(x, y)) |fi| {
                    if (page.sel_to != fi) {
                        page.sel_to = fi;
                        paintAll();
                    }
                };
                return;
            }
            // In a scroll (since its first step, until the `idle` after
            // it) a move only says where the pointer is: a hovered element
            // that changed restyles and lays out the page on a sheet with
            // `:hover` rules, and a link that changed is news the app
            // answers by drawing its window again — on the Pi a hand on
            // the mouse while wheeling made both, dozens of times a
            // gesture. The `idle` finds what the pointer is over once.
            if (scroll_stats.steps > 0) {
                hover_stale = true;
                scroll_stats.moves_held += 1;
                return;
            }
            hoverAt(x, y);
        },
        .down => {
            const t_down = usys.cycles();
            page.pressed = hitNode(x, y);
            page.press_x = x;
            page.press_y = y;
            page.dragging = true;
            activeChanged(page.pressed);
            // The press moves the focus (to what takes it, else away),
            // before the click: a click listener that focuses a field
            // keeps it (HTML's focusing steps run at mousedown in every
            // browser).
            {
                var target: ?dom.NodeId = page.pressed;
                if (page.doc) |doc| {
                    while (target) |t| : (target = doc.flatParent(t)) if (isFocusable(doc, t)) break;
                } else target = null;
                // Out of a frame the focus was in: its element lets go.
                const was_in_frame = focus_di != 0;
                leaveFrameFocus();
                if (target != page.focus or was_in_frame) setFocus(target, false);
            }
            press_us = usSince(t_down);
            const had = page.sel_from != null;
            page.sel_from = null;
            page.sel_to = null;
            if (page.pressed) |hit| if (fieldKind(hit) != null) {
                // A field takes the press: the caret, not a text selection.
                if (had) paintAll();
                fieldPress(hit, x);
                return;
            };
            page.sel_from = hitFragment(x, y);
            if (had) paintAll();
        },
        .up => {
            const t_up = usys.cycles();
            field_drag = false;
            const was = page.pressed;
            page.pressed = null;
            page.dragging = false;
            activeChanged(null);
            const release_us = usSince(t_up);
            if (page.sel_to != null and page.sel_from != null) {
                // A drag: the selection is the news, not a click.
                var text: [2048]u8 = undefined;
                const n = selectionText(&text);
                @memcpy(data[0..n], text[0..n]);
                event(.selection, n, 0);
                return;
            }
            page.sel_from = null;
            const now = hitNode(x, y);
            if (was == null or now == null or was.? != now.?) return;
            const doc = page.doc orelse return;
            // The script sees the click first: a listener that prevents
            // the default keeps the link unfollowed and the box untoggled.
            const c0 = costs;
            const t_script = usys.cycles();
            var script_us: u64 = 0;
            const running_before = anim.running();
            // Named now: the click may load another document.
            var what_buf: [96]u8 = undefined;
            const what = describe(doc, now.?, &what_buf);
            defer sayClick(what, release_us, script_us, c0, t_script, running_before);
            // The second click on the same element in quick succession
            // is a double click: its `detail` says 2, and `dblclick`
            // follows it.
            const t_ms = usys.nowMs();
            const count: u32 = if (last_click == now.? and t_ms -| last_click_ms < multi_click_ms) last_click_count + 1 else 1;
            last_click = now.?;
            last_click_ms = t_ms;
            last_click_count = count;
            if (scripts_up) {
                const go_on = scripts.clickCounted(now.?, count);
                script_us = usSince(t_script);
                afterScript();
                if (!go_on) return;
            }
            // A click acts on what takes the focus (the press focused it).
            var target: ?dom.NodeId = now;
            while (target) |t| : (target = doc.flatParent(t)) if (isFocusable(doc, t)) break;
            if (target) |t| activate(t, false);
            if (count == 2 and scripts_up and page.doc == doc) {
                _ = scripts.dblclick(now.?);
                afterScript();
            }
        },
    }
}

// --------------------------------------------------------------- find

fn collectMatches() void {
    page.n_matches = 0;
    const l = page.layout orelse return;
    const needle = page.findText();
    if (needle.len == 0) return;
    for (0..l.fragments.len) |fi| {
        const f = l.fragments.get(fi);
        if (f.dead) continue;
        if (f.kind != .text or l.get(f.box).generated) continue;
        var start: usize = 0;
        var st: [web.paint.field_stops]mosslib.textrun.Stop = undefined;
        var stops: ?mosslib.textrun.Stops = null;
        while (std.ascii.indexOfIgnoreCasePos(f.text, start, needle)) |at| {
            if (page.n_matches == max_highlights) return;
            var fnt = web.layout.fontOf(l.get(f.box).style);
            // A right-to-left fragment's stops fall: the match is the span
            // between its two edges, whichever is left.
            fnt.rtl = f.level & 1 == 1;
            // The match's edges are the fragment's cluster stops, snapped
            // out to whole clusters (a match ending inside a syllable
            // highlights the syllable).
            const s = stops orelse blk: {
                stops = l.fonts.stops(fnt, f.text[0..web.paint.fieldCut(f.text)], &st);
                break :blk stops.?;
            };
            const hi_at = if (s.isStop(at + needle.len)) at + needle.len else s.next(at + needle.len);
            const x0 = f.x + @min(s.x(at), s.x(hi_at));
            const w = @abs(s.x(hi_at) - s.x(at));
            page.matches[page.n_matches] = .{ .x = x0, .y = f.y, .w = w, .h = f.h, .color = 0xffe066 };
            page.n_matches += 1;
            start = at + needle.len;
        }
    }
}

fn find(text: []const u8, index: u64) void {
    page.find_len = @min(text.len, page.find_buf.len);
    @memcpy(page.find_buf[0..page.find_len], text[0..page.find_len]);
    collectMatches();
    if (page.n_matches == 0) {
        page.match_index = 0;
        event(.found, 0, 0);
        paintAll();
        return;
    }
    page.match_index = @intCast(index % page.n_matches);
    const m = page.matches[page.match_index];
    const vhf: f64 = @floatFromInt(vh);
    if (m.y < page.scroll_y or m.y + m.h > page.scroll_y + vhf) _ = scrollTo(m.y - vhf / 3);
    event(.found, page.n_matches, page.match_index);
    paintAll();
}

fn dump(what: wire.Dump, selector: []const u8) void {
    const doc = page.doc orelse {
        event(.dumped, 0, 0);
        return;
    };
    // Serialized in the layout heap: a dump is not the document's. Not
    // on the layout stack: an `eval` dump runs a script, and the relayout
    // after it gives the stack back down to the cascade's mark
    // (`relayoutFrom`), this scratch's chunks with it — the x86_64 drill
    // freed them twice (2026-12-20).
    var scratch = mosslib.bumparena.BumpArena.init(layOwned(.none));
    defer scratch.deinit();
    const sa = scratch.allocator();
    var out: std.ArrayList(u8) = .empty;
    switch (what) {
        .html => web.html.serialize(sa, doc, dom.document_id, &out) catch outOfMemory(),
        .selected => {
            const sel = web.selectors.Selector.parse(sa, selector) catch {
                event(.dumped, 0, 0);
                return;
            };
            var ids: std.ArrayList(dom.NodeId) = .empty;
            sel.queryAll(doc, dom.document_id, sa, &ids) catch outOfMemory();
            for (ids.items) |id| web.html.serializeOuter(sa, doc, id, &out) catch outOfMemory();
        },
        .field => if (focusedField()) |f| out.appendSlice(sa, fieldValue(f)) catch outOfMemory(),
        .eval => {
            // The expression's value as text, when scripts run here.
            if (scripts_up and scripting) {
                if (scripts.evalText(selector, sa)) |text| out.appendSlice(sa, text) catch outOfMemory();
                afterScript();
            }
        },
    }
    const n = @min(out.items.len, data_len);
    @memcpy(data[0..n], out.items[0..n]);
    event(.dumped, n, if (n < out.items.len) 1 else 0);
}

/// The serve loop's turn (`web.eventloop`): input first, then a frame
/// when one is due, then one slice of work — and only with nothing to do
/// does it wait on the host. A page that is loading, or has tasks due,
/// asks with `poll`, which answers at once.
var loop: web.eventloop.Loop = .{};

/// No idle period starts before this (ms): one that ended with a
/// callback asking for another waits out the period it had, so a page
/// that asks again from every idle callback does not keep the core busy.
var idle_not_before: u64 = 0;

fn loopWork() web.eventloop.Work {
    const now = usys.nowMs();
    const load_tasks = scripts_up and scripts.loadTasksLeft();
    var due = false;
    if (scripts_up and !load_tasks) if (scripts.nextTaskDue()) |d| {
        due = d <= scripts.now();
    };
    // A load task whose script is still on its way waits for it (the
    // host's news wakes the loop), input and frames going on meanwhile.
    const pics = picturesMayGo();
    return .{
        .fonts = ld.active and ld.fonts,
        .pictures_in_view = ld.active and ld.pictures_in_view and pics,
        .load_tasks = load_tasks and scripts.loadTaskReady(),
        .tasks_due = due,
        .pictures_near = ld.active and ld.pictures_near and pics,
        .render_owed = (scripts_up and scripts.dirty) or paint_owed,
        .idle_wanted = scripts_up and !load_tasks and scripts.idle_wanted and now >= idle_not_before,
        .frames = scripts_up and !load_tasks and scripts.framesWanted(),
        .observers = observersOwed(),
        .overdraw = has_pixels and page.layout != null and (overdraw.owed(page.scroll_y, page.extent, vh) or (over > 0 and !lay_refused and pinned.state == .stale)),
    };
}

fn serve() noreturn {
    while (true) {
        const t_turn = usys.nowMs();
        // Requests waiting for room at the host, and ends decided here.
        if (net_page.waitingHere()) net_page.kick();
        net_page.pumpLocal();
        net_page.sweep();
        const w = loopWork();
        // The page answers input at once from here: its load's scripts
        // have run, and no task is due.
        if (ld.interactive_ms == null and page.doc != null and !(scripts_up and scripts.loadTasksLeft()) and !w.tasks_due) {
            ld.interactive_ms = usys.nowMs() -| load_t0;
            if (ld.failure == 0) {
                var line: [160]u8 = undefined;
                _ = usys.log(glog, std.fmt.bufPrint(&line, "webpage: interactive at {d} ms (first paint at {d} ms; {d} tasks, the longest {d} ms)", .{ ld.interactive_ms.?, ld.first_paint_ms orelse 0, ld.tasks, ld.longest_ms }) catch "webpage: interactive");
            }
        }
        const act = loop.next(w, usys.nowMs());
        spend(&ld.spent.rest, t_turn);
        const t_act = usys.nowMs();
        switch (act) {
            .poll => {
                defer spend(&ld.spent.commands, t_act);
                const parts_at = partsNow();
                defer partsSince(parts_at);
                const cmd = call(.poll);
                loop.polledQueue(cmd != .none, usys.nowMs());
                switch (cmd) {
                    .none => {},
                    // No command waits, and answers came: taken, then the
                    // host is asked again.
                    .fetches => |f| netNews(f.mask),
                    else => serveCommand(cmd),
                }
            },
            .wait => {
                // A request that waits here for room at the host has no
                // news to wake the page: a tick will look again.
                if (net_page.waitingHere()) event(.wake, 20, 0);
                // Observers owed an update wait for the frame's time.
                if (observersOwed()) event(.wake, (loop.last_render_ms + web.eventloop.frame_ms) -| usys.nowMs(), 0);
                const cmd = call(.next);
                spend(&ld.spent.waiting, t_act);
                const t_cmd = usys.nowMs();
                defer spend(&ld.spent.commands, t_cmd);
                const parts_at = partsNow();
                defer partsSince(parts_at);
                loop.waited();
                switch (cmd) {
                    .fetches => |f| netNews(f.mask),
                    else => serveCommand(cmd),
                }
            },
            .render => {
                const t0 = usys.nowMs();
                // HTML's order: the animation frame callbacks, then style,
                // layout and paint of what they and the tasks changed.
                if (scripts_up and scripts.framesWanted()) {
                    _ = scripts.runFrames(scripts.now());
                    noteTask("animation frames", usys.nowMs() - t0);
                }
                afterScript();
                // Nothing the render could do is left owed: the loop must
                // not come back to it at once.
                paint_owed = false;
                spend(&ld.spent.renders, t0);
                // The observers, in the rendering opportunity and only
                // there: once a frame however many commands, layouts and
                // scroll steps came between (they ran after every turn,
                // a pass over the boxes and an owed paint each: 1,739
                // updates in seconds on the board, 2026-12-20).
                if (observersOwed()) {
                    const t_obs = usys.nowMs();
                    renderObservers();
                    spend(&ld.spent.observers, t_obs);
                }
                loop.rendered(usys.nowMs(), usys.nowMs() - t0);
            },
            .fonts, .pictures => {
                continueLoad(act);
                loop.ranTask();
            },
            .overdraw => {
                defer spend(&ld.spent.overdraw, t_act);
                fillOverdraw();
                loop.ranTask();
            },
            .load_task => {
                const t0 = usys.nowMs();
                _ = scripts.runLoadTask();
                // A frame the task loaded (the page's frames load before
                // its `load`): laid out and painted now, its pictures
                // asked for (`syncFrames`), not at the next change.
                if (scripts_up and scripts.takeFramesDirty()) refreshFrames();
                const ms = usys.nowMs() - t0;
                ld.t_load_tasks += ms;
                if (ld.active) ld.spent.load_tasks += ms;
                // (A reclaim after the task is between turns.)
                const t_after = usys.nowMs();
                defer spend(&ld.spent.rest, t_after);
                noteTask(scripts.last_task_name, ms);
                maybeReclaim();
                scheduleWake();
                runPendingNavigation();
                finishLoadIfDone();
                loop.ranTask();
            },
            .tasks => {
                const t0 = usys.nowMs();
                defer spend(&ld.spent.tasks, t0);
                _ = scripts.runTasksUntil(scripts.now(), scripts.now() + @as(f64, @floatFromInt(web.eventloop.frame_ms)));
                noteTask(scripts.last_task_name, usys.nowMs() - t0);
                maybeReclaim();
                scheduleWake();
                runPendingNavigation();
                loop.ranTask();
            },
            .idle => {
                defer spend(&ld.spent.idle, t_act);
                const now = scripts.now();
                var end = now + @as(f64, @floatFromInt(web.eventloop.idle_ms));
                if (scripts.nextDue()) |d| end = @max(now + 1, @min(end, d));
                scripts.runIdle(end);
                if (scripts.idle_wanted) idle_not_before = @intFromFloat(@max(0, end));
                scheduleWake();
                runPendingNavigation();
                loop.ranTask();
            },
        }
    }
}

/// A layout or a scroll since the observers were updated, or an
/// `observe` since: the next rendering opportunity updates them.
fn observersOwed() bool {
    if (!scripts_up or !scripts.observing()) {
        observers_owed = false;
        return false;
    }
    return observers_owed or scripts.observersWanted();
}

/// A command from the host: input, a navigation, a resize, a tick.
fn serveCommand(cmd: wire.HostResp) void {
    {
        switch (cmd) {
            .load => |c| {
                const off = @min(c.off, data_len);
                const len = @min(c.len, data_len - off);
                load(data[off .. off + len], false, "");
            },
            .scroll => |s| {
                const steps = scroll_stats.steps;
                cmd_began = usys.cycles();
                const commits_before = commits_made;
                if (s.serial != 0) scroll_serial = @intCast(s.serial & 0xff_ffff);
                scrollWheel(@floatFromInt(@as(i64, @bitCast(s.dy))), s.shown != 0);
                timedStep(steps);
                // The window hears that it was taken even when nothing was
                // painted (at an end, or a listener cancelled it).
                if (s.serial != 0 and commits_made == commits_before) sendTile(true);
            },
            .pointer => |p| pointer(std.enums.fromInt(wire.PointerKind, p.kind) orelse .move, p.x, p.y),
            .key => |k| {
                const steps = scroll_stats.steps;
                cmd_began = usys.cycles();
                // A key told by its character alone (`code` 0) is its
                // byte when it is ASCII.
                const byte: u8 = if (k.code != 0) @truncate(k.code) else if (k.ch < 128) @truncate(k.ch) else 0;
                keyWord(byte, @truncate(k.ch), k.word);
                timedStep(steps);
            },
            .dump => |d| {
                var sel: [512]u8 = undefined;
                const n = @min(@min(d.len, data_len), sel.len);
                @memcpy(sel[0..n], data[0..n]);
                dump(std.enums.fromInt(wire.Dump, d.what) orelse .html, sel[0..n]);
            },
            .resize => |r| resize(r.w, r.h),
            .find => |f| {
                var text: [256]u8 = undefined;
                const n = @min(@min(f.len, data_len), text.len);
                @memcpy(text[0..n], data[0..n]);
                find(text[0..n], f.index);
            },
            .paste => |t| pasteText(data[0..@min(t.len, data_len)]),
            .idle => {
                const scrolled = scroll_stats.steps > 0;
                sayScrollStats();
                sayObserverStats();
                sayFrameStats();
                // The content moved under the pointer: what it is over
                // is found once, now the scroll is over (`pointer`).
                if (scrolled or hover_stale) {
                    hover_stale = false;
                    hoverAt(page.ptr_x, page.ptr_y);
                }
                loadPictures(idle_picture_budget);
            },
            .tick => tick(),
            .scripts => |s| scripting = s.on != 0,
            .zoom => |z| {
                const pct = @min(400, @max(25, z.percent));
                if (pct != zoom_pct) {
                    zoom_pct = pct;
                    // The viewport in CSS pixels changed: `@media` may
                    // decide differently, so the sheets are read again.
                    relayout(true);
                }
            },
            .theme => |t| if (t.flags != theme_flags) {
                theme_flags = t.flags;
                relayout(true);
            },
            .stop => usys.exit(0),
            .traverse => |t| traverse(@bitCast(t.delta)),
            .storage_event => |e| if (scripts_up) {
                // Another document of this origin changed its storage:
                // the window hears it (the host names that document).
                const lens = [4]usize{ @truncate(e.urlkey), @truncate(e.urlkey >> 32), @truncate(e.values), @truncate(e.values >> 32) };
                var at: usize = 0;
                var parts: [4][]const u8 = undefined;
                for (lens, &parts) |l, *t| {
                    const n = @min(l, data_len -| at);
                    t.* = data[at .. at + n];
                    at += n;
                }
                scripts.fireStorage(parts[0], if (e.flags & 1 != 0) null else parts[1], if (e.flags & 2 != 0) null else parts[2], if (e.flags & 4 != 0) null else parts[3]);
                afterScript();
            },
            else => {},
        }
    }
}

/// The entry frame's address: above every frame the page ever runs in.
var stack_top: usize = 0;

/// How far down the script engine's parser, scope analysis and compiler
/// (and JSON's and RegExp's own recursion) may take the stack before a
/// source nests "too much": the stack's end — the page above the entry
/// frame, less `stack_pages` — plus a reserve for what runs between two
/// of their checks (the lexer's 3 KB, the deepest frame between checks,
/// a function's analysis set up before its first statement's check:
/// 64 KB kept). A script compiles some 80 KB below the entry (the
/// browser drill's pages, 2026-12-17), so it has ~900 KB: ~260 levels
/// of parentheses, arrays or objects (3.4 KB each, aarch64
/// ReleaseSafe), ~370 of call arguments (2.4 KB), ~100 of nested
/// functions (9 KB), ~1,400 links of `o.a.b…` (650 B), and any length
/// of `a+b+…`, `a?b:c?…` or `else if` chain (DESIGN.md "A script
/// nests as deep as its stack").
fn scriptStackFloor() usize {
    const end = std.mem.alignForward(usize, stack_top, 4096) - stack_pages * 4096;
    return end + (64 << 10);
}

export fn umain(log_h: u64, chan_h: u64, arg: u64, _: u64, _: u64) callconv(.c) noreturn {
    stack_top = @frameAddress();
    glog = log_h;
    host = chan_h;
    if (arg != wire.page_arg) {
        _ = usys.warn(glog, "webpage: spawned without a host to serve");
        usys.exit(2);
    }
    doc_reg = usys.reservedRegion(&region, &region_bits);
    doc_heap = mosslib.heapalloc.Allocator.initBacked(&doc_reg);
    lay_reg = usys.reservedRegion(&layout_region, &layout_bits);
    lay_heap = mosslib.heapalloc.Allocator.initBacked(&lay_reg);
    js_reg = usys.reservedRegion(&js_region, &js_bits);
    js_meta_reg = usys.reservedRegion(&js_meta_buf, &js_meta_bits);
    js_meta = mosslib.heapalloc.Allocator.initBacked(&js_meta_reg);
    picture_reg = usys.reservedRegion(&picture_heap, &picture_bits);
    scratch_reg = usys.reservedRegion(&picture_scratch, &scratch_bits);
    pstore = web.picstore.Store.initBacked(&picture_reg, &picture_pics);
    pstore.log = storeLog;
    pstore.name = storeName;
    bg_href_fba = std.heap.FixedBufferAllocator.init(&bg_href_heap);
    picture_scratch_fba = mosslib.commit.Bump.init(&scratch_reg, picture_scratch.len);
    kept_surfaces = .{};
    page_fonts.initIn(&glyph_heap);
    page_fonts.on_web_face_used = webFaceUsed;
    page_fonts.face_loader = loadScriptFace;
    page_fonts.family_loader = loadFamilyFace;
    // The shaper's scratch and run cache, mapped when a page first needs
    // them (a page whose text needs no shaping never does).
    page_fonts.shaper_block = usys.lifeBlock;
    net_page.init(&net_reqs);
    attach();
    _ = usys.log(glog, "webpage: up");
    // The user-agent sheet parsed now, while nothing is typed yet: it
    // cost the first page 600 ms under emulation.
    _ = uaSheet(env());
    serve();
}
