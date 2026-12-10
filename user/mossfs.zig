//! mossfs v3 — a copy-on-write, checksummed, crash-consistent filesystem
//! with per-block compression (LZ4) and FS-native encryption (AES-256-XTS).
//!
//! PURE library: std-only plus the moss static lib modules (lz4, xts),
//! driven through a sector-run BlockDev vtable — the same code runs in
//! fssvc over virtio-blk and in host unit tests over a RAM device, where
//! the crash-injection harness cuts the write stream at every point and
//! proves consistency.
//!
//! Design (see DESIGN.md):
//! - Never update in place. All state hangs off a superblock through
//!   checksummed BlockPtrs; every read verifies before anything else runs,
//!   so the tree is self-validating and torn/misdirected writes are
//!   detected. 8 rotating superblock slots (sectors 0..63); mount picks
//!   the highest txg whose full-slot checksum verifies. No fsck, ever.
//! - The logical unit is a 4K block; the physical unit is a 512B sector.
//!   A BlockPtr packs [flags u8 | psize u8 | sector u48] + an 8-byte
//!   csum/MAC. Data blocks are LZ4-compressed when that saves at least a
//!   sector (psize < 8); metadata is always a full 8-sector run. The
//!   stored form is what the csum covers, so verification precedes the
//!   (bounds-checked, output-driven) decoder.
//! - Encryption is per-block: object data, indirect blocks, and the objmap
//!   are AES-256-XTS-encrypted (tweak = absolute sector); superblocks,
//!   group table, and bitmaps stay plaintext so mount and allocation work
//!   keyless. Encrypted blocks use a keyed SipHash-2-4 MAC as their csum;
//!   the SB additionally carries a keyed MAC verified at setKey — wrong
//!   keys fail there, cleanly. Compress, then encrypt.
//! - Free space: allocation groups with per-group CoW sector bitmaps
//!   referenced from a CoW group table. Metadata is byte-aligned in the
//!   bitmap: one full free byte (8 aligned sectors). A data run (1..8
//!   sectors) starts where the last one ended when it can (format v5;
//!   before, it stayed inside one byte), so a stream is contiguous on
//!   the medium; it never crosses a bitmap block. The free counter
//!   counts free BYTES — an exact lower bound on metadata capacity,
//!   which keeps the ENOSPC reserve honest under fragmentation.
//! - Transactions: overlay -> commit (A) object subgraph bottom-up,
//!   (B) space-subgraph address fixpoint, (C) bitmaps/group table filled
//!   and written, (D) FLUSH -> superblock -> FLUSH. Freed runs are
//!   quarantined (range-overlap checked) until the superblock lands.
//! - Large delete/truncate are O(1): subtrees go onto a persisted
//!   deleting set (object 1) drained a bounded amount per commit; mount
//!   resumes draining, so a crash mid-huge-delete needs no special case.
//!
//! Ops are atomic w.r.t. txg boundaries: the library NEVER commits inside
//! an operation — callers invoke maybeCommit()/sync() between ops.

const std = @import("std");
const mosslib = @import("mosslib");
const lz4 = mosslib.lz4;
const xts = mosslib.xts;

pub const block_size = 4096;
pub const sector_size = 512;
pub const spb = block_size / sector_size; // sectors per logical block
pub const ptrs_per_block = block_size / 16; // 256
pub const sb_slots = 8;
pub const dirent_size = 64;
pub const max_name = 56;
pub const dnode_size = 128;
pub const dnodes_per_block = block_size / dnode_size; // 32
pub const max_level = 4;
pub const max_objs: u32 = 1 << 20;
pub const gt_entry_size = 144; // 8 bitmap ptrs (128B) + free counts + pad
pub const gt_per_block = block_size / gt_entry_size; // 28
const bits_per_bblock: u64 = block_size * 8; // sectors covered per bitmap block

const sb_magic = "MOS3";
/// v4 adds hashed directories (a dnode flag + the HDIR layout). A v3
/// volume mounts unchanged (all its directories are linear) and is
/// written as v4 from then on; only directories that outgrow one block
/// take the new layout.
///
/// v5 lets a data block's stored run lie across two bitmap bytes
/// (`allocData`). Nothing a v3 or v4 volume holds reads differently, so
/// both mount and are written as v5 from then on; a system older than
/// v5 would trip over such a run when freeing it, and the version keeps
/// it from mounting one.
const fs_version: u32 = 6;
/// What a volume says while its compression is the default: a build
/// from before the setting existed reads such a volume and would
/// write it back without the setting, so only a volume that has one
/// is closed to it.
const fs_version_plain: u32 = 5;
const fs_version_min: u32 = 3;

pub const DevError = error{IoError};

pub const Error = error{
    IoError,
    /// A checksum failed to verify: the medium returned wrong bits.
    Corrupt,
    NoSpace,
    NoObjects,
    TooLarge,
    /// Internal capacity (overlay/working set) exceeded: an op larger
    /// than the configured limits. Ops are meant to be small.
    Overflow,
    NoFilesystem,
    /// The volume is encrypted and the operation needs the key.
    NoKey,
    /// setKey: the key does not authenticate this volume's superblock.
    BadKey,
};

/// Sector-run block device: read/write `count` 512-byte sectors starting
/// at absolute sector `sector`; buffers are count*512 bytes.
pub const BlockDev = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, sector: u64, count: u64, dst: []u8) DevError!void,
    writeFn: *const fn (ctx: *anyopaque, sector: u64, count: u64, src: []const u8) DevError!void,
    flushFn: *const fn (ctx: *anyopaque) DevError!void,
    nsecs: u64,

    fn read(d: BlockDev, sector: u64, count: u64, dst: []u8) DevError!void {
        return d.readFn(d.ctx, sector, count, dst);
    }
    fn write(d: BlockDev, sector: u64, count: u64, src: []const u8) DevError!void {
        return d.writeFn(d.ctx, sector, count, src);
    }
    fn flush(d: BlockDev) DevError!void {
        return d.flushFn(d.ctx);
    }
};

/// Where the time of writing went, in the units of `Fs.clock`, since
/// whoever reads it last set it to nothing. The parts of a block's way
/// out are measured one after another, so they add up to less than
/// `commit` by what a commit does besides: walking and rebuilding the
/// trees, and the space maps.
pub const Spent = struct {
    blocks: u64 = 0, // blocks written, data and metadata
    data_blocks: u64 = 0,
    stored_secs: u64 = 0, // sectors those took
    commits: u64 = 0,
    commit: u64 = 0, // whole commits, everything below included
    compress: u64 = 0,
    alloc: u64 = 0,
    csum: u64 = 0,
    encrypt: u64 = 0,
    dev_write: u64 = 0, // handing runs to the device
    flush: u64 = 0, // the two barriers
};

/// How hard a volume compresses what is written to it. Kept in the
/// superblock (byte 97); `normal` is zero, what every volume from
/// before the setting holds there.
pub const Compression = enum(u8) {
    /// LZ4 at the default stride.
    normal = 0,
    /// LZ4 at a longer stride: faster, and about a tenth more stored.
    fast = 1,
    /// Stored as written.
    off = 2,
};

pub const flag_comp: u8 = 1; // stored form is LZ4-compressed
pub const flag_enc: u8 = 2; // stored form is XTS-encrypted

/// Packed pointer to a stored block: w = [flags u8 | psize u8 | sector u48]
/// + 8-byte csum (xxhash64 of the stored plaintext form, or keyed SipHash
/// when encrypted). Whole-word 0 = hole (sector 0 is a superblock sector,
/// never allocatable, so 0 stays a safe sentinel).
pub const BlockPtr = struct {
    w: u64 = 0,
    csum: u64 = 0,

    fn isHole(p: BlockPtr) bool {
        return p.w == 0;
    }
    /// First absolute sector of the stored run.
    fn sec(p: BlockPtr) u64 {
        return p.w & 0xffff_ffff_ffff;
    }
    /// Stored length in sectors (1..8).
    fn psize(p: BlockPtr) u64 {
        return (p.w >> 48) & 0xff;
    }
    fn flags(p: BlockPtr) u8 {
        return @intCast(p.w >> 56);
    }
    fn pack(sector: u64, ps: u64, fl: u8) u64 {
        std.debug.assert(sector < (1 << 48) and ps >= 1 and ps <= spb);
        return sector | (ps << 48) | (@as(u64, fl) << 56);
    }
};

pub const ObjType = enum(u8) { free = 0, file = 1, dir = 2, symlink = 3 };

/// Dnode flags (byte 4).
pub const dn_flag_hashed: u8 = 1; // directory data is the HDIR layout

pub const Dnode = struct {
    typ: ObjType = .free,
    level: u8 = 0, // height of the indirect tree (0 = directs only)
    nlink: u16 = 1, // reserved for a future hardlink design; always 1
    flags: u8 = 0,
    size: u64 = 0,
    mtime: u64 = 0,
    direct: [3]BlockPtr = @splat(.{}),
    indirect: BlockPtr = .{},
};

pub const Stat = struct { typ: ObjType, size: u64, mtime: u64 };

pub const root_obj: u32 = 0;
pub const delset_obj: u32 = 1;
const first_user_obj: u32 = 2;
const del_entry_size = 24; // {ptr word u64, csum u64, level u8, pad}

// ------------------------------------------------------------ capacities

const rcache_n = 96;
const rcache_written = rcache_n / 3; // slots a written data block may take
const max_dirty_data = 160;
const max_dirty_dnodes = 48;
const max_wbb = 24; // working (dirty) bitmap blocks per txg
const max_frees = 768; // quarantined frees per txg
const max_gt_dirty = 32; // dirty group-table leaves / path nodes per txg
const commit_data_threshold = 144; // fits a 512K stream in one txg (dd cap 160)
const commit_dnode_threshold = 32;
const drain_budget = 48; // deleting-set frees per slice (one between operations)
const drain_txg_frees = 384; // deleting-set frees one txg takes before it commits
/// Headroom so a commit can always land: what one txg's metadata can
/// take (dnode leaves and their path, bitmaps, group-table nodes), over
/// what the data already dirty will take — the gate counts that
/// separately (`pendingBlocks`). It was 96, counted against the free
/// total alone: a burst of writes each passed the gate with the same
/// free count, the commit then took their blocks, and a desktop disk
/// reached 0 free, where a delete (a directory write, gated the same
/// way) could no longer commit either (2026-09-28).
pub const alloc_reserve = 160;

// --------------------------------------------------------------- codecs

fn xxsum(data: []const u8) u64 {
    return std.hash.XxHash64.hash(0x6d6f7373, data);
}

const SipMac = std.crypto.auth.siphash.SipHash64(2, 4);

/// Derived key material: master -> HKDF-SHA256 -> XTS pair + block MAC
/// key + superblock MAC key.
pub const KeySchedule = struct {
    xts_ctx: xts.Xts256,
    mac_key: [16]u8,
    sb_mac_key: [16]u8,
};

fn deriveSchedule(master: *const [32]u8) KeySchedule {
    const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
    const prk = Hkdf.extract("mossfs v3", master);
    var xk: [xts.key_len]u8 = undefined;
    Hkdf.expand(&xk, "xts", prk);
    var ks: KeySchedule = undefined;
    Hkdf.expand(&ks.mac_key, "mac", prk);
    Hkdf.expand(&ks.sb_mac_key, "sb-mac", prk);
    ks.xts_ctx = xts.Xts256.init(xk);
    std.crypto.secureZero(u8, &xk);
    return ks;
}

fn leU(comptime T: type, b: []const u8) T {
    return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
}

fn puU(comptime T: type, b: []u8, v: T) void {
    std.mem.writeInt(T, b[0..@sizeOf(T)], v, .little);
}

fn putPtr(b: []u8, p: BlockPtr) void {
    puU(u64, b[0..8], p.w);
    puU(u64, b[8..16], p.csum);
}

fn getPtr(b: []const u8) BlockPtr {
    return .{ .w = leU(u64, b[0..8]), .csum = leU(u64, b[8..16]) };
}

fn putDnode(b: []u8, d: *const Dnode) void {
    @memset(b[0..dnode_size], 0);
    b[0] = @intFromEnum(d.typ);
    b[1] = d.level;
    puU(u16, b[2..4], d.nlink);
    b[4] = d.flags;
    puU(u64, b[8..16], d.size);
    puU(u64, b[16..24], d.mtime);
    for (0..3) |i| putPtr(b[24 + i * 16 ..], d.direct[i]);
    putPtr(b[72..], d.indirect);
}

fn getDnode(b: []const u8) Dnode {
    var d: Dnode = .{};
    d.typ = std.enums.fromInt(ObjType, b[0]) orelse .free;
    d.level = b[1];
    d.nlink = leU(u16, b[2..4]);
    d.flags = b[4];
    d.size = leU(u64, b[8..16]);
    d.mtime = leU(u64, b[16..24]);
    for (0..3) |i| d.direct[i] = getPtr(b[24 + i * 16 ..]);
    d.indirect = getPtr(b[72..]);
    return d;
}

fn treeCapacity(level: u8) u64 {
    var c: u64 = 1;
    for (0..level) |_| c *= ptrs_per_block;
    return c;
}

/// Smallest tree height whose capacity exceeds `idx`.
fn levelFor(idx: u64) u8 {
    var l: u8 = 1;
    while (treeCapacity(l) <= idx) l += 1;
    return l;
}

// ------------------------------------------------------- state structs

const RCacheEnt = struct {
    /// Masked first sector of the stored run; 0 = empty. Holds the LOGICAL
    /// 4K plaintext (post-decrypt, post-decompress), inserted only after
    /// verification — that is why cache hits may skip verification.
    addr: u64 = 0,
    lru: u64 = 0,
    data: [block_size]u8 = undefined,
};

const DirtyData = struct {
    used: bool = false,
    obj: u32 = 0,
    blkidx: u64 = 0,
    data: [block_size]u8 = undefined,
};

const DirtyDnode = struct {
    used: bool = false,
    obj: u32 = 0,
    dn: Dnode = .{},
    orig: Dnode = .{},
    /// Truncation boundary (in block indexes): committed blocks at
    /// blkidx >= trim are gone (their subtrees sit in the deleting set);
    /// reads see holes and commit nulls the stale pointers.
    trim: u64 = std.math.maxInt(u64),
};

const Wbb = struct { // one working bitmap block
    used: bool = false,
    group: u32 = 0,
    sub: u32 = 0,
    old: BlockPtr = .{},
    new_addr: u64 = 0,
    new_ptr: BlockPtr = .{},
    data: [block_size]u8 = undefined,
};

const GtDirty = struct { // a group-table leaf or path node being rewritten
    used: bool = false,
    h: u8 = 0, // 0 = leaf
    nid: u64 = 0,
    old: BlockPtr = .{},
    new_addr: u64 = 0,
    new_ptr: BlockPtr = .{},
};

// ---------------------------------------------------------------- the FS

pub const Fs = struct {
    dev: BlockDev = undefined,

    // Committed roots (updated only when a commit lands).
    txg: u64 = 0,
    slot_next: u32 = 0,
    obj_root: BlockPtr = .{},
    obj_level: u8 = 0,
    gt_root: BlockPtr = .{},
    gt_level: u8 = 0,
    gcount: u32 = 0,
    group_secs: u64 = 0,
    bblocks_per_group: u32 = 0,
    nsecs: u64 = 0,
    free_hint: u32 = first_user_obj,

    /// Free bitmap BYTES per group (8 aligned free sectors each): the
    /// exact metadata/raw-block capacity, and the ENOSPC currency.
    gfree: [max_groups]u32 = @splat(0),

    /// Where the allocator's scan of a group may start, for the few
    /// groups being allocated from. See `AllocHint`.
    hints: [hint_groups]AllocHint = @splat(.{}),
    /// The sector after the last data run handed out (`allocData`).
    data_next: u64 = 0,
    /// A counter that only goes up, in any unit, when someone wants to
    /// know where the time goes (`Spent`); null and nothing is read.
    clock: ?*const fn () u64 = null,
    spent: Spent = .{},
    hint_next: u8 = 0,

    // Encryption state (volume key; per-subtree keys are a reserved hook).
    enc: bool = false,
    /// How hard data blocks are compressed from now on (superblock).
    compression: Compression = .normal,
    /// The setting changed and no commit has written it yet.
    super_dirty: bool = false,
    key_ok: bool = false,
    xts_ctx: xts.Xts256 = undefined,
    mac_key: [16]u8 = undefined,
    sb_mac_key: [16]u8 = undefined,

    lz_tbl: lz4.EncTable = undefined,

    rc: [rcache_n]RCacheEnt = @splat(.{}),
    lru_tick: u64 = 0,

    dd: [max_dirty_data]DirtyData = @splat(.{}),
    dd_count: u32 = 0,
    ddn: [max_dirty_dnodes]DirtyDnode = @splat(.{}),

    /// Quarantined freed runs, packed sector | len<<48 (range-checked).
    freed: [max_frees]u64 = @splat(0),
    freed_count: u32 = 0,

    wbb: [max_wbb]Wbb = @splat(.{}),
    gtd: [max_gt_dirty]GtDirty = @splat(.{}),

    commits: u64 = 0,

    pub const max_groups = 8192; // 1TB at 128MB groups; growth path: wider gt entries

    // ------------------------------------------------------- read cache

    fn cacheFind(fs: *Fs, addr: u64) ?*RCacheEnt {
        for (&fs.rc) |*e| {
            if (e.addr == addr) {
                fs.lru_tick += 1;
                e.lru = fs.lru_tick;
                return e;
            }
        }
        return null;
    }

    fn cacheSlot(fs: *Fs) *RCacheEnt {
        return cacheSlotIn(fs.rc[rcache_written..]);
    }

    fn cacheSlotIn(among: []RCacheEnt) *RCacheEnt {
        var best: *RCacheEnt = &among[0];
        for (among) |*e| {
            if (e.addr == 0) return e;
            if (e.lru < best.lru) best = e;
        }
        return best;
    }

    fn cacheDrop(fs: *Fs, addr: u64) void {
        for (&fs.rc) |*e| {
            if (e.addr == addr) e.addr = 0;
        }
    }

    /// `written`: a data block on its way out, which may or may not be
    /// read again. It takes a slot from the first third of the cache
    /// only. A commit writes up to 144 of them, and while they could
    /// have any of the 96 slots each commit pushed out everything the
    /// next one needed (the object map's leaf, the file's indirect
    /// nodes, the bitmaps) and read it back from the medium, every
    /// read waiting for the writes in flight first: 200 reads for a
    /// 42 MB file that was only being written (2026-12-04).
    fn cacheInsert(fs: *Fs, addr: u64, data: *const [block_size]u8, written: bool) void {
        fs.cacheDrop(addr); // never two entries for one addr
        const e = if (written) cacheSlotIn(fs.rc[0..rcache_written]) else fs.cacheSlot();
        e.addr = addr;
        fs.lru_tick += 1;
        e.lru = fs.lru_tick;
        @memcpy(&e.data, data);
    }

    /// csum/MAC over a stored plaintext form.
    fn storedCsum(fs: *Fs, stored: []const u8, enc: bool) u64 {
        if (enc) return SipMac.toInt(stored, &fs.mac_key);
        return xxsum(stored);
    }

    /// Verified read through the cache: fetch the stored run, decrypt,
    /// verify the csum/MAC over the stored plaintext form, THEN decompress
    /// into the cache as the logical 4K block. The returned pointer is
    /// valid only until the next cache operation — copy out to keep it.
    fn readPtr(fs: *Fs, p: BlockPtr) Error!*const [block_size]u8 {
        std.debug.assert(!p.isHole());
        if (fs.cacheFind(p.sec())) |e| return &e.data;

        const ps = p.psize();
        if (ps < 1 or ps > spb) return Error.Corrupt;
        const enc = p.flags() & flag_enc != 0;
        if (enc and !fs.key_ok) return Error.NoKey;
        var stored: [block_size]u8 = undefined;
        const sbytes = stored[0 .. ps * sector_size];
        fs.dev.read(p.sec(), ps, sbytes) catch return Error.IoError;
        if (enc) {
            var i: u64 = 0;
            while (i < ps) : (i += 1) {
                fs.xts_ctx.decryptSector(stored[i * sector_size ..][0..sector_size], p.sec() + i);
            }
        }
        if (fs.storedCsum(sbytes, enc) != p.csum) return Error.Corrupt;

        const e = fs.cacheSlot();
        e.addr = 0;
        if (p.flags() & flag_comp != 0) {
            const n = lz4.decompress(sbytes, &e.data) catch return Error.Corrupt;
            if (n != block_size) return Error.Corrupt;
        } else {
            if (ps != spb) return Error.Corrupt;
            @memcpy(&e.data, &stored);
        }
        e.addr = p.sec();
        fs.lru_tick += 1;
        e.lru = fs.lru_tick;
        return &e.data;
    }

    fn readPtrCopy(fs: *Fs, p: BlockPtr, dst: *[block_size]u8) Error!void {
        if (p.isHole()) {
            @memset(dst, 0);
            return;
        }
        const blk = try fs.readPtr(p);
        @memcpy(dst, blk);
    }

    // ---------------------------------------------------------- overlay

    fn dirtyDataFind(fs: *Fs, obj: u32, blkidx: u64) ?*DirtyData {
        for (&fs.dd) |*e| {
            if (e.used and e.obj == obj and e.blkidx == blkidx) return e;
        }
        return null;
    }

    fn dnodeSlot(fs: *Fs, obj: u32) Error!*DirtyDnode {
        for (&fs.ddn) |*e| {
            if (e.used and e.obj == obj) return e;
        }
        for (&fs.ddn) |*e| {
            if (!e.used) {
                const dn = try fs.dnodeRead(obj);
                e.* = .{ .used = true, .obj = obj, .dn = dn, .orig = dn };
                return e;
            }
        }
        return Error.Overflow;
    }

    fn dirtyDnodeFind(fs: *Fs, obj: u32) ?*DirtyDnode {
        for (&fs.ddn) |*e| {
            if (e.used and e.obj == obj) return e;
        }
        return null;
    }

    /// The quarantine is kept sorted by sector: a txg that drains a
    /// deleted file holds hundreds of runs, and the allocator asks about
    /// every candidate it passes.
    fn quarantine(fs: *Fs, sector: u64, len: u64) Error!void {
        if (fs.freed_count >= max_frees) return Error.Overflow;
        const at = fs.quarantineAt(sector);
        std.mem.copyBackwards(u64, fs.freed[at + 1 .. fs.freed_count + 1], fs.freed[at..fs.freed_count]);
        fs.freed[at] = sector | (len << 48);
        fs.freed_count += 1;
    }

    /// Index of the first quarantined run starting at or after `sector`.
    fn quarantineAt(fs: *Fs, sector: u64) usize {
        var lo: usize = 0;
        var hi: usize = fs.freed_count;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (fs.freed[mid] & 0xffff_ffff_ffff < sector) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Range-overlap check: may [sector, sector+len) be handed out?
    /// Runs never overlap each other, so only two can touch the range:
    /// the last one starting before it and the first one starting in it.
    fn quarantineOverlaps(fs: *Fs, sector: u64, len: u64) bool {
        const at = fs.quarantineAt(sector);
        if (at < fs.freed_count and fs.freed[at] & 0xffff_ffff_ffff < sector + len) return true;
        if (at > 0) {
            const q = fs.freed[at - 1];
            if (sector < (q & 0xffff_ffff_ffff) + (q >> 48)) return true;
        }
        return false;
    }

    /// Free a committed stored run: quarantine + clear its bitmap bits.
    fn freeCommitted(fs: *Fs, p: BlockPtr) Error!void {
        if (p.isHole()) return;
        try fs.quarantine(p.sec(), p.psize());
        try fs.freeInBitmap(p.sec(), p.psize());
    }

    // ------------------------------------------------------------ objmap

    /// Committed pointer to objmap leaf `leaf` (a block of 32 dnodes).
    fn objmapLeafPtr(fs: *Fs, leaf: u64) Error!BlockPtr {
        if (fs.obj_level == 0) {
            return if (leaf == 0) fs.obj_root else BlockPtr{};
        }
        return fs.treeLeafPtr(fs.obj_root, fs.obj_level, leaf);
    }

    fn dnodeRead(fs: *Fs, obj: u32) Error!Dnode {
        if (obj >= max_objs) return Error.NoObjects;
        const p = try fs.objmapLeafPtr(obj / dnodes_per_block);
        if (p.isHole()) return .{};
        const blk = try fs.readPtr(p);
        return getDnode(blk[(obj % dnodes_per_block) * dnode_size ..]);
    }

    pub fn dnodeOf(fs: *Fs, obj: u32) Error!Dnode {
        if (fs.dirtyDnodeFind(obj)) |e| return e.dn;
        return fs.dnodeRead(obj);
    }

    /// Walk a committed tree (root at height `level`, leaves at height 0).
    fn treeLeafPtr(fs: *Fs, root: BlockPtr, level: u8, leaf: u64) Error!BlockPtr {
        if (leaf >= treeCapacity(level)) return .{};
        var node = root;
        var h = level;
        var index = leaf;
        while (h > 0) : (h -= 1) {
            if (node.isHole()) return .{};
            const blk = try fs.readPtr(node);
            const stride = treeCapacity(h - 1);
            const d = index / stride;
            index = index % stride;
            node = getPtr(blk[(d % ptrs_per_block) * 16 ..]);
        }
        return node;
    }

    // -------------------------------------------------------- file blocks

    /// Committed pointer for a file block, honoring the trim boundary.
    fn origFileBlockPtr(fs: *Fs, obj: u32, blkidx: u64) Error!BlockPtr {
        var orig: Dnode = undefined;
        var trim: u64 = std.math.maxInt(u64);
        if (fs.dirtyDnodeFind(obj)) |e| {
            orig = e.orig;
            trim = e.trim;
        } else {
            orig = try fs.dnodeRead(obj);
        }
        if (blkidx >= trim) return .{};
        if (blkidx < 3) return orig.direct[blkidx];
        const idxp = blkidx - 3;
        if (orig.level == 0 or idxp >= treeCapacity(orig.level)) return .{};
        var node = orig.indirect;
        var h = orig.level;
        var index = idxp;
        while (h > 0) : (h -= 1) {
            if (node.isHole()) return .{};
            const blk = try fs.readPtr(node);
            const stride = treeCapacity(h - 1);
            const d = index / stride;
            index = index % stride;
            node = getPtr(blk[(d % ptrs_per_block) * 16 ..]);
        }
        return node;
    }

    pub fn readFileBlock(fs: *Fs, obj: u32, blkidx: u64, dst: *[block_size]u8) Error!void {
        if (fs.dirtyDataFind(obj, blkidx)) |e| {
            @memcpy(dst, &e.data);
            return;
        }
        const p = try fs.origFileBlockPtr(obj, blkidx);
        try fs.readPtrCopy(p, dst);
    }

    /// Claim (or find) the overlay slot for a file block. `full` promises
    /// the caller overwrites all 4096 bytes, so the committed content is
    /// never fetched — sequential block-aligned writes skip the
    /// read-modify-write (and its decrypt/decompress) entirely.
    fn dirtyFileBlock(fs: *Fs, obj: u32, blkidx: u64, full: bool) Error!*DirtyData {
        if (fs.dirtyDataFind(obj, blkidx)) |e| return e;
        for (&fs.dd) |*e| {
            if (e.used) continue;
            e.used = true;
            e.obj = obj;
            e.blkidx = blkidx;
            fs.dd_count += 1;
            if (full) {
                // Content is entirely caller-supplied; nothing to read.
            } else {
                const p = try fs.origFileBlockPtr(obj, blkidx);
                try fs.readPtrCopy(p, &e.data);
            }
            return e;
        }
        return Error.Overflow;
    }

    // ------------------------------------------------------- public API

    pub fn allocObject(fs: *Fs, typ: ObjType, now: u64) Error!u32 {
        var obj = if (fs.free_hint < first_user_obj) first_user_obj else fs.free_hint;
        var scanned: u32 = 0;
        while (scanned < max_objs) : (scanned += 1) {
            const dn = try fs.dnodeOf(obj);
            if (dn.typ == .free) {
                const e = try fs.dnodeSlot(obj);
                e.dn = .{ .typ = typ, .mtime = now };
                fs.free_hint = obj + 1;
                return obj;
            }
            obj += 1;
            if (obj >= max_objs) obj = first_user_obj;
        }
        return Error.NoObjects;
    }

    pub fn statObj(fs: *Fs, obj: u32) Error!Stat {
        const dn = try fs.dnodeOf(obj);
        return .{ .typ = dn.typ, .size = dn.size, .mtime = dn.mtime };
    }

    pub fn readObj(fs: *Fs, obj: u32, off: u64, dst: []u8) Error!usize {
        const dn = try fs.dnodeOf(obj);
        if (off >= dn.size) return 0;
        const n: usize = @intCast(@min(dst.len, dn.size - off));
        var done: usize = 0;
        var buf: [block_size]u8 = undefined;
        while (done < n) {
            const pos = off + done;
            const bo: usize = @intCast(pos % block_size);
            const chunk = @min(n - done, block_size - bo);
            try fs.readFileBlock(obj, pos / block_size, &buf);
            @memcpy(dst[done .. done + chunk], buf[bo .. bo + chunk]);
            done += chunk;
        }
        return n;
    }

    /// Blocks the dirty overlay will take at commit: one per dirty data
    /// block, one per dirty dnode leaf. Freed only when the txg lands.
    pub fn pendingBlocks(fs: *Fs) u64 {
        var n: u64 = fs.dd_count;
        for (&fs.ddn) |*e| if (e.used) {
            n += 1;
        };
        return n;
    }

    /// Whether an allocating write may proceed: the free total, less
    /// what is already promised to this txg, must leave the reserve.
    pub fn hasRoom(fs: *Fs) Error!bool {
        return try fs.freeBlocksTotal() >= alloc_reserve + fs.pendingBlocks();
    }

    pub fn writeObj(fs: *Fs, obj: u32, off: u64, src: []const u8, now: u64) Error!usize {
        if (!try fs.hasRoom()) return Error.NoSpace;
        const end = off + src.len;
        if (end > 0) {
            const last_idx = (end - 1) / block_size;
            if (last_idx >= 3 and levelFor(last_idx - 3) > max_level) return Error.TooLarge;
        }
        var done: usize = 0;
        while (done < src.len) {
            const pos = off + done;
            const bo: usize = @intCast(pos % block_size);
            const chunk = @min(src.len - done, block_size - bo);
            const e = try fs.dirtyFileBlock(obj, pos / block_size, bo == 0 and chunk == block_size);
            @memcpy(e.data[bo .. bo + chunk], src[done .. done + chunk]);
            done += chunk;
        }
        const e = try fs.dnodeSlot(obj);
        if (end > e.dn.size) e.dn.size = end;
        if (end > 0) {
            const last_idx = (end - 1) / block_size;
            if (last_idx >= 3) {
                const lv = levelFor(last_idx - 3);
                if (lv > e.dn.level) e.dn.level = lv;
            }
        }
        e.dn.mtime = now;
        return src.len;
    }

    // -------------------------------------------------- deleting set

    /// Hand a committed subtree cut from `obj` to the deleting set — or,
    /// when it is the deleting set's own, free it here and now. The set
    /// cannot take its own blocks: the entry would be written at its
    /// old end, in the very block being cut, and the truncate then sets
    /// the size below it, so the entry was lost and the block with it
    /// (found by the audit, 2026-12-04; a block leaked each time the
    /// set shrank across one). Its tree is small, so freeing it whole
    /// is bounded, and the frees are quarantined like any other.
    fn cutSubtree(fs: *Fs, obj: u32, p: BlockPtr, level: u8, now: u64) Error!void {
        if (obj != delset_obj) return fs.delsetPush(p, level, now);
        if (p.isHole()) return;
        if (level > 0) {
            var copy: [block_size]u8 = undefined;
            try fs.readPtrCopy(p, &copy);
            for (0..ptrs_per_block) |i| try fs.cutSubtree(obj, getPtr(copy[i * 16 ..]), level - 1, now);
        }
        try fs.freeCommitted(p);
    }

    fn delsetPush(fs: *Fs, p: BlockPtr, level: u8, now: u64) Error!void {
        if (p.isHole()) return;
        var ent: [del_entry_size]u8 = @splat(0);
        puU(u64, ent[0..8], p.w);
        puU(u64, ent[8..16], p.csum);
        ent[16] = level;
        const dn = try fs.dnodeOf(delset_obj);
        _ = try fs.writeObjRaw(delset_obj, dn.size, &ent, now);
    }

    /// writeObj without the free-space gate (the deleting set must be able
    /// to grow while draining, or a full disk could never recover space).
    fn writeObjRaw(fs: *Fs, obj: u32, off: u64, src: []const u8, now: u64) Error!usize {
        var done: usize = 0;
        while (done < src.len) {
            const pos = off + done;
            const bo: usize = @intCast(pos % block_size);
            const chunk = @min(src.len - done, block_size - bo);
            const e = try fs.dirtyFileBlock(obj, pos / block_size, bo == 0 and chunk == block_size);
            @memcpy(e.data[bo .. bo + chunk], src[done .. done + chunk]);
            done += chunk;
        }
        const e = try fs.dnodeSlot(obj);
        const end = off + src.len;
        if (end > e.dn.size) e.dn.size = end;
        if (end > 0) {
            const last_idx = (end - 1) / block_size;
            if (last_idx >= 3) {
                const lv = levelFor(last_idx - 3);
                if (lv > e.dn.level) e.dn.level = lv;
            }
        }
        e.dn.mtime = now;
        return src.len;
    }

    fn drainDeleting(fs: *Fs, budget: u32, now: u64) Error!u32 {
        var freed: u32 = 0;
        while (freed < budget) {
            const dn = try fs.dnodeOf(delset_obj);
            if (dn.size < del_entry_size) break;
            var ent: [del_entry_size]u8 = undefined;
            _ = try fs.readObj(delset_obj, dn.size - del_entry_size, &ent);
            const p: BlockPtr = .{ .w = leU(u64, ent[0..8]), .csum = leU(u64, ent[8..16]) };
            const level = ent[16];
            try fs.truncateObjRaw(delset_obj, dn.size - del_entry_size, now);
            if (level > 0) {
                var copy: [block_size]u8 = undefined;
                try fs.readPtrCopy(p, &copy);
                for (0..ptrs_per_block) |i| {
                    const child = getPtr(copy[i * 16 ..]);
                    if (!child.isHole()) try fs.delsetPush(child, level - 1, now);
                }
            }
            try fs.freeCommitted(p);
            freed += 1;
        }
        return freed;
    }

    // ---------------------------------------------------------- truncate

    pub fn truncateObj(fs: *Fs, obj: u32, newlen: u64, now: u64) Error!void {
        return fs.truncateObjRaw(obj, newlen, now);
    }

    fn truncateObjRaw(fs: *Fs, obj: u32, newlen: u64, now: u64) Error!void {
        const e = try fs.dnodeSlot(obj);
        if (newlen >= e.dn.size) {
            e.dn.size = newlen;
            e.dn.mtime = now;
            return;
        }
        const keep_blocks = (newlen + block_size - 1) / block_size;
        // Drop overlay blocks past the boundary.
        for (&fs.dd) |*d| {
            if (d.used and d.obj == obj and d.blkidx >= keep_blocks) {
                d.used = false;
                fs.dd_count -= 1;
            }
        }
        // Committed content past the boundary goes to the deleting set —
        // whole subtrees where possible (never proportional to file size
        // here; the drain pays it off over future commits).
        for (0..3) |i| {
            if (i >= keep_blocks and i < e.trim and !e.orig.direct[i].isHole()) {
                try fs.cutSubtree(obj, e.orig.direct[i], 0, now);
            }
            if (i >= keep_blocks) e.dn.direct[i] = .{};
        }
        if (keep_blocks <= 3) {
            if (e.trim > 3 and !e.orig.indirect.isHole()) {
                try fs.cutSubtree(obj, e.orig.indirect, e.orig.level, now);
            }
            e.dn.indirect = .{};
            e.dn.level = 0;
        } else if (keep_blocks < e.trim) {
            // Push right-of-boundary subtrees along the old boundary path.
            try fs.pushRightOf(obj, &e.orig, keep_blocks - 3, @min(e.trim, e.orig.size / block_size + 1), now);
        }
        if (keep_blocks < e.trim) e.trim = keep_blocks;
        // Zero the tail of the kept boundary block.
        if (newlen % block_size != 0) {
            const db = try fs.dirtyFileBlock(obj, keep_blocks - 1, false);
            @memset(db.data[@intCast(newlen % block_size)..], 0);
        }
        e.dn.size = newlen;
        e.dn.mtime = now;
    }

    /// Push every committed subtree fully at/right of leaf index `keep`
    /// (in idxp units) onto the deleting set, walking the boundary path.
    fn pushRightOf(fs: *Fs, obj: u32, orig: *const Dnode, keep_idxp: u64, hint_end: u64, now: u64) Error!void {
        _ = hint_end;
        if (orig.level == 0 or orig.indirect.isHole()) return;
        var node = orig.indirect;
        var h = orig.level;
        // Boundary leaf = keep_idxp - 1 (last kept); free strictly-right
        // children at each level.
        var boundary = keep_idxp - 1;
        while (h > 0) : (h -= 1) {
            if (node.isHole()) return;
            var copy: [block_size]u8 = undefined;
            try fs.readPtrCopy(node, &copy);
            const stride = treeCapacity(h - 1);
            const d = (boundary / stride) % ptrs_per_block;
            var i: usize = @intCast(d + 1);
            while (i < ptrs_per_block) : (i += 1) {
                const child = getPtr(copy[i * 16 ..]);
                if (!child.isHole()) try fs.cutSubtree(obj, child, h - 1, now);
            }
            boundary = boundary % stride;
            node = getPtr(copy[@as(usize, @intCast(d)) * 16 ..]);
        }
    }

    pub fn freeObject(fs: *Fs, obj: u32, now: u64) Error!void {
        const e = try fs.dnodeSlot(obj);
        for (0..3) |i| {
            if (e.trim > i and !e.orig.direct[i].isHole()) {
                try fs.delsetPush(e.orig.direct[i], 0, now);
            }
        }
        if (e.trim > 3 and !e.orig.indirect.isHole()) {
            try fs.delsetPush(e.orig.indirect, e.orig.level, now);
        }
        for (&fs.dd) |*d| {
            if (d.used and d.obj == obj) {
                d.used = false;
                fs.dd_count -= 1;
            }
        }
        e.trim = 0;
        e.dn = .{ .typ = .free };
        if (obj < fs.free_hint) fs.free_hint = obj;
    }

    // -------------------------------------------------------- directories
    //
    // A directory that fits one block is a flat array of 64-byte entries
    // scanned in order (insertion order, and what every small directory
    // is). The first entry that would not fit converts it to a HASHED
    // directory — extendible hashing over the name's xxhash64: block 0 is
    // a header {magic, depth, bucket count, a table of 2^depth bucket
    // block numbers indexed by the hash's top `depth` bits}; every other
    // block is a bucket {local depth, 63 entries}. Lookup is one hash,
    // one table read, one bucket scan; a full bucket splits on its next
    // hash bit (doubling the table when its local depth equals the
    // global one). Buckets are ordinary blocks of the directory object,
    // so CoW, checksums, and txg commits cover them as they cover data.
    // Entry `index` = byte offset / 64 in both layouts, so removal is one
    // zeroed entry either way. Listing order is bucket order for hashed
    // directories (nothing may rely on insertion order past one block).

    pub const DirentRef = struct { obj: u32, typ: ObjType, index: u64 };

    const linear_max = block_size / dirent_size; // 64
    const hdir_magic = "HDIR";
    const hdir_max_depth = 9; // 512 buckets: ~32K entries per directory
    const bucket_hdr = 64;
    const bucket_entries = (block_size - bucket_hdr) / dirent_size; // 63
    const hdir_table_off = 16;

    fn nameHash(name: []const u8) u64 {
        return std.hash.XxHash64.hash(0x64697268, name);
    }

    fn slotOf(h: u64, depth: u8) usize {
        if (depth == 0) return 0;
        const shift: u6 = @intCast(64 - @as(u32, depth));
        return @intCast(h >> shift);
    }

    /// The hash bit a bucket at local depth `ld` splits on (MSB = bit 63).
    fn splitBit(h: u64, ld: u8) u1 {
        const shift: u6 = @intCast(63 - @as(u32, ld));
        return @intCast((h >> shift) & 1);
    }

    const HdirHeader = struct {
        depth: u8,
        nbuckets: u32,
        table: [1 << hdir_max_depth]u32,

        fn slots(h: *const HdirHeader) usize {
            return @as(usize, 1) << @intCast(h.depth);
        }

        fn write(h: *const HdirHeader, blk: *[block_size]u8) void {
            @memset(blk, 0);
            @memcpy(blk[0..4], hdir_magic);
            blk[4] = h.depth;
            puU(u32, blk[8..12], h.nbuckets);
            for (0..h.slots()) |i| puU(u32, blk[hdir_table_off + i * 4 ..], h.table[i]);
        }
    };

    fn hdirReadHeader(fs: *Fs, dir: u32) Error!HdirHeader {
        var blk: [block_size]u8 = undefined;
        try fs.readFileBlock(dir, 0, &blk);
        if (!std.mem.eql(u8, blk[0..4], hdir_magic) or blk[4] > hdir_max_depth) return Error.Corrupt;
        var h: HdirHeader = .{ .depth = blk[4], .nbuckets = leU(u32, blk[8..12]), .table = undefined };
        for (0..h.slots()) |i| h.table[i] = leU(u32, blk[hdir_table_off + i * 4 ..]);
        return h;
    }

    fn isHashed(dn: *const Dnode) bool {
        return dn.flags & dn_flag_hashed != 0;
    }

    pub fn dirLookup(fs: *Fs, dir: u32, name: []const u8) Error!?DirentRef {
        const dn = try fs.dnodeOf(dir);
        if (isHashed(&dn)) return fs.hdirLookup(dir, name);
        var buf: [block_size]u8 = undefined;
        var index: u64 = 0;
        var off: u64 = 0;
        while (off < dn.size) : (off += block_size) {
            try fs.readFileBlock(dir, off / block_size, &buf);
            const in_blk: usize = @intCast(@min(dn.size - off, block_size) / dirent_size);
            for (0..in_blk) |i| {
                const e = buf[i * dirent_size ..];
                if (e[4] != 0 and e[5] == name.len and std.mem.eql(u8, e[8 .. 8 + name.len], name)) {
                    return .{
                        .obj = leU(u32, e[0..4]),
                        .typ = std.enums.fromInt(ObjType, e[4]) orelse .free,
                        .index = index + i,
                    };
                }
            }
            index += in_blk;
        }
        return null;
    }

    fn hdirLookup(fs: *Fs, dir: u32, name: []const u8) Error!?DirentRef {
        const hdr = try fs.hdirReadHeader(dir);
        const h = nameHash(name);
        const b = hdr.table[slotOf(h, hdr.depth)];
        var buf: [block_size]u8 = undefined;
        try fs.readFileBlock(dir, b, &buf);
        for (0..bucket_entries) |i| {
            const e = buf[bucket_hdr + i * dirent_size ..];
            if (e[4] != 0 and e[5] == name.len and std.mem.eql(u8, e[8 .. 8 + name.len], name)) {
                return .{
                    .obj = leU(u32, e[0..4]),
                    .typ = std.enums.fromInt(ObjType, e[4]) orelse .free,
                    .index = (@as(u64, b) * block_size + bucket_hdr) / dirent_size + i,
                };
            }
        }
        return null;
    }

    pub fn dirAdd(fs: *Fs, dir: u32, name: []const u8, obj: u32, typ: ObjType, now: u64) Error!void {
        if (name.len == 0 or name.len > max_name) return Error.TooLarge;
        var ent: [dirent_size]u8 = @splat(0);
        puU(u32, ent[0..4], obj);
        ent[4] = @intFromEnum(typ);
        ent[5] = @intCast(name.len);
        @memcpy(ent[8 .. 8 + name.len], name);

        const dn = try fs.dnodeOf(dir);
        if (isHashed(&dn)) return fs.hdirAdd(dir, &ent, nameHash(name), now);
        var buf: [block_size]u8 = undefined;
        var off: u64 = 0;
        while (off < dn.size) : (off += block_size) {
            try fs.readFileBlock(dir, off / block_size, &buf);
            const in_blk: usize = @intCast(@min(dn.size - off, block_size) / dirent_size);
            for (0..in_blk) |i| {
                if (buf[i * dirent_size + 4] == 0) {
                    _ = try fs.writeObj(dir, off + i * dirent_size, &ent, now);
                    return;
                }
            }
        }
        if (dn.size == linear_max * dirent_size) {
            // One full block: the directory becomes hashed from here on.
            try fs.hdirConvert(dir, &buf, now);
            return fs.hdirAdd(dir, &ent, nameHash(name), now);
        }
        _ = try fs.writeObj(dir, dn.size, &ent, now);
    }

    /// Turn a full one-block linear directory (its block in `linear`) into
    /// a hashed one: header at block 0, two buckets at blocks 1 and 2
    /// split on the hash's top bit.
    fn hdirConvert(fs: *Fs, dir: u32, linear: *[block_size]u8, now: u64) Error!void {
        var buckets: [2][block_size]u8 = undefined;
        @memset(&buckets[0], 0);
        @memset(&buckets[1], 0);
        buckets[0][0] = 1;
        buckets[1][0] = 1;
        var fill: [2]usize = .{ 0, 0 };
        for (0..linear_max) |i| {
            const e = linear[i * dirent_size ..][0..dirent_size];
            if (e[4] == 0) continue;
            const which: usize = splitBit(nameHash(e[8 .. 8 + e[5]]), 0);
            @memcpy(buckets[which][bucket_hdr + fill[which] * dirent_size ..][0..dirent_size], e);
            fill[which] += 1;
        }
        var hdr: HdirHeader = .{ .depth = 1, .nbuckets = 2, .table = undefined };
        hdr.table[0] = 1;
        hdr.table[1] = 2;
        var blk: [block_size]u8 = undefined;
        hdr.write(&blk);
        _ = try fs.writeObj(dir, 0, &blk, now);
        _ = try fs.writeObj(dir, block_size, &buckets[0], now);
        _ = try fs.writeObj(dir, 2 * block_size, &buckets[1], now);
        const e = try fs.dnodeSlot(dir);
        e.dn.flags |= dn_flag_hashed;
    }

    fn hdirAdd(fs: *Fs, dir: u32, ent: *const [dirent_size]u8, h: u64, now: u64) Error!void {
        var guard: usize = 0;
        while (guard < hdir_max_depth + 2) : (guard += 1) {
            var hdr = try fs.hdirReadHeader(dir);
            const b = hdr.table[slotOf(h, hdr.depth)];
            var buf: [block_size]u8 = undefined;
            try fs.readFileBlock(dir, b, &buf);
            for (0..bucket_entries) |i| {
                if (buf[bucket_hdr + i * dirent_size + 4] == 0) {
                    _ = try fs.writeObj(dir, @as(u64, b) * block_size + bucket_hdr + i * dirent_size, ent, now);
                    return;
                }
            }
            try fs.hdirSplit(dir, &hdr, b, &buf, now);
        }
        return Error.TooLarge;
    }

    /// Split bucket `b` (its block in `buf`) on its next hash bit; the
    /// table doubles first when the bucket is already at global depth.
    fn hdirSplit(fs: *Fs, dir: u32, hdr: *HdirHeader, b: u32, buf: *[block_size]u8, now: u64) Error!void {
        const ld = buf[0];
        if (ld == hdr.depth) {
            if (hdr.depth == hdir_max_depth) return Error.TooLarge;
            var i = hdr.slots();
            while (i > 0) {
                i -= 1;
                hdr.table[2 * i] = hdr.table[i];
                hdr.table[2 * i + 1] = hdr.table[i];
            }
            hdr.depth += 1;
        }
        const nb: u32 = hdr.nbuckets + 1;
        hdr.nbuckets = nb;
        var newb: [block_size]u8 = undefined;
        @memset(&newb, 0);
        newb[0] = ld + 1;
        buf[0] = ld + 1;
        var fill: usize = 0;
        for (0..bucket_entries) |i| {
            const e = buf[bucket_hdr + i * dirent_size ..][0..dirent_size];
            if (e[4] == 0) continue;
            if (splitBit(nameHash(e[8 .. 8 + e[5]]), ld) == 1) {
                @memcpy(newb[bucket_hdr + fill * dirent_size ..][0..dirent_size], e);
                fill += 1;
                @memset(e, 0);
            }
        }
        // Table slots that pointed at b and carry the split bit now point
        // at the new bucket.
        const shift: u6 = @intCast(hdr.depth - ld - 1);
        for (0..hdr.slots()) |i| {
            if (hdr.table[i] == b and (i >> shift) & 1 == 1) hdr.table[i] = nb;
        }
        var blk: [block_size]u8 = undefined;
        hdr.write(&blk);
        _ = try fs.writeObj(dir, 0, &blk, now);
        _ = try fs.writeObj(dir, @as(u64, b) * block_size, buf, now);
        _ = try fs.writeObj(dir, @as(u64, nb) * block_size, &newb, now);
    }

    /// Reusable operation undo storage, supplied outside the small service
    /// stack. Rename changes only these overlays; it never commits, allocates
    /// disk runs or drains deletion work. Keep this list in step with its helpers.
    pub const RenameUndo = struct {
        dd: [max_dirty_data]DirtyData,
        ddn: [max_dirty_dnodes]DirtyDnode,
        dd_count: u32,
        free_hint: u32,
    };

    /// Rename prevalidated directory entries as one in-memory operation.
    /// The caller checks permissions, source existence, directory cycles and
    /// target emptiness first. On error even partial hash conversion/splitting
    /// and deleting-set updates are undone; a later sync cannot publish them.
    /// On success normal CoW commit publishes namespace and object reclamation
    /// together. Invalidating external object handles is the caller's final step.
    pub fn dirRename(fs: *Fs, from_dir: u32, from: []const u8, to_dir: u32, to: []const u8, source: DirentRef, target: ?DirentRef, now: u64, undo: *RenameUndo) Error!void {
        if (target) |entry| if (entry.obj == source.obj) return;
        undo.dd = fs.dd;
        undo.ddn = fs.ddn;
        undo.dd_count = fs.dd_count;
        undo.free_hint = fs.free_hint;
        errdefer {
            fs.dd = undo.dd;
            fs.ddn = undo.ddn;
            fs.dd_count = undo.dd_count;
            fs.free_hint = undo.free_hint;
        }
        if (target) |entry| {
            _ = try fs.dirRemove(to_dir, to, now);
            try fs.freeObject(entry.obj, now);
        }
        _ = try fs.dirRemove(from_dir, from, now);
        try fs.dirAdd(to_dir, to, source.obj, source.typ, now);
    }

    /// Removal is not gated on free space: it dirties one directory
    /// block, which the reserve covers, and it is how a full volume gets
    /// its room back.
    pub fn dirRemove(fs: *Fs, dir: u32, name: []const u8, now: u64) Error!bool {
        const found = (try fs.dirLookup(dir, name)) orelse return false;
        var ent: [dirent_size]u8 = @splat(0);
        _ = try fs.writeObjRaw(dir, found.index * dirent_size, &ent, now);
        return true;
    }

    /// Visit every live entry in the directory (either layout).
    fn dirEach(fs: *Fs, dir: u32, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8) bool) Error!void {
        const dn = try fs.dnodeOf(dir);
        var buf: [block_size]u8 = undefined;
        if (isHashed(&dn)) {
            const hdr = try fs.hdirReadHeader(dir);
            var b: u32 = 1;
            while (b <= hdr.nbuckets) : (b += 1) {
                try fs.readFileBlock(dir, b, &buf);
                for (0..bucket_entries) |i| {
                    const e = buf[bucket_hdr + i * dirent_size ..][0..dirent_size];
                    if (e[4] != 0 and !visit(ctx, e)) return;
                }
            }
            return;
        }
        var off: u64 = 0;
        while (off < dn.size) : (off += block_size) {
            try fs.readFileBlock(dir, off / block_size, &buf);
            const in_blk: usize = @intCast(@min(dn.size - off, block_size) / dirent_size);
            for (0..in_blk) |i| {
                const e = buf[i * dirent_size ..][0..dirent_size];
                if (e[4] != 0 and !visit(ctx, e)) return;
            }
        }
    }

    pub fn dirIsEmpty(fs: *Fs, dir: u32) Error!bool {
        var any = false;
        try fs.dirEach(dir, &any, struct {
            fn v(flag: *bool, _: []const u8) bool {
                flag.* = true;
                return false;
            }
        }.v);
        return !any;
    }

    /// Fill `out` with "name\n" per live entry; returns bytes written.
    pub fn dirList(fs: *Fs, dir: u32, out: []u8) Error!usize {
        const Ctx = struct { out: []u8, n: usize = 0 };
        var ctx: Ctx = .{ .out = out };
        try fs.dirEach(dir, &ctx, struct {
            fn v(c: *Ctx, e: []const u8) bool {
                const nl = e[5];
                if (c.n + nl + 1 > c.out.len) return false;
                @memcpy(c.out[c.n .. c.n + nl], e[8 .. 8 + nl]);
                c.out[c.n + nl] = '\n';
                c.n += nl + 1;
                return true;
            }
        }.v);
        return ctx.n;
    }

    // ------------------------------------------------------- allocation
    //
    // Bitmap bit = one sector. Metadata takes a whole free byte (8
    // aligned sectors). A data run (1..8 sectors) may lie across two
    // bytes, never across a bitmap block. The per-group free counter
    // counts free BYTES, so it is an exact lower bound on full-block
    // capacity — fragmentation from data runs can never starve a commit
    // invisibly.

    /// Free bitmap bytes = allocatable full 4K blocks. The ENOSPC gate.
    pub fn freeBlocksTotal(fs: *Fs) Error!u64 {
        var total: u64 = 0;
        for (fs.gfree[0..fs.gcount]) |c| total += c;
        return total;
    }

    fn wbbFind(fs: *Fs, group: u32, sub: u32) ?*Wbb {
        for (&fs.wbb) |*w| {
            if (w.used and w.group == group and w.sub == sub) return w;
        }
        return null;
    }

    fn wbbGet(fs: *Fs, group: u32, sub: u32) Error!*Wbb {
        if (fs.wbbFind(group, sub)) |w| return w;
        for (&fs.wbb) |*w| {
            if (w.used) continue;
            w.* = .{ .used = true, .group = group, .sub = sub };
            w.old = try fs.groupBitmapPtr(group, sub);
            try fs.readPtrCopy(w.old, &w.data);
            return w;
        }
        return Error.Overflow;
    }

    fn gtLeafPtr(fs: *Fs, leaf: u64) Error!BlockPtr {
        if (fs.gt_level == 0) {
            return if (leaf == 0) fs.gt_root else BlockPtr{};
        }
        return fs.treeLeafPtr(fs.gt_root, fs.gt_level, leaf);
    }

    fn groupBitmapPtr(fs: *Fs, group: u32, sub: u32) Error!BlockPtr {
        const p = try fs.gtLeafPtr(group / gt_per_block);
        if (p.isHole()) return .{};
        const blk = try fs.readPtr(p);
        return getPtr(blk[(group % gt_per_block) * gt_entry_size + sub * 16 ..]);
    }

    /// Allocate a full byte-aligned 8-sector run (metadata).
    /// Prefers groups whose bitmaps are already dirty this txg; never
    /// hands out anything overlapping a quarantined range.
    fn allocMeta(fs: *Fs) Error!u64 {
        for (&fs.wbb) |*w| {
            if (!w.used) continue;
            if (try fs.scanGroup(w.group, spb, .free_byte)) |a| return a;
        }
        for (0..fs.gcount) |g| {
            if (fs.gfree[g] == 0) continue;
            if (try fs.scanGroup(@intCast(g), spb, .free_byte)) |a| return a;
        }
        return Error.NoSpace;
    }

    /// Allocate `n` (1..8) sectors for a data block's stored run.
    ///
    /// Where the last one ended, if that is free: a stream of blocks is
    /// then one run of sectors on the medium, whatever each compressed
    /// to, and whoever writes it out can send it as a few large
    /// requests. Until format v5 a run stayed inside its own 4 KB place
    /// (one bitmap byte), so every block that compressed left a gap
    /// before the next and went to the drive as a command of its own:
    /// 11 300 commands for a 42 MB file (Pi 5, 2026-12-04).
    ///
    /// Otherwise a place to start again. A free byte first, so the
    /// stream has room after it; the part-used bytes that old runs left
    /// are taken first only in a group that is running out of free
    /// bytes, and last in any other. A run from here uses at most one
    /// free byte (it begins at the start of one, or in a byte the run
    /// before it already made part-used), which is what the ENOSPC gate
    /// counts on.
    fn allocData(fs: *Fs, n: u64) Error!u64 {
        std.debug.assert(n >= 1 and n <= spb);
        const a = (try fs.allocAt(fs.data_next, n)) orelse try fs.allocDataFresh(n);
        fs.data_next = a + n;
        return a;
    }

    fn allocDataFresh(fs: *Fs, n: u64) Error!u64 {
        for (&fs.wbb) |*w| {
            if (!w.used) continue;
            if (try fs.allocDataInGroup(w.group, n)) |a| return a;
        }
        for (0..fs.gcount) |g| {
            if (fs.gfree[g] == 0) continue; // conservative: free-byte gate
            if (try fs.allocDataInGroup(@intCast(g), n)) |a| return a;
        }
        return Error.NoSpace;
    }

    fn allocDataInGroup(fs: *Fs, group: u32, n: u64) Error!?u64 {
        if (n == spb) return fs.scanGroup(group, n, .free_byte);
        const tight = @as(u64, fs.gfree[group]) * 8 < fs.group_secs / 8;
        if (tight) {
            if (try fs.scanGroup(group, n, .partial)) |a| return a;
        }
        if (try fs.scanGroup(group, n, .free_byte)) |a| return a;
        if (tight) return null;
        return fs.scanGroup(group, n, .partial);
    }

    /// Exactly [sector, sector + n), if every one of them is free, none
    /// is quarantined, and one bitmap block covers them all. Null when
    /// not: the caller looks elsewhere.
    fn allocAt(fs: *Fs, sector: u64, n: u64) Error!?u64 {
        if (sector < sb_slots * spb or sector + n > fs.nsecs) return null;
        const group: u32 = @intCast(sector / fs.group_secs);
        const inner = sector % fs.group_secs;
        if (inner + n > fs.group_secs) return null;
        const sub: u32 = @intCast(inner / bits_per_bblock);
        if ((inner + n - 1) / bits_per_bblock != sub) return null;
        // A full table of working bitmaps is a reason to look where
        // one is already loaded, not to fail.
        const w = fs.wbbFind(group, sub) orelse (fs.wbbGet(group, sub) catch |e| switch (e) {
            Error.Overflow => return null,
            else => return e,
        });
        const first = inner % bits_per_bblock;
        for (first..first + n) |bit| {
            if (w.data[bit / 8] & (@as(u8, 1) << @intCast(bit % 8)) != 0) return null;
        }
        if (fs.quarantineOverlaps(sector, n)) return null;
        const h = fs.hintFind(group);
        var at = first;
        while (at < first + n) {
            const bi: usize = @intCast(at / 8);
            const off = at % 8;
            const cnt = @min(8 - off, first + n - at);
            const mask: u8 = @intCast(((@as(u16, 1) << @intCast(cnt)) - 1) << @intCast(off));
            if (w.data[bi] == 0) fs.gfree[group] -= 1; // byte leaves the free pool
            w.data[bi] |= mask;
            if (h) |hp| hintByte(hp, sub * block_size + @as(u32, @intCast(bi)), w.data[bi]);
            at += cnt;
        }
        return sector;
    }

    const ScanMode = enum { partial, free_byte };

    /// What is already known about a group's bitmap, so that a scan
    /// need not start at the group's first byte every time. The
    /// allocator takes the first byte that will do, so every call
    /// walked past everything allocated before it: for each 4 KB block
    /// of a stream, the whole group's 32 KB of bitmap, twice when the
    /// block had compressed (once looking for a part-used byte, once
    /// for a free one). A third of this filesystem's time writing a
    /// 42 MB file on the host, more on the Pi (2026-12-04).
    ///
    /// `free`: no byte below this index is free. `part[n-1]`: no byte
    /// below this index is part-used with n free sectors in a row.
    /// Both are lower bounds on where the old scan would have stopped,
    /// so the byte chosen is the one it would have chosen. A byte
    /// passed over only because its sectors are quarantined holds its
    /// bound down: it becomes usable at the next commit. Nothing else
    /// changes a bitmap but `scanGroup` and `freeInBitmap`, and both
    /// keep these; a group without an entry is scanned from its start.
    const hint_groups = 8;
    const AllocHint = struct {
        used: bool = false,
        group: u32 = 0,
        free: u32 = 0,
        part: [spb - 1]u32 = @splat(0),
    };

    fn hintFind(fs: *Fs, group: u32) ?*AllocHint {
        for (&fs.hints) |*h| {
            if (h.used and h.group == group) return h;
        }
        return null;
    }

    fn hintOf(fs: *Fs, group: u32) *AllocHint {
        if (fs.hintFind(group)) |h| return h;
        const h = &fs.hints[fs.hint_next];
        fs.hint_next = (fs.hint_next + 1) % hint_groups;
        h.* = .{ .used = true, .group = group };
        return h;
    }

    /// The longest run of free sectors in a bitmap byte.
    fn freeRun(b: u8) u32 {
        var best: u32 = 0;
        var run: u32 = 0;
        for (0..8) |bit| {
            if (b & (@as(u8, 1) << @intCast(bit)) == 0) {
                run += 1;
                best = @max(best, run);
            } else run = 0;
        }
        return best;
    }

    /// Byte `gi` of the group now reads `b`: lower whatever bounds it
    /// has come under.
    fn hintByte(h: *AllocHint, gi: u32, b: u8) void {
        if (b == 0) {
            h.free = @min(h.free, gi);
            return;
        }
        const run = freeRun(b);
        for (1..spb) |n| {
            if (run >= n) h.part[n - 1] = @min(h.part[n - 1], gi);
        }
    }

    fn scanGroup(fs: *Fs, group: u32, n: u64, mode: ScanMode) Error!?u64 {
        const g_start = @as(u64, group) * fs.group_secs;
        const h = fs.hintOf(group);
        const bound: *u32 = switch (mode) {
            .free_byte => &h.free,
            .partial => &h.part[@intCast(n - 1)],
        };
        const start = bound.*;
        const end: u32 = @intCast(@as(u64, fs.bblocks_per_group) * block_size);
        // The first byte from `start` that would have done but for the
        // quarantine: the bound may not pass it.
        var held: ?u32 = null;
        var sub: u32 = start / block_size;
        while (sub < fs.bblocks_per_group) : (sub += 1) {
            const w = try fs.wbbGet(group, sub);
            const first_sec = @as(u64, sub) * bits_per_bblock;
            const bi0: usize = if (sub == start / block_size) start % block_size else 0;
            for (bi0..block_size) |bi| {
                const inner = first_sec + bi * 8;
                if (inner + spb > fs.group_secs) break; // partial tail: format marked it used
                const sec0 = g_start + inner;
                if (sec0 + spb > fs.nsecs) break;
                const b = w.data[bi];
                switch (mode) {
                    .free_byte => if (b != 0) continue,
                    .partial => if (b == 0 or b == 0xff) continue,
                }
                const gi: u32 = sub * block_size + @as(u32, @intCast(bi));
                if (n == spb) {
                    if (fs.quarantineOverlaps(sec0, spb)) {
                        if (held == null) held = gi;
                        continue;
                    }
                    w.data[bi] = 0xff;
                    fs.gfree[group] -= 1;
                    bound.* = held orelse gi + 1;
                    return sec0;
                }
                // Find n contiguous free bits inside this byte.
                var shift: usize = 0;
                var fits = false;
                const mask_base: u8 = @intCast((@as(u16, 1) << @intCast(n)) - 1);
                while (shift + n <= 8) : (shift += 1) {
                    const mask = mask_base << @intCast(shift);
                    if (b & mask != 0) continue;
                    fits = true;
                    const sec = sec0 + shift;
                    if (fs.quarantineOverlaps(sec, n)) continue;
                    if (b == 0) fs.gfree[group] -= 1; // byte leaves the free pool
                    w.data[bi] |= mask;
                    // A part-used byte may take another run of n; a
                    // free byte has just stopped being one, and is
                    // part-used from here.
                    bound.* = held orelse (if (mode == .partial) gi else gi + 1);
                    hintByte(h, gi, w.data[bi]);
                    return sec;
                }
                if (fits and held == null) held = gi;
            }
        }
        bound.* = held orelse end;
        return null;
    }

    fn freeInBitmap(fs: *Fs, sector: u64, len: u64) Error!void {
        const group: u32 = @intCast(sector / fs.group_secs);
        const inner = sector % fs.group_secs;
        const sub: u32 = @intCast(inner / bits_per_bblock);
        // A run may cross a bitmap byte (v5), never a bitmap block.
        std.debug.assert((inner + len - 1) / bits_per_bblock == sub);
        const w = try fs.wbbGet(group, sub);
        const h = fs.hintFind(group);
        const first = inner % bits_per_bblock;
        var at = first;
        while (at < first + len) {
            const bi: usize = @intCast(at / 8);
            const off = at % 8;
            const cnt = @min(8 - off, first + len - at);
            const mask: u8 = @intCast(((@as(u16, 1) << @intCast(cnt)) - 1) << @intCast(off));
            const was = w.data[bi];
            w.data[bi] &= ~mask;
            if (was != 0 and w.data[bi] == 0) fs.gfree[group] += 1; // byte fully free again
            if (h) |hp| hintByte(hp, sub * block_size + @as(u32, @intCast(bi)), w.data[bi]);
            at += cnt;
        }
    }

    // ------------------------------------------------------------ commit

    pub fn dirtyEnough(fs: *Fs) bool {
        var dnodes: u32 = 0;
        for (&fs.ddn) |*e| {
            if (e.used) dnodes += 1;
        }
        return fs.dd_count >= commit_data_threshold or dnodes >= commit_dnode_threshold;
    }

    pub fn hasWork(fs: *Fs) bool {
        if (fs.dd_count > 0 or fs.super_dirty) return true;
        for (&fs.ddn) |*e| {
            if (e.used) return true;
        }
        return false;
    }

    pub fn deletingPending(fs: *Fs) bool {
        const dn = fs.dnodeOf(delset_obj) catch return false;
        return dn.size >= del_entry_size;
    }

    /// Whether this txg has taken all the deleting-set work it should:
    /// the quarantine and the working bitmaps are both per-txg tables,
    /// and what a commit allocates must still fit beside the frees.
    fn drainFull(fs: *Fs) bool {
        if (fs.freed_count + drain_budget > drain_txg_frees) return true;
        var wbbs: u32 = 0;
        for (&fs.wbb) |*w| {
            if (w.used) wbbs += 1;
        }
        return wbbs > max_wbb / 2;
    }

    /// One slice of the deleting set, and whether to commit after it.
    /// The frees of many slices share a txg: a commit per slice made an
    /// overwritten 42 MB file cost 230 commits, one after every write
    /// that followed (Pi 5, 2026-12-04). Freed blocks count as free at
    /// once but cannot be reused until the commit, so a volume near
    /// its reserve still commits after every slice.
    fn drainSlice(fs: *Fs, now: u64) Error!void {
        if (fs.drainFull()) try fs.commit();
        _ = try fs.drainDeleting(drain_budget, now);
        const tight = try fs.freeBlocksTotal() < 4 * alloc_reserve + drain_txg_frees;
        if (tight or fs.drainFull() or fs.dirtyEnough() or !fs.deletingPending()) try fs.commit();
    }

    /// Call between operations (never inside one): drains a slice of the
    /// deleting set and commits when the overlay is full enough.
    pub fn maybeCommit(fs: *Fs, now: u64) Error!void {
        if (fs.deletingPending()) return fs.drainSlice(now);
        if (fs.dirtyEnough()) try fs.commit();
    }

    /// Durability point: everything acknowledged so far is on disk after
    /// this returns (deleting-set work fully paid off too).
    /// How hard data blocks written from now on are compressed. Nothing
    /// already stored changes: every setting stores the same form, and
    /// a block is compressed differently only when it is next written.
    /// On the medium at the next commit.
    pub fn setCompression(fs: *Fs, to: Compression) void {
        if (fs.compression == to) return;
        fs.compression = to;
        fs.super_dirty = true;
    }

    pub fn sync(fs: *Fs, now: u64) Error!void {
        while (fs.deletingPending()) try fs.drainSlice(now);
        if (fs.hasWork()) try fs.commit();
    }

    /// Storage class of a new block: `space` (bitmaps/group table — always
    /// plaintext, never compressed), `tree` (objmap + indirect nodes —
    /// encrypted on encrypted volumes, never compressed), `data` (object
    /// content — encrypted and compression-attempted).
    const Class = enum { space, tree, data };

    /// Allocate + write one logical block: compress (data class), csum/MAC
    /// the stored plaintext form, encrypt, write the run, cache the
    /// logical plaintext. Compress-then-encrypt, verify-before-decompress.
    fn writeNew(fs: *Fs, data: *const [block_size]u8, class: Class) Error!BlockPtr {
        var stored: [block_size]u8 = undefined;
        var ps: u64 = spb;
        var fl: u8 = 0;
        const t0 = fs.tick();
        if (class == .data) {
            // Worth it only if at least one sector is saved.
            const stride: ?u6 = switch (fs.compression) {
                .normal => lz4.stride_default,
                .fast => lz4.stride_fast,
                .off => null,
            };
            const packed_len = if (stride) |by| lz4.compressStride(data, stored[0 .. (spb - 1) * sector_size], &fs.lz_tbl, by) else null;
            if (packed_len) |clen| {
                ps = (clen + sector_size - 1) / sector_size;
                @memset(stored[clen .. ps * sector_size], 0);
                fl |= flag_comp;
            }
        }
        if (fl & flag_comp == 0) @memcpy(&stored, data);
        if (fs.enc and class != .space) {
            if (!fs.key_ok) return Error.NoKey;
            fl |= flag_enc;
        }
        const t1 = fs.tick();
        const sector = if (class == .data) try fs.allocData(ps) else try fs.allocMeta();
        const t2 = fs.tick();
        const cs = fs.storedCsum(stored[0 .. ps * sector_size], fl & flag_enc != 0);
        const t3 = fs.tick();
        if (fl & flag_enc != 0) {
            var i: u64 = 0;
            while (i < ps) : (i += 1) {
                fs.xts_ctx.encryptSector(stored[i * sector_size ..][0..sector_size], sector + i);
            }
        }
        const t4 = fs.tick();
        try fs.writeRun(sector, ps, stored[0 .. ps * sector_size]);
        fs.cacheInsert(sector, data, class == .data);
        fs.spent.compress +%= t1 -% t0;
        fs.spent.alloc +%= t2 -% t1;
        fs.spent.csum +%= t3 -% t2;
        fs.spent.encrypt +%= t4 -% t3;
        fs.spent.dev_write +%= fs.tick() -% t4;
        fs.spent.blocks += 1;
        fs.spent.data_blocks += @intFromBool(class == .data);
        fs.spent.stored_secs += ps;
        return .{ .w = BlockPtr.pack(sector, ps, fl), .csum = cs };
    }

    fn tick(fs: *const Fs) u64 {
        return if (fs.clock) |c| c() else 0;
    }

    /// Write a space-class block at a preallocated byte-aligned run
    /// (commit phase C: addresses were fixed in phase B).
    fn writeNewAt(fs: *Fs, sector: u64, data: *const [block_size]u8) Error!BlockPtr {
        try fs.writeRun(sector, spb, data);
        fs.cacheInsert(sector, data, false);
        return .{ .w = BlockPtr.pack(sector, spb, 0), .csum = xxsum(data) };
    }

    fn writeRun(fs: *Fs, sector: u64, ps: u64, bytes: []const u8) Error!void {
        if (dbg_track) {
            for (dbg_written[0..dbg_written_n]) |r| {
                const rs = r & 0xffff_ffff_ffff;
                const rl = r >> 48;
                if (sector < rs + rl and rs < sector + ps)
                    std.debug.panic("overlapping writes: sector {d}+{d} vs {d}+{d}", .{ sector, ps, rs, rl });
            }
            if (dbg_written_n < dbg_written.len) {
                dbg_written[dbg_written_n] = sector | (ps << 48);
                dbg_written_n += 1;
            }
        }
        fs.dev.write(sector, ps, bytes) catch return Error.IoError;
    }

    fn anyDirtyLeafIn(fs: *Fs, obj: u32, first_blkidx: u64, span_blocks: u64) bool {
        for (&fs.dd) |*e| {
            if (e.used and e.obj == obj and
                e.blkidx >= first_blkidx and e.blkidx < first_blkidx + span_blocks)
                return true;
        }
        return false;
    }

    /// Committed pointer for a FILE indirect node at (h, nid) given the
    /// original dnode shape; holes above the old root (reshape).
    fn origFileNodePtr(fs: *Fs, orig: *const Dnode, h: u8, nid: u64) Error!BlockPtr {
        if (orig.level == 0 or h > orig.level) return .{};
        if (h == orig.level) return if (nid == 0) orig.indirect else BlockPtr{};
        // A node the old tree was too low to have. Without this the
        // walk below wrapped (`d % ptrs_per_block`) and answered the
        // node 256 places back: in the txg a file's tree gained a
        // level, the first node of the new part was built from a copy
        // of the first node of the old part, sharing its children, and
        // that old node was freed while the tree still pointed at it.
        // Any file written past 256 MB, or past 64 GB, was damaged
        // near its start a few commits later (found 2026-12-10, by a
        // home volume grown to 100 GB inside one).
        if (nid >= treeCapacity(orig.level - h)) return .{};
        var node = orig.indirect;
        var cur = orig.level;
        var index = nid;
        while (cur > h) : (cur -= 1) {
            if (node.isHole()) return .{};
            const blk = try fs.readPtr(node);
            const stride = treeCapacity(cur - 1) / treeCapacity(h);
            const d = index / stride;
            index = index % stride;
            node = getPtr(blk[@as(usize, @intCast(d % ptrs_per_block)) * 16 ..]);
        }
        return node;
    }

    /// Rebuild a FILE indirect node (h >= 1). Returns the pointer to use
    /// in the parent — the unchanged old pointer when nothing below moved.
    fn rebuildFileNode(fs: *Fs, e: *DirtyDnode, h: u8, nid: u64) Error!BlockPtr {
        const child_span = treeCapacity(h - 1); // idxp per child
        const base_idxp = nid * treeCapacity(h);
        const keep_idxp: u64 = if (e.trim == std.math.maxInt(u64))
            std.math.maxInt(u64)
        else if (e.trim > 3) e.trim - 3 else 0;
        // A node wholly past the cut was handed over by the truncate:
        // it is not this node's old content and is not freed here. One
        // rebuilt there holds what was written after the truncate, in
        // the same txg.
        const gone = base_idxp >= keep_idxp;
        const old: BlockPtr = if (gone) .{} else try fs.origFileNodePtr(&e.orig, h, nid);

        const spine = h > e.orig.level and nid == 0 and e.orig.level > 0;
        const trims = e.trim != std.math.maxInt(u64) and
            base_idxp + treeCapacity(h) > (if (e.trim > 3) e.trim - 3 else 0);
        const dirty = fs.anyDirtyLeafIn(e.obj, base_idxp + 3, treeCapacity(h));
        if (!dirty and !spine and !trims) return old;

        var content: [block_size]u8 = undefined;
        try fs.readPtrCopy(old, &content);

        for (0..ptrs_per_block) |c| {
            const c_base = base_idxp + c * child_span;
            var child_old = getPtr(content[c * 16 ..]);
            // Fully truncated child subtrees become holes (the deleting
            // set owns their blocks; do not free here), and then take
            // whatever was written there since. (That second half was
            // missing until 2026-12-04: such writes were dropped. It
            // could not happen to a file while a truncate always had
            // a txg to itself; it could to the deleting set.)
            if (c_base >= keep_idxp) {
                putPtr(content[c * 16 ..], .{});
                child_old = .{};
                if (!fs.anyDirtyLeafIn(e.obj, c_base + 3, child_span)) continue;
            }
            if (h == 1) {
                const blkidx = c_base + 3;
                if (fs.dirtyDataFind(e.obj, blkidx)) |dblk| {
                    const np = try fs.writeNew(&dblk.data, .data);
                    // Free the committed version (trim already handled).
                    const oldp = try fs.origFileBlockPtr(e.obj, blkidx);
                    try fs.freeCommitted(oldp);
                    putPtr(content[c * 16 ..], np);
                }
            } else {
                const c_dirty = fs.anyDirtyLeafIn(e.obj, c_base + 3, child_span);
                const c_spine = (h - 1) > e.orig.level and (nid * ptrs_per_block + c) == 0 and e.orig.level > 0;
                const c_trims = keep_idxp != std.math.maxInt(u64) and
                    c_base + child_span > keep_idxp;
                if (c_dirty or c_spine or c_trims) {
                    const np = try fs.rebuildFileNode(e, h - 1, nid * ptrs_per_block + c);
                    putPtr(content[c * 16 ..], np);
                } else if ((h - 1) == e.orig.level and (nid * ptrs_per_block + c) == 0 and !child_old.isHole() == false and e.orig.level > 0 and h > e.orig.level) {
                    // Spine slot 0 links the old root when growing.
                    putPtr(content[c * 16 ..], e.orig.indirect);
                }
            }
        }
        // When this node is new spine above the old root, slot 0 must
        // carry the (possibly rebuilt) old-root chain even if untouched.
        if (h > e.orig.level and nid == 0 and e.orig.level > 0 and keep_idxp > 0) {
            const slot0 = getPtr(content[0..]);
            if (slot0.isHole()) {
                const np = try fs.rebuildFileNode(e, h - 1, 0);
                putPtr(content[0..], np);
            }
        }

        const np = try fs.writeNew(&content, .tree);
        try fs.freeCommitted(old);
        return np;
    }

    /// Rebuild one dirty object's block tree, patching its overlay dnode.
    fn rebuildFile(fs: *Fs, e: *DirtyDnode) Error!void {
        if (e.dn.typ == .free) return; // freed: pointers already zeroed
        // Directs.
        for (0..3) |i| {
            if (fs.dirtyDataFind(e.obj, i)) |dblk| {
                const np = try fs.writeNew(&dblk.data, .data);
                const oldp = try fs.origFileBlockPtr(e.obj, i);
                try fs.freeCommitted(oldp);
                e.dn.direct[i] = np;
            } else if (i < e.trim) {
                e.dn.direct[i] = e.orig.direct[i];
            }
        }
        // Indirect tree.
        if (e.dn.level > 0) {
            e.dn.indirect = try fs.rebuildFileNode(e, e.dn.level, 0);
        }
    }

    // Objmap rebuild: same recursion shape over dnode-leaf blocks.

    fn anyDirtyDnodeIn(fs: *Fs, first_leaf: u64, span: u64) bool {
        for (&fs.ddn) |*e| {
            if (!e.used) continue;
            const leaf = e.obj / dnodes_per_block;
            if (leaf >= first_leaf and leaf < first_leaf + span) return true;
        }
        return false;
    }

    fn origObjmapNodePtr(fs: *Fs, old_level: u8, h: u8, nid: u64) Error!BlockPtr {
        if (h > old_level) return .{};
        if (h == old_level) return if (nid == 0) fs.obj_root else BlockPtr{};
        // A node the old map was too low to have (see
        // `origFileNodePtr`: the same wrap, at the 8,193rd object).
        if (nid >= treeCapacity(old_level - h)) return .{};
        var node = fs.obj_root;
        var cur = old_level;
        var index = nid;
        while (cur > h) : (cur -= 1) {
            if (node.isHole()) return .{};
            const blk = try fs.readPtr(node);
            const stride = treeCapacity(cur - 1) / treeCapacity(h);
            const d = index / stride;
            index = index % stride;
            node = getPtr(blk[@as(usize, @intCast(d % ptrs_per_block)) * 16 ..]);
        }
        return node;
    }

    /// Rebuild objmap node at height h (0 = a dnode-leaf block).
    fn rebuildObjmapNode(fs: *Fs, old_level: u8, h: u8, nid: u64) Error!BlockPtr {
        if (h == 0) {
            const old = try fs.origObjmapNodePtr(old_level, 0, nid);
            var content: [block_size]u8 = undefined;
            try fs.readPtrCopy(old, &content);
            for (&fs.ddn) |*e| {
                if (e.used and e.obj / dnodes_per_block == nid) {
                    putDnode(content[(e.obj % dnodes_per_block) * dnode_size ..], &e.dn);
                }
            }
            const np = try fs.writeNew(&content, .tree);
            try fs.freeCommitted(old);
            return np;
        }
        const child_span = treeCapacity(h - 1);
        const base = nid * treeCapacity(h);
        const old = try fs.origObjmapNodePtr(old_level, h, nid);
        var content: [block_size]u8 = undefined;
        try fs.readPtrCopy(old, &content);
        for (0..ptrs_per_block) |c| {
            const c_base = base + c * child_span;
            const c_nid = nid * ptrs_per_block + c;
            const c_dirty = fs.anyDirtyDnodeIn(c_base, child_span);
            const c_spine = (h - 1) >= old_level and c_nid == 0 and old_level < h;
            if (c_dirty) {
                const np = try fs.rebuildObjmapNode(old_level, h - 1, c_nid);
                putPtr(content[c * 16 ..], np);
            } else if (c_spine and getPtr(content[c * 16 ..]).isHole()) {
                // New spine: link the old root (or its chain) at slot 0.
                if (h - 1 == old_level) {
                    putPtr(content[c * 16 ..], fs.obj_root);
                } else {
                    const np = try fs.rebuildObjmapNode(old_level, h - 1, c_nid);
                    putPtr(content[c * 16 ..], np);
                }
            }
        }
        const np = try fs.writeNew(&content, .tree);
        try fs.freeCommitted(old);
        return np;
    }

    fn gtdFind(fs: *Fs, h: u8, nid: u64) ?*GtDirty {
        for (&fs.gtd) |*g| {
            if (g.used and g.h == h and g.nid == nid) return g;
        }
        return null;
    }

    fn gtdAdd(fs: *Fs, h: u8, nid: u64, old: BlockPtr) Error!*GtDirty {
        if (fs.gtdFind(h, nid)) |g| return g;
        for (&fs.gtd) |*g| {
            if (!g.used) {
                g.* = .{ .used = true, .h = h, .nid = nid, .old = old };
                return g;
            }
        }
        return Error.Overflow;
    }

    pub fn commit(fs: *Fs) Error!void {
        if (!fs.hasWork()) return;
        const began = fs.tick();
        defer {
            fs.spent.commit +%= fs.tick() -% began;
            fs.spent.commits += 1;
        }
        if (dbg_track) dbg_written_n = 0;

        // --- A: object subgraph, bottom-up (allocates as it goes). ---
        var new_obj_level = fs.obj_level;
        for (&fs.ddn) |*e| {
            if (!e.used) continue;
            try fs.rebuildFile(e);
            const leaf = e.obj / dnodes_per_block;
            if (leaf > 0) {
                const lv = levelFor(leaf);
                if (lv > new_obj_level) new_obj_level = lv;
            }
        }
        const new_obj_root = try fs.rebuildObjmapNode(fs.obj_level, new_obj_level, 0);

        // --- B: space subgraph address fixpoint. ---
        var rounds: u32 = 0;
        while (true) : (rounds += 1) {
            if (rounds > 12) return Error.Overflow;
            var changed = false;
            for (&fs.wbb) |*w| {
                if (w.used and w.new_addr == 0) {
                    const na = try fs.allocMeta();
                    w.new_addr = na;
                    try fs.freeCommitted(w.old);
                    changed = true;
                }
            }
            // Group-table leaves for every group with a dirty bitmap.
            for (&fs.wbb) |*w| {
                if (!w.used) continue;
                const leaf = w.group / gt_per_block;
                if (fs.gtdFind(0, leaf) == null) {
                    const old = try fs.gtLeafPtr(leaf);
                    const g = try fs.gtdAdd(0, leaf, old);
                    g.new_addr = try fs.allocMeta();
                    try fs.freeCommitted(old);
                    changed = true;
                }
            }
            // Group-table path nodes above dirty leaves.
            if (fs.gt_level > 0) {
                for (&fs.gtd) |*g| {
                    if (!g.used or g.h != 0) continue;
                    var h: u8 = 1;
                    var nid = g.nid;
                    while (h <= fs.gt_level) : (h += 1) {
                        nid = nid / ptrs_per_block;
                        if (fs.gtdFind(h, nid) == null) {
                            const old = try fs.origGtNodePtr(h, nid);
                            const pn = try fs.gtdAdd(h, nid, old);
                            pn.new_addr = try fs.allocMeta();
                            try fs.freeCommitted(old);
                            changed = true;
                        }
                    }
                }
            }
            if (!changed) break;
        }

        // --- C: fill + checksum + write the space subgraph, bottom-up. ---
        for (&fs.wbb) |*w| {
            if (w.used) w.new_ptr = try fs.writeNewAt(w.new_addr, &w.data);
        }
        // Leaves: old content patched with new bitmap ptrs + free counts.
        for (&fs.gtd) |*g| {
            if (!g.used or g.h != 0) continue;
            var content: [block_size]u8 = undefined;
            try fs.readPtrCopy(g.old, &content);
            const first_group: u64 = g.nid * gt_per_block;
            for (0..gt_per_block) |slot| {
                const grp: u64 = first_group + slot;
                if (grp >= fs.gcount) break;
                const entry = content[slot * gt_entry_size ..];
                var touched = false;
                for (&fs.wbb) |*w| {
                    if (w.used and w.group == grp) {
                        putPtr(entry[w.sub * 16 ..], w.new_ptr);
                        touched = true;
                    }
                }
                if (touched) {
                    puU(u32, entry[128..132], fs.gfree[@intCast(grp)]);
                }
            }
            g.new_ptr = try fs.writeNewAt(g.new_addr, &content);
        }
        // Path nodes, height by height.
        var h: u8 = 1;
        while (h <= fs.gt_level) : (h += 1) {
            for (&fs.gtd) |*g| {
                if (!g.used or g.h != h) continue;
                var content: [block_size]u8 = undefined;
                try fs.readPtrCopy(g.old, &content);
                for (&fs.gtd) |*cg| {
                    if (!cg.used or cg.h != h - 1) continue;
                    if (cg.nid / ptrs_per_block == g.nid) {
                        putPtr(content[@as(usize, @intCast(cg.nid % ptrs_per_block)) * 16 ..], cg.new_ptr);
                    }
                }
                g.new_ptr = try fs.writeNewAt(g.new_addr, &content);
            }
        }
        var new_gt_root = fs.gt_root;
        if (fs.gt_level == 0) {
            if (fs.gtdFind(0, 0)) |g| new_gt_root = g.new_ptr;
        } else if (fs.gtdFind(fs.gt_level, 0)) |g| {
            new_gt_root = g.new_ptr;
        }

        // --- D: barrier, superblock, barrier; then swing in-memory. ---
        const barrier = fs.tick();
        fs.dev.flush() catch return Error.IoError;
        try fs.writeSuper(new_obj_root, new_obj_level, new_gt_root);
        fs.super_dirty = false;
        fs.dev.flush() catch return Error.IoError;
        fs.spent.flush +%= fs.tick() -% barrier;

        fs.obj_root = new_obj_root;
        fs.obj_level = new_obj_level;
        fs.gt_root = new_gt_root;
        fs.txg += 1;
        fs.slot_next = (fs.slot_next + 1) % sb_slots;
        fs.commits += 1;

        // Reset the overlay; quarantined blocks become reusable now.
        for (&fs.dd) |*e| e.used = false;
        fs.dd_count = 0;
        for (&fs.ddn) |*e| e.used = false;
        for (&fs.wbb) |*w| w.used = false;
        for (&fs.gtd) |*g| g.used = false;
        // A freed block's cached copy is dropped only now. Its
        // sectors could not be written while quarantined, so the copy
        // stayed true, and the commit itself reads blocks it has
        // already freed: the group table's leaf is freed when its new
        // address is chosen and read when it is filled in, which was a
        // read from the medium in every commit.
        for (fs.freed[0..fs.freed_count]) |q| fs.cacheDrop(q & 0xffff_ffff_ffff);
        fs.freed_count = 0;
    }

    fn origGtNodePtr(fs: *Fs, h: u8, nid: u64) Error!BlockPtr {
        if (h > fs.gt_level) return .{};
        if (h == fs.gt_level) return if (nid == 0) fs.gt_root else BlockPtr{};
        var node = fs.gt_root;
        var cur = fs.gt_level;
        var index = nid;
        while (cur > h) : (cur -= 1) {
            if (node.isHole()) return .{};
            const blk = try fs.readPtr(node);
            const stride = treeCapacity(cur - 1) / treeCapacity(h);
            const d = index / stride;
            index = index % stride;
            node = getPtr(blk[@as(usize, @intCast(d % ptrs_per_block)) * 16 ..]);
        }
        return node;
    }

    // -------------------------------------------------- superblock, mount

    /// Fill a superblock slot image (sans slot-local fields set by caller).
    fn fillSuper(blk: *[block_size]u8, txg: u64, slot: u32, nsecs: u64, group_secs: u64, bbpg: u32, gcount: u32, obj_root: BlockPtr, obj_level: u8, gt_root: BlockPtr, gt_level: u8, free_hint: u32, enc: bool, compression: Compression) void {
        @memset(blk, 0);
        @memcpy(blk[0..4], sb_magic);
        puU(u32, blk[4..8], if (compression == .normal) fs_version_plain else fs_version);
        puU(u64, blk[8..16], txg);
        puU(u32, blk[16..20], slot);
        puU(u64, blk[24..32], nsecs);
        puU(u64, blk[32..40], group_secs);
        puU(u32, blk[40..44], bbpg);
        puU(u32, blk[44..48], gcount);
        putPtr(blk[48..], obj_root);
        blk[64] = obj_level;
        putPtr(blk[72..], gt_root);
        blk[88] = gt_level;
        puU(u32, blk[92..96], free_hint);
        blk[96] = @intFromBool(enc);
        blk[97] = @intFromEnum(compression);
    }

    /// Seal a slot: keyed MAC (encrypted volumes) at [-16..-8], then the
    /// keyless full-slot self-checksum at [-8..] covering everything —
    /// slot election stays keyless; the MAC is what setKey verifies.
    fn sealSuper(blk: *[block_size]u8, enc: bool, sb_mac_key: *const [16]u8) void {
        if (enc) {
            const mac = SipMac.toInt(blk[0 .. block_size - 16], sb_mac_key);
            puU(u64, blk[block_size - 16 .. block_size - 8], mac);
        }
        const sc = std.hash.XxHash64.hash(0x5342, blk[0 .. block_size - 8]);
        puU(u64, blk[block_size - 8 ..], sc);
    }

    fn writeSuper(fs: *Fs, obj_root: BlockPtr, obj_level: u8, gt_root: BlockPtr) Error!void {
        var blk: [block_size]u8 = undefined;
        fillSuper(&blk, fs.txg + 1, fs.slot_next, fs.nsecs, fs.group_secs, fs.bblocks_per_group, fs.gcount, obj_root, obj_level, gt_root, fs.gt_level, fs.free_hint, fs.enc, fs.compression);
        sealSuper(&blk, fs.enc, &fs.sb_mac_key);
        fs.dev.write((fs.slot_next % sb_slots) * spb, spb, &blk) catch return Error.IoError;
    }

    pub fn mount(fs: *Fs, dev: BlockDev) Error!void {
        fs.* = .{ .dev = dev };
        var best_txg: u64 = 0;
        var best_slot: u32 = 0;
        var found = false;
        var blk: [block_size]u8 = undefined;
        for (0..sb_slots) |slot| {
            dev.read(slot * spb, spb, &blk) catch continue;
            if (!std.mem.eql(u8, blk[0..4], sb_magic)) continue;
            const ver = leU(u32, blk[4..8]);
            if (ver < fs_version_min or ver > fs_version) continue;
            const sc = std.hash.XxHash64.hash(0x5342, blk[0 .. block_size - 8]);
            if (sc != leU(u64, blk[block_size - 8 ..])) continue;
            const txg = leU(u64, blk[8..16]);
            if (txg > best_txg) {
                best_txg = txg;
                best_slot = @intCast(slot);
                found = true;
            }
        }
        if (!found) return Error.NoFilesystem;
        dev.read(best_slot * spb, spb, &blk) catch return Error.IoError;
        fs.txg = best_txg;
        fs.slot_next = (best_slot + 1) % sb_slots;
        fs.nsecs = @min(leU(u64, blk[24..32]), dev.nsecs);
        fs.group_secs = leU(u64, blk[32..40]);
        fs.bblocks_per_group = leU(u32, blk[40..44]);
        fs.gcount = leU(u32, blk[44..48]);
        fs.obj_root = getPtr(blk[48..]);
        fs.obj_level = blk[64];
        fs.gt_root = getPtr(blk[72..]);
        fs.gt_level = blk[88];
        fs.free_hint = leU(u32, blk[92..96]);
        fs.enc = blk[96] != 0;
        // A setting this build does not know is a volume it does not read.
        fs.compression = std.enums.fromInt(Compression, blk[97]) orelse return Error.NoFilesystem;
        if (fs.gcount > max_groups) return Error.TooLarge;
        // Free-byte counts, from the group table (lazy bitmaps; small).
        for (0..fs.gcount) |g| {
            const p = try fs.gtLeafPtr(g / gt_per_block);
            if (p.isHole()) return Error.Corrupt;
            const lb = try fs.readPtr(p);
            fs.gfree[g] = leU(u32, lb[(g % gt_per_block) * gt_entry_size + 128 ..][0..4]);
        }
    }

    /// Whether object operations are gated on setKey.
    pub fn keyRequired(fs: *Fs) bool {
        return fs.enc and !fs.key_ok;
    }

    /// Derive the key schedule from the 256-bit master key and verify it
    /// against the mounted superblock's keyed MAC. Wrong keys fail HERE —
    /// cleanly, before any object read could go wrong.
    pub fn setKey(fs: *Fs, master: *const [32]u8) Error!void {
        if (!fs.enc) return Error.BadKey; // plaintext volume takes no key
        fs.deriveKeys(master);
        // Re-read the elected slot and check its MAC.
        const slot = (fs.slot_next + sb_slots - 1) % sb_slots;
        var blk: [block_size]u8 = undefined;
        fs.dev.read(slot * spb, spb, &blk) catch return Error.IoError;
        const mac = SipMac.toInt(blk[0 .. block_size - 16], &fs.sb_mac_key);
        if (mac != leU(u64, blk[block_size - 16 .. block_size - 8])) {
            fs.key_ok = false;
            return Error.BadKey;
        }
        fs.key_ok = true;
    }

    fn deriveKeys(fs: *Fs, master: *const [32]u8) void {
        const ks = deriveSchedule(master);
        fs.xts_ctx = ks.xts_ctx;
        fs.mac_key = ks.mac_key;
        fs.sb_mac_key = ks.sb_mac_key;
    }

    // -------------------------------------------------------------- grow
    //
    // A volume takes in what its device has grown by, in one step that
    // a loss of power leaves either not begun or done.
    //
    // Nothing committed reaches past the old end, so everything the
    // larger volume needs is written there first: the bitmaps of the
    // groups that are new, a whole new group table, and a new copy of
    // each old bitmap block that has to say something different. Then
    // one superblock names the new table, the new size and the new
    // count of groups. Until it lands the old superblock stands, and
    // what was written lies in sectors the old volume calls used and
    // never reads.
    //
    // The old bitmap blocks that change are the ones covering the tail
    // of a last group the old size cut short (free now), and the ones
    // covering the blocks this makes garbage: the old table's nodes,
    // and the old copies of the bitmap blocks themselves, which is a
    // chain followed until it closes (`growTouch`). So nothing leaks,
    // whenever the power goes.

    const max_gt_leaves = (max_groups + gt_per_block - 1) / gt_per_block;
    const grow_max_pairs = 1024;
    const GrowPair = struct { group: u32, sub: u32, old: BlockPtr, addr: u64 = 0, new_ptr: BlockPtr = .{}, delta: i64 = 0 };
    const GrowWork = struct {
        pairs: [grow_max_pairs]GrowPair,
        npairs: usize,
        /// First sectors of the blocks made garbage (each `spb` long).
        frees: [grow_max_pairs + max_gt_leaves + ptrs_per_block + 4]u64,
        nfrees: usize,
        leaf_addr: [max_gt_leaves]u64,
        leaf_ptr: [max_gt_leaves]BlockPtr,
    };
    /// One at a time: a volume is grown by the one service that has it.
    var grow_work: GrowWork = undefined;

    fn growFindPair(w: *GrowWork, group: u32, sub: u32) ?*GrowPair {
        for (w.pairs[0..w.npairs]) |*p| {
            if (p.group == group and p.sub == sub) return p;
        }
        return null;
    }

    /// The bitmap block for (group, sub) is to be written anew; its old
    /// copy is garbage, which is a bit in some bitmap block, and so on.
    fn growTouch(fs: *Fs, w: *GrowWork, group0: u32, sub0: u32) Error!void {
        var group = group0;
        var sub = sub0;
        while (growFindPair(w, group, sub) == null) {
            if (w.npairs == w.pairs.len or w.nfrees == w.frees.len) return Error.Overflow;
            const old = try fs.groupBitmapPtr(group, sub);
            if (old.isHole() or old.sec() % 8 != 0 or old.sec() >= fs.nsecs) return Error.Corrupt;
            w.pairs[w.npairs] = .{ .group = group, .sub = sub, .old = old };
            w.npairs += 1;
            w.frees[w.nfrees] = old.sec();
            w.nfrees += 1;
            group = @intCast(old.sec() / fs.group_secs);
            sub = @intCast((old.sec() % fs.group_secs) / bits_per_bblock);
        }
    }

    fn growFree(fs: *Fs, w: *GrowWork, p: BlockPtr) Error!void {
        if (p.isHole() or p.sec() % 8 != 0 or p.sec() >= fs.nsecs) return Error.Corrupt;
        if (w.nfrees == w.frees.len) return Error.Overflow;
        w.frees[w.nfrees] = p.sec();
        w.nfrees += 1;
        try fs.growTouch(w, @intCast(p.sec() / fs.group_secs), @intCast((p.sec() % fs.group_secs) / bits_per_bblock));
    }

    /// Grow the mounted volume to its device's size (as far as the
    /// group table reaches). Answers whether it grew: a device no
    /// larger, or larger by too little to be worth a group table, is
    /// `false` and nothing is written. To be called before anything
    /// else is done to the volume after `mount` (and `setKey`).
    pub fn grow(fs: *Fs) Error!bool {
        if (fs.enc and !fs.key_ok) return Error.NoKey;
        if (fs.dd_count != 0 or fs.freed_count != 0 or fs.super_dirty) try fs.commit();
        const gsecs = fs.group_secs;
        const bbpg = fs.bblocks_per_group;
        const old = fs.nsecs;
        const old_gcount = fs.gcount;
        var new_nsecs = @min(fs.dev.nsecs, @as(u64, max_groups) * gsecs) & ~@as(u64, 7);
        // A last group with no room past its own bitmaps is left off.
        if (new_nsecs % gsecs != 0 and new_nsecs % gsecs < (@as(u64, bbpg) + 1) * spb) new_nsecs -= new_nsecs % gsecs;
        const s0 = (old + 7) & ~@as(u64, 7);
        if (new_nsecs <= old or new_nsecs < s0 + spb) return false;
        const new_gcount: u32 = @intCast((new_nsecs + gsecs - 1) / gsecs);
        const old_leaves: u64 = (old_gcount + gt_per_block - 1) / gt_per_block;
        const gt_leaves: u64 = (new_gcount + gt_per_block - 1) / gt_per_block;
        const new_level: u8 = if (gt_leaves <= 1) 0 else if (gt_leaves <= ptrs_per_block) 1 else 2;
        const l1_count: u64 = if (new_level == 2) (gt_leaves + ptrs_per_block - 1) / ptrs_per_block else 0;

        // What becomes garbage: the old table, whole.
        const w = &grow_work;
        w.npairs = 0;
        w.nfrees = 0;
        for (0..old_leaves) |i| try fs.growFree(w, try fs.gtLeafPtr(i));
        if (fs.gt_level >= 1) {
            try fs.growFree(w, fs.gt_root);
            if (fs.gt_level == 2) {
                var root: [block_size]u8 = undefined;
                try fs.readPtrCopy(fs.gt_root, &root);
                for (0..(old_leaves + ptrs_per_block - 1) / ptrs_per_block) |i| try fs.growFree(w, getPtr(root[i * 16 ..]));
            }
        }
        // And the tail of a last group the old size cut short.
        if (old < @as(u64, old_gcount) * gsecs) {
            const g_last = old_gcount - 1;
            var sub: u32 = @intCast((old - @as(u64, g_last) * gsecs) / bits_per_bblock);
            while (sub < bbpg) : (sub += 1) try fs.growTouch(w, g_last, sub);
        }

        // Where the new blocks go: from the old end on, stepping over
        // the places the new groups' own bitmaps take.
        var cursor = s0;
        const Take = struct {
            fn next(cur: *u64, first_new: u64, gs: u64, bb: u64, end: u64) Error!u64 {
                const g = cur.* / gs;
                if (g >= first_new and cur.* < g * gs + bb * spb) cur.* = g * gs + bb * spb;
                if (cur.* + spb > end) return Error.NoSpace;
                cur.* += spb;
                return cur.* - spb;
            }
        };
        for (w.pairs[0..w.npairs]) |*p| p.addr = try Take.next(&cursor, old_gcount, gsecs, bbpg, new_nsecs);
        for (0..gt_leaves) |i| w.leaf_addr[i] = try Take.next(&cursor, old_gcount, gsecs, bbpg, new_nsecs);
        var l1_addr: [2]u64 = .{ 0, 0 };
        if (l1_count > l1_addr.len) return Error.TooLarge;
        for (0..l1_count) |i| l1_addr[i] = try Take.next(&cursor, old_gcount, gsecs, bbpg, new_nsecs);
        const root_addr: u64 = if (new_level >= 1) try Take.next(&cursor, old_gcount, gsecs, bbpg, new_nsecs) else 0;
        const taken_end = cursor;

        // The old bitmap blocks that change.
        var bm: [block_size]u8 = undefined;
        for (w.pairs[0..w.npairs]) |*p| {
            try fs.readPtrCopy(p.old, &bm);
            const g_start = @as(u64, p.group) * gsecs;
            const base = g_start + @as(u64, p.sub) * bits_per_bblock;
            var before: i64 = 0;
            for (bm) |b| before += @intFromBool(b == 0);
            for (w.frees[0..w.nfrees]) |f| {
                if (f >= base and f < base + bits_per_bblock and f < g_start + gsecs) bm[@intCast((f - base) / 8)] = 0;
            }
            if (base + bits_per_bblock > old) {
                for (&bm, 0..) |*b, bi| {
                    const secb = base + bi * 8;
                    if (secb + 8 <= old) continue;
                    for (0..8) |bit| {
                        const sec = secb + bit;
                        if (sec < old) continue;
                        // (A few sectors before the first whole block,
                        // when the old end was no multiple of 8, are
                        // free for a data run to take.)
                        const used = sec >= new_nsecs or sec >= g_start + gsecs or (sec >= s0 and sec < taken_end);
                        const mask = @as(u8, 1) << @intCast(bit);
                        if (used) b.* |= mask else b.* &= ~mask;
                    }
                }
            }
            var after: i64 = 0;
            for (bm) |b| after += @intFromBool(b == 0);
            p.delta = after - before;
            fs.dev.write(p.addr, spb, &bm) catch return Error.IoError;
            p.new_ptr = .{ .w = BlockPtr.pack(p.addr, spb, 0), .csum = xxsum(&bm) };
        }

        // The table: the old groups' entries as they were, with the
        // changed bitmap blocks and counts; the new groups' entries,
        // and their bitmaps written as `format` writes them.
        var leaf: [block_size]u8 = undefined;
        for (0..gt_leaves) |li| {
            if (li < old_leaves) try fs.readPtrCopy(try fs.gtLeafPtr(li), &leaf) else @memset(&leaf, 0);
            for (0..gt_per_block) |slot| {
                const g: u64 = li * gt_per_block + slot;
                const entry = leaf[slot * gt_entry_size ..][0..gt_entry_size];
                if (g >= new_gcount) {
                    @memset(entry, 0);
                    continue;
                }
                if (g < old_gcount) continue;
                @memset(entry, 0);
                const g_start = g * gsecs;
                var free_bytes: u32 = 0;
                for (0..bbpg) |sub| {
                    const base = g_start + sub * bits_per_bblock;
                    for (&bm, 0..) |*b, bi| {
                        const sec = base + bi * 8;
                        const used = sec >= new_nsecs or sec >= g_start + gsecs or sec < g_start + @as(u64, bbpg) * spb or sec < taken_end;
                        b.* = if (used) 0xff else 0;
                        if (!used) free_bytes += 1;
                    }
                    const a = g_start + sub * spb;
                    fs.dev.write(a, spb, &bm) catch return Error.IoError;
                    putPtr(entry[sub * 16 ..], .{ .w = BlockPtr.pack(a, spb, 0), .csum = xxsum(&bm) });
                }
                puU(u32, entry[128..132], free_bytes);
                // (Past the count of groups until the superblock lands,
                // so nothing reads it if this fails first.)
                fs.gfree[@intCast(g)] = free_bytes;
            }
            for (w.pairs[0..w.npairs]) |*p| {
                if (p.group / gt_per_block != li) continue;
                const entry = leaf[(p.group % gt_per_block) * gt_entry_size ..][0..gt_entry_size];
                putPtr(entry[@as(usize, p.sub) * 16 ..], p.new_ptr);
                const count: i64 = @as(i64, leU(u32, entry[128..132])) + p.delta;
                if (count < 0) return Error.Corrupt;
                puU(u32, entry[128..132], @intCast(count));
            }
            fs.dev.write(w.leaf_addr[li], spb, &leaf) catch return Error.IoError;
            w.leaf_ptr[li] = .{ .w = BlockPtr.pack(w.leaf_addr[li], spb, 0), .csum = xxsum(&leaf) };
        }
        var new_root: BlockPtr = w.leaf_ptr[0];
        if (new_level >= 1) {
            var node: [block_size]u8 = undefined;
            var l1_ptr: [2]BlockPtr = .{ .{}, .{} };
            for (0..l1_count) |i| {
                @memset(&node, 0);
                for (0..ptrs_per_block) |k| {
                    const li = i * ptrs_per_block + k;
                    if (li >= gt_leaves) break;
                    putPtr(node[k * 16 ..], w.leaf_ptr[li]);
                }
                fs.dev.write(l1_addr[i], spb, &node) catch return Error.IoError;
                l1_ptr[i] = .{ .w = BlockPtr.pack(l1_addr[i], spb, 0), .csum = xxsum(&node) };
            }
            @memset(&node, 0);
            if (new_level == 1) {
                for (0..gt_leaves) |i| putPtr(node[i * 16 ..], w.leaf_ptr[i]);
            } else {
                for (0..l1_count) |i| putPtr(node[i * 16 ..], l1_ptr[i]);
            }
            fs.dev.write(root_addr, spb, &node) catch return Error.IoError;
            new_root = .{ .w = BlockPtr.pack(root_addr, spb, 0), .csum = xxsum(&node) };
        }

        // Barrier, the superblock that makes it so, barrier.
        fs.dev.flush() catch return Error.IoError;
        var blk: [block_size]u8 = undefined;
        fillSuper(&blk, fs.txg + 1, fs.slot_next, new_nsecs, gsecs, bbpg, new_gcount, fs.obj_root, fs.obj_level, new_root, new_level, fs.free_hint, fs.enc, fs.compression);
        sealSuper(&blk, fs.enc, &fs.sb_mac_key);
        fs.dev.write((fs.slot_next % sb_slots) * spb, spb, &blk) catch return Error.IoError;
        fs.dev.flush() catch return Error.IoError;

        // The volume in memory, as a mount would now find it.
        for (w.frees[0..w.nfrees]) |f| fs.cacheDrop(f);
        fs.txg += 1;
        fs.slot_next = (fs.slot_next + 1) % sb_slots;
        fs.nsecs = new_nsecs;
        fs.gcount = new_gcount;
        fs.gt_root = new_root;
        fs.gt_level = new_level;
        // Nothing from here on can fail: the volume has grown, and
        // saying otherwise would be a lie about the medium.
        for (w.pairs[0..w.npairs]) |*p| fs.gfree[p.group] = @intCast(@as(i64, fs.gfree[p.group]) + p.delta);
        fs.hints = @splat(.{});
        return true;
    }

    // ------------------------------------------------------------ format

    /// Create a fresh filesystem. `group_blocks` tunes allocation-group
    /// size (1 GiB = 1 << 18 in production; small in tests) and must be a
    /// multiple of 32768 or exactly cover the volume in one group.
    /// Create a fresh filesystem. `group_secs` tunes allocation-group size
    /// in sectors (262144 = 128MB in production; small in tests); must be a
    /// multiple of 8 (bitmap-byte alignment). Pass a master key to create
    /// an encrypted volume (object data, indirect blocks, and the objmap
    /// are ciphertext; superblocks, group table, and bitmaps are not).
    pub fn format(dev: BlockDev, group_secs: u64, key: ?*const [32]u8) Error!void {
        return formatWith(dev, group_secs, key, .normal);
    }

    /// The same, with the compression the volume starts with.
    pub fn formatWith(dev: BlockDev, group_secs: u64, key: ?*const [32]u8, compression: Compression) Error!void {
        const nsecs = dev.nsecs;
        if (nsecs < 512 or group_secs % 8 != 0) return Error.TooLarge;
        const gsecs = group_secs;
        const bbpg: u32 = @intCast((gsecs + bits_per_bblock - 1) / bits_per_bblock);
        if (bbpg > 8) return Error.TooLarge; // 8 ptrs per group entry
        const gcount: u32 = @intCast((nsecs + gsecs - 1) / gsecs);
        if (gcount > max_groups) return Error.TooLarge;
        const gt_leaves: u64 = (gcount + gt_per_block - 1) / gt_per_block;
        const gt_level: u8 = if (gt_leaves <= 1) 0 else if (gt_leaves <= ptrs_per_block) 1 else 2;
        const l1_count: u64 = if (gt_level == 2) (gt_leaves + ptrs_per_block - 1) / ptrs_per_block else 0;
        if (l1_count > ptrs_per_block) return Error.TooLarge;

        const ks: ?KeySchedule = if (key) |k| deriveSchedule(k) else null;

        // Bootstrap layout in group 0 (sector units, all runs 8-aligned):
        // SB slots at 0..63, then objmap leaf, group-table leaves, L1
        // nodes (gt_level 2), root (gt_level >= 1), group-0 bitmaps.
        // Other groups' bitmaps sit at their own first sectors.
        var cursor: u64 = sb_slots * spb;
        const objmap_sec = cursor;
        cursor += spb;
        const gtl_sec = cursor;
        cursor += gt_leaves * spb;
        const l1_sec = cursor;
        cursor += l1_count * spb;
        const gtr_sec = cursor;
        if (gt_level >= 1) cursor += spb;
        const g0_bitmap_sec = cursor;
        cursor += @as(u64, bbpg) * spb;
        if (cursor >= gsecs or cursor >= nsecs) return Error.TooLarge;

        var blk: [block_size]u8 = @splat(0);

        // Objmap leaf: root dir (obj 0) and the deleting set (obj 1) —
        // encrypted (tree class) on encrypted volumes.
        var dn_root: Dnode = .{ .typ = .dir };
        var dn_del: Dnode = .{ .typ = .file };
        putDnode(blk[0..], &dn_root);
        putDnode(blk[dnode_size..], &dn_del);
        const objmap_ptr = try writeFormatBlock(dev, objmap_sec, &blk, if (ks) |*k| k else null);

        // Bitmaps: written per group; group-table entries collected.
        var gt_leaf: [block_size]u8 = @splat(0);
        var leaf_idx: u64 = 0;
        var slot_in_leaf: u64 = 0;
        var gtl_ptrs: [ptrs_per_block]BlockPtr = @splat(.{});
        var l1_ptrs: [ptrs_per_block]BlockPtr = @splat(.{});

        var bm: [block_size]u8 = undefined;
        for (0..gcount) |g| {
            const g_start = @as(u64, g) * gsecs;
            const bm_base = if (g == 0) g0_bitmap_sec else g_start;
            var free_bytes: u32 = 0;
            var entry: [gt_entry_size]u8 = @splat(0);
            for (0..bbpg) |sub| {
                @memset(&bm, 0);
                const sec_base = g_start + sub * bits_per_bblock;
                for (0..block_size) |bi| {
                    var byte: u8 = 0;
                    const secb = sec_base + bi * 8;
                    // Every edge but the volume's end is a multiple of
                    // 8, so a byte is all one thing unless the end is
                    // inside it: a large volume is a great many bytes.
                    const bits: usize = if (nsecs > secb and nsecs < secb + 8) 8 else 1;
                    for (0..bits) |bit| {
                        const sec = secb + bit;
                        const used = sec >= nsecs or sec >= g_start + gsecs or
                            (g == 0 and sec < cursor) or
                            (g != 0 and sec >= bm_base and sec < bm_base + @as(u64, bbpg) * spb);
                        if (used) byte |= if (bits == 1) 0xff else @as(u8, 1) << @intCast(bit);
                    }
                    bm[bi] = byte;
                    if (byte == 0) free_bytes += 1;
                }
                const a = bm_base + sub * spb;
                dev.write(a, spb, &bm) catch return Error.IoError;
                putPtr(entry[sub * 16 ..], .{ .w = BlockPtr.pack(a, spb, 0), .csum = xxsum(&bm) });
            }
            puU(u32, entry[128..132], free_bytes);
            @memcpy(gt_leaf[@intCast(slot_in_leaf * gt_entry_size)..][0..gt_entry_size], &entry);
            slot_in_leaf += 1;
            if (slot_in_leaf == gt_per_block or g == gcount - 1) {
                const a = gtl_sec + leaf_idx * spb;
                dev.write(a, spb, &gt_leaf) catch return Error.IoError;
                gtl_ptrs[@intCast(leaf_idx % ptrs_per_block)] = .{ .w = BlockPtr.pack(a, spb, 0), .csum = xxsum(&gt_leaf) };
                leaf_idx += 1;
                slot_in_leaf = 0;
                @memset(&gt_leaf, 0);
                // gt_level 2: flush a full set of 256 leaves into an L1 node.
                if (gt_level == 2 and (leaf_idx % ptrs_per_block == 0 or g == gcount - 1)) {
                    @memset(&blk, 0);
                    const in_node = if (leaf_idx % ptrs_per_block == 0) ptrs_per_block else leaf_idx % ptrs_per_block;
                    for (0..in_node) |i| putPtr(blk[i * 16 ..], gtl_ptrs[i]);
                    const l1i = (leaf_idx - 1) / ptrs_per_block;
                    const a1 = l1_sec + l1i * spb;
                    dev.write(a1, spb, &blk) catch return Error.IoError;
                    l1_ptrs[@intCast(l1i)] = .{ .w = BlockPtr.pack(a1, spb, 0), .csum = xxsum(&blk) };
                    gtl_ptrs = @splat(.{});
                }
            }
        }
        var gt_root: BlockPtr = gtl_ptrs[0];
        if (gt_level >= 1) {
            @memset(&blk, 0);
            if (gt_level == 1) {
                for (0..gt_leaves) |i| putPtr(blk[i * 16 ..], gtl_ptrs[i]);
            } else {
                for (0..l1_count) |i| putPtr(blk[i * 16 ..], l1_ptrs[i]);
            }
            dev.write(gtr_sec, spb, &blk) catch return Error.IoError;
            gt_root = .{ .w = BlockPtr.pack(gtr_sec, spb, 0), .csum = xxsum(&blk) };
        }

        // Superblock slot 0 (txg 1); wipe the other slots so stale
        // filesystems can never win the mount election.
        @memset(&blk, 0);
        for (1..sb_slots) |slot| dev.write(slot * spb, spb, &blk) catch return Error.IoError;
        dev.flush() catch return Error.IoError;

        fillSuper(&blk, 1, 0, nsecs, gsecs, bbpg, gcount, objmap_ptr, 0, gt_root, gt_level, first_user_obj, ks != null, compression);
        var zero_key: [16]u8 = @splat(0);
        sealSuper(&blk, ks != null, if (ks) |*k| &k.sb_mac_key else &zero_key);
        dev.write(0, spb, &blk) catch return Error.IoError;
        dev.flush() catch return Error.IoError;
    }

    /// Write one tree-class 4K block at format time (encrypt + MAC when
    /// the volume is encrypted); returns its pointer.
    fn writeFormatBlock(dev: BlockDev, sector: u64, content: *const [block_size]u8, ks: ?*const KeySchedule) Error!BlockPtr {
        var fl: u8 = 0;
        var stored: [block_size]u8 = undefined;
        @memcpy(&stored, content);
        var cs: u64 = undefined;
        if (ks) |k| {
            fl |= flag_enc;
            cs = SipMac.toInt(&stored, &k.mac_key);
            var i: u64 = 0;
            while (i < spb) : (i += 1) {
                k.xts_ctx.encryptSector(stored[i * sector_size ..][0..sector_size], sector + i);
            }
        } else {
            cs = xxsum(&stored);
        }
        dev.write(sector, spb, &stored) catch return Error.IoError;
        return .{ .w = BlockPtr.pack(sector, spb, fl), .csum = cs };
    }
};

// ======================================================================
// Host-side test support: RAM block device with write recording, crash
// injection (clean cuts AND torn final writes), and corruption flips.
// ======================================================================

pub const RamDev = struct {
    secs: [][sector_size]u8,
    /// Recorded write sequence since last reset: sector | count<<48.
    wlog: [16384]u64 = undefined,
    wlog_len: usize = 0,
    /// When set, write REQUESTS stop being applied after this many more;
    /// the final request can be torn inside the run at a sector boundary.
    /// Read requests since last reset.
    reads: usize = 0,
    cut_after: ?usize = null,
    tear_final: bool = false,
    dropped: usize = 0,
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0x746f726e),

    pub fn dev(rd: *RamDev) BlockDev {
        return .{
            .ctx = rd,
            .readFn = doRead,
            .writeFn = doWrite,
            .flushFn = doFlush,
            .nsecs = rd.secs.len,
        };
    }

    fn doRead(ctx: *anyopaque, sector: u64, count: u64, dst: []u8) DevError!void {
        const rd: *RamDev = @ptrCast(@alignCast(ctx));
        if (sector + count > rd.secs.len or dst.len != count * sector_size) return DevError.IoError;
        rd.reads += 1;
        for (0..count) |i| {
            @memcpy(dst[i * sector_size ..][0..sector_size], &rd.secs[@intCast(sector + i)]);
        }
    }

    fn doWrite(ctx: *anyopaque, sector: u64, count: u64, src: []const u8) DevError!void {
        const rd: *RamDev = @ptrCast(@alignCast(ctx));
        if (sector + count > rd.secs.len or src.len != count * sector_size) return DevError.IoError;
        if (rd.cut_after) |*n| {
            if (n.* == 0) {
                rd.dropped += 1;
                return; // power is gone: silently dropped
            }
            n.* -= 1;
            if (n.* == 0 and rd.tear_final) {
                // Torn request: a prefix of the run lands; one further
                // sector is garbage.
                const landed = rd.prng.random().uintLessThan(usize, @intCast(count));
                for (0..landed) |i| {
                    @memcpy(&rd.secs[@intCast(sector + i)], src[i * sector_size ..][0..sector_size]);
                }
                if (landed < count) rd.prng.random().bytes(&rd.secs[@intCast(sector + landed)]);
                rd.log(sector, count);
                return;
            }
        }
        for (0..count) |i| {
            @memcpy(&rd.secs[@intCast(sector + i)], src[i * sector_size ..][0..sector_size]);
        }
        rd.log(sector, count);
    }

    fn log(rd: *RamDev, sector: u64, count: u64) void {
        if (rd.wlog_len < rd.wlog.len) {
            rd.wlog[rd.wlog_len] = sector | (count << 48);
            rd.wlog_len += 1;
        }
    }

    fn doFlush(ctx: *anyopaque) DevError!void {
        _ = ctx;
        return;
    }
};

// ----------------------------------------------------------------- tests

const dbg_track = @import("builtin").is_test;
var dbg_written: [4096]u64 = undefined;
var dbg_written_n: usize = 0;

const testing = std.testing;

const test_secs = 16384; // 8MB volume
const test_group_secs = 4096; // tiny groups: multi-group on a toy volume

var t_storage: [test_secs][sector_size]u8 = undefined;
var t_snap: [test_secs][sector_size]u8 = undefined;
var t_fs: Fs = undefined;
var t_fs2: Fs = undefined;

const test_master_key: [32]u8 = blk: {
    var k: [32]u8 = undefined;
    for (&k, 0..) |*b, i| b.* = @intCast(i * 7 + 3);
    break :blk k;
};

/// Per-config key: null = plaintext volume; set = encrypted volume.
var t_key: ?*const [32]u8 = null;

fn freshDev(rd: *RamDev) BlockDev {
    for (&t_storage) |*b| @memset(b, 0xAA); // poison
    rd.* = .{ .secs = &t_storage };
    return rd.dev();
}

fn fmtDev(dev: BlockDev) !void {
    try Fs.format(dev, test_group_secs, t_key);
}

fn mountKeyed(f: *Fs, dev: BlockDev) !void {
    try f.mount(dev);
    if (t_key) |k| try f.setKey(k);
}

/// What a committed volume holds, walked from the superblock's roots:
/// every stored run is marked in a map of sectors, and none may be
/// marked twice (a block freed twice and handed out twice is two
/// owners of one run). Then the map is held against the bitmaps: a
/// sector in use that nothing reaches is a leak, one reached that the
/// bitmaps call free is waiting to be handed out again. `f` is freshly
/// mounted: nothing dirty.
const Audit = struct {
    f: *Fs,
    seen: []u8,

    fn mark(a: *Audit, p: BlockPtr) !void {
        var i: u64 = 0;
        while (i < p.psize()) : (i += 1) try a.markSec(p.sec() + i);
    }

    fn markSec(a: *Audit, sec: u64) !void {
        if (sec >= a.f.nsecs) return error.AuditOutOfRange;
        const bit = @as(u8, 1) << @intCast(sec % 8);
        if (a.seen[sec / 8] & bit != 0) {
            std.debug.print("audit: sector {d} is reached twice\n", .{sec});
            return error.AuditReachedTwice;
        }
        a.seen[sec / 8] |= bit;
    }

    /// A tree of pointer blocks `level` high over leaves (level 0).
    fn tree(a: *Audit, p: BlockPtr, level: u8, comptime leaf: ?fn (*Audit, *const [block_size]u8) anyerror!void) anyerror!void {
        if (p.isHole()) return;
        try a.mark(p);
        if (level == 0 and leaf == null) return;
        var copy: [block_size]u8 = undefined;
        try a.f.readPtrCopy(p, &copy);
        if (level == 0) return leaf.?(a, &copy);
        for (0..ptrs_per_block) |i| try a.tree(getPtr(copy[i * 16 ..]), level - 1, leaf);
    }

    fn dnodeLeaf(a: *Audit, blk: *const [block_size]u8) anyerror!void {
        for (0..dnodes_per_block) |i| {
            const dn = getDnode(blk[i * dnode_size ..]);
            if (dn.typ == .free) continue;
            for (dn.direct) |d| try a.tree(d, 0, null);
            try a.tree(dn.indirect, dn.level, null);
        }
    }

    fn gtLeaf(a: *Audit, blk: *const [block_size]u8) anyerror!void {
        for (0..gt_per_block) |g| {
            for (0..8) |sub| try a.tree(getPtr(blk[g * gt_entry_size + sub * 16 ..]), 0, null);
        }
    }

    fn run(f: *Fs) !void {
        const a = try testing.allocator.create(Audit);
        defer testing.allocator.destroy(a);
        a.* = .{ .f = f, .seen = try testing.allocator.alloc(u8, @intCast((f.nsecs + 7) / 8)) };
        defer testing.allocator.free(a.seen);
        @memset(a.seen, 0);
        for (0..sb_slots * spb) |sec| try a.markSec(sec);
        try a.tree(f.obj_root, f.obj_level, dnodeLeaf);
        try a.tree(f.gt_root, f.gt_level, gtLeaf);
        // What the deleting set still owes: each entry a subtree.
        const dn = try f.dnodeOf(delset_obj);
        var off: u64 = 0;
        while (off + del_entry_size <= dn.size) : (off += del_entry_size) {
            var ent: [del_entry_size]u8 = undefined;
            _ = try f.readObj(delset_obj, off, &ent);
            try a.tree(.{ .w = leU(u64, ent[0..8]), .csum = leU(u64, ent[8..16]) }, ent[16], null);
        }
        // Against the bitmaps.
        var leaked: u64 = 0;
        var loose: u64 = 0;
        var sec: u64 = 0;
        var bm: [block_size]u8 = undefined;
        var bm_of: u64 = std.math.maxInt(u64);
        while (sec < f.nsecs) : (sec += 1) {
            const group: u32 = @intCast(sec / f.group_secs);
            const inner = sec % f.group_secs;
            const which = @as(u64, group) * 8 + inner / bits_per_bblock;
            if (which != bm_of) {
                try f.readPtrCopy(try f.groupBitmapPtr(group, @intCast(inner / bits_per_bblock)), &bm);
                bm_of = which;
            }
            const bit = inner % bits_per_bblock;
            const used = bm[@intCast(bit / 8)] & (@as(u8, 1) << @intCast(bit % 8)) != 0;
            const reached = a.seen[sec / 8] & (@as(u8, 1) << @intCast(sec % 8)) != 0;
            if (used and !reached) leaked += 1;
            if (reached and !used) loose += 1;
        }
        if (leaked != 0 or loose != 0) {
            std.debug.print("audit: {d} sectors in use that nothing reaches, {d} reached that the bitmaps call free\n", .{ leaked, loose });
            return error.AuditBitmapsDisagree;
        }
        // The free counts are the bitmaps' free bytes, group by group.
        for (0..f.gcount) |g| {
            var free_bytes: u32 = 0;
            for (0..f.bblocks_per_group) |sub| {
                bm_of = std.math.maxInt(u64);
                try f.readPtrCopy(try f.groupBitmapPtr(@intCast(g), @intCast(sub)), &bm);
                for (bm, 0..) |b, bi| {
                    if (sub * bits_per_bblock + bi * 8 + spb > f.group_secs) break;
                    if (b == 0) free_bytes += 1;
                }
            }
            if (free_bytes != f.gfree[g]) {
                std.debug.print("audit: group {d} counts {d} free bytes and has {d}\n", .{ g, f.gfree[g], free_bytes });
                return error.AuditFreeCountWrong;
            }
        }
    }
};

test "audit: a fresh volume and a used one hold what their bitmaps say" {
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        var rd: RamDev = undefined;
        const dev = freshDev(&rd);
        try fmtDev(dev);
        try mountKeyed(&t_fs, dev);
        try Audit.run(&t_fs);
    }
}

/// A device of any size that holds only the sectors written to it.
const SparseDev = struct {
    map: std.AutoHashMap(u64, [sector_size]u8),

    fn dev(sd: *SparseDev) BlockDev {
        return .{ .ctx = sd, .readFn = doRead, .writeFn = doWrite, .flushFn = doFlush, .nsecs = 0 };
    }
    fn doRead(ctx: *anyopaque, sector: u64, count: u64, dst: []u8) DevError!void {
        const sd: *SparseDev = @ptrCast(@alignCast(ctx));
        for (0..count) |i| {
            const to = dst[i * sector_size ..][0..sector_size];
            if (sd.map.get(sector + i)) |held| @memcpy(to, &held) else @memset(to, 0);
        }
    }
    fn doWrite(ctx: *anyopaque, sector: u64, count: u64, src: []const u8) DevError!void {
        const sd: *SparseDev = @ptrCast(@alignCast(ctx));
        for (0..count) |i| sd.map.put(sector + i, src[i * sector_size ..][0..sector_size].*) catch return DevError.IoError;
    }
    fn doFlush(_: *anyopaque) DevError!void {}
};

/// A file of `len` bytes, each a function of its place and `salt`.
fn growFile(f: *Fs, name: []const u8, len: usize, salt: u8) !void {
    const obj = try f.allocObject(.file, 7);
    try f.dirAdd(root_obj, name, obj, .file, 7);
    var buf: [block_size]u8 = undefined;
    var off: usize = 0;
    while (off < len) : (off += block_size) {
        for (&buf, 0..) |*b, i| b.* = @truncate((off + i) *% 31 +% salt);
        _ = try f.writeObj(obj, off, buf[0..@min(block_size, len - off)], 7);
        if (off % (16 * block_size) == 0) try f.sync(7);
    }
    try f.sync(7);
}

fn growFileIs(f: *Fs, name: []const u8, len: usize, salt: u8) !void {
    const found = (try f.dirLookup(root_obj, name)) orelse return error.GrowFileMissing;
    var buf: [block_size]u8 = undefined;
    var off: usize = 0;
    while (off < len) : (off += block_size) {
        const want = @min(block_size, len - off);
        const n = try f.readObj(found.obj, off, buf[0..want]);
        try testing.expectEqual(want, n);
        for (buf[0..want], 0..) |b, i| try testing.expectEqual(@as(u8, @truncate((off + i) *% 31 +% salt)), b);
    }
}

test "grow: a volume takes in a larger device, keeps what it held, and uses the new room" {
    const Case = struct { gsecs: u64, old: u64 };
    const cases = [_]Case{
        .{ .gsecs = test_group_secs, .old = 6000 }, // a last group cut short
        .{ .gsecs = test_group_secs, .old = 8192 }, // an end on a group's edge
        .{ .gsecs = test_group_secs, .old = 2048 }, // one group, and that cut short
        .{ .gsecs = test_group_secs, .old = 6004 }, // an end that is no multiple of 8
        .{ .gsecs = 256, .old = 2000 }, // one table leaf to three: the table gains a level
        .{ .gsecs = 256, .old = 9000 }, // two leaves to three, under a root already
    };
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        for (cases) |c| {
            var rd: RamDev = undefined;
            _ = freshDev(&rd);
            var small = rd.dev();
            small.nsecs = c.old;
            try Fs.format(small, c.gsecs, t_key);
            try mountKeyed(&t_fs, small);
            // Enough commits that the table and the bitmaps have moved
            // from where `format` put them.
            try growFile(&t_fs, "a", 40_000, 1);
            try growFile(&t_fs, "b", 90_000, 2);
            _ = try t_fs.dirRemove(root_obj, "a", 8);
            try t_fs.sync(8);
            try growFile(&t_fs, "c", 30_000, 3);
            const free_small = try t_fs.freeBlocksTotal();

            const dev = rd.dev();
            try mountKeyed(&t_fs, dev);
            try testing.expectEqual(c.old, t_fs.nsecs);
            try testing.expect(try t_fs.grow());
            try testing.expectEqual(@as(u64, test_secs), t_fs.nsecs);
            try Audit.run(&t_fs);
            const free_big = try t_fs.freeBlocksTotal();
            // The new room, less the table and the new groups' bitmaps.
            const added = (test_secs - c.old) / spb;
            try testing.expect(free_big > free_small + added - added / 8 - 8);
            try testing.expect(free_big <= free_small + added + 8);
            // What a mount of it finds is what growing left in memory.
            try mountKeyed(&t_fs2, dev);
            try testing.expectEqual(t_fs.nsecs, t_fs2.nsecs);
            try testing.expectEqual(t_fs.gcount, t_fs2.gcount);
            try testing.expectEqualSlices(u32, t_fs.gfree[0..t_fs.gcount], t_fs2.gfree[0..t_fs2.gcount]);
            try Audit.run(&t_fs2);
            try growFileIs(&t_fs2, "b", 90_000, 2);
            try growFileIs(&t_fs2, "c", 30_000, 3);
            // More than the old volume could have held.
            const big = @as(usize, @intCast(free_small + added / 2)) * block_size;
            try growFile(&t_fs, "d", big, 4);
            try mountKeyed(&t_fs2, dev);
            try Audit.run(&t_fs2);
            try growFileIs(&t_fs2, "d", big, 4);
            try growFileIs(&t_fs2, "b", 90_000, 2);
            // The same device again: nothing to take in.
            try testing.expect(!try t_fs2.grow());
        }
    }
}

test "grow: power lost at any write leaves the old volume or the new one, whole" {
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        for ([_]u64{ 6000, 8192 }) |old| {
            var rd: RamDev = undefined;
            _ = freshDev(&rd);
            var small = rd.dev();
            small.nsecs = old;
            try Fs.format(small, test_group_secs, t_key);
            try mountKeyed(&t_fs, small);
            try growFile(&t_fs, "a", 40_000, 1);
            try growFile(&t_fs, "b", 90_000, 2);
            _ = try t_fs.dirRemove(root_obj, "a", 8);
            try t_fs.sync(8);
            @memcpy(&t_snap, &t_storage);

            rd.wlog_len = 0;
            try mountKeyed(&t_fs, rd.dev());
            try testing.expect(try t_fs.grow());
            const total_writes = rd.wlog_len;

            for (0..2) |tear| {
                var cut: usize = 0;
                while (cut <= total_writes) : (cut += 1) {
                    @memcpy(&t_storage, &t_snap);
                    rd = .{ .secs = &t_storage };
                    rd.cut_after = cut;
                    rd.tear_final = tear == 1 and cut > 0;
                    try mountKeyed(&t_fs2, rd.dev());
                    _ = t_fs2.grow() catch false;

                    rd.cut_after = null;
                    rd.tear_final = false;
                    try mountKeyed(&t_fs, rd.dev());
                    try testing.expect(t_fs.nsecs == old or t_fs.nsecs == test_secs);
                    try Audit.run(&t_fs);
                    try growFileIs(&t_fs, "b", 90_000, 2);
                    // And a volume the power caught is grown the next time.
                    if (t_fs.nsecs == old) {
                        try testing.expect(try t_fs.grow());
                        try Audit.run(&t_fs);
                        try growFileIs(&t_fs, "b", 90_000, 2);
                    }
                }
            }
        }
    }
}

test "a file written a block at a time, far apart: the write that fills a txg commits it" {
    // What a volume in a file does to the volume under it when it is
    // formatted or grown: one block every 16 MB, thousands of times.
    var sparse: SparseDev = .{ .map = .init(testing.allocator) };
    defer sparse.map.deinit();
    var dev = sparse.dev();
    dev.nsecs = 16 << 21; // 16 GB
    try Fs.format(dev, 262144, &test_master_key);
    try t_fs.mount(dev);
    try t_fs.setKey(&test_master_key);
    const obj = try t_fs.allocObject(.file, 1);
    try t_fs.dirAdd(root_obj, "vol", obj, .file, 1);
    var blk: [block_size]u8 = undefined;
    for (0..700) |i| {
        @memset(&blk, @truncate(i));
        _ = try t_fs.writeObj(obj, i * (16 << 20), &blk, 2);
        try t_fs.maybeCommit(2);
    }
    // And read back before anything is asked to be durable, a window
    // at a time, as the volume in the file reads its own blocks.
    var win: [32 << 10]u8 = undefined;
    for ([_]usize{ 0, 1, 350, 699 }) |i| {
        const n = try t_fs.readObj(obj, i * (16 << 20), &win);
        try testing.expect(n >= block_size);
        try testing.expectEqual(@as(u8, @truncate(i)), win[100]);
    }
    try t_fs.sync(3);
    try t_fs2.mount(dev);
    try t_fs2.setKey(&test_master_key);
    for (0..700) |i| {
        _ = try t_fs2.readObj(obj, i * (16 << 20), &blk);
        try testing.expectEqual(@as(u8, @truncate(i)), blk[100]);
    }
}

/// A volume's device that is a file of another volume: what a home is.
/// Reads come a 32 KB window at a time, as the home's service asks.
const FileDev = struct {
    outer: *Fs,
    obj: u32,
    /// What was written, sector by sector, to hold each read against.
    shadow: ?*std.AutoHashMap(u64, [sector_size]u8) = null,

    fn dev(fd: *FileDev, nsecs: u64) BlockDev {
        return .{ .ctx = fd, .readFn = doRead, .writeFn = doWrite, .flushFn = doFlush, .nsecs = nsecs };
    }
    fn doRead(ctx: *anyopaque, sector: u64, count: u64, dst: []u8) DevError!void {
        const fd: *FileDev = @ptrCast(@alignCast(ctx));
        const off = sector * sector_size;
        const len = count * sector_size;
        var win: [32 << 10]u8 = undefined;
        const base = off - off % win.len;
        const n = fd.outer.readObj(fd.obj, base, &win) catch return DevError.IoError;
        @memset(win[n..], 0);
        @memcpy(dst[0..len], win[off - base ..][0..len]);
        if (fd.shadow) |sh| {
            for (0..count) |i| {
                const want = sh.get(sector + i) orelse continue;
                if (!std.mem.eql(u8, &want, dst[i * sector_size ..][0..sector_size])) {
                    std.debug.print("file device: sector {d} (byte {d} of the file, window at {d}, {d} bytes read of it) is not what was written\n", .{ sector + i, (sector + i) * sector_size, base, n });
                    return DevError.IoError;
                }
            }
        }
    }
    fn doWrite(ctx: *anyopaque, sector: u64, _: u64, src: []const u8) DevError!void {
        const fd: *FileDev = @ptrCast(@alignCast(ctx));
        if (fd.shadow) |sh| {
            for (0..src.len / sector_size) |i| sh.put(sector + i, src[i * sector_size ..][0..sector_size].*) catch return DevError.IoError;
        }
        _ = fd.outer.writeObj(fd.obj, sector * sector_size, src, 5) catch return DevError.IoError;
        fd.outer.maybeCommit(5) catch return DevError.IoError;
    }
    fn doFlush(ctx: *anyopaque) DevError!void {
        const fd: *FileDev = @ptrCast(@alignCast(ctx));
        fd.outer.sync(5) catch return DevError.IoError;
    }
};

test "grow: a volume in a file of another, from 16 MB to 100 GB" {
    // The Pi's case, at its scale: a home made small, with the 16 MB
    // groups a small volume gets, grown to most of a large disk.
    var sparse: SparseDev = .{ .map = .init(testing.allocator) };
    defer sparse.map.deinit();
    var disk = sparse.dev();
    disk.nsecs = 128 << 21;
    try Fs.format(disk, 262144, &test_master_key);
    const outer = try testing.allocator.create(Fs);
    defer testing.allocator.destroy(outer);
    try outer.mount(disk);
    try outer.setKey(&test_master_key);
    const obj = try outer.allocObject(.file, 1);
    try outer.dirAdd(root_obj, "vol", obj, .file, 1);
    var shadow = std.AutoHashMap(u64, [sector_size]u8).init(testing.allocator);
    defer shadow.deinit();
    var file: FileDev = .{ .outer = outer, .obj = obj, .shadow = &shadow };

    try Fs.format(file.dev(32768), 32768, &test_master_key);
    try t_fs.mount(file.dev(32768));
    try t_fs.setKey(&test_master_key);
    try growFile(&t_fs, "b", 90_000, 2);

    const big = file.dev(100 << 21);
    try t_fs.mount(big);
    try t_fs.setKey(&test_master_key);
    try testing.expect(try t_fs.grow());
    try testing.expectEqual(@as(u64, 100 << 21), t_fs.nsecs);
    try growFile(&t_fs, "c", 300_000, 3);
    try t_fs2.mount(big);
    try t_fs2.setKey(&test_master_key);
    try testing.expectEqualSlices(u32, t_fs.gfree[0..t_fs.gcount], t_fs2.gfree[0..t_fs2.gcount]);
    try growFileIs(&t_fs2, "b", 90_000, 2);
    try growFileIs(&t_fs2, "c", 300_000, 3);
}

test "a file's tree gains a level: what it held is still its own, and nothing is freed twice" {
    // The first megabyte, committed; then a write past 256 MB, where
    // the tree goes from two levels to three; then the first megabyte
    // again after enough commits to hand out anything wrongly freed.
    // And the same across 64 GB, three levels to four.
    for ([_]u64{ 256 << 20, 64 << 30 }) |edge| {
        var sparse: SparseDev = .{ .map = .init(testing.allocator) };
        defer sparse.map.deinit();
        var dev = sparse.dev();
        dev.nsecs = 2 << 21; // 2 GB, of which little is written
        try Fs.format(dev, 262144, null);
        try t_fs.mount(dev);
        const obj = try t_fs.allocObject(.file, 1);
        try t_fs.dirAdd(root_obj, "big", obj, .file, 1);
        var blk: [block_size]u8 = undefined;
        const Put = struct {
            fn at(f: *Fs, o: u32, idx: u64, b: *[block_size]u8) !void {
                for (b, 0..) |*x, i| x.* = @truncate(idx *% 131 +% i +% 1);
                _ = try f.writeObj(o, idx * block_size, b, 2);
                try f.maybeCommit(2);
            }
        };
        const edge_blk = edge / block_size;
        for (0..300) |i| try Put.at(&t_fs, obj, i, &blk);
        // Something just under the edge too, so the old tree is as
        // tall as it gets before it grows.
        try Put.at(&t_fs, obj, edge_blk - 300, &blk);
        try t_fs.sync(3);
        for (0..40) |i| try Put.at(&t_fs, obj, edge_blk + 8 + i, &blk);
        try t_fs.sync(4);
        // Churn: every commit frees and reuses blocks.
        for (0..6) |round| {
            for (0..120) |i| try Put.at(&t_fs, obj, edge_blk + 100 + round * 7 + i, &blk);
            try t_fs.sync(5);
        }
        try t_fs2.mount(dev);
        try Audit.run(&t_fs2);
        var idxs: std.ArrayList(u64) = .empty;
        defer idxs.deinit(testing.allocator);
        for (0..300) |i| try idxs.append(testing.allocator, i);
        try idxs.append(testing.allocator, edge_blk - 300);
        for (0..40) |i| try idxs.append(testing.allocator, edge_blk + 8 + i);
        for (idxs.items) |idx| {
            const n = try t_fs2.readObj(obj, idx * block_size, &blk);
            try testing.expectEqual(@as(usize, block_size), n);
            for (blk, 0..) |x, i| try testing.expectEqual(@as(u8, @truncate(idx *% 131 +% i +% 1)), x);
        }
        // What was never written past the edge reads as nothing, not
        // as a copy of the file's start.
        _ = try t_fs2.readObj(obj, (edge_blk + 1) * block_size, &blk);
        for (blk) |x| try testing.expectEqual(@as(u8, 0), x);
    }
}

test "the object map gains a level: the first objects are still themselves" {
    // 8,192 objects fill a map of one root. The next one's leaf was
    // built from a copy of the first leaf, and the first leaf freed.
    var sparse: SparseDev = .{ .map = .init(testing.allocator) };
    defer sparse.map.deinit();
    var dev = sparse.dev();
    dev.nsecs = 1 << 21; // 1 GB
    try Fs.format(dev, 262144, null);
    try t_fs.mount(dev);
    const first = try t_fs.allocObject(.file, 1);
    try t_fs.dirAdd(root_obj, "first", first, .file, 1);
    _ = try t_fs.writeObj(first, 0, "the first file", 1);
    try t_fs.sync(1);
    var last: u32 = first;
    while (last < 8192 + 80) {
        last = try t_fs.allocObject(.file, 2);
        _ = try t_fs.writeObj(last, 0, std.mem.asBytes(&last), 2);
        try t_fs.maybeCommit(2);
    }
    try t_fs.sync(3);
    // Churn, so that anything wrongly freed is handed out again.
    for (0..6) |round| {
        for (0..100) |i| {
            const o: u32 = @intCast(8192 + 40 + i);
            _ = try t_fs.writeObj(o, 0, std.mem.asBytes(&round), 4);
            try t_fs.maybeCommit(4);
        }
        try t_fs.sync(4);
    }
    try t_fs2.mount(dev);
    try Audit.run(&t_fs2);
    try testing.expectEqual(ObjType.dir, (try t_fs2.dnodeOf(root_obj)).typ);
    const found = (try t_fs2.dirLookup(root_obj, "first")).?;
    var buf: [32]u8 = undefined;
    const n = try t_fs2.readObj(found.obj, 0, &buf);
    try testing.expectEqualStrings("the first file", buf[0..n]);
    for ([_]u32{ first + 1, 100, 8191, 8192, 8200 }) |o| {
        var got: u32 = 0;
        _ = try t_fs2.readObj(o, 0, std.mem.asBytes(&got));
        try testing.expectEqual(o, got);
    }
    // An object past the edge that was never made is free, not a
    // copy of an early one.
    try testing.expectEqual(ObjType.free, (try t_fs2.dnodeOf(8192 + 2000)).typ);
}

test "a file written near and far by turns reads back what was written" {
    // One block every 16 MB, with now and then a block back near the
    // start: what a volume in a file does to the volume under it when
    // it grows. Every block is read back, before and after a mount.
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        var sparse: SparseDev = .{ .map = .init(testing.allocator) };
        defer sparse.map.deinit();
        var dev = sparse.dev();
        dev.nsecs = 128 << 21;
        try Fs.format(dev, 262144, key);
        try mountKeyed(&t_fs, dev);
        const obj = try t_fs.allocObject(.file, 1);
        try t_fs.dirAdd(root_obj, "vol", obj, .file, 1);
        var wrote: std.ArrayList(u64) = .empty;
        defer wrote.deinit(testing.allocator);
        const near0: u64 = (16 << 20) / block_size;
        const far_step: u64 = (16 << 20) / block_size;
        var order: std.ArrayList(u64) = .empty;
        defer order.deinit(testing.allocator);
        try order.append(testing.allocator, near0 + 1);
        try order.append(testing.allocator, near0);
        var far: u64 = 2;
        for (0..229) |li| {
            for (0..28) |_| {
                try order.append(testing.allocator, far * far_step);
                far += 1;
            }
            try order.append(testing.allocator, near0 + 2 + li);
        }
        var blk: [block_size]u8 = undefined;
        for (order.items) |idx| {
            for (&blk, 0..) |*x, i| x.* = @truncate(idx *% 131 +% i +% 1);
            _ = try t_fs.writeObj(obj, idx * block_size, &blk, 2);
            try t_fs.maybeCommit(2);
        }
        for ([_]*Fs{ &t_fs, &t_fs2 }) |f| {
            if (f == &t_fs2) {
                try t_fs.sync(3);
                try mountKeyed(f, dev);
            }
            for (order.items, 0..) |idx, nth| {
                const n = try f.readObj(obj, idx * block_size, &blk);
                try testing.expectEqual(@as(usize, block_size), n);
                for (blk, 0..) |x, i| {
                    if (x != @as(u8, @truncate(idx *% 131 +% i +% 1))) {
                        std.debug.print("block {d} (the {d}th written) reads {d} at byte {d}, {s} a mount\n", .{ idx, nth, x, i, if (f == &t_fs) "before" else "after" });
                        return error.ReadBackWrong;
                    }
                }
            }
        }
    }
}

test "grow: from 16 MB to 100 GB on a plain device" {
    var sparse: SparseDev = .{ .map = .init(testing.allocator) };
    defer sparse.map.deinit();
    var dev = sparse.dev();
    dev.nsecs = 32768;
    try Fs.format(dev, 32768, &test_master_key);
    try t_fs.mount(dev);
    try t_fs.setKey(&test_master_key);
    try growFile(&t_fs, "b", 90_000, 2);
    dev.nsecs = 100 << 21;
    try t_fs.mount(dev);
    try t_fs.setKey(&test_master_key);
    try testing.expect(try t_fs.grow());
    try testing.expectEqual(@as(u64, 100 << 21), t_fs.nsecs);
    try growFile(&t_fs, "c", 300_000, 3);
    try t_fs2.mount(dev);
    try t_fs2.setKey(&test_master_key);
    try testing.expectEqualSlices(u32, t_fs.gfree[0..t_fs.gcount], t_fs2.gfree[0..t_fs2.gcount]);
    try growFileIs(&t_fs2, "b", 90_000, 2);
    try growFileIs(&t_fs2, "c", 300_000, 3);
}

test "grow: past what one root of the group table holds, and again" {
    // 7,168 groups fill a table of one root, so
    // 7,100 growing to 7,200 gains the second level, and 7,200 to 7,300
    // grows a table that has it.
    // (Group 0 holds the table `format` writes, so a group is no
    // smaller than that: the device is 8 GB, and holds only the
    // sectors that were written.)
    const gsecs = 2304;
    const sizes = [_]u64{ 7100 * gsecs, 7200 * gsecs, 7300 * gsecs };
    var sparse: SparseDev = .{ .map = .init(testing.allocator) };
    defer sparse.map.deinit();
    var dev = sparse.dev();
    dev.nsecs = sizes[0];
    try Fs.format(dev, gsecs, null);
    try t_fs.mount(dev);
    try testing.expectEqual(@as(u8, 1), t_fs.gt_level);
    try growFile(&t_fs, "b", 90_000, 2);
    for (sizes[1..]) |size| {
        dev.nsecs = size;
        try t_fs.mount(dev);
        try testing.expect(try t_fs.grow());
        try testing.expectEqual(size, t_fs.nsecs);
        try testing.expectEqual(@as(u8, 2), t_fs.gt_level);
        try Audit.run(&t_fs);
        try t_fs2.mount(dev);
        try testing.expectEqualSlices(u32, t_fs.gfree[0..t_fs.gcount], t_fs2.gfree[0..t_fs2.gcount]);
        try growFileIs(&t_fs2, "b", 90_000, 2);
        try growFile(&t_fs2, if (size == sizes[1]) "c" else "d", 200_000, 5);
        try t_fs.mount(dev);
        try Audit.run(&t_fs);
    }
}

test "format, mount, small file round trip, remount persistence" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);

    const obj = try t_fs.allocObject(.file, 100);
    try t_fs.dirAdd(root_obj, "hello.txt", obj, .file, 100);
    _ = try t_fs.writeObj(obj, 0, "hello mossfs v3", 101);
    try t_fs.sync(101);

    // Remount from scratch: everything must persist.
    try t_fs2.mount(dev);
    const found = (try t_fs2.dirLookup(root_obj, "hello.txt")).?;
    try testing.expectEqual(obj, found.obj);
    var buf: [64]u8 = undefined;
    const n = try t_fs2.readObj(found.obj, 0, &buf);
    try testing.expectEqualStrings("hello mossfs v3", buf[0..n]);
    const st = try t_fs2.statObj(found.obj);
    try testing.expectEqual(@as(u64, 101), st.mtime);
    try testing.expectEqual(ObjType.file, st.typ);
}

test "large file through indirect levels, sparse holes, truncate, delete" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);

    const obj = try t_fs.allocObject(.file, 1);
    // Write into the second indirect level (idx 3 + 256 + 10); random
    // pattern so it exercises the raw (incompressible) path.
    const far: u64 = (3 + ptrs_per_block + 10) * block_size;
    var pat: [block_size]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(42);
    prng.random().bytes(&pat);
    _ = try t_fs.writeObj(obj, far, &pat, 2);
    _ = try t_fs.writeObj(obj, 0, "front", 3);
    try t_fs.sync(3);
    try t_fs2.mount(dev);

    var buf: [block_size]u8 = undefined;
    var n = try t_fs2.readObj(obj, far, &buf);
    try testing.expectEqual(block_size, n);
    try testing.expectEqualSlices(u8, &pat, buf[0..block_size]);
    // Sparse middle reads as zeros.
    n = try t_fs2.readObj(obj, 10 * block_size, buf[0..16]);
    try testing.expectEqualSlices(u8, &(.{0} ** 16), buf[0..16]);

    // Truncate to 5 bytes: far block goes to the deleting set; content
    // survives; regrow reads zeros where the old tree used to be.
    try t_fs2.truncateObj(obj, 5, 4);
    try t_fs2.sync(4);
    n = try t_fs2.readObj(obj, 0, &buf);
    try testing.expectEqualStrings("front", buf[0..n]);
    _ = try t_fs2.writeObj(obj, far, "again", 5);
    try t_fs2.sync(5);
    n = try t_fs2.readObj(obj, far, buf[0..8]);
    try testing.expectEqualStrings("again\x00\x00\x00", buf[0..8]);

    // Delete entirely; the deleting set must fully drain.
    _ = try t_fs2.dirRemove(root_obj, "nope", 6); // no-op remove is fine
    try t_fs2.freeObject(obj, 6);
    try t_fs2.sync(6);
    try testing.expect(!t_fs2.deletingPending());
    try t_fs.mount(dev);
    try Audit.run(&t_fs);
    const st = try t_fs2.statObj(obj);
    try testing.expectEqual(ObjType.free, st.typ);
}

/// A file into the second indirect level, cut to `keep` blocks and
/// written again past the cut, read back after a remount and the
/// volume audited, with the file there and with it deleted. `apart`
/// gives the truncate a txg of its own, which is how it has always
/// run in the service (anything in the deleting set made the next
/// maybeCommit commit); without it the cut, some of the drain and the
/// writes share one.
fn truncateThenWrite(keep: u64, apart: bool) !void {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try mountKeyed(&t_fs, dev);

    const blocks = 3 + ptrs_per_block + 40;
    const obj = try t_fs.allocObject(.file, 1);
    var prng = std.Random.DefaultPrng.init(keep + 1);
    var a: [block_size]u8 = undefined;
    for (0..blocks) |i| {
        prng.random().bytes(&a);
        _ = try t_fs.writeObj(obj, i * block_size, &a, 1);
        if (i % 64 == 63) try t_fs.commit();
    }
    try t_fs.sync(1);

    try t_fs.truncateObj(obj, keep * block_size, 2);
    if (apart) try t_fs.sync(2) else _ = try t_fs.drainDeleting(8, 2);
    var prng2 = std.Random.DefaultPrng.init(keep + 1000);
    for (keep..blocks) |i| {
        prng2.random().bytes(&a);
        _ = try t_fs.writeObj(obj, i * block_size, &a, 2);
        if (i % 100 == 99) try t_fs.commit();
    }
    try t_fs.sync(2);

    try mountKeyed(&t_fs2, dev);
    var want = std.Random.DefaultPrng.init(keep + 1);
    var want2 = std.Random.DefaultPrng.init(keep + 1000);
    var got: [block_size]u8 = undefined;
    for (0..blocks) |i| {
        want.random().bytes(&a);
        if (i >= keep) want2.random().bytes(&a);
        try testing.expectEqual(block_size, try t_fs2.readObj(obj, i * block_size, &got));
        try testing.expectEqualSlices(u8, &a, &got);
    }
    try Audit.run(&t_fs2);
    try t_fs2.freeObject(obj, 3);
    try t_fs2.sync(3);
    try mountKeyed(&t_fs, dev);
    try Audit.run(&t_fs);
}

const truncate_keeps = [_]u64{ 0, 2, 3, 100, 259, 260, 290 };

test "a file cut and written again past the cut, all in one txg" {
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        for (truncate_keeps) |keep| try truncateThenWrite(keep, false);
    }
}

test "a file cut and written again past the cut, the truncate in its own txg" {
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        for (truncate_keeps) |keep| try truncateThenWrite(keep, true);
    }
}

test "a file emptied and rewritten the way the service does it, over and over" {
    // maybeCommit after every operation, as fssvc calls it: the cut,
    // the slices of the deleting set and the 32 KB writes share txgs
    // however maybeCommit decides. A second file is written and
    // deleted alongside so the frees have somewhere wrong to go.
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        var rd: RamDev = undefined;
        const dev = freshDev(&rd);
        try fmtDev(dev);
        try mountKeyed(&t_fs, dev);
        const blocks = 3 + ptrs_per_block + 40;
        const obj = try t_fs.allocObject(.file, 1);
        try t_fs.dirAdd(root_obj, "big", obj, .file, 1);
        var chunk: [8 * block_size]u8 = undefined;
        var got: [8 * block_size]u8 = undefined;
        for (0..6) |round| {
            var prng = std.Random.DefaultPrng.init(round + 1);
            // Half of each chunk compresses, so both stored forms are cut.
            try t_fs.truncateObj(obj, if (round % 3 == 2) 5 * block_size else 0, round);
            try t_fs.maybeCommit(round);
            const other = try t_fs.allocObject(.file, round);
            try t_fs.dirAdd(root_obj, "other", other, .file, round);
            var off: u64 = 0;
            while (off < blocks * block_size) : (off += chunk.len) {
                prng.random().bytes(chunk[0 .. chunk.len / 2]);
                @memset(chunk[chunk.len / 2 ..], @intCast(round));
                _ = try t_fs.writeObj(obj, off, &chunk, round);
                try t_fs.maybeCommit(round);
                if (off % (4 * chunk.len) == 0) {
                    _ = try t_fs.writeObj(other, off / 4, chunk[0..block_size], round);
                    try t_fs.maybeCommit(round);
                }
            }
            _ = try t_fs.dirRemove(root_obj, "other", round);
            try t_fs.freeObject(other, round);
            try t_fs.maybeCommit(round);
            if (round % 2 == 1) try t_fs.sync(round);

            // Read back through the live filesystem, then from disk.
            try t_fs.sync(round);
            try mountKeyed(&t_fs2, dev);
            var want = std.Random.DefaultPrng.init(round + 1);
            off = 0;
            while (off < blocks * block_size) : (off += chunk.len) {
                want.random().bytes(chunk[0 .. chunk.len / 2]);
                @memset(chunk[chunk.len / 2 ..], @intCast(round));
                try testing.expectEqual(chunk.len, try t_fs2.readObj(obj, off, &got));
                try testing.expectEqualSlices(u8, &chunk, &got);
            }
            try Audit.run(&t_fs2);
        }
    }
}

test "directories: add, lookup, remove, list, emptiness" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);

    const d = try t_fs.allocObject(.dir, 1);
    try t_fs.dirAdd(root_obj, "sub", d, .dir, 1);
    const f = try t_fs.allocObject(.file, 2);
    try t_fs.dirAdd(d, "a.txt", f, .file, 2);
    try testing.expect(!try t_fs.dirIsEmpty(d));
    try testing.expect((try t_fs.dirLookup(d, "a.txt")) != null);
    try testing.expect((try t_fs.dirLookup(d, "b.txt")) == null);
    try testing.expect(try t_fs.dirRemove(d, "a.txt", 3));
    try testing.expect(try t_fs.dirIsEmpty(d));
    try t_fs.sync(3);

    try t_fs2.mount(dev);
    try testing.expect(try t_fs2.dirIsEmpty(d));
    var out: [256]u8 = undefined;
    const n = try t_fs2.dirList(root_obj, &out);
    try testing.expectEqualStrings("sub\n", out[0..n]);
}

var t_rename_undo: Fs.RenameUndo = undefined;

fn renameTestFiles() !struct { old: u32, fresh: u32 } {
    const old = try t_fs.allocObject(.file, 1);
    const fresh = try t_fs.allocObject(.file, 1);
    try t_fs.dirAdd(root_obj, "document", old, .file, 1);
    try t_fs.dirAdd(root_obj, "staging", fresh, .file, 1);
    _ = try t_fs.writeObj(old, 0, "ORIGINAL", 1);
    _ = try t_fs.writeObj(fresh, 0, "REPLACEMENT", 1);
    try t_fs.sync(1);
    return .{ .old = old, .fresh = fresh };
}

fn renameTestApply(fs: *Fs) !void {
    const source = (try fs.dirLookup(root_obj, "staging")).?;
    const target = try fs.dirLookup(root_obj, "document");
    try fs.dirRename(root_obj, "staging", root_obj, "document", source, target, 2, &t_rename_undo);
}

test "failed rename restores target, source and deletion overlays" {
    t_key = null;
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);
    const objs = try renameTestFiles();
    // Permit the target directory's first edit, then exhaust the overlay
    // when freeing the original appends to the deleting set. Previously the
    // failed operation left the original name absent and could commit that.
    for (t_fs.dd[0 .. max_dirty_data - 1], 0..) |*slot, index| {
        slot.* = .{ .used = true, .obj = max_objs - 1, .blkidx = index };
    }
    t_fs.dd_count = max_dirty_data - 1;
    try testing.expectError(Error.Overflow, renameTestApply(&t_fs));
    try testing.expectEqual(objs.old, (try t_fs.dirLookup(root_obj, "document")).?.obj);
    try testing.expectEqual(objs.fresh, (try t_fs.dirLookup(root_obj, "staging")).?.obj);
    try testing.expectEqual(@as(u32, max_dirty_data - 1), t_fs.dd_count);
    try testing.expectEqual(@as(u64, 0), (try t_fs.dnodeOf(delset_obj)).size);
    var bytes: [32]u8 = undefined;
    try testing.expectEqualStrings("ORIGINAL", bytes[0..try t_fs.readObj(objs.old, 0, &bytes)]);
    // Remove only the synthetic pressure and prove the failed rename cannot
    // sneak into a later commit; an unrelated write still persists normally.
    for (t_fs.dd[0 .. max_dirty_data - 1]) |*slot| slot.used = false;
    t_fs.dd_count = 0;
    _ = try t_fs.writeObj(objs.fresh, 0, "REPLACEMENT", 3);
    try t_fs.sync(3);
    try t_fs2.mount(dev);
    try testing.expectEqual(objs.old, (try t_fs2.dirLookup(root_obj, "document")).?.obj);
    try testing.expectEqual(objs.fresh, (try t_fs2.dirLookup(root_obj, "staging")).?.obj);

    // Also fail after directory bytes were edited but its dnode cannot be
    // claimed. The checkpoint must restore data, not just slot counters.
    try t_fs.mount(dev);
    for (&t_fs.ddn, 0..) |*slot, index| {
        slot.* = .{ .used = true, .obj = max_objs - 1 - @as(u32, @intCast(index)) };
    }
    try testing.expectError(Error.Overflow, renameTestApply(&t_fs));
    try testing.expectEqual(objs.old, (try t_fs.dirLookup(root_obj, "document")).?.obj);
    try testing.expectEqual(objs.fresh, (try t_fs.dirLookup(root_obj, "staging")).?.obj);
    try testing.expectEqual(@as(u32, 0), t_fs.dd_count);
    try t_fs.mount(dev);
    @memset(t_fs.gfree[0..t_fs.gcount], 0);
    try testing.expectError(Error.NoSpace, renameTestApply(&t_fs));
    try testing.expectEqual(objs.old, (try t_fs.dirLookup(root_obj, "document")).?.obj);
    try testing.expectEqual(objs.fresh, (try t_fs.dirLookup(root_obj, "staging")).?.obj);
}

test "a full volume still takes a delete, commits it, and has room again" {
    t_key = null;
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);
    // Fill it: files of 512 KB (dd-sized writes) until a write is refused.
    var chunk: [block_size]u8 = undefined;
    for (&chunk, 0..) |*b, i| b.* = @truncate(i * 7 + 13); // incompressible enough
    var n_files: u32 = 0;
    var full = false;
    while (!full and n_files < 64) : (n_files += 1) {
        const obj = try t_fs.allocObject(.file, 1);
        var name: [16]u8 = undefined;
        try t_fs.dirAdd(root_obj, try std.fmt.bufPrint(&name, "big{d}", .{n_files}), obj, .file, 1);
        var off: u64 = 0;
        while (off < 512 * 1024) : (off += block_size) {
            var prng = std.Random.DefaultPrng.init(off ^ n_files);
            prng.random().bytes(&chunk);
            _ = t_fs.writeObj(obj, off, &chunk, 1) catch |err| {
                try testing.expectEqual(Error.NoSpace, err);
                // Refused against what this txg has promised: land it and
                // ask once more. Refused again is full.
                try t_fs.sync(1);
                _ = t_fs.writeObj(obj, off, &chunk, 1) catch |again| {
                    try testing.expectEqual(Error.NoSpace, again);
                    full = true;
                    break;
                };
                continue;
            };
            try t_fs.maybeCommit(1);
        }
    }
    try testing.expect(full);
    try t_fs.sync(2);
    // The reserve held: the commit landed with room to spare.
    try testing.expect(try t_fs.freeBlocksTotal() > 0);
    // A delete goes through, commits, and after the deleting set drains
    // the volume takes writes again.
    const gone = (try t_fs.dirLookup(root_obj, "big0")).?;
    try testing.expect(try t_fs.dirRemove(root_obj, "big0", 3));
    try t_fs.freeObject(gone.obj, 3);
    try t_fs.sync(3);
    var rounds: u32 = 0;
    while (t_fs.deletingPending() and rounds < 64) : (rounds += 1) try t_fs.sync(4 + rounds);
    try testing.expect(!t_fs.deletingPending());
    const fresh = try t_fs.allocObject(.file, 80);
    try t_fs.dirAdd(root_obj, "after", fresh, .file, 80);
    _ = try t_fs.writeObj(fresh, 0, &chunk, 80);
    try t_fs.sync(80);
    try t_fs2.mount(dev);
    try testing.expect((try t_fs2.dirLookup(root_obj, "big0")) == null);
    try testing.expect((try t_fs2.dirLookup(root_obj, "after")) != null);
}

test "failed cross-directory rename rolls back partial hash conversion" {
    t_key = null;
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);
    const dir = try t_fs.allocObject(.dir, 1);
    const obj = try t_fs.allocObject(.file, 1);
    try t_fs.dirAdd(root_obj, "source", obj, .file, 1);
    for (0..64) |index| {
        var name: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&name, "file{d}", .{index});
        try t_fs.dirAdd(dir, text, obj, .file, 1);
    }
    try t_fs.sync(1);
    // Two free overlay slots: remove source, overwrite target's linear
    // block with a hash header, then fail while writing its first bucket.
    for (t_fs.dd[0 .. max_dirty_data - 2], 0..) |*slot, index| {
        slot.* = .{ .used = true, .obj = max_objs - 1, .blkidx = index };
    }
    t_fs.dd_count = max_dirty_data - 2;
    const source = (try t_fs.dirLookup(root_obj, "source")).?;
    try testing.expectError(Error.Overflow, t_fs.dirRename(root_obj, "source", dir, "moved", source, null, 2, &t_rename_undo));
    try testing.expectEqual(obj, (try t_fs.dirLookup(root_obj, "source")).?.obj);
    try testing.expect((try t_fs.dirLookup(dir, "moved")) == null);
    for (0..64) |index| {
        var name: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&name, "file{d}", .{index});
        try testing.expectEqual(obj, (try t_fs.dirLookup(dir, text)).?.obj);
    }
    try testing.expect(!Fs.isHashed(&(try t_fs.dnodeOf(dir))));
}

fn renameCrashSweep() !void {
    var rd: RamDev = undefined;
    var dev = freshDev(&rd);
    try fmtDev(dev);
    try mountKeyed(&t_fs, dev);
    const objs = try renameTestFiles();
    @memcpy(&t_snap, &t_storage);
    try renameTestApply(&t_fs);
    rd.wlog_len = 0;
    try t_fs.sync(2);
    const writes = rd.wlog_len;
    try testing.expect(writes > 4);
    for (0..2) |tear| {
        for (0..writes + 1) |cut| {
            @memcpy(&t_storage, &t_snap);
            rd = .{ .secs = &t_storage, .cut_after = cut, .tear_final = tear == 1 and cut > 0 };
            dev = rd.dev();
            try mountKeyed(&t_fs, dev);
            try renameTestApply(&t_fs);
            t_fs.sync(2) catch {};
            rd.cut_after = null;
            rd.tear_final = false;
            try mountKeyed(&t_fs2, dev);
            const target = (try t_fs2.dirLookup(root_obj, "document")).?;
            const source = try t_fs2.dirLookup(root_obj, "staging");
            var bytes: [32]u8 = undefined;
            const n = try t_fs2.readObj(target.obj, 0, &bytes);
            if (target.obj == objs.old) {
                try testing.expectEqualStrings("ORIGINAL", bytes[0..n]);
                try testing.expectEqual(objs.fresh, source.?.obj);
            } else {
                try testing.expectEqual(objs.fresh, target.obj);
                try testing.expectEqualStrings("REPLACEMENT", bytes[0..n]);
                try testing.expect(source == null);
                try testing.expectEqual(ObjType.free, (try t_fs2.dnodeOf(objs.old)).typ);
            }
        }
    }
}

test "rename replacement crash sweep plaintext and encrypted" {
    t_key = null;
    try renameCrashSweep();
    t_key = &test_master_key;
    defer t_key = null;
    try renameCrashSweep();
}

test "hashed directories: conversion, splits, lookup, remove, list, remount" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);

    const d = try t_fs.allocObject(.dir, 1);
    try t_fs.dirAdd(root_obj, "big", d, .dir, 1);
    // Well past one block and through several splits.
    const count: u32 = 700;
    var name: [16]u8 = undefined;
    for (0..count) |i| {
        const n = std.fmt.bufPrint(&name, "entry-{d}", .{i}) catch unreachable;
        try t_fs.dirAdd(d, n, @intCast(1000 + i), .file, 2);
        if (i % 50 == 0) try t_fs.maybeCommit(2);
    }
    try testing.expect(Fs.isHashed(&(try t_fs.dnodeOf(d))));
    for (0..count) |i| {
        const n = std.fmt.bufPrint(&name, "entry-{d}", .{i}) catch unreachable;
        const ref = (try t_fs.dirLookup(d, n)) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u32, @intCast(1000 + i)), ref.obj);
    }
    try testing.expect((try t_fs.dirLookup(d, "entry-700")) == null);
    try testing.expect((try t_fs.dirLookup(d, "entry")) == null);
    // Remove every third; the rest stay findable, the removed do not.
    for (0..count) |i| {
        if (i % 3 != 0) continue;
        const n = std.fmt.bufPrint(&name, "entry-{d}", .{i}) catch unreachable;
        try testing.expect(try t_fs.dirRemove(d, n, 3));
    }
    try t_fs.sync(3);
    try t_fs2.mount(dev);
    var live: usize = 0;
    for (0..count) |i| {
        const n = std.fmt.bufPrint(&name, "entry-{d}", .{i}) catch unreachable;
        const found = try t_fs2.dirLookup(d, n);
        if (i % 3 == 0) try testing.expect(found == null) else {
            try testing.expect(found != null);
            live += 1;
        }
    }
    // The listing has exactly the live names, each once.
    var out: [16384]u8 = undefined;
    const n = try t_fs2.dirList(d, &out);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, out[0..n], '\n');
    while (it.next()) |l| {
        if (l.len > 0) lines += 1;
    }
    try testing.expectEqual(live, lines);
    try testing.expect(!try t_fs2.dirIsEmpty(d));
    // Re-adding a removed name lands in a free slot.
    try t_fs2.dirAdd(d, "entry-0", 5000, .file, 4);
    try testing.expectEqual(@as(u32, 5000), (try t_fs2.dirLookup(d, "entry-0")).?.obj);
    // Small directories stay linear, in insertion order.
    try testing.expect(!Fs.isHashed(&(try t_fs2.dnodeOf(root_obj))));
}

test "corruption is detected, never returned" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);
    const obj = try t_fs.allocObject(.file, 1);
    var pat: [block_size]u8 = undefined;
    for (&pat, 0..) |*c, i| c.* = @truncate(i);
    _ = try t_fs.writeObj(obj, 0, &pat, 1);
    try t_fs.sync(1);

    // Find the file's data run on disk and flip one byte.
    try t_fs2.mount(dev);
    const dn = try t_fs2.dnodeOf(obj);
    const victim = dn.direct[0].sec();
    try testing.expect(victim != 0);
    t_storage[@intCast(victim)][100] ^= 0x40;

    var buf: [block_size]u8 = undefined;
    try testing.expectError(Error.Corrupt, t_fs2.readObj(obj, 0, &buf));
}

test "superblock rotation: older valid slot wins over a torn newest" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);
    const obj = try t_fs.allocObject(.file, 1);
    _ = try t_fs.writeObj(obj, 0, "one", 1);
    try t_fs.sync(1);
    _ = try t_fs.writeObj(obj, 0, "two", 2);
    try t_fs.sync(2);
    const latest_slot = (t_fs.slot_next + sb_slots - 1) % sb_slots;
    // Corrupt the newest superblock: mount must fall back cleanly.
    t_storage[latest_slot * spb][500] ^= 0xFF;
    try t_fs2.mount(dev);
    var buf: [8]u8 = undefined;
    const n = try t_fs2.readObj(obj, 0, &buf);
    try testing.expectEqualStrings("one", buf[0..n]);
}

/// Block `i` of a stream whose blocks store as every length from one
/// sector to eight: so much of it random, the rest one byte.
fn mixedBlock(i: u64, seed: u64, out: *[block_size]u8) void {
    var prng = std.Random.DefaultPrng.init(seed *% 1000003 +% i);
    const noisy: usize = @intCast(((i * 5 + seed) % 9) * sector_size);
    @memset(out, @truncate(i));
    prng.random().bytes(out[0..@min(noisy, block_size)]);
}

/// The requests the recorded writes become when runs that touch are
/// joined up to 64 sectors: what the service's staging sends a drive.
fn joinedRequests(rd: *const RamDev) usize {
    var n: usize = 0;
    var next: u64 = 0;
    var len: u64 = 0;
    for (rd.wlog[0..rd.wlog_len]) |r| {
        const sec = r & 0xffff_ffff_ffff;
        const cnt = r >> 48;
        if (n != 0 and sec == next and len + cnt <= 64) {
            len += cnt;
        } else {
            n += 1;
            len = cnt;
        }
        next = sec + cnt;
    }
    return n;
}

test "a stream of blocks is one run on the medium, whatever each compressed to" {
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        var rd: RamDev = undefined;
        const dev = freshDev(&rd);
        try fmtDev(dev);
        try mountKeyed(&t_fs, dev);
        const blocks = 120;
        const obj = try t_fs.allocObject(.file, 1);
        try t_fs.dirAdd(root_obj, "stream", obj, .file, 1);
        try t_fs.sync(1);

        var blk: [block_size]u8 = undefined;
        for (0..blocks) |i| {
            mixedBlock(i, 1, &blk);
            _ = try t_fs.writeObj(obj, i * block_size, &blk, 2);
        }
        rd.wlog_len = 0;
        try t_fs.sync(2);

        // Every stored length is there, and the data is end to end.
        var lens: [spb + 1]u32 = @splat(0);
        var data_secs: u64 = 0;
        var expect_next: u64 = 0;
        var breaks: u32 = 0;
        for (0..blocks) |i| {
            const p = try t_fs.origFileBlockPtr(obj, i);
            lens[@intCast(p.psize())] += 1;
            data_secs += p.psize();
            if (i != 0 and p.sec() != expect_next) breaks += 1;
            expect_next = p.sec() + p.psize();
        }
        for (lens[1..]) |c| try testing.expect(c != 0);
        // A place taken by the file's one indirect block, at most.
        try testing.expect(breaks <= 2);
        // 120 commands before v5; now the data's 32 KB requests and
        // the commit's handful of metadata blocks.
        const reqs = joinedRequests(&rd);
        try testing.expect(reqs <= data_secs / 64 + 12);

        // Read back after a remount, and the volume holds what it says.
        try mountKeyed(&t_fs2, dev);
        var got: [block_size]u8 = undefined;
        for (0..blocks) |i| {
            mixedBlock(i, 1, &blk);
            try testing.expectEqual(block_size, try t_fs2.readObj(obj, i * block_size, &got));
            try testing.expectEqualSlices(u8, &blk, &got);
        }
        try Audit.run(&t_fs2);
    }
}

test "a file that is only being written reads nothing back from the medium" {
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        var rd: RamDev = undefined;
        const dev = freshDev(&rd);
        try fmtDev(dev);
        try mountKeyed(&t_fs, dev);
        const obj = try t_fs.allocObject(.file, 1);
        try t_fs.dirAdd(root_obj, "stream", obj, .file, 1);
        try t_fs.sync(1);
        // As the service is driven: 32 KB a write, maybeCommit after
        // each. Twice, the second time over the first's contents, so
        // the deleting set is draining beside the writes.
        const blocks = 800;
        var chunk: [8 * block_size]u8 = undefined;
        for (0..2) |pass| {
            try t_fs.truncateObj(obj, 0, 2);
            const commits = t_fs.commits;
            rd.reads = 0;
            var i: u64 = 0;
            while (i < blocks) : (i += 8) {
                for (0..8) |k| mixedBlock(i + k, pass, chunk[k * block_size ..][0..block_size]);
                _ = try t_fs.writeObj(obj, i * block_size, &chunk, 2);
                try t_fs.maybeCommit(2);
            }
            try t_fs.sync(2);
            try testing.expect(t_fs.commits - commits >= 5);
            // What a commit needs it wrote in the one before: the
            // object map, the file's nodes, the bitmaps, the group
            // table. All that is left to read is the bitmap of a
            // group the stream reaches for the first time (these
            // groups are 2 MB). 2.7 reads a commit before 2026-12-04.
            try testing.expect(rd.reads <= 3);
        }
        try mountKeyed(&t_fs2, dev);
        var got: [block_size]u8 = undefined;
        var want: [block_size]u8 = undefined;
        for (0..blocks) |i| {
            mixedBlock(i, 1, &want);
            try testing.expectEqual(block_size, try t_fs2.readObj(obj, i * block_size, &got));
            try testing.expectEqualSlices(u8, &want, &got);
        }
        try Audit.run(&t_fs2);
    }
}

test "runs across bitmap bytes are freed, reused and counted: rewrites and deletes, audited" {
    for ([_]?*const [32]u8{ null, &test_master_key }) |key| {
        t_key = key;
        defer t_key = null;
        var rd: RamDev = undefined;
        const dev = freshDev(&rd);
        try fmtDev(dev);
        try mountKeyed(&t_fs, dev);
        // The root directory keeps its one block once it has had a
        // name in it: measure from there.
        const tmp = try t_fs.allocObject(.file, 1);
        try t_fs.dirAdd(root_obj, "tmp", tmp, .file, 1);
        try t_fs.sync(1);
        _ = try t_fs.dirRemove(root_obj, "tmp", 1);
        try t_fs.freeObject(tmp, 1);
        try t_fs.sync(1);
        const start_free = try t_fs.freeBlocksTotal();
        const files = 4;
        const blocks = 60;
        var objs: [files]u32 = undefined;
        var seeds: [files]u64 = undefined;
        for (&objs, 0..) |*o, f| {
            o.* = try t_fs.allocObject(.file, 1);
            var name: [8]u8 = undefined;
            try t_fs.dirAdd(root_obj, try std.fmt.bufPrint(&name, "f{d}", .{f}), o.*, .file, 1);
            seeds[f] = f;
        }
        var blk: [block_size]u8 = undefined;
        var got: [block_size]u8 = undefined;
        var round: u64 = 0;
        while (round < 12) : (round += 1) {
            // Files written a block at a time in turn, so their runs
            // interleave; then one is rewritten in place (its blocks a
            // different length each), one is cut short, one emptied.
            const f = round % files;
            seeds[f] = 100 + round;
            switch (round % 3) {
                0 => {},
                1 => try t_fs.truncateObj(objs[f], 7 * block_size + 100, round),
                else => try t_fs.truncateObj(objs[f], 0, round),
            }
            for (0..blocks) |i| {
                mixedBlock(i, seeds[f], &blk);
                _ = try t_fs.writeObj(objs[f], i * block_size, &blk, round);
                const g = (f + 1) % files;
                mixedBlock(i, seeds[g], &blk);
                _ = try t_fs.writeObj(objs[g], i * block_size, &blk, round);
                try t_fs.maybeCommit(round);
            }
            try t_fs.sync(round);
            try mountKeyed(&t_fs2, dev);
            try Audit.run(&t_fs2);
            for (objs, 0..) |o, fi| {
                const st = try t_fs2.statObj(o);
                if (st.size == 0) continue;
                try testing.expectEqual(@as(u64, blocks * block_size), st.size);
                for (0..blocks) |i| {
                    mixedBlock(i, seeds[fi], &blk);
                    try testing.expectEqual(block_size, try t_fs2.readObj(o, i * block_size, &got));
                    try testing.expectEqualSlices(u8, &blk, &got);
                }
            }
        }
        // Everything deleted: every byte is free again.
        for (objs, 0..) |o, f| {
            var name: [8]u8 = undefined;
            _ = try t_fs.dirRemove(root_obj, try std.fmt.bufPrint(&name, "f{d}", .{f}), 99);
            try t_fs.freeObject(o, 99);
        }
        try t_fs.sync(99);
        try mountKeyed(&t_fs2, dev);
        try Audit.run(&t_fs2);
        try testing.expectEqual(start_free, try t_fs2.freeBlocksTotal());
    }
}

test "a volume's compression is its own: kept across a mount, and for what is written after" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);
    try testing.expectEqual(Compression.normal, t_fs.compression);
    var text: [block_size]u8 = undefined;
    for (0..block_size / 64) |i| @memcpy(text[i * 64 ..][0..64], "all work and no play makes moss a dull filesystem ~~~~~~~~~~~~~\n");

    // The default: 24 blocks of text cost far less than 24 blocks.
    const a = try t_fs.allocObject(.file, 1);
    const free0 = try t_fs.freeBlocksTotal();
    for (0..24) |i| _ = try t_fs.writeObj(a, i * block_size, &text, 1);
    try t_fs.sync(1);
    const free1 = try t_fs.freeBlocksTotal();
    try testing.expect(free0 - free1 < 16);
    // A volume nobody has set says what it said before the setting.
    var sb: [block_size]u8 = undefined;
    try dev.read(((t_fs.slot_next + sb_slots - 1) % sb_slots) * spb, spb, &sb);
    try testing.expectEqual(fs_version_plain, leU(u32, sb[4..8]));

    // Off, with nothing else to write: the commit is the setting's own.
    t_fs.setCompression(.off);
    try testing.expect(t_fs.hasWork());
    try t_fs.sync(2);
    try testing.expect(!t_fs.hasWork());
    try dev.read(((t_fs.slot_next + sb_slots - 1) % sb_slots) * spb, spb, &sb);
    try testing.expectEqual(fs_version, leU(u32, sb[4..8]));
    try t_fs2.mount(dev);
    try testing.expectEqual(Compression.off, t_fs2.compression);

    // The same text now costs a block a block; what was stored before
    // is as it was, and reads back.
    const b = try t_fs2.allocObject(.file, 3);
    const free2 = try t_fs2.freeBlocksTotal();
    for (0..24) |i| _ = try t_fs2.writeObj(b, i * block_size, &text, 3);
    try t_fs2.sync(3);
    const free3 = try t_fs2.freeBlocksTotal();
    try testing.expect(free2 - free3 >= 24);
    var back: [block_size]u8 = undefined;
    for ([_]u32{ a, b }) |obj| {
        try testing.expectEqual(@as(usize, block_size), try t_fs2.readObj(obj, 5 * block_size, &back));
        try testing.expectEqualSlices(u8, &text, &back);
    }

    // Written again under `fast`, the second file gives its space back.
    t_fs2.setCompression(.fast);
    for (0..24) |i| _ = try t_fs2.writeObj(b, i * block_size, &text, 4);
    try t_fs2.sync(4);
    try testing.expect(try t_fs2.freeBlocksTotal() > free3 + 8);
    try t_fs.mount(dev);
    try testing.expectEqual(Compression.fast, t_fs.compression);
    try testing.expectEqual(@as(usize, block_size), try t_fs.readObj(b, 23 * block_size, &back));
    try testing.expectEqualSlices(u8, &text, &back);
    try Audit.run(&t_fs);

    // A setting from a later build is a volume this one does not read.
    try dev.read(((t_fs.slot_next + sb_slots - 1) % sb_slots) * spb, spb, &sb);
    sb[97] = 9;
    puU(u64, sb[block_size - 8 ..], std.hash.XxHash64.hash(0x5342, sb[0 .. block_size - 8]));
    try dev.write(((t_fs.slot_next + sb_slots - 1) % sb_slots) * spb, spb, &sb);
    try testing.expectError(Error.NoFilesystem, t_fs2.mount(dev));
}

test "compression saves space; incompressible data stays raw" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try t_fs.mount(dev);
    const before = try t_fs.freeBlocksTotal();

    // 24 highly-compressible blocks.
    const zo = try t_fs.allocObject(.file, 1);
    var text: [block_size]u8 = undefined;
    for (0..block_size / 64) |i| @memcpy(text[i * 64 ..][0..64], "all work and no play makes moss a dull filesystem ~~~~~~~~~~~~~\n");
    for (0..24) |i| _ = try t_fs.writeObj(zo, i * block_size, &text, 1);
    try t_fs.sync(1);
    const after_comp = try t_fs.freeBlocksTotal();
    const comp_cost = before - after_comp;
    // 24 compressed blocks must cost far fewer than 24 free bytes
    // (sub-byte packing), plus a handful of metadata blocks.
    try testing.expect(comp_cost < 16);

    // 24 incompressible blocks cost at least one byte each.
    const ro = try t_fs.allocObject(.file, 2);
    var prng = std.Random.DefaultPrng.init(7);
    var rnd: [block_size]u8 = undefined;
    for (0..24) |i| {
        prng.random().bytes(&rnd);
        _ = try t_fs.writeObj(ro, i * block_size, &rnd, 2);
    }
    try t_fs.sync(2);
    const after_raw = try t_fs.freeBlocksTotal();
    try testing.expect(after_comp - after_raw >= 24);

    // Both read back exactly right after a remount.
    try t_fs2.mount(dev);
    var buf: [block_size]u8 = undefined;
    _ = try t_fs2.readObj(zo, 23 * block_size, &buf);
    try testing.expectEqualSlices(u8, &text, &buf);
    prng = std.Random.DefaultPrng.init(7);
    for (0..24) |i| {
        prng.random().bytes(&rnd);
        _ = try t_fs2.readObj(ro, i * block_size, &buf);
        try testing.expectEqualSlices(u8, &rnd, &buf);
    }
}

test "encrypted volume: roundtrip, key gating, wrong key fails at setKey" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try Fs.format(dev, test_group_secs, &test_master_key);
    try t_fs.mount(dev);
    try testing.expect(t_fs.keyRequired());

    // Keyless: allocation metadata is readable, objects are not.
    var buf: [64]u8 = undefined;
    try testing.expectError(Error.NoKey, t_fs.readObj(root_obj, 0, &buf));
    _ = try t_fs.freeBlocksTotal();

    // Wrong key: rejected at setKey by the superblock MAC, cleanly.
    var wrong = test_master_key;
    wrong[0] ^= 1;
    try testing.expectError(Error.BadKey, t_fs.setKey(&wrong));
    try testing.expect(t_fs.keyRequired());

    try t_fs.setKey(&test_master_key);
    const obj = try t_fs.allocObject(.file, 1);
    try t_fs.dirAdd(root_obj, "secret.txt", obj, .file, 1);
    _ = try t_fs.writeObj(obj, 0, "attack at dawn, obviously", 1);
    try t_fs.sync(1);

    // The plaintext must not appear anywhere on the device.
    const raw = @as([*]const u8, @ptrCast(&t_storage))[0 .. test_secs * sector_size];
    try testing.expect(std.mem.indexOf(u8, raw, "attack at dawn") == null);
    try testing.expect(std.mem.indexOf(u8, raw, "secret.txt") == null);

    // Remount + key: everything back.
    try t_fs2.mount(dev);
    try t_fs2.setKey(&test_master_key);
    const found = (try t_fs2.dirLookup(root_obj, "secret.txt")).?;
    const n = try t_fs2.readObj(found.obj, 0, &buf);
    try testing.expectEqualStrings("attack at dawn, obviously", buf[0..n]);
}

test "encrypted volume: ciphertext flip fails closed; SB splice is caught" {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try Fs.format(dev, test_group_secs, &test_master_key);
    try t_fs.mount(dev);
    try t_fs.setKey(&test_master_key);
    const obj = try t_fs.allocObject(.file, 1);
    var pat: [block_size]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(3);
    prng.random().bytes(&pat);
    _ = try t_fs.writeObj(obj, 0, &pat, 1);
    try t_fs.sync(1);

    // Flip one ciphertext byte: the keyed MAC must reject the block.
    try t_fs2.mount(dev);
    try t_fs2.setKey(&test_master_key);
    const dn = try t_fs2.dnodeOf(obj);
    t_storage[@intCast(dn.direct[0].sec())][7] ^= 0x01;
    var buf: [block_size]u8 = undefined;
    try testing.expectError(Error.Corrupt, t_fs2.readObj(obj, 0, &buf));

    // SB splice: edit the elected slot and re-seal its keyless checksum.
    // Election still accepts it — but setKey's keyed MAC does not.
    const slot = (t_fs.slot_next + sb_slots - 1) % sb_slots;
    var sb: [block_size]u8 = undefined;
    for (0..spb) |i| @memcpy(sb[i * sector_size ..][0..sector_size], &t_storage[slot * spb + i]);
    sb[48] ^= 0x04; // graft a different objmap root pointer
    const sc = std.hash.XxHash64.hash(0x5342, sb[0 .. block_size - 8]);
    puU(u64, sb[block_size - 8 ..], sc);
    for (0..spb) |i| @memcpy(&t_storage[slot * spb + i], sb[i * sector_size ..][0..sector_size]);
    try t_fs2.mount(dev);
    try testing.expectError(Error.BadKey, t_fs2.setKey(&test_master_key));
}

// The heart of the matter: run a scripted workload; for every prefix of
// the write stream (clean cut AND torn final write), remount and verify
// the filesystem is consistent and equals either the pre- or post-txg
// state. Runs on both a plaintext and an encrypted volume.
fn crashSweep() !void {
    var rd: RamDev = undefined;
    var dev = freshDev(&rd);
    try fmtDev(dev);
    try mountKeyed(&t_fs, dev);
    const obj = try t_fs.allocObject(.file, 1);
    try t_fs.dirAdd(root_obj, "f", obj, .file, 1);
    _ = try t_fs.writeObj(obj, 0, "BEFORE-STATE", 1);
    try t_fs.sync(1);

    // Snapshot the committed image (global: far too big for the stack).
    @memcpy(&t_snap, &t_storage);

    // The txg under test: rewrite the file + create a second one.
    // First, count its writes with no cut.
    _ = try t_fs.writeObj(obj, 0, "AFTER!-STATE", 2);
    const obj2 = try t_fs.allocObject(.file, 2);
    try t_fs.dirAdd(root_obj, "g", obj2, .file, 2);
    _ = try t_fs.writeObj(obj2, 0, "second file", 2);
    rd.wlog_len = 0;
    try t_fs.sync(2);
    const total_writes = rd.wlog_len;
    try testing.expect(total_writes > 4);

    for (0..2) |tear| {
        var cut: usize = 0;
        while (cut <= total_writes) : (cut += 1) {
            // Restore the pre-txg image and replay with a cut.
            @memcpy(&t_storage, &t_snap);
            rd = .{ .secs = &t_storage };
            rd.cut_after = cut;
            rd.tear_final = tear == 1 and cut > 0;
            dev = rd.dev();

            try mountKeyed(&t_fs2, dev);
            _ = try t_fs2.writeObj(obj, 0, "AFTER!-STATE", 2);
            const o2 = try t_fs2.allocObject(.file, 2);
            try t_fs2.dirAdd(root_obj, "g", o2, .file, 2);
            _ = try t_fs2.writeObj(o2, 0, "second file", 2);
            t_fs2.sync(2) catch {}; // the "crash" may surface as IoError

            // Power cycle: remount and verify exactly-old-or-new.
            rd.cut_after = null;
            rd.tear_final = false;
            try mountKeyed(&t_fs, dev);
            var buf: [64]u8 = undefined;
            const fref = (try t_fs.dirLookup(root_obj, "f")).?;
            const n = try t_fs.readObj(fref.obj, 0, &buf);
            const is_new = std.mem.eql(u8, buf[0..n], "AFTER!-STATE");
            const is_old = std.mem.eql(u8, buf[0..n], "BEFORE-STATE");
            try testing.expect(is_new or is_old);
            const gref = try t_fs.dirLookup(root_obj, "g");
            if (is_old) {
                try testing.expect(gref == null);
            } else {
                const n2 = try t_fs.readObj(gref.?.obj, 0, &buf);
                try testing.expectEqualStrings("second file", buf[0..n2]);
            }
        }
    }
}

test "crash injection sweep (plaintext)" {
    t_key = null;
    try crashSweep();
}

/// The same sweep across a directory's conversion to hashed and its
/// first split: every cut leaves either the 64-entry linear directory
/// or the converted one with 66 entries — never a torn table.
fn dirSweep() !void {
    var rd: RamDev = undefined;
    var dev = freshDev(&rd);
    try fmtDev(dev);
    try mountKeyed(&t_fs, dev);
    const d = try t_fs.allocObject(.dir, 1);
    try t_fs.dirAdd(root_obj, "d", d, .dir, 1);
    var name: [16]u8 = undefined;
    for (0..64) |i| {
        const n = std.fmt.bufPrint(&name, "n{d}", .{i}) catch unreachable;
        try t_fs.dirAdd(d, n, @intCast(100 + i), .file, 1);
    }
    try t_fs.sync(1);
    @memcpy(&t_snap, &t_storage);

    rd.wlog_len = 0;
    try t_fs.dirAdd(d, "n64", 164, .file, 2);
    try t_fs.dirAdd(d, "n65", 165, .file, 2);
    try t_fs.sync(2);
    const total_writes = rd.wlog_len;

    for (0..2) |tear| {
        var cut: usize = 0;
        while (cut <= total_writes) : (cut += 1) {
            @memcpy(&t_storage, &t_snap);
            rd = .{ .secs = &t_storage };
            rd.cut_after = cut;
            rd.tear_final = tear == 1 and cut > 0;
            dev = rd.dev();
            try mountKeyed(&t_fs2, dev);
            t_fs2.dirAdd(d, "n64", 164, .file, 2) catch {};
            t_fs2.dirAdd(d, "n65", 165, .file, 2) catch {};
            t_fs2.sync(2) catch {};

            rd.cut_after = null;
            rd.tear_final = false;
            try mountKeyed(&t_fs, dev);
            const dn = try t_fs.dnodeOf(d);
            const has64 = (try t_fs.dirLookup(d, "n64")) != null;
            const has65 = (try t_fs.dirLookup(d, "n65")) != null;
            try testing.expect(has64 == has65);
            try testing.expect(Fs.isHashed(&dn) == has64);
            for (0..64) |i| {
                const n = std.fmt.bufPrint(&name, "n{d}", .{i}) catch unreachable;
                try testing.expectEqual(@as(u32, @intCast(100 + i)), (try t_fs.dirLookup(d, n)).?.obj);
            }
        }
    }
}

test "crash injection sweep across a directory conversion (plaintext)" {
    t_key = null;
    try dirSweep();
}

test "crash injection sweep across a directory conversion (encrypted)" {
    t_key = &test_master_key;
    defer t_key = null;
    try dirSweep();
}

test "crash injection sweep (encrypted)" {
    t_key = &test_master_key;
    defer t_key = null;
    try crashSweep();
}

// Model-based randomized workload: mirror ops against a trivial in-memory
// model; verify equality after every commit and after remount. The data
// mix alternates compressible and incompressible content so both stored
// forms churn through the allocator.
fn modelRun() !void {
    var rd: RamDev = undefined;
    const dev = freshDev(&rd);
    try fmtDev(dev);
    try mountKeyed(&t_fs, dev);

    // 96 slots: the root directory outgrows one block and goes hashed
    // under the randomized churn, so both layouts see the model.
    const model_slots = 96;
    const Model = struct {
        used: [model_slots]bool = @splat(false),
        obj: [model_slots]u32 = undefined,
        content: [model_slots][96]u8 = undefined,
        len: [model_slots]usize = @splat(0),
    };
    var model: Model = .{};
    var prng = std.Random.DefaultPrng.init(0x6d6f5353);
    const rand = prng.random();

    var now: u64 = 10;
    for (0..1500) |_| {
        now += 1;
        const slot = rand.uintLessThan(usize, model_slots);
        const op = rand.uintLessThan(u8, 5);
        const name: [2]u8 = .{ 'a' + @as(u8, @intCast(slot / 10)), '0' + @as(u8, @intCast(slot % 10)) };
        switch (op) {
            0 => { // create or overwrite
                if (!model.used[slot]) {
                    const o = try t_fs.allocObject(.file, now);
                    try t_fs.dirAdd(root_obj, &name, o, .file, now);
                    model.used[slot] = true;
                    model.obj[slot] = o;
                    model.len[slot] = 0;
                }
                var data: [64]u8 = undefined;
                if (rand.boolean()) {
                    rand.bytes(&data);
                } else {
                    @memset(&data, @as(u8, @intCast(slot)) + 'A');
                }
                const wl = 1 + rand.uintLessThan(usize, 63);
                _ = try t_fs.writeObj(model.obj[slot], 0, data[0..wl], now);
                if (wl > model.len[slot]) model.len[slot] = wl;
                @memcpy(model.content[slot][0..wl], data[0..wl]);
            },
            1 => { // delete
                if (model.used[slot]) {
                    _ = try t_fs.dirRemove(root_obj, &name, now);
                    try t_fs.freeObject(model.obj[slot], now);
                    model.used[slot] = false;
                }
            },
            2 => { // truncate
                if (model.used[slot] and model.len[slot] > 0) {
                    const nl = rand.uintLessThan(usize, model.len[slot]);
                    try t_fs.truncateObj(model.obj[slot], nl, now);
                    model.len[slot] = nl;
                }
            },
            3 => try t_fs.maybeCommit(now),
            else => try t_fs.sync(now),
        }
    }
    try t_fs.sync(now);

    // Verify against the model, then again after a remount.
    for (0..2) |round| {
        const f = if (round == 0) &t_fs else blk: {
            try mountKeyed(&t_fs2, dev);
            break :blk &t_fs2;
        };
        for (0..model_slots) |slot| {
            const name: [2]u8 = .{ 'a' + @as(u8, @intCast(slot / 10)), '0' + @as(u8, @intCast(slot % 10)) };
            const found = try f.dirLookup(root_obj, &name);
            if (!model.used[slot]) {
                try testing.expect(found == null);
                continue;
            }
            try testing.expect(found != null);
            var buf: [96]u8 = undefined;
            const n = try f.readObj(found.?.obj, 0, &buf);
            try testing.expectEqual(model.len[slot], n);
            try testing.expectEqualSlices(u8, model.content[slot][0..n], buf[0..n]);
        }
    }
    try Audit.run(&t_fs2);
}

test "randomized ops vs model (plaintext)" {
    t_key = null;
    try modelRun();
}

test "randomized ops vs model (encrypted)" {
    t_key = &test_master_key;
    defer t_key = null;
    try modelRun();
}
