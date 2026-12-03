//! The update publisher's tool (host): the key updates are signed by,
//! and the signatures.
//!
//!   moss-updatesign keygen KEYFILE           make a key; never over one
//!   moss-updatesign public KEYFILE           its public half, 64 hex digits
//!   moss-updatesign sign KEYFILE MANIFEST    the signature file's text
//!   moss-updatesign verify PUBLIC MANIFEST SIGFILE
//!
//! A key file is the key's 32-byte seed as 64 hex digits, readable by
//! its owner only. Whoever reads it can publish updates every image
//! built with its public half will install: it stays out of the
//! repository and off the update server. `lib/updatesig.zig` says what
//! is signed.

const std = @import("std");
const updatesig = @import("updatesig");

fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print("moss-updatesign: " ++ fmt ++ "\n", args);
    return 1;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |a| try args.append(gpa, try gpa.dupe(u8, a));
    const a = args.items;
    const cwd = std.Io.Dir.cwd();
    var wbuf: [512]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &wbuf);
    defer w.interface.flush() catch {};

    if (a.len == 3 and std.mem.eql(u8, a[1], "keygen")) {
        var seed: [updatesig.seed_len]u8 = undefined;
        io.randomSecure(&seed) catch return fail("this machine gave no randomness; no key was made", .{});
        const f = cwd.createFile(io, a[2], .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |e| switch (e) {
            error.PathAlreadyExists => return fail("{s} exists; a key is never written over (updates signed by it would stop being taken)", .{a[2]}),
            else => return fail("cannot create {s}: {t}", .{ a[2], e }),
        };
        defer f.close(io);
        const text = std.fmt.bytesToHex(seed, .lower) ++ "\n";
        f.writePositionalAll(io, text, 0) catch |e| return fail("cannot write {s}: {t}", .{ a[2], e });
        const public = updatesig.publicOf(seed) orelse return fail("the key made was not usable; run it again", .{});
        try w.interface.print("{s}\n", .{std.fmt.bytesToHex(public, .lower)});
        return 0;
    }
    if (a.len == 3 and std.mem.eql(u8, a[1], "public")) {
        const seed = readSeed(io, gpa, a[2]) orelse return 1;
        const public = updatesig.publicOf(seed) orelse return fail("{s} does not hold a usable key", .{a[2]});
        try w.interface.print("{s}\n", .{std.fmt.bytesToHex(public, .lower)});
        return 0;
    }
    if (a.len == 4 and std.mem.eql(u8, a[1], "sign")) {
        const seed = readSeed(io, gpa, a[2]) orelse return 1;
        const manifest = cwd.readFileAlloc(io, a[3], gpa, .limited(updatesig.max_manifest)) catch |e| return fail("cannot read {s} (a manifest is at most {d} bytes): {t}", .{ a[3], updatesig.max_manifest, e });
        const sig = updatesig.sign(seed, manifest) orelse return fail("{s} does not hold a usable key", .{a[2]});
        try w.interface.print("{s}\n", .{&sig});
        return 0;
    }
    if (a.len == 5 and std.mem.eql(u8, a[1], "verify")) {
        const public = updatesig.parseHex32(a[2]) orelse return fail("a public key is 64 hex digits", .{});
        const manifest = cwd.readFileAlloc(io, a[3], gpa, .limited(updatesig.max_manifest)) catch |e| return fail("cannot read {s}: {t}", .{ a[3], e });
        const sig = cwd.readFileAlloc(io, a[4], gpa, .limited(4096)) catch |e| return fail("cannot read {s}: {t}", .{ a[4], e });
        return switch (updatesig.verify(public, manifest, sig)) {
            .signed => 0,
            .malformed => fail("{s} is not a signature", .{a[4]}),
            .forged => fail("{s} is not that key's signature over {s}", .{ a[4], a[3] }),
        };
    }
    std.debug.print(
        \\usage: moss-updatesign keygen KEYFILE
        \\       moss-updatesign public KEYFILE
        \\       moss-updatesign sign KEYFILE MANIFEST
        \\       moss-updatesign verify PUBLIC MANIFEST SIGFILE
        \\
    , .{});
    return 2;
}

fn readSeed(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ?[updatesig.seed_len]u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4096)) catch |e| {
        _ = fail("cannot read the key file {s}: {t}", .{ path, e });
        return null;
    };
    return updatesig.parseHex32(text) orelse {
        _ = fail("{s} is not a key file (64 hex digits)", .{path});
        return null;
    };
}
