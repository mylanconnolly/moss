//! A system update's manifest: the one small file that says what an
//! update is. Everything else an update brings is checked against it
//! (each file's size and SHA-256), so whoever can vouch for the
//! manifest vouches for the update, and a signature over the manifest
//! (not yet made) is all that authenticating an update needs.
//!
//! The text is mshl data, like every other file of settings:
//!
//!     {
//!       format:  1
//!       board:   "rpi5"
//!       version: "2026.12.03-b3cbc18"
//!       build:   1796314067
//!       changes: ["DHCP: ask once a second", "..."]
//!       files:   [{ name: "kernel8.img", size: 43342912, sha256: "9f3c..." }]
//!     }
//!
//! `build` is a number that only grows (the build's time in seconds):
//! the order of two builds, for a check against going backwards.
//! `changes` is for people and is not read here.
//!
//! Pure: the caller hands the bytes in.

const std = @import("std");
const mshl = @import("mshl.zig");

pub const format: u64 = 1;
pub const manifest_name = "manifest.msh";
pub const max_manifest = 16 << 10;
pub const max_files = 4;

pub const FileEntry = struct {
    name: []const u8,
    size: u64,
    sha256: [32]u8,
};

pub const Manifest = struct {
    board: []const u8,
    version: []const u8,
    build: u64,
    files: [max_files]FileEntry = undefined,
    nfiles: usize = 0,

    pub fn file(m: *const Manifest, name: []const u8) ?FileEntry {
        for (m.files[0..m.nfiles]) |f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }
};

pub const Refusal = enum { not_data, not_a_manifest, format, board, version, build, files, too_many_files, file_name, file_size, file_digest };

pub const Parsed = union(enum) { ok: Manifest, no: Refusal };

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}
var host_ctx: u8 = 0;

/// The manifest in `text`. Its strings live in `scratch`, which the
/// caller keeps for as long as it uses the result.
pub fn parse(text: []const u8, scratch: []u8) Parsed {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&host_ctx), .call = noHost });
    const v = it.parseData(text) catch return .{ .no = .not_data };
    if (v != .record) return .{ .no = .not_a_manifest };
    const r = v.record;
    const f = r.get("format") orelse return .{ .no = .format };
    if (f != .int or f.int != format) return .{ .no = .format };
    var m: Manifest = .{
        .board = text_of(r.get("board")) orelse return .{ .no = .board },
        .version = text_of(r.get("version")) orelse return .{ .no = .version },
        .build = number_of(r.get("build")) orelse return .{ .no = .build },
    };
    if (m.board.len == 0 or m.board.len > 32) return .{ .no = .board };
    if (m.version.len == 0 or m.version.len > 64) return .{ .no = .version };
    const files = r.get("files") orelse return .{ .no = .files };
    if (files != .list or files.list.len == 0) return .{ .no = .files };
    if (files.list.len > max_files) return .{ .no = .too_many_files };
    for (files.list) |fv| {
        if (fv != .record) return .{ .no = .files };
        const name = text_of(fv.record.get("name")) orelse return .{ .no = .file_name };
        // A plain name: nothing that could walk out of the directory
        // the files are in.
        if (name.len == 0 or name.len > 32 or std.mem.indexOfAny(u8, name, "/\\") != null or name[0] == '.') return .{ .no = .file_name };
        if (m.file(name) != null) return .{ .no = .file_name };
        const size = number_of(fv.record.get("size")) orelse return .{ .no = .file_size };
        if (size == 0 or size > std.math.maxInt(u32)) return .{ .no = .file_size };
        const digits = text_of(fv.record.get("sha256")) orelse return .{ .no = .file_digest };
        var sum: [32]u8 = undefined;
        if (digits.len != 64) return .{ .no = .file_digest };
        _ = std.fmt.hexToBytes(&sum, digits) catch return .{ .no = .file_digest };
        m.files[m.nfiles] = .{ .name = name, .size = size, .sha256 = sum };
        m.nfiles += 1;
    }
    return .{ .ok = m };
}

fn text_of(v: ?mshl.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .str) x.str else null;
}
fn number_of(v: ?mshl.Value) ?u64 {
    const x = v orelse return null;
    return if (x == .int and x.int >= 0) @intCast(x.int) else null;
}

pub fn hex(sum: [32]u8) [64]u8 {
    return std.fmt.bytesToHex(sum, .lower);
}

const good =
    \\{
    \\  format: 1
    \\  board: "rpi5"
    \\  version: "2026.12.03-b3cbc18"
    \\  build: 1796314067
    \\  changes: ["one thing", "another"]
    \\  files: [{ name: "kernel8.img", size: 43342912, sha256: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff" }]
    \\}
;

test "a manifest reads" {
    var scratch: [32 << 10]u8 = undefined;
    const m = parse(good, &scratch).ok;
    try std.testing.expectEqualStrings("rpi5", m.board);
    try std.testing.expectEqualStrings("2026.12.03-b3cbc18", m.version);
    try std.testing.expectEqual(@as(u64, 1796314067), m.build);
    const f = m.file("kernel8.img").?;
    try std.testing.expectEqual(@as(u64, 43342912), f.size);
    try std.testing.expectEqual(@as(u8, 0x11), f.sha256[1]);
    try std.testing.expectEqualStrings("00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff", &hex(f.sha256));
    try std.testing.expect(m.file("other") == null);
}

fn refused(comptime from: []const u8, comptime to: []const u8) !Refusal {
    var scratch: [32 << 10]u8 = undefined;
    const text = try std.mem.replaceOwned(u8, std.testing.allocator, good, from, to);
    defer std.testing.allocator.free(text);
    try std.testing.expect(!std.mem.eql(u8, text, good));
    return parse(text, &scratch).no;
}

test "what is not a manifest is refused, and says why" {
    var scratch: [32 << 10]u8 = undefined;
    try std.testing.expectEqual(Refusal.not_data, parse("{ format: ", &scratch).no);
    try std.testing.expectEqual(Refusal.not_a_manifest, parse("[1, 2]", &scratch).no);
    try std.testing.expectEqual(Refusal.format, try refused("format: 1", "format: 2"));
    try std.testing.expectEqual(Refusal.board, try refused("board: \"rpi5\"", "board: 5"));
    try std.testing.expectEqual(Refusal.build, try refused("build: 1796314067", "build: \"soon\""));
    try std.testing.expectEqual(Refusal.file_name, try refused("kernel8.img", "../kernel8.img"));
    try std.testing.expectEqual(Refusal.file_name, try refused("kernel8.img", ".hidden"));
    try std.testing.expectEqual(Refusal.file_size, try refused("size: 43342912", "size: 0"));
    try std.testing.expectEqual(Refusal.file_digest, try refused("ccddeeff\" }", "ccddee\" }"));
    try std.testing.expectEqual(Refusal.file_digest, try refused("0011223344", "zz11223344"));
    try std.testing.expectEqual(Refusal.files, try refused("files: [{", "files: [5, {"));
}
