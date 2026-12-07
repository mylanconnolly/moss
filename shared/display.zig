//! Output modes offered by the current virtual GPU backend. Hardware drivers
//! will supply their own validated timing catalog behind the same output API.
const std = @import("std");
pub const max_w = 1920;
pub const max_h = 1200;
pub const max_pages = (max_w * max_h * 4 + 4095) / 4096;
pub const Mode = struct { w: u32, h: u32 };
pub const modes = [_]Mode{ .{ .w = 1024, .h = 768 }, .{ .w = 1280, .h = 720 }, .{ .w = 1280, .h = 800 }, .{ .w = 1280, .h = 1024 }, .{ .w = 1600, .h = 900 }, .{ .w = 1920, .h = 1080 }, .{ .w = 1920, .h = 1200 } };
pub fn valid(w: u32, h: u32) bool {
    return w >= 1024 and h >= 720 and w <= max_w and h <= max_h;
}
/// A pixel as the display service keeps it (blue in the low byte,
/// then green, then red) as the sixteen bits of a 5-6-5 frame buffer.
pub fn rgb565(word: u32) u16 {
    const r: u16 = @truncate(word >> 19 & 0x1f);
    const g: u16 = @truncate(word >> 10 & 0x3f);
    const b: u16 = @truncate(word >> 3 & 0x1f);
    return r << 11 | g << 5 | b;
}
test "a pixel in sixteen bits" {
    try std.testing.expectEqual(@as(u16, 0xffff), rgb565(0x00ff_ffff));
    try std.testing.expectEqual(@as(u16, 0xf800), rgb565(0x00ff_0000));
    try std.testing.expectEqual(@as(u16, 0x07e0), rgb565(0x0000_ff00));
    try std.testing.expectEqual(@as(u16, 0x001f), rgb565(0xff00_00ff));
    try std.testing.expectEqual(@as(u16, 0x34d9), rgb565(0x0033_99cc));
}
pub fn offered(w: u32, h: u32, preferred: Mode) bool {
    if (!valid(w, h)) return false;
    if (w == preferred.w and h == preferred.h) return true;
    for (modes) |m| if (m.w == w and m.h == h) return true;
    return false;
}
test "output modes respect backing limits and reject arbitrary requests" {
    const preferred: Mode = .{ .w = 1366, .h = 768 };
    for (modes) |m| {
        try std.testing.expect(offered(m.w, m.h, preferred));
        try std.testing.expect((@as(usize, m.w) * m.h * 4 + 4095) / 4096 <= max_pages);
    }
    try std.testing.expect(offered(1366, 768, preferred));
    try std.testing.expect(!offered(1000, 800, preferred));
    try std.testing.expect(!offered(3840, 2160, .{ .w = 3840, .h = 2160 }));
}
