//! size: how a count of bytes is written for a person, and read back.
//!
//! One place, so that Files, Software Update, Activity, a download's
//! progress, the shell and the log (the kernel's lines too, which is
//! why this is in `shared`) say the same size the same way. Until
//! 2026-12-10 each wrote its own: Files said a 100 GB disk had
//! "104857600 KB available".
//!
//! The units are the binary ones under their common names (1 KB is
//! 1024 bytes), as `df`, the unit files' `8mb` and every budget in the
//! system already count. A size is written with the largest unit that
//! leaves it at 1 or more, to three figures at most: one decimal place
//! below 100, none from 100 up, and no `.0`.
//!
//!     0 B   512 B   1 KB   1.5 KB   53.4 MB   100 GB   931 GB   1.8 TB
//!
//! Rounded to the nearest, never down to a smaller-looking truth and
//! never to `1024 KB`: what rounds up to the next unit is written in it.

const std = @import("std");

const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB", "PB", "EB" };

/// The longest answer is `1023 KB` and its like: 7 bytes.
pub const max_len = 8;

/// `bytes` as a person reads it, written into `buf`.
pub fn format(buf: *[max_len]u8, bytes: u64) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch unreachable;
    var unit: usize = 1;
    while (unit + 1 < units.len and (bytes >> @intCast(10 * (unit + 1))) != 0) unit += 1;
    while (true) {
        const one: u128 = @as(u128, 1) << @intCast(10 * unit);
        // Tenths of the unit, to the nearest.
        const tenths: u128 = (@as(u128, bytes) * 10 + one / 2) / one;
        if (tenths < 1000) {
            if (tenths % 10 == 0) return std.fmt.bufPrint(buf, "{d} {s}", .{ tenths / 10, units[unit] }) catch unreachable;
            return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, units[unit] }) catch unreachable;
        }
        const whole: u128 = (@as(u128, bytes) + one / 2) / one;
        if (whole < 1024 or unit + 1 == units.len) return std.fmt.bufPrint(buf, "{d} {s}", .{ whole, units[unit] }) catch unreachable;
        unit += 1; // 1023.6 KB is 1 MB
    }
}

/// A size as an argument to a formatted line: `{f}` with `fmt(bytes)`.
///
///     log.info("pmem: {f} free of {f}", .{ size.fmt(free), size.fmt(total) });
pub const Fmt = struct {
    bytes: u64,

    pub fn format(self: Fmt, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [max_len]u8 = undefined;
        try w.writeAll(size_format(&buf, self.bytes));
    }
};

pub fn fmt(bytes: u64) Fmt {
    return .{ .bytes = bytes };
}

const size_format = format;

/// The same, in memory of the caller's choosing.
pub fn alloc(a: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    var buf: [max_len]u8 = undefined;
    return a.dupe(u8, format(&buf, bytes));
}

/// A size a person typed, in KB: `20gb`, `500 MB`, `4096kb`, or a bare
/// number of bytes. Empty, `0` and `none` are 0, which is "no limit"
/// wherever a limit is asked for. Null when it is not a size.
pub fn parseKb(text: []const u8) ?u64 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0 or std.ascii.eqlIgnoreCase(t, "none")) return 0;
    var digits: usize = 0;
    while (digits < t.len and t[digits] >= '0' and t[digits] <= '9') digits += 1;
    if (digits == 0) return null;
    const n = std.fmt.parseInt(u64, t[0..digits], 10) catch return null;
    const unit = std.mem.trim(u8, t[digits..], " ");
    const shift: u6 = if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "b")) 0 else if (std.ascii.eqlIgnoreCase(unit, "kb")) 10 else if (std.ascii.eqlIgnoreCase(unit, "mb")) 20 else if (std.ascii.eqlIgnoreCase(unit, "gb")) 30 else if (std.ascii.eqlIgnoreCase(unit, "tb")) 40 else return null;
    const bytes = std.math.shlExact(u64, n, shift) catch return null;
    return bytes >> 10;
}

test "format: the largest unit, three figures, to the nearest" {
    var b: [max_len]u8 = undefined;
    const cases = [_]struct { n: u64, s: []const u8 }{
        .{ .n = 0, .s = "0 B" },
        .{ .n = 1, .s = "1 B" },
        .{ .n = 1023, .s = "1023 B" },
        .{ .n = 1024, .s = "1 KB" },
        .{ .n = 1536, .s = "1.5 KB" },
        .{ .n = 1075, .s = "1 KB" }, // 1.0498: not 1.1
        .{ .n = 1076, .s = "1.1 KB" }, // 1.0508
        .{ .n = 8144 << 10, .s = "8 MB" }, // what the Pi's Files said as 8144 KB
        .{ .n = 53958320, .s = "51.5 MB" },
        .{ .n = 100 << 20, .s = "100 MB" },
        .{ .n = (100 << 20) + (300 << 10), .s = "100 MB" },
        .{ .n = 999 << 20, .s = "999 MB" },
        .{ .n = 1023 << 20, .s = "1023 MB" },
        .{ .n = (1024 << 20) - 1, .s = "1 GB" }, // not 1024 MB
        .{ .n = 104857600 << 10, .s = "100 GB" },
        .{ .n = 1_000_000_000_000, .s = "931 GB" },
        .{ .n = 2_000_000_000_000, .s = "1.8 TB" },
        .{ .n = std.math.maxInt(u64), .s = "16 EB" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c.s, format(&b, c.n));
    // Nothing outgrows the buffer, at any power of two or beside one.
    for (0..64) |bit| {
        const n = @as(u64, 1) << @intCast(bit);
        for ([_]u64{ n -| 1, n, n +| 1, n +| n / 2 }) |v| try std.testing.expect(format(&b, v).len <= max_len);
    }
}

test "fmt: a size in a formatted line" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("pmem: 3.9 GB free of 4 GB", try std.fmt.bufPrint(&b, "pmem: {f} free of {f}", .{ fmt(4190000000), fmt(4 << 30) }));
}

test "parseKb: the sizes a person types" {
    try std.testing.expectEqual(@as(?u64, 20 << 20), parseKb("20gb"));
    try std.testing.expectEqual(@as(?u64, 500 << 10), parseKb(" 500 MB "));
    try std.testing.expectEqual(@as(?u64, 4096), parseKb("4096kb"));
    try std.testing.expectEqual(@as(?u64, 1), parseKb("1024"));
    try std.testing.expectEqual(@as(?u64, 0), parseKb(""));
    try std.testing.expectEqual(@as(?u64, 0), parseKb("none"));
    try std.testing.expectEqual(@as(?u64, null), parseKb("lots"));
    try std.testing.expectEqual(@as(?u64, null), parseKb("20 parsecs"));
    try std.testing.expectEqual(@as(?u64, null), parseKb("99999999999tb"));
}
