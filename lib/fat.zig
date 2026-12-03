//! FAT32, read only, and only what the installer needs of it: how much
//! of a volume is in use (so a copy stops there), and where a file in
//! the root directory keeps its bytes (so the copy's `cmdline.txt` can
//! be pointed at the new system partition, in place).
//!
//! A boot partition is FAT because firmware reads it (the Raspberry
//! Pi's bootloader, UEFI); nothing in moss reads files from one. This
//! is not a filesystem driver: no writes, no long names, no directories
//! below the root, 512-byte sectors only.
//!
//! Pure: the caller reads sectors and hands bytes in.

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
    @memset(out, 0);
    const total: u32 = @intCast(out.len / sector_size);
    const reserved: u32 = 32;
    const fat_sectors: u32 = (total / 128) + 1;
    const s = out[0..sector_size];
    s[0] = 0xeb;
    s[1] = 0x58;
    s[2] = 0x90;
    @memcpy(s[3..11], "MOSSTEST");
    std.mem.writeInt(u16, s[11..13], sector_size, .little);
    s[13] = 1;
    std.mem.writeInt(u16, s[14..16], @intCast(reserved), .little);
    s[16] = 1;
    s[21] = 0xf8;
    std.mem.writeInt(u32, s[32..36], total, .little);
    std.mem.writeInt(u32, s[36..40], fat_sectors, .little);
    std.mem.writeInt(u32, s[44..48], 2, .little);
    s[510] = 0x55;
    s[511] = 0xaa;

    const fat = out[reserved * sector_size ..][0 .. fat_sectors * sector_size];
    const data = reserved + fat_sectors;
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
        const n: u32 = @intCast(@max(1, (f.bytes.len + sector_size - 1) / sector_size));
        const e = root[i * 32 ..][0..32];
        @memcpy(e[0..11], &f.name);
        e[11] = 0x20;
        std.mem.writeInt(u16, e[20..22], @intCast(next >> 16), .little);
        std.mem.writeInt(u16, e[26..28], @truncate(next), .little);
        std.mem.writeInt(u32, e[28..32], @intCast(f.bytes.len), .little);
        @memcpy(out[(data + next - 2) * sector_size ..][0..f.bytes.len], f.bytes);
        for (0..n) |k| {
            const c = next + @as(u32, @intCast(k));
            setFat(fat, c, if (k + 1 == n) 0x0fff_ffff else c + 1);
        }
        next += n;
    }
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
