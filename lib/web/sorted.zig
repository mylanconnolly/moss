//! A stable sort for the engine's small lists.
//!
//! `std.mem.sort` is a block sort that declares a 512-element scratch
//! array on its stack, and a safe build fills an undefined array with
//! 0xAA on every call. For a flex container's items (a large struct)
//! that fill was 5% of a heavy page's whole load, to sort lists of two
//! to ten things (the native profiler, 2026-12-19). Short lists are
//! sorted by insertion, which is stable, needs no scratch, and is the
//! faster sort at these lengths anyway; long ones go to the block sort
//! as before.

const std = @import("std");

/// Lists up to this long are sorted by insertion.
pub const short = 24;

/// Sort `items` in place, stably: equal elements keep their order.
pub fn stable(comptime T: type, items: []T, context: anytype, comptime lessThan: fn (@TypeOf(context), T, T) bool) void {
    if (items.len < 2) return;
    if (items.len <= short) return std.sort.insertion(T, items, context, lessThan);
    std.mem.sort(T, items, context, lessThan);
}

test "sorted: stable at both lengths, and the same as the block sort" {
    const P = struct { k: u8, i: u16 };
    const lt = struct {
        fn f(_: void, a: P, b: P) bool {
            return a.k < b.k;
        }
    }.f;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    for ([_]usize{ 0, 1, 2, 7, short, short + 1, 200 }) |n| {
        var a: [200]P = undefined;
        var b: [200]P = undefined;
        for (a[0..n], 0..) |*p, i| p.* = .{ .k = r.int(u8) % 5, .i = @intCast(i) };
        @memcpy(b[0..n], a[0..n]);
        stable(P, a[0..n], {}, lt);
        std.mem.sort(P, b[0..n], {}, lt);
        for (a[0..n], b[0..n]) |x, y| try std.testing.expect(x.k == y.k and x.i == y.i);
        for (1..@max(n, 1)) |i| if (n > 1) try std.testing.expect(a[i - 1].k < a[i].k or (a[i - 1].k == a[i].k and a[i - 1].i < a[i].i));
    }
}
