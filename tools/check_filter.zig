//! Shared build/run selection: a base name includes its suffixed rows
//! (`+rs`, the ReleaseSafe kernel; `+gicv2`, the GICv2 machine; `+1x`,
//! the Pi's 1.0x text on 1920x1080; `+6g`,
//! RAM past 4 GB); an
//! explicit suffixed name selects only that row.
const std = @import("std");

pub fn selected(only: ?[]const u8, label: []const u8) bool {
    const list = only orelse return true;
    const base = baseName(label);
    var names = std.mem.splitScalar(u8, list, ',');
    while (names.next()) |entry| {
        const name = std.mem.trim(u8, entry, " ");
        if (std.mem.eql(u8, name, label) or std.mem.eql(u8, name, base)) return true;
    }
    return false;
}

/// A row's drill: its label without the `+suffix`.
pub fn baseName(label: []const u8) []const u8 {
    return label[0 .. std.mem.indexOfScalar(u8, label, '+') orelse label.len];
}

test "base names include ReleaseSafe, explicit rows and prefixes stay exact" {
    try std.testing.expect(selected(null, "ipc+rs"));
    try std.testing.expect(selected("gui,ipc", "gui"));
    try std.testing.expect(selected("gui,ipc", "ipc+rs"));
    try std.testing.expect(selected("gui, ipc ", "ipc+rs"));
    try std.testing.expect(selected("fs+rs", "fs+rs"));
    try std.testing.expect(!selected("fs+rs", "fs"));
    try std.testing.expect(!selected("gui", "guilogin"));
    try std.testing.expect(!selected("ipc", "domain+rs"));
    try std.testing.expect(!selected("", "panic"));
    try std.testing.expect(selected("blk", "blk+gicv2"));
    try std.testing.expect(selected("blk+gicv2", "blk+gicv2"));
    try std.testing.expect(!selected("blk+gicv2", "blk"));
    try std.testing.expect(!selected("blk+rs", "blk+gicv2"));
}
