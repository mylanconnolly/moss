//! The UART console driver: a PL011 the platform describes (the
//! devicetree's console UART — the Raspberry Pi 5's debug connector,
//! QEMU virt's serial port) as a userspace process. Not virtio and not
//! on a bus: one page of registers and an interrupt line, handed over as
//! a device capability like any other; no DMA.
//!
//! The same ConsReq service as the virtio console (cons.zig), so the
//! shell does not know the difference: setup grants the byte buffer,
//! read blocks on the receive interrupt until at least one byte is
//! there, write is synchronous. Raw bytes; echo and line discipline
//! belong to the client.
//!
//! The kernel prints its log on this same UART, polled, and never
//! receives on it. The driver leaves the line settings as it finds them
//! (firmware's, or the kernel's own on a UART it found disabled) and
//! only enables the receive interrupts.

const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("uart"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// PL011 registers.
const dr = 0x00;
const fr = 0x18;
const ifls = 0x34;
const imsc = 0x38;
const icr = 0x44;

const fr_rxfe: u32 = 1 << 4; // receive FIFO empty
const fr_txff: u32 = 1 << 5; // transmit FIFO full
const int_rx: u32 = 1 << 4; // the FIFO reached its trigger level
const int_rt: u32 = 1 << 6; // bytes waiting below it, and the line went quiet

var dev_h: u64 = 0;
var base: u64 = 0;
var irq_notif: u64 = 0;

var shm_va: u64 = 0;
var shm_len: u64 = 0;

// Software RX fifo between the interrupt path and the (single) reader.
var fifo: [1024]u8 = undefined;
var fifo_head: usize = 0; // read position
var fifo_tail: usize = 0; // write position

fn reg(off: u64) *volatile u32 {
    return @ptrFromInt(base + off);
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    dev_h = setup.device(.uart);
    if (dev_h == 0) usys.exit(169);

    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(160);
    irq_notif = n.data[0];
    if (usys.irqBind(dev_h, irq_notif, 0) != .ok) usys.exit(163);
    // RX interrupts must break the blocked recv (the sharp-edge list:
    // drain with notifyWait after every interrupted, or spin forever).
    if (usys.notifyBind(irq_notif) != .ok) usys.exit(168);

    // Interrupt at the lowest FIFO level (1/8), and on the receive
    // timeout — a single typed character never reaches a level.
    reg(ifls).* = reg(ifls).* & ~@as(u32, 0x38);
    reg(icr).* = 0x7ff;
    reg(imsc).* = int_rx | int_rt;
    drainRx();
    _ = usys.log(log_h, "uart: PL011 console up");

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(irq_notif); // drain the latched doorbell
            service();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.ConsReq, r.data) orelse {
            _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 1 } }, 0);
            continue;
        };
        switch (req) {
            .setup => {
                if (r.cap != 0) {
                    const sm = usys.shmMap(r.cap);
                    if (sm.err == .ok) {
                        if (shm_va != 0) _ = usys.shmUnmap(shm_va); // a new client's buffer replaces the last one's
                        shm_va = sm.data[0];
                        shm_len = sm.data[1] * 4096;
                    }
                    _ = usys.capDrop(r.cap);
                }
                _ = usys.replyTyped(shared.ConsResp, chan_h, .ok, 0);
            },
            .read => |q| {
                // Single client: block right here until bytes arrive.
                drainRx();
                while (fifo_head == fifo_tail) {
                    _ = usys.notifyWait(irq_notif);
                    service();
                }
                replyRead(chan_h, q.max);
            },
            .write => |w| {
                if (shm_va == 0 or w.len == 0 or w.len > shm_len) {
                    _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 2 } }, 0);
                    continue;
                }
                const src: [*]const volatile u8 = @ptrFromInt(shm_va);
                for (0..w.len) |i| {
                    while (reg(fr).* & fr_txff != 0) {}
                    reg(dr).* = src[i];
                }
                _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .n = .{ .n = w.len } }, 0);
            },
        }
    }
}

/// The interrupt fired: take what the UART holds, clear its causes, and
/// let the line (level-triggered, masked by the kernel at delivery)
/// through again.
fn service() void {
    drainRx();
    reg(icr).* = int_rx | int_rt;
    _ = usys.irqAck(dev_h, 0);
}

/// Empty the receive FIFO into ours; with ours full, input is dropped.
fn drainRx() void {
    while (reg(fr).* & fr_rxfe == 0) {
        const byte: u8 = @truncate(reg(dr).*);
        const next = (fifo_tail + 1) % fifo.len;
        if (next == fifo_head) continue;
        fifo[fifo_tail] = byte;
        fifo_tail = next;
    }
}

fn replyRead(chan_h: u64, max: u64) void {
    if (shm_va == 0) {
        _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 3 } }, 0);
        return;
    }
    const dst: [*]volatile u8 = @ptrFromInt(shm_va);
    var n: u64 = 0;
    const limit = @min(max, shm_len);
    while (n < limit and fifo_head != fifo_tail) {
        dst[n] = fifo[fifo_head];
        fifo_head = (fifo_head + 1) % fifo.len;
        n += 1;
    }
    _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .n = .{ .n = n } }, 0);
}
