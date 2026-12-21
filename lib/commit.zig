//! Memory a program reserves and commits as it grows (DESIGN, "Committed
//! memory"; ROADMAP's locked "Memory" row). A `Region` is a stretch of a
//! program's own address space, page-aligned and a whole number of
//! pages: on the board a static the image declares reserved
//! (`usys.reserved`), which the kernel leaves not committed at spawn; on
//! the host a buffer. An allocator over it commits the pages it is about
//! to use (`ensureLow` as a top grows up, `ensureHigh` as one grows
//! down, `commitRange` for a hollow run taken again) and gives pages
//! back (`trim` above a top that fell, `decommitRange` for the inside
//! of a large free run). A refused commit is an ordinary error carrying
//! why (`Refusal`), which an allocator turns into its own out of memory;
//! nothing here ever kills the program.
//!
//! The region keeps a bit per page (set: committed), so it asks the
//! kernel only for pages that change and counts exactly what it holds
//! (`committed`): what the page's account is charged for it.
//!
//! Where the calls go is `Ops`: the kernel's `mem_commit` and
//! `mem_decommit` on the board (`usys.commit_ops`), and on the host a
//! stand-in that only counts, with a settable limit (`host`), so a
//! refusal can be had in a host test.
//!
//! The step. A commit is one call that charges, promises and makes the
//! page tables for its pages, no TLB work; a decommit unmaps and must
//! make every core forget the pages (a shootdown). So growth goes in
//! steps of `step` (a commit of a step ahead of the top, not a page at
//! a time), and giving back happens only when asked (`trim`, which a
//! program calls where it has just freed a lot: after a collection, at
//! a navigation), and only when at least `trim_min` would go, keeping a
//! step above the top: a top that swings by less than that never
//! commits and decommits the same pages twice.
const std = @import("std");
const builtin = @import("builtin");

pub const page: usize = 4096;

/// Why a commit was refused (on the board, `mem_commit`'s x1).
pub const Refusal = error{
    /// An account in the program's chain is full.
    AccountFull,
    /// The machine's free frames are all promised.
    FramesPromised,
    /// The program's kernel-object account has no room for the tables.
    KobjFull,
    /// The region's own end: the request does not fit its reservation.
    Ceiling,
};

/// What a region asks for commits and decommits with.
pub const Ops = struct {
    /// Commit [va, va+len) (page-aligned, every page not committed).
    commit: *const fn (va: usize, len: usize) Refusal!void,
    /// Give back [va, va+len) (page-aligned, every page committed).
    /// False when it could not (a device holds the memory; no room for
    /// the kernel's map): the pages stay committed.
    decommit: *const fn (va: usize, len: usize) bool,
};

/// The default step: 256 KB. A heap that grows to 96 MB commits in 384
/// calls; a top is at most this far below what is charged for it.
pub const default_step: usize = 256 << 10;
/// The least a `trim` gives back: 1 MB (256 pages, one shootdown).
pub const trim_min: usize = 1 << 20;

pub const Region = struct {
    /// The reservation: the region's ceiling.
    mem: []align(page) u8,
    /// A bit per page, set when committed (`bitsFor` sizes it).
    bits: []u64,
    ops: *const Ops,
    step: usize = default_step,
    /// Bytes committed now, and the most ever.
    committed: usize = 0,
    peak: usize = 0,
    /// Every page in [low_top, lo) is committed, where low_top is the
    /// allocator's bottom-up top (`ensureLow`'s fast path); likewise
    /// [hi, high_bottom) for a space growing down.
    lo: usize = 0,
    hi: usize,
    /// A run inside was given back (`decommitRange`): a top that falls
    /// must look for it (`fell`, `rose`).
    hollowed: bool = false,
    /// Calls made, for a program's report: commits, decommits, refusals.
    commits: u64 = 0,
    decommits: u64 = 0,
    refusals: u64 = 0,
    /// The last refusal's reason (null: none yet).
    last_refusal: ?Refusal = null,

    /// The u64 words of bits a region of `bytes` needs.
    pub fn bitsFor(comptime bytes: usize) usize {
        return (bytes / page + 63) / 64;
    }

    /// A region over `mem`, nothing committed (a reserve, as spawn
    /// leaves it). `bits` holds `bitsFor(mem.len)` words.
    pub fn init(mem: []align(page) u8, bits: []u64, ops: *const Ops) Region {
        std.debug.assert(mem.len % page == 0);
        std.debug.assert(bits.len * 64 >= mem.len / page);
        @memset(bits, 0);
        return .{ .mem = mem, .bits = bits, .ops = ops, .hi = mem.len };
    }

    inline fn isSet(r: *const Region, p: usize) bool {
        return r.bits[p / 64] & (@as(u64, 1) << @intCast(p % 64)) != 0;
    }

    inline fn put(r: *Region, p: usize, on: bool) void {
        const m = @as(u64, 1) << @intCast(p % 64);
        if (on) r.bits[p / 64] |= m else r.bits[p / 64] &= ~m;
    }

    /// Commit every page of [from, to) (offsets, page-aligned) not yet
    /// committed, in runs; all or nothing per run, and a refusal stops
    /// at the run it met (what was committed before it stays).
    fn commitPages(r: *Region, from: usize, to: usize) Refusal!void {
        var p = from / page;
        const end = to / page;
        while (p < end) {
            if (r.isSet(p)) {
                p += 1;
                continue;
            }
            var q = p + 1;
            while (q < end and !r.isSet(q)) q += 1;
            r.commits += 1;
            r.ops.commit(@intFromPtr(r.mem.ptr) + p * page, (q - p) * page) catch |e| {
                r.refusals += 1;
                r.last_refusal = e;
                return e;
            };
            for (p..q) |i| r.put(i, true);
            r.committed += (q - p) * page;
            r.peak = @max(r.peak, r.committed);
            p = q;
        }
    }

    /// Give back every committed page of [from, to), in runs.
    fn decommitPages(r: *Region, from: usize, to: usize) void {
        var p = from / page;
        const end = to / page;
        while (p < end) {
            if (!r.isSet(p)) {
                p += 1;
                continue;
            }
            var q = p + 1;
            while (q < end and r.isSet(q)) q += 1;
            r.decommits += 1;
            if (r.ops.decommit(@intFromPtr(r.mem.ptr) + p * page, (q - p) * page)) {
                for (p..q) |i| r.put(i, false);
                r.committed -= (q - p) * page;
            }
            p = q;
        }
    }

    /// Make [0, end) usable for a space growing up from the region's
    /// start whose top is about to reach `end` (bytes): a step ahead,
    /// not past `hi`'s side or the region's end. `Ceiling` when `end`
    /// is past the region.
    pub inline fn ensureLow(r: *Region, end: usize) Refusal!void {
        if (end <= r.lo) return;
        return r.growLow(end);
    }

    fn growLow(r: *Region, end: usize) Refusal!void {
        if (end > r.mem.len) return Refusal.Ceiling;
        const want = std.mem.alignForward(usize, end, page);
        const ahead = @min(@max(want, std.mem.alignForward(usize, end + r.step / 2, r.step)), r.mem.len);
        // The step ahead is a convenience: refused, try for just what
        // is needed before saying no.
        const from = std.mem.alignBackward(usize, r.lo, page);
        r.commitPages(from, ahead) catch {
            try r.commitPages(from, want);
            r.lo = want;
            return;
        };
        r.lo = ahead;
    }

    /// Make [start, len) usable for a space growing down from the
    /// region's end whose bottom is about to reach `start`.
    pub inline fn ensureHigh(r: *Region, start: usize) Refusal!void {
        if (start >= r.hi) return;
        return r.growHigh(start);
    }

    fn growHigh(r: *Region, start: usize) Refusal!void {
        const want = std.mem.alignBackward(usize, start, page);
        const from_top = r.mem.len - start;
        const ahead_len = std.mem.alignForward(usize, from_top + r.step / 2, r.step);
        const ahead = if (ahead_len >= r.mem.len) 0 else @min(want, r.mem.len - ahead_len);
        const to = std.mem.alignForward(usize, r.hi, page);
        r.commitPages(ahead, to) catch {
            try r.commitPages(want, to);
            r.hi = want;
            return;
        };
        r.hi = ahead;
    }

    /// Commit [off, off+len) (rounded out to pages): a run given back
    /// inside, taken again.
    pub fn commitRange(r: *Region, off: usize, len: usize) Refusal!void {
        if (len == 0) return;
        if (off + len > r.mem.len) return Refusal.Ceiling;
        try r.commitPages(std.mem.alignBackward(usize, off, page), std.mem.alignForward(usize, off + len, page));
    }

    /// Give back the whole pages inside [off, off+len): the inside of a
    /// large free run. The region notes that a run below a top may now
    /// be hollow (see `fell`).
    pub fn decommitRange(r: *Region, off: usize, len: usize) void {
        const from = std.mem.alignForward(usize, off, page);
        const to = std.mem.alignBackward(usize, off + len, page);
        if (to <= from) return;
        r.hollowed = true;
        r.decommitPages(from, to);
    }

    /// The bottom-up space's top fell to `top`: when runs were given
    /// back inside, the committed stretch above the top ends at the
    /// first page given back (so growth commits it again).
    pub fn fell(r: *Region, top: usize) void {
        if (!r.hollowed) return;
        var p = std.mem.alignBackward(usize, top, page) / page;
        const end = r.lo / page;
        while (p < end and r.isSet(p)) p += 1;
        r.lo = @min(r.lo, @max(p * page, top));
    }

    /// The top-down space's bottom rose to `bottom`: as `fell`.
    pub fn rose(r: *Region, bottom: usize) void {
        if (!r.hollowed) return;
        var p = std.mem.alignForward(usize, bottom, page) / page;
        const start = std.mem.alignForward(usize, r.hi, page) / page;
        while (p > start and r.isSet(p - 1)) p -= 1;
        r.hi = @max(r.hi, @min(p * page, bottom));
    }

    /// Give back what lies between a bottom-up top (`low_top`) and a
    /// top-down bottom (`high_bottom`; the region's length when there
    /// is none), keeping a step past each, when at least `trim_min`
    /// would go. What a program calls where it has just freed: after a
    /// collection, at a navigation. Returns the bytes given back.
    pub fn trim(r: *Region, low_top: usize, high_bottom: usize) usize {
        return r.trimKeep(low_top, high_bottom, r.step);
    }

    /// `trim`, keeping `keep` bytes past each frontier.
    pub fn trimKeep(r: *Region, low_top: usize, high_bottom: usize, keep: usize) usize {
        const keep_lo = @min(std.mem.alignForward(usize, low_top + keep, page), r.mem.len);
        const keep_hi = if (high_bottom >= r.mem.len) r.mem.len else std.mem.alignBackward(usize, high_bottom -| keep, page);
        if (keep_hi <= keep_lo) return 0;
        // Only what is committed there counts toward the minimum.
        var n: usize = 0;
        var p = keep_lo / page;
        while (p < keep_hi / page) : (p += 1) {
            if (r.isSet(p)) n += page;
        }
        if (n < trim_min) return 0;
        const before = r.committed;
        r.decommitPages(keep_lo, keep_hi);
        r.lo = @min(r.lo, keep_lo);
        r.hi = @max(r.hi, keep_hi);
        return before - r.committed;
    }

    /// Give back everything past the first `keep` bytes (a navigation:
    /// the region starts over). Returns the bytes given back.
    pub fn reset(r: *Region, keep: usize) usize {
        const from = std.mem.alignForward(usize, @min(keep, r.mem.len), page);
        const before = r.committed;
        r.decommitPages(from, r.mem.len);
        r.lo = @min(r.lo, from);
        r.hi = r.mem.len;
        r.hollowed = false;
        // A page the kernel refused to give back stays, counted.
        return before - r.committed;
    }

    /// Is the page holding byte `off` committed? (Tests, checks.)
    pub fn isCommitted(r: *const Region, off: usize) bool {
        return r.isSet(off / page);
    }

    /// "AccountFull" and the like, as words for a log line.
    pub fn refusalText(e: Refusal) []const u8 {
        return switch (e) {
            Refusal.AccountFull => "an account in the chain is full",
            Refusal.FramesPromised => "the machine's frames are all promised",
            Refusal.KobjFull => "no room for page tables",
            Refusal.Ceiling => "the region's end",
        };
    }
};

/// The host's stand-in: nothing to map (the region is an ordinary
/// buffer), a count of what every region holds, and a limit a test sets
/// to make commits refused. A page given back is poisoned in a test
/// (`poison`), so a test that reads it after is caught.
pub const host = struct {
    /// What all regions hold (bytes).
    pub var committed: usize = 0;
    /// Commits past this are refused (`AccountFull`).
    pub var limit: usize = std.math.maxInt(usize);
    /// What every refusal says (a test may set `FramesPromised`).
    pub var refuse_with: Refusal = Refusal.AccountFull;
    pub var commit_calls: u64 = 0;
    pub var decommit_calls: u64 = 0;
    /// Poison what is given back (tests: a read of it after shows); off
    /// in the host tools, whose times would pay for the stores.
    pub var poison: bool = builtin.is_test;

    fn commit(_: usize, len: usize) Refusal!void {
        commit_calls += 1;
        if (len > limit -| committed) return refuse_with;
        committed += len;
    }

    fn decommit(va: usize, len: usize) bool {
        decommit_calls += 1;
        committed -= len;
        if (poison) @memset(@as([*]u8, @ptrFromInt(va))[0..len], 0xde);
        return true;
    }

    pub const ops: Ops = .{ .commit = commit, .decommit = decommit };

    /// Back to no limit and nothing counted (between tests).
    pub fn clear() void {
        committed = 0;
        limit = std.math.maxInt(usize);
        refuse_with = Refusal.AccountFull;
        commit_calls = 0;
        decommit_calls = 0;
    }
};

/// A bump allocator over a region, committing as its end grows: what a
/// scratch that is reset whole (a picture's decode) is made from.
/// Refused commits are its out of memory.
pub const Bump = struct {
    region: *Region,
    end: usize = 0,
    /// Where it may not grow past (a part kept for something else at
    /// the region's top).
    limit: usize,

    pub fn init(region: *Region, limit: usize) Bump {
        return .{ .region = region, .limit = limit };
    }

    pub fn allocator(b: *Bump) std.mem.Allocator {
        return .{ .ptr = b, .vtable = &vtable };
    }

    pub fn reset(b: *Bump) void {
        b.end = 0;
    }

    pub const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const b: *Bump = @ptrCast(@alignCast(ctx));
        const base = @intFromPtr(b.region.mem.ptr);
        const start = alignment.forward(base + b.end) - base;
        if (start + len > b.limit) return null;
        b.region.ensureLow(start + len) catch return null;
        b.end = start + len;
        return b.region.mem.ptr + start;
    }

    fn resize(ctx: *anyopaque, mem: []u8, _: std.mem.Alignment, new_len: usize, _: usize) bool {
        const b: *Bump = @ptrCast(@alignCast(ctx));
        const off = @intFromPtr(mem.ptr) - @intFromPtr(b.region.mem.ptr);
        if (off + mem.len != b.end) return new_len <= mem.len;
        if (off + new_len > b.limit) return false;
        b.region.ensureLow(off + new_len) catch return false;
        b.end = off + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, mem, alignment, new_len, ra)) mem.ptr else null;
    }

    fn free(ctx: *anyopaque, mem: []u8, _: std.mem.Alignment, _: usize) void {
        const b: *Bump = @ptrCast(@alignCast(ctx));
        const off = @intFromPtr(mem.ptr) - @intFromPtr(b.region.mem.ptr);
        if (off + mem.len == b.end) b.end = off;
    }
};

const testing = std.testing;

fn testRegion(bytes: usize, bits: []u64) !Region {
    const mem = try testing.allocator.alignedAlloc(u8, .fromByteUnits(page), bytes);
    return Region.init(mem, bits, &host.ops);
}

test "commit: a region commits a step ahead of its top and counts exactly" {
    host.clear();
    defer host.clear();
    var bits: [Region.bitsFor(8 << 20)]u64 = undefined;
    var r = try testRegion(8 << 20, &bits);
    defer testing.allocator.free(r.mem);
    try r.ensureLow(100);
    try testing.expectEqual(default_step, r.committed);
    try testing.expectEqual(@as(u64, 1), r.commits);
    // Within the step: no call.
    try r.ensureLow(200 << 10);
    try testing.expectEqual(@as(u64, 1), r.commits);
    try r.ensureLow(300 << 10);
    try testing.expectEqual(@as(usize, 512 << 10), r.committed);
    try testing.expectEqual(host.committed, r.committed);
    // Down from the top: its own frontier.
    try r.ensureHigh((8 << 20) - 10);
    try testing.expectEqual(@as(usize, 768 << 10), r.committed);
    try testing.expect(r.isCommitted((8 << 20) - 1) and !r.isCommitted(4 << 20));
    // Past the end: the ceiling.
    try testing.expectError(Refusal.Ceiling, r.ensureLow((8 << 20) + 1));
}

test "commit: a refusal carries its reason and changes nothing past it" {
    host.clear();
    defer host.clear();
    var bits: [Region.bitsFor(4 << 20)]u64 = undefined;
    var r = try testRegion(4 << 20, &bits);
    defer testing.allocator.free(r.mem);
    host.limit = 600 << 10;
    try r.ensureLow(500 << 10); // a step and a half: two steps refused, the need granted
    try testing.expectEqual(@as(usize, 500 << 10), r.committed);
    try testing.expectError(Refusal.AccountFull, r.ensureLow(700 << 10));
    try testing.expectEqual(@as(usize, 500 << 10), r.committed);
    try testing.expectEqual(@as(?Refusal, Refusal.AccountFull), r.last_refusal);
    host.refuse_with = Refusal.FramesPromised;
    try testing.expectError(Refusal.FramesPromised, r.ensureLow(1 << 20));
    host.limit = std.math.maxInt(usize);
    try r.ensureLow(1 << 20);
}

test "commit: trim gives back above a fallen top with a step kept, and only enough to be worth it" {
    host.clear();
    defer host.clear();
    var bits: [Region.bitsFor(16 << 20)]u64 = undefined;
    var r = try testRegion(16 << 20, &bits);
    defer testing.allocator.free(r.mem);
    try r.ensureLow(10 << 20);
    const full = r.committed;
    // A top that fell by less than the minimum: nothing.
    try testing.expectEqual(@as(usize, 0), r.trim(full - (512 << 10), r.mem.len));
    // By 8 MB: all but a step above it.
    const gone = r.trim(2 << 20, r.mem.len);
    try testing.expectEqual(full - (2 << 20) - default_step, gone);
    try testing.expectEqual(host.committed, r.committed);
    try testing.expectEqual(@as(usize, (2 << 20) + default_step), r.lo);
    // Grown again: committed from where the trim left it.
    try r.ensureLow(3 << 20);
    try testing.expect(r.isCommitted(3 << 20) and r.committed >= 3 << 20);
    // A reset keeps only what it is told to.
    _ = r.reset(default_step);
    try testing.expectEqual(default_step, r.committed);
}

test "commit: a run given back inside is committed again when the top falls through it" {
    host.clear();
    defer host.clear();
    var bits: [Region.bitsFor(8 << 20)]u64 = undefined;
    var r = try testRegion(8 << 20, &bits);
    defer testing.allocator.free(r.mem);
    try r.ensureLow(6 << 20);
    r.decommitRange((1 << 20) + 100, 2 << 20);
    try testing.expect(!r.isCommitted(2 << 20) and r.isCommitted(1 << 20) and r.isCommitted((3 << 20) + 200));
    // The top falls to 1.5 MB: the committed stretch above it ends at
    // the hole, so growth commits the hole again.
    r.fell((1 << 20) + (512 << 10));
    try testing.expect(r.lo <= (1 << 20) + (512 << 10));
    try r.ensureLow(5 << 20);
    try testing.expect(r.isCommitted(2 << 20));
    try testing.expectEqual(host.committed, r.committed);
}

test "commit: a bump allocator commits as it goes and is refused like any allocator" {
    host.clear();
    defer host.clear();
    var bits: [Region.bitsFor(2 << 20)]u64 = undefined;
    var r = try testRegion(2 << 20, &bits);
    defer testing.allocator.free(r.mem);
    var b = Bump.init(&r, 1 << 20);
    const a = b.allocator();
    const x = try a.alloc(u8, 300 << 10);
    @memset(x, 1);
    try testing.expect(r.committed >= 300 << 10);
    host.limit = r.committed;
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 700 << 10));
    host.limit = std.math.maxInt(usize);
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 800 << 10)); // past its limit
}
