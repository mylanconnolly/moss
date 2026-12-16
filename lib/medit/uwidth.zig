//! Character cell widths for the Editor: since 2026-12-16 the system's
//! one width model (`lib/grapheme.zig`, UAX #29 clusters and UAX #11
//! widths from the Unicode tables), which the Terminal and the shell's
//! line editor use too. Upstream medit's hand-written subset of ranges
//! is gone: it disagreed with the Terminal's widths for every range it
//! left out.

const std = @import("std");
const grapheme = @import("../grapheme.zig");

/// Whether `cp` takes no cell of its own (a mark, a joiner, a selector).
pub fn isZeroWidth(cp: u21) bool {
    return grapheme.cpWidth(cp) == 0;
}

/// Cells one code point occupies alone (0, 1, or 2).
pub fn cellWidth(cp: u21) usize {
    return grapheme.cpWidth(cp);
}

/// Cells a cluster (its UTF-8 bytes) occupies: 1 or 2 (0 for a control).
pub fn clusterWidth(cluster: []const u8) usize {
    return grapheme.clusterWidth(cluster);
}

test "widths" {
    try std.testing.expectEqual(@as(usize, 1), cellWidth('a'));
    try std.testing.expectEqual(@as(usize, 2), cellWidth(0x4F60)); // 你
    try std.testing.expectEqual(@as(usize, 2), cellWidth(0x1F600)); // 😀
    try std.testing.expectEqual(@as(usize, 0), cellWidth(0x0301)); // combining acute
    try std.testing.expectEqual(@as(usize, 0), cellWidth(0xFE0F)); // VS16
    try std.testing.expectEqual(@as(usize, 1), cellWidth(0x00E9)); // é precomposed
    try std.testing.expectEqual(@as(usize, 2), clusterWidth("\xe2\x9d\xa4\xef\xb8\x8f")); // ❤️
}
