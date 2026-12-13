//! Boot-archive packer (build-time host tool): `mkmarc OUT ENTRY...` where
//! each ENTRY is `<archive path>=<host file>`. Emits a MARC archive:
//! "MARC" then { path_len u32 LE, data_len u32 LE, path, data } per entry.
//! The kernel embeds exactly this one blob; every program image is an
//! `img/<name>` entry in it.
//!
//! `mkmarc OUT --base BASE ENTRY...` is another archive with some files
//! of its own: BASE's entries in BASE's order, each one an ENTRY names
//! taking that ENTRY's file instead, then any ENTRY BASE lacked. The
//! gate's `+1x` rows boot such an image (the home skeleton at 1.0×).

const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));
    if (args.items.len < 2) {
        std.debug.print("usage: mkmarc OUT [--base BASE] path=file...\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    var first: usize = 2;
    var base: ?[]const u8 = null;
    if (args.items.len >= 4 and std.mem.eql(u8, args.items[2], "--base")) {
        // 512 MB: the host archive carries the guest's.
        base = try cwd.readFileAlloc(io, args.items[3], gpa, .limited(1 << 29));
        first = 4;
    }
    const Entry = struct { path: []const u8, file: []const u8, used: bool = false };
    var entries: std.ArrayList(Entry) = .empty;
    for (args.items[first..]) |spec| {
        const eq = std.mem.indexOfScalar(u8, spec, '=') orelse {
            std.debug.print("mkmarc: bad entry '{s}'\n", .{spec});
            return 2;
        };
        try entries.append(gpa, .{ .path = spec[0..eq], .file = spec[eq + 1 ..] });
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(gpa, "MARC");
    if (base) |bb| {
        if (bb.len < 4 or !std.mem.eql(u8, bb[0..4], "MARC")) {
            std.debug.print("mkmarc: {s} is not an archive\n", .{args.items[3]});
            return 2;
        }
        var at: usize = 4;
        while (at + 8 <= bb.len) {
            const plen = std.mem.readInt(u32, bb[at..][0..4], .little);
            const dlen = std.mem.readInt(u32, bb[at + 4 ..][0..4], .little);
            const path = bb[at + 8 ..][0..plen];
            const data = bb[at + 8 + plen ..][0..dlen];
            at += 8 + plen + dlen;
            const swap = for (entries.items) |*e| {
                if (std.mem.eql(u8, e.path, path)) break e;
            } else null;
            if (swap) |e| {
                e.used = true;
                try add(gpa, io, cwd, &out, e.path, e.file);
            } else {
                try put(gpa, &out, path, data);
            }
        }
    }
    for (entries.items) |e| if (!e.used) try add(gpa, io, cwd, &out, e.path, e.file);
    try cwd.writeFile(io, .{ .sub_path = args.items[1], .data = out.items });
    return 0;
}

fn add(gpa: std.mem.Allocator, io: std.Io, cwd: std.Io.Dir, out: *std.ArrayList(u8), path: []const u8, file: []const u8) !void {
    // 64 MB: the guest kernel image, an archive inside an archive, passed 16 MB in 2026-09.
    const data = try cwd.readFileAlloc(io, file, gpa, .limited(1 << 26));
    try put(gpa, out, path, data);
}

fn put(gpa: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8, data: []const u8) !void {
    var hdr: [8]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], @intCast(path.len), .little);
    std.mem.writeInt(u32, hdr[4..8], @intCast(data.len), .little);
    try out.appendSlice(gpa, &hdr);
    try out.appendSlice(gpa, path);
    try out.appendSlice(gpa, data);
}
