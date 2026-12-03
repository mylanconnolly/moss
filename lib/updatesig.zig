//! Who vouches for an update: a signature over its manifest.
//!
//! The manifest (`lib/update.zig`) names every file an update brings,
//! with its size and SHA-256, so one signature over the manifest's
//! bytes covers the whole update. It is Ed25519, kept beside the
//! manifest as `manifest.sig`: 128 hex digits and a newline.
//!
//! What is signed is a label and then the manifest exactly as it was
//! published, byte for byte. The label means a signature made for this
//! purpose is a signature for nothing else the same key might sign.
//!
//! The private half is a 32-byte seed, kept by whoever publishes
//! updates (a file of 64 hex digits, outside the repository). The
//! public half is built into an image (`conf/update.key`), where the
//! update service reads it from its own unit's give.
//!
//! Only std: the update service, the build, the gate's runner and the
//! publisher's tool all read it.

const std = @import("std");

pub const Ed25519 = std.crypto.sign.Ed25519;

pub const sig_name = "manifest.sig";
pub const label = "moss update manifest, format 1\n";
pub const key_len = Ed25519.PublicKey.encoded_length; // 32
pub const seed_len = Ed25519.KeyPair.seed_length; // 32
pub const sig_len = Ed25519.Signature.encoded_length; // 64
/// The longest manifest there is (`lib/update.zig` reads no longer one).
pub const max_manifest = 16 << 10;

pub const KeyHex = [key_len * 2]u8;
pub const SigHex = [sig_len * 2]u8;

/// The drill's key: the gate signs with it and the image it tests
/// trusts it under the drill's boot profile, and under no other. It is
/// written here, so it authenticates nothing.
pub const drill_seed: [seed_len]u8 = "moss update drill: not a secret.".*;
/// A key the drill's image does not trust.
pub const stranger_seed: [seed_len]u8 = "moss update drill: someone else.".*;

pub fn publicOf(seed: [seed_len]u8) ?[key_len]u8 {
    const kp = Ed25519.KeyPair.generateDeterministic(seed) catch return null;
    return kp.public_key.toBytes();
}

/// The signature file's text for `manifest`, without its newline; null
/// for a manifest longer than one can be.
pub fn sign(seed: [seed_len]u8, manifest: []const u8) ?SigHex {
    const kp = Ed25519.KeyPair.generateDeterministic(seed) catch return null;
    if (manifest.len > max_manifest) return null;
    var buf: [label.len + max_manifest]u8 = undefined;
    @memcpy(buf[0..label.len], label);
    @memcpy(buf[label.len..][0..manifest.len], manifest);
    // No noise: the same manifest always carries the same signature.
    const sig = kp.sign(buf[0 .. label.len + manifest.len], null) catch return null;
    return std.fmt.bytesToHex(sig.toBytes(), .lower);
}

pub const Verdict = enum {
    /// The key's holder signed these bytes.
    signed,
    /// The signature file is not 128 hex digits.
    malformed,
    /// It is a signature, and not this key's over these bytes.
    forged,
};

/// `sig_text` is the signature file as found: the digits, and whatever
/// blank space ends it.
pub fn verify(key: [key_len]u8, manifest: []const u8, sig_text: []const u8) Verdict {
    const digits = std.mem.trim(u8, sig_text, " \r\n\t");
    if (digits.len != sig_len * 2) return .malformed;
    var raw: [sig_len]u8 = undefined;
    _ = std.fmt.hexToBytes(&raw, digits) catch return .malformed;
    const pk = Ed25519.PublicKey.fromBytes(key) catch return .forged;
    var v = Ed25519.Signature.fromBytes(raw).verifier(pk) catch return .forged;
    v.update(label);
    v.update(manifest);
    v.verify() catch return .forged;
    return .signed;
}

/// 64 hex digits (a key or a seed, as a file or an option holds one).
pub fn parseHex32(text: []const u8) ?[32]u8 {
    const digits = std.mem.trim(u8, text, " \r\n\t");
    if (digits.len != 64) return null;
    var out: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, digits) catch return null;
    return out;
}

test "a manifest's signature holds for those bytes and that key only" {
    const manifest = "{ format: 1, board: \"rpi5\" }\n";
    const key = publicOf(drill_seed).?;
    const sig = sign(drill_seed, manifest).?;
    try std.testing.expectEqual(Verdict.signed, verify(key, manifest, &sig));
    // As a file holds it.
    try std.testing.expectEqual(Verdict.signed, verify(key, manifest, sig ++ "\n"));
    // The same signature, twice.
    try std.testing.expectEqualStrings(&sig, &sign(drill_seed, manifest).?);

    // One byte more, one byte different.
    try std.testing.expectEqual(Verdict.forged, verify(key, manifest ++ " ", &sig));
    try std.testing.expectEqual(Verdict.forged, verify(key, "{ format: 1, board: \"rpi4\" }\n", &sig));
    // Another key's signature over the same bytes.
    const other = sign(stranger_seed, manifest).?;
    try std.testing.expectEqual(Verdict.forged, verify(key, manifest, &other));
    try std.testing.expectEqual(Verdict.signed, verify(publicOf(stranger_seed).?, manifest, &other));
    // A signature altered.
    var bent = sig;
    bent[5] = if (bent[5] == '0') '1' else '0';
    try std.testing.expectEqual(Verdict.forged, verify(key, manifest, &bent));
    // Not a signature.
    try std.testing.expectEqual(Verdict.malformed, verify(key, manifest, ""));
    try std.testing.expectEqual(Verdict.malformed, verify(key, manifest, sig[0..100]));
    try std.testing.expectEqual(Verdict.malformed, verify(key, manifest, "zz" ++ sig[2..]));
}

test "a signature for a manifest is not one for the same bytes unlabelled" {
    const manifest = "anything";
    const kp = try Ed25519.KeyPair.generateDeterministic(drill_seed);
    const plain = std.fmt.bytesToHex((try kp.sign(manifest, null)).toBytes(), .lower);
    try std.testing.expectEqual(Verdict.forged, verify(kp.public_key.toBytes(), manifest, &plain));
}

test "64 hex digits read, and nothing else does" {
    const hex = std.fmt.bytesToHex(drill_seed, .lower);
    try std.testing.expectEqualSlices(u8, &drill_seed, &parseHex32(hex ++ "\n").?);
    try std.testing.expect(parseHex32(hex[0..62]) == null);
    try std.testing.expect(parseHex32("") == null);
}
