//! How RP1's IOMMU refusals are said (bcmiommu.poll): the first of a run
//! in full, the repeats counted, one summary when the run ends. Pure,
//! host-tested (`zig build test`).
//!
//! Why: on the board (2026-12-11) the bootloader's first USB controller
//! was left running, polling its keyboard into memory nothing had
//! granted, and every poll was a refused read near 3ba35080, about every
//! 45 ms from +0.674 s until `xhci#0` stopped the controller at +2.715:
//! 46 refusals, 92 warning lines a boot, all saying the same thing.
//!
//! A run is refusals with the same violation register and the same
//! flags. The first is reported in full (two lines, by the caller); the
//! rest are counted. A refusal of another kind ends the run (its
//! summary, then the new one in full), and so does a quiet second after
//! the last repeat. A run of one has nothing to summarise.

pub const Key = struct {
    /// The violation register as read.
    vio: u32,
    /// The control register's sticky refusal flags.
    flags: u32,

    pub fn eql(a: Key, b: Key) bool {
        return a.vio == b.vio and a.flags == b.flags;
    }
};

/// A run, as the summary line says it.
pub const Summary = struct {
    key: Key,
    count: u64,
    first_ms: u64,
    last_ms: u64,
};

/// What the caller says for one refusal: the summary of the run it
/// ended, if any, then (when `full`) the refusal in full.
pub const Step = struct {
    summary: ?Summary = null,
    full: bool,
};

/// How long a run may go without a repeat before it is summarised.
pub const quiet_ms: u64 = 1000;

pub const Run = struct {
    open: bool = false,
    key: Key = .{ .vio = 0, .flags = 0 },
    count: u64 = 0,
    first_ms: u64 = 0,
    last_ms: u64 = 0,

    /// A look that found a refusal of kind `k` at `now` (ms of uptime).
    pub fn refused(r: *Run, k: Key, now: u64) Step {
        if (r.open and r.key.eql(k)) {
            r.count += 1;
            r.last_ms = now;
            return .{ .full = false };
        }
        const s = r.close();
        r.* = .{ .open = true, .key = k, .count = 1, .first_ms = now, .last_ms = now };
        return .{ .summary = s, .full = true };
    }

    /// A look that found nothing: the run's summary, once, when it has
    /// been quiet for `quiet_ms`.
    pub fn quiet(r: *Run, now: u64) ?Summary {
        if (!r.open or now -% r.last_ms < quiet_ms) return null;
        return r.close();
    }

    fn close(r: *Run) ?Summary {
        if (!r.open) return null;
        r.open = false;
        if (r.count < 2) return null;
        return .{ .key = r.key, .count = r.count, .first_ms = r.first_ms, .last_ms = r.last_ms };
    }
};

const std = @import("std");
const T = std.testing;

test "the board's boot: one address every 45 ms, then quiet: one full report and one summary" {
    var r: Run = .{};
    const k: Key = .{ .vio = 0x01dd1a84, .flags = 1 << 20 };
    var fulls: u32 = 0;
    var t: u64 = 674;
    var n: u32 = 0;
    while (n < 46) : (n += 1) {
        const s = r.refused(k, t);
        try T.expect(s.summary == null);
        if (s.full) fulls += 1;
        t += 45;
    }
    try T.expectEqual(@as(u32, 1), fulls);
    const last = t - 45;
    // Quiet for less than a second: nothing yet, at every tick.
    var q = last + 10;
    while (q < last + quiet_ms) : (q += 10) try T.expect(r.quiet(q) == null);
    const s = r.quiet(last + quiet_ms).?;
    try T.expectEqual(@as(u64, 46), s.count);
    try T.expectEqual(@as(u64, 674), s.first_ms);
    try T.expectEqual(last, s.last_ms);
    try T.expect(s.key.eql(k));
    // Said once.
    try T.expect(r.quiet(last + 5000) == null);
    // The same address after the run ended: a new run, in full again.
    try T.expect(r.refused(k, last + 6000).full);
}

test "another address ends the run: its summary, then the new one in full" {
    var r: Run = .{};
    const a: Key = .{ .vio = 0x100, .flags = 1 << 20 };
    const b: Key = .{ .vio = 0x200, .flags = 1 << 20 };
    try T.expect(r.refused(a, 10).full);
    try T.expect(!r.refused(a, 20).full);
    try T.expect(!r.refused(a, 30).full);
    const s = r.refused(b, 40);
    try T.expect(s.full);
    try T.expectEqual(@as(u64, 3), s.summary.?.count);
    try T.expectEqual(@as(u64, 10), s.summary.?.first_ms);
    try T.expectEqual(@as(u64, 30), s.summary.?.last_ms);
    try T.expect(s.summary.?.key.eql(a));
    // Other flags at the same address are another kind too.
    const c: Key = .{ .vio = 0x200, .flags = 1 << 12 };
    const s2 = r.refused(c, 50);
    try T.expect(s2.full);
    try T.expect(s2.summary == null); // b was a run of one: nothing to sum up
    // Back and forth: every change is in full; nothing is summarised
    // that was said whole.
    try T.expect(r.refused(a, 60).full);
    try T.expect(r.refused(c, 70).full);
    try T.expect(r.quiet(70 + quiet_ms) == null);
}

test "no refusal at all: nothing is said" {
    var r: Run = .{};
    try T.expect(r.quiet(0) == null);
    try T.expect(r.quiet(1 << 40) == null);
}
