//! FAT32, and only what installing and updating a system need of it:
//! how much of a volume is in use (so a copy stops there), where a file
//! in the root directory keeps its bytes (so a copy's `cmdline.txt` can
//! be pointed at a new system partition, in place), and replacing the
//! contents of one such file (a new kernel image).
//!
//! A boot partition is FAT because firmware reads it (the Raspberry
//! Pi's bootloader, UEFI); nothing in moss keeps its own files in one.
//! This is not a filesystem driver: no creating or deleting, no long
//! names, no directories below the root, 512-byte sectors only.
//!
//! The reading half is pure: the caller reads sectors and hands bytes
//! in. `replace` does its own sequencing over a `Dev`, because the
//! order of its writes is the point (see there).

const std = @import("std");

pub const sector_size = 512;

pub const Volume = struct {
    sectors_per_cluster: u32,
    reserved: u32,
    fats: u32,
    fat_sectors: u32,
    root_cluster: u32,
    total_sectors: u64,

    /// The first sector of the cluster area.
    pub fn dataStart(v: *const Volume) u64 {
        return @as(u64, v.reserved) + @as(u64, v.fats) * v.fat_sectors;
    }

    /// Clusters are numbered from 2.
    pub fn clusterSector(v: *const Volume, cluster: u32) u64 {
        return v.dataStart() + @as(u64, cluster - 2) * v.sectors_per_cluster;
    }

    /// How many clusters the volume has room for.
    pub fn clusters(v: *const Volume) u64 {
        if (v.total_sectors <= v.dataStart()) return 0;
        return (v.total_sectors - v.dataStart()) / v.sectors_per_cluster;
    }

    /// Which sector of the first table holds `cluster`'s entry, and
    /// where in that sector.
    pub fn fatEntry(v: *const Volume, cluster: u32) struct { sector: u64, offset: usize } {
        return .{ .sector = @as(u64, v.reserved) + cluster / 128, .offset = (cluster % 128) * 4 };
    }
};

/// The volume a boot sector describes, or null when it is not FAT32
/// with 512-byte sectors.
pub fn parse(s: *const [sector_size]u8) ?Volume {
    if (s[510] != 0x55 or s[511] != 0xaa) return null;
    if (std.mem.readInt(u16, s[11..13], .little) != sector_size) return null;
    const spc = s[13];
    if (spc == 0 or spc & (spc - 1) != 0) return null;
    const reserved = std.mem.readInt(u16, s[14..16], .little);
    const fats = s[16];
    // FAT32 says so by having no fixed root directory and no 16-bit
    // table size.
    if (std.mem.readInt(u16, s[17..19], .little) != 0) return null;
    if (std.mem.readInt(u16, s[22..24], .little) != 0) return null;
    const fat_sectors = std.mem.readInt(u32, s[36..40], .little);
    const root = std.mem.readInt(u32, s[44..48], .little);
    var total: u64 = std.mem.readInt(u16, s[19..21], .little);
    if (total == 0) total = std.mem.readInt(u32, s[32..36], .little);
    if (reserved == 0 or fats == 0 or fat_sectors == 0 or root < 2) return null;
    const v: Volume = .{
        .sectors_per_cluster = spc,
        .reserved = reserved,
        .fats = fats,
        .fat_sectors = fat_sectors,
        .root_cluster = root,
        .total_sectors = total,
    };
    if (total <= v.dataStart()) return null;
    return v;
}

/// One table entry: 0 free, 2.. the next cluster of a chain, `end` and
/// above the last.
pub const end: u32 = 0x0fff_fff8;
pub fn entryAt(fat_sector: *const [sector_size]u8, offset: usize) u32 {
    return std.mem.readInt(u32, fat_sector[offset..][0..4], .little) & 0x0fff_ffff;
}

/// Scanning a table for the last cluster in use: fed the table's
/// sectors in order.
pub const Used = struct {
    v: Volume,
    next_cluster: u64 = 0,
    highest: u32 = 1,

    pub fn feed(u: *Used, fat_sector: *const [sector_size]u8) void {
        const limit = u.v.clusters() + 2;
        var i: usize = 0;
        while (i < 128) : (i += 1) {
            const c = u.next_cluster + i;
            if (c >= limit) break;
            if (c >= 2 and entryAt(fat_sector, i * 4) != 0) u.highest = @intCast(c);
        }
        u.next_cluster += 128;
    }

    /// Sectors from the volume's start that hold everything in use:
    /// the reserved area, the tables, and clusters up to the last used.
    pub fn sectors(u: *const Used) u64 {
        const top = u.v.dataStart() + @as(u64, u.highest - 1) * u.v.sectors_per_cluster;
        return @min(top, u.v.total_sectors);
    }
};

pub const File = struct { cluster: u32, size: u32 };

/// The 8.3 name as a directory entry holds it: "cmdline.txt" ->
/// "CMDLINE TXT".
pub fn shortName(comptime name: []const u8) [11]u8 {
    var out: [11]u8 = @splat(' ');
    var at: usize = 0;
    for (name) |c| {
        if (c == '.') {
            at = 8;
            continue;
        }
        out[at] = std.ascii.toUpper(c);
        at += 1;
    }
    return out;
}

pub const Search = union(enum) { found: File, more, absent };

/// Look for `name` in one sector of a directory. `more` = not in this
/// sector, keep reading; `absent` = the directory ends here.
pub fn findInSector(dir_sector: *const [sector_size]u8, name: *const [11]u8) Search {
    var i: usize = 0;
    while (i < sector_size) : (i += 32) {
        const e = dir_sector[i..][0..32];
        if (e[0] == 0) return .absent;
        if (e[0] == 0xe5) continue;
        // A long-name piece, a volume label, a directory.
        if (e[11] & 0x0f == 0x0f or e[11] & 0x18 != 0) continue;
        if (!std.mem.eql(u8, e[0..11], name)) continue;
        const hi: u32 = std.mem.readInt(u16, e[20..22], .little);
        const lo: u32 = std.mem.readInt(u16, e[26..28], .little);
        return .{ .found = .{ .cluster = (hi << 16) | lo, .size = std.mem.readInt(u32, e[28..32], .little) } };
    }
    return .more;
}

/// A FAT32 volume for tests and drills: `files` in the root directory,
/// each given the clusters after the one before, with `gap` unused
/// clusters before the last so a copy has something to leave out. One
/// sector per cluster, one table. `out` is the whole volume, zeroed
/// here.
pub const TestFile = struct { name: [11]u8, bytes: []const u8 };
pub fn buildTest(out: []u8, files: []const TestFile, gap: u32) void {
    buildTestWith(out, files, gap, 1, 1);
}

/// The same with `spc` sectors per cluster and `nfats` tables.
pub fn buildTestWith(out: []u8, files: []const TestFile, gap: u32, spc: u32, nfats: u32) void {
    @memset(out, 0);
    const total: u32 = @intCast(out.len / sector_size);
    const reserved: u32 = 32;
    const fat_sectors: u32 = (total / spc / 128) + 1;
    const s = out[0..sector_size];
    s[0] = 0xeb;
    s[1] = 0x58;
    s[2] = 0x90;
    @memcpy(s[3..11], "MOSSTEST");
    std.mem.writeInt(u16, s[11..13], sector_size, .little);
    s[13] = @intCast(spc);
    std.mem.writeInt(u16, s[14..16], @intCast(reserved), .little);
    s[16] = @intCast(nfats);
    s[21] = 0xf8;
    std.mem.writeInt(u32, s[32..36], total, .little);
    std.mem.writeInt(u32, s[36..40], fat_sectors, .little);
    std.mem.writeInt(u32, s[44..48], 2, .little);
    s[510] = 0x55;
    s[511] = 0xaa;

    const fat = out[reserved * sector_size ..][0 .. fat_sectors * sector_size];
    const data = reserved + nfats * fat_sectors;
    const cluster_bytes = spc * sector_size;
    const setFat = struct {
        fn f(t: []u8, c: u32, v: u32) void {
            std.mem.writeInt(u32, t[c * 4 ..][0..4], v, .little);
        }
    }.f;
    setFat(fat, 0, 0x0fff_fff8);
    setFat(fat, 1, 0x0fff_ffff);
    setFat(fat, 2, 0x0fff_ffff); // the root directory, one cluster
    const root = out[data * sector_size ..][0..sector_size];
    var next: u32 = 3;
    for (files, 0..) |f, i| {
        if (i + 1 == files.len) next += gap;
        const n: u32 = @intCast(@max(1, (f.bytes.len + cluster_bytes - 1) / cluster_bytes));
        const e = root[i * 32 ..][0..32];
        @memcpy(e[0..11], &f.name);
        e[11] = 0x20;
        std.mem.writeInt(u16, e[20..22], @intCast(next >> 16), .little);
        std.mem.writeInt(u16, e[26..28], @truncate(next), .little);
        std.mem.writeInt(u32, e[28..32], @intCast(f.bytes.len), .little);
        @memcpy(out[(data + (next - 2) * spc) * sector_size ..][0..f.bytes.len], f.bytes);
        for (0..n) |k| {
            const c = next + @as(u32, @intCast(k));
            setFat(fat, c, if (k + 1 == n) 0x0fff_ffff else c + 1);
        }
        next += n;
    }
    // Every table the same.
    for (1..nfats) |k| @memcpy(out[(reserved + k * fat_sectors) * sector_size ..][0 .. fat_sectors * sector_size], fat);
}

// ------------------------------------------------------------ replace

/// The sectors of one volume, as `replace` reaches them.
pub const Dev = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, sector: u64, buf: *[sector_size]u8) bool,
    writeFn: *const fn (ctx: *anyopaque, sector: u64, buf: *const [sector_size]u8) bool,
    /// Everything written so far is on the medium (not in a driver's
    /// or a drive's cache) when this returns true. Null: the device
    /// keeps nothing back.
    syncFn: ?*const fn (ctx: *anyopaque) bool = null,

    fn read(d: Dev, sector: u64, buf: *[sector_size]u8) Error!void {
        if (!d.readFn(d.ctx, sector, buf)) return Error.Io;
    }
    fn write(d: Dev, sector: u64, buf: *const [sector_size]u8) Error!void {
        if (!d.writeFn(d.ctx, sector, buf)) return Error.Io;
    }
    fn sync(d: Dev) Error!void {
        if (d.syncFn) |f| if (!f(d.ctx)) return Error.Io;
    }
};

/// Where the new contents come from: fill `buf` with the bytes at
/// `offset` (the last sector's tail is the caller's to leave zero).
pub const Source = struct {
    ctx: *anyopaque,
    fillFn: *const fn (ctx: *anyopaque, offset: u64, buf: *[sector_size]u8) bool,
};

pub const Error = error{ Io, NotFat, NoSuchFile, NoSpace, TooBig, Damaged };

pub const Where = struct { file: File, dir_sector: u64, dir_offset: usize };

/// `name` in the root directory: the file, and where its entry is.
pub fn locate(dev: Dev, v: *const Volume, name: *const [11]u8) Error!Where {
    var buf: [sector_size]u8 = undefined;
    var cluster = v.root_cluster;
    var hops: u32 = 0;
    while (hops < 4096) : (hops += 1) {
        for (0..v.sectors_per_cluster) |i| {
            const at = v.clusterSector(cluster) + i;
            try dev.read(at, &buf);
            var o: usize = 0;
            while (o < sector_size) : (o += 32) {
                const e = buf[o..][0..32];
                if (e[0] == 0) return Error.NoSuchFile;
                if (e[0] == 0xe5 or e[11] & 0x0f == 0x0f or e[11] & 0x18 != 0) continue;
                if (!std.mem.eql(u8, e[0..11], name)) continue;
                const hi: u32 = std.mem.readInt(u16, e[20..22], .little);
                const lo: u32 = std.mem.readInt(u16, e[26..28], .little);
                return .{ .file = .{ .cluster = (hi << 16) | lo, .size = std.mem.readInt(u32, e[28..32], .little) }, .dir_sector = at, .dir_offset = o };
            }
        }
        cluster = try nextCluster(dev, v, cluster);
        if (cluster < 2 or cluster >= end) return Error.NoSuchFile;
    }
    return Error.Damaged;
}

/// The cluster after `cluster` in its chain (`end` and above: none).
pub fn nextCluster(dev: Dev, v: *const Volume, cluster: u32) Error!u32 {
    var buf: [sector_size]u8 = undefined;
    const e = v.fatEntry(cluster);
    try dev.read(e.sector, &buf);
    return entryAt(&buf, e.offset);
}

/// Replace the contents of the root-directory file `name` with `size`
/// bytes from `src`. `scratch` holds the new file's cluster numbers
/// (one per cluster of the new size).
///
/// The order is what makes this safe to interrupt. Firmware finds a
/// file through its directory entry, and nothing else:
///   1. the new bytes go into clusters that are free, so nothing the
///      old file uses is touched;
///   2. those clusters are chained in the tables (every copy). They
///      now belong to no file;
///   3. ONE sector is written: the directory entry, its first cluster
///      and size changed together. Before it the file is the old one,
///      whole; after it, the new one, whole;
///   4. the old chain is freed.
/// Stopped anywhere, the file is one or the other. What a stop can
/// leave is clusters marked used that no file owns (after 2, or part
/// way through 4): space, not damage, and a checker reclaims it.
pub fn replace(dev: Dev, name: *const [11]u8, size: u32, src: Source, scratch: []u32) Error!void {
    var buf: [sector_size]u8 = undefined;
    try dev.read(0, &buf);
    const v = parse(&buf) orelse return Error.NotFat;
    const where = try locate(dev, &v, name);

    const cluster_bytes: u64 = @as(u64, v.sectors_per_cluster) * sector_size;
    const need: usize = @intCast((@as(u64, size) + cluster_bytes - 1) / cluster_bytes);
    if (need > scratch.len) return Error.TooBig;
    const chain = scratch[0..need];

    // The free clusters, lowest first.
    const limit = v.clusters() + 2;
    var found: usize = 0;
    var s: u64 = 0;
    scan: while (s < v.fat_sectors and found < need) : (s += 1) {
        try dev.read(v.reserved + s, &buf);
        for (0..128) |i| {
            const c = s * 128 + i;
            if (c < 2) continue;
            if (c >= limit) break :scan;
            if (entryAt(&buf, i * 4) == 0) {
                chain[found] = @intCast(c);
                found += 1;
                if (found == need) break :scan;
            }
        }
    }
    if (found < need) return Error.NoSpace;

    // 1. The bytes.
    var offset: u64 = 0;
    for (chain) |c| {
        for (0..v.sectors_per_cluster) |i| {
            @memset(&buf, 0);
            if (offset < size and !src.fillFn(src.ctx, offset, &buf)) return Error.Io;
            try dev.write(v.clusterSector(c) + i, &buf);
            offset += sector_size;
        }
    }

    // The free-cluster count in the information sector is a hint that
    // is about to be wrong; "unknown" is always right.
    const info = std.mem.readInt(u16, blk: {
        try dev.read(0, &buf);
        break :blk buf[48..50];
    }, .little);
    if (info != 0 and info != 0xffff and info < v.reserved) {
        try dev.read(info, &buf);
        if (std.mem.readInt(u32, buf[0..4], .little) == 0x41615252) {
            std.mem.writeInt(u32, buf[488..492], 0xffff_ffff, .little);
            std.mem.writeInt(u32, buf[492..496], 0xffff_ffff, .little);
            try dev.write(info, &buf);
        }
    }

    // 2. The chain, a table sector at a time.
    var i: usize = 0;
    while (i < chain.len) {
        const sector = chain[i] / 128;
        try dev.read(v.reserved + sector, &buf);
        while (i < chain.len and chain[i] / 128 == sector) : (i += 1) {
            const link: u32 = if (i + 1 == chain.len) 0x0fff_ffff else chain[i + 1];
            setEntry(&buf, (chain[i] % 128) * 4, link);
        }
        for (0..v.fats) |k| try dev.write(v.reserved + k * v.fat_sectors + sector, &buf);
    }

    // 3. The switch: with everything it points at on the medium first,
    // and itself there before anything it replaced is let go.
    try dev.sync();
    try dev.read(where.dir_sector, &buf);
    const e = buf[where.dir_offset..][0..32];
    const first: u32 = if (need == 0) 0 else chain[0];
    std.mem.writeInt(u16, e[20..22], @intCast(first >> 16), .little);
    std.mem.writeInt(u16, e[26..28], @truncate(first), .little);
    std.mem.writeInt(u32, e[28..32], size, .little);
    try dev.write(where.dir_sector, &buf);
    try dev.sync();

    // 4. The old chain, freed from its head.
    var c = where.file.cluster;
    var hops: u64 = 0;
    while (c >= 2 and c < end and c < limit) {
        const sector = c / 128;
        try dev.read(v.reserved + sector, &buf);
        while (c >= 2 and c < end and c < limit and c / 128 == sector) {
            const after = entryAt(&buf, (c % 128) * 4);
            setEntry(&buf, (c % 128) * 4, 0);
            c = after;
            hops += 1;
            if (hops > limit) return Error.Damaged;
        }
        for (0..v.fats) |k| try dev.write(v.reserved + k * v.fat_sectors + sector, &buf);
    }
    try dev.sync();
}

/// A table entry's 28 bits; the top four are kept, as the format asks.
fn setEntry(fat_sector: *[sector_size]u8, offset: usize, value: u32) void {
    const old = std.mem.readInt(u32, fat_sector[offset..][0..4], .little);
    std.mem.writeInt(u32, fat_sector[offset..][0..4], (old & 0xf000_0000) | (value & 0x0fff_ffff), .little);
}

/// A volume in memory, for tests: every sector write counted, and
/// refused once `budget` of them have been made (a cut).
pub const MemDev = struct {
    bytes: []u8,
    budget: usize = std.math.maxInt(usize),
    writes: usize = 0,

    pub fn dev(m: *MemDev) Dev {
        return .{ .ctx = m, .readFn = rd, .writeFn = wr };
    }
    fn rd(ctx: *anyopaque, sector: u64, buf: *[sector_size]u8) bool {
        const m: *MemDev = @ptrCast(@alignCast(ctx));
        if ((sector + 1) * sector_size > m.bytes.len) return false;
        @memcpy(buf, m.bytes[sector * sector_size ..][0..sector_size]);
        return true;
    }
    fn wr(ctx: *anyopaque, sector: u64, buf: *const [sector_size]u8) bool {
        const m: *MemDev = @ptrCast(@alignCast(ctx));
        if ((sector + 1) * sector_size > m.bytes.len) return false;
        if (m.writes == m.budget) return false;
        m.writes += 1;
        @memcpy(m.bytes[sector * sector_size ..][0..sector_size], buf);
        return true;
    }
};

/// A file's bytes read through its chain (tests, and checking a write).
pub fn readAll(dev: Dev, v: *const Volume, f: File, out: []u8) Error!void {
    if (out.len < f.size) return Error.TooBig;
    var buf: [sector_size]u8 = undefined;
    var c = f.cluster;
    var at: usize = 0;
    while (at < f.size) {
        if (c < 2 or c >= end) return Error.Damaged;
        for (0..v.sectors_per_cluster) |i| {
            if (at >= f.size) break;
            try dev.read(v.clusterSector(c) + i, &buf);
            const n = @min(sector_size, f.size - at);
            @memcpy(out[at..][0..n], buf[0..n]);
            at += n;
        }
        c = try nextCluster(dev, v, c);
    }
}

const SliceSource = struct {
    bytes: []const u8,
    fn source(s: *SliceSource) Source {
        return .{ .ctx = s, .fillFn = fill };
    }
    fn fill(ctx: *anyopaque, offset: u64, buf: *[sector_size]u8) bool {
        const s: *SliceSource = @ptrCast(@alignCast(ctx));
        const n = @min(sector_size, s.bytes.len - offset);
        @memcpy(buf[0..n], s.bytes[offset..][0..n]);
        return true;
    }
};

fn testVolume(img: []u8, old: []const u8, spc: u32, nfats: u32) void {
    buildTestWith(img, &.{
        .{ .name = shortName("cmdline.txt"), .bytes = "root=x\n" },
        .{ .name = shortName("kernel8.img"), .bytes = old },
        .{ .name = shortName("other.bin"), .bytes = "left alone" },
    }, 5, spc, nfats);
}

fn fileIs(m: *MemDev, comptime name: []const u8, want: []const u8) !bool {
    var s0: [sector_size]u8 = undefined;
    @memcpy(&s0, m.bytes[0..sector_size]);
    const v = parse(&s0).?;
    const w = try locate(m.dev(), &v, &shortName(name));
    if (w.file.size != want.len) return false;
    const got = try std.testing.allocator.alloc(u8, want.len);
    defer std.testing.allocator.free(got);
    try readAll(m.dev(), &v, w.file, got);
    return std.mem.eql(u8, got, want);
}

test "replace: the new contents, the neighbours untouched, the old clusters free again" {
    for ([_][2]u32{ .{ 1, 1 }, .{ 8, 2 } }) |shape| {
        const img = try std.testing.allocator.alloc(u8, 4096 * sector_size);
        defer std.testing.allocator.free(img);
        var old: [9000]u8 = undefined;
        for (&old, 0..) |*b, i| b.* = @truncate(i * 7);
        var new: [20000]u8 = undefined;
        for (&new, 0..) |*b, i| b.* = @truncate(i * 13 + 5);
        testVolume(img, &old, shape[0], shape[1]);
        var m: MemDev = .{ .bytes = img };
        var scratch: [64]u32 = undefined;
        var src: SliceSource = .{ .bytes = &new };

        const used_before = countUsed(img);
        try replace(m.dev(), &shortName("kernel8.img"), new.len, src.source(), &scratch);
        try std.testing.expect(try fileIs(&m, "kernel8.img", &new));
        try std.testing.expect(try fileIs(&m, "other.bin", "left alone"));
        try std.testing.expect(try fileIs(&m, "cmdline.txt", "root=x\n"));
        // Back to the old size: exactly the clusters it started with.
        src = .{ .bytes = &old };
        try replace(m.dev(), &shortName("kernel8.img"), old.len, src.source(), &scratch);
        try std.testing.expect(try fileIs(&m, "kernel8.img", &old));
        try std.testing.expectEqual(used_before, countUsed(img));
        // Every table says the same.
        const v = parse(img[0..sector_size]).?;
        for (1..v.fats) |k| try std.testing.expectEqualSlices(
            u8,
            img[v.reserved * sector_size ..][0 .. v.fat_sectors * sector_size],
            img[(v.reserved + k * v.fat_sectors) * sector_size ..][0 .. v.fat_sectors * sector_size],
        );
    }
}

fn countUsed(img: []const u8) usize {
    const v = parse(img[0..sector_size]).?;
    var n: usize = 0;
    for (2..v.clusters() + 2) |c| {
        const e = v.fatEntry(@intCast(c));
        if (entryAt(img[e.sector * sector_size ..][0..sector_size], e.offset) != 0) n += 1;
    }
    return n;
}

test "replace: stopped after any number of writes, the file is the old one or the new one, whole" {
    const img = try std.testing.allocator.alloc(u8, 2048 * sector_size);
    defer std.testing.allocator.free(img);
    var old: [5000]u8 = undefined;
    for (&old, 0..) |*b, i| b.* = @truncate(i * 3 + 1);
    var new: [7000]u8 = undefined;
    for (&new, 0..) |*b, i| b.* = @truncate(i * 11 + 2);
    var scratch: [64]u32 = undefined;

    // How many writes a whole replacement makes.
    testVolume(img, &old, 4, 2);
    var whole: MemDev = .{ .bytes = img };
    var src: SliceSource = .{ .bytes = &new };
    try replace(whole.dev(), &shortName("kernel8.img"), new.len, src.source(), &scratch);

    var saw_old = false;
    var saw_new = false;
    for (0..whole.writes) |budget| {
        testVolume(img, &old, 4, 2);
        var m: MemDev = .{ .bytes = img, .budget = budget };
        try std.testing.expectError(Error.Io, replace(m.dev(), &shortName("kernel8.img"), new.len, src.source(), &scratch));
        m.budget = std.math.maxInt(usize);
        const is_old = try fileIs(&m, "kernel8.img", &old);
        const is_new = try fileIs(&m, "kernel8.img", &new);
        try std.testing.expect(is_old or is_new);
        // Once new, never old again as the cut moves later.
        if (is_new) saw_new = true else try std.testing.expect(!saw_new);
        if (is_old) saw_old = true;
        try std.testing.expect(try fileIs(&m, "other.bin", "left alone"));
        // And the replacement can be made again on what the cut left.
        try replace(m.dev(), &shortName("kernel8.img"), new.len, src.source(), &scratch);
        try std.testing.expect(try fileIs(&m, "kernel8.img", &new));
    }
    try std.testing.expect(saw_old and saw_new);
}

test "replace: refused when the volume has no room, with nothing changed" {
    const img = try std.testing.allocator.alloc(u8, 300 * sector_size);
    defer std.testing.allocator.free(img);
    testVolume(img, "small", 1, 1);
    const before = try std.testing.allocator.dupe(u8, img);
    defer std.testing.allocator.free(before);
    var m: MemDev = .{ .bytes = img };
    const big = try std.testing.allocator.alloc(u8, 400 * sector_size);
    defer std.testing.allocator.free(big);
    @memset(big, 1);
    var src: SliceSource = .{ .bytes = big };
    var scratch: [512]u32 = undefined;
    try std.testing.expectError(Error.NoSpace, replace(m.dev(), &shortName("kernel8.img"), @intCast(big.len), src.source(), &scratch));
    try std.testing.expectEqualSlices(u8, before, img);
    try std.testing.expectError(Error.NoSuchFile, replace(m.dev(), &shortName("absent.img"), 5, src.source(), &scratch));
}

test "a built volume parses, and its files are where the directory says" {
    var img: [1024 * sector_size]u8 = undefined;
    const big: [1300]u8 = @splat(0x5a);
    buildTest(&img, &.{
        .{ .name = shortName("cmdline.txt"), .bytes = "profile=fs root=00000000-0000-0000-0000-000000000000\n" },
        .{ .name = shortName("kernel8.img"), .bytes = &big },
    }, 40);
    const v = parse(img[0..sector_size]).?;
    try std.testing.expectEqual(@as(u32, 1), v.sectors_per_cluster);
    try std.testing.expectEqual(@as(u64, 1024), v.total_sectors);

    const root = img[v.clusterSector(v.root_cluster) * sector_size ..][0..sector_size];
    const cmd = findInSector(root, &shortName("cmdline.txt")).found;
    try std.testing.expectEqual(@as(u32, 3), cmd.cluster);
    try std.testing.expect(std.mem.startsWith(u8, img[v.clusterSector(cmd.cluster) * sector_size ..], "profile=fs root="));
    const k = findInSector(root, &shortName("kernel8.img")).found;
    try std.testing.expectEqual(@as(u32, 44), k.cluster);
    try std.testing.expectEqual(@as(u32, 1300), k.size);
    try std.testing.expect(findInSector(root, &shortName("absent.txt")) == .absent);

    // In use: up to the big file's third cluster (46), and no further.
    var used: Used = .{ .v = v };
    for (0..v.fat_sectors) |i| used.feed(img[(v.reserved + i) * sector_size ..][0..sector_size]);
    try std.testing.expectEqual(@as(u32, 46), used.highest);
    try std.testing.expectEqual(v.clusterSector(47), used.sectors());
    for (img[used.sectors() * sector_size ..]) |b| try std.testing.expectEqual(@as(u8, 0), b);

    // The chain of the big file.
    const e = v.fatEntry(44);
    try std.testing.expectEqual(@as(u32, 45), entryAt(img[e.sector * sector_size ..][0..sector_size], e.offset));
}

test "what is not FAT32 is refused" {
    var s: [sector_size]u8 = @splat(0);
    try std.testing.expect(parse(&s) == null);
    var img: [256 * sector_size]u8 = undefined;
    buildTest(&img, &.{}, 0);
    try std.testing.expect(parse(img[0..sector_size]) != null);
    img[22] = 9; // a 16-bit table size: FAT16
    try std.testing.expect(parse(img[0..sector_size]) == null);
}

test "a directory entry that is a long-name piece is passed over" {
    var d: [sector_size]u8 = @splat(0);
    @memcpy(d[0..11], "Acmdline.tx"); // any bytes
    d[11] = 0x0f;
    @memcpy(d[32..43], &shortName("cmdline.txt"));
    d[32 + 11] = 0x20;
    d[32 + 26] = 9;
    d[32 + 28] = 69;
    const f = findInSector(&d, &shortName("cmdline.txt")).found;
    try std.testing.expectEqual(@as(u32, 9), f.cluster);
    try std.testing.expectEqual(@as(u32, 69), f.size);
}
