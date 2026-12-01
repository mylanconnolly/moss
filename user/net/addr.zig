//! Addresses: the 128-bit form every address takes here, and v4 inside it.
//! Part of the network service (`../net.zig`).

const util = @import("util.zig");

pub const Addr = [16]u8;

pub fn fromWords(hi: u64, lo: u64) Addr {
    var a: Addr = undefined;
    for (0..8) |i| a[i] = @truncate(hi >> @intCast(56 - i * 8));
    for (0..8) |i| a[8 + i] = @truncate(lo >> @intCast(56 - i * 8));
    return a;
}

pub fn eq(a: Addr, b: Addr) bool {
    for (a, b) |x, y| {
        if (x != y) return false;
    }
    return true;
}

pub fn isZero(a: Addr) bool {
    for (a) |x| if (x != 0) return false;
    return true;
}

pub fn isV4Mapped(a: Addr) bool {
    for (0..10) |i| {
        if (a[i] != 0) return false;
    }
    return a[10] == 0xff and a[11] == 0xff;
}

pub fn v4Of(a: Addr) u32 {
    return util.be32(a[12..16]);
}

pub fn v4Addr(v4: u32) Addr {
    var a: Addr = @splat(0);
    a[10] = 0xff;
    a[11] = 0xff;
    util.pbe32(a[12..16], v4);
    return a;
}

pub fn prefixMask4(prefix: u8) u32 {
    if (prefix == 0) return 0;
    if (prefix >= 32) return 0xffff_ffff;
    return @as(u32, 0xffff_ffff) << @intCast(32 - @as(u32, prefix));
}

/// Do two v6 addresses share their first `prefix` bits?
pub fn samePrefix6(a: Addr, b: Addr, prefix: u8) bool {
    var bits: usize = prefix;
    var i: usize = 0;
    while (bits >= 8) : (bits -= 8) {
        if (a[i] != b[i]) return false;
        i += 1;
    }
    if (bits == 0) return true;
    const mask: u8 = @as(u8, 0xff) << @intCast(8 - bits);
    return (a[i] & mask) == (b[i] & mask);
}
