//! Who the browser says it is: one string, sent with every request
//! (`User-Agent`) and read by a page's scripts (`navigator.userAgent`).
//! Until 2026-12-15 those were two strings (`moss/0.0 (webpage)` on the
//! wire, `Mozilla/5.0 (moss) moss/0.1` to scripts). It is moss's own,
//! in the shape sites parse (`Mozilla/5.0 (system) Product/version`):
//! it does not claim another browser's engine, so a site that sniffs
//! sends what it keeps for a browser it does not know.

const builtin = @import("builtin");

pub const user_agent = "Mozilla/5.0 (moss; " ++ @tagName(builtin.cpu.arch) ++ ") Moss/0.1";

test "agent: the conventional shape, and moss's own" {
    const std = @import("std");
    try std.testing.expect(std.mem.startsWith(u8, user_agent, "Mozilla/5.0 (moss; "));
    try std.testing.expect(std.mem.endsWith(u8, user_agent, ") Moss/0.1"));
    for ([_][]const u8{ "Chrome", "Gecko", "AppleWebKit", "Firefox", "Safari" }) |other| try std.testing.expect(std.mem.indexOf(u8, user_agent, other) == null);
}
