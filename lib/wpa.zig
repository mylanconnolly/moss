//! WPA2 with a passphrase (WPA2-Personal: RSN, the PSK key management,
//! CCMP): what a station does to prove it knows the passphrase and to
//! be given the keys its frames are sealed under. IEEE 802.11-2012
//! clause 11.6 (the 4-way and group key handshakes) and RFC 3394 (the
//! key wrap).
//!
//! PURE library: no radio, no clock, no randomness of its own. A card's
//! driver joins the network, hands every EAPOL frame it receives
//! (ethertype 0x888e) to `Supplicant.input`, sends the answer it is
//! given, and installs the keys it is told to. Which card that is does
//! not matter, which is the point: the handshake is written once.
//!
//! What it does not do:
//!   - WPA (the first one, TKIP) and WEP: refused, never fallen back to.
//!   - WPA3 (SAE), 802.1X with a server, fast roaming.
//!   - Management frame protection: its key (IGTK) is ignored if sent,
//!     and a network that REQUIRES it is refused by `Network.usable`.
//!   - The SHA-256 key management (AKM 6, descriptor version 3).

const std = @import("std");
const HmacSha1 = std.crypto.auth.hmac.HmacSha1;
const Aes128 = std.crypto.core.aes.Aes128;

pub const ethertype: u16 = 0x888e;
pub const nonce_len = 32;
pub const pmk_len = 32;
/// The longest frame `input` writes: the 99 bytes before the key data
/// and this library's own RSN element.
pub const reply_max = 99 + rsn_ie.len;

/// The passphrase and the network's name made into the pairwise master
/// key: PBKDF2 over HMAC-SHA1, 4096 rounds (802.11-2012 M.4). Slow on
/// purpose (tens of milliseconds); worth keeping beside a saved
/// network. A passphrase is 8 to 63 bytes; other lengths are refused.
pub fn pmkFromPassphrase(passphrase: []const u8, ssid: []const u8) ?[pmk_len]u8 {
    if (passphrase.len < 8 or passphrase.len > 63) return null;
    if (ssid.len == 0 or ssid.len > 32) return null;
    var pmk: [pmk_len]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&pmk, passphrase, ssid, 4096, HmacSha1) catch return null;
    return pmk;
}

/// The RSN element this station associates with and repeats in the
/// handshake's second message: version 1, group cipher CCMP, one
/// pairwise cipher (CCMP), one key management (PSK), no capabilities.
pub const rsn_ie = [_]u8{
    0x30, 20,
    1,    0,
    0x00, 0x0f,
    0xac, 4,
    1,    0,
    0x00, 0x0f,
    0xac, 4,
    1,    0,
    0x00, 0x0f,
    0xac, 2,
    0,    0,
};

/// What a network's RSN element (from its beacon or probe response)
/// says of it.
pub const Network = struct {
    group_ccmp: bool = false,
    pairwise_ccmp: bool = false,
    psk: bool = false,
    /// It will not take a station without management frame protection.
    mfp_required: bool = false,

    /// Whether this library can join it.
    pub fn usable(n: Network) bool {
        return n.group_ccmp and n.pairwise_ccmp and n.psk and !n.mfp_required;
    }

    /// `ie` is the whole element, from its id byte (0x30). Null when
    /// it is not an RSN element or is cut short.
    pub fn parse(ie: []const u8) ?Network {
        if (ie.len < 4 or ie[0] != 0x30 or @as(usize, ie[1]) + 2 > ie.len) return null;
        const b = ie[2 .. 2 + @as(usize, ie[1])];
        if (b.len < 2 or rd16le(b[0..2]) != 1) return null;
        var n: Network = .{};
        var at: usize = 2;
        // Everything after the version may be left off; what is left
        // off is CCMP and 802.1X by the standard, which is not PSK.
        if (b.len < at + 4) return n;
        n.group_ccmp = suiteIs(b[at..][0..4], 4);
        at += 4;
        if (b.len < at + 2) return n;
        const pairwise = rd16le(b[at..][0..2]);
        at += 2;
        if (b.len < at + @as(usize, pairwise) * 4) return null;
        for (0..pairwise) |i| {
            if (suiteIs(b[at + i * 4 ..][0..4], 4)) n.pairwise_ccmp = true;
        }
        at += @as(usize, pairwise) * 4;
        if (b.len < at + 2) return n;
        const akms = rd16le(b[at..][0..2]);
        at += 2;
        if (b.len < at + @as(usize, akms) * 4) return null;
        for (0..akms) |i| {
            if (suiteIs(b[at + i * 4 ..][0..4], 2)) n.psk = true;
        }
        at += @as(usize, akms) * 4;
        if (b.len < at + 2) return n;
        n.mfp_required = rd16le(b[at..][0..2]) & (1 << 6) != 0;
        return n;
    }
};

fn suiteIs(s: *const [4]u8, kind: u8) bool {
    return s[0] == 0x00 and s[1] == 0x0f and s[2] == 0xac and s[3] == kind;
}

fn rd16le(b: *const [2]u8) u16 {
    return std.mem.readInt(u16, b, .little);
}

/// A group key to install: every station's, for what the network
/// sends to all of them.
pub const GroupKey = struct {
    key: [16]u8,
    /// Its key id (1 to 3).
    index: u2,
    /// The packet number the network has reached with it.
    rsc: [6]u8,
};

/// What the driver is to do after an EAPOL frame.
pub const Step = struct {
    /// A frame to send back (ethertype 0x888e, to the access point);
    /// empty when there is none. It points into the caller's buffer.
    reply: []const u8 = &.{},
    /// Install this as the pairwise key (CCMP, key id 0), AFTER the
    /// reply has been sent: the reply itself goes unsealed.
    pairwise: ?[16]u8 = null,
    /// Install this group key.
    group: ?GroupKey = null,
    /// The handshake is complete: the network has taken this station.
    done: bool = false,
};

pub const Error = error{
    /// Not an EAPOL-Key frame of the RSN kind; ignore it.
    NotForUs,
    /// A cipher or key descriptor this library does not do.
    Unsupported,
    /// A replay counter not above the last one taken.
    Replay,
    /// The integrity check failed: the wrong passphrase, or a forgery.
    BadMic,
    /// The third message's nonce is not the first's.
    NonceChanged,
    /// The key data does not unwrap or holds no group key.
    BadKeyData,
    /// The third message's RSN element is not what the network
    /// announced: something between changed one of them.
    ElementChanged,
    /// A message out of its place in the exchange.
    OutOfOrder,
};

// The EAPOL-Key frame (802.11-2012 figure 11-32), offsets from the
// start of the 802.1X header.
const o_ver = 0; // 802.1X version
const o_type = 1; // 3: a key frame
const o_len = 2; // u16 be: bytes after this header
const o_desc = 4; // 2: RSN
const o_info = 5; // u16 be
const o_keylen = 7; // u16 be
const o_replay = 9; // u64 be
const o_nonce = 17; // 32
const o_iv = 49; // 16
const o_rsc = 65; // 8
const o_id = 73; // 8
const o_mic = 81; // 16
const o_datalen = 97; // u16 be
const o_data = 99;

const info_ver_mask: u16 = 0x7;
const info_pairwise: u16 = 1 << 3;
const info_install: u16 = 1 << 6;
const info_ack: u16 = 1 << 7;
const info_mic: u16 = 1 << 8;
const info_secure: u16 = 1 << 9;
const info_error: u16 = 1 << 10;
const info_request: u16 = 1 << 11;
const info_encrypted: u16 = 1 << 12;

const Ptk = struct {
    kck: [16]u8,
    kek: [16]u8,
    tk: [16]u8,
};

/// One station's side of the handshakes with one access point.
pub const Supplicant = struct {
    pmk: [pmk_len]u8,
    /// This station's address and the access point's.
    spa: [6]u8,
    aa: [6]u8,
    /// The network's RSN element as its beacon gave it, to hold the
    /// third message to; empty to skip the comparison.
    ap_ie: [64]u8 = undefined,
    ap_ie_len: usize = 0,
    state: enum { start, sent_two, complete } = .start,
    anonce: [nonce_len]u8 = @splat(0),
    snonce: [nonce_len]u8 = @splat(0),
    ptk: Ptk = undefined,
    have_ptk: bool = false,
    /// The last replay counter taken from the access point.
    replay: ?u64 = null,

    pub fn init(pmk: [pmk_len]u8, spa: [6]u8, aa: [6]u8, ap_rsn_ie: []const u8) Supplicant {
        var s: Supplicant = .{ .pmk = pmk, .spa = spa, .aa = aa };
        if (ap_rsn_ie.len <= s.ap_ie.len) {
            @memcpy(s.ap_ie[0..ap_rsn_ie.len], ap_rsn_ie);
            s.ap_ie_len = ap_rsn_ie.len;
        }
        return s;
    }

    /// Forget the keys (on leaving the network, or before the struct
    /// is dropped).
    pub fn wipe(s: *Supplicant) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&s.ptk));
        std.crypto.secureZero(u8, &s.pmk);
        s.have_ptk = false;
        s.state = .start;
    }

    /// One EAPOL frame from the access point (from its 802.1X header;
    /// the Ethernet header is the driver's). `fresh` is 32 random
    /// bytes, used as this station's nonce if the frame starts a
    /// handshake: never the same twice. The reply is written to `out`.
    pub fn input(s: *Supplicant, frame: []const u8, fresh: *const [nonce_len]u8, out: *[reply_max]u8) Error!Step {
        if (frame.len < o_data or frame[o_type] != 3 or frame[o_desc] != 2) return Error.NotForUs;
        const body_len: usize = std.mem.readInt(u16, frame[o_len..][0..2], .big);
        if (body_len + 4 > frame.len or body_len + 4 < o_data) return Error.NotForUs;
        const f = frame[0 .. body_len + 4];
        const info = std.mem.readInt(u16, f[o_info..][0..2], .big);
        // Version 2: HMAC-SHA1 for the check, the AES key wrap for the
        // data. 1 is TKIP's (RC4 and MD5), 3 the SHA-256 management's.
        if (info & info_ver_mask != 2) return Error.Unsupported;
        if (info & (info_request | info_error) != 0 or info & info_ack == 0) return Error.NotForUs;
        const data_len: usize = std.mem.readInt(u16, f[o_datalen..][0..2], .big);
        if (o_data + data_len > f.len) return Error.NotForUs;
        const data = f[o_data .. o_data + data_len];
        const replay = std.mem.readInt(u64, f[o_replay..][0..8], .big);

        if (info & info_pairwise != 0 and info & info_mic == 0) {
            // Message 1 of 4: the access point's nonce, unchecked (no
            // key exists to check it with). A repeat of the counter is
            // allowed here alone: the access point sends message 1
            // again when message 2 was lost.
            if (s.replay) |last| {
                if (replay < last) return Error.Replay;
            }
            s.anonce = f[o_nonce..][0..nonce_len].*;
            s.snonce = fresh.*;
            s.ptk = derivePtk(&s.pmk, &s.aa, &s.spa, &s.anonce, &s.snonce);
            s.have_ptk = true;
            s.state = .sent_two;
            const reply = s.build(out, info_pairwise | info_mic, replay, &s.snonce, &rsn_ie);
            return .{ .reply = reply };
        }

        // Everything else is checked: by the key the nonces made.
        if (!s.have_ptk) return Error.OutOfOrder;
        if (info & info_mic == 0) return Error.NotForUs;
        if (!micOk(&s.ptk.kck, f)) return Error.BadMic;
        if (s.replay) |last| {
            if (replay <= last) return Error.Replay;
        }

        if (info & info_pairwise != 0) {
            // Message 3 of 4.
            if (s.state == .start) return Error.OutOfOrder;
            if (!std.mem.eql(u8, f[o_nonce..][0..nonce_len], &s.anonce)) return Error.NonceChanged;
            if (info & info_encrypted == 0 or info & info_install == 0) return Error.Unsupported;
            var plain: [256]u8 = undefined;
            const kd = unwrap(&s.ptk.kek, data, &plain) orelse return Error.BadKeyData;
            if (s.ap_ie_len != 0) {
                const sent = findElement(kd, 0x30) orelse return Error.ElementChanged;
                if (!std.mem.eql(u8, sent, s.ap_ie[0..s.ap_ie_len])) return Error.ElementChanged;
            }
            var group = findGtk(kd) orelse return Error.BadKeyData;
            group.rsc = f[o_rsc..][0..6].*;
            s.replay = replay;
            s.state = .complete;
            const reply = s.build(out, info_pairwise | info_mic | info_secure, replay, null, &.{});
            return .{ .reply = reply, .pairwise = s.ptk.tk, .group = group, .done = true };
        }

        // The group key handshake, message 1 of 2: a new group key.
        if (s.state != .complete) return Error.OutOfOrder;
        if (info & info_encrypted == 0) return Error.Unsupported;
        var plain: [256]u8 = undefined;
        const kd = unwrap(&s.ptk.kek, data, &plain) orelse return Error.BadKeyData;
        var group = findGtk(kd) orelse return Error.BadKeyData;
        group.rsc = f[o_rsc..][0..6].*;
        s.replay = replay;
        const reply = s.build(out, info_mic | info_secure, replay, null, &.{});
        return .{ .reply = reply, .group = group };
    }

    /// An EAPOL-Key frame from this station, its check filled in.
    fn build(s: *const Supplicant, out: *[reply_max]u8, info: u16, replay: u64, nonce: ?*const [nonce_len]u8, data: []const u8) []const u8 {
        const total = o_data + data.len;
        @memset(out[0..total], 0);
        out[o_ver] = 1; // 802.1X-2001, what every access point takes
        out[o_type] = 3;
        std.mem.writeInt(u16, out[o_len..][0..2], @intCast(total - 4), .big);
        out[o_desc] = 2;
        std.mem.writeInt(u16, out[o_info..][0..2], info | 2, .big);
        std.mem.writeInt(u64, out[o_replay..][0..8], replay, .big);
        if (nonce) |n| @memcpy(out[o_nonce..][0..nonce_len], n);
        std.mem.writeInt(u16, out[o_datalen..][0..2], @intCast(data.len), .big);
        @memcpy(out[o_data..][0..data.len], data);
        var mac: [HmacSha1.mac_length]u8 = undefined;
        HmacSha1.create(&mac, out[0..total], &s.ptk.kck);
        @memcpy(out[o_mic..][0..16], mac[0..16]);
        return out[0..total];
    }
};

/// The frame's check: HMAC-SHA1 under the confirmation key over the
/// frame with the check's own field zero, its first 16 bytes.
fn micOk(kck: *const [16]u8, f: []const u8) bool {
    var h = HmacSha1.init(kck);
    h.update(f[0..o_mic]);
    h.update(&@as([16]u8, @splat(0)));
    h.update(f[o_mic + 16 ..]);
    var mac: [HmacSha1.mac_length]u8 = undefined;
    h.final(&mac);
    return std.crypto.timing_safe.eql([16]u8, mac[0..16].*, f[o_mic..][0..16].*);
}

/// The pairwise transient key (802.11-2012 11.6.1.3): the PRF over the
/// two addresses and the two nonces, each pair lower first, cut into
/// the confirmation key, the encryption key and the temporal key.
fn derivePtk(pmk: *const [pmk_len]u8, aa: *const [6]u8, spa: *const [6]u8, anonce: *const [nonce_len]u8, snonce: *const [nonce_len]u8) Ptk {
    var data: [12 + 2 * nonce_len]u8 = undefined;
    const aa_first = std.mem.order(u8, aa, spa) == .lt;
    @memcpy(data[0..6], if (aa_first) aa else spa);
    @memcpy(data[6..12], if (aa_first) spa else aa);
    const an_first = std.mem.order(u8, anonce, snonce) == .lt;
    @memcpy(data[12..][0..nonce_len], if (an_first) anonce else snonce);
    @memcpy(data[12 + nonce_len ..][0..nonce_len], if (an_first) snonce else anonce);
    var raw: [60]u8 = undefined;
    prf(pmk, "Pairwise key expansion", &data, &raw);
    defer std.crypto.secureZero(u8, &raw);
    return .{ .kck = raw[0..16].*, .kek = raw[16..32].*, .tk = raw[32..48].* };
}

/// 802.11's PRF (11.6.1.2): HMAC-SHA1 over label, a zero byte, the
/// data and a counter byte, for as many blocks as `out` needs.
fn prf(key: []const u8, label: []const u8, data: []const u8, out: []u8) void {
    var at: usize = 0;
    var counter: u8 = 0;
    while (at < out.len) : (counter += 1) {
        var h = HmacSha1.init(key);
        h.update(label);
        h.update(&[_]u8{0});
        h.update(data);
        h.update(&[_]u8{counter});
        var block: [HmacSha1.mac_length]u8 = undefined;
        h.final(&block);
        const n = @min(block.len, out.len - at);
        @memcpy(out[at..][0..n], block[0..n]);
        at += n;
    }
}

/// RFC 3394's unwrap with the default initial value. Null when the
/// length is wrong or the integrity value does not come out.
fn unwrap(kek: *const [16]u8, wrapped: []const u8, out: *[256]u8) ?[]const u8 {
    if (wrapped.len < 24 or wrapped.len % 8 != 0 or wrapped.len - 8 > out.len) return null;
    const n = wrapped.len / 8 - 1;
    const aes = Aes128.initDec(kek.*);
    var a: [8]u8 = wrapped[0..8].*;
    @memcpy(out[0 .. n * 8], wrapped[8..]);
    var j: usize = 6;
    while (j > 0) {
        j -= 1;
        var i: usize = n;
        while (i > 0) : (i -= 1) {
            var block: [16]u8 = undefined;
            const t: u64 = @intCast(n * j + i);
            std.mem.writeInt(u64, block[0..8], std.mem.readInt(u64, &a, .big) ^ t, .big);
            @memcpy(block[8..], out[(i - 1) * 8 ..][0..8]);
            var plain: [16]u8 = undefined;
            aes.decrypt(&plain, &block);
            a = plain[0..8].*;
            @memcpy(out[(i - 1) * 8 ..][0..8], plain[8..]);
        }
    }
    if (!std.mem.eql(u8, &a, &@as([8]u8, @splat(0xa6)))) return null;
    return out[0 .. n * 8];
}

/// The element with this id in a run of elements, whole.
fn findElement(kd: []const u8, id: u8) ?[]const u8 {
    var at: usize = 0;
    while (at + 2 <= kd.len) {
        const len: usize = kd[at + 1];
        // Padding: 0xdd and then zeros to the end.
        if (kd[at] == 0xdd and len == 0) return null;
        if (at + 2 + len > kd.len) return null;
        if (kd[at] == id) return kd[at .. at + 2 + len];
        at += 2 + len;
    }
    return null;
}

/// The group key among the key data: the element 0xdd whose selector
/// is 00-0F-AC 1, then the key id byte, a reserved byte and the key.
fn findGtk(kd: []const u8) ?GroupKey {
    var at: usize = 0;
    while (at + 2 <= kd.len) {
        const len: usize = kd[at + 1];
        if (kd[at] == 0xdd and len == 0) return null;
        if (at + 2 + len > kd.len) return null;
        const body = kd[at + 2 .. at + 2 + len];
        if (kd[at] == 0xdd and body.len >= 6 and body[0] == 0x00 and body[1] == 0x0f and body[2] == 0xac and body[3] == 1) {
            const key = body[6..];
            // CCMP's key is 16 bytes; another length is another cipher.
            if (key.len != 16) return null;
            const index: u2 = @truncate(body[4] & 0x3);
            if (index == 0) return null;
            return .{ .key = key[0..16].*, .index = index, .rsc = @splat(0) };
        }
        at += 2 + len;
    }
    return null;
}

// ------------------------------------------------------------- tests
// The vectors below are the access point's side of one handshake,
// made by tools/wpa-vectors.py: Python's hashlib and hmac and openssl's
// AES, none of this file's code. The first key is also what
// wpa_passphrase(8) prints, and the second is the standard's own
// example (802.11-2012 M.4.1).
pub const ref_pmk = "944d8262a1cff366d698e27ff6ea361bc16dfaef23764d3f8f3c9b59a9fb72ba";
const ref_pmk_ieee = "f42c6fc52df0ebef9ebb4b90b38a5f902e83fe1b135a70e23aed762e9710a12e";
pub const ref_tk = "2c1790c12350e305d5ebdd133e13c979";
pub const ref_m1 = "0203005f02008a00100000000000000001404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
pub const ref_m2 = "0103007502010a00000000000000000001a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebf0000000000000000000000000000000000000000000000000000000000000000a16020ce99868a58ab50ba572f18c84d001630140100000fac040100000fac040100000fac020000";
pub const ref_m3 = "020300970213ca00100000000000000002404142434445464748494a4b4c4d4e4f505152535455565758595a5b5c5d5e5f0000000000000000000000000000000009070503010000000000000000000000d6890c50ae002526f3ee36070a694b98003893669495c21795d00387acefcdf2abe06d44a9d98c7f58f0634b7cd4e0799376d60268e42acc41cff1194686ba109d0fa8a8752c44ad2292";
pub const ref_m4 = "0103005f02030a0000000000000000000200000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000469fe52fc79fed4edd77c18de75d8b680000";
pub const ref_g1 = "0203007f02138200100000000000000003000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000007bb807475ecf1445a45a47fc90a0ddb00020a5d184e0825f42dbece3bb4908724752056d659928c59224e14b2d671081e181";
pub const ref_g2 = "0103005f0203020000000000000000000300000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000fcfacd58be026662e12130e072a506340000";
pub const ref_ap_rsn = "30140100000fac040100000fac040100000fac020c00";

pub fn unhex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}

pub const t_spa = [_]u8{ 0x2c, 0xcf, 0x67, 0x01, 0x02, 0x03 };
pub const t_aa = [_]u8{ 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0x01 };
pub const t_snonce: [32]u8 = blk: {
    var n: [32]u8 = undefined;
    for (&n, 0..) |*b, i| b.* = 0xa0 + @as(u8, @intCast(i));
    break :blk n;
};
const testing = std.testing;

test "the key from a passphrase is the standard's and wpa_passphrase's" {
    try testing.expectEqualSlices(u8, &unhex(ref_pmk_ieee), &pmkFromPassphrase("password", "IEEE").?);
    try testing.expectEqualSlices(u8, &unhex(ref_pmk), &pmkFromPassphrase("correct horse battery", "moss-test-ap").?);
    try testing.expect(pmkFromPassphrase("short", "x") == null);
    try testing.expect(pmkFromPassphrase("long enough", "") == null);
}

test "the four messages and a new group key, against the reference access point" {
    const ap_ie = unhex(ref_ap_rsn);
    var s = Supplicant.init(unhex(ref_pmk), t_spa, t_aa, &ap_ie);
    var out: [reply_max]u8 = undefined;

    // 1 -> 2: our nonce and our element, checked under the new key.
    const one = try s.input(&unhex(ref_m1), &t_snonce, &out);
    try testing.expectEqualSlices(u8, &unhex(ref_m2), one.reply);
    try testing.expect(one.pairwise == null and one.group == null and !one.done);

    // Message 1 again (our answer was lost): answered again, the same.
    const again = try s.input(&unhex(ref_m1), &t_snonce, &out);
    try testing.expectEqualSlices(u8, &unhex(ref_m2), again.reply);

    // 3 -> 4: both keys, and the count the group key has reached.
    const three = try s.input(&unhex(ref_m3), &t_snonce, &out);
    try testing.expectEqualSlices(u8, &unhex(ref_m4), three.reply);
    try testing.expect(three.done);
    try testing.expectEqualSlices(u8, &unhex(ref_tk), &three.pairwise.?);
    const g = three.group.?;
    try testing.expectEqual(@as(u2, 1), g.index);
    for (g.key, 0..) |b, i| try testing.expectEqual(@as(u8, 0x10 + @as(u8, @intCast(i))), b);
    try testing.expectEqualSlices(u8, &.{ 9, 7, 5, 3, 1, 0 }, &g.rsc);

    // Message 3 replayed is refused; nothing is installed twice.
    try testing.expectError(Error.Replay, s.input(&unhex(ref_m3), &t_snonce, &out));

    // A new group key.
    const rekey = try s.input(&unhex(ref_g1), &t_snonce, &out);
    try testing.expectEqualSlices(u8, &unhex(ref_g2), rekey.reply);
    try testing.expect(rekey.pairwise == null and !rekey.done);
    try testing.expectEqual(@as(u2, 2), rekey.group.?.index);
    try testing.expectEqual(@as(u8, 0x70), rekey.group.?.key[0]);
    try testing.expectError(Error.Replay, s.input(&unhex(ref_g1), &t_snonce, &out));
}

test "the wrong passphrase, a forgery and a changed element are refused" {
    var out: [reply_max]u8 = undefined;
    const ap_ie = unhex(ref_ap_rsn);

    // The wrong passphrase: message 3's check fails; no key comes out.
    var wrong = Supplicant.init(pmkFromPassphrase("correct horse batterx", "moss-test-ap").?, t_spa, t_aa, &ap_ie);
    _ = try wrong.input(&unhex(ref_m1), &t_snonce, &out);
    try testing.expectError(Error.BadMic, wrong.input(&unhex(ref_m3), &t_snonce, &out));

    // Message 3 before message 1.
    var early = Supplicant.init(unhex(ref_pmk), t_spa, t_aa, &ap_ie);
    try testing.expectError(Error.OutOfOrder, early.input(&unhex(ref_m3), &t_snonce, &out));

    // Any one bit of message 3 changed.
    var m3 = unhex(ref_m3);
    for ([_]usize{ 6, 12, 20, 70, 85, 100, m3.len - 1 }) |at| {
        var s = Supplicant.init(unhex(ref_pmk), t_spa, t_aa, &ap_ie);
        _ = try s.input(&unhex(ref_m1), &t_snonce, &out);
        m3[at] ^= 0x10;
        try testing.expect(std.meta.isError(s.input(&m3, &t_snonce, &out)));
        m3[at] ^= 0x10;
        _ = try s.input(&m3, &t_snonce, &out);
    }

    // The network announced one element and the handshake carries
    // another: something between changed what was offered.
    var other = ap_ie;
    other[other.len - 2] = 0;
    var down = Supplicant.init(unhex(ref_pmk), t_spa, t_aa, &other);
    _ = try down.input(&unhex(ref_m1), &t_snonce, &out);
    try testing.expectError(Error.ElementChanged, down.input(&unhex(ref_m3), &t_snonce, &out));

    // TKIP's descriptor, a frame cut short, and not a key frame at all.
    var tkip = unhex(ref_m1);
    tkip[6] = (tkip[6] & 0xf8) | 1;
    var s = Supplicant.init(unhex(ref_pmk), t_spa, t_aa, &ap_ie);
    try testing.expectError(Error.Unsupported, s.input(&tkip, &t_snonce, &out));
    try testing.expectError(Error.NotForUs, s.input(unhex(ref_m1)[0..60], &t_snonce, &out));
    try testing.expectError(Error.NotForUs, s.input(&[_]u8{ 2, 0, 0, 0 }, &t_snonce, &out));
}

test "what a network's element says of it" {
    const ours = Network.parse(&rsn_ie).?;
    try testing.expect(ours.usable());
    const ap = Network.parse(&unhex(ref_ap_rsn)).?;
    try testing.expect(ap.usable());
    // Management frame protection required (capabilities bit 6).
    var must = unhex(ref_ap_rsn);
    must[must.len - 2] |= 0x40;
    try testing.expect(Network.parse(&must).?.mfp_required);
    try testing.expect(!Network.parse(&must).?.usable());
    // TKIP only; 802.1X only; WPA3 only (SAE, 00-0F-AC 8).
    var tkip = rsn_ie;
    tkip[13] = 2;
    try testing.expect(!Network.parse(&tkip).?.usable());
    var eap = rsn_ie;
    eap[19] = 1;
    try testing.expect(!Network.parse(&eap).?.usable());
    var sae = rsn_ie;
    sae[19] = 8;
    try testing.expect(!Network.parse(&sae).?.usable());
    // Cut short, and not an RSN element.
    try testing.expect(Network.parse(rsn_ie[0..12]) == null);
    try testing.expect(Network.parse(&[_]u8{ 0xdd, 2, 0, 0 }) == null);
}
