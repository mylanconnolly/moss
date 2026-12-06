//! SDIO: a card that is a device rather than storage (a Wi-Fi chip,
//! say), reached by the SD commands for I/O. The card's start-up, its
//! registers one byte at a time (CMD52) and in runs (CMD53), its
//! functions and their block sizes. SDIO Simplified Specification 3.00.
//!
//! PURE library over a host controller it is handed: whatever issues
//! the commands (a standard SD host controller's driver, or a test's
//! model of a card) is a type with
//!     command(index: u6, arg: u32, resp: Resp) ?u32
//!     read(index: u6, arg: u32, buf: []u8, block: u16) bool
//!     write(index: u6, arg: u32, buf: []const u8, block: u16) bool
//!     setClock(hz: u32) void
//!     setWide() void                 four data lines
//!     setHighSpeed() void            the controller's high-speed timing
//!     sleepMs(ms: u32) void
//! `read` and `write` move `buf.len` bytes as blocks of `block` bytes
//! (one block when `buf.len == block`).
//!
//! A host that can run the bus at DDR50 (data on both edges of 50 MHz,
//! twice high speed) says so with three more declarations, and a card
//! that offers it is put in that mode:
//!     wantsDdr50() bool
//!     lowVoltage() bool              its part of the change to 1.8 V
//!                                    signalling, after the card has
//!                                    been told; false when the lines
//!                                    did not do what they should
//!     setDdr50() void                the controller's timing for it
//!
//! Not done: the speeds that need tuning (SDR50, SDR104), cards that
//! are storage as well.

const std = @import("std");

/// What a command's answer looks like to the controller.
pub const Resp = enum {
    none,
    /// 48 bits, checked (R1, R5, R6).
    short,
    /// The same, the card holding the data line busy after it (R1b).
    short_busy,
    /// 48 bits with no checksum or index to check (R4).
    short_unchecked,
};

pub const Error = error{
    /// No answer to the I/O start-up command: no card, or not an SDIO one.
    NoCard,
    /// It never finished its own start-up.
    Busy,
    /// It does not run at 3.3 V.
    Voltage,
    /// A command went unanswered or its answer carried an error flag.
    Io,
    /// A function did not come ready in time.
    NotReady,
    /// The card agreed to 1.8 V signalling and the change did not
    /// take. Only cutting its power brings it back.
    VoltageSwitch,
};

// The card's common registers (function 0).
pub const cccr_rev = 0x00;
pub const cccr_io_enable = 0x02;
pub const cccr_io_ready = 0x03;
pub const cccr_int_enable = 0x04;
pub const cccr_int_pending = 0x05;
pub const cccr_abort = 0x06;
pub const cccr_bus = 0x07;
pub const cccr_caps = 0x08;
pub const cccr_speed = 0x13;
pub const cccr_uhs = 0x14;
/// CMD5: the host can signal at 1.8 V / the card will change to it.
const ocr_s18: u32 = 1 << 24;
const uhs_ddr50: u8 = 0x04;
/// The speed register's bus speed select (bits 3 to 1) for DDR50.
const speed_select_mask: u8 = 0x0e;
const speed_select_ddr50: u8 = 4 << 1;
const caps_multi_block: u8 = 0x02;
const speed_supported: u8 = 0x01;
const speed_enable: u8 = 0x02;

/// R5's flags (bits 15 to 8) that mean the command failed: checksum,
/// illegal command, error, function number, out of range.
const r5_errors: u32 = 0xcb00;

pub fn Card(comptime Host: type) type {
    return struct {
        const Self = @This();

        host: *Host,
        rca: u32 = 0,
        /// How many functions beside function 0 (1 to 7).
        functions: u3 = 0,
        multi_block: bool = false,
        high_speed: bool = false,
        /// Data on both clock edges (DDR50), and what led there: the
        /// card agreed to change to 1.8 V signalling (or said nothing,
        /// as one already at 1.8 V does), and its UHS register.
        ddr50: bool = false,
        low_voltage: bool = false,
        uhs_caps: u8 = 0,
        /// Each function's block size as last set (0: never).
        block: [8]u16 = @splat(0),
        /// The last command that failed, for whoever reports it.
        failed_cmd: u6 = 0,
        failed_arg: u32 = 0,

        /// From power-on to a selected card on four lines at the best
        /// speed 3.3 V gives. The controller is already powered and
        /// clocking at 400 kHz.
        pub fn init(host: *Host) Error!Self {
            var c: Self = .{ .host = host };
            // A card left running by whatever came before: reset its
            // I/O side (best effort; a fresh card ignores it), then
            // the idle command.
            _ = c.host.command(52, arg52(true, 0, cccr_abort, 0x08), .short);
            _ = c.host.command(0, 0, .none);

            // What voltages it takes; then ask for 3.2 to 3.4 V until
            // its start-up is done (bit 31).
            const can_ddr = comptime @hasDecl(Host, "wantsDdr50");
            const want_ddr = can_ddr and c.host.wantsDdr50();
            const first = c.cmd(5, 0, .short_unchecked) catch return Error.NoCard;
            const window: u32 = first & 0x0030_0000;
            if (window == 0) return Error.Voltage;
            var ocr: u32 = 0;
            var tries: u32 = 0;
            while (tries < 100) : (tries += 1) {
                ocr = try c.cmd(5, window | (if (want_ddr) ocr_s18 else 0), .short_unchecked);
                if (ocr & (1 << 31) != 0) break;
                c.host.sleepMs(10);
            } else return Error.Busy;
            c.functions = @truncate(ocr >> 28);

            // A card that will change to 1.8 V signalling is told to
            // (CMD11), holds its lines low, and lets them go when the
            // host has changed too (core.c, mmc_set_uhs_voltage). One
            // that is at 1.8 V already does not offer, and the faster
            // modes are still asked of it below (sdio.c says so of
            // the specification's 3.1.2).
            if (can_ddr and want_ddr and ocr & ocr_s18 != 0) {
                _ = try c.cmd(11, 0, .short);
                c.host.sleepMs(1);
                if (!c.host.lowVoltage()) return Error.VoltageSwitch;
                c.low_voltage = true;
            }

            const r6 = try c.cmd(3, 0, .short);
            c.rca = r6 >> 16;
            _ = try c.cmd(7, c.rca << 16, .short_busy);

            const caps = try c.readByte(0, cccr_caps);
            c.multi_block = caps & caps_multi_block != 0;
            const speed = try c.readByte(0, cccr_speed);
            if (want_ddr and (try c.readByte(0, cccr_rev)) & 0x0f >= 3) {
                c.uhs_caps = try c.readByte(0, cccr_uhs);
            }
            if (can_ddr and c.uhs_caps & uhs_ddr50 != 0) {
                // Four lines first, then the mode on the card, then
                // on the controller, then the clock (sdio.c,
                // mmc_sdio_init_uhs_card). No tuning: that is for the
                // single-edge modes above 50 MHz.
                const bus = try c.readByte(0, cccr_bus);
                try c.writeByte(0, cccr_bus, (bus & ~@as(u8, 0x03)) | 0x02);
                c.host.setWide();
                try c.writeByte(0, cccr_speed, (speed & ~speed_select_mask) | speed_select_ddr50);
                c.host.setDdr50();
                c.host.setClock(50_000_000);
                c.ddr50 = true;
                return c;
            }
            if (speed & speed_supported != 0) {
                try c.writeByte(0, cccr_speed, speed | speed_enable);
                c.host.setHighSpeed();
                c.high_speed = true;
            }
            c.host.setClock(if (c.high_speed) 50_000_000 else 25_000_000);
            const bus = try c.readByte(0, cccr_bus);
            try c.writeByte(0, cccr_bus, (bus & ~@as(u8, 0x03)) | 0x02);
            c.host.setWide();
            return c;
        }

        fn cmd(c: *Self, index: u6, arg: u32, resp: Resp) Error!u32 {
            return c.host.command(index, arg, resp) orelse {
                c.failed_cmd = index;
                c.failed_arg = arg;
                return Error.Io;
            };
        }

        fn arg52(out: bool, func: u3, addr: u32, value: u8) u32 {
            return (@as(u32, @intFromBool(out)) << 31) | (@as(u32, func) << 28) | ((addr & 0x1ffff) << 9) | value;
        }

        fn arg53(out: bool, func: u3, addr: u32, blocks: bool, incr: bool, count: u32) u32 {
            return (@as(u32, @intFromBool(out)) << 31) | (@as(u32, func) << 28) | (@as(u32, @intFromBool(blocks)) << 27) |
                (@as(u32, @intFromBool(incr)) << 26) | ((addr & 0x1ffff) << 9) | (count & 0x1ff);
        }

        pub fn readByte(c: *Self, func: u3, addr: u32) Error!u8 {
            const r = try c.cmd(52, arg52(false, func, addr, 0), .short);
            if (r & r5_errors != 0) return c.flagged(52, addr);
            return @truncate(r);
        }

        pub fn writeByte(c: *Self, func: u3, addr: u32, value: u8) Error!void {
            const r = try c.cmd(52, arg52(true, func, addr, value), .short);
            if (r & r5_errors != 0) return c.flagged(52, addr);
        }

        fn flagged(c: *Self, index: u6, addr: u32) Error {
            c.failed_cmd = index;
            c.failed_arg = addr;
            return Error.Io;
        }

        /// Turn a function on and wait for it to say it is ready.
        pub fn enable(c: *Self, func: u3, timeout_ms: u32) Error!void {
            const bit = @as(u8, 1) << func;
            const on = try c.readByte(0, cccr_io_enable);
            try c.writeByte(0, cccr_io_enable, on | bit);
            var waited: u32 = 0;
            while (true) : (waited += 1) {
                if (try c.readByte(0, cccr_io_ready) & bit != 0) return;
                if (waited >= timeout_ms) return Error.NotReady;
                c.host.sleepMs(1);
            }
        }

        pub fn disable(c: *Self, func: u3) Error!void {
            const on = try c.readByte(0, cccr_io_enable);
            try c.writeByte(0, cccr_io_enable, on & ~(@as(u8, 1) << func));
        }

        pub fn setBlockSize(c: *Self, func: u3, size: u16) Error!void {
            const at: u32 = @as(u32, func) * 0x100 + 0x10;
            try c.writeByte(0, at, @truncate(size));
            try c.writeByte(0, at + 1, @truncate(size >> 8));
            c.block[func] = size;
        }

        /// The most one byte-mode command moves: the function's block
        /// size when it has one, 512 at most.
        fn byteMax(c: *const Self, func: u3) usize {
            return if (c.block[func] != 0) @min(c.block[func], 512) else 512;
        }

        /// `buf.len` bytes from a function's registers at `addr`:
        /// from successive addresses (`incr`) or all from the one (a
        /// FIFO). Whole blocks go as blocks when the card can; the
        /// rest in byte-mode commands.
        pub fn read(c: *Self, func: u3, addr: u32, buf: []u8, incr: bool) Error!void {
            var at: usize = 0;
            const bs: usize = c.block[func];
            if (c.multi_block and bs != 0) {
                while (buf.len - at >= bs) {
                    const blocks = @min((buf.len - at) / bs, 511);
                    const a = if (incr) addr + @as(u32, @intCast(at)) else addr;
                    const arg = arg53(false, func, a, true, incr, @intCast(blocks));
                    if (!c.host.read(53, arg, buf[at .. at + blocks * bs], @intCast(bs))) return c.flagged(53, a);
                    at += blocks * bs;
                }
            }
            while (at < buf.len) {
                const n = @min(buf.len - at, c.byteMax(func));
                const a = if (incr) addr + @as(u32, @intCast(at)) else addr;
                const arg = arg53(false, func, a, false, incr, @intCast(n & 0x1ff));
                if (!c.host.read(53, arg, buf[at .. at + n], @intCast(n))) return c.flagged(53, a);
                at += n;
            }
        }

        pub fn write(c: *Self, func: u3, addr: u32, buf: []const u8, incr: bool) Error!void {
            var at: usize = 0;
            const bs: usize = c.block[func];
            if (c.multi_block and bs != 0) {
                while (buf.len - at >= bs) {
                    const blocks = @min((buf.len - at) / bs, 511);
                    const a = if (incr) addr + @as(u32, @intCast(at)) else addr;
                    const arg = arg53(true, func, a, true, incr, @intCast(blocks));
                    if (!c.host.write(53, arg, buf[at .. at + blocks * bs], @intCast(bs))) return c.flagged(53, a);
                    at += blocks * bs;
                }
            }
            while (at < buf.len) {
                const n = @min(buf.len - at, c.byteMax(func));
                const a = if (incr) addr + @as(u32, @intCast(at)) else addr;
                const arg = arg53(true, func, a, false, incr, @intCast(n & 0x1ff));
                if (!c.host.write(53, arg, buf[at .. at + n], @intCast(n))) return c.flagged(53, a);
                at += n;
            }
        }
    };
}

// ------------------------------------------------------------- tests

/// A card for the tests here and for the drivers above this library:
/// the SDIO side of one (its start-up, the common registers, CMD52 and
/// CMD53 decoded and checked), with what is behind each function left
/// to `Device`:
///     regRead(func: u3, addr: u32) u8
///     regWrite(func: u3, addr: u32, value: u8) void
/// A command the specification would refuse fails here too, and
/// `violations` counts what a real card might let pass but should not
/// be sent.
pub fn TestCard(comptime Device: type) type {
    return struct {
        const Self = @This();

        dev: *Device,
        /// CMD5 answers busy this many times first.
        busy_for: u32 = 2,
        selected: bool = false,
        addressed: bool = false,
        io_enable: u8 = 0,
        bus: u8 = 0,
        speed: u8 = 0x01,
        block: [8]u16 = @splat(0),
        clock: u32 = 400_000,
        wide: bool = false,
        fast: bool = false,
        /// A card and host that do DDR50: the card offers the change
        /// to 1.8 V and says so in its UHS register.
        uhs: bool = false,
        /// The lines after CMD11 do not come back.
        stuck_low: bool = false,
        switching: bool = false,
        offered: bool = false,
        low_voltage: bool = false,
        ddr: bool = false,
        violations: u32 = 0,
        commands: u32 = 0,
        slept_ms: u64 = 0,

        pub fn command(t: *Self, index: u6, arg: u32, resp: Resp) ?u32 {
            _ = resp;
            t.commands += 1;
            switch (index) {
                0 => {
                    t.selected = false;
                    return 0;
                },
                5 => {
                    if (arg == 0) return 0x20ff_8000; // two functions, 2.7 to 3.6 V
                    if (arg & 0x00ff_8000 == 0) return null;
                    if (t.busy_for > 0) {
                        t.busy_for -= 1;
                        return 0x20ff_8000;
                    }
                    t.offered = t.uhs and arg & ocr_s18 != 0;
                    return 0xa0ff_8000 | (if (t.offered) ocr_s18 else 0);
                },
                11 => {
                    if (!t.offered or t.addressed) return null;
                    t.switching = true;
                    return 0;
                },
                3 => {
                    t.addressed = true;
                    return 0x0001_0000;
                },
                7 => {
                    if (!t.addressed or arg != 0x0001_0000) return null;
                    t.selected = true;
                    return 0;
                },
                52 => {
                    // The reset before anything is selected is allowed.
                    if (!t.selected) return null;
                    const out = arg >> 31 != 0;
                    const func: u3 = @truncate(arg >> 28);
                    const addr = (arg >> 9) & 0x1ffff;
                    if (out) {
                        t.regWrite(func, addr, @truncate(arg));
                        return 0x1000;
                    }
                    return 0x1000 | @as(u32, t.regRead(func, addr));
                },
                else => return null,
            }
        }

        fn regRead(t: *Self, func: u3, addr: u32) u8 {
            if (func != 0) {
                if (t.io_enable & (@as(u8, 1) << func) == 0) t.violations += 1;
                return t.dev.regRead(func, addr);
            }
            return switch (addr) {
                cccr_rev => 0x43,
                cccr_io_enable => t.io_enable,
                cccr_io_ready => t.io_enable & t.dev.ready(),
                cccr_bus => t.bus,
                cccr_caps => caps_multi_block,
                cccr_speed => t.speed,
                cccr_uhs => if (t.uhs) uhs_ddr50 | 0x01 else 0,
                0x10, 0x110, 0x210 => @truncate(t.block[addr >> 8]),
                0x11, 0x111, 0x211 => @truncate(t.block[addr >> 8] >> 8),
                else => t.dev.regRead(0, addr),
            };
        }

        fn regWrite(t: *Self, func: u3, addr: u32, value: u8) void {
            if (func != 0) {
                if (t.io_enable & (@as(u8, 1) << func) == 0) t.violations += 1;
                return t.dev.regWrite(func, addr, value);
            }
            switch (addr) {
                cccr_io_enable => t.io_enable = value,
                cccr_bus => t.bus = value,
                cccr_speed => t.speed = (t.speed & 1) | (value & 0x0e),
                cccr_abort => {},
                0x10, 0x110, 0x210 => t.block[addr >> 8] = (t.block[addr >> 8] & 0xff00) | value,
                0x11, 0x111, 0x211 => t.block[addr >> 8] = (t.block[addr >> 8] & 0x00ff) | (@as(u16, value) << 8),
                else => t.dev.regWrite(0, addr, value),
            }
        }

        /// CMD53's argument against what was asked to move.
        fn check53(t: *Self, index: u6, arg: u32, len: usize, block: u16, out: bool) ?struct { func: u3, addr: u32, incr: bool } {
            if (index != 53 or !t.selected) return null;
            if ((arg >> 31 != 0) != out) return null;
            const func: u3 = @truncate(arg >> 28);
            const count = arg & 0x1ff;
            if (arg & (1 << 27) != 0) {
                // Block mode: the function's own block size, a count of blocks.
                if (block != t.block[func] or block == 0 or count == 0 or count * block != len) return null;
            } else {
                const n: usize = if (count == 0) 512 else count;
                if (n != len or block != len) return null;
                if (t.block[func] != 0 and n > t.block[func]) t.violations += 1;
            }
            if (func != 0 and t.io_enable & (@as(u8, 1) << func) == 0) t.violations += 1;
            return .{ .func = func, .addr = (arg >> 9) & 0x1ffff, .incr = arg & (1 << 26) != 0 };
        }

        pub fn read(t: *Self, index: u6, arg: u32, buf: []u8, block: u16) bool {
            t.commands += 1;
            const x = t.check53(index, arg, buf.len, block, false) orelse return false;
            if (!x.incr) return t.dev.fifoRead(x.func, x.addr, buf);
            for (buf, 0..) |*b, i| b.* = t.regRead(x.func, x.addr + @as(u32, @intCast(i)));
            return true;
        }

        pub fn write(t: *Self, index: u6, arg: u32, buf: []const u8, block: u16) bool {
            t.commands += 1;
            const x = t.check53(index, arg, buf.len, block, true) orelse return false;
            if (@hasDecl(Device, "runWrite")) return t.dev.runWrite(x.func, x.addr, buf, x.incr);
            for (buf, 0..) |b, i| t.regWrite(x.func, if (x.incr) x.addr + @as(u32, @intCast(i)) else x.addr, b);
            return true;
        }

        pub fn setClock(t: *Self, hz: u32) void {
            t.clock = hz;
        }
        pub fn setWide(t: *Self) void {
            t.wide = true;
        }
        pub fn wantsDdr50(t: *Self) bool {
            return t.uhs;
        }
        pub fn lowVoltage(t: *Self) bool {
            if (!t.switching) t.violations += 1;
            t.switching = false;
            if (t.stuck_low) return false;
            t.low_voltage = true;
            return true;
        }
        pub fn setDdr50(t: *Self) void {
            // The card is told first, on four lines.
            if (!t.wide or t.speed & 0x0e != speed_select_ddr50) t.violations += 1;
            t.ddr = true;
        }
        pub fn setHighSpeed(t: *Self) void {
            t.fast = true;
        }
        pub fn sleepMs(t: *Self, ms: u32) void {
            t.slept_ms += ms;
            if (@hasDecl(Device, "tick")) t.dev.tick(ms);
        }
    };
}

const Ram = struct {
    mem: [3][1024]u8 = @splat(@splat(0)),
    ready_after_ms: u32 = 5,
    fifo_next: u8 = 0,

    fn ready(d: *Ram) u8 {
        return if (d.ready_after_ms == 0) 0xfe else 0;
    }
    fn tick(d: *Ram, ms: u32) void {
        d.ready_after_ms -|= ms;
    }
    fn regRead(d: *Ram, func: u3, addr: u32) u8 {
        return d.mem[func][addr % 1024];
    }
    fn regWrite(d: *Ram, func: u3, addr: u32, value: u8) void {
        d.mem[func][addr % 1024] = value;
    }
    fn fifoRead(d: *Ram, _: u3, _: u32, buf: []u8) bool {
        for (buf) |*b| {
            b.* = d.fifo_next;
            d.fifo_next +%= 1;
        }
        return true;
    }
};

test "a card is started, selected, and put on four lines at high speed" {
    var dev: Ram = .{};
    var host: TestCard(Ram) = .{ .dev = &dev };
    const card = try Card(TestCard(Ram)).init(&host);
    try std.testing.expectEqual(@as(u32, 1), card.rca);
    try std.testing.expectEqual(@as(u3, 2), card.functions);
    try std.testing.expect(card.multi_block and card.high_speed);
    try std.testing.expect(host.selected and host.wide and host.fast);
    try std.testing.expectEqual(@as(u32, 50_000_000), host.clock);
    try std.testing.expectEqual(@as(u8, 0x02), host.bus & 3);
    try std.testing.expectEqual(@as(u8, 0x03), host.speed);
    try std.testing.expectEqual(@as(u64, 20), host.slept_ms);
}

test "a card that offers it is put in DDR50: told to change voltage, four lines, the mode, the clock" {
    var dev: Ram = .{};
    var host: TestCard(Ram) = .{ .dev = &dev, .uhs = true };
    const card = try Card(TestCard(Ram)).init(&host);
    try std.testing.expect(card.ddr50 and card.low_voltage and !card.high_speed);
    try std.testing.expect(host.low_voltage and host.ddr and host.wide and !host.fast);
    try std.testing.expectEqual(@as(u32, 50_000_000), host.clock);
    try std.testing.expectEqual(@as(u8, 0x09), host.speed);
    try std.testing.expectEqual(@as(u32, 0), host.violations);

    // The lines do not come back after the card was told: an error,
    // and nothing is tried on a card in that state.
    var dev2: Ram = .{};
    var stuck: TestCard(Ram) = .{ .dev = &dev2, .uhs = true, .stuck_low = true };
    try std.testing.expectError(Error.VoltageSwitch, Card(TestCard(Ram)).init(&stuck));
    try std.testing.expect(!stuck.selected);
}

test "a function is enabled when it says so, and its registers move in blocks and bytes" {
    var dev: Ram = .{};
    var host: TestCard(Ram) = .{ .dev = &dev };
    var card = try Card(TestCard(Ram)).init(&host);
    dev.ready_after_ms = 5;
    try card.enable(1, 100);
    try std.testing.expectEqual(@as(u64, 25), host.slept_ms);
    try card.setBlockSize(1, 64);
    try std.testing.expectEqual(@as(u16, 64), host.block[1]);

    // 200 bytes: three blocks of 64 in one command and 8 in another.
    var out: [200]u8 = undefined;
    for (&out, 0..) |*b, i| b.* = @truncate(i * 3 + 1);
    const before = host.commands;
    try card.write(1, 0x100, &out, true);
    try std.testing.expectEqual(before + 2, host.commands);
    var back: [200]u8 = undefined;
    try card.read(1, 0x100, &back, true);
    try std.testing.expectEqualSlices(u8, &out, &back);
    try std.testing.expectEqual(@as(u8, 4), try card.readByte(1, 0x101));

    // A FIFO: every byte from the one address.
    var fifo: [70]u8 = undefined;
    try card.read(1, 0x8000, &fifo, false);
    for (fifo, 0..) |b, i| try std.testing.expectEqual(@as(u8, @truncate(i)), b);
    try std.testing.expectEqual(@as(u32, 0), host.violations);

    // A function that never comes ready.
    dev.ready_after_ms = 1_000_000;
    host.io_enable = 0;
    try std.testing.expectError(Error.NotReady, card.enable(2, 50));
}

test "no card, and a card that never finishes starting" {
    const Absent = struct {
        pub fn command(_: *@This(), _: u6, _: u32, _: Resp) ?u32 {
            return null;
        }
        pub fn read(_: *@This(), _: u6, _: u32, _: []u8, _: u16) bool {
            return false;
        }
        pub fn write(_: *@This(), _: u6, _: u32, _: []const u8, _: u16) bool {
            return false;
        }
        pub fn setClock(_: *@This(), _: u32) void {}
        pub fn setWide(_: *@This()) void {}
        pub fn setHighSpeed(_: *@This()) void {}
        pub fn sleepMs(_: *@This(), _: u32) void {}
    };
    var none: Absent = .{};
    try std.testing.expectError(Error.NoCard, Card(Absent).init(&none));

    var dev: Ram = .{};
    var host: TestCard(Ram) = .{ .dev = &dev, .busy_for = 1000 };
    try std.testing.expectError(Error.Busy, Card(TestCard(Ram)).init(&host));
}
