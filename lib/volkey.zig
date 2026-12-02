//! The key record at the front of a system volume's partition: what
//! turns a passphrase into the volume's key.
//!
//! The partition is laid out as
//!   sectors 0..2047   this record's area (1 MB): the record in sector
//!                     0, a copy in sector 8, the rest zero
//!   sectors 2048..    the filesystem, which is handed only these
//! so the filesystem's format knows nothing of the record and its
//! holder cannot read or damage it.
//!
//! The record is `usercred`'s: a random 32-byte seed sealed under a key
//! made from the passphrase (scrypt, then AEGIS-256), with the public
//! half of the key pair the seed generates kept in the clear to prove an
//! unsealing. The volume's key is derived from the seed, so changing the
//! passphrase reseals the same seed and the volume is not re-encrypted.
//! Pure: no I/O. `zig test lib/volkey.zig` covers it.

const std = @import("std");
const usercred = @import("usercred.zig");

pub const sector_size = 512;
/// Sectors kept for the record at the front of the partition.
pub const reserved_sectors: u64 = 2048;
/// Where the record and its copy are.
pub const record_sectors = [2]u64{ 0, 8 };

const magic = "MOSSVOL1";
const body_len = 8 + 4 + 1 + 4 + 4 + usercred.salt_len + usercred.pk_len + usercred.sealed_len; // 117

pub fn encode(rec: *const usercred.Record) [sector_size]u8 {
    var s: [sector_size]u8 = @splat(0);
    @memcpy(s[0..8], magic);
    std.mem.writeInt(u32, s[8..12], 1, .little); // version
    s[12] = rec.kdf.ln;
    std.mem.writeInt(u32, s[13..17], rec.kdf.r, .little);
    std.mem.writeInt(u32, s[17..21], rec.kdf.p, .little);
    var at: usize = 21;
    inline for (.{ &rec.salt, &rec.pk, &rec.sealed }) |part| {
        @memcpy(s[at..][0..part.len], part);
        at += part.len;
    }
    std.mem.writeInt(u32, s[at..][0..4], std.hash.Crc32.hash(s[0..at]), .little);
    return s;
}

pub const Found = union(enum) {
    /// All zero: nothing has been written here.
    blank,
    record: usercred.Record,
    /// Something else: another volume's first sector, or a damaged
    /// record. Never treated as blank.
    other,
};

pub fn decode(s: *const [sector_size]u8) Found {
    if (std.mem.allEqual(u8, s, 0)) return .blank;
    if (!std.mem.eql(u8, s[0..8], magic)) return .other;
    if (std.mem.readInt(u32, s[8..12], .little) != 1) return .other;
    if (std.mem.readInt(u32, s[body_len..][0..4], .little) != std.hash.Crc32.hash(s[0..body_len])) return .other;
    const ln = s[12];
    const r = std.mem.readInt(u32, s[13..17], .little);
    const p = std.mem.readInt(u32, s[17..21], .little);
    if (ln == 0 or ln > 24 or r == 0 or r > 64 or p == 0 or p > 16) return .other;
    var rec: usercred.Record = .{ .pk = undefined, .salt = undefined, .sealed = undefined, .kdf = .{ .ln = @intCast(ln), .r = @intCast(r), .p = @intCast(p) } };
    var at: usize = 21;
    inline for (.{ &rec.salt, &rec.pk, &rec.sealed }) |part| {
        @memcpy(part, s[at..][0..part.len]);
        at += part.len;
    }
    return .{ .record = rec };
}

/// What the two record sectors say together: a record if either holds
/// one (a write that stopped between them leaves one good), blank only
/// if both are blank, otherwise not ours.
pub fn decodeBoth(first: *const [sector_size]u8, copy: *const [sector_size]u8) Found {
    const a = decode(first);
    const b = decode(copy);
    if (a == .record) return a;
    if (b == .record) return b;
    if (a == .blank and b == .blank) return .blank;
    return .other;
}

/// The volume's key, from the key pair an unsealed record gives.
pub fn volumeKey(kp: usercred.Ed25519.KeyPair) [32]u8 {
    const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
    const sk = kp.secret_key.toBytes();
    const prk = Hkdf.extract("moss-system-volume-v1", sk[0..usercred.seed_len]);
    var out: [32]u8 = undefined;
    Hkdf.expand(&out, "volume", prk);
    return out;
}

const test_kdf: usercred.Kdf = .{ .ln = 8, .r = 8, .p = 1 };

test "a record survives the disk, and its passphrase gives the same key each time" {
    const a = std.testing.allocator;
    const seed: [32]u8 = @splat(0x42);
    const salt: [16]u8 = @splat(0x07);
    const rec = try usercred.create(a, &seed, &salt, "correct horse", test_kdf);
    const s = encode(&rec);
    const back = decode(&s).record;
    try std.testing.expectEqual(rec.kdf, back.kdf);
    const k1 = volumeKey(try usercred.unlock(a, &back, "correct horse"));
    const k2 = volumeKey(try usercred.unlock(a, &rec, "correct horse"));
    try std.testing.expectEqualSlices(u8, &k1, &k2);
    try std.testing.expectError(error.BadKey, usercred.unlock(a, &back, "wrong horse"));
    // A new passphrase over the same seed: the same volume key.
    const again = try usercred.create(a, &seed, &@as([16]u8, @splat(0x09)), "another", test_kdf);
    const k3 = volumeKey(try usercred.unlock(a, &again, "another"));
    try std.testing.expectEqualSlices(u8, &k1, &k3);
}

test "blank is only all zero; anything else is not ours" {
    const a = std.testing.allocator;
    const zero: [sector_size]u8 = @splat(0);
    try std.testing.expect(decode(&zero) == .blank);
    var junk = zero;
    junk[100] = 1;
    try std.testing.expect(decode(&junk) == .other);
    const rec = try usercred.create(a, &@as([32]u8, @splat(1)), &@as([16]u8, @splat(2)), "p", test_kdf);
    var s = encode(&rec);
    s[40] ^= 1;
    try std.testing.expect(decode(&s) == .other);
    s[40] ^= 1;
    // Either copy alone is enough; one damaged and one blank is not blank.
    try std.testing.expect(decodeBoth(&junk, &s) == .record);
    try std.testing.expect(decodeBoth(&s, &zero) == .record);
    try std.testing.expect(decodeBoth(&junk, &zero) == .other);
    try std.testing.expect(decodeBoth(&zero, &zero) == .blank);
}
