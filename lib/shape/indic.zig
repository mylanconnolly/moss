//! The Brahmic shapers (stage D).
const shape = @import("../shape.zig");
const Shaping = shape.Shaping;

pub fn preNormalize(s: *Shaping) void {
    _ = s;
}
pub fn decompose(s: *Shaping, cp: u32, out: *[8]u32, n: *usize) bool {
    _ = s;
    _ = cp;
    _ = out;
    _ = n;
    return false;
}
pub fn compose(s: *Shaping, a: u32, b: u32) ?u32 {
    _ = s;
    _ = a;
    _ = b;
    return null;
}
pub fn collectIndic(s: *Shaping) void {
    _ = s;
}
pub fn collectKhmer(s: *Shaping) void {
    _ = s;
}
pub fn collectMyanmar(s: *Shaping) void {
    _ = s;
}
pub fn collectUse(s: *Shaping) void {
    _ = s;
}
pub fn setupMasks(s: *Shaping) void {
    _ = s;
}
