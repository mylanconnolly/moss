//! A disk's partition table, read and written as bytes: the GUID
//! partition table (GPT), the one table this system reads or writes.
//! Pure: no I/O, no allocation. The partition service
//! (`user/parts.zig`) reads with it; whatever lays a disk out (the
//! installer) writes with it.
//!
//! A GPT disk holds, in 512-byte sectors:
//!   sector 0          a "protective" table in the old four-slot form,
//!                     one entry covering the disk, so software that
//!                     knows only that form sees a full disk and leaves
//!                     it alone. Written here; never read as a table.
//!   sector 1          the header (checksummed)
//!   sectors 2..33     128 entries of 128 bytes (checksummed)
//!   last 33 sectors   the entries again, then the header again
//!
//! The older table on its own (a disk with no GPT) is not a table to
//! this code: such a disk has no partitions here until it is laid out
//! again. Disks with 4096-byte sectors are not handled; the block
//! protocol's sector is 512 bytes throughout.

const std = @import("std");

pub const sector_size = 512;
/// Entries a table written here has, and the most one read here may.
pub const max_parts = 128;
const entry_size = 128;
pub const entries_sectors = max_parts * entry_size / sector_size; // 32
pub const entries_bytes = max_parts * entry_size;
/// Sectors a table takes at each end of the disk beyond the entries:
/// the protective sector and the header in front, the header behind.
pub const first_usable: u64 = 2 + entries_sectors;

pub const Guid = [16]u8;

/// A GUID's bytes as the disk holds them, from its usual text
/// (8-4-4-4-12 hex digits, either case): the first three groups are
/// stored little-endian, the last two as written. Null for any other
/// shape.
pub fn parseGuid(text: []const u8) ?Guid {
    if (text.len != 36) return null;
    var raw: [16]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < 36) {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (text[i] != '-') return null;
            i += 1;
            continue;
        }
        const hi = std.fmt.charToDigit(text[i], 16) catch return null;
        const lo = std.fmt.charToDigit(text[i + 1], 16) catch return null;
        raw[n] = hi << 4 | lo;
        n += 1;
        i += 2;
    }
    return .{
        raw[3], raw[2], raw[1],  raw[0],  raw[5],  raw[4],  raw[7],  raw[6],
        raw[8], raw[9], raw[10], raw[11], raw[12], raw[13], raw[14], raw[15],
    };
}

/// The usual text of a GUID's bytes, lower case: `parseGuid` backwards.
pub fn guidText(g: Guid) [36]u8 {
    const order = [16]u8{ 3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15 };
    const digits = "0123456789abcdef";
    var out: [36]u8 = undefined;
    var at: usize = 0;
    for (order, 0..) |src, n| {
        if (n == 4 or n == 6 or n == 8 or n == 10) {
            out[at] = '-';
            at += 1;
        }
        out[at] = digits[g[src] >> 4];
        out[at + 1] = digits[g[src] & 0xf];
        at += 2;
    }
    return out;
}

test "a GUID's text and its bytes go both ways" {
    const text = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b";
    const g = parseGuid(text).?;
    try std.testing.expectEqualStrings(text, &guidText(g));
}

pub fn guid(comptime text: *const [36]u8) Guid {
    const g: Guid = comptime parseGuid(text).?;
    return g;
}

/// Is `word` one of the boot arguments' space-separated words?
pub fn hasWord(args: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, args, " \t\r\n");
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

/// The GUID a boot's arguments name as the system's partition
/// (`root=<GUID>` among space-separated words), or null: no such word,
/// or not a GUID after it.
pub fn rootArg(args: []const u8) ?Guid {
    var it = std.mem.tokenizeAny(u8, args, " \t\r\n");
    while (it.next()) |word| {
        if (std.mem.startsWith(u8, word, "root=")) return parseGuid(word[5..]);
    }
    return null;
}

/// The boot partition every firmware reads: FAT, holding what the
/// machine's firmware loads (the Pi's `config.txt` and kernel, an
/// x86_64 machine's boot loader).
pub const type_boot = guid("C12A7328-F81F-11D2-BA4B-00A0C93EC93B");
/// A mossfs volume. This system's own; generated once, 2026-12-02.
pub const type_moss = guid("59737B65-A8FA-4EC0-A6D9-E521D6DAAD3C");

/// What a partition is for, as the partition service reports it.
pub const Kind = enum(u64) { other = 0, boot = 1, moss = 2 };

pub const Part = struct {
    type: Guid,
    /// This partition's own identity, random.
    id: Guid,
    first: u64,
    sectors: u64,
    /// ASCII, zero-padded. (The disk holds 36 UTF-16 units; what is not
    /// ASCII reads as '?'.)
    name: [36]u8 = @splat(0),

    pub fn kind(p: *const Part) Kind {
        if (std.mem.eql(u8, &p.type, &type_boot)) return .boot;
        if (std.mem.eql(u8, &p.type, &type_moss)) return .moss;
        return .other;
    }
};

pub fn named(comptime text: []const u8) [36]u8 {
    var n: [36]u8 = @splat(0);
    @memcpy(n[0..text.len], text);
    return n;
}

pub const Table = [max_parts]?Part;

pub const Header = struct {
    disk: Guid,
    /// Where this header says it is, and where the other one is.
    at: u64,
    other: u64,
    entries_at: u64,
    n_entries: u32,
    entries_crc: u32,
    first_usable: u64,
    last_usable: u64,

    /// Sectors of entries to read at `entries_at`.
    pub fn sectorsToRead(h: *const Header) u64 {
        return (@as(u64, h.n_entries) * entry_size + sector_size - 1) / sector_size;
    }
};

const signature = "EFI PART";
const header_len = 92;

/// The header in `sector`, which was read from sector `lba` of a disk
/// of `disk_sectors`, or null: not a header, a failed checksum, a
/// header that says it lives elsewhere, or a shape this code does not
/// read (entries not 128 bytes, more than 128 of them, entries placed
/// outside the disk).
pub fn readHeader(sector: *const [sector_size]u8, lba: u64, disk_sectors: u64) ?Header {
    if (!std.mem.eql(u8, sector[0..8], signature)) return null;
    const len = std.mem.readInt(u32, sector[12..16], .little);
    if (len < header_len or len > sector_size) return null;
    var copy = sector.*;
    @memset(copy[16..20], 0);
    if (std.hash.Crc32.hash(copy[0..len]) != std.mem.readInt(u32, sector[16..20], .little)) return null;
    const h: Header = .{
        .at = std.mem.readInt(u64, sector[24..32], .little),
        .other = std.mem.readInt(u64, sector[32..40], .little),
        .first_usable = std.mem.readInt(u64, sector[40..48], .little),
        .last_usable = std.mem.readInt(u64, sector[48..56], .little),
        .disk = sector[56..72].*,
        .entries_at = std.mem.readInt(u64, sector[72..80], .little),
        .n_entries = std.mem.readInt(u32, sector[80..84], .little),
        .entries_crc = std.mem.readInt(u32, sector[88..92], .little),
    };
    if (h.at != lba) return null;
    if (std.mem.readInt(u32, sector[84..88], .little) != entry_size) return null;
    if (h.n_entries == 0 or h.n_entries > max_parts) return null;
    if (h.last_usable >= disk_sectors or h.first_usable > h.last_usable) return null;
    const span = h.sectorsToRead();
    if (h.entries_at < 2 or h.entries_at >= disk_sectors or span > disk_sectors - h.entries_at) return null;
    return h;
}

/// The partitions in `bytes`, the entries read from `h.entries_at`
/// (`h.sectorsToRead()` sectors), or null when their checksum fails. A
/// slot is null when it is unused, lies outside what the header calls
/// usable, or overlaps an earlier slot: an unusable entry is dropped,
/// not trusted.
pub fn readEntries(h: *const Header, bytes: []const u8) ?Table {
    const used = @as(usize, h.n_entries) * entry_size;
    if (bytes.len < used) return null;
    if (std.hash.Crc32.hash(bytes[0..used]) != h.entries_crc) return null;
    var t: Table = @splat(null);
    for (0..h.n_entries) |i| {
        const e = bytes[i * entry_size ..][0..entry_size];
        if (std.mem.allEqual(u8, e[0..16], 0)) continue;
        const first = std.mem.readInt(u64, e[32..40], .little);
        const last = std.mem.readInt(u64, e[40..48], .little);
        if (first < h.first_usable or last > h.last_usable or last < first) continue;
        var clash = false;
        for (t[0..i]) |other| {
            const o = other orelse continue;
            if (first < o.first + o.sectors and o.first <= last) clash = true;
        }
        if (clash) continue;
        var p: Part = .{ .type = e[0..16].*, .id = e[16..32].*, .first = first, .sectors = last - first + 1 };
        for (&p.name, 0..) |*c, k| {
            const unit = std.mem.readInt(u16, e[56 + k * 2 ..][0..2], .little);
            c.* = if (unit < 0x80) @intCast(unit) else '?';
        }
        t[i] = p;
    }
    return t;
}

pub const WriteError = error{ TooMany, TooSmall, OutOfRange, Overlap };

/// Everything a table is, ready to be put on the disk by `place`.
pub const Image = struct {
    protective: [sector_size]u8,
    primary: [sector_size]u8,
    backup: [sector_size]u8,
    entries: [entries_bytes]u8,
};

/// Where each piece of an `Image` goes on a disk of `disk_sectors`.
pub const Place = struct {
    pub fn primaryEntries() u64 {
        return 2;
    }
    pub fn backupEntries(disk_sectors: u64) u64 {
        return disk_sectors - 1 - entries_sectors;
    }
    pub fn backupHeader(disk_sectors: u64) u64 {
        return disk_sectors - 1;
    }
    /// The last sector a partition may use.
    pub fn lastUsable(disk_sectors: u64) u64 {
        return disk_sectors - 2 - entries_sectors;
    }
};

/// A table holding `parts` in order for a disk of `disk_sectors` whose
/// identity is `disk` (random, the caller's).
pub fn build(out: *Image, parts: []const Part, disk: Guid, disk_sectors: u64) WriteError!void {
    if (parts.len > max_parts) return error.TooMany;
    if (disk_sectors < 2 * first_usable + 1) return error.TooSmall;
    const last_usable = Place.lastUsable(disk_sectors);
    for (parts, 0..) |p, i| {
        if (p.sectors == 0 or std.mem.allEqual(u8, &p.type, 0)) return error.OutOfRange;
        if (p.first < first_usable or p.first > last_usable or p.sectors > last_usable - p.first + 1) return error.OutOfRange;
        for (parts[0..i]) |o| {
            if (p.first < o.first + o.sectors and o.first < p.first + p.sectors) return error.Overlap;
        }
    }

    @memset(&out.entries, 0);
    for (parts, 0..) |p, i| {
        const e = out.entries[i * entry_size ..][0..entry_size];
        e[0..16].* = p.type;
        e[16..32].* = p.id;
        std.mem.writeInt(u64, e[32..40], p.first, .little);
        std.mem.writeInt(u64, e[40..48], p.first + p.sectors - 1, .little);
        for (p.name, 0..) |c, k| std.mem.writeInt(u16, e[56 + k * 2 ..][0..2], c, .little);
    }
    const entries_crc = std.hash.Crc32.hash(&out.entries);

    header(&out.primary, 1, Place.backupHeader(disk_sectors), Place.primaryEntries(), last_usable, disk, entries_crc);
    header(&out.backup, Place.backupHeader(disk_sectors), 1, Place.backupEntries(disk_sectors), last_usable, disk, entries_crc);

    // One entry of the old form covering the disk (or as much as its
    // 32 bits can say), type 0xee.
    @memset(&out.protective, 0);
    const e = out.protective[446..462];
    e[1..4].* = .{ 0x00, 0x02, 0x00 };
    e[4] = 0xee;
    e[5..8].* = .{ 0xff, 0xff, 0xff };
    std.mem.writeInt(u32, e[8..12], 1, .little);
    std.mem.writeInt(u32, e[12..16], @intCast(@min(disk_sectors - 1, std.math.maxInt(u32))), .little);
    out.protective[510] = 0x55;
    out.protective[511] = 0xaa;
}

fn header(out: *[sector_size]u8, at: u64, other: u64, entries_at: u64, last_usable: u64, disk: Guid, entries_crc: u32) void {
    @memset(out, 0);
    @memcpy(out[0..8], signature);
    std.mem.writeInt(u32, out[8..12], 0x0001_0000, .little); // revision 1.0
    std.mem.writeInt(u32, out[12..16], header_len, .little);
    std.mem.writeInt(u64, out[24..32], at, .little);
    std.mem.writeInt(u64, out[32..40], other, .little);
    std.mem.writeInt(u64, out[40..48], first_usable, .little);
    std.mem.writeInt(u64, out[48..56], last_usable, .little);
    out[56..72].* = disk;
    std.mem.writeInt(u64, out[72..80], entries_at, .little);
    std.mem.writeInt(u32, out[80..84], max_parts, .little);
    std.mem.writeInt(u32, out[84..88], entry_size, .little);
    std.mem.writeInt(u32, out[88..92], entries_crc, .little);
    std.mem.writeInt(u32, out[16..20], std.hash.Crc32.hash(out[0..header_len]), .little);
}

const test_disk: u64 = 65536;
const test_parts = [_]Part{
    .{ .type = type_boot, .id = @splat(0x11), .first = 2048, .sectors = 4096, .name = named("boot") },
    .{ .type = type_moss, .id = @splat(0x22), .first = 8192, .sectors = 8192, .name = named("moss") },
};

test "a GUID's text is stored with its first three groups reversed" {
    const g = guid("C12A7328-F81F-11D2-BA4B-00A0C93EC93B");
    try std.testing.expectEqualSlices(u8, &.{ 0x28, 0x73, 0x2a, 0xc1, 0x1f, 0xf8, 0xd2, 0x11, 0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b }, &g);
}

test "the boot arguments' root word" {
    const want = guid("05050505-0505-0505-0505-050505050505");
    try std.testing.expectEqual(@as(?Guid, want), rootArg("profile=serial interactive root=05050505-0505-0505-0505-050505050505\n"));
    try std.testing.expectEqual(@as(?Guid, type_moss), rootArg("root=59737b65-a8fa-4ec0-a6d9-e521d6daad3c"));
    try std.testing.expect(rootArg("profile=serial interactive") == null);
    try std.testing.expect(rootArg("root=/dev/sda2") == null);
    try std.testing.expect(rootArg("root=59737b65a8fa4ec0a6d9e521d6daad3c0000") == null);
    try std.testing.expect(rootArg("groot=59737b65-a8fa-4ec0-a6d9-e521d6daad3c") == null);
}

test "what is built is read back, from either header" {
    var img: Image = undefined;
    try build(&img, &test_parts, @splat(0x33), test_disk);
    inline for (.{ .{ &img.primary, 1 }, .{ &img.backup, test_disk - 1 } }) |which| {
        const h = readHeader(which[0], which[1], test_disk).?;
        try std.testing.expectEqual(@as(u32, max_parts), h.n_entries);
        try std.testing.expectEqual(@as(u64, entries_sectors), h.sectorsToRead());
        const t = readEntries(&h, &img.entries).?;
        try std.testing.expectEqual(Kind.boot, t[0].?.kind());
        try std.testing.expectEqual(Kind.moss, t[1].?.kind());
        try std.testing.expectEqual(@as(u64, 8192), t[1].?.first);
        try std.testing.expectEqual(@as(u64, 8192), t[1].?.sectors);
        try std.testing.expectEqualStrings("moss", std.mem.sliceTo(&t[1].?.name, 0));
        try std.testing.expect(t[2] == null);
    }
    const p = readHeader(&img.primary, 1, test_disk).?;
    try std.testing.expectEqual(@as(u64, 2), p.entries_at);
    try std.testing.expectEqual(test_disk - 1, p.other);
    try std.testing.expectEqual(test_disk - 34, p.last_usable);
    const b = readHeader(&img.backup, test_disk - 1, test_disk).?;
    try std.testing.expectEqual(test_disk - 33, b.entries_at);
    // The protective sector says "one partition, type 0xee".
    try std.testing.expectEqual(@as(u8, 0xee), img.protective[450]);
}

test "a header that is damaged, misplaced, or on a smaller disk is none" {
    var img: Image = undefined;
    try build(&img, &test_parts, @splat(0x33), test_disk);
    try std.testing.expect(readHeader(&img.primary, 2, test_disk) == null);
    try std.testing.expect(readHeader(&img.primary, 1, 1000) == null);
    var bad = img.primary;
    bad[60] ^= 1;
    try std.testing.expect(readHeader(&bad, 1, test_disk) == null);
    const zero: [sector_size]u8 = @splat(0);
    try std.testing.expect(readHeader(&zero, 1, test_disk) == null);
    // The old table alone is not a table.
    try std.testing.expect(readHeader(&img.protective, 0, test_disk) == null);
}

test "damaged entries are none; an entry outside the usable run or over another is dropped" {
    var img: Image = undefined;
    try build(&img, &test_parts, @splat(0x33), test_disk);
    var h = readHeader(&img.primary, 1, test_disk).?;
    var bad = img.entries;
    bad[40] ^= 1;
    try std.testing.expect(readEntries(&h, &bad) == null);
    // Entries edited by hand, with the checksum made to match: the
    // second moved over the first, a third placed over the header.
    std.mem.writeInt(u64, bad[128 + 32 ..][0..8], 4000, .little);
    bad[2 * 128 ..][0..16].* = type_moss;
    std.mem.writeInt(u64, bad[2 * 128 + 32 ..][0..8], 1, .little);
    std.mem.writeInt(u64, bad[2 * 128 + 40 ..][0..8], 10, .little);
    bad[40] ^= 1;
    h.entries_crc = std.hash.Crc32.hash(&bad);
    const t = readEntries(&h, &bad).?;
    try std.testing.expect(t[0] != null and t[1] == null and t[2] == null);
}

test "build refuses what reading would drop" {
    var img: Image = undefined;
    const p: Part = .{ .type = type_moss, .id = @splat(1), .first = 2048, .sectors = 100 };
    var q = p;
    q.first = 33;
    try std.testing.expectError(error.OutOfRange, build(&img, &.{q}, @splat(0), test_disk));
    q.first = test_disk - 100;
    try std.testing.expectError(error.OutOfRange, build(&img, &.{q}, @splat(0), test_disk));
    q.first = 2100;
    try std.testing.expectError(error.Overlap, build(&img, &.{ p, q }, @splat(0), test_disk));
    try std.testing.expectError(error.TooSmall, build(&img, &.{}, @splat(0), 60));
    // The last usable sector is usable.
    q.first = Place.lastUsable(test_disk);
    q.sectors = 1;
    try build(&img, &.{q}, @splat(0), test_disk);
}
