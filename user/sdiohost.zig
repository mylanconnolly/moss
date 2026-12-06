//! A standard SD host controller (SDHCI) as `lib/sdio.zig` wants one:
//! the commands issued, data moved, the clock and the bus width set,
//! for whatever SDIO device is soldered to it. On the Raspberry Pi 5
//! that is the SoC's second controller (`brcm,bcm2712-sdhci`), with
//! the Wi-Fi chip on it.
//!
//! As `user/sdhci.zig` does for the card slot: data moves by programmed
//! I/O (this program copies each block through the data register), the
//! controller is never given an address to write to, and every wait is
//! a poll; its interrupt is not used. 3.3 V, 50 MHz at most.
//!
//! The two files hold the same controller code twice (this one as a
//! value with its own base address, that one as a program). They
//! should be one module; see ROADMAP.
//!
//! Broadcom's additions (the "cfg" registers 0x400 above the
//! controller's) from the vendor kernel's drivers/mmc/host/
//! sdhci-brcmstb.c (rpi-6.12.y). NOT YET RUN ON THE BOARD.

const std = @import("std");
const mosslib = @import("mosslib");
const sdio = mosslib.sdio;
const usys = @import("usys.zig");

const r_blksize = 0x04; // u16
const r_blkcnt = 0x06; // u16
const r_arg = 0x08;
const r_xfer = 0x0c; // u16
const r_cmd = 0x0e; // u16
const r_resp = 0x10;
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
const r_hostctl2 = 0x3e; // u16
const r_caps = 0x40;
const r_version = 0xfe; // u16

const present_cmd_busy: u32 = 1 << 0;
const present_dat_busy: u32 = 1 << 1;
const present_card: u32 = 1 << 16;
const present_dat0: u32 = 1 << 20;
const ctl2_low_voltage: u16 = 1 << 3;
const ctl2_mode_mask: u16 = 7;
const ctl2_ddr50: u16 = 4;
const clock_to_card: u16 = 4;
const st_cmd_done: u32 = 1 << 0;
const st_xfer_done: u32 = 1 << 1;
const st_write_ready: u32 = 1 << 4;
const st_read_ready: u32 = 1 << 5;
const st_card: u32 = 1 << 8;
const st_error: u32 = 1 << 15;
const reset_all: u8 = 1;
const reset_cmd: u8 = 2;
const reset_dat: u8 = 4;
const with_data: u16 = 0x20;
const xfer_count: u16 = 1 << 1;
const xfer_read: u16 = 1 << 4;
const xfer_multi: u16 = 1 << 5;

// Broadcom's configuration block.
const cfg_at = 0x400;
const cfg_ctrl = 0x00;
const cfg_ctrl_present_test: u32 = 1 << 31;
const cfg_ctrl_present_level: u32 = 1 << 30;
const cfg_pin_sel = 0x44;
const cfg_cq_capability = 0x4c;

pub const Host = struct {
    base: u64,
    hz: u64,
    /// The clock the controller divides, in Hz.
    base_clock: u64 = 0,
    version3: bool = false,
    /// Ask the device for DDR50 (see `wantsDdr50`).
    try_ddr50: bool = false,
    /// The last failure's error bits (the status register's upper
    /// half), 0xffff for no answer and 0xfffe for lines never free.
    last_error: u32 = 0,
    /// What the registers held before this driver touched them.
    found_caps: u32 = 0,
    found_present: u32 = 0,
    found_ctrl: u32 = 0,
    commands: u64 = 0,

    fn r32(h: *const Host, off: u64) *volatile u32 {
        return @ptrFromInt(h.base + off);
    }
    fn r16(h: *const Host, off: u64) *volatile u16 {
        return @ptrFromInt(h.base + off);
    }
    fn r8(h: *const Host, off: u64) *volatile u8 {
        return @ptrFromInt(h.base + off);
    }

    fn late(_: *const Host, end: u64) bool {
        return @as(i64, @bitCast(end -% usys.cycles())) <= 0;
    }

    /// Reset the controller, power the device at 3.3 V, clock it at
    /// 400 kHz. `brcm`: Broadcom's block is there and is set as the
    /// vendor kernel sets it for a device that is always present.
    /// `mhz`: the clock the controller divides, for one that does not
    /// say (0: as its capabilities say).
    pub fn open(base: u64, brcm: bool, mhz: u64) ?Host {
        var h: Host = .{ .base = base, .hz = usys.cycleHz() };
        h.found_caps = h.r32(r_caps).*;
        h.found_present = h.r32(r_present).*;
        if (brcm) h.found_ctrl = h.r32(cfg_at + cfg_ctrl).*;
        h.version3 = h.r16(r_version).* & 0xff >= 2;
        h.base_clock = mhz * 1_000_000;
        if (h.base_clock == 0) {
            const from_caps: u64 = if (h.version3) (h.found_caps >> 8) & 0xff else (h.found_caps >> 8) & 0x3f;
            h.base_clock = from_caps * 1_000_000;
        }
        if (h.base_clock == 0) return null;
        if (brcm) {
            // No card-detect line: say the device is there.
            const ctrl = h.r32(cfg_at + cfg_ctrl);
            ctrl.* = (ctrl.* & ~cfg_ctrl_present_level) | cfg_ctrl_present_test;
            // The timer's frequency for the controller's queueing
            // engine, which the vendor kernel always writes.
            h.r32(cfg_at + cfg_cq_capability).* = (3 << 12) | @as(u32, @intCast(h.base_clock / 1_000_000));
        }
        h.r8(r_reset).* = reset_all;
        const end = usys.cycles() +% h.hz;
        while (h.r8(r_reset).* & reset_all != 0) {
            if (h.late(end)) return null;
        }
        h.r8(r_power).* = 0x0e; // 3.3 V
        h.r8(r_power).* = 0x0f; // and on
        h.r8(r_timeout).* = 0x0e; // the longest data timeout
        h.r32(r_status_en).* = 0xffff_feff; // every status but the device's own interrupt
        h.r32(r_signal_en).* = 0; // polled
        h.r32(r_status).* = 0xffff_ffff;
        if (brcm) {
            // SD signalling on the pins, not eMMC's.
            const sel = h.r32(cfg_at + cfg_pin_sel);
            sel.* = (sel.* & ~@as(u32, 3)) | 2;
        }
        h.setClock(400_000);
        usys.sleepMs(20);
        return h;
    }

    fn recover(h: *Host) void {
        h.r8(r_reset).* = reset_cmd | reset_dat;
        const end = usys.cycles() +% h.hz / 10;
        while (h.r8(r_reset).* & (reset_cmd | reset_dat) != 0) {
            if (h.late(end)) break;
        }
        h.r32(r_status).* = 0xffff_ffff;
    }

    /// Wait for any of `mask` in the status register; null on the
    /// controller's error bit or after `ms`.
    fn wait(h: *Host, mask: u32, ms: u64) ?u32 {
        const end = usys.cycles() +% ms * h.hz / 1000;
        var spins: u32 = 0;
        while (true) {
            const st = h.r32(r_status).*;
            if (st & st_error != 0) {
                h.last_error = st >> 16;
                h.recover();
                return null;
            }
            if (st & mask != 0) {
                h.r32(r_status).* = st & mask;
                return st & mask;
            }
            if (h.late(end)) {
                h.last_error = 0xffff;
                h.recover();
                return null;
            }
            spins += 1;
            if (spins % 4096 == 0) usys.yield();
        }
    }

    fn issue(h: *Host, index: u6, arg: u32, flags: u16, data: bool) ?u32 {
        const busy = if (data or flags & 3 == 3) present_cmd_busy | present_dat_busy else present_cmd_busy;
        const end = usys.cycles() +% h.hz;
        while (h.r32(r_present).* & busy != 0) {
            if (h.late(end)) {
                h.last_error = 0xfffe;
                h.recover();
                return null;
            }
        }
        h.commands += 1;
        h.r32(r_status).* = 0xffff_ffff;
        h.r32(r_arg).* = arg;
        h.r16(r_cmd).* = (@as(u16, index) << 8) | flags | (if (data) with_data else 0);
        _ = h.wait(st_cmd_done, 1000) orelse return null;
        return h.r32(r_resp).*;
    }

    fn respFlags(resp: sdio.Resp) u16 {
        return switch (resp) {
            .none => 0x00,
            .short => 0x1a, // 48 bits, checksum and index checked
            .short_busy => 0x1b,
            .short_unchecked => 0x02,
        };
    }

    // The interface lib/sdio.zig asks for.

    pub fn command(h: *Host, index: u6, arg: u32, resp: sdio.Resp) ?u32 {
        return h.issue(index, arg, respFlags(resp), false);
    }

    pub fn read(h: *Host, index: u6, arg: u32, buf: []u8, block: u16) bool {
        return h.move(index, arg, buf.ptr, buf.len, block, true);
    }

    pub fn write(h: *Host, index: u6, arg: u32, buf: []const u8, block: u16) bool {
        return h.move(index, arg, @constCast(buf.ptr), buf.len, block, false);
    }

    fn move(h: *Host, index: u6, arg: u32, ptr: [*]u8, len: usize, block: u16, in: bool) bool {
        if (block == 0 or len % block != 0) return false;
        const count = len / block;
        h.r16(r_blksize).* = block;
        h.r16(r_blkcnt).* = @intCast(count);
        h.r16(r_xfer).* = (if (in) xfer_read else 0) | (if (count > 1) xfer_multi | xfer_count else 0);
        _ = h.issue(index, arg, respFlags(.short), true) orelse return false;
        var at: usize = 0;
        for (0..count) |_| {
            _ = h.wait(if (in) st_read_ready else st_write_ready, 2000) orelse return false;
            // A block goes through the data register a word at a
            // time; one that is not whole words ends with a part word.
            var done: usize = 0;
            while (done < block) : (done += 4) {
                const n = @min(4, block - done);
                if (in) {
                    const w = h.r32(r_data).*;
                    for (0..n) |i| ptr[at + done + i] = @truncate(w >> @intCast(8 * i));
                } else {
                    var w: u32 = 0;
                    for (0..n) |i| w |= @as(u32, ptr[at + done + i]) << @intCast(8 * i);
                    h.r32(r_data).* = w;
                }
            }
            at += block;
        }
        return h.wait(st_xfer_done, 5000) != null;
    }

    /// The device's clock at `want` Hz or the nearest below it.
    pub fn setClock(h: *Host, want: u32) void {
        h.r16(r_clock).* = 0;
        var n: u64 = 0;
        if (want < h.base_clock) {
            n = (h.base_clock + 2 * @as(u64, want) - 1) / (2 * @as(u64, want));
            if (!h.version3) {
                var p: u64 = 1;
                while (p < n and p < 128) p *= 2;
                n = p;
            }
            n = @min(n, if (h.version3) @as(u64, 1023) else 128);
        }
        const div: u16 = @intCast(((n & 0xff) << 8) | (((n >> 8) & 3) << 6));
        h.r16(r_clock).* = div | 1;
        const end = usys.cycles() +% h.hz / 10;
        while (h.r16(r_clock).* & 2 == 0) {
            if (h.late(end)) break;
        }
        h.r16(r_clock).* = div | 1 | 4;
    }

    pub fn setWide(h: *Host) void {
        h.r8(r_hostctl).* = h.r8(r_hostctl).* | 0x02;
    }

    pub fn setHighSpeed(h: *Host) void {
        h.r8(r_hostctl).* = h.r8(r_hostctl).* | 0x04;
    }

    /// Whether DDR50 is to be asked of the device: the board says
    /// (its devicetree's `sd-uhs-ddr50`), through whoever opened this.
    pub fn wantsDdr50(h: *Host) bool {
        return h.try_ddr50;
    }

    /// The controller's part of the change to 1.8 V signalling, after
    /// the device has been told (CMD11): the device is holding its
    /// first data line low; the clock stops, the controller changes,
    /// and with the clock back the device lets the line go
    /// (core.c, mmc_host_set_uhs_voltage; sdhci.c,
    /// sdhci_start_signal_voltage_switch). False when the line was
    /// not low, the controller did not keep the setting, or the line
    /// stayed low.
    pub fn lowVoltage(h: *Host) bool {
        if (h.r32(r_present).* & present_dat0 != 0) return false;
        const clock = h.r16(r_clock).*;
        h.r16(r_clock).* = clock & ~clock_to_card;
        h.r16(r_hostctl2).* = h.r16(r_hostctl2).* | ctl2_low_voltage;
        usys.sleepMs(10);
        if (h.r16(r_hostctl2).* & ctl2_low_voltage == 0) return false;
        h.r16(r_clock).* = clock;
        usys.sleepMs(1);
        return h.r32(r_present).* & present_dat0 != 0;
    }

    /// The controller's timing for DDR50, with the clock to the device
    /// stopped while it changes; `setClock` follows
    /// (sdhci.c, sdhci_set_ios and sdhci_set_uhs_signaling).
    pub fn setDdr50(h: *Host) void {
        h.r16(r_clock).* = h.r16(r_clock).* & ~clock_to_card;
        h.r8(r_hostctl).* = h.r8(r_hostctl).* | 0x04;
        h.r16(r_hostctl2).* = (h.r16(r_hostctl2).* & ~ctl2_mode_mask) | ctl2_ddr50;
    }

    pub fn sleepMs(_: *Host, ms: u32) void {
        usys.sleepMs(ms);
    }

    /// Have the controller raise its interrupt when the device asks
    /// for attention (the SDIO card interrupt, on the second data line
    /// between transfers), and for nothing else: commands and data are
    /// still waited for by reading the status.
    ///
    /// On four lines the controller samples the line in the gaps and
    /// LATCHES what it saw: the status stays set, and the interrupt
    /// raised, after the device has stopped asking. It is let go only
    /// by taking the status's enable away, and looked for again when
    /// the enable is put back (the controller specification's note on
    /// "Card Interrupt"; sdhci.c, sdhci_enable_sdio_irq, which Linux
    /// calls around every service). `cardHeard` and `cardListen` are
    /// those two halves. The first cut took the status for the line's
    /// level, never took the enable away, and the interrupt came 5 000
    /// times a second for nothing (Pi 5, 2026-12-06).
    pub fn cardInterrupt(h: *Host, on: bool) void {
        if (on) {
            h.r32(r_status_en).* |= st_card;
            h.r32(r_signal_en).* = st_card;
        } else {
            h.r32(r_signal_en).* = 0;
            h.r32(r_status_en).* &= ~st_card;
        }
    }

    /// The device's asking has been noted: let the latch go. Nothing
    /// is looked for until `cardListen`.
    pub fn cardHeard(h: *Host) void {
        h.r32(r_status_en).* &= ~st_card;
    }

    /// Look for the device asking again, after it has been seen to.
    /// One that is still asking, or asked meanwhile, raises at once.
    pub fn cardListen(h: *Host) void {
        h.r32(r_status_en).* |= st_card;
    }

    /// Whether the device is asking now (when the interrupt is on).
    pub fn cardAsking(h: *Host) bool {
        return h.r32(r_status).* & st_card != 0;
    }

    /// Power off: the device's supply and clock gone.
    pub fn close(h: *Host) void {
        h.r16(r_clock).* = 0;
        h.r8(r_power).* = 0;
    }
};
