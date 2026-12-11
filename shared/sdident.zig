//! What an SD card slot's silence means: the decision `sdhci` makes
//! when the card's start-up gets no answer, kept apart so the host
//! tests can run it over every case.
//!
//! A command's outcome, as the driver sees it, is one of three: an
//! answer; nothing at all (the controller's command-timeout bit alone,
//! or the command never completing); or something that came back wrong
//! (a checksum, end-bit or index error, alone or with the timeout bit:
//! the specification reads timeout and checksum together as two
//! drivers on the command line). Only the second is silence.
//!
//! An empty slot is a start-up in which nothing answers anything: CMD8
//! (the voltage check every card made since version 2.00 answers),
//! ACMD41 through CMD55 (which an older SD card answers), and CMD1
//! (which an MMC card answers). That is what an empty slot is
//! electrically, and it needs no card-detect line, which the Pi 5's
//! controller does not have wired: its present-state register says a
//! card is there whether or not one is (read on the board,
//! 2026-12-11: present 1fff0000 with the slot empty). Anything that
//! answered, even wrongly, is a card, and its failure is a failure.

const std = @import("std");

/// One command's outcome.
pub const Reply = enum { answered, silent, garbled };

/// The driver's sentinel for a command that never completed and raised
/// no error bit (its own timeout).
pub const never_completed: u32 = 0xffff;
/// The driver's sentinel for a command never sent: the lines stayed
/// busy. The controller is stuck, which is not an empty slot.
pub const lines_busy: u32 = 0xfffe;

/// The controller's error bits (its status register's upper half) for
/// a failed command, or null for one that completed.
pub fn reply(error_bits: ?u32) Reply {
    const e = error_bits orelse return .answered;
    if (e == never_completed or e == 0x0001) return .silent;
    return .garbled;
}

pub const Verdict = enum {
    /// Nothing answered CMD8, ACMD41 or CMD1: no card in the slot.
    no_card,
    /// It answered ACMD41 but not CMD8: an SD card from before version
    /// 2.00, which the driver does not read.
    old_sd,
    /// It answered CMD1 alone: an MMC card, which the driver does not
    /// read.
    mmc,
    /// Something came back wrong, or the controller is stuck: a
    /// failure, reported as one.
    failed,
};

/// After CMD8 failed: what the slot holds, from CMD8's, ACMD41's (or
/// its CMD55's) and CMD1's outcomes. Only all three silent is
/// `no_card`.
pub fn afterCmd8(cmd8: Reply, acmd41: Reply, cmd1: Reply) Verdict {
    if (cmd8 != .silent) return .failed;
    if (acmd41 == .answered) return .old_sd;
    if (acmd41 == .garbled) return .failed;
    return switch (cmd1) {
        .silent => .no_card,
        .answered => .mmc,
        .garbled => .failed,
    };
}

test "a completed command answered; the timeout bit alone or no completion is silence" {
    try std.testing.expectEqual(Reply.answered, reply(null));
    try std.testing.expectEqual(Reply.silent, reply(0x0001));
    try std.testing.expectEqual(Reply.silent, reply(never_completed));
    // Checksum, end bit, index; timeout with checksum (a conflict).
    try std.testing.expectEqual(Reply.garbled, reply(0x0002));
    try std.testing.expectEqual(Reply.garbled, reply(0x0004));
    try std.testing.expectEqual(Reply.garbled, reply(0x0008));
    try std.testing.expectEqual(Reply.garbled, reply(0x0003));
    // A stuck controller is not an empty slot.
    try std.testing.expectEqual(Reply.garbled, reply(lines_busy));
}

test "only silence everywhere is an empty slot" {
    // The Pi 5 with no card: CMD8 timed out (error bits 0001), and so
    // will the rest.
    try std.testing.expectEqual(Verdict.no_card, afterCmd8(reply(0x0001), reply(0x0001), reply(0x0001)));
    try std.testing.expectEqual(Verdict.no_card, afterCmd8(.silent, reply(never_completed), .silent));
    // Something answered: a card, and not one this driver reads.
    try std.testing.expectEqual(Verdict.old_sd, afterCmd8(.silent, .answered, .silent));
    try std.testing.expectEqual(Verdict.old_sd, afterCmd8(.silent, .answered, .answered));
    try std.testing.expectEqual(Verdict.mmc, afterCmd8(.silent, .silent, .answered));
    // Anything garbled is a card or a controller in trouble.
    try std.testing.expectEqual(Verdict.failed, afterCmd8(.garbled, .silent, .silent));
    try std.testing.expectEqual(Verdict.failed, afterCmd8(.silent, .garbled, .silent));
    try std.testing.expectEqual(Verdict.failed, afterCmd8(.silent, .silent, .garbled));
    try std.testing.expectEqual(Verdict.failed, afterCmd8(reply(lines_busy), .silent, .silent));
    // CMD8 answering is not this question at all.
    try std.testing.expectEqual(Verdict.failed, afterCmd8(.answered, .silent, .silent));
}
