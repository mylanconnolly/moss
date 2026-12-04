//! virtio-net: the card of QEMU's machines. One arm of `Nic`
//! (`../nic.zig` says what an arm provides).

const shared = @import("shared");
const usys = @import("../usys.zig");
const virtio = @import("../virtio.zig");
const nic = @import("../nic.zig");
const Counters = nic.Counters;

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
    pub fn open(dev_h: u64, notif: u64) VirtioNet {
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

    pub fn send(c: *VirtioNet, frame: []const u8) bool {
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
    pub fn setMac(_: *VirtioNet, _: [6]u8) bool {
        return false;
    }

    fn reclaim(c: *VirtioNet) void {
        while (c.tx_seen != c.usedIdx(txq).*) {
            const e = c.usedElem(txq, c.tx_seen);
            c.tx_free |= @as(u8, 1) << @intCast(e.id);
            c.tx_seen +%= 1;
        }
    }

    pub fn poll(c: *VirtioNet, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) void {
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

    pub fn ack(c: *VirtioNet) void {
        _ = c.dev.isrRead();
        _ = usys.irqAck(c.dev_h, 0);
    }

    // This device is acknowledged whole before its frames are taken,
    // as it always was: nothing is held back for a later `rearm`.
    pub fn quietAgain(_: *VirtioNet) void {}
    pub fn waiting(_: *VirtioNet) bool {
        return false;
    }
    pub fn rearm(_: *VirtioNet) void {}
};
