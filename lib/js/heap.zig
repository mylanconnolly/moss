//! The engine's heap: cells in a region the embedder hands over (a page
//! domain gives part of its own region; the host a buffer), precisely
//! collected. Every cell starts with a `Cell` header naming its kind,
//! and every kind knows how to trace its references, so the collector
//! is a mark from the roots and a sweep of the size-class free lists —
//! no conservative scanning, no reference counts, cycles included.
//!
//! Roots are explicit: the embedder's `Handle`s (a handle scope per
//! host call, released together), the realm's intrinsics, and the VM's
//! frames, each registering a `Root` tracer. A generational nursery is
//! the design's next step (the `writeBarrier` every store already goes
//! through is where old-to-young pointers will be remembered); until
//! pointers move, the barrier is free.
const std = @import("std");
const builtin = @import("builtin");
const value = @import("value.zig");
const profile = @import("profile.zig");
const commit = @import("../commit.zig");
const Value = value.Value;

/// `free` marks a swept cell on a free list: the sweep skips it (a
/// cell must never be put on a free list twice).
pub const Kind = enum(u8) { string, object, symbol, bigint, env, code, shape, accessor, binding, bytes, free };

/// Every heap cell's first word.
pub const Cell = extern struct {
    kind: Kind,
    marked: bool = false,
    /// The size class the cell was allocated from (index into `classes`),
    /// or 0xff for a large cell with its own block.
    class: u8,
    _pad: u8 = 0,
    /// The cell's byte size (header included), rounded to the class.
    size: u32,

    pub fn as(c: *Cell, comptime T: type) *T {
        return @ptrCast(@alignCast(c));
    }
};

/// A traced reference the collector can see.
pub const Root = struct {
    ctx: *anyopaque,
    trace: *const fn (ctx: *anyopaque, gc: *Marker) void,
    /// What the census calls what this root holds (`Marker.section`
    /// names its parts more finely).
    name: []const u8 = "a root",
};

/// Weak references' hooks: `ephemerons` runs once the mark stack drains
/// and marks what a marked key keeps alive (true when it marked anything
/// — the collector drains and asks again, to the fixpoint); `clear`
/// runs at the fixpoint, before the sweep, to drop the entries, targets
/// and cells whose referents died.
pub const WeakHooks = struct {
    ctx: *anyopaque,
    ephemerons: *const fn (ctx: *anyopaque, m: *Marker) bool,
    clear: *const fn (ctx: *anyopaque) void,
};

/// What a tracer marks with.
pub const Marker = struct {
    heap: *Heap,
    stack: std.ArrayList(*Cell),
    /// A census in progress (`Heap.census`): every cell marked is counted
    /// under its label, held by what marked it.
    census: ?*Census = null,

    pub fn markValue(m: *Marker, v: Value) void {
        if (v.isCell()) m.markCell(v.asCell());
    }
    /// A root's tracer names the part of it that marks next: what the
    /// census says holds the cells it reaches ("frames", "timers").
    pub inline fn section(m: *Marker, name: []const u8) void {
        if (m.census) |cs| cs.holdBy(name);
    }
    pub fn markCell(m: *Marker, c: ?*Cell) void {
        const cell = c orelse return;
        if (cell.marked) return;
        cell.marked = true;
        if (m.census) |cs| cs.note(cell);
        m.stack.append(m.heap.meta, cell) catch {
            // Out of mark-stack memory: mark eagerly instead (deep, but
            // never wrong).
            m.trace(cell);
        };
    }
    /// Trace one marked cell's references (in a census, as their holder).
    fn trace(m: *Marker, cell: *Cell) void {
        if (m.census) |cs| {
            const saved_l = cs.holder;
            const saved_c = cs.holder_cell;
            cs.holder = cell._pad;
            cs.holder_cell = cell;
            m.heap.traceCell(cell, m);
            cs.holder = saved_l;
            cs.holder_cell = saved_c;
            return;
        }
        m.heap.traceCell(cell, m);
    }
};

/// What is live, by kind (`Heap.census`): cells and bytes under labels
/// the embedder gives (`label`: "wrapper HTMLDivElement", "scope",
/// "object Foo"), and for each label which label first reached its bytes
/// in the mark — a cell's, or a root's part (`Marker.section`) — as a
/// hint of who holds them. A cell's label is kept in its header's spare
/// byte while the census runs (`Cell._pad`), cleared after. The board's
/// cell heap filled on a 40,000-node page and its log said only how full
/// (2026-12-19).
pub const Census = struct {
    pub const max_labels = 256;
    /// The embedder's name for a cell, given what reached it (null: a
    /// root) and that one's name; `buf` for a name it makes.
    label: Labeler,
    ctx: *anyopaque,
    a: std.mem.Allocator,
    /// Label 0 is the overflow's ("other").
    names: [max_labels][]const u8 = undefined,
    n: usize = 1,
    index: std.StringHashMapUnmanaged(u8) = .empty,
    cells: [max_labels]u64 = @splat(0),
    bytes: [max_labels]u64 = @splat(0),
    /// Bytes by (label << 8 | holder label).
    held: std.AutoHashMapUnmanaged(u16, u64) = .empty,
    /// What reaches the cells marked now: a cell's label, or a root's
    /// part's (`Marker.section`, a label nothing is counted under).
    holder: u8 = 0,
    holder_cell: ?*Cell = null,
    total_cells: u64 = 0,
    total_bytes: u64 = 0,
    /// Long strings' units outside the region (`Heap.externals`).
    external_bytes: u64 = 0,
    names_buf: [16 << 10]u8 = undefined,
    names_len: usize = 0,

    pub const Labeler = *const fn (ctx: *anyopaque, c: *Cell, holder: ?*Cell, holder_name: []const u8, buf: []u8) []const u8;

    pub fn init(a: std.mem.Allocator, ctx: *anyopaque, label: Labeler) Census {
        var cs: Census = .{ .a = a, .ctx = ctx, .label = label };
        cs.names[0] = "(other)";
        return cs;
    }
    pub fn deinit(cs: *Census) void {
        cs.index.deinit(cs.a);
        cs.held.deinit(cs.a);
    }

    fn intern(cs: *Census, name: []const u8) u8 {
        if (cs.index.get(name)) |i| return i;
        if (cs.n >= max_labels or cs.names_len + name.len > cs.names_buf.len) return 0;
        const copy = cs.names_buf[cs.names_len .. cs.names_len + name.len];
        @memcpy(copy, name);
        cs.names_len += name.len;
        const i: u8 = @intCast(cs.n);
        cs.index.put(cs.a, copy, i) catch return 0;
        cs.names[cs.n] = copy;
        cs.n += 1;
        return i;
    }

    fn holdBy(cs: *Census, name: []const u8) void {
        cs.holder = cs.intern(name);
        cs.holder_cell = null;
    }

    fn note(cs: *Census, c: *Cell) void {
        var buf: [96]u8 = undefined;
        const l = cs.intern(cs.label(cs.ctx, c, cs.holder_cell, cs.names[cs.holder], &buf));
        c._pad = l;
        cs.cells[l] += 1;
        cs.bytes[l] += c.size;
        cs.total_cells += 1;
        cs.total_bytes += c.size;
        const k = (@as(u16, l) << 8) | cs.holder;
        const gop = cs.held.getOrPut(cs.a, k) catch return;
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += c.size;
    }

    /// The labels by bytes, most first: up to `out.len` of them.
    pub fn top(cs: *const Census, out: []u8) []u8 {
        var n: usize = 0;
        for (0..cs.n) |li| {
            const l: u8 = @intCast(li);
            if (cs.cells[l] == 0) continue;
            var at = n;
            while (at > 0 and cs.bytes[out[at - 1]] < cs.bytes[l]) at -= 1;
            if (at >= out.len) continue;
            if (n < out.len) n += 1;
            var j = n - 1;
            while (j > at) : (j -= 1) out[j] = out[j - 1];
            out[at] = l;
        }
        return out[0..n];
    }

    /// The bytes and cells under the label `name` (0 when none).
    pub fn of(cs: *const Census, name: []const u8) struct { bytes: u64, cells: u64 } {
        const l = cs.index.get(name) orelse return .{ .bytes = 0, .cells = 0 };
        return .{ .bytes = cs.bytes[l], .cells = cs.cells[l] };
    }

    /// The holder that reached most of `l`'s bytes, and its share (%).
    pub fn mainHolder(cs: *const Census, l: u8) struct { name: []const u8, pct: u64 } {
        var best: u8 = 0;
        var best_b: u64 = 0;
        var it = cs.held.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.* >> 8 != l) continue;
            if (e.value_ptr.* > best_b) {
                best_b = e.value_ptr.*;
                best = @truncate(e.key_ptr.*);
            }
        }
        return .{ .name = cs.names[best], .pct = if (cs.bytes[l] == 0) 0 else best_b * 100 / cs.bytes[l] };
    }

    /// The census as a few lines, each handed to `say`: the totals, then
    /// the top `ntop` labels by bytes, two a line (a log line past ~250
    /// bytes is cut), each with its bytes, its cells and what held most
    /// of it.
    pub fn lines(cs: *const Census, ntop: usize, ctx: anytype, comptime say: fn (@TypeOf(ctx), []const u8) void) void {
        var line: [480]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        w.print("census: {d} KB live in {d} cells (+{d} KB of long strings outside); by bytes (KB/cells, held by):", .{ cs.total_bytes / 1024, cs.total_cells, cs.external_bytes / 1024 }) catch {};
        say(ctx, w.buffered());
        var tb: [48]u8 = undefined;
        const t = cs.top(tb[0..@min(ntop, tb.len)]);
        var i: usize = 0;
        while (i < t.len) {
            w = .fixed(&line);
            w.print("census:", .{}) catch {};
            var k: usize = 0;
            while (k < 2 and i < t.len) : ({
                k += 1;
                i += 1;
            }) {
                const l = t[i];
                const h = cs.mainHolder(l);
                w.print("{s} {s} {d}/{d} ({s} {d}%)", .{ if (k == 0) "" else ";", cs.names[l], cs.bytes[l] / 1024, cs.cells[l], h.name, h.pct }) catch {};
            }
            say(ctx, w.buffered());
        }
    }
};

/// Size classes, in bytes, header included: every 16 bytes to 256, then
/// four to each doubling. Until 2026-12-19 they doubled by halves from 64
/// (64, 96, 128, 192, ...): a plain object is 72 bytes and took 96, a
/// function 144 and took 192, a promise 104 and took 128 — a fifth of a
/// comment thread's live cells were the rounding (`Heap.census`).
const classes = [_]u32{ 16, 32, 48, 64, 80, 96, 112, 128, 144, 160, 176, 192, 208, 224, 240, 256, 320, 384, 448, 512, 640, 768, 896, 1024, 1280, 1536, 1792, 2048 };
/// The classes below this size are every 16 bytes (`classOf` computes them).
const fine_max: u32 = 256;
const large_threshold: u32 = 2048;
const align_bytes = 16;

const FreeCell = extern struct { header: Cell, next: ?*FreeCell };

comptime {
    for (classes[0 .. fine_max / align_bytes], 0..) |c, i| std.debug.assert(c == (i + 1) * align_bytes);
    std.debug.assert(classes.len < run_class);
}

pub const External = struct { lo: usize, hi: usize, cell: *Cell };

/// A free run's `class`: neighbouring dead cells the sweep made one.
const run_class: u8 = 0xfe;
/// Free runs wait in bins by size, one per power of two of granules.
const n_bins = 32;

pub const Heap = struct {
    pub const Backing = commit.Region;
    /// The region: bump-allocated from `top`, the rest held by free lists.
    region: []u8,
    top: usize = 0,
    /// Each size class's dead cells that stood alone between live ones.
    free: [classes.len]?*FreeCell = @splat(null),
    /// Free runs of any size — neighbouring dead cells, small and large,
    /// made one by the sweep — by `binOf` their size, and a bit per bin
    /// that has any. Until 2026-12-19 a dead large cell stayed the size
    /// it was made and served only a request between half it and it,
    /// and a dead small cell only its own class: a page reading a 700 KB
    /// reply as a stream left 43 MB of its 48 MB free and could not have
    /// 1 KB of it (`lib/js/heap.zig`'s test "free runs").
    /// Two spaces, each with its bins: small cells from the region's
    /// start up (`top`), large ones (over 2 KB) from its end down
    /// (`ltop`), the room between them either's. A large cell among small
    /// ones pinned the run it sat in; a small one among large runs cut
    /// them: a 12 MB heap with 5.5 MB free had no 1.4 MB run for a reply
    /// decoded whole (2026-12-19).
    bins: [2][n_bins]?*FreeCell = @splat(@splat(null)),
    bin_bits: [2]u32 = @splat(0),
    /// The large space's lowest byte (the region's length: none).
    ltop: usize = 0,
    /// The run small cells are being cut from, from `lab` to `lab_end`
    /// (offsets; equal when none): its rest is a free cell in no list.
    lab: usize = 0,
    lab_end: usize = 0,
    /// Cells whose payload lives outside the region (a long string's
    /// units, `string.Strings.external_min`), by the payload's bytes: the
    /// native-stack scan keeps the cell for a word that points into its
    /// payload, as it does for a word inside a small cell (a native that
    /// holds a string's units and not the string). Sorted at a
    /// collection; the dead ones leave before the sweep frees them.
    externals: std.ArrayList(External) = .empty,
    externals_sorted: bool = true,
    /// The free bytes the last sweep left (its runs, its lone cells and
    /// the room above the top): `room` counts down from it.
    free_after: usize = 0,
    /// Bookkeeping memory (mark stack, lists) — the embedder's allocator.
    meta: std.mem.Allocator,
    /// The collector's work list, kept between collections.
    mark_stack: std.ArrayList(*Cell) = .empty,
    roots: std.ArrayList(Root) = .empty,
    /// Bytes allocated since the last collection, and the threshold
    /// that triggers the next.
    allocated_since: usize = 0,
    threshold: usize = 1 << 20,
    /// Bytes the runtime took from the bookkeeping allocator since the
    /// last collection (through `counted`), and how many of them ask
    /// for one: what a dead object owns there — its slots and tables,
    /// a RegExp's program — comes back only when it is collected, and
    /// the cell heap alone never asked (the BBC's page filled 32 MB of
    /// bookkeeping with 6 MB of cells live and no collection, 2026-09-28).
    foreign_since: usize = 0,
    foreign_stride: usize = 4 << 20,
    /// While nonzero no collection runs: a compile keeps the code cells
    /// it has made in scratch lists the scanner does not read.
    hold: u32 = 0,
    /// What the last collection gave back (bytes in use before it, less
    /// what was live after), and when it ended and how long it took (ns
    /// of `gc_clock`): what `worthCollecting` weighs. A full heap ran a
    /// collection per refused allocation once (GitHub's page, five
    /// minutes of them, 2026-09-28), then two per failing task — the
    /// rescue and the recovery after — each a whole mark of 47 MB live
    /// for 1.4 MB back, one task in every 300-600 ms for minutes (the
    /// board on a comment thread, 2026-12-19).
    last_freed: usize = std.math.maxInt(usize),
    last_end_ns: u64 = 0,
    last_pause_ns: u64 = 0,
    /// (The sweep walks the region: cells lie end to end from its start
    /// to `top`, each saying its size. A list of them cost eight bytes a
    /// cell and one contiguous block that a fragmented bookkeeping heap
    /// could not grow — 915 KB on Apple's page, 2026-09-28 — and the
    /// cell heap read as full with ten megabytes free.)
    tracer: *const fn (heap: *Heap, cell: *Cell, m: *Marker) void,
    finalizer: ?*const fn (heap: *Heap, cell: *Cell) void = null,
    weak: ?WeakHooks = null,
    collections: usize = 0,
    /// The embedder's clock (nanoseconds) for the time collections take
    /// (`gc_ns`, their sum): a page's log says what collecting cost.
    gc_clock: ?*const fn () u64 = null,
    gc_ns: u64 = 0,
    live_bytes: usize = 0,
    /// Set when an allocation found no room (after a collection): the
    /// embedder can tell the cell heap's exhaustion from its own.
    exhausted: bool = false,
    /// The size of the allocation the cell heap last refused (bytes,
    /// header included), for the out-of-memory line.
    refused: usize = 0,
    /// The size the bookkeeping allocator last refused through `counted`
    /// (0: none since the last `refusal`).
    meta_refused: usize = 0,
    /// Temporary roots: cells the runtime holds in Zig locals across an
    /// allocation that could collect. Pushed and released in scopes.
    temps: std.ArrayList(*Cell) = .empty,
    /// Debugging: collect at every safe point and poison freed cells,
    /// so a missing root fails fast and near its cause.
    stress: bool = false,
    /// Debugging, harsher: a collection at every allocation the rescue
    /// could collect at (what a full heap does to a native that holds a
    /// cell where the collector cannot see it).
    stress_alloc: bool = false,
    /// One bit per 16 bytes of the region: a cell starts there. What
    /// lets the collector read the native stack conservatively — any
    /// word that is a cell's address keeps the cell — so it may run
    /// while a native holds cells in Zig locals (2026-09-28: pages ran
    /// their work under natives and never collected).
    cell_map: []u8 = &.{},
    /// The native stack's upper bound to scan to: the embedder's frame
    /// at `Vm.init`, above every frame the engine runs in. Zero: no scan.
    stack_hi: usize = 0,
    /// The native stack's floor for the parser, the scope analysis and
    /// the compiler (`depth.Floor`): an embedder that knows where its
    /// stack ends sets it, with a reserve for what runs below a check.
    /// Zero: each compile allows `depth.default_budget` below its start.
    stack_lo: usize = 0,
    /// The profiler, when one runs (`profile.zig`): every guard and poll
    /// in the engine reads it here, one branch when it is null.
    prof: ?*profile.Profiler = null,
    /// The unpacked blocks of the packed sources lazy compiles parse
    /// (`bytecode.Source.BlockCache`, made on first use) and what frees
    /// it: after a collection when no compile used it since the last,
    /// and at teardown (`all`; its slots hold references to sources).
    block_cache: ?*anyopaque = null,
    drop_block_cache: ?*const fn (h: *Heap, all: bool) void = null,
    /// The region's pages when it is a reserve (DESIGN, "Committed
    /// memory"): committed as the top grows up and the large space's
    /// bottom grows down, a refused commit an allocation's out of
    /// memory (a collection, then a script's error); after a
    /// collection, what lies between the spaces and the inside of each
    /// large free run is given back past a slack (`giveBack`). Null:
    /// the region is all there (the host's buffer).
    backing: ?*commit.Region = null,
    /// Called at the end of each collection (the embedder gives back
    /// what its bookkeeping heap freed in the sweep's finalizers).
    after_collect: ?*const fn (h: *Heap) void = null,
    /// The last allocation that failed was refused memory (a commit),
    /// not room: the page's budget, not the region, is what is spent.
    commit_refused: bool = false,
    /// An allocation was refused memory: the next `recover` collects.
    collect_owed: bool = false,

    pub fn init(region: []u8, meta: std.mem.Allocator, tracer: *const fn (heap: *Heap, cell: *Cell, m: *Marker) void) Heap {
        var h: Heap = .{ .region = region, .meta = meta, .tracer = tracer, .free_after = region.len, .ltop = region.len };
        h.threshold = @max(@min(1 << 20, region.len / 4), 1024);
        if (meta.alloc(u8, region.len / align_bytes / 8 + 1)) |map| {
            @memset(map, 0);
            h.cell_map = map;
        } else |_| {}
        return h;
    }

    /// Tear the heap down: every live cell is finalized (its off-heap
    /// bookkeeping freed), then the lists. The region is the embedder's.
    pub fn deinit(h: *Heap) void {
        if (h.finalizer) |f| {
            var w = h.walk();
            while (w.next()) |c| if (c.kind != .bytes and c.kind != .free) f(h, c);
        }
        if (h.drop_block_cache) |drop| drop(h, true);
        h.mark_stack.deinit(h.meta);
        h.roots.deinit(h.meta);
        h.temps.deinit(h.meta);
        h.externals.deinit(h.meta);
        if (h.cell_map.len > 0) h.meta.free(h.cell_map);
    }

    /// `cell`'s payload lives at `bytes`, outside the region (see
    /// `externals`).
    pub fn addExternal(h: *Heap, bytes: []const u8, cell: *Cell) !void {
        try h.externals.append(h.meta, .{ .lo = @intFromPtr(bytes.ptr), .hi = @intFromPtr(bytes.ptr) + bytes.len, .cell = cell });
        h.externals_sorted = false;
    }

    /// The cell whose external payload a word points into (the registry
    /// sorted: `collect` sorts it before the scan).
    fn externalAt(h: *const Heap, word: usize) ?*Cell {
        const xs = h.externals.items;
        var lo: usize = 0;
        var hi: usize = xs.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (xs[mid].lo <= word) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const e = xs[lo - 1];
        return if (word < e.hi) e.cell else null;
    }

    pub fn addRoot(h: *Heap, r: Root) !void {
        try h.roots.append(h.meta, r);
    }

    /// The bookkeeping allocator, counted: what the runtime keeps through
    /// it adds to `foreign_since`, so bookkeeping pressure reaches the
    /// next safe point. The count is net: a free or a shrink takes back
    /// what it gives back. It counted only growth until 2026-12-18, and a
    /// heavy load's compiles — scratch chunks taken and given back within
    /// the compile, 3,192 lazy ones — asked for 24 of its 29 collections
    /// with little kept; what a collection frees is what dead objects
    /// hold, which is growth that was not given back.
    pub fn counted(h: *Heap) std.mem.Allocator {
        return .{ .ptr = h, .vtable = &counted_vtable };
    }
    const counted_vtable: std.mem.Allocator.VTable = .{ .alloc = countedAlloc, .resize = countedResize, .remap = countedRemap, .free = countedFree };
    fn countedAlloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        const p = h.meta.rawAlloc(n, alignment, ra) orelse {
            h.meta_refused = n;
            return null;
        };
        h.foreign_since += n;
        return p;
    }
    fn countedResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        if (!h.meta.rawResize(memory, alignment, new_len, ra)) return false;
        h.countResize(memory.len, new_len);
        return true;
    }
    fn countedRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        const r = h.meta.rawRemap(memory, alignment, new_len, ra) orelse return null;
        h.countResize(memory.len, new_len);
        return r;
    }
    fn countedFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        h.foreign_since -|= memory.len;
        h.meta.rawFree(memory, alignment, ra);
    }
    fn countResize(h: *Heap, old: usize, new: usize) void {
        if (new > old) h.foreign_since += new - old else h.foreign_since -|= old - new;
    }

    /// Keep `c` alive until the matching `tempRelease`.
    pub fn tempPush(h: *Heap, c: *Cell) void {
        h.temps.append(h.meta, c) catch {};
    }
    pub fn tempMark(h: *const Heap) usize {
        return h.temps.items.len;
    }
    pub fn tempRelease(h: *Heap, mark: usize) void {
        h.temps.shrinkRetainingCapacity(mark);
    }

    pub fn removeRoot(h: *Heap, ctx: *anyopaque) void {
        var i: usize = 0;
        while (i < h.roots.items.len) : (i += 1) if (h.roots.items[i].ctx == ctx) {
            _ = h.roots.swapRemove(i);
            return;
        };
    }

    fn classOf(size: u32) ?u8 {
        if (size <= fine_max) return @intCast((@max(size, 1) + align_bytes - 1) / align_bytes - 1);
        for (classes[fine_max / align_bytes ..], fine_max / align_bytes..) |c, i| if (size <= c) return @intCast(i);
        return null;
    }

    /// A cell of `size` bytes (header included), zeroed, of `kind`.
    /// Allocation collects only as a rescue (`rescue`: the region has
    /// no room for it, and the collector reads the native stack); the
    /// collector otherwise runs at the VM's safe points (`wantsCollect`
    /// between instructions).
    ///
    /// Where a cell comes from, in order: a small one from its class's
    /// list (a dead cell of its size alone between live ones), then cut
    /// from the run small cells are being cut from (`lab`), then from the
    /// smallest free run that holds it (which becomes that run); a large
    /// one cut from the smallest free run that holds it, the rest a run
    /// again; either from the room above the top; then a collection and
    /// one more try. Free runs are what the sweep made of neighbouring
    /// dead cells (`collect`): any size serves any request that fits.
    pub fn alloc(h: *Heap, kind: Kind, size: usize) error{OutOfMemory}!*Cell {
        const sz: u32 = @intCast(size);
        const ci = classOf(sz);
        const want: u32 = if (ci) |c| classes[c] else (sz + align_bytes - 1) & ~@as(u32, align_bytes - 1);
        if (h.stress_alloc and h.stack_hi != 0 and h.cell_map.len > 0 and h.hold == 0) h.collect();
        const cell = h.take(ci, want) orelse h.rescue(ci, want) orelse {
            h.exhausted = true;
            h.refused = size;
            return error.OutOfMemory;
        };
        const bytes: [*]u8 = @ptrCast(cell);
        @memset(bytes[0..want], 0);
        cell.* = .{ .kind = kind, .class = ci orelse 0xff, .size = want };
        h.allocated_since += want;
        return cell;
    }

    /// A cell's room: `want` bytes at its start, its header not yet
    /// written (`alloc` writes it).
    fn take(h: *Heap, ci: ?u8, want: u32) ?*Cell {
        if (ci) |c| {
            if (h.takeFree(c)) |cell| return cell;
            if (h.cutLab(want)) |cell| return cell;
            // A new run to cut small cells from: the smallest that
            // holds this one (small cells kept to small runs leave the
            // big ones whole for big cells).
            // Then the room between the spaces; then, rather than fail, a
            // run of the large space's.
            const run = h.takeRun(0, want) orelse (if (h.bump(want)) |fresh| return fresh else h.takeRun(1, want)) orelse return null;
            h.dropLab();
            const at = @intFromPtr(run) - @intFromPtr(h.region.ptr);
            // Over a reserve a run may have been given back inside: the
            // part becoming the lab is committed again (at most
            // `hollow_min` of it; the rest a run again).
            var size: usize = run.size;
            if (h.backing) |b| if (b.hollowed) {
                const use = @min(size, hollow_min);
                // The rest's header too, before it is written.
                const need = use + @min(size - use, @sizeOf(FreeCell));
                b.commitRange(at, need) catch {
                    h.pushRun(at, size);
                    return null;
                };
                if (size > use) {
                    h.pushRun(at + use, size - use);
                    size = use;
                }
            };
            h.lab = at;
            h.lab_end = h.lab + size;
            return h.cutLab(want);
        }
        // A large cell: its space's runs, the room between, then a run of
        // the small space's rather than fail.
        const run = h.takeRun(1, want) orelse (if (h.bumpLarge(want)) |fresh| return fresh else h.takeRun(0, want)) orelse return null;
        const at = @intFromPtr(run) - @intFromPtr(h.region.ptr);
        const rest = run.size - want;
        // The cell, and the rest's header, committed again if the run
        // was given back inside.
        if (h.backing) |b| if (b.hollowed) {
            b.commitRange(at, want + @min(rest, @sizeOf(FreeCell))) catch {
                h.pushRun(at, run.size);
                return null;
            };
        };
        if (rest > 0) h.pushRun(at + want, rest);
        return run;
    }

    /// The next `want` bytes of the lab, the rest left a free cell (so
    /// the walk still steps over it).
    fn cutLab(h: *Heap, want: u32) ?*Cell {
        if (h.lab_end - h.lab < want) return null;
        const at = h.lab;
        h.lab += want;
        if (h.lab < h.lab_end) h.freeCellAt(h.lab, h.lab_end - h.lab);
        return @ptrCast(@alignCast(h.region.ptr + at));
    }

    /// The lab given up: what is left of it a run again, when worth one.
    fn dropLab(h: *Heap) void {
        const left = h.lab_end - h.lab;
        if (left >= 64) h.pushRun(h.lab, left);
        h.lab = 0;
        h.lab_end = 0;
    }

    /// A free cell of `size` bytes at `at` (in no list), its start in
    /// the cell map.
    fn freeCellAt(h: *Heap, at: usize, size: usize) void {
        const c: *Cell = @ptrCast(@alignCast(h.region.ptr + at));
        c.* = .{ .kind = .free, .class = run_class, .size = @intCast(size) };
        h.setBit(at);
    }

    /// A free run of `size` bytes at `at`, into its space's bin.
    fn pushRun(h: *Heap, at: usize, size: usize) void {
        h.freeCellAt(at, size);
        const fc: *FreeCell = @ptrCast(@alignCast(h.region.ptr + at));
        const sp: usize = @intFromBool(at >= h.ltop);
        const b = binOf(size);
        fc.next = h.bins[sp][b];
        h.bins[sp][b] = fc;
        h.bin_bits[sp] |= @as(u32, 1) << b;
    }

    /// A free run of at least `want` bytes, out of its bin: one from the
    /// bin `want` falls in that is big enough (a few looked at), else the
    /// first of the next bin up that has any (every run there fits).
    fn takeRun(h: *Heap, sp: usize, want: u32) ?*Cell {
        if (h.bin_bits[sp] == 0) return null;
        const bins = &h.bins[sp];
        const bits = &h.bin_bits[sp];
        const b = binOf(want);
        var prev: ?*FreeCell = null;
        var it = bins[b];
        var looked: usize = 0;
        while (it) |fc| : (looked += 1) {
            if (looked >= 8) break;
            if (fc.header.size >= want) {
                if (prev) |p| p.next = fc.next else bins[b] = fc.next;
                if (bins[b] == null) bits.* &= ~(@as(u32, 1) << b);
                return &fc.header;
            }
            prev = fc;
            it = fc.next;
        }
        if (b + 1 >= n_bins) return null;
        const above = bits.* & ~((@as(u32, 2) << b) - 1);
        if (above == 0) return null;
        const nb: u5 = @intCast(@ctz(above));
        const fc = bins[nb].?;
        bins[nb] = fc.next;
        if (bins[nb] == null) bits.* &= ~(@as(u32, 1) << nb);
        return &fc.header;
    }

    fn binOf(size: usize) u5 {
        const g = @max(size / align_bytes, 1);
        return @intCast(@min(std.math.log2_int(usize, g), n_bins - 1));
    }

    inline fn setBit(h: *Heap, at: usize) void {
        const bit = at / align_bytes;
        if (bit / 8 < h.cell_map.len) h.cell_map[bit / 8] |= @as(u8, 1) << @intCast(bit % 8);
    }
    inline fn clearBit(h: *Heap, at: usize) void {
        const bit = at / align_bytes;
        if (bit / 8 < h.cell_map.len) h.cell_map[bit / 8] &= ~(@as(u8, 1) << @intCast(bit % 8));
    }

    /// The free bytes left: what the last sweep found free (its runs and
    /// the room above the top) less what was allocated since.
    pub fn room(h: *const Heap) usize {
        return h.free_after -| h.allocated_since;
    }

    /// Whether a safe point should collect: enough allocated since the
    /// last collection, or the region's free space running low.
    pub inline fn wantsCollect(h: *const Heap) bool {
        if (h.hold != 0) return false;
        if (h.stress) return true;
        if (h.allocated_since >= h.threshold) return true;
        if (h.foreign_since >= h.foreign_stride) return true;
        // The free space nearly gone: collect once half of what is left
        // has been taken — not at every safe point (that once meant a
        // collection per instruction on a full heap: 24 s of them on
        // GitHub, 2026-09-28) — and not before an eighth of what is live
        // has been allocated: a mark costs what is live, and half of what
        // was left shrank toward nothing as the heap filled — a 47 MB
        // mark for every 700 KB allocated on the board; on a comment
        // thread 80% full, 136 collections and 88% of 300 tasks' time
        // (86 and 77% with the floor; running to the end instead, 149:
        // the free space there is in runs too small for what is asked,
        // and the rescue collects anyway; 2026-12-19). When an eighth of
        // what is live is more than is left, the rescue collects where
        // the allocation runs out (`rescue`).
        const left = h.room();
        return left < h.region.len / 8 and h.allocated_since >= @max(left / 2, h.live_bytes / 8, 4 << 10);
    }

    /// No room for a cell between safe points: a collection here, then
    /// one more try. Safe only because the collector reads the native
    /// stack — whatever the caller holds in a local is a root — so it
    /// waits for a `stack_hi` to scan to. Not when a collection now is
    /// likely futile (`worthCollecting`): the allocation fails at once.
    fn rescue(h: *Heap, ci: ?u8, want: u32) ?*Cell {
        if (h.stack_hi == 0 or h.cell_map.len == 0 or h.hold != 0) return null;
        if (!h.worthCollecting()) return null;
        h.collect();
        h.commit_refused = false; // what the retry meets is what is said
        return h.take(ci, want);
    }

    /// The least a collection must give back to be worth its mark: a
    /// thirty-second of the region (1.5 MB of 48).
    pub fn futileBytes(h: *const Heap) usize {
        return @max(h.region.len / 32, 64 << 10);
    }

    /// Whether a collection out of turn (a rescue, a recovery after a
    /// task failed for memory) may give back enough to pay for itself:
    /// the last one gave back at least `futileBytes`, or that much has
    /// been allocated since (garbage, maybe), or — with a clock — three
    /// times the last one's pause has passed (so a heap full of live
    /// cells spends at most a quarter of its time collecting, and the
    /// tasks between fail at once rather than each paying for a mark).
    /// Without a clock, any 64 KB allocated since will do.
    pub fn worthCollecting(h: *const Heap) bool {
        if (h.last_freed >= h.futileBytes() or h.allocated_since >= h.futileBytes()) return true;
        if (h.gc_clock) |clk| return clk() -% h.last_end_ns >= 3 * h.last_pause_ns;
        return h.allocated_since >= 64 << 10;
    }

    /// Where the region's free bytes are: in how many runs (neighbouring
    /// free cells and the room above the top count as one), the largest,
    /// and the total. What an out-of-memory line says beside what was
    /// asked for.
    pub const FreeStats = struct {
        free: usize = 0,
        runs: usize = 0,
        largest: usize = 0,
        fn add(st: *FreeStats, n: usize) void {
            st.free += n;
            st.runs += 1;
            st.largest = @max(st.largest, n);
        }
    };
    pub fn freeStats(h: *const Heap) FreeStats {
        var st: FreeStats = .{};
        var run: usize = 0;
        var w = h.walk();
        var gap = false;
        while (w.next()) |c| {
            // The room between the spaces, free, between what ends the
            // small space and what starts the large one.
            if (!gap and @intFromPtr(c) - @intFromPtr(h.region.ptr) >= h.ltop) {
                gap = true;
                run += h.ltop - h.top;
            }
            if (c.kind == .free) {
                run += c.size;
                continue;
            }
            if (run > 0) st.add(run);
            run = 0;
        }
        if (!gap) run += h.ltop - h.top;
        if (run > 0) st.add(run);
        return st;
    }

    /// After an out-of-memory error has unwound (the embedder, between
    /// tasks): a collection now, so what the failed task made is gone
    /// before the next one runs, and the rescue allowed again.
    pub fn recover(h: *Heap) void {
        // Refused memory (a commit): what the failed task made is held
        // committed until a collection gives it back, and the rest of
        // the page (its layout, its pictures) is refused meanwhile — so
        // collect whatever the last collections were worth.
        const owed = h.collect_owed;
        h.collect_owed = false;
        if (h.hold == 0 and (owed or h.worthCollecting())) h.collect();
    }

    /// Before a stretch that cannot collect (`hold`: a compile): a
    /// collection now when less than `bytes` is free, or a collection is
    /// owed. Safe where an allocation is (the native stack is read).
    pub fn reserve(h: *Heap, bytes: usize) void {
        if (h.hold != 0 or h.stack_hi == 0 or h.cell_map.len == 0) return;
        if (h.room() < bytes or h.wantsCollect()) h.collect();
    }

    /// Which heap refused the last allocation that failed, and what it
    /// had: the out-of-memory line's words. Clears the record, so the
    /// next failure is said for what it is (a flag set once and never
    /// cleared said "the cell heap is full" of every later failure,
    /// the bookkeeping heap's included, 2026-12-19).
    pub fn refusal(h: *Heap, buf: []u8) []const u8 {
        defer {
            h.exhausted = false;
            h.meta_refused = 0;
            h.commit_refused = false;
        }
        if (h.exhausted and h.commit_refused) {
            const why = if (h.backing.?.last_refusal) |e| commit.Region.refusalText(e) else "refused";
            return std.fmt.bufPrint(buf, "out of memory: the cell heap could not grow by {d} KB ({s}); it holds {d} KB, {d} KB live", .{ (h.refused + 1023) / 1024, why, h.backing.?.committed / 1024, h.live_bytes / 1024 }) catch "out of memory: the cell heap could not grow";
        }
        if (h.exhausted) {
            const fs = h.freeStats();
            return std.fmt.bufPrint(buf, "the cell heap is full: asked for {d} KB, largest free run {d} KB, live {d} of {d} KB, {d} KB free in {d} runs", .{ (h.refused + 1023) / 1024, fs.largest / 1024, h.live_bytes / 1024, h.region.len / 1024, fs.free / 1024, fs.runs }) catch "the cell heap is full";
        }
        if (h.meta_refused > 0) return std.fmt.bufPrint(buf, "the bookkeeping heap refused {d} KB", .{(h.meta_refused + 1023) / 1024}) catch "the bookkeeping heap is full";
        return "a heap of the embedder's refused";
    }

    /// The cells in address order, from the region's start to `top`.
    pub const Walk = struct {
        h: *const Heap,
        at: usize = 0,
        pub fn next(w: *Walk) ?*Cell {
            if (w.at >= w.h.top and w.at < w.h.ltop) w.at = w.h.ltop;
            if (w.at >= w.h.region.len) return null;
            const c: *Cell = @ptrCast(@alignCast(w.h.region.ptr + w.at));
            w.at = (w.at + c.size + align_bytes - 1) & ~@as(usize, align_bytes - 1);
            return c;
        }
    };
    pub fn walk(h: *const Heap) Walk {
        return .{ .h = h };
    }

    /// One space's sweep, `lo` to `hi`: live bytes back. The small space's
    /// last stretch lowers its top; the large space's first raises its
    /// bottom: either way the room between them grows.
    fn sweepSpace(h: *Heap, lo: usize, hi: usize, large: bool) usize {
        var live: usize = 0;
        var at: usize = lo;
        var run_at: usize = 0;
        var run_cells: usize = 0;
        var run_class0: u8 = 0;
        while (at < hi) {
            const c: *Cell = @ptrCast(@alignCast(h.region.ptr + at));
            const size: usize = c.size;
            if (c.marked) {
                if (run_cells > 0) {
                    if (large and run_at == lo) {
                        if (h.stress) @memset(h.region[run_at..at], 0xAA);
                        h.clearBit(run_at);
                        h.ltop = at;
                    } else h.closeRun(run_at, at, run_cells, run_class0);
                }
                run_cells = 0;
                c.marked = false;
                live += size;
                at += size;
                continue;
            }
            if (c.kind != .free) if (h.finalizer) |f| f(h, c);
            if (run_cells == 0) {
                run_at = at;
                run_class0 = c.class;
            } else h.clearBit(at);
            run_cells += 1;
            at += size;
        }
        if (run_cells > 0) {
            if (!large) {
                // The last stretch reaches the top: the top comes down.
                if (h.stress) @memset(h.region[run_at..hi], 0xAA);
                h.clearBit(run_at);
                h.top = run_at;
            } else if (run_at == lo) {
                // The whole large space is free.
                if (h.stress) @memset(h.region[run_at..hi], 0xAA);
                h.clearBit(run_at);
                h.ltop = hi;
            } else h.closeRun(run_at, hi, run_cells, run_class0);
        }
        return live;
    }

    /// A stretch of `cells` dead or free cells from `start` to `end`,
    /// between live ones: a lone dead small cell onto its class's list,
    /// anything else a free run.
    fn closeRun(h: *Heap, start: usize, end: usize, cells: usize, class0: u8) void {
        const size = end - start;
        if (h.stress) @memset(h.region[start + @sizeOf(FreeCell) .. end], 0xAA);
        if (cells == 1 and class0 < classes.len and classes[class0] == size) {
            const fc: *FreeCell = @ptrCast(@alignCast(h.region.ptr + start));
            fc.header = .{ .kind = .free, .class = class0, .size = @intCast(size) };
            fc.next = h.free[class0];
            h.free[class0] = fc;
            return;
        }
        h.pushRun(start, size);
    }

    fn takeFree(h: *Heap, ci: u8) ?*Cell {
        const f = h.free[ci] orelse return null;
        h.free[ci] = f.next;
        return @ptrCast(f);
    }

    /// Fresh bytes from the region's top.
    fn bump(h: *Heap, size: u32) ?*Cell {
        const start = h.top;
        if (start + size > h.ltop) return null;
        if (h.backing) |b| b.ensureLow(start + size) catch {
            h.commit_refused = true;
            h.collect_owed = true;
            return null;
        };
        h.top = start + size;
        h.setBit(start);
        return @ptrCast(@alignCast(h.region.ptr + start));
    }

    /// Fresh bytes from the large space's bottom, downwards.
    fn bumpLarge(h: *Heap, size: u32) ?*Cell {
        if (h.ltop - h.top < size) return null;
        if (h.backing) |b| b.ensureHigh(h.ltop - size) catch {
            h.commit_refused = true;
            h.collect_owed = true;
            return null;
        };
        h.ltop -= size;
        h.setBit(h.ltop);
        return @ptrCast(@alignCast(h.region.ptr + h.ltop));
    }

    /// The cell a word points into, if it is one: at a cell's start, or
    /// inside a small cell (a Zig local may hold an interior pointer —
    /// a function's data — with the object itself dead in registers).
    fn cellAt(h: *const Heap, word: usize) ?*Cell {
        const base = @intFromPtr(h.region.ptr);
        if (word < base or word % 8 != 0) return null;
        const off = word - base;
        if (off >= h.region.len or (off >= h.top and off < h.ltop)) return null;
        var idx = (word - base) / align_bytes;
        var back: usize = 0;
        while (back <= large_threshold / align_bytes) : (back += 1) {
            if (idx / 8 < h.cell_map.len and (h.cell_map[idx / 8] >> @intCast(idx % 8)) & 1 != 0) {
                const c: *Cell = @ptrCast(@alignCast(h.region.ptr + idx * align_bytes));
                return if (word < @intFromPtr(c) + c.size) c else null;
            }
            if (idx == 0) break;
            idx -= 1;
        }
        return null;
    }

    /// Every word of the native stack between `lo` and `hi` that names
    /// a cell keeps it (and what it references).
    fn scanStack(h: *const Heap, m: *Marker, lo: usize, hi: usize) void {
        var at = lo & ~@as(usize, 7);
        while (at + 8 <= hi) : (at += 8) {
            const word = @as(*const usize, @ptrFromInt(at)).*;
            if (h.cellAt(word)) |c| {
                if (c.kind != .free) m.markCell(c);
            } else if (h.externalAt(word)) |c| m.markCell(c);
        }
    }

    pub fn traceCell(h: *Heap, cell: *Cell, m: *Marker) void {
        h.tracer(h, cell, m);
    }

    /// A store of a reference into a cell: where a generational
    /// collector remembers old-to-young pointers. Nothing moves yet.
    pub inline fn writeBarrier(h: *Heap, into: *Cell, v: Value) void {
        _ = h;
        _ = into;
        _ = v;
    }

    /// The mark: every root, the native stack, then the drain and the
    /// ephemerons to their fixpoint. A collection's, and a census's.
    fn markAll(h: *Heap, m: *Marker) void {
        const prof = h.prof;
        {
            const g = profile.enter(prof, "gc mark: roots", false);
            defer g.leave();
            m.section("cells natives hold (temps)");
            for (h.temps.items) |c| m.markCell(c);
            for (h.roots.items) |r| {
                m.section(r.name);
                r.trace(r.ctx, m);
            }
        }
        // The native stack, registers included (spilled here first).
        if (h.stack_hi != 0 and h.cell_map.len > 0) {
            const g = profile.enter(prof, "gc mark: native stack", false);
            defer g.leave();
            m.section("the native stack");
            var spill: [16]usize = @splat(0);
            spillRegisters(&spill);
            const lo = @min(@intFromPtr(&spill), @frameAddress());
            if (!h.externals_sorted) {
                std.mem.sortUnstable(External, h.externals.items, {}, struct {
                    fn lt(_: void, a: External, b: External) bool {
                        return a.lo < b.lo;
                    }
                }.lt);
                h.externals_sorted = true;
            }
            h.scanStack(m, lo, h.stack_hi);
        }
        // Drain; then let weak tables mark what their live keys keep,
        // and drain again, until nothing new is marked.
        while (true) {
            {
                const g = profile.enter(prof, "gc mark: trace", false);
                defer g.leave();
                while (m.stack.pop()) |c| m.trace(c);
            }
            const w = h.weak orelse break;
            const g = profile.enter(prof, "gc mark: weak", false);
            defer g.leave();
            m.section("ephemerons (weak tables' live keys, detached trees)");
            if (!w.ephemerons(w.ctx, m)) break;
        }
    }

    /// A census of what is live (see `Census`): a mark as a collection's,
    /// counting each cell under its label as it is reached, then the marks
    /// cleared — nothing is swept, no weak entry dropped. The embedder
    /// undoes what its tracers note in passing (a dead realm's `seen`).
    /// Run it after a collection, so what it walks is what was live.
    pub fn census(h: *Heap, cs: *Census) void {
        var m: Marker = .{ .heap = h, .stack = h.mark_stack, .census = cs };
        m.stack.clearRetainingCapacity();
        defer h.mark_stack = m.stack;
        h.markAll(&m);
        for (h.externals.items) |e| if (e.cell.marked) {
            cs.external_bytes += e.hi - e.lo;
        };
        var w = h.walk();
        while (w.next()) |c| {
            c.marked = false;
            c._pad = 0;
        }
    }

    /// Mark from every root, sweep every cell not marked onto its free
    /// list.
    pub fn collect(h: *Heap) void {
        const c0: u64 = if (h.gc_clock) |clk| clk() else 0;
        defer if (h.gc_clock) |clk| {
            const c1 = clk();
            h.gc_ns += c1 -% c0;
            h.last_end_ns = c1;
            h.last_pause_ns = c1 -% c0;
        };
        const prof = h.prof;
        const t0: u64 = if (prof) |p| p.clock() else 0;
        const g_mark = profile.enter(prof, "gc mark", true);
        var g_sweep: profile.Guard = .{ .p = null };
        const allocated = h.allocated_since;
        // What asked for it (the profiler counts each).
        const why: profile.GcWhy = if (h.allocated_since >= h.threshold) .cells else if (h.foreign_since >= h.foreign_stride) .bookkeeping else if (h.room() < h.region.len / 8) .room else .other;
        var t_mark: u64 = 0;
        defer if (prof) |p| {
            g_sweep.leave();
            const t1 = p.clock();
            p.collected(t1 -% t0, t_mark -% t0, t1 -% t_mark, allocated, h.live_bytes, why);
        };
        // The mark stack is kept between collections: a fresh list each
        // time grew through every size class again — cheap with a bump
        // allocator that extends its last block, a copy per step with a
        // real one (found by the script domain's bench, 2026-09-25).
        var m: Marker = .{ .heap = h, .stack = h.mark_stack };
        m.stack.clearRetainingCapacity();
        defer h.mark_stack = m.stack;
        h.markAll(&m);
        if (h.weak) |w| w.clear(w.ctx);
        // The payloads of the cells about to die leave the registry (the
        // sweep's finaliser frees them).
        {
            var n: usize = 0;
            for (h.externals.items) |e| if (e.cell.marked) {
                h.externals.items[n] = e;
                n += 1;
            };
            h.externals.shrinkRetainingCapacity(n);
        }
        g_mark.leave();
        if (prof) |p| {
            t_mark = p.clock();
            g_sweep = profile.enter(prof, "gc sweep", true);
        }
        // The sweep: every dead cell finalized, and the free space made
        // anew — each stretch of neighbouring dead and free cells one free
        // run (a lone dead small cell back on its class's list), the
        // stretch that ends at the top given back to the room above it.
        h.free = @splat(null);
        h.bins = @splat(@splat(null));
        h.bin_bits = @splat(0);
        h.lab = 0;
        h.lab_end = 0;
        // The large space first, so the small space's runs never see an
        // `ltop` about to move.
        // In use before: what the last sweep left live, and what was
        // allocated since.
        const in_use = (h.region.len -| h.free_after) + allocated;
        var live = h.sweepSpace(h.ltop, h.region.len, true);
        live += h.sweepSpace(0, h.top, false);
        h.last_freed = in_use -| live;
        h.free_after = h.region.len - live;
        h.live_bytes = live;
        h.collections += 1;
        h.allocated_since = 0;
        h.foreign_since = 0;
        // The next collection after as much again as is live, at least
        // 1 MB — capped so a large region still collects before it fills
        // (a longer stride let the top run through the region class by
        // class and left a small heap out of memory with little live).
        h.threshold = @min(@max(@min(1 << 20, h.region.len / 4), live), @max(h.region.len / 4, 1 << 16));
        if (h.drop_block_cache) |drop| drop(h, false);
        if (h.backing != null) h.giveBack();
        if (h.after_collect) |f| f(h);
    }

    /// After a sweep, over a reserve: the room between the spaces given
    /// back but a slack either side, and the inside of each free run of
    /// `hollow_min` or more, when the free space is more than the slack.
    /// The slack is what a page reuses before its next collection
    /// without a commit and decommit each time: 4 MB, or half what is
    /// live when that is more (a collection comes after about as much
    /// again as is live is allocated, `threshold`).
    fn giveBack(h: *Heap) void {
        const b = h.backing.?;
        b.fell(h.top);
        b.rose(h.ltop);
        if (h.stress) return; // its poisoning writes inside free runs
        const slack = @max(4 << 20, h.live_bytes / 2);
        if (b.committed <= h.live_bytes + slack) return;
        _ = b.trimKeep(h.top, h.ltop, slack / 2);
        if (b.committed <= h.live_bytes + slack) return;
        for (h.bins) |space| for (space) |head| {
            var it = head;
            while (it) |fc| : (it = fc.next) {
                if (fc.header.size < hollow_min) continue;
                const at = @intFromPtr(fc) - @intFromPtr(h.region.ptr);
                b.decommitRange(at + @sizeOf(FreeCell), fc.header.size - @sizeOf(FreeCell));
            }
        };
    }
};

/// The least free run a collection gives back the inside of.
pub const hollow_min: usize = 1 << 20;

/// The callee-saved registers into `out`, so a cell held only in one
/// is found on the stack by the scan.
fn spillRegisters(out: *[16]usize) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\stp x19, x20, [%[o]]
            \\stp x21, x22, [%[o], #16]
            \\stp x23, x24, [%[o], #32]
            \\stp x25, x26, [%[o], #48]
            \\stp x27, x28, [%[o], #64]
            \\str x29, [%[o], #80]
            :
            : [o] "r" (out),
            : .{ .memory = true }),
        // Zig's native x86 assembler needs a literal base register
        // in memory operands. Keep the output pointer in a caller-
        // saved register so none of the roots are displaced by it.
        .x86_64 => asm volatile (
            \\movq %%rbx, 0(%%rax)
            \\movq %%rbp, 8(%%rax)
            \\movq %%r12, 16(%%rax)
            \\movq %%r13, 24(%%rax)
            \\movq %%r14, 32(%%rax)
            \\movq %%r15, 40(%%rax)
            :
            : [o] "{rax}" (out),
            : .{ .memory = true }),
        else => {},
    }
}

// ------------------------------------------------------------- tests

const TestCell = extern struct { header: Cell, ref: ?*Cell, payload: u64 };

fn testTrace(_: *Heap, cell: *Cell, m: *Marker) void {
    if (cell.kind == .bytes) return;
    const t = cell.as(TestCell);
    m.markCell(t.ref);
}

const TestRoots = struct {
    keep: std.ArrayList(*Cell) = .empty,
    fn trace(ctx: *anyopaque, m: *Marker) void {
        const self: *TestRoots = @ptrCast(@alignCast(ctx));
        for (self.keep.items) |c| m.markCell(c);
    }
};

test "heap: cells survive through roots and references, garbage is reused" {
    const region = try std.testing.allocator.alloc(u8, 64 << 10);
    defer std.testing.allocator.free(region);
    var h = Heap.init(region, std.testing.allocator, testTrace);
    defer h.deinit();
    var roots: TestRoots = .{};
    defer roots.keep.deinit(std.testing.allocator);
    try h.addRoot(.{ .ctx = &roots, .trace = TestRoots.trace });
    const a = try h.alloc(.object, @sizeOf(TestCell));
    const b = try h.alloc(.object, @sizeOf(TestCell));
    a.as(TestCell).ref = b; // b reachable through a
    a.as(TestCell).payload = 7;
    b.as(TestCell).payload = 9;
    try roots.keep.append(std.testing.allocator, a);
    const garbage = try h.alloc(.object, @sizeOf(TestCell));
    garbage.as(TestCell).payload = 42;
    h.collect();
    try std.testing.expectEqual(@as(u64, 7), a.as(TestCell).payload);
    try std.testing.expectEqual(@as(u64, 9), b.as(TestCell).payload);
    try std.testing.expectEqual(@as(usize, 2 * classes[Heap.classOf(@sizeOf(TestCell)).?]), h.live_bytes);
    // The freed cell is handed out again.
    const again = try h.alloc(.object, @sizeOf(TestCell));
    try std.testing.expectEqual(garbage, again);
    try std.testing.expectEqual(@as(u64, 0), again.as(TestCell).payload);
}

test "heap: a large cell and a full region" {
    const region = try std.testing.allocator.alloc(u8, 16 << 10);
    defer std.testing.allocator.free(region);
    var h = Heap.init(region, std.testing.allocator, testTrace);
    defer h.deinit();
    const big = try h.alloc(.bytes, 4096);
    try std.testing.expectEqual(@as(u8, 0xff), big.class);
    // Fill the region with garbage: collecting at safe points keeps it going.
    var n: usize = 0;
    while (n < 10000) : (n += 1) {
        if (h.wantsCollect()) h.collect();
        _ = try h.alloc(.bytes, 64);
    }
    try std.testing.expect(h.collections > 0);
    // Without a safe point the region fills and says so.
    var m: usize = 0;
    while (m < 10000) : (m += 1) _ = h.alloc(.bytes, 64) catch break;
    try std.testing.expect(m < 10000);
}

test "heap: free runs: dead cells of any size serve any request, across collections" {
    const ta = std.testing.allocator;
    const region = try ta.alloc(u8, 256 << 10);
    defer ta.free(region);
    var h = Heap.init(region, ta, testTrace);
    defer h.deinit();
    h.stress = true; // freed bytes poisoned: a live cell overwritten shows
    var roots: TestRoots = .{};
    defer roots.keep.deinit(ta);
    try h.addRoot(.{ .ctx = &roots, .trace = TestRoots.trace });
    // The region filled with small garbage: after a collection one large
    // cell of most of it fits (a dead small cell once served only its class).
    while (true) _ = h.alloc(.object, @sizeOf(TestCell)) catch break;
    h.collect();
    try std.testing.expectEqual(@as(usize, 0), h.top);
    const big = try h.alloc(.bytes, 200 << 10);
    // And large garbage serves small cells.
    h.collect();
    _ = big;
    var k: usize = 0;
    while (k < 4000) : (k += 1) _ = try h.alloc(.object, @sizeOf(TestCell));
    h.collect();
    // A growing large cell with small cells between, some kept, as a
    // stream read into one string grows: every round frees the last
    // and needs a larger one, so only neighbours made one serve it.
    var size: usize = 4 << 10;
    var round: u64 = 0;
    while (round < 300) : (round += 1) {
        const c = try h.alloc(.bytes, size);
        const bytes: [*]u8 = @ptrCast(c);
        @memset(bytes[@sizeOf(Cell)..size], @truncate(round));
        var j: usize = 0;
        while (j < 8) : (j += 1) {
            const s = try h.alloc(.object, @sizeOf(TestCell));
            s.as(TestCell).payload = round * 8 + j;
            if (j == 0 and round % 16 == 0 and roots.keep.items.len < 12) try roots.keep.append(ta, s);
        }
        try std.testing.expectEqual(@as(u8, @truncate(round)), bytes[size - 1]);
        size = if (size >= 96 << 10) 4 << 10 else size + (5 << 10);
        h.collect();
        // The kept cells untouched, the accounts whole.
        for (roots.keep.items, 0..) |r, i| try std.testing.expectEqual(@as(u64, i * 16 * 8), r.as(TestCell).payload);
        const fs = h.freeStats();
        try std.testing.expectEqual(region.len - h.live_bytes, fs.free);
        try std.testing.expect(fs.largest >= 96 << 10);
    }
}

test "heap: over a reserve the spaces commit as they grow, a refusal is out of memory, and a collection gives back" {
    const ta = std.testing.allocator;
    const host = commit.host;
    host.clear();
    defer host.clear();
    const bytes = 64 << 20;
    const mem = try ta.alignedAlloc(u8, .fromByteUnits(commit.page), bytes);
    defer ta.free(mem);
    var bits: [commit.Region.bitsFor(bytes)]u64 = undefined;
    var region = commit.Region.init(mem, &bits, &host.ops);
    var h = Heap.init(mem, ta, testTrace);
    defer h.deinit();
    h.backing = &region;
    var roots: TestRoots = .{};
    defer roots.keep.deinit(ta);
    try h.addRoot(.{ .ctx = &roots, .trace = TestRoots.trace });
    // Small cells up from the start, large ones down from the end; every
    // third kept.
    var i: usize = 0;
    while (i < 6000) : (i += 1) {
        const c = try h.alloc(if (i % 10 == 0) .bytes else .object, if (i % 10 == 0) 64 << 10 else @sizeOf(TestCell));
        if (i % 3 == 0) try roots.keep.append(ta, c);
    }
    try std.testing.expect(region.isCommitted(0) and region.isCommitted(bytes - 1));
    try std.testing.expect(!region.isCommitted(bytes / 4));
    try std.testing.expectEqual(host.committed, region.committed);
    const grown = region.committed;
    // A refused commit is the allocation's out of memory.
    host.limit = host.committed;
    var refused = false;
    var n: usize = 0;
    while (n < 100000) : (n += 1) {
        _ = h.alloc(.bytes, 64 << 10) catch {
            refused = true;
            break;
        };
    }
    try std.testing.expect(refused and h.exhausted);
    host.limit = std.math.maxInt(usize);
    // Drop most of what is kept: the collection gives back the room
    // between the spaces past a slack, and the inside of large runs.
    roots.keep.shrinkRetainingCapacity(roots.keep.items.len / 20);
    h.collect();
    try std.testing.expect(region.committed < grown);
    try std.testing.expect(region.committed <= h.live_bytes + @max(4 << 20, h.live_bytes / 2) + 2 * commit.default_step + (1 << 20));
    try std.testing.expectEqual(host.committed, region.committed);
    // Every cell, and every free run's header, lies in committed pages;
    // allocating again through the hollow runs works.
    i = 0;
    while (i < 3000) : (i += 1) {
        const c = try h.alloc(if (i % 14 == 0) .bytes else .object, if (i % 14 == 0) 100 << 10 else @sizeOf(TestCell));
        if (i % 2 == 0) try roots.keep.append(ta, c);
    }
    var w = h.walk();
    while (w.next()) |c| {
        const at = @intFromPtr(c) - @intFromPtr(mem.ptr);
        try std.testing.expect(region.isCommitted(at));
        if (c.kind != .free) {
            var p = at & ~(commit.page - 1);
            while (p < at + c.size) : (p += commit.page) try std.testing.expect(region.isCommitted(p));
        }
    }
    h.collect();
    try std.testing.expectEqual(host.committed, region.committed);
}

test "heap: over a reserve a large free run between live cells is given back inside, and taken again" {
    const ta = std.testing.allocator;
    const host = commit.host;
    host.clear();
    defer host.clear();
    const bytes = 32 << 20;
    const mem = try ta.alignedAlloc(u8, .fromByteUnits(commit.page), bytes);
    defer ta.free(mem);
    var bits: [commit.Region.bitsFor(bytes)]u64 = undefined;
    var region = commit.Region.init(mem, &bits, &host.ops);
    var h = Heap.init(mem, ta, testTrace);
    defer h.deinit();
    h.backing = &region;
    var roots: TestRoots = .{};
    defer roots.keep.deinit(ta);
    try h.addRoot(.{ .ctx = &roots, .trace = TestRoots.trace });
    try roots.keep.append(ta, try h.alloc(.bytes, 64 << 10));
    for (0..120) |_| _ = try h.alloc(.bytes, 64 << 10);
    try roots.keep.append(ta, try h.alloc(.bytes, 64 << 10));
    const before = region.committed;
    h.collect();
    try std.testing.expect(region.hollowed and region.committed < before - (6 << 20));
    try std.testing.expectEqual(host.committed, region.committed);
    // The run serves large cells again, each committed before use.
    for (0..100) |_| {
        const c = try h.alloc(.bytes, 64 << 10);
        const at = @intFromPtr(c) - @intFromPtr(mem.ptr);
        var p = at & ~(commit.page - 1);
        while (p < at + c.size) : (p += commit.page) try std.testing.expect(region.isCommitted(p));
        @memset(@as([*]u8, @ptrCast(c))[@sizeOf(Cell) .. 64 << 10], 0x33);
    }
}
