//! The Raspberry Pi 5's Ethernet: the Cadence controller inside RP1 and
//! the board's PHY. One arm of `Nic` (`../nic.zig` says what an arm
//! provides).

const shared = @import("shared");
const usys = @import("../usys.zig");
const nic = @import("../nic.zig");
const Counters = nic.Counters;
const Aux = nic.Aux;

/// Cadence's gigabit Ethernet controller as it sits inside RP1 on the
/// Raspberry Pi 5, with the board's Broadcom BCM54213PE PHY on its
/// management port.
///
/// Its interrupt. The controller is RP1's source 6, which RP1 sends as
/// a message to the SoC's controller; the driver of the link RP1 is
/// behind arms it (`BusReq.interrupt`) and the line it arrives on is
/// this device capability's, bound like any other card's. RP1 sends
/// once and waits: each interrupt is answered by clearing the
/// controller's status, telling the bus (`interrupt_ack`), and telling
/// the kernel, in that order, so an event in between is a new message
/// and not a lost one. The stack's tenth-of-a-second clock still calls
/// `poll`, which is what catches anything that was.
///
/// Polled, when the bus cannot arm it (said in the log, never
/// silently): nothing is bound and the stack's clock is what calls
/// `poll`, at the kernel's tick (10 ms) for such a card; the receive
/// ring holds more than a TCP window (64 frames, 92 KB, to the
/// window's 64 KB), so a transfer is bounded by one window a tick. On
/// the board that was 2.8 MB/s; the first cut, a tenth of a second
/// into 32 frames, was 266 KB/s (2026-12-03).
///
/// Memory the controller reads and writes: the descriptors (two pages
/// of receive ring, then a page of transmit ring) with the transmit
/// buffers after them, and the receive buffers in four allocations of
/// their own (one gives at most 64 pages), all
/// from `dmaAlloc` AFTER the device was handed over — the kernel grants
/// RP1 exactly these pages through its IOMMU and nothing else.
///
/// The cache. RP1 reads and writes memory behind the CPU's caches, and
/// these pages are mapped cached, so: everything written for the
/// controller is written out and dropped from the cache (`flush`), and
/// everything it may have written is dropped before it is read. One
/// thing that cannot fix: four descriptors share a cache line, so
/// writing one back writes the other three as the CPU last saw them,
/// over whatever the controller has put there since. So:
///   - transmit never reads "used" back; the ring is filled front to
///     back, never wraps into a sent frame (its last entry is a
///     permanent stop), and is started over when the transmitter is
///     idle;
///   - receive never writes a line the controller may write. A
///     descriptor that has been read is kept, still marked used,
///     until the other three in its line have been read too; then
///     all four go back at once, last one first. The controller
///     stops at the first used descriptor, which is the first of the
///     line, so it is not in that line while it is written. Up to
///     three buffers are out of the ring at a time for it.
///     (Until 2026-12-03 each went back on its own and a lost "used"
///     was called the price of one frame. Polled between bursts that
///     was rare. Woken by the card's interrupt the driver reads in
///     the middle of a burst, and half of a download's frames went.)
/// The proper fix is these pages mapped uncached; see ROADMAP.
pub const Gem = struct {
    base: u64,
    log: u64,
    ring_va: u64,
    ring_dev: u64,
    /// The receive buffers, `per_chunk` to an allocation.
    rx_va: [rx_chunks]u64,
    rx_dev: [rx_chunks]u64,
    tx_va: u64,
    tx_dev: u64,
    rx_head: u32 = 0,
    tx_next: u32 = 0,
    /// When the PHY was last asked about the link (ms).
    link_asked_ms: u64 = 0,
    link_up: bool = false,
    /// What the link negotiated, once it has been up.
    speed_mbps: u32 = 0,
    dev_h: u64 = 0,
    bus: u64 = 0,
    /// Whether the controller's interrupt is armed and bound.
    irq: bool = false,
    irqs: u64 = 0,
    /// Interrupts that brought nothing, in the second that began at
    /// `irq_second_ms` (see `ack`).
    irq_second_ms: u64 = 0,
    idle_this_second: u32 = 0,
    /// Frames in and out as of the last interrupt.
    moved_at_irq: u64 = 0,
    mac: [6]u8 = @splat(0),
    counters: Counters = .{},

    /// Half a megabyte of frames, six milliseconds of a gigabit. At
    /// 64 (all that fits in one `dmaAlloc` beside the transmit side)
    /// the ring was one millisecond, and at 80 MB/s it filled twice in
    /// three downloads: the service was away that long answering a
    /// request or writing a log line (2026-12-05).
    const n_rx = 512;
    const per_chunk = 64 * 4096 / buf_size; // buffers in the 64 pages one dmaAlloc gives
    const rx_chunks = n_rx / per_chunk;
    const n_tx = 32; // the last is the stop, so 31 frames a run
    const buf_size = 2048;
    const frame_max = 1514;
    const rx_descs = 0;
    const per_line = 4; // 16-byte descriptors in a 64-byte cache line; rx_descs is line-aligned
    const tx_descs = n_rx * 16; // 8192: its own page, after the receive ring's two
    const ring_pages = 3;
    const tx_pages = n_tx * buf_size / 4096;

    // Registers (the vendor kernel's macb.h).
    const r_ncr = 0x000;
    const r_ncfgr = 0x004;
    const r_nsr = 0x008;
    const r_dmacfg = 0x010;
    const r_tsr = 0x014;
    const r_rbqp = 0x018;
    const r_tbqp = 0x01c;
    const r_rsr = 0x020;
    const r_isr = 0x024;
    const r_ier = 0x028;
    const r_idr = 0x02c;
    const r_dcfg1 = 0x280;
    const r_man = 0x034;
    const r_hrb = 0x080;
    const r_hrt = 0x084;
    const r_sa1b = 0x088;
    const r_sa1t = 0x08c;
    const r_dcfg6 = 0x294;
    const r_tbqph = 0x4c8;
    const r_rbqph = 0x4d4;

    /// RP1's number for this controller's interrupt.
    const rp1_source: u64 = 6;
    /// What wakes the stack: a frame received, the receive ring found
    /// full or overrun, a bus error.
    const int_wanted: u32 = (1 << 1) | (1 << 2) | (1 << 10) | (1 << 11);
    const storm_per_second: u32 = 20_000;

    const ncr_re: u32 = 1 << 2;
    const ncr_te: u32 = 1 << 3;
    const ncr_mpe: u32 = 1 << 4;
    const ncr_clrstat: u32 = 1 << 5;
    const ncr_tstart: u32 = 1 << 9;
    const ncfgr_100: u32 = 1 << 0;
    const ncfgr_fd: u32 = 1 << 1;
    const ncfgr_multicast_hash: u32 = 1 << 6;
    const ncfgr_gbe: u32 = 1 << 10;
    const ncfgr_strip_fcs: u32 = 1 << 17;
    /// MDC under 2.5 MHz from RP1's 200 MHz: divider code 5, /96.
    const ncfgr_mdc: u32 = 5 << 18;
    /// A 128-bit bus, what design config 1 says this build has and what
    /// the bootloader leaves (network config 0x00540000 on the board).
    const ncfgr_bus128: u32 = 2 << 21;
    const nsr_idle: u32 = 1 << 2;
    /// 64-bit addresses (a granted page is named above 4 GiB: the
    /// link's offset), 2048-byte receive buffers, the full packet
    /// buffers, bursts of four as found.
    const dmacfg: u32 = (1 << 30) | ((buf_size / 64) << 16) | (1 << 10) | (3 << 8) | 4;
    const dcfg6_daw64: u32 = 1 << 23;
    const tsr_go: u32 = 1 << 3;

    const rx_used: u32 = 1 << 0; // in the address word
    const rx_wrap: u32 = 1 << 1;
    const rx_sof: u32 = 1 << 14;
    const rx_eof: u32 = 1 << 15;
    const tx_last: u32 = 1 << 15;
    const tx_wrap: u32 = 1 << 30;
    const tx_used: u32 = 1 << 31;

    const phy = 1; // the PHY's address on the Pi 5
    const phy_id1 = 0x600d;

    fn reg(c: *const Gem, off: u64) *volatile u32 {
        return @ptrFromInt(c.base + off);
    }

    /// Descriptor `i` of the ring at `ring`: four words — address low,
    /// control, address high, unused.
    fn desc(c: *const Gem, ring: u64, i: u32) [*]volatile u32 {
        return @ptrFromInt(c.ring_va + ring + @as(u64, i) * 16);
    }

    fn say(c: *const Gem, comptime fmt: []const u8, args: anytype) void {
        if (usys.log_level == .warn) return;
        var l: [120]u8 = undefined;
        _ = usys.log(c.log, @import("std").fmt.bufPrint(&l, "netsvc: gem: " ++ fmt, args) catch return);
    }

    /// The same line, said whatever the level: something failed or was refused.
    fn warn(c: *const Gem, comptime fmt: []const u8, args: anytype) void {
        var l: [120]u8 = undefined;
        _ = usys.warn(c.log, @import("std").fmt.bufPrint(&l, "netsvc: gem: " ++ fmt, args) catch return);
    }

    /// Write these bytes out to memory and drop them from the cache:
    /// after writing for the controller, and before reading what it
    /// may have written (when the lines are clean and are only
    /// dropped).
    fn flush(va: u64, len: u64) void {
        if (@import("builtin").cpu.arch != .aarch64) return;
        var a = va & ~@as(u64, 63);
        while (a < va + len) : (a += 64) {
            asm volatile ("dc civac, %[a]"
                :
                : [a] "r" (a),
            );
        }
        asm volatile ("dsb ish");
    }

    fn mdio(c: *Gem, op: u32, r: u32, v: u16) ?u16 {
        c.reg(r_man).* = (1 << 30) | (op << 28) | (phy << 23) | (r << 18) | (2 << 16) | v;
        var spins: u32 = 0;
        while (c.reg(r_nsr).* & nsr_idle == 0) : (spins += 1) {
            if (spins > 1_000_000) return null;
        }
        return @truncate(c.reg(r_man).*);
    }
    fn phyRead(c: *Gem, r: u32) u16 {
        return c.mdio(2, r, 0) orelse 0xffff;
    }
    fn phyWrite(c: *Gem, r: u32, v: u16) void {
        _ = c.mdio(1, r, v);
    }

    fn pinDrive(pin: u64, high: bool) bool {
        return switch (usys.callTyped(shared.PinReq, shared.PinResp, pin, .{ .drive = .{ .high = @intFromBool(high) } }, 0)) {
            .ok => |r| r == .ok,
            .err => false,
        };
    }

    pub fn open(dev_h: u64, notif: u64, aux: Aux) Gem {
        // RP1 is behind the PCIe link; its driver says when the
        // controller is reachable, and lets RP1 touch memory.
        if (!busAsk(aux.bus, .ready)) usys.exit(181);
        const m = usys.mmioMap(dev_h);
        if (m.err != .ok) usys.exit(182);
        const dma = usys.dmaAlloc(ring_pages + tx_pages);
        if (dma.err != .ok) usys.exit(183);
        var rx_va: [rx_chunks]u64 = undefined;
        var rx_dev: [rx_chunks]u64 = undefined;
        for (0..rx_chunks) |k| {
            const chunk = usys.dmaAlloc(per_chunk * buf_size / 4096);
            if (chunk.err != .ok) usys.exit(183);
            rx_va[k] = chunk.data[0];
            rx_dev[k] = chunk.data[1];
        }
        var c: Gem = .{
            .base = m.data[0],
            .log = aux.log,
            .ring_va = dma.data[0],
            .ring_dev = dma.data[1],
            .rx_va = rx_va,
            .rx_dev = rx_dev,
            .tx_va = dma.data[0] + ring_pages * 4096,
            .tx_dev = dma.data[1] + ring_pages * 4096,
        };
        var high = c.ring_dev >> 32 != 0;
        for (rx_dev) |a| {
            if ((a + per_chunk * buf_size) >> 32 != 0) high = true;
        }
        if (c.reg(r_dcfg6).* & dcfg6_daw64 == 0 and high) {
            c.warn("no 64-bit addressing, and memory is above 4 GiB on this link", .{});
            usys.exit(184);
        }
        if (c.reg(r_dcfg6).* & 0xfffe != 0) {
            c.warn("more than one queue; this driver knows one", .{});
            usys.exit(185);
        }

        // Everything off, no interrupt enabled, counters cleared; the
        // management port on for the PHY.
        c.reg(r_ncr).* = 0;
        c.reg(r_idr).* = 0xffff_ffff;
        c.reg(r_ncfgr).* = ncfgr_mdc | ncfgr_bus128 | ncfgr_strip_fcs | ncfgr_multicast_hash;
        c.reg(r_ncr).* = ncr_mpe | ncr_clrstat;
        c.reg(r_tsr).* = 0xffff_ffff;
        c.reg(r_rsr).* = 0xffff_ffff;

        // The PHY out of reset (the bootloader leaves it held): low for
        // 10 ms, high, 150 ms to come up. Measured on the board.
        if (!pinDrive(aux.pin, false)) {
            c.warn("no hold on the PHY's reset pin", .{});
            usys.exit(186);
        }
        usys.sleepMs(10);
        _ = pinDrive(aux.pin, true);
        usys.sleepMs(150);
        const id1 = c.phyRead(2);
        const id2 = c.phyRead(3);
        if (id1 != phy_id1) {
            c.warn("the PHY does not answer as a Broadcom one (id {x:0>4} {x:0>4})", .{ id1, id2 });
            usys.exit(187);
        }
        // The board wires RGMII with no delay on either clock; the PHY
        // adds both (the devicetree's `rgmii-id`). Receive: bit 8 of the
        // auxiliary control register's shadow 7. Transmit: bit 9 of
        // shadow 3 of register 0x1c. (The vendor kernel's
        // bcm54xx_config_clock_delay.)
        c.phyWrite(0x18, 0x7007);
        const misc = c.phyRead(0x18);
        c.phyWrite(0x18, 0x8000 | (misc & 0x7ff8) | 0x0100 | 0x7);
        c.phyWrite(0x1c, 3 << 10);
        const clk = c.phyRead(0x1c);
        c.phyWrite(0x1c, 0x8000 | (3 << 10) | (clk & 0x03ff) | 0x0200);
        // Negotiate afresh with those in place.
        c.phyWrite(0, 0x1200);

        // The address: the board's, which came with the device (the
        // firmware's devicetree holds it; the bootloader leaves none in
        // the controller — read on the board). A board that names none,
        // or all zeroes, gets one made up.
        const info = usys.deviceInfo(dev_h);
        const named = if (info.err == .ok) shared.identMac(info.data[3]) else null;
        if (named) |given| c.mac = given else {
            c.mac = nic.randomMac();
            c.warn("the board names no address for this card; made one up", .{});
        }
        c.writeMac();
        // Every multicast group (IPv6's neighbour discovery needs its
        // own; the stack drops what is not for it).
        c.reg(r_hrb).* = 0xffff_ffff;
        c.reg(r_hrt).* = 0xffff_ffff;

        // The rings. Receive: every buffer the controller's. Transmit:
        // nothing to send.
        for (0..n_rx) |i| c.rxGive(@intCast(i));
        flush(c.ring_va + rx_descs, n_rx * 16);
        c.txStartOver();
        c.reg(r_dmacfg).* = dmacfg;
        c.reg(r_rbqp).* = @truncate(c.ring_dev + rx_descs);
        c.reg(r_rbqph).* = @truncate((c.ring_dev + rx_descs) >> 32);

        if (!busAsk(aux.bus, .master)) usys.exit(188);
        c.dev_h = dev_h;
        c.bus = aux.bus;
        c.irq = c.interruptOn(notif);
        c.reg(r_ncr).* = ncr_mpe | ncr_re | ncr_te;
        c.say("up, {s}; {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, PHY {x:0>4} {x:0>4}", .{ if (c.irq) "interrupts" else "polled", c.mac[0], c.mac[1], c.mac[2], c.mac[3], c.mac[4], c.mac[5], id1, id2 });
        return c;
    }

    /// Arm and bind the interrupt; false (and why, in the log) when
    /// this card is to be polled.
    fn interruptOn(c: *Gem, notif: u64) bool {
        if (!busAsk(c.bus, .{ .interrupt = .{ .line = rp1_source, .edge = 0 } })) {
            c.warn("the bus did not arm the interrupt; polled", .{});
            return false;
        }
        if (usys.irqBind(c.dev_h, notif, 0) != .ok) {
            c.warn("the kernel did not bind the interrupt (no line with this device); polled", .{});
            return false;
        }
        // Status is cleared by writing it back, or by the read itself
        // (design config 1 says which; both are done).
        const stale = c.reg(r_isr).*;
        c.reg(r_isr).* = stale;
        c.reg(r_ier).* = int_wanted;
        c.say("interrupt armed: status was {x}, cleared by {s}", .{ stale, if (c.reg(r_dcfg1).* & (1 << 23) != 0) "reading" else "writing" });
        return true;
    }

    fn writeMac(c: *Gem) void {
        c.reg(r_sa1b).* = @as(u32, c.mac[0]) | (@as(u32, c.mac[1]) << 8) | (@as(u32, c.mac[2]) << 16) | (@as(u32, c.mac[3]) << 24);
        c.reg(r_sa1t).* = @as(u32, c.mac[4]) | (@as(u32, c.mac[5]) << 8);
    }

    pub fn setMac(c: *Gem, to: [6]u8) bool {
        c.mac = to;
        c.writeMac();
        return true;
    }

    fn busAsk(bus: u64, what: shared.BusReq) bool {
        if (bus == 0) return false;
        return switch (usys.callTyped(shared.BusReq, shared.BusResp, bus, what, 0)) {
            .ok => |r| r == .up,
            .err => false,
        };
    }

    /// Receive buffer `i` back to the controller.
    /// Descriptor `i` free again, in the cache only.
    fn rxGive(c: *Gem, i: u32) void {
        const addr = c.rx_dev[i / per_chunk] + @as(u64, i % per_chunk) * buf_size;
        const d = c.desc(rx_descs, i);
        d[1] = 0;
        d[2] = @truncate(addr >> 32);
        d[0] = @as(u32, @truncate(addr)) | (if (i == n_rx - 1) rx_wrap else 0);
    }

    /// The four descriptors of one cache line free again, the first
    /// of them last: if the line is written out early, the controller
    /// is still stopped at the first.
    fn rxGiveLine(c: *Gem, first: u32) void {
        var j: u32 = per_line;
        while (j > 0) {
            j -= 1;
            c.rxGive(first + j);
        }
        flush(@intFromPtr(c.desc(rx_descs, first)), per_line * 16);
    }

    /// The transmit ring empty and the controller back at its start.
    /// Only with the transmitter idle.
    fn txStartOver(c: *Gem) void {
        const on = c.reg(r_ncr).*;
        c.reg(r_ncr).* = on & ~(ncr_te | ncr_tstart);
        for (0..n_tx) |i| {
            const d = c.desc(tx_descs, @intCast(i));
            d[0] = 0;
            d[2] = 0;
            d[1] = tx_used | (if (i == n_tx - 1) tx_wrap else 0);
        }
        flush(c.ring_va + tx_descs, n_tx * 16);
        c.reg(r_tbqp).* = @truncate(c.ring_dev + tx_descs);
        c.reg(r_tbqph).* = @truncate((c.ring_dev + tx_descs) >> 32);
        c.reg(r_tsr).* = 0xffff_ffff;
        c.reg(r_ncr).* = on & ~ncr_tstart;
        c.tx_next = 0;
    }

    pub fn send(c: *Gem, frame: []const u8) bool {
        if (frame.len > frame_max or !c.link_up) return false;
        if (c.tx_next == n_tx - 1) {
            // The run is used up: start over once it has all gone.
            // (It goes in well under a millisecond at a gigabit; worth
            // a short wait, since the stack only tries again on its
            // next tick.)
            var spins: u32 = 0;
            while (c.reg(r_tsr).* & tsr_go != 0) : (spins += 1) {
                if (spins > 20_000) return false;
            }
            c.txStartOver();
        }
        const slot = c.tx_next;
        const len = @max(frame.len, 60); // the controller pads nothing
        const buf: [*]u8 = @ptrFromInt(c.tx_va + @as(u64, slot) * buf_size);
        @memcpy(buf[0..frame.len], frame);
        if (frame.len < 60) @memset(buf[frame.len..60], 0);
        flush(@intFromPtr(buf), len);
        const addr = c.tx_dev + @as(u64, slot) * buf_size;
        const d = c.desc(tx_descs, slot);
        d[0] = @truncate(addr);
        d[2] = @truncate(addr >> 32);
        usys.barrier();
        d[1] = @as(u32, @intCast(len)) | tx_last;
        flush(@intFromPtr(d), 16);
        c.reg(r_ncr).* = c.reg(r_ncr).* | ncr_tstart;
        c.tx_next += 1;
        c.counters.tx_frames += 1;
        return true;
    }

    pub fn poll(c: *Gem, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) void {
        // By the clock, not by counting polls: a poll comes with every
        // tick and with every request a client makes.
        const now = usys.nowMs();
        if (c.link_asked_ms == 0 or now - c.link_asked_ms >= 1000) {
            c.link_asked_ms = @max(now, 1);
            c.linkCheck();
            c.tally();
        }

        // In order from the one expected next, stopping at the first
        // the controller has not filled. Each is dropped from the
        // cache before it is read; the line is clean, so nothing is
        // written. See the note on the cache above.
        var used: u32 = 0;
        while (used < n_rx) {
            const i = c.rx_head;
            const d = c.desc(rx_descs, i);
            flush(@intFromPtr(d), 16);
            if (d[0] & rx_used == 0) break;
            used += 1;
            const status = d[1];
            const len = status & 0x1fff;
            if (status & (rx_sof | rx_eof) == (rx_sof | rx_eof) and len >= 14 and len <= buf_size) {
                const buf: [*]const u8 = @ptrFromInt(c.rx_va[i / per_chunk] + @as(u64, i % per_chunk) * buf_size);
                flush(@intFromPtr(buf), len);
                c.counters.rx_frames += 1;
                onFrame(ctx, buf[0..len]);
            } else c.counters.rx_skipped += 1;
            c.rx_head = (i + 1) % n_rx;
            if (i % per_line == per_line - 1) c.rxGiveLine(i + 1 - per_line);
        }
        if (used == n_rx) c.counters.rx_ring_full += 1;
        // Bit 0: a frame came and the next descriptor was still used.
        if (c.reg(r_rsr).* & 1 != 0) c.counters.rx_no_buffer += 1;
        c.reg(r_rsr).* = 0xf;
    }

    /// The controller's statistics registers (the vendor kernel's
    /// macb.h, 0x158 to 0x1a4); each clears when read.
    pub fn tally(c: *Gem) void {
        c.counters.mac_good += c.reg(0x158).*;
        // Undersize, oversize, jabber, check sequence, length, symbol,
        // alignment.
        for ([_]u64{ 0x184, 0x188, 0x18c, 0x190, 0x194, 0x198, 0x19c }) |r| c.counters.mac_damaged += c.reg(r).*;
        // No buffer to put it in, and its own FIFO overrun.
        c.counters.mac_no_room += c.reg(0x1a0).*;
        c.counters.mac_no_room += c.reg(0x1a4).*;
    }

    /// Ask the PHY about the link once a second, and set the
    /// controller to the speed it negotiated.
    fn linkCheck(c: *Gem) void {
        _ = c.phyRead(1); // link-down is latched: the second read is now
        const status = c.phyRead(1);
        const up = status != 0xffff and status & (1 << 2) != 0 and status & (1 << 5) != 0;
        if (up == c.link_up) return;
        c.link_up = up;
        if (!up) {
            c.warn("link down", .{});
            return;
        }
        // What both ends offered: gigabit in registers 9 and 10, the
        // rest in 4 and 5.
        const giga = c.phyRead(9) & (c.phyRead(10) >> 2);
        const both = c.phyRead(4) & c.phyRead(5);
        var cfg = c.reg(r_ncfgr).* & ~(ncfgr_gbe | ncfgr_100 | ncfgr_fd);
        var speed: u32 = 10;
        var full = false;
        if (giga & (1 << 9) != 0) {
            cfg |= ncfgr_gbe | ncfgr_fd;
            speed = 1000;
            full = true;
        } else if (both & (1 << 8) != 0) {
            cfg |= ncfgr_100 | ncfgr_fd;
            speed = 100;
            full = true;
        } else if (both & (1 << 7) != 0) {
            cfg |= ncfgr_100;
            speed = 100;
        } else if (both & (1 << 6) != 0) {
            cfg |= ncfgr_fd;
            full = true;
        }
        c.reg(r_ncfgr).* = cfg;
        c.speed_mbps = speed;
        c.say("link up, {d} Mb/s {s} duplex", .{ speed, if (full) "full" else "half" });
    }

    /// The interrupt was delivered: quiet the controller. Whoever
    /// called takes its frames (`poll`), and may go on taking them
    /// while more come (`quietAgain`, `waiting`), before `rearm` lets
    /// the next interrupt through.
    ///
    /// A source that will not go quiet is turned off, not obeyed: one
    /// that keeps interrupting with nothing to show for it. What is
    /// counted is the wakes that found no frame come or gone since the
    /// last one. (It was every wake, and twenty thousand in a second
    /// was the limit: a download at 53 000 frames a second is 38 000
    /// interrupts a second, and the first one that lasted a whole
    /// second had the card turned off under it and finished at
    /// 0.7 MB/s, polled. Pi 5, 2026-12-04.)
    pub fn ack(c: *Gem) void {
        if (!c.irq) return;
        const status = c.reg(r_isr).*;
        c.reg(r_isr).* = status;
        c.irqs += 1;
        if (usys.debugOn() and c.irqs == 1) c.say("first interrupt: status {x}", .{status});

        const now = usys.nowMs();
        if (now - c.irq_second_ms >= 1000) {
            c.irq_second_ms = now;
            c.idle_this_second = 0;
        }
        const moved = c.counters.rx_frames +% c.counters.tx_frames +% c.counters.rx_skipped;
        if (moved == c.moved_at_irq) c.idle_this_second += 1;
        c.moved_at_irq = moved;
        if (c.idle_this_second > storm_per_second) {
            // Not masked at the kernel again: the line stays unacked.
            c.reg(r_idr).* = 0xffff_ffff;
            c.irq = false;
            c.warn("{d} interrupts in a second that brought nothing (status {x}): turned off; polled slowly from here", .{ c.idle_this_second, status });
        }
    }

    /// Whatever the controller has raised since is taken as seen: the
    /// caller is about to look at the ring itself.
    pub fn quietAgain(c: *Gem) void {
        if (!c.irq) return;
        c.reg(r_isr).* = c.reg(r_isr).*;
    }

    /// Whether a frame is in the ring, not yet taken.
    pub fn waiting(c: *Gem) bool {
        if (!c.irq) return false;
        const d = c.desc(rx_descs, c.rx_head);
        flush(@intFromPtr(d), 16);
        return d[0] & rx_used != 0;
    }

    /// Let RP1 send the next interrupt, then let the kernel deliver
    /// it. A frame that came since the controller was last quieted has
    /// its status raised, and RP1 sends for it at once.
    pub fn rearm(c: *Gem) void {
        if (!c.irq) return;
        _ = busAsk(c.bus, .{ .interrupt_ack = .{ .line = rp1_source } });
        _ = usys.irqAck(c.dev_h, 0);
    }
};
