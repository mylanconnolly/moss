//! Entropy from the SoC: the Broadcom RNG200 (`brcm,bcm2711-rng200`, the
//! Raspberry Pi 5's hardware generator) as a userspace process. A
//! platform device — one page of registers, no interrupt used, no DMA —
//! and the `entropy` capability, which is the only way bytes enter the
//! kernel pool. What rngd is for virtio-rng, on a machine that has none:
//! 64 bytes at boot to key the pool (getrandom is fail-closed until
//! then), then a reseed on its own clock.
//!
//! The register sequence is the one Linux's iproc-rng200 driver uses for
//! this part: a generator the bootloader already started is taken as it
//! is; otherwise the first 0x40000 bits are discarded and it runs at the
//! 1 MHz sample rate. A generator that reports a failed health test of
//! its own is reset once and tried again.
//!
//! The part's word is not taken on trust. Every byte drawn passes the
//! two continuous health tests of NIST SP 800-90B section 4.4 — the
//! repetition count test and the adaptive proportion test — set for a
//! claimed 4 bits of entropy per byte (half of what the part should
//! give) at a false-alarm rate of 2^-20, and 1024 bytes go through them
//! before the first seed is drawn (the startup test). A generator that
//! fails, stays silent, or stays failed seeds nothing and the driver
//! exits — an unseeded pool refuses, it never guesses. These tests catch
//! a source that is stuck, heavily biased or wired to the wrong
//! register; they cannot prove one is good.
//!
//! By x2: 1 (or 0) is the driver; 2 dumps raw generator output to the
//! log as hex — 256 KB, untested and unseeded — for statistics on
//! another machine (`start rng200-dump` from the shell).

const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const rnghealth = @import("mosslib").rnghealth;

comptime {
    asm (usys.imageHeader("rng200"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const ctrl = 0x00;
const rng_soft_reset = 0x04;
const rbg_soft_reset = 0x08;
const total_bit_count_threshold = 0x10;
const int_status = 0x18;
const fifo_data = 0x20;
const fifo_count = 0x24;

const ctrl_rbgen_mask: u32 = 0x1fff;
const ctrl_rbgen_enable: u32 = 1;
const ctrl_div_shift = 13;
const status_master_fail_lockout: u32 = 0x8000_0000;
const status_nist_fail: u32 = 0x20;
const fifo_count_mask: u32 = 0xff;

const boot_seed_len = 64;
const reseed_len = 32;
const reseed_ms = 30_000;

var base: u64 = 0;

fn reg(off: u64) *volatile u32 {
    return @ptrFromInt(base + off);
}

export fn umain(log_h: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.hwrng);
    const entropy_h = setup.cap(.entropy);
    if (dev_h == 0) {
        // The unit runs on every serial-console machine; only some have
        // the part.
        _ = usys.warn(log_h, "rng200: no RNG200 on this machine; the kernel pool is not seeded from here");
        usys.exit(0);
    }
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];

    const was_running = start();
    if (arg & 0xff == 2) dump(log_h);
    if (entropy_h == 0) usys.exit(169);
    _ = usys.log(log_h, if (was_running) "rng200: the generator was already running (the bootloader's); taken as found" else "rng200: generator started (1 MHz, first 0x40000 bits discarded)");

    // The startup test: 1024 bytes through the health tests, kept by
    // nobody, before anything is trusted.
    var warm: [64]u8 = undefined;
    for (0..rnghealth.startup_bytes / warm.len) |_| {
        if (!harvest(&warm)) {
            _ = usys.warn(log_h, "rng200: the generator failed its startup health test (silent, stuck or biased); the pool stays unseeded");
            usys.exit(171);
        }
    }
    @memset(&warm, 0);
    var seed: [boot_seed_len]u8 = undefined;
    if (!harvest(&seed)) {
        _ = usys.warn(log_h, "rng200: the generator gave nothing usable (failed, silent or stuck); the pool stays unseeded");
        usys.exit(171);
    }
    if (usys.rngSeed(entropy_h, &seed) != .ok) usys.exit(175);
    @memset(&seed, 0);
    _ = usys.log(log_h, "rng200: 1024 bytes passed the health tests; kernel pool seeded (64 bytes)");

    while (true) {
        usys.sleepMs(reseed_ms);
        var more: [reseed_len]u8 = undefined;
        // A reseed that cannot be had is skipped: the pool is keyed.
        if (!harvest(&more)) continue;
        if (usys.rngSeed(entropy_h, &more) != .ok) usys.exit(176);
        @memset(&more, 0);
    }
}

/// Leave a running generator alone; start a stopped one. True when it
/// was already running.
fn start() bool {
    if (reg(ctrl).* & ctrl_rbgen_mask != 0) return true;
    reg(total_bit_count_threshold).* = 0x40000; // the first bits are "less random": discarded
    reg(fifo_count).* = 2 << 8; // FIFO threshold
    reg(ctrl).* = (3 << ctrl_div_shift) | ctrl_rbgen_mask; // 1 MHz sample rate
    return false;
}

fn setEnabled(on: bool) void {
    var v = reg(ctrl).* & ~ctrl_rbgen_mask;
    if (on) v |= ctrl_rbgen_enable;
    reg(ctrl).* = v;
}

/// Reset the generator after a failed health test.
fn restart() void {
    setEnabled(false);
    reg(int_status).* = 0xffff_ffff;
    reg(rbg_soft_reset).* = reg(rbg_soft_reset).* | 1;
    reg(rng_soft_reset).* = reg(rng_soft_reset).* | 1;
    reg(rng_soft_reset).* = reg(rng_soft_reset).* & ~@as(u32, 1);
    reg(rbg_soft_reset).* = reg(rbg_soft_reset).* & ~@as(u32, 1);
    setEnabled(true);
}

/// The continuous health tests every drawn byte passes (lib/rnghealth).
var health: rnghealth.Health = .{};

/// The next word from the FIFO, the generator reset once if it reports
/// a failure of its own. Null when it stays failed or gives nothing for
/// two seconds.
fn nextWord() ?u32 {
    var resets: u32 = 0;
    var idle_ms: u32 = 0;
    while (true) {
        if (reg(int_status).* & (status_master_fail_lockout | status_nist_fail) != 0) {
            if (resets == 1) return null;
            restart();
            resets += 1;
        }
        if (reg(fifo_count).* & fifo_count_mask != 0) return reg(fifo_data).*;
        if (idle_ms >= 2000) return null;
        usys.sleepMs(10);
        idle_ms += 10;
    }
}

/// Fill `out` (a multiple of 4 bytes) with bytes that passed the health
/// tests. False — and `out` wiped — when the generator fails or a test
/// does.
fn harvest(out: []u8) bool {
    var got: usize = 0;
    while (got < out.len) : (got += 4) {
        const word = nextWord() orelse {
            @memset(out, 0);
            return false;
        };
        for (0..4) |i| {
            const b: u8 = @truncate(word >> @intCast(i * 8));
            if (!health.feed(b)) {
                @memset(out, 0);
                return false;
            }
            out[got + i] = b;
        }
    }
    return true;
}

/// Raw words to the log as hex, 32 bytes a line, 256 KB in all: what the
/// generator gives before any test or mixing, for analysis elsewhere.
fn dump(log_h: u64) noreturn {
    const hex = "0123456789abcdef";
    _ = usys.log(log_h, "rng200-raw: begin (8192 lines of 32 bytes)");
    var line: [12 + 64]u8 = undefined;
    @memcpy(line[0..12], "rng200-raw: ");
    for (0..8192) |_| {
        for (0..8) |w| {
            const word = nextWord() orelse {
                _ = usys.warn(log_h, "rng200-raw: the generator stopped delivering");
                usys.exit(171);
            };
            for (0..4) |i| {
                const b: u8 = @truncate(word >> @intCast(i * 8));
                line[12 + (w * 4 + i) * 2] = hex[b >> 4];
                line[12 + (w * 4 + i) * 2 + 1] = hex[b & 0xf];
            }
        }
        _ = usys.log(log_h, &line);
    }
    _ = usys.log(log_h, "rng200-raw: end");
    usys.exit(0);
}
