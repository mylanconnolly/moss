//! An SD card behind a standard SD host controller (SDHCI): the block
//! protocol over the card, for the Raspberry Pi 5's card slot
//! (`brcm,bcm2712-sdhci`) and for QEMU's `sdhci-pci` in the gate. The
//! one owner of the controller and of the card.
//!
//! What it does, in order: resets the controller, powers the card at
//! 3.3 V, runs the card's start-up at 400 kHz (CMD0, CMD8, ACMD41, CMD2,
//! CMD3), reads its size (CMD9), selects it, widens the bus to four
//! lines, and asks for high speed (CMD6; 50 MHz, else 25). Then reads
//! and writes are CMD17/18 and CMD24/25, the controller ending a
//! several-block run itself (auto CMD12).
//!
//! Data moves by programmed I/O: this program copies each block through
//! the controller's data register, 32 bits at a time. The controller
//! is never given an address to write to, so it does no DMA, and the
//! board needs no decision about what its DMA may reach. It is the slow
//! way (a block at a time, this program's processor time), and the
//! controller's interrupt is not used: every wait is a poll.
//!
//! Not done, on purpose:
//!   - Cards of 2 GB and under (the original addressing by byte). They
//!     are refused with a log line.
//!   - 1.8 V signalling and the speeds above 50 MHz that need it.
//!   - A card changed while running. The card found at start is the
//!     card.
//!   - The slot's card-detect pin. The Pi 5's controller has none
//!     wired (its own line reads "present" with the slot empty) and
//!     the tree's `cd-gpios` is on a pin block nothing here holds yet;
//!     an empty slot is known by nothing answering at all
//!     (`shared.sdident`), and exits `shared.exit_no_medium`.
//!
//! Register layout and command set from the SD Host Controller
//! Simplified Specification 3.00 and the Physical Layer Simplified
//! Specification.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const blkserve = @import("blkserve.zig");
const sdident = shared.sdident;

comptime {
    asm (usys.imageHeader("sdhci"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// The controller's registers.
const r_blksize = 0x04; // u16
const r_blkcnt = 0x06; // u16
const r_arg = 0x08;
const r_xfer = 0x0c; // u16
const r_cmd = 0x0e; // u16
const r_resp = 0x10; // four words
const r_data = 0x20;
const r_present = 0x24;
const r_hostctl = 0x28; // u8
const r_power = 0x29; // u8
const r_clock = 0x2c; // u16
const r_timeout = 0x2e; // u8
const r_reset = 0x2f; // u8
const r_status = 0x30;
const r_status_en = 0x34;
const r_signal_en = 0x38;
const r_caps = 0x40;
const r_version = 0xfe; // u16

const present_cmd_busy: u32 = 1 << 0;
const present_dat_busy: u32 = 1 << 1;
const present_card: u32 = 1 << 16;

const st_cmd_done: u32 = 1 << 0;
const st_xfer_done: u32 = 1 << 1;
const st_write_ready: u32 = 1 << 4;
const st_read_ready: u32 = 1 << 5;
const st_error: u32 = 1 << 15;

const reset_all: u8 = 1;
const reset_cmd: u8 = 2;
const reset_dat: u8 = 4;

// What a command expects back, as the command register's low bits:
// the response's length, and whether its checksum and index are checked.
const resp_none: u16 = 0x00;
const resp_r1: u16 = 0x1a;
const resp_r1b: u16 = 0x1b;
const resp_r2: u16 = 0x09;
const resp_r3: u16 = 0x02;
const with_data: u16 = 0x20;

const xfer_count: u16 = 1 << 1;
const xfer_auto_stop: u16 = 1 << 2;
const xfer_read: u16 = 1 << 4;
const xfer_multi: u16 = 1 << 5;

var base: u64 = 0;
var log_h: u64 = 0;
var hz: u64 = 0;
/// The clock the controller divides, in Hz.
var base_clock: u64 = 0;
var version3 = false;
var rca: u32 = 0;
var sectors: u64 = 0;
/// The last failure's error bits (the status register's upper half).
var last_error: u32 = 0;
/// bringUp found the slot empty: an outcome, not a failure.
var no_medium = false;

fn r32(off: u64) *volatile u32 {
    return @ptrFromInt(base + off);
}
fn r16(off: u64) *volatile u16 {
    return @ptrFromInt(base + off);
}
fn r8(off: u64) *volatile u8 {
    return @ptrFromInt(base + off);
}

fn say(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var line: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

/// The same line, said whatever the level: something failed or was refused.
fn warn(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

/// Poll until `done()`; false after `ms`.
fn until(ms: u64, comptime done: fn () bool) bool {
    const end = usys.cycles() +% ms * hz / 1000;
    var spins: u32 = 0;
    while (!done()) {
        if (@as(i64, @bitCast(end -% usys.cycles())) <= 0) return done();
        spins += 1;
        if (spins % 4096 == 0) usys.yield();
    }
    return true;
}

/// Wait for any of `mask` in the status register. The bits seen, or
/// null on the controller's error bit or after `ms`; an error leaves
/// its bits in `last_error` and the lines reset.
fn await(mask: u32, ms: u64) ?u32 {
    const end = usys.cycles() +% ms * hz / 1000;
    var spins: u32 = 0;
    while (true) {
        const st = r32(r_status).*;
        if (st & st_error != 0) {
            last_error = st >> 16;
            recover();
            return null;
        }
        if (st & mask != 0) {
            r32(r_status).* = st & mask;
            return st & mask;
        }
        if (@as(i64, @bitCast(end -% usys.cycles())) <= 0) {
            last_error = sdident.never_completed; // no answer at all
            recover();
            return null;
        }
        spins += 1;
        if (spins % 4096 == 0) usys.yield();
    }
}

/// After a failed command: both lines' state machines reset, every
/// status bit cleared.
fn recover() void {
    r8(r_reset).* = reset_cmd | reset_dat;
    _ = until(100, struct {
        fn f() bool {
            return r8(r_reset).* & (reset_cmd | reset_dat) == 0;
        }
    }.f);
    r32(r_status).* = 0xffff_ffff;
}

/// One command. The first response word, or null.
fn command(index: u16, arg: u32, flags: u16) ?u32 {
    const uses_dat = flags & with_data != 0 or flags & 3 == 3;
    const free = if (uses_dat) until(1000, struct {
        fn f() bool {
            return r32(r_present).* & (present_cmd_busy | present_dat_busy) == 0;
        }
    }.f) else until(1000, struct {
        fn f() bool {
            return r32(r_present).* & present_cmd_busy == 0;
        }
    }.f);
    if (!free) {
        last_error = sdident.lines_busy; // the lines never came free
        recover();
        return null;
    }
    r32(r_status).* = 0xffff_ffff;
    r32(r_arg).* = arg;
    r16(r_cmd).* = (index << 8) | flags;
    _ = await(st_cmd_done, 1000) orelse return null;
    return r32(r_resp).*;
}

/// A command of the card's application set: CMD55 first.
fn appCommand(index: u16, arg: u32, flags: u16) ?u32 {
    _ = command(55, rca << 16, resp_r1) orelse return null;
    return command(index, arg, flags);
}

/// The card's clock at `want` Hz or the nearest below it.
fn setClock(want: u64) void {
    r16(r_clock).* = 0;
    // The divider is 2N (N = 0 means the base clock itself). Version 3
    // controllers take any N to 1023; older ones a power of two to 128.
    var n: u64 = 0;
    if (want < base_clock) {
        n = (base_clock + 2 * want - 1) / (2 * want);
        if (!version3) {
            var p: u64 = 1;
            while (p < n and p < 128) p *= 2;
            n = p;
        }
        n = @min(n, if (version3) @as(u64, 1023) else 128);
    }
    const div: u16 = @intCast(((n & 0xff) << 8) | (((n >> 8) & 3) << 6));
    r16(r_clock).* = div | 1; // the internal clock on
    _ = until(100, struct {
        fn f() bool {
            return r16(r_clock).* & 2 != 0; // stable
        }
    }.f);
    r16(r_clock).* = div | 1 | 4; // and out to the card
}

/// `words` 32-bit words from the data register into `to`.
fn drain(to: [*]u8, words: usize) void {
    for (0..words) |i| std.mem.writeInt(u32, to[i * 4 ..][0..4], r32(r_data).*, .little);
}

fn fill(from: [*]const u8, words: usize) void {
    for (0..words) |i| r32(r_data).* = std.mem.readInt(u32, from[i * 4 ..][0..4], .little);
}

fn bringUp() bool {
    say("sdhci: as found: version {x}, capabilities {x:0>8}, present {x:0>8}, clock {x:0>4}, power {x:0>2}, host control {x:0>2}", .{
        r16(r_version).*, r32(r_caps).*, r32(r_present).*, r16(r_clock).*, r8(r_power).*, r8(r_hostctl).*,
    });
    version3 = r16(r_version).* & 0xff >= 2;
    if (base_clock == 0) {
        const caps = r32(r_caps).*;
        const mhz: u64 = if (version3) (caps >> 8) & 0xff else (caps >> 8) & 0x3f;
        base_clock = mhz * 1_000_000;
    }
    if (base_clock == 0) {
        warn("sdhci: the controller does not say what clock it divides, and the unit file gives none (arg: MHz)", .{});
        return false;
    }

    r8(r_reset).* = reset_all;
    if (!until(1000, struct {
        fn f() bool {
            return r8(r_reset).* & reset_all == 0;
        }
    }.f)) {
        warn("sdhci: the controller did not come out of reset", .{});
        return false;
    }
    r8(r_power).* = 0x0e; // 3.3 V
    r8(r_power).* = 0x0f; // and on
    r8(r_timeout).* = 0x0e; // the longest data timeout
    r32(r_status_en).* = 0xffff_feff; // every status but the card's own interrupt
    r32(r_signal_en).* = 0; // none of them raises an interrupt: polled
    r32(r_status).* = 0xffff_ffff;
    setClock(400_000);
    usys.sleepMs(20); // power settling, and the 74 clocks a card wants first

    // The controller's card-detect line is said, not believed: the Pi
    // 5's is not wired (present 1fff0000 with the slot empty, read on
    // the board 2026-12-11; the tree gives the slot a GPIO for it,
    // `cd-gpios`, on a pin block nothing here holds yet). The card is
    // asked instead: a start-up in which nothing answers anything is
    // an empty slot (`shared.sdident`), an outcome and not a failure.
    if (r32(r_present).* & present_card == 0)
        say("sdhci: the controller reports no card (present {x:0>8}); asking all the same", .{r32(r_present).*});

    rca = 0;
    _ = command(0, 0, resp_none) orelse return failed("CMD0 (reset)");
    const v = command(8, 0x1aa, resp_r1) orelse return emptyOrNot();
    if (v & 0xfff != 0x1aa) return failed("CMD8 echoed something else");
    // Ask for high capacity at 3.2-3.4 V until the card is out of its
    // own start-up (bit 31), a second at most.
    var ocr: u32 = 0;
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        ocr = appCommand(41, 0x4030_0000, resp_r3) orelse return failed("ACMD41 (start-up)");
        if (ocr & (1 << 31) != 0) break;
        usys.sleepMs(10);
    }
    if (ocr & (1 << 31) == 0) return failed("the card stayed busy starting up");
    if (ocr & (1 << 30) == 0) {
        warn("sdhci: a card of 2 GB or under (addressed by byte); not read by this driver", .{});
        return false;
    }
    _ = command(2, 0, resp_r2) orelse return failed("CMD2 (identity)");
    const r6 = command(3, 0, resp_r1) orelse return failed("CMD3 (address)");
    rca = r6 >> 16;

    // The card's description. A response of this length arrives without
    // its last byte, so description bit n is bit n - 8 here.
    _ = command(9, rca << 16, resp_r2) orelse return failed("CMD9 (description)");
    const csd1 = r32(r_resp + 4).*;
    const csd3 = r32(r_resp + 12).*;
    if ((csd3 >> 22) & 3 != 1) return failed("a card description of a layout this driver does not read");
    const c_size: u64 = (csd1 >> 8) & 0x3f_ffff;
    sectors = (c_size + 1) * 1024;

    _ = command(7, rca << 16, resp_r1b) orelse return failed("CMD7 (select)");
    setClock(25_000_000);
    _ = appCommand(6, 2, resp_r1) orelse return failed("ACMD6 (four data lines)");
    r8(r_hostctl).* = r8(r_hostctl).* | 0x02;

    // High speed: ask (CMD6, mode 1, function group 1 to 1); the card
    // answers with 64 bytes saying what it switched to.
    var speed: u64 = 25;
    var status: [64]u8 = undefined;
    r16(r_blksize).* = 64;
    r16(r_blkcnt).* = 1;
    r16(r_xfer).* = xfer_read;
    if (command(6, 0x80ff_fff1, resp_r1 | with_data) != null and await(st_read_ready, 1000) != null) {
        drain(&status, 16);
        _ = await(st_xfer_done, 1000);
        if (status[16] & 0xf == 1) {
            r8(r_hostctl).* = r8(r_hostctl).* | 0x04;
            setClock(50_000_000);
            speed = 50;
        }
    } else warn("sdhci: the card did not answer the high-speed question (error bits {x:0>4}); staying at 25 MHz", .{last_error});

    say("sdhci: a card of {f}, four data lines, {d} MHz; blocks moved by this program, the controller's interrupt unused", .{ shared.sizes.fmt(sectors * 512), speed });
    return true;
}

/// CMD8 failed. Whether anything is in the slot at all: an older SD
/// card answers ACMD41, an MMC card CMD1. Only silence to all three is
/// no card; anything else is a failure, reported as one.
fn emptyOrNot() bool {
    const e8 = last_error;
    const r_8 = sdident.reply(e8);
    if (r_8 != .silent) return failed("CMD8 (voltage check)");
    // Asked as a card from before version 2.00 would be (no high
    // capacity), and as an MMC card; a card in the slot is left in its
    // start-up either way, and is not read by this driver.
    const r41 = sdident.reply(if (appCommand(41, 0x0030_0000, resp_r3) == null) last_error else null);
    const e41 = last_error;
    const r1 = sdident.reply(if (command(1, 0x4030_0000, resp_r3) == null) last_error else null);
    switch (sdident.afterCmd8(r_8, r41, r1)) {
        .no_card => {
            no_medium = true;
            say("sdhci: nothing answered CMD8, ACMD41 or CMD1: no card in the slot (present {x:0>8}); nothing to serve", .{r32(r_present).*});
            return false;
        },
        .old_sd => warn("sdhci: CMD8 got no answer and ACMD41 did: an SD card from before version 2.00, not read by this driver", .{}),
        .mmc => warn("sdhci: only CMD1 was answered: an MMC card, not read by this driver", .{}),
        .failed => warn("sdhci: CMD8 got no answer and what came after it was wrong (error bits {x:0>4} then {x:0>4}): a card or a controller in trouble", .{ e8, if (r41 == .garbled) e41 else last_error }),
    }
    return false;
}

fn failed(what: []const u8) bool {
    warn("sdhci: {s} failed (error bits {x:0>4})", .{ what, last_error });
    return false;
}

/// One checked request from a client, carried out.
fn transfer(io: blkserve.Io) shared.BlkResp {
    if (io.op == .flush) return .ok; // a written block is on the card when its write ends
    const read = io.op == .read;
    const many = io.count > 1;
    r16(r_blksize).* = 512;
    r16(r_blkcnt).* = @intCast(io.count);
    r16(r_xfer).* = xfer_count | (if (read) xfer_read else 0) | (if (many) xfer_multi | xfer_auto_stop else 0);
    const index: u16 = if (read) (if (many) 18 else 17) else (if (many) 25 else 24);
    if (io.sector > std.math.maxInt(u32)) return blkserve.err(4);
    _ = command(index, @intCast(io.sector), resp_r1 | with_data) orelse return blkserve.err(8);
    var at = io.client.window(io.off);
    for (0..io.count) |_| {
        _ = await(if (read) st_read_ready else st_write_ready, 2000) orelse return blkserve.err(8);
        if (read) drain(at, 128) else fill(at, 128);
        at += 512;
    }
    _ = await(st_xfer_done, 5000) orelse return blkserve.err(8);
    if (!read) {
        // The card may still be programming: wait until it says it is
        // ready for data and back in its transfer state.
        var tries: u32 = 0;
        while (tries < 5000) : (tries += 1) {
            const st = command(13, rca << 16, resp_r1) orelse return blkserve.err(8);
            if (st & (1 << 8) != 0 and (st >> 9) & 0xf == 4) break;
            usys.yield();
        } else return blkserve.err(8);
    }
    return .ok;
}

export fn umain(log: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.sdhci);
    if (dev_h == 0) usys.exit(169);
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    hz = usys.cycleHz();
    // The unit's arg: the clock the controller divides, in MHz, for a
    // board whose controller does not report it. 0: as it reports.
    base_clock = (arg & 0xffff) * 1_000_000;
    if (!bringUp()) usys.exit(if (no_medium) shared.exit_no_medium else 170);
    blkserve.init(sectors);

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            blkserve.bellRang();
            while (blkserve.nextRing()) |io| blkserve.complete(io.client, io.id, transfer(io));
            blkserve.ringBells();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok and r.err != .client_dead) usys.exit(175);
        const io = blkserve.receive(chan_h, r) orelse continue;
        blkserve.reply(chan_h, transfer(io));
    }
}
