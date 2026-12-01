//! The network card, as the network stack sees it: something with a MAC
//! address that sends an Ethernet frame, hands back the frames that
//! arrived, and raises an interrupt. Everything else in `net.zig` — ARP,
//! IP, TCP, DHCP, the views — is the stack and names no device.
//!
//! One arm per kind of card. The card's driver runs inside the network
//! service's domain: that domain holds the device capability, so the card
//! has one owner, and a frame crosses no channel on its way to the stack.
//! (A driver in a domain of its own, behind a frame ring, is the other
//! shape; this interface is where it would attach.)
//!
//! What an arm provides:
//!   open(dev_h, notif, aux)  bring the card up, bind its interrupt to
//!                       the notification (a card with none is polled
//!                       on the stack's clock); exits the service when
//!                       it cannot
//!   mac                 the card's address
//!   send(frame)         queue one frame; false when the card has no room
//!                       (the stack keeps the data and tries again)
//!   poll(ctx, onFrame)  hand over every frame that has arrived, give
//!                       their buffers back, reclaim finished sends
//!   ack()               acknowledge the interrupt
//!
//! `frame` is always a whole Ethernet frame, destination address first,
//! no checksum trailer; anything a card wants around it (virtio-net's
//! header) stays in its arm.

const shared = @import("shared");
const usys = @import("usys.zig");
const virtio = @import("virtio.zig");

pub const Counters = struct {
    rx_frames: u64 = 0,
    tx_frames: u64 = 0,
    /// Polls that found the receive ring entirely used: the card had
    /// nowhere to put the next frame until this poll (a dropped frame
    /// shows as a retransmission, not here).
    rx_ring_full: u64 = 0,
};

/// What a card on a board needs besides its own device, each a
/// capability the service was given or 0.
pub const Aux = struct {
    log: u64 = 0,
    /// The driver of the bus the card sits behind (`BusReq`).
    bus: u64 = 0,
    /// The PHY's reset pin (`PinReq`).
    pin: u64 = 0,
};

pub const Nic = union(enum) {
    virtio: VirtioNet,
    gem: Gem,

    /// Bring up the card behind `dev_h`, a device capability of `kind`.
    pub fn open(kind: shared.DeviceKind, dev_h: u64, notif: u64, aux: Aux) Nic {
        return switch (kind) {
            .net => .{ .virtio = VirtioNet.open(dev_h, notif) },
            .gem => .{ .gem = Gem.open(dev_h, aux) },
            else => usys.exit(171),
        };
    }

    pub fn mac(n: *const Nic) [6]u8 {
        return switch (n.*) {
            inline else => |*c| c.mac,
        };
    }

    /// Use `mac` on the wire from now on; false when this kind of card
    /// keeps the one it has.
    pub fn setMac(n: *Nic, to: [6]u8) bool {
        return switch (n.*) {
            inline else => |*c| c.setMac(to),
        };
    }

    /// Whether the card has a link; a card with no such notion says yes.
    pub fn link(n: *const Nic) bool {
        return switch (n.*) {
            .gem => |*c| c.link_up,
            else => true,
        };
    }

    pub fn counters(n: *const Nic) Counters {
        return switch (n.*) {
            inline else => |*c| c.counters,
        };
    }

    pub fn send(n: *Nic, frame: []const u8) bool {
        return switch (n.*) {
            inline else => |*c| c.send(frame),
        };
    }

    pub fn poll(n: *Nic, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) void {
        switch (n.*) {
            inline else => |*c| c.poll(ctx, onFrame),
        }
    }

    pub fn ack(n: *Nic) void {
        switch (n.*) {
            inline else => |*c| c.ack(),
        }
    }
};

/// An address from the kernel's generator, marked locally administered
/// and not a group address — the form a made-up address must take.
pub fn randomMac() [6]u8 {
    var mac: [6]u8 = undefined;
    if (usys.getrandom(&mac) != .ok) {
        const r = usys.cycles() *% 0x9e37_79b9_7f4a_7c15;
        mac = .{ @truncate(r), @truncate(r >> 8), @truncate(r >> 16), @truncate(r >> 24), @truncate(r >> 32), @truncate(r >> 40) };
    }
    mac[0] = (mac[0] & 0xfc) | 0x02;
    return mac;
}

// ----------------------------------------------------------- virtio-net

/// virtio-net over the modern PCI transport: two split virtqueues of
/// eight descriptors in one DMA page, receive and transmit buffers in
/// the six pages after it, each frame behind a 12-byte virtio header.
pub const VirtioNet = struct {
    dev_h: u64,
    dev: virtio.Dev,
    vq_va: u64,
    vq_dev: u64,
    rx_va: u64,
    rx_dev: u64,
    tx_va: u64,
    tx_dev: u64,
    rx_shadow: u16 = 0,
    rx_seen: u16 = 0,
    tx_shadow: u16 = 0,
    tx_seen: u16 = 0,
    tx_free: u8 = (1 << n_tx) - 1,
    mac: [6]u8 = @splat(0),
    counters: Counters = .{},

    const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
    const desc_f_write = 2;
    const qn = 8;
    const vnet_hdr = 12;
    const frame_cap = 2048;
    const n_rx = 8;
    const n_tx = 4;

    const Q = struct { desc: u64, avail: u64, used: u64, idx: u32 };
    const rxq: Q = .{ .desc = 0, .avail = 128, .used = 256, .idx = 0 };
    const txq: Q = .{ .desc = 512, .avail = 640, .used = 768, .idx = 1 };

    fn descs(c: *VirtioNet, q: Q) [*]volatile Desc {
        return @ptrFromInt(c.vq_va + q.desc);
    }
    fn availIdx(c: *VirtioNet, q: Q) *volatile u16 {
        return @ptrFromInt(c.vq_va + q.avail + 2);
    }
    fn availRing(c: *VirtioNet, q: Q) [*]volatile u16 {
        return @ptrFromInt(c.vq_va + q.avail + 4);
    }
    fn usedIdx(c: *VirtioNet, q: Q) *volatile u16 {
        return @ptrFromInt(c.vq_va + q.used + 2);
    }
    fn usedElem(c: *VirtioNet, q: Q, i: u16) *volatile extern struct { id: u32, len: u32 } {
        return @ptrFromInt(c.vq_va + q.used + 4 + @as(u64, i % qn) * 8);
    }

    /// Queues, the MAC from config space, receive buffers.
    fn open(dev_h: u64, notif: u64) VirtioNet {
        const dev = virtio.Dev.open(dev_h, .net) orelse usys.exit(172);
        if (usys.irqBind(dev_h, notif, 0) != .ok) usys.exit(173);

        const dma = usys.dmaAlloc(7);
        if (dma.err != .ok) usys.exit(174);
        var c: VirtioNet = .{
            .dev_h = dev_h,
            .dev = dev,
            .vq_va = dma.data[0],
            .vq_dev = dma.data[1],
            .rx_va = dma.data[0] + 4096,
            .rx_dev = dma.data[1] + 4096,
            .tx_va = dma.data[0] + 5 * 4096,
            .tx_dev = dma.data[1] + 5 * 4096,
        };

        _ = c.dev.negotiate(1 << 5, 0) orelse usys.exit(175); // MAC
        for ([_]Q{ rxq, txq }) |q| {
            if (!c.dev.queueSetup(@intCast(q.idx), qn, c.vq_dev + q.desc, c.vq_dev + q.avail, c.vq_dev + q.used)) usys.exit(176);
        }
        c.dev.driverOk();

        // Config space is read in aligned words (unaligned MMIO faults).
        const m0 = c.dev.devRead32(0);
        const m1 = c.dev.devRead32(4);
        c.mac = .{
            @truncate(m0),       @truncate(m0 >> 8),
            @truncate(m0 >> 16), @truncate(m0 >> 24),
            @truncate(m1),       @truncate(m1 >> 8),
        };

        for (0..n_rx) |i| {
            c.descs(rxq)[i] = .{
                .addr = c.rx_dev + i * frame_cap,
                .len = frame_cap,
                .flags = desc_f_write,
                .next = 0,
            };
            c.availRing(rxq)[c.rx_shadow % qn] = @intCast(i);
            c.rx_shadow +%= 1;
        }
        usys.barrier();
        c.availIdx(rxq).* = c.rx_shadow;
        usys.barrier();
        c.dev.notify(@intCast(rxq.idx));
        return c;
    }

    fn send(c: *VirtioNet, frame: []const u8) bool {
        if (frame.len > frame_cap - vnet_hdr) return false;
        if (c.tx_free == 0) c.reclaim();
        if (c.tx_free == 0) return false;
        var slot: u3 = 0;
        while (c.tx_free & (@as(u8, 1) << slot) == 0) slot += 1;
        c.tx_free &= ~(@as(u8, 1) << slot);

        const buf: [*]u8 = @ptrFromInt(c.tx_va + @as(u64, slot) * frame_cap);
        @memset(buf[0..vnet_hdr], 0);
        @memcpy(buf[vnet_hdr .. vnet_hdr + frame.len], frame);
        c.descs(txq)[slot] = .{
            .addr = c.tx_dev + @as(u64, slot) * frame_cap,
            .len = @intCast(vnet_hdr + frame.len),
            .flags = 0,
            .next = 0,
        };
        c.availRing(txq)[c.tx_shadow % qn] = slot;
        c.tx_shadow +%= 1;
        usys.barrier();
        c.availIdx(txq).* = c.tx_shadow;
        usys.barrier();
        c.dev.notify(@intCast(txq.idx));
        c.counters.tx_frames += 1;
        return true;
    }

    /// The address is the device's to say (config space, read-only
    /// without a feature this driver does not negotiate).
    fn setMac(_: *VirtioNet, _: [6]u8) bool {
        return false;
    }

    fn reclaim(c: *VirtioNet) void {
        while (c.tx_seen != c.usedIdx(txq).*) {
            const e = c.usedElem(txq, c.tx_seen);
            c.tx_free |= @as(u8, 1) << @intCast(e.id);
            c.tx_seen +%= 1;
        }
    }

    fn poll(c: *VirtioNet, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) void {
        if (c.usedIdx(rxq).* -% c.rx_seen >= qn) c.counters.rx_ring_full += 1;
        while (c.rx_seen != c.usedIdx(rxq).*) {
            usys.barrier();
            const e = c.usedElem(rxq, c.rx_seen);
            const buf: [*]const u8 = @ptrFromInt(c.rx_va + @as(u64, e.id) * frame_cap);
            if (e.len > vnet_hdr) {
                c.counters.rx_frames += 1;
                onFrame(ctx, buf[vnet_hdr..e.len]);
            }
            c.availRing(rxq)[c.rx_shadow % qn] = @intCast(e.id);
            c.rx_shadow +%= 1;
            usys.barrier();
            c.availIdx(rxq).* = c.rx_shadow;
            c.rx_seen +%= 1;
        }
        c.dev.notify(@intCast(rxq.idx));
        c.reclaim();
    }

    fn ack(c: *VirtioNet) void {
        _ = c.dev.isrRead();
        _ = usys.irqAck(c.dev_h, 0);
    }
};

// ------------------------------------------------------------------ GEM

/// Cadence's gigabit Ethernet controller as it sits inside RP1 on the
/// Raspberry Pi 5, with the board's Broadcom BCM54213PE PHY on its
/// management port.
///
/// Polled: RP1's interrupts are not routed yet, so nothing is bound to
/// the notification and the stack's clock (a tenth of a second) is what
/// calls `poll`. That bounds every exchange at a tenth of a second a
/// step; it is the first cut, not the shape to keep.
///
/// Memory the controller reads and writes: one page of descriptors
/// (receive ring, then transmit ring) and the buffers after it, all
/// from `dmaAlloc` AFTER the device was handed over — the kernel grants
/// RP1 exactly these pages through its IOMMU and nothing else.
///
/// The cache. RP1 reads and writes memory behind the CPU's caches, and
/// these pages are mapped cached, so: everything written for the
/// controller is written out and dropped from the cache (`flush`), and
/// everything it may have written is dropped before it is read. One
/// thing that cannot fix: four descriptors share a cache line, so
/// writing one back can overwrite the controller's newer word in a
/// neighbour. Nothing here relies on such a word arriving:
///   - transmit never reads "used" back; the ring is filled front to
///     back, never wraps into a sent frame (its last entry is a
///     permanent stop), and is started over when the transmitter is
///     idle;
///   - receive looks at every descriptor on every poll, not only the
///     next expected, so a lost "used" costs that frame (a
///     retransmission) and not the ring.
/// The proper fix is these pages mapped uncached; see ROADMAP.
pub const Gem = struct {
    base: u64,
    log: u64,
    ring_va: u64,
    ring_dev: u64,
    rx_va: u64,
    rx_dev: u64,
    tx_va: u64,
    tx_dev: u64,
    rx_head: u32 = 0,
    tx_next: u32 = 0,
    polls: u32 = 0,
    link_up: bool = false,
    mac: [6]u8 = @splat(0),
    counters: Counters = .{},

    const n_rx = 32;
    const n_tx = 32; // the last is the stop, so 31 frames a run
    const buf_size = 2048;
    const frame_max = 1514;
    const rx_descs = 0;
    const tx_descs = 2048;
    const ring_pages = 1;
    const rx_pages = n_rx * buf_size / 4096;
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
    const r_idr = 0x02c;
    const r_man = 0x034;
    const r_hrb = 0x080;
    const r_hrt = 0x084;
    const r_sa1b = 0x088;
    const r_sa1t = 0x08c;
    const r_dcfg6 = 0x294;
    const r_tbqph = 0x4c8;
    const r_rbqph = 0x4d4;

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
        var l: [120]u8 = undefined;
        _ = usys.log(c.log, @import("std").fmt.bufPrint(&l, "netsvc: gem: " ++ fmt, args) catch return);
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

    fn open(dev_h: u64, aux: Aux) Gem {
        // RP1 is behind the PCIe link; its driver says when the
        // controller is reachable, and lets RP1 touch memory.
        if (!busAsk(aux.bus, .ready)) usys.exit(181);
        const m = usys.mmioMap(dev_h);
        if (m.err != .ok) usys.exit(182);
        const dma = usys.dmaAlloc(ring_pages + rx_pages + tx_pages);
        if (dma.err != .ok) usys.exit(183);
        var c: Gem = .{
            .base = m.data[0],
            .log = aux.log,
            .ring_va = dma.data[0],
            .ring_dev = dma.data[1],
            .rx_va = dma.data[0] + ring_pages * 4096,
            .rx_dev = dma.data[1] + ring_pages * 4096,
            .tx_va = dma.data[0] + (ring_pages + rx_pages) * 4096,
            .tx_dev = dma.data[1] + (ring_pages + rx_pages) * 4096,
        };
        if (c.reg(r_dcfg6).* & dcfg6_daw64 == 0 and c.ring_dev >> 32 != 0) {
            c.say("no 64-bit addressing, and memory is above 4 GiB on this link", .{});
            usys.exit(184);
        }
        if (c.reg(r_dcfg6).* & 0xfffe != 0) {
            c.say("more than one queue; this driver knows one", .{});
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
            c.say("no hold on the PHY's reset pin", .{});
            usys.exit(186);
        }
        usys.sleepMs(10);
        _ = pinDrive(aux.pin, true);
        usys.sleepMs(150);
        const id1 = c.phyRead(2);
        const id2 = c.phyRead(3);
        if (id1 != phy_id1) {
            c.say("the PHY does not answer as a Broadcom one (id {x:0>4} {x:0>4})", .{ id1, id2 });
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
            c.mac = randomMac();
            c.say("the board names no address for this card; made one up", .{});
        }
        c.writeMac();
        // Every multicast group (IPv6's neighbour discovery needs its
        // own; the stack drops what is not for it).
        c.reg(r_hrb).* = 0xffff_ffff;
        c.reg(r_hrt).* = 0xffff_ffff;

        // The rings. Receive: every buffer the controller's. Transmit:
        // nothing to send.
        for (0..n_rx) |i| c.rxGive(@intCast(i));
        c.txStartOver();
        c.reg(r_dmacfg).* = dmacfg;
        c.reg(r_rbqp).* = @truncate(c.ring_dev + rx_descs);
        c.reg(r_rbqph).* = @truncate((c.ring_dev + rx_descs) >> 32);

        if (!busAsk(aux.bus, .master)) usys.exit(188);
        c.reg(r_ncr).* = ncr_mpe | ncr_re | ncr_te;
        c.say("up, polled; {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}, PHY {x:0>4} {x:0>4}", .{ c.mac[0], c.mac[1], c.mac[2], c.mac[3], c.mac[4], c.mac[5], id1, id2 });
        return c;
    }

    fn writeMac(c: *Gem) void {
        c.reg(r_sa1b).* = @as(u32, c.mac[0]) | (@as(u32, c.mac[1]) << 8) | (@as(u32, c.mac[2]) << 16) | (@as(u32, c.mac[3]) << 24);
        c.reg(r_sa1t).* = @as(u32, c.mac[4]) | (@as(u32, c.mac[5]) << 8);
    }

    fn setMac(c: *Gem, to: [6]u8) bool {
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
    fn rxGive(c: *Gem, i: u32) void {
        const addr = c.rx_dev + @as(u64, i) * buf_size;
        const d = c.desc(rx_descs, i);
        d[1] = 0;
        d[2] = @truncate(addr >> 32);
        d[0] = @as(u32, @truncate(addr)) | (if (i == n_rx - 1) rx_wrap else 0);
        flush(@intFromPtr(d), 16);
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

    fn send(c: *Gem, frame: []const u8) bool {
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

    fn poll(c: *Gem, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) void {
        c.polls +%= 1;
        if (c.polls % 10 == 1) c.linkCheck();

        // Every descriptor, from the one expected next: see the note
        // on the cache above.
        flush(c.ring_va + rx_descs, n_rx * 16);
        var used: u32 = 0;
        var i = c.rx_head;
        for (0..n_rx) |_| {
            const d = c.desc(rx_descs, i);
            const next = (i + 1) % n_rx;
            if (d[0] & rx_used != 0) {
                used += 1;
                const status = d[1];
                const len = status & 0x1fff;
                if (status & (rx_sof | rx_eof) == (rx_sof | rx_eof) and len >= 14 and len <= buf_size) {
                    const buf: [*]const u8 = @ptrFromInt(c.rx_va + @as(u64, i) * buf_size);
                    flush(@intFromPtr(buf), len);
                    c.counters.rx_frames += 1;
                    onFrame(ctx, buf[0..len]);
                }
                c.rxGive(i);
                c.rx_head = next;
            }
            i = next;
        }
        if (used == n_rx) c.counters.rx_ring_full += 1;
        c.reg(r_rsr).* = 0xf;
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
            c.say("link down", .{});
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
        c.say("link up, {d} Mb/s {s} duplex", .{ speed, if (full) "full" else "half" });
    }

    fn ack(_: *Gem) void {}
};
