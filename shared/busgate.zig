//! When the driver of the PCIe link RP1 sits behind (`pciebrcm`) may
//! make RP1 a bus master: kept apart from it so the host tests can run
//! the rule over every order of events.
//!
//! RP1's bus-master bit is one bit for all of RP1, and the Pi's
//! bootloader leaves both of RP1's USB controllers running, their rings
//! in its own memory (read on the board, 2026-12-11). Turned on while
//! either still runs, the bit lets that controller read the
//! bootloader's memory; the IOMMU refuses it, which is the design
//! working, but a device should never be made a master holding stale
//! pointers. So each USB controller's driver halts and resets its
//! controller and says so (`BusReq.quiet`), and the link's driver turns
//! the bit on only when as many have said so as its unit file names
//! (`want`). A driver that asks for mastering before then waits for its
//! answer; the wait has a bound, and past it the bit goes on anyway,
//! said as a warning naming how many reported, so that a profile
//! starting one controller does not leave its USB down for good.

const std = @import("std");

pub const Gate = struct {
    /// How many devices must report quiet first (0: none; the bit goes
    /// on at the first ask).
    want: u8 = 0,
    /// How many have.
    quiet: u8 = 0,
    /// Whether the bit is on.
    open: bool = false,
    /// Whether an ask is waiting (and so a deadline is armed).
    waiting: bool = false,

    pub const Step = enum {
        /// Nothing to do yet: answer later.
        wait,
        /// Turn the bit on now and answer every waiting ask; every
        /// device asked for reported quiet.
        open_now,
        /// Turn the bit on now and answer every waiting ask, warning:
        /// the deadline passed with fewer reports than wanted.
        open_late,
        /// The bit is on already: answer this ask at once.
        answer,
    };

    /// A device's driver reports its device halted.
    pub fn reportQuiet(g: *Gate) Step {
        if (g.quiet < std.math.maxInt(u8)) g.quiet += 1;
        if (g.open) return .answer;
        if (g.quiet >= g.want and g.waiting) return g.openNow(.open_now);
        return .wait;
    }

    /// A driver asks for bus mastering.
    pub fn ask(g: *Gate) Step {
        if (g.open) return .answer;
        if (g.quiet >= g.want) return g.openNow(.open_now);
        g.waiting = true;
        return .wait;
    }

    /// The deadline armed by the first waiting ask has passed.
    pub fn expired(g: *Gate) Step {
        if (g.open or !g.waiting) return .wait;
        return g.openNow(.open_late);
    }

    fn openNow(g: *Gate, why: Step) Step {
        g.open = true;
        g.waiting = false;
        return why;
    }
};

test "the bit waits for every controller wanted, whichever order" {
    // The Pi 5's order: the first controller halts and asks; the
    // second starts only after, halts and asks.
    var g: Gate = .{ .want = 2 };
    try std.testing.expectEqual(Gate.Step.wait, g.reportQuiet());
    try std.testing.expectEqual(Gate.Step.wait, g.ask());
    try std.testing.expectEqual(Gate.Step.open_now, g.reportQuiet());
    try std.testing.expectEqual(Gate.Step.answer, g.ask());
    // A late deadline after opening does nothing.
    try std.testing.expectEqual(Gate.Step.wait, g.expired());

    // Both report before anyone asks.
    g = .{ .want = 2 };
    try std.testing.expectEqual(Gate.Step.wait, g.reportQuiet());
    try std.testing.expectEqual(Gate.Step.wait, g.reportQuiet());
    try std.testing.expectEqual(Gate.Step.open_now, g.ask());
}

test "nothing wanted: the first ask opens it" {
    var g: Gate = .{};
    try std.testing.expectEqual(Gate.Step.open_now, g.ask());
    try std.testing.expectEqual(Gate.Step.answer, g.ask());
    try std.testing.expectEqual(Gate.Step.answer, g.reportQuiet());
}

test "a controller that never reports: the deadline opens it, late" {
    var g: Gate = .{ .want = 2 };
    try std.testing.expectEqual(Gate.Step.wait, g.reportQuiet());
    try std.testing.expectEqual(Gate.Step.wait, g.ask());
    try std.testing.expectEqual(Gate.Step.open_late, g.expired());
    try std.testing.expectEqual(Gate.Step.answer, g.ask());
    // The straggler's report afterwards is answered, not reopened.
    try std.testing.expectEqual(Gate.Step.answer, g.reportQuiet());
}

test "a deadline with no ask waiting does nothing" {
    var g: Gate = .{ .want = 1 };
    try std.testing.expectEqual(Gate.Step.wait, g.expired());
    try std.testing.expect(!g.open);
    // The report comes before any ask: nothing to answer yet.
    try std.testing.expectEqual(Gate.Step.wait, g.reportQuiet());
    try std.testing.expectEqual(Gate.Step.open_now, g.ask());
}
