//! Byte order, checksums and the log line.
//! Part of the network service (`../net.zig`).

const std = @import("std");
const usys = @import("../usys.zig");

pub fn be16(b: []const u8) u16 {
    return (@as(u16, b[0]) << 8) | b[1];
}

pub fn be32(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
}

pub fn pbe16(b: []u8, v: u16) void {
    b[0] = @truncate(v >> 8);
    b[1] = @truncate(v);
}

pub fn pbe32(b: []u8, v: u32) void {
    b[0] = @truncate(v >> 24);
    b[1] = @truncate(v >> 16);
    b[2] = @truncate(v >> 8);
    b[3] = @truncate(v);
}

pub fn partial(data: []const u8, initial: u32) u32 {
    var sum = initial;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        sum += (@as(u32, data[i]) << 8) | data[i + 1];
    }
    if (i < data.len) sum += @as(u32, data[i]) << 8;
    return sum;
}

pub fn fold(sum_in: u32) u16 {
    var sum = sum_in;
    while (sum >> 16 != 0) sum = (sum & 0xffff) + (sum >> 16);
    return @intCast(~sum & 0xffff);
}

pub fn csum(data: []const u8, initial: u32) u16 {
    return fold(partial(data, initial));
}

pub var glog: u64 = 0;

pub fn logf(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var l: [128]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&l, fmt, args) catch "netsvc: (log too long)");
}

/// The same line, said whatever the level: something failed or was refused.
pub fn warnf(comptime fmt: []const u8, args: anytype) void {
    var l: [128]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&l, fmt, args) catch "netsvc: (log too long)");
}
