//! A disk's partition table, read and written as bytes: the classic
//! MBR (four slots in the disk's first sector), which is what the
//! Raspberry Pi's bootloader reads a card by. Pure: no I/O, no
//! allocation. The partition service (`user/parts.zig`) reads with it;
//! whatever lays a disk out (the installer) writes with it.
//!
//! Not here yet: GPT, which a disk over 2 TiB and x86_64's firmware
//! want. A GPT disk's protective MBR is recognised and reported as no
//! table this code can use, never as one partition spanning the disk.

const std = @import("std");

pub const sector_size = 512;
pub const slots = 4;

/// The type bytes this system cares about.
pub const kind_fat32: u8 = 0x0c;
/// moss's own: 0x7f, the value the table's keepers left for systems
/// under development.
pub const kind_moss: u8 = 0x7f;
const kind_gpt_protective: u8 = 0xee;

pub const Part = struct {
    kind: u8,
    first: u64,
    sectors: u64,
};

pub const Table = [slots]?Part;

/// The table in a disk's first sector, or null when there is none this
/// code can use (no signature, or a GPT's protective table). A slot is
/// null when it is empty, runs past the disk, covers the table's own
/// sector, or overlaps an earlier slot — an unusable entry is dropped,
/// not trusted.
pub fn read(sector: *const [sector_size]u8, disk_sectors: u64) ?Table {
    if (sector[510] != 0x55 or sector[511] != 0xaa) return null;
    var t: Table = @splat(null);
    for (0..slots) |i| {
        const e = sector[446 + i * 16 ..][0..16];
        const kind = e[4];
        if (kind == kind_gpt_protective) return null;
        const first: u64 = std.mem.readInt(u32, e[8..12], .little);
        const count: u64 = std.mem.readInt(u32, e[12..16], .little);
        if (kind == 0 or count == 0 or first == 0) continue;
        if (first >= disk_sectors or count > disk_sectors - first) continue;
        var clash = false;
        for (t[0..i]) |other| {
            const o = other orelse continue;
            if (first < o.first + o.sectors and o.first < first + count) clash = true;
        }
        if (clash) continue;
        t[i] = .{ .kind = kind, .first = first, .sectors = count };
    }
    return t;
}

pub const WriteError = error{ TooMany, OutOfRange, Overlap };

/// A first sector holding `parts` in order, the rest of it zero. The
/// cylinder/head fields are written as "use the sector numbers", which
/// is all any reader of this century looks at.
pub fn write(out: *[sector_size]u8, parts: []const Part, disk_sectors: u64) WriteError!void {
    if (parts.len > slots) return error.TooMany;
    for (parts, 0..) |p, i| {
        if (p.kind == 0 or p.first == 0 or p.sectors == 0) return error.OutOfRange;
        if (p.first > std.math.maxInt(u32) or p.sectors > std.math.maxInt(u32)) return error.OutOfRange;
        if (p.first >= disk_sectors or p.sectors > disk_sectors - p.first) return error.OutOfRange;
        for (parts[0..i]) |o| {
            if (p.first < o.first + o.sectors and o.first < p.first + p.sectors) return error.Overlap;
        }
    }
    @memset(out, 0);
    for (parts, 0..) |p, i| {
        const e = out[446 + i * 16 ..][0..16];
        e[1..4].* = .{ 0xfe, 0xff, 0xff };
        e[4] = p.kind;
        e[5..8].* = .{ 0xfe, 0xff, 0xff };
        std.mem.writeInt(u32, e[8..12], @intCast(p.first), .little);
        std.mem.writeInt(u32, e[12..16], @intCast(p.sectors), .little);
    }
    out[510] = 0x55;
    out[511] = 0xaa;
}

test "what is written is read back" {
    var s: [sector_size]u8 = undefined;
    const parts = [_]Part{
        .{ .kind = kind_fat32, .first = 2048, .sectors = 1048576 },
        .{ .kind = kind_moss, .first = 1050624, .sectors = 4096 },
    };
    try write(&s, &parts, 2_000_000);
    const t = read(&s, 2_000_000).?;
    try std.testing.expectEqual(parts[0], t[0].?);
    try std.testing.expectEqual(parts[1], t[1].?);
    try std.testing.expect(t[2] == null and t[3] == null);
}

test "no signature and a GPT's protective table are no table" {
    var s: [sector_size]u8 = @splat(0);
    try std.testing.expect(read(&s, 1000) == null);
    try write(&s, &.{.{ .kind = kind_gpt_protective, .first = 1, .sectors = 999 }}, 1000);
    try std.testing.expect(read(&s, 1000) == null);
}

test "an entry past the disk, over sector 0, or over another is dropped" {
    var s: [sector_size]u8 = undefined;
    try write(&s, &.{
        .{ .kind = kind_moss, .first = 100, .sectors = 100 },
        .{ .kind = kind_moss, .first = 300, .sectors = 100 },
    }, 1000);
    // The same bytes on a smaller disk: the second runs past its end.
    const small = read(&s, 350).?;
    try std.testing.expect(small[0] != null and small[1] == null);
    // Made to overlap the first by hand.
    std.mem.writeInt(u32, s[446 + 16 + 8 ..][0..4], 150, .little);
    const over = read(&s, 1000).?;
    try std.testing.expect(over[0] != null and over[1] == null);
    // And to start at the table's own sector.
    std.mem.writeInt(u32, s[446 + 8 ..][0..4], 0, .little);
    try std.testing.expect(read(&s, 1000).?[0] == null);
}

test "write refuses what read would drop" {
    var s: [sector_size]u8 = undefined;
    try std.testing.expectError(error.OutOfRange, write(&s, &.{.{ .kind = kind_moss, .first = 900, .sectors = 200 }}, 1000));
    try std.testing.expectError(error.OutOfRange, write(&s, &.{.{ .kind = kind_moss, .first = 0, .sectors = 10 }}, 1000));
    try std.testing.expectError(error.Overlap, write(&s, &.{
        .{ .kind = kind_moss, .first = 10, .sectors = 10 },
        .{ .kind = kind_moss, .first = 15, .sectors = 10 },
    }, 1000));
    const five: [5]Part = @splat(.{ .kind = kind_moss, .first = 1, .sectors = 1 });
    try std.testing.expectError(error.TooMany, write(&s, &five, 1000));
}
