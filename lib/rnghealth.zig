//! Continuous health tests for a hardware entropy source, over bytes:
//! the repetition count test and the adaptive proportion test of NIST
//! SP 800-90B section 4.4. Pure code, so the thresholds are exercised by
//! host tests; the driver for a real generator (user/rng200.zig) feeds
//! every byte it draws through `feed` and stops trusting the source the
//! moment it answers false.
//!
//! Set for a claimed min-entropy of H = 4 bits per byte — half of what a
//! full-entropy byte source gives, so a healthy generator is nowhere
//! near the limits — at a false-alarm probability of alpha = 2^-20 per
//! test. These catch a source that is stuck, heavily biased, or not the
//! generator at all (a status register read as data). They cannot show
//! that a source is good: a counter passes them.

/// Repetition count: 1 + ceil(20 / H) equal bytes in a row is a failure.
pub const rct_cutoff = 6;
/// Adaptive proportion: in a window of this many bytes...
pub const apt_window = 512;
/// ...the window's first byte seen this many times in all is a failure
/// (1 + critbinom(512, 2^-4, 1 - 2^-20)).
pub const apt_cutoff = 62;
/// What must pass before a source is first trusted (the startup test).
pub const startup_bytes = 1024;

pub const Health = struct {
    rct_last: u8 = 0,
    rct_run: u32 = 0,
    apt_first: u8 = 0,
    apt_seen: u32 = 0,
    apt_count: u32 = 0,

    /// One raw byte through both tests. False on a failure.
    pub fn feed(h: *Health, b: u8) bool {
        if (h.rct_run != 0 and b == h.rct_last) {
            h.rct_run += 1;
            if (h.rct_run >= rct_cutoff) return false;
        } else {
            h.rct_last = b;
            h.rct_run = 1;
        }
        if (h.apt_seen == 0) {
            h.apt_first = b;
            h.apt_count = 1;
        } else if (b == h.apt_first) {
            h.apt_count += 1;
            if (h.apt_count >= apt_cutoff) return false;
        }
        h.apt_seen += 1;
        if (h.apt_seen == apt_window) h.apt_seen = 0;
        return true;
    }
};

const std = @import("std");

/// How many bytes of `next`'s output pass before a failure (or `limit`).
fn passed(limit: usize, ctx: anytype, next: fn (@TypeOf(ctx)) u8) usize {
    var h: Health = .{};
    for (0..limit) |i| {
        if (!h.feed(next(ctx))) return i;
    }
    return limit;
}

test "a stuck source fails the repetition count test on the sixth byte" {
    const stuck = struct {
        fn next(_: void) u8 {
            return 0xa5;
        }
    };
    try std.testing.expectEqual(@as(usize, 5), passed(1000, {}, stuck.next));
}

test "five in a row is allowed, six is not" {
    var h: Health = .{};
    for ([_]u8{ 1, 7, 7, 7, 7, 7, 2, 9, 9, 9, 9, 9 }) |b| try std.testing.expect(h.feed(b));
    try std.testing.expect(!h.feed(9));
}

test "a heavily biased source fails the adaptive proportion test" {
    // One value a quarter of the time (2 bits of min-entropy, half the
    // claim), never repeated back to back: only the proportion gives it
    // away, within the first window.
    const Biased = struct {
        i: usize = 0,
        prng: std.Random.DefaultPrng = .init(1),
        fn next(self: *@This()) u8 {
            self.i += 1;
            if (self.i % 4 == 1) return 0x42;
            return 0x80 | @as(u8, self.prng.random().int(u7));
        }
    };
    var b: Biased = .{};
    const n = passed(apt_window, &b, Biased.next);
    try std.testing.expect(n < apt_window);
    // The 62nd occurrence of 0x42: byte index 4 * 61.
    try std.testing.expectEqual(@as(usize, 4 * (apt_cutoff - 1)), n);
}

test "a counter passes: the tests cannot show a source is good" {
    const Counter = struct {
        v: u8 = 0,
        fn next(self: *@This()) u8 {
            self.v +%= 1;
            return self.v;
        }
    };
    var c: Counter = .{};
    try std.testing.expectEqual(@as(usize, 1 << 16), passed(1 << 16, &c, Counter.next));
}

test "uniform bytes pass, startup and well beyond" {
    const Uniform = struct {
        prng: std.Random.DefaultPrng = .init(0x6d6f7373),
        fn next(self: *@This()) u8 {
            return self.prng.random().int(u8);
        }
    };
    var u: Uniform = .{};
    try std.testing.expectEqual(@as(usize, 1 << 16), passed(1 << 16, &u, Uniform.next));
}
