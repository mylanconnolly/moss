//! A system update's manifest: the one small file that says what an
//! update is. Everything else an update brings is checked against it
//! (each file's size and SHA-256), so whoever can vouch for the
//! manifest vouches for the update: a signature over the manifest's
//! bytes (`lib/updatesig.zig`, kept beside it as `manifest.sig`) is all
//! that authenticating an update takes. Whether a system asks for one,
//! and whose, is its image's to say (`Trust`, from `conf/update.key`).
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
pub const sig = @import("updatesig.zig");

pub const format: u64 = 1;
pub const manifest_name = "manifest.msh";
pub const max_manifest = sig.max_manifest;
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

/// Whose updates a system takes: what its image says
/// (`conf/update.key`), one of
///
///     { updates: "signed", key: "64 hex digits" }
///     { updates: "unsigned" }
///
/// The second is a choice somebody made when the image was built, said
/// in so many words; a file that reads as neither is no answer, and
/// the update service does not start on one.
pub const Trust = union(enum) {
    key: [sig.key_len]u8,
    unsigned,
};

pub fn parseTrust(text: []const u8, scratch: []u8) ?Trust {
    var fba = std.heap.FixedBufferAllocator.init(scratch);
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&host_ctx), .call = noHost });
    const v = it.parseData(text) catch return null;
    if (v != .record) return null;
    const how = text_of(v.record.get("updates")) orelse return null;
    if (std.mem.eql(u8, how, "unsigned")) {
        return if (v.record.get("key") == null) .unsigned else null;
    }
    if (!std.mem.eql(u8, how, "signed")) return null;
    const digits = text_of(v.record.get("key")) orelse return null;
    return .{ .key = sig.parseHex32(digits) orelse return null };
}

pub const Auth = enum {
    /// The trusted key's holder signed this manifest.
    signed,
    /// This system takes unsigned updates, and this is one: nobody
    /// vouches for it.
    unsigned,
    /// A signature is asked for and there is none.
    missing,
    /// There is one, and it is not a signature.
    malformed,
    /// There is one, and it is not the trusted key's over these bytes.
    forged,

    pub fn accepted(a: Auth) bool {
        return a == .signed or a == .unsigned;
    }
};

/// Whether `manifest` (its bytes exactly as found) is one this system
/// takes. A system that takes unsigned updates does not look at a
/// signature: it has no key to hold one against, and says "unsigned"
/// of whatever arrives.
pub fn authenticate(trust: Trust, manifest: []const u8, sig_text: ?[]const u8) Auth {
    return switch (trust) {
        .unsigned => .unsigned,
        .key => |key| switch (sig.verify(key, manifest, sig_text orelse return .missing)) {
            .signed => .signed,
            .malformed => .malformed,
            .forged => .forged,
        },
    };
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

/// Automatic update checks (an administrator's setting, off by
/// default): whether one is due now, `last` the Unix second the last
/// one was made (0: never). At most once a day; a last check later than
/// now (the clock was set back, or was wrong then) is not waited out.
pub const auto_every_s: i64 = 24 * 3600;

pub fn autoCheckDue(last: i64, now: i64) bool {
    if (last <= 0) return true;
    if (now < last) return true;
    return now - last >= auto_every_s;
}

test "an automatic check comes at most once a day" {
    const t: i64 = 1_796_000_000;
    try std.testing.expect(autoCheckDue(0, t));
    try std.testing.expect(!autoCheckDue(t, t));
    try std.testing.expect(!autoCheckDue(t, t + 3600));
    try std.testing.expect(!autoCheckDue(t, t + auto_every_s - 1));
    try std.testing.expect(autoCheckDue(t, t + auto_every_s));
    try std.testing.expect(autoCheckDue(t, t + 3 * auto_every_s));
    // The clock set back past the last check: not waited out.
    try std.testing.expect(autoCheckDue(t, t - 60));
}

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

test "whose updates a system takes is said in full or not at all" {
    var scratch: [4096]u8 = undefined;
    const key = sig.publicOf(sig.drill_seed).?;
    const key_hex = std.fmt.bytesToHex(key, .lower);
    try std.testing.expectEqualSlices(u8, &key, &parseTrust("{ updates: \"signed\", key: \"" ++ key_hex ++ "\" }\n", &scratch).?.key);
    try std.testing.expect(parseTrust("{ updates: \"unsigned\" }\n", &scratch).? == .unsigned);
    // Neither: no key, half a key, a key beside "unsigned", nothing.
    try std.testing.expect(parseTrust("{ updates: \"signed\" }", &scratch) == null);
    try std.testing.expect(parseTrust("{ updates: \"signed\", key: \"" ++ key_hex[0..40] ++ "\" }", &scratch) == null);
    try std.testing.expect(parseTrust("{ updates: \"unsigned\", key: \"" ++ key_hex ++ "\" }", &scratch) == null);
    try std.testing.expect(parseTrust("{ updates: \"maybe\" }", &scratch) == null);
    try std.testing.expect(parseTrust("{ }", &scratch) == null);
    try std.testing.expect(parseTrust("", &scratch) == null);
}

test "a system with a key takes its holder's manifests and no others" {
    const trust: Trust = .{ .key = sig.publicOf(sig.drill_seed).? };
    const signature = sig.sign(sig.drill_seed, good).?;
    try std.testing.expectEqual(Auth.signed, authenticate(trust, good, &signature));
    try std.testing.expectEqual(Auth.missing, authenticate(trust, good, null));
    try std.testing.expectEqual(Auth.malformed, authenticate(trust, good, "not a signature"));
    try std.testing.expectEqual(Auth.forged, authenticate(trust, good ++ "\n", &signature));
    try std.testing.expectEqual(Auth.forged, authenticate(trust, good, &sig.sign(sig.stranger_seed, good).?));
    for ([_]Auth{ .missing, .malformed, .forged }) |a| try std.testing.expect(!a.accepted());
}

test "a system that takes unsigned updates says so of every one" {
    const signature = sig.sign(sig.drill_seed, good).?;
    try std.testing.expectEqual(Auth.unsigned, authenticate(.unsigned, good, null));
    // A signature it cannot check is not a reason to say "signed".
    try std.testing.expectEqual(Auth.unsigned, authenticate(.unsigned, good, &signature));
    try std.testing.expect(Auth.unsigned.accepted());
}
