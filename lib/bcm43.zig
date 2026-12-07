//! Broadcom/Cypress FullMAC Wi-Fi chips on SDIO (the CYW43455 of the
//! Raspberry Pi 5; the family Linux's brcmfmac drives): finding the
//! chip, loading its firmware, and the commands and frames that go
//! between host and firmware afterwards.
//!
//! "FullMAC": the chip's own firmware does the 802.11 work (scanning,
//! joining, sealing each frame). The host loads that firmware into the
//! chip's memory at every start, then speaks to it in two ways over
//! SDIO function 2: control messages (a command number and a buffer;
//! "iovars" are named variables carried by two of the commands) and
//! Ethernet-shaped frames in and out. Function 1 is a window onto the
//! chip's internal bus (the "backplane"), used to find its cores and
//! write its memory.
//!
//! PURE library over `sdio.Card`: what it knows of hardware is the
//! chip, not the board or the controller. Everything here is from the
//! Linux driver's source (drivers/net/wireless/broadcom/brcm80211/
//! brcmfmac: sdio.c, bcmsdh.c, chip.c, firmware.c, bcdc.c, fwil.c,
//! common.c); the names in comments are its.
//!
//! The firmware is Cypress's, fetched by tools/fetch-wifi-firmware.sh
//! and handed in as bytes.

const std = @import("std");
const sdio = @import("sdio.zig");

pub const Error = sdio.Error || error{
    /// The clock request register did not hold what was written.
    ClockRefused,
    /// The chip's clock never came up.
    NoClock,
    /// Nothing answers where the chip's identity is.
    NoChip,
    /// A chip, but not one this driver knows.
    UnknownChip,
    /// Its table of cores is missing one this driver needs.
    NoCore,
    /// A core would not leave reset.
    CoreStuck,
    /// The memory the firmware goes in has no size, or the firmware
    /// and its settings do not fit.
    NoRoom,
    /// The settings text holds nothing.
    BadSettings,
    /// The firmware did not start: function 2 never came ready.
    FirmwareDead,
    /// It started and then stopped itself.
    FirmwareHalted,
    /// No room in the firmware's window for another message.
    NoCredit,
    /// No answer to a control message in time.
    NoAnswer,
    /// The firmware answered with an error (its code is in `fw_status`).
    Refused,
    /// A frame's two length words disagree.
    BadFrame,
    /// A message larger than this driver's buffers.
    TooLong,
};

// Function 1's own registers (sdio.h, SBSDIO_*).
const f1_watermark = 0x10008;
const f1_device_ctl = 0x10009;
const f1_window_low = 0x1000a;
const f1_window_mid = 0x1000b;
const f1_window_high = 0x1000c;
const f1_frame_ctl = 0x1000d;
const f1_clock = 0x1000e;
const f1_pullup = 0x1000f;
const f1_rframe_lo = 0x1001b;
const f1_rframe_hi = 0x1001c;
const f1_mes_busy = 0x1001d;
const f1_wakeup = 0x1001e;
const f1_sleep = 0x1001f;

const clk_force_alp: u8 = 0x01;
const clk_force_ht: u8 = 0x02;
const clk_alp_req: u8 = 0x08;
const clk_ht_req: u8 = 0x10;
const clk_hw_off: u8 = 0x20;
const clk_alp_avail: u8 = 0x40;
const clk_ht_avail: u8 = 0x80;
const clk_avail: u8 = 0xc0;

/// The chip's first core is always here (SI_ENUM_BASE_DEFAULT).
pub const enum_base: u32 = 0x1800_0000;
const cc_caps_ext = 0xac;
const cc_eromptr = 0xfc;
const pmu_control = 0x600;
const pmu_caps = 0x604;
const pmu_chipctl_addr = 0x650;
const pmu_chipctl_data = 0x654;

// A core's wrapper (bcma_regs.h).
const wrap_ioctl = 0x408;
const wrap_reset = 0x800;
const ioctl_clk: u32 = 0x1;
const ioctl_fgc: u32 = 0x2;
const cr4_cpuhalt: u32 = 0x20;
const d11_phyclk: u32 = 0x04;
const d11_phyreset: u32 = 0x08;

// Core ids (bcma.h).
pub const core_chipcommon: u16 = 0x800;
pub const core_d11: u16 = 0x812;
pub const core_pmu: u16 = 0x827;
pub const core_sdiod: u16 = 0x829;
pub const core_cr4: u16 = 0x83e;

// The SDIO device core's registers (sdio.h, struct sdpcmd_regs).
const sd_intstatus = 0x20;
const sd_hostintmask = 0x24;
const sd_tosbmailbox = 0x40;
const sd_tosbmailboxdata = 0x48;
const sd_tohostmailboxdata = 0x4c;

const int_fc_change: u32 = 0x20;
const int_frame: u32 = 0x40;
const int_host: u32 = 0x80;
const int_chipactive: u32 = 1 << 29;
const host_int_mask: u32 = 0x2000_00f0;
const smb_nak: u32 = 1;
const smb_int_ack: u32 = 2;
const hmb_nak_handled: u32 = 0x1;
const hmb_fw_halt: u32 = 0x10;
const sdpcm_version: u32 = 4;

/// A frame between host and firmware: 4 bytes of length and its
/// complement, 8 of sequence, channel and where the payload starts.
pub const hdr_len = 12;
pub const Channel = enum(u4) { control = 0, event = 1, data = 2, glom = 3, _ };
const first_read = 64;
/// The largest frame either way: a control message of 1518 bytes or an
/// Ethernet frame, with the headers.
pub const frame_max = 2048;
/// The largest superframe taken: several frames sent as one.
pub const glom_max = 32768;

// Commands (fwil.h).
pub const c_up: u32 = 2;
pub const c_down: u32 = 3;
pub const c_set_infra: u32 = 20;
pub const c_set_auth: u32 = 22;
pub const c_get_bssid: u32 = 23;
pub const c_set_ssid: u32 = 26;
pub const c_disassoc: u32 = 52;
pub const c_set_pm: u32 = 86;
pub const c_get_rssi: u32 = 127;
pub const c_get_bss_info: u32 = 136;
pub const c_get_rate: u32 = 12;
pub const c_get_var: u32 = 262;
pub const c_set_var: u32 = 263;
const bcdc_len = 16;
const bcdc_error: u32 = 0x01;
const bcdc_set: u32 = 0x02;
/// The most a control message's payload may be here.
pub const payload_max = 1500;

pub const Core = struct {
    base: u32 = 0,
    wrap: u32 = 0,
    rev: u8 = 0,
    found: bool = false,
};

/// How far `attach`, `download` and `start` got: what a failure is a
/// failure of. A driver logs this beside the error.
pub const Stage = enum {
    card,
    function1,
    clock,
    identity,
    cores,
    halt,
    memory,
    firmware_write,
    settings_write,
    run,
    full_clock,
    function2,
    ready,
};

/// What `poll` hands a frame to.
///     event(payload: []const u8) void    an event frame, from its
///                                        Ethernet header
///     data(payload: []const u8) void     a received Ethernet frame
pub fn Chip(comptime Host: type) type {
    return struct {
        const Self = @This();
        const Card = sdio.Card(Host);

        card: Card,
        stage: Stage = .card,
        /// The last word or byte read on the way to a failure.
        seen: u32 = 0,
        window: u32 = 0xffff_ffff,
        /// The identity word: id, revision, package, cores, bus type.
        id_word: u32 = 0,
        id: u16 = 0,
        rev: u8 = 0,
        cc: Core = .{},
        pmu: Core = .{},
        arm: Core = .{},
        sdiod: Core = .{},
        d11: Core = .{},
        ram_base: u32 = 0,
        ram_size: u32 = 0,
        running: bool = false,
        tx_seq: u8 = 255,
        tx_max: u8 = 0,
        reqid: u16 = 0,
        /// The firmware's error code from the last refused message.
        fw_status: i32 = 0,
        /// Frames whose sequence was not the one expected (counted, as
        /// Linux does; nothing is done about it).
        rx_gaps: u32 = 0,
        rx_seq: u8 = 0,
        rx_any: bool = false,
        frames_in: u64 = 0,
        frames_out: u64 = 0,
        ctl_len: usize = 0,
        ctl_ready: bool = false,
        /// Frames refused for their header, and the first such header.
        bad_frames: u32 = 0,
        bad_header: [16]u8 = @splat(0),
        /// The room each frame of the next superframe takes, from its
        /// descriptor; frames taken out of superframes; superframes
        /// (or the rest of one) given up on.
        glom_room: [32]u16 = undefined,
        glom_n: usize = 0,
        glommed: u64 = 0,
        glom_lost: u32 = 0,
        /// The last `poll` stopped with frames still waiting: the
        /// next one reads on without being told there are any.
        more: bool = false,
        rx: [glom_max]u8 = undefined,
        tx: [frame_max]u8 = undefined,
        ctl: [frame_max]u8 = undefined,

        // ------------------------------------------------ the backplane

        fn setWindow(c: *Self, addr: u32) Error!void {
            const bar = addr & 0xffff_8000;
            if (bar == c.window) return;
            c.window = 0xffff_ffff;
            try c.card.writeByte(1, f1_window_low, @truncate(bar >> 8));
            try c.card.writeByte(1, f1_window_mid, @truncate(bar >> 16));
            try c.card.writeByte(1, f1_window_high, @truncate(bar >> 24));
            c.window = bar;
        }

        pub fn read32(c: *Self, addr: u32) Error!u32 {
            try c.setWindow(addr);
            var b: [4]u8 = undefined;
            try c.card.read(1, (addr & 0x7fff) | 0x8000, &b, true);
            return std.mem.readInt(u32, &b, .little);
        }

        pub fn write32(c: *Self, addr: u32, value: u32) Error!void {
            try c.setWindow(addr);
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, value, .little);
            try c.card.write(1, (addr & 0x7fff) | 0x8000, &b, true);
        }

        /// A run of the chip's memory, a window (32 KiB) at a time.
        /// `data.len` is a multiple of four.
        pub fn memWrite(c: *Self, addr: u32, data: []const u8) Error!void {
            var at: usize = 0;
            while (at < data.len) {
                const a = addr + @as(u32, @intCast(at));
                const n = @min(data.len - at, 0x8000 - (a & 0x7fff), 2048);
                try c.setWindow(a);
                try c.card.write(1, (a & 0x7fff) | 0x8000, data[at .. at + n], true);
                at += n;
            }
        }

        pub fn memRead(c: *Self, addr: u32, out: []u8) Error!void {
            var at: usize = 0;
            while (at < out.len) {
                const a = addr + @as(u32, @intCast(at));
                const n = @min(out.len - at, 0x8000 - (a & 0x7fff), 2048);
                try c.setWindow(a);
                try c.card.read(1, (a & 0x7fff) | 0x8000, out[at .. at + n], true);
                at += n;
            }
        }

        // ------------------------------------------------------- cores

        fn coreDisable(c: *Self, core: Core, prereset: u32, reset: u32) Error!void {
            if (try c.read32(core.wrap + wrap_reset) & 1 == 0) {
                try c.write32(core.wrap + wrap_ioctl, prereset | ioctl_fgc | ioctl_clk);
                _ = try c.read32(core.wrap + wrap_ioctl);
                try c.write32(core.wrap + wrap_reset, 1);
                var tries: u32 = 0;
                while (try c.read32(core.wrap + wrap_reset) != 1) : (tries += 1) {
                    if (tries == 10) return Error.CoreStuck;
                    c.card.host.sleepMs(1);
                }
            }
            try c.write32(core.wrap + wrap_ioctl, reset | ioctl_fgc | ioctl_clk);
            _ = try c.read32(core.wrap + wrap_ioctl);
        }

        fn coreReset(c: *Self, core: Core, prereset: u32, reset: u32, postreset: u32) Error!void {
            try c.coreDisable(core, prereset, reset);
            var tries: u32 = 0;
            while (try c.read32(core.wrap + wrap_reset) & 1 != 0) : (tries += 1) {
                if (tries == 50) return Error.CoreStuck;
                try c.write32(core.wrap + wrap_reset, 0);
                c.card.host.sleepMs(1);
            }
            try c.write32(core.wrap + wrap_ioctl, postreset | ioctl_clk);
            _ = try c.read32(core.wrap + wrap_ioctl);
        }

        /// The chip's table of cores (brcmf_chip_dmp_erom_scan): each
        /// core's id, and where its registers and its wrapper are.
        fn scan(c: *Self) Error!void {
            var at = try c.read32(enum_base + cc_eromptr);
            var left: u32 = 512; // descriptors; a real table is under a hundred
            while (left > 0) : (left -= 1) {
                const a = try c.read32(at);
                at += 4;
                if (a & 0xf == 0xf) return; // the end
                if (a & 1 == 0 or a & 0xf != 0x1) continue;
                const id: u16 = @truncate((a & 0x000f_ff00) >> 8);
                const b = try c.read32(at);
                at += 4;
                if (b & 0xf != 0x1) return Error.NoCore;
                const nmw = (b & 0x0007_c000) >> 14;
                const nsw = (b & 0x00f8_0000) >> 19;
                if (nmw + nsw == 0 and id != core_pmu) continue;
                var core: Core = .{ .rev = @truncate(b >> 24) };
                if (!try c.regions(&at, &core)) continue;
                core.found = true;
                switch (id) {
                    core_chipcommon => c.cc = core,
                    core_pmu => c.pmu = core,
                    core_cr4 => c.arm = core,
                    core_sdiod => c.sdiod = core,
                    core_d11 => c.d11 = core,
                    else => {},
                }
            }
            return Error.NoCore;
        }

        /// One core's address descriptors (brcmf_chip_dmp_get_regaddr):
        /// its first small register region and its wrapper.
        fn regions(c: *Self, at: *u32, core: *Core) Error!bool {
            var d = try c.read32(at.*);
            at.* += 4;
            var wrap_type: u32 = 2; // a slave wrapper
            if (d & 0xf == 0x3) {
                wrap_type = 3; // a master port first: the master's wrapper
            } else if (d & 0x7 == 0x5) {
                at.* -= 4;
            } else {
                at.* -= 4;
                return false;
            }
            while (core.base == 0 or core.wrap == 0) {
                while (true) {
                    d = try c.read32(at.*);
                    at.* += 4;
                    if (d & 0xf == 0xf) {
                        at.* -= 4;
                        return false;
                    }
                    if (d & 0x7 == 0x5 or d & 0xf == 0x1) break;
                }
                if (d & 0xf == 0x1) {
                    // The next core's: this one has what it has.
                    at.* -= 4;
                    return true;
                }
                if (d & 0x8 != 0) at.* += 4; // the address's upper half
                const size_type = (d & 0x30) >> 4;
                if (size_type == 3) {
                    const size = try c.read32(at.*);
                    at.* += 4;
                    if (size & 0x8 != 0) at.* += 4;
                }
                if (size_type != 0 and size_type != 1) continue;
                const kind = (d & 0xc0) >> 6;
                if (core.base == 0 and kind == 0) core.base = d & 0xffff_f000;
                if (core.wrap == 0 and kind == wrap_type) core.wrap = d & 0xffff_f000;
            }
            return true;
        }

        // ------------------------------------------------------ attach

        /// From a powered chip on a controller clocking at 400 kHz to
        /// one identified, its processor halted, ready for firmware.
        /// `c` is where the driver lives: a failure leaves `stage`
        /// and `seen` in it.
        pub fn attach(c: *Self, host: *Host) Error!void {
            c.* = .{ .card = undefined };
            c.stage = .card;
            c.card = try Card.init(host);
            c.stage = .function1;
            try c.card.setBlockSize(1, 64);
            try c.card.enable(1, 100);

            // Ask for the chip's low-power clock and wait for it
            // (brcmf_sdio_buscoreprep).
            c.stage = .clock;
            try c.card.writeByte(1, f1_clock, clk_hw_off | clk_alp_req);
            var clk = try c.card.readByte(1, f1_clock);
            c.seen = clk;
            if (clk & ~clk_avail != clk_hw_off | clk_alp_req) return Error.ClockRefused;
            var waited: u32 = 0;
            while (clk & clk_avail == 0) : (waited += 1) {
                if (waited == 1000) return Error.NoClock;
                host.sleepMs(1);
                clk = try c.card.readByte(1, f1_clock);
                c.seen = clk;
            }
            try c.card.writeByte(1, f1_clock, clk_hw_off | clk_force_alp);
            host.sleepMs(1);
            try c.card.writeByte(1, f1_pullup, 0);

            c.stage = .identity;
            c.id_word = try c.read32(enum_base);
            c.seen = c.id_word;
            if (c.id_word == 0 or c.id_word == 0xffff_ffff) return Error.NoChip;
            c.id = @truncate(c.id_word);
            c.rev = @truncate((c.id_word >> 16) & 0xf);
            // Bus type 1: cores described by a table (AXI). The older
            // kind is older chips.
            if (c.id_word >> 28 != 1) return Error.UnknownChip;
            if (c.id != 0x4345 and c.id != 43454) return Error.UnknownChip;

            c.stage = .cores;
            try c.scan();
            if (!c.cc.found or !c.arm.found or !c.sdiod.found) return Error.NoCore;
            // The power unit's registers: its own core on newer chips,
            // chipcommon's on the rest (brcmf_chip_get_pmu).
            if (!(c.pmu.found and c.cc.rev >= 35 and try c.read32(c.cc.base + cc_caps_ext) & 0x40 != 0)) c.pmu = c.cc;

            // The processor held, the radio's core in reset
            // (brcmf_chip_cr4_set_passive).
            c.stage = .halt;
            const halted = try c.read32(c.arm.wrap + wrap_ioctl) & cr4_cpuhalt;
            try c.coreReset(c.arm, halted, cr4_cpuhalt, cr4_cpuhalt);
            if (c.d11.found) try c.coreDisable(c.d11, d11_phyreset | d11_phyclk, d11_phyclk);

            // How much memory the firmware has (brcmf_chip_tcm_ramsize).
            c.stage = .memory;
            c.ram_base = 0x198000;
            const cap = try c.read32(c.arm.base + 0x04);
            const banks = (cap & 0xf) + ((cap & 0xf0) >> 4);
            var size: u32 = 0;
            var i: u32 = 0;
            while (i < banks) : (i += 1) {
                try c.write32(c.arm.base + 0x40, i);
                const info = try c.read32(c.arm.base + 0x44);
                const unit: u32 = if (info & 0x200 != 0) 1024 else 8192;
                size += ((info & 0x7f) + 1) * unit;
            }
            c.seen = size;
            if (size == 0 or size > 4 << 20) return Error.NoRoom;
            c.ram_size = size;

            // Keep the chip's SDIO side awake, let go of the radio's
            // reset, reload the power unit's resources
            // (brcmf_sdio_probe_attach's tail).
            const sleep = try c.card.readByte(1, f1_sleep);
            if (sleep & 1 == 0) try c.card.writeByte(1, f1_sleep, sleep | 1);
            const ctl = try c.card.readByte(0, 0xf1);
            try c.card.writeByte(0, 0xf1, ctl | 0x02);
            const pc = try c.read32(c.pmu.base + pmu_control);
            try c.write32(c.pmu.base + pmu_control, pc | (2 << 13));
            try c.card.writeByte(1, f1_clock, 0);
        }

        // ---------------------------------------------------- firmware

        /// Write the firmware and the board's settings into the chip
        /// and let its processor go (brcmf_sdio_download_firmware).
        /// `settings` is the text file as shipped; `scratch` holds its
        /// converted form (as long as the text, and 16 more).
        pub fn download(c: *Self, firmware: []const u8, settings: []const u8, scratch: []u8) Error!void {
            c.stage = .firmware_write;
            if (firmware.len < 4) return Error.NoRoom;
            const nv = nvram(settings, scratch) orelse return Error.BadSettings;
            const fw_len = (firmware.len + 3) & ~@as(usize, 3);
            if (fw_len + nv.len > c.ram_size) return Error.NoRoom;

            try c.card.writeByte(1, f1_clock, clk_alp_req);
            var waited: u32 = 0;
            while (try c.card.readByte(1, f1_clock) & clk_avail == 0) : (waited += 1) {
                if (waited == 1000) return Error.NoClock;
                c.card.host.sleepMs(1);
            }

            // The image, whole words; a tail that is not a word is
            // padded with zeros.
            const whole = firmware.len & ~@as(usize, 3);
            try c.memWrite(c.ram_base, firmware[0..whole]);
            if (whole != firmware.len) {
                var tail: [4]u8 = @splat(0);
                @memcpy(tail[0 .. firmware.len - whole], firmware[whole..]);
                try c.memWrite(c.ram_base + @as(u32, @intCast(whole)), &tail);
            }
            c.stage = .settings_write;
            try c.memWrite(c.ram_base + c.ram_size - @as(u32, @intCast(nv.len)), nv);

            // Clear what the chip's SDIO side has pending, put the
            // firmware's first word where the processor starts, and
            // release it (brcmf_chip_cr4_set_active).
            c.stage = .run;
            try c.write32(c.sdiod.base + sd_intstatus, 0xffff_ffff);
            try c.memWrite(0, firmware[0..4]);
            try c.coreReset(c.arm, cr4_cpuhalt, 0, 0);
            try c.card.writeByte(1, f1_clock, 0);
        }

        /// Wait for the firmware to come up and open the frame path
        /// (brcmf_sdio_firmware_callback, after the download).
        pub fn start(c: *Self) Error!void {
            const host = c.card.host;
            c.stage = .full_clock;
            try c.card.writeByte(1, f1_clock, clk_ht_req);
            var clk: u8 = 0;
            var waited: u32 = 0;
            while (true) : (waited += 1) {
                clk = try c.card.readByte(1, f1_clock);
                c.seen = clk;
                if (clk & clk_avail == clk_avail) break;
                if (waited == 1000) return Error.FirmwareDead;
                host.sleepMs(1);
            }
            try c.card.writeByte(1, f1_clock, clk | clk_force_ht);
            try c.write32(c.sdiod.base + sd_tosbmailboxdata, sdpcm_version << 16);

            c.stage = .function2;
            try c.card.setBlockSize(2, 512);
            c.card.enable(2, 3000) catch |e| {
                if (e == Error.NotReady) return Error.FirmwareDead;
                return e;
            };
            try c.write32(c.sdiod.base + sd_hostintmask, host_int_mask);
            // The 43455's own flow-control marks (sdio.c,
            // CY_43455_F2_WATERMARK and CY_43455_MES_WATERMARK).
            try c.card.writeByte(1, f1_watermark, 0x60);
            const dc = try c.card.readByte(1, f1_device_ctl);
            try c.card.writeByte(1, f1_device_ctl, dc | 0x10);
            try c.card.writeByte(1, f1_mes_busy, 0x50 | 0x80);

            // A chip that can save and restore its state while asleep
            // has its clock forced by other means (brcmf_sdio_sr_init);
            // one that cannot gets back the clock it had.
            const pmurev = try c.read32(c.pmu.base + pmu_caps) & 0xff;
            var sr = false;
            if (pmurev >= 17) {
                try c.write32(c.pmu.base + pmu_chipctl_addr, 3);
                sr = try c.read32(c.pmu.base + pmu_chipctl_data) & (1 << 2) != 0;
            }
            if (sr) {
                const wake = try c.card.readByte(1, f1_wakeup);
                try c.card.writeByte(1, f1_wakeup, wake | 0x02);
                try c.card.writeByte(0, 0xf0, 0x06);
                try c.card.writeByte(1, f1_clock, clk_force_ht);
            } else try c.card.writeByte(1, f1_clock, clk);
            c.running = true;
            c.stage = .ready;
        }

        // ------------------------------------------------------ frames

        /// Send one frame on a channel. `payload` is already in
        /// `c.tx` after the header (see `txPayload`).
        fn send(c: *Self, channel: Channel, len: usize) Error!void {
            const window = c.tx_max -% c.tx_seq;
            if (window == 0 or window & 0x80 != 0) return Error.NoCredit;
            const total = hdr_len + len;
            if (total > frame_max) return Error.TooLong;
            std.mem.writeInt(u16, c.tx[0..2], @intCast(total), .little);
            std.mem.writeInt(u16, c.tx[2..4], ~@as(u16, @intCast(total)), .little);
            c.tx[4] = c.tx_seq;
            c.tx[5] = @intFromEnum(channel);
            c.tx[6] = 0;
            c.tx[7] = hdr_len;
            @memset(c.tx[8..12], 0);
            const padded = (total + 3) & ~@as(usize, 3);
            @memset(c.tx[total..padded], 0);
            try c.setWindow(c.cc.base);
            try c.card.write(2, 0x8000, c.tx[0..padded], true);
            c.tx_seq +%= 1;
            c.frames_out += 1;
        }

        /// Where a frame's payload is written before `send`.
        fn txPayload(c: *Self) []u8 {
            return c.tx[hdr_len..];
        }

        /// An Ethernet frame out to the network.
        pub fn sendData(c: *Self, frame: []const u8) Error!void {
            if (frame.len + 4 > frame_max - hdr_len) return Error.TooLong;
            const p = c.txPayload();
            // The data header: protocol version 2, then priority, the
            // interface (0) and no extra offset.
            p[0..4].* = .{ 0x20, 0, 0, 0 };
            @memcpy(p[4..][0..frame.len], frame);
            try c.send(.data, 4 + frame.len);
        }

        /// Take what the firmware has for the host: its mailbox, and
        /// every frame waiting. Control answers are kept for
        /// `control`; events and data go to `sink`. Returns how many
        /// frames were taken.
        pub fn poll(c: *Self, sink: anytype) Error!u32 {
            var status = try c.read32(c.sdiod.base + sd_intstatus) & host_int_mask;
            // Frames left waiting by the last call are still there,
            // and the firmware says "a frame" once, when the first
            // came: without this they waited for the next to arrive.
            if (c.more) status |= int_frame;
            c.more = false;
            if (status == 0) return 0;
            try c.write32(c.sdiod.base + sd_intstatus, status);
            if (status & int_host != 0) {
                const mail = try c.read32(c.sdiod.base + sd_tohostmailboxdata);
                try c.write32(c.sdiod.base + sd_tosbmailbox, smb_int_ack);
                if (mail & hmb_fw_halt != 0) {
                    c.running = false;
                    return Error.FirmwareHalted;
                }
                if (mail & hmb_nak_handled != 0) status |= int_frame;
            }
            if (status & int_frame == 0) return 0;
            var taken: u32 = 0;
            while (true) {
                const got = c.readFrame(sink) catch |e| {
                    // The bus failed partway through a frame: the
                    // chip is told to drop it and send it again, as
                    // for one whose header was bad.
                    c.rxFail() catch {};
                    return e;
                };
                if (!got) break;
                taken += 1;
                if (taken == 50) {
                    c.more = true;
                    break;
                }
            }
            return taken;
        }

        /// One frame from function 2; false when there is none.
        ///
        /// The firmware may send several frames as one (a "glom"): a
        /// descriptor frame on the glom channel listing the room each
        /// takes, then a superframe, a header of its own followed by
        /// the frames, each with its own header, in that room
        /// (brcmf_sdio_rxglom). This firmware does it unasked.
        fn readFrame(c: *Self, sink: anytype) Error!bool {
            try c.setWindow(c.cc.base);
            try c.card.read(2, 0x8000, c.rx[0..first_read], false);
            const len: usize = std.mem.readInt(u16, c.rx[0..2], .little);
            const chk = std.mem.readInt(u16, c.rx[2..4], .little);
            if (len == 0 and chk == 0) return false;
            const glom = c.rx[5] & 0xf == @intFromEnum(Channel.glom);
            const most: usize = if (glom) glom_max else frame_max;
            if (@as(u16, @intCast(len)) ^ chk != 0xffff or len < hdr_len or len > most) {
                return c.badFrame();
            }
            if (len > first_read) {
                const rest = (len - first_read + 3) & ~@as(usize, 3);
                if (first_read + rest > most) return c.badFrame();
                try c.card.read(2, 0x8000, c.rx[first_read .. first_read + rest], false);
            }
            const seq = c.rx[4];
            if (c.rx_any and seq != c.rx_seq +% 1) c.rx_gaps += 1;
            c.rx_seq = seq;
            c.rx_any = true;
            c.noteWindow(c.rx[9]);
            const doff: usize = c.rx[7];
            if (doff < hdr_len or doff > len) return true;
            if (!glom) {
                c.deliver(c.rx[0..len], sink);
                return true;
            }
            if (c.rx[5] & 0x80 != 0) {
                // The descriptor: the room each frame of the
                // superframe to come takes, two bytes each.
                const d = c.rx[doff..len];
                c.glom_n = 0;
                if (d.len == 0 or d.len % 2 != 0 or d.len / 2 > c.glom_room.len) return true;
                for (0..d.len / 2) |i| c.glom_room[i] = std.mem.readInt(u16, d[2 * i ..][0..2], .little);
                c.glom_n = d.len / 2;
                return true;
            }
            // The superframe. Without the descriptor there is no
            // telling where its frames start.
            const n = c.glom_n;
            c.glom_n = 0;
            if (n == 0) {
                c.glom_lost += 1;
                return true;
            }
            var at: usize = 0;
            for (c.glom_room[0..n], 0..) |room, i| {
                // The first frame's room holds the superframe's
                // header too.
                const from = if (i == 0) doff else at;
                at += room;
                if (from + hdr_len > len) break;
                const sub = c.rx[from..];
                const sublen: usize = std.mem.readInt(u16, sub[0..2], .little);
                const subchk = std.mem.readInt(u16, sub[2..4], .little);
                if (@as(u16, @intCast(sublen)) ^ subchk != 0xffff or sublen < hdr_len or from + sublen > len) {
                    c.glom_lost += 1;
                    break;
                }
                c.rx_seq = sub[4];
                c.noteWindow(sub[9]);
                const sdoff: usize = sub[7];
                if (sdoff < hdr_len or sdoff > sublen) continue;
                c.glommed += 1;
                c.deliver(sub[0..sublen], sink);
            }
            return true;
        }

        fn noteWindow(c: *Self, max: u8) void {
            c.tx_max = max;
            // A window that makes no sense is cut to two (sdio.c does
            // the same, and says so).
            if (c.tx_max -% c.tx_seq > 0x40) c.tx_max = c.tx_seq +% 2;
        }

        /// One whole frame, header checked, to whoever it is for.
        fn deliver(c: *Self, f: []const u8, sink: anytype) void {
            const payload = f[f[7]..];
            c.frames_in += 1;
            switch (@as(Channel, @enumFromInt(f[5] & 0xf))) {
                .control => {
                    if (payload.len > c.ctl.len) return;
                    @memcpy(c.ctl[0..payload.len], payload);
                    c.ctl_len = payload.len;
                    c.ctl_ready = true;
                },
                .event, .data => {
                    // The data header: its fourth byte is how many
                    // more words come before the frame.
                    if (payload.len < 4) return;
                    const skip = 4 + @as(usize, payload[3]) * 4;
                    if (skip > payload.len) return;
                    if (f[5] & 0xf == @intFromEnum(Channel.event)) sink.event(payload[skip..]) else sink.data(payload[skip..]);
                },
                else => {},
            }
        }

        /// A frame whose header cannot be believed: remembered (the
        /// first one's header whole, for whoever reports it), the chip
        /// told to drop it and send it again, and no more read this
        /// round. Not an error of the link: Linux carries on too.
        fn badFrame(c: *Self) Error!bool {
            if (c.bad_frames == 0) @memcpy(&c.bad_header, c.rx[0..16]);
            c.bad_frames += 1;
            try c.rxFail();
            return false;
        }

        /// After a frame that cannot be trusted: have the chip drop
        /// what it was sending (brcmf_sdio_rxfail).
        fn rxFail(c: *Self) Error!void {
            try c.card.writeByte(0, sdio.cccr_abort, 2);
            try c.card.writeByte(1, f1_frame_ctl, 0x01);
            var tries: u32 = 0;
            while (tries < 10) : (tries += 1) {
                const hi = try c.card.readByte(1, f1_rframe_hi);
                const lo = try c.card.readByte(1, f1_rframe_lo);
                if (hi == 0 and lo == 0) break;
            }
            try c.write32(c.sdiod.base + sd_tosbmailbox, smb_nak);
        }

        // ---------------------------------------------- control messages

        /// One control message and its answer. `payload` goes with
        /// the command; the answer's payload (as much as fits) is
        /// copied to `out`, and its length returned. Frames that
        /// arrive meanwhile go to `sink`.
        pub fn control(c: *Self, cmd: u32, set: bool, payload: []const u8, out: []u8, sink: anytype) Error!usize {
            if (payload.len > payload_max) return Error.TooLong;
            // Before any frame has come the firmware's window is one
            // message wide; after that, wait for room.
            var waited: u32 = 0;
            while (true) : (waited += 1) {
                const window = c.tx_max -% c.tx_seq;
                if (window != 0 and window & 0x80 == 0) break;
                if (waited == 2500) return Error.NoCredit;
                _ = try c.poll(sink);
                c.card.host.sleepMs(1);
            }
            c.reqid +%= 1;
            const p = c.txPayload();
            // A query's buffer is as long as the answer may be.
            const len = @max(payload.len, if (set) 0 else @min(out.len, payload_max));
            std.mem.writeInt(u32, p[0..4], cmd, .little);
            std.mem.writeInt(u32, p[4..8], @intCast(len), .little);
            std.mem.writeInt(u32, p[8..12], (@as(u32, c.reqid) << 16) | (if (set) bcdc_set else 0), .little);
            std.mem.writeInt(u32, p[12..16], 0, .little);
            @memset(p[bcdc_len..][0..len], 0);
            @memcpy(p[bcdc_len..][0..payload.len], payload);
            c.ctl_ready = false;
            try c.send(.control, bcdc_len + len);

            waited = 0;
            while (true) : (waited += 1) {
                _ = try c.poll(sink);
                if (c.ctl_ready) {
                    c.ctl_ready = false;
                    if (c.ctl_len >= bcdc_len) {
                        const flags = std.mem.readInt(u32, c.ctl[8..12], .little);
                        if (flags >> 16 == c.reqid) {
                            if (flags & bcdc_error != 0) {
                                c.fw_status = @bitCast(std.mem.readInt(u32, c.ctl[12..16], .little));
                                return Error.Refused;
                            }
                            const n = @min(out.len, c.ctl_len - bcdc_len);
                            @memcpy(out[0..n], c.ctl[bcdc_len..][0..n]);
                            return n;
                        }
                    }
                    continue; // an answer to something older
                }
                if (waited == 2500) return Error.NoAnswer;
                c.card.host.sleepMs(1);
            }
        }

        /// Read a named variable of the firmware's into `out`.
        pub fn getVar(c: *Self, name: []const u8, out: []u8, sink: anytype) Error!usize {
            var q: [64]u8 = undefined;
            if (name.len + 1 > q.len) return Error.TooLong;
            @memcpy(q[0..name.len], name);
            q[name.len] = 0;
            return c.control(c_get_var, false, q[0 .. name.len + 1], out, sink);
        }

        /// Set one: its name, a zero byte, the value.
        pub fn setVar(c: *Self, name: []const u8, value: []const u8, sink: anytype) Error!void {
            var q: [payload_max]u8 = undefined;
            if (name.len + 1 + value.len > q.len) return Error.TooLong;
            @memcpy(q[0..name.len], name);
            q[name.len] = 0;
            @memcpy(q[name.len + 1 ..][0..value.len], value);
            _ = try c.control(c_set_var, true, q[0 .. name.len + 1 + value.len], &.{}, sink);
        }

        pub fn setVarInt(c: *Self, name: []const u8, value: u32, sink: anytype) Error!void {
            var v: [4]u8 = undefined;
            std.mem.writeInt(u32, &v, value, .little);
            try c.setVar(name, &v, sink);
        }

        /// A command whose whole argument is one number.
        pub fn setInt(c: *Self, cmd: u32, value: u32, sink: anytype) Error!void {
            var v: [4]u8 = undefined;
            std.mem.writeInt(u32, &v, value, .little);
            _ = try c.control(cmd, true, &v, &.{}, sink);
        }

        // ------------------------------------------------------- joining

        /// The events a station needs: its join's outcome, the link
        /// coming and going, a scan's results.
        pub fn stationEvents(c: *Self, sink: anytype) Error!void {
            try c.setVar("event_msgs", &eventMask(&.{
                ev_set_ssid, ev_deauth, ev_deauth_ind, ev_disassoc, ev_disassoc_ind, ev_link, ev_escan_result,
            }), sink);
        }

        /// Ask the firmware to join the network named `ssid`
        /// (cfg80211.c, brcmf_cfg80211_connect, the SET_SSID way).
        /// `rsn`: this station's RSN element for a WPA2 network, whose
        /// handshake the host then does (the firmware's own supplicant
        /// is told to stay out); empty for an open one. The outcome
        /// comes as an event, `ev_set_ssid`, its address the access
        /// point's.
        pub fn join(c: *Self, ssid: []const u8, rsn: []const u8, at: ?JoinAt, sink: anytype) Error!void {
            if (ssid.len == 0 or ssid.len > 32) return Error.TooLong;
            try c.setInt(c_set_infra, 1, sink);
            try c.setInt(c_set_auth, 0, sink); // open-system authentication, as WPA2 uses
            try c.setVarInt("wsec", if (rsn.len != 0) wsec_aes else 0, sink);
            try c.setVarInt("wpa_auth", if (rsn.len != 0) wpa2_auth_psk else 0, sink);
            // A firmware built without a supplicant has no such
            // variable, and that is as good as off.
            c.setVarInt("sup_wpa", 0, sink) catch |e| if (e != Error.Refused) return e;
            try c.setVar("wpaie", rsn, sink);
            // The name, and then, for one access point of that name,
            // its address and the one channel it is on (cfg80211.c,
            // brcmf_cfg80211_connect: brcmf_join_params). The name
            // alone leaves the choice to the firmware, which takes
            // the loudest and gives up if that one will not have it.
            var p: [52]u8 = @splat(0);
            std.mem.writeInt(u32, p[0..4], @intCast(ssid.len), .little);
            @memcpy(p[4..][0..ssid.len], ssid);
            if (at) |t| {
                @memcpy(p[36..42], &t.bssid);
                std.mem.writeInt(u32, p[44..48], 1, .little);
                std.mem.writeInt(u16, p[48..50], t.chanspec, .little);
            }
            _ = try c.control(c_set_ssid, true, if (at != null) &p else p[0..36], &.{}, sink);
        }

        /// Leave the network.
        pub fn leave(c: *Self, sink: anytype) Error!void {
            var p: [12]u8 = @splat(0);
            _ = try c.control(c_disassoc, true, &p, &.{}, sink);
        }

        /// The network this station is joined to, as the firmware
        /// holds it; the slices point into `buf`.
        pub fn currentBss(c: *Self, buf: []u8, sink: anytype) Error!?Bss {
            if (buf.len < 256) return Error.TooLong;
            var q: [4]u8 = undefined;
            std.mem.writeInt(u32, &q, @intCast(@min(buf.len, payload_max)), .little);
            const n = try c.control(c_get_bss_info, false, &q, buf, sink);
            if (n < 4) return null;
            return parseBss(buf[4..n]);
        }

        /// The rate the firmware is sending at now, in half megabits a
        /// second (cfg80211.c, brcmf_cfg80211_get_station: its
        /// BRCMF_C_GET_RATE). It moves with the signal; 0 while not
        /// joined.
        pub fn rate(c: *Self, sink: anytype) Error!u32 {
            const q: [4]u8 = @splat(0);
            var out: [4]u8 = @splat(0);
            if (try c.control(c_get_rate, false, &q, &out, sink) < 4) return 0;
            const r = std.mem.readInt(u32, &out, .little);
            // The firmware's "none" is all ones.
            return if (r > 20_000) 0 else r;
        }

        /// Install a CCMP key (cfg80211.c, brcmf_cfg80211_add_key and
        /// struct brcmf_wsec_key_le). `peer`: the access point, for
        /// the key between it and this station (index 0); null for a
        /// group key, with the packet number the network has reached.
        pub fn installKey(c: *Self, index: u8, key: *const [16]u8, peer: ?[6]u8, rsc: ?[6]u8, sink: anytype) Error!void {
            var k: [164]u8 = @splat(0);
            defer std.crypto.secureZero(u8, &k);
            std.mem.writeInt(u32, k[0..4], index, .little);
            std.mem.writeInt(u32, k[4..8], 16, .little);
            @memcpy(k[8..24], key);
            std.mem.writeInt(u32, k[112..116], algo_aes_ccm, .little);
            if (rsc) |r| {
                std.mem.writeInt(u32, k[132..136], 1, .little);
                k[140..144].* = .{ r[2], r[3], r[4], r[5] };
                k[144..146].* = .{ r[0], r[1] };
            }
            if (peer) |a| @memcpy(k[156..162], &a);
            try c.setVar("wsec_key", &k, sink);
            // The copy in the transmit buffer too.
            std.crypto.secureZero(u8, &c.tx);
        }

        /// The regulatory table, in pieces (brcmf_c_download_blob).
        pub fn loadClm(c: *Self, blob: []const u8, sink: anytype) Error!void {
            const chunk = 1400;
            var buf: [12 + chunk]u8 = undefined;
            var at: usize = 0;
            while (at < blob.len or blob.len == 0) {
                const n = @min(chunk, blob.len - at);
                var flag: u16 = 1 << 12;
                if (at == 0) flag |= 0x0002;
                if (at + n == blob.len) flag |= 0x0004;
                std.mem.writeInt(u16, buf[0..2], flag, .little);
                std.mem.writeInt(u16, buf[2..4], 2, .little);
                std.mem.writeInt(u32, buf[4..8], @intCast(n), .little);
                std.mem.writeInt(u32, buf[8..12], 0, .little);
                @memcpy(buf[12..][0..n], blob[at .. at + n]);
                try c.setVar("clmload", buf[0 .. 12 + n], sink);
                at += n;
                if (blob.len == 0) break;
            }
        }
    };
}

// --------------------------------------------------------------- events
//
// The firmware tells the host what happens (a network found, the link
// up or down) in frames of its own on the event channel: an Ethernet
// header of type 0x886c, Broadcom's header, then the event
// (fweh.h, struct brcmf_event; everything big-endian).

const wsec_aes: u32 = 4;
const wpa2_auth_psk: u32 = 0x80;
const algo_aes_ccm: u32 = 4;
/// An event's flag: the link is up (`ev_link`).
pub const event_flag_link: u16 = 1;
pub const ev_set_ssid: u32 = 0;
pub const ev_deauth: u32 = 5;
pub const ev_deauth_ind: u32 = 6;
pub const ev_disassoc: u32 = 11;
pub const ev_disassoc_ind: u32 = 12;
pub const ev_link: u32 = 16;
pub const ev_escan_result: u32 = 69;
/// An event's status: done, or one of several results.
pub const status_success: u32 = 0;
pub const status_partial: u32 = 8;
/// The mask of events is this many bytes (Linux has sent 18 to these
/// firmwares for years).
const event_mask_len = 18;

pub const Event = struct {
    kind: u32,
    status: u32,
    reason: u32,
    flags: u16,
    /// Whose event: the access point's address, for most.
    addr: [6]u8,
    data: []const u8,
};

/// An event frame as `poll` hands it to a sink; null when it is not
/// one of the firmware's (the type, Broadcom's mark, the subtype).
pub fn parseEvent(frame: []const u8) ?Event {
    if (frame.len < 72) return null;
    if (std.mem.readInt(u16, frame[12..14], .big) != 0x886c) return null;
    if (!std.mem.eql(u8, frame[19..22], &.{ 0x00, 0x10, 0x18 })) return null;
    if (std.mem.readInt(u16, frame[22..24], .big) != 1) return null;
    const m = frame[24..72];
    const datalen: usize = std.mem.readInt(u32, m[20..24], .big);
    if (72 + datalen > frame.len) return null;
    return .{
        .flags = std.mem.readInt(u16, m[2..4], .big),
        .kind = std.mem.readInt(u32, m[4..8], .big),
        .status = std.mem.readInt(u32, m[8..12], .big),
        .reason = std.mem.readInt(u32, m[12..16], .big),
        .addr = m[24..30].*,
        .data = frame[72 .. 72 + datalen],
    };
}

/// One network a scan found.
/// One access point to join, of those with a network's name.
pub const JoinAt = struct { bssid: [6]u8, chanspec: u16 };

/// Which 802.11 a link is, by what the access point offers of what
/// these chips do (they stop at 802.11ac).
pub const Standard = enum(u8) {
    unknown = 0,
    /// 5 GHz with neither of the later two.
    a = 1,
    /// 2.4 GHz with neither (802.11b's rates are a part of it).
    g = 2,
    n = 3,
    ac = 4,

    pub fn text(s: Standard) []const u8 {
        return switch (s) {
            .unknown => "",
            .a => "802.11a",
            .g => "802.11g",
            .n => "802.11n",
            .ac => "802.11ac",
        };
    }
};

/// How wide a channel the firmware's channel word says, in MHz
/// (brcmu_d11.h, the BRCMU_CHSPEC_D11AC_BW values); 0 for one this
/// does not know.
pub fn widthMhz(chanspec: u16) u8 {
    return switch (chanspec & 0x3800) {
        0x1000 => 20,
        0x1800 => 40,
        0x2000 => 80,
        0x2800 => 160,
        else => 0,
    };
}

/// Whether the channel word is of the 5 GHz band.
pub fn is5Ghz(chanspec: u16) bool {
    return chanspec & 0xc000 == 0xc000;
}

pub const Bss = struct {
    bssid: [6]u8,
    /// The firmware's word for its channel and width, as it gave it.
    chanspec: u16 = 0,
    ssid: []const u8,
    channel: u8,
    /// Signal strength, dBm.
    rssi: i16,
    /// The capability field of its beacon: bit 4 is "privacy" (it
    /// seals its frames, by whatever means its elements say).
    capability: u16,
    /// Its beacon's information elements.
    ies: []const u8,

    /// The newest standard it offers that these chips do: its "VHT
    /// capabilities" element (191) on 5 GHz is 802.11ac, its "HT
    /// capabilities" (45) 802.11n.
    pub fn standard(b: Bss) Standard {
        const five = is5Ghz(b.chanspec);
        if (five and b.element(191) != null) return .ac;
        if (b.element(45) != null) return .n;
        return if (five) .a else .g;
    }

    /// The element with this id, whole (from its id byte).
    pub fn element(b: Bss, id: u8) ?[]const u8 {
        var at: usize = 0;
        while (at + 2 <= b.ies.len) {
            const len: usize = b.ies[at + 1];
            if (at + 2 + len > b.ies.len) return null;
            if (b.ies[at] == id) return b.ies[at .. at + 2 + len];
            at += 2 + len;
        }
        return null;
    }
};

/// The network in a scan-result event's data (struct
/// brcmf_escan_result_le holding one struct brcmf_bss_info_le; the
/// firmware sends one an event). Null when it holds none or is cut.
pub fn parseScanResult(data: []const u8) ?Bss {
    if (data.len < 12 + 128) return null;
    if (std.mem.readInt(u16, data[10..12], .little) == 0) return null;
    return parseBss(data[12..]);
}

/// One network's record (struct brcmf_bss_info_le).
pub fn parseBss(b: []const u8) ?Bss {
    if (b.len < 128) return null;
    const length: usize = std.mem.readInt(u32, b[4..8], .little);
    if (length < 128 or length > b.len) return null;
    const ssid_len: usize = b[18];
    if (ssid_len > 32) return null;
    const ie_off: usize = std.mem.readInt(u16, b[116..118], .little);
    const ie_len: usize = std.mem.readInt(u32, b[120..124], .little);
    if (ie_off + ie_len > length) return null;
    const chanspec = std.mem.readInt(u16, b[72..74], .little);
    return .{
        .bssid = b[8..14].*,
        .chanspec = chanspec,
        .capability = std.mem.readInt(u16, b[16..18], .little),
        .ssid = b[19 .. 19 + ssid_len],
        // An 802.11n network says its control channel; the channel
        // word's low byte is the centre of a wide one.
        .channel = if (b[81] != 0 and b[88] != 0) b[88] else @truncate(chanspec),
        .rssi = @bitCast(std.mem.readInt(u16, b[78..80], .little)),
        .ies = b[ie_off .. ie_off + ie_len],
    };
}

/// The request for a scan of every channel for every network
/// (cfg80211.c, brcmf_run_escan with nothing asked for in particular):
/// the value of the `escan` variable.
pub fn scanRequest() [72]u8 {
    var p: [72]u8 = @splat(0);
    std.mem.writeInt(u32, p[0..4], 1, .little); // the request's version
    std.mem.writeInt(u16, p[4..6], 1, .little); // start
    std.mem.writeInt(u16, p[6..8], 0x1234, .little); // echoed in each result
    const q = p[8..];
    // No one network (36 bytes of zero), any access point, any kind.
    @memset(q[36..42], 0xff);
    q[42] = 2;
    q[43] = 0; // active scanning
    // Probes a channel and the three dwell times: the firmware's own.
    @memset(q[44..60], 0xff);
    return p;
}

/// The value of the `event_msgs` variable that turns on exactly
/// `kinds`.
pub fn eventMask(kinds: []const u32) [event_mask_len]u8 {
    var m: [event_mask_len]u8 = @splat(0);
    for (kinds) |k| {
        if (k / 8 < m.len) m[k / 8] |= @as(u8, 1) << @intCast(k % 8);
    }
    return m;
}

/// The board's settings as the firmware wants them: each `key=value`
/// line of the text followed by a zero byte, comments and blank lines
/// gone; then zeros to a multiple of four, and a last word that is
/// the length in words with its complement above it
/// (brcmf_fw_nvram_strip and what follows it in firmware.c). Null
/// when the text holds no setting or `out` is too small.
pub fn nvram(text: []const u8, out: []u8) ?[]const u8 {
    var n: usize = 0;
    var has_boardrev = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        // A line is a setting when it starts with a printable
        // character other than '#', has no space or control character
        // before its '=', and has an '='.
        var line = raw;
        while (line.len > 0 and (line[0] == ' ' or line[0] == '\t' or line[0] == '\r')) line = line[1..];
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        var ok = eq > 0;
        for (line[0..eq]) |ch| {
            if (ch <= 0x20 or ch >= 0x7f) ok = false;
        }
        if (!ok) continue;
        // The value runs to the first character that is not printable.
        var end = eq + 1;
        while (end < line.len and line[end] >= 0x20 and line[end] < 0x7f) end += 1;
        const entry = line[0..end];
        if (std.mem.startsWith(u8, entry, "RAW1")) continue;
        if (std.mem.startsWith(u8, entry, "boardrev=")) has_boardrev = true;
        if (n + entry.len + 1 > out.len) return null;
        @memcpy(out[n..][0..entry.len], entry);
        out[n + entry.len] = 0;
        n += entry.len + 1;
    }
    if (n == 0) return null;
    if (!has_boardrev) {
        const extra = "boardrev=0xff";
        if (n + extra.len + 1 > out.len) return null;
        @memcpy(out[n..][0..extra.len], extra);
        out[n + extra.len] = 0;
        n += extra.len + 1;
    }
    const padded = (n + 1 + 3) & ~@as(usize, 3);
    if (padded + 4 > out.len) return null;
    @memset(out[n..padded], 0);
    const words: u32 = @intCast(padded / 4);
    std.mem.writeInt(u32, out[padded..][0..4], (~words << 16) | (words & 0xffff), .little);
    return out[0 .. padded + 4];
}

test {
    _ = @import("bcm43_test.zig");
}
