//! virtio-input (device type 18), in userspace — the keyboard/pointer
//! driver. It posts device-writable buffers on the event queue and reads
//! back `virtio_input_event`s (type, code, value). Same driver interface
//! as the other virtio devices: device cap over the boot channel,
//! IRQ-as-notification, DMA grant.
//!
//! One binary, four modes (arg), so a keyboard and a tablet each run their
//! own instance: 0 = keyboard serve (each key down and up as the device
//! says it, served over `KbdReq.read` to the seat's keyboard service,
//! keysvc, which owns what a key means; and the lights, on the device's
//! status queue); 1 =
//! keyboard drill; 2 = pointer serve (a tablet's absolute position +
//! buttons, served over `PtrReq.read` to the compositor); 3 = pointer
//! drill. The device the unit gives decides which it is (a keyboard at
//! `input` index 0, a tablet at index 1).

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const virtio = @import("virtio.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("inputsvc"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var dev_h: u64 = 0;

export fn umain(log_h: u64, chan_h: u64, role: u64) callconv(.c) noreturn {
    const setup = boot.take(chan_h);
    dev_h = setup.device(.input);
    if (dev_h == 0) usys.exit(169);
    bringUp(log_h);
    // role: 0 keyboard serve, 1 keyboard drill, 2 pointer serve, 3 pointer drill.
    switch (role & 0xff) {
        1 => drillLoop(log_h),
        2 => servePointer(chan_h),
        3 => drillPointer(log_h),
        else => serveLoop(chan_h, log_h),
    }
}

const desc_f_write = 2;

const q_event = 0;
const q_num = 32; // event buffers in flight

// virtio_input_event: { le16 type; le16 code; le32 value; } — 8 bytes.
const ev_syn = 0; // EV_SYN (frames a group of events)
const ev_key = 1; // EV_KEY
const ev_abs = 3; // EV_ABS (the tablet's absolute axes)
const ev_bytes = 8;
// Absolute-axis codes and the pointer buttons a tablet reports.
const abs_x = 0;
const abs_y = 1;
const btn_left = 0x110;
const btn_right = 0x111;
const btn_middle = 0x112;

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };

var dev: virtio.Dev = undefined;
var irq_notif: u64 = 0;
var vq_va: u64 = 0;
var vq_dev: u64 = 0;
var buf_va: u64 = 0;
var buf_dev: u64 = 0;
var used_seen: u16 = 0;
var avail_shadow: u16 = 0;

/// How many key presses the drill (mode 1) waits for.
const want_presses = 2;

fn availRing() [*]volatile u16 {
    return @ptrFromInt(vq_va + 512 + 4);
}

fn postBuf(id: u16) void {
    availRing()[avail_shadow % q_num] = id;
    avail_shadow +%= 1;
}

fn kick() void {
    const avail_idx: *volatile u16 = @ptrFromInt(vq_va + 512 + 2);
    usys.barrier();
    avail_idx.* = avail_shadow;
    usys.barrier();
    dev.notify(q_event);
}

fn bringUp(log_h: u64) void {
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(170);
    irq_notif = n.data[0];

    dev = virtio.Dev.open(dev_h, .input) orelse {
        _ = usys.warn(log_h, "inputsvc: the device handed to us is not a virtio-input");
        usys.exit(172);
    };
    if (usys.irqBind(dev_h, irq_notif, 0) != .ok) usys.exit(173);
    if (usys.notifyBind(irq_notif) != .ok) usys.exit(168);

    // DMA: page 0 = event virtqueue, page 1 = the event buffers.
    const dma = usys.dmaAlloc(2);
    if (dma.err != .ok) usys.exit(174);
    vq_va = dma.data[0];
    vq_dev = dma.data[1];
    buf_va = dma.data[0] + 4096;
    buf_dev = dma.data[1] + 4096;

    _ = dev.negotiate(0, 0) orelse usys.exit(176);
    if (!dev.queueSetup(q_event, q_num, vq_dev, vq_dev + 512, vq_dev + 1024)) usys.exit(177);
    statusSetup();
    dev.driverOk();

    const descs: [*]volatile Desc = @ptrFromInt(vq_va);
    for (0..q_num) |i| {
        descs[i] = .{ .addr = buf_dev + i * ev_bytes, .len = ev_bytes, .flags = desc_f_write, .next = 0 };
        postBuf(@intCast(i));
    }
    kick();
    _ = usys.log(log_h, "input: ready");
}

/// One event at used-ring slot `used_seen`: returns its {type, code,
/// value} and recycles the buffer.
const Event = struct { etype: u16, code: u16, value: u32 };
fn nextEvent() Event {
    usys.barrier();
    const elem: *volatile extern struct { id: u32, len: u32 } =
        @ptrFromInt(vq_va + 1024 + 4 + (used_seen % q_num) * 8);
    const id: u16 = @intCast(elem.id);
    const base = buf_va + @as(u64, id) * ev_bytes;
    const ev: [*]volatile u16 = @ptrFromInt(base);
    const e = Event{ .etype = ev[0], .code = ev[1], .value = @as(*volatile u32, @ptrFromInt(base + 4)).* };
    postBuf(id);
    used_seen +%= 1;
    return e;
}

fn usedIdx() u16 {
    return @as(*volatile u16, @ptrFromInt(vq_va + 1024 + 2)).*;
}

// -------------------------------------------------------- mode 1: drill

fn logKey(log_h: u64, code: u16) void {
    var line: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&line, "input: key {d}", .{code}) catch return;
    _ = usys.log(log_h, s);
}

fn drillLoop(log_h: u64) noreturn {
    var presses: u64 = 0;
    while (presses < want_presses) {
        while (used_seen == usedIdx()) {
            _ = usys.notifyWait(irq_notif);
            _ = dev.isrRead();
            _ = usys.irqAck(dev_h, 0); // re-enable a level line (INTx, no ITS); nothing under MSI-X
        }
        while (used_seen != usedIdx()) {
            const e = nextEvent();
            if (e.etype == ev_key and e.value == 1) {
                logKey(log_h, e.code);
                presses += 1;
            }
        }
        kick();
    }
    _ = usys.log(log_h, "input: done");
    usys.exit(0);
}

// -------------------------------------------------------- mode 0: serve

var shm_va: u64 = 0;
var shm_len: u64 = 0;
/// Raw events (`shared.kbdEvent`) not yet read; the device's own
/// repeats (value 2) are not kept: keysvc repeats.
var fifo: [256]u32 = undefined;
var fifo_head: usize = 0;
var fifo_tail: usize = 0;
/// The reader's `read`, held until there is a key (its token and max).
var key_wait: ?struct { token: u64, max: u64 } = null;
var first_key_said = false;

fn fifoPush(e: u32) void {
    const next = (fifo_tail + 1) % fifo.len;
    if (next == fifo_head) return; // full: drop
    fifo[fifo_tail] = e;
    fifo_tail = next;
}

/// File every key event the device has queued.
fn drainEvents() void {
    while (used_seen != usedIdx()) {
        const e = nextEvent();
        if (e.etype == ev_key and e.value <= 1) fifoPush(shared.kbdEvent(e.code, e.value == 1, 0));
    }
    kick();
}

fn answerWaiting(chan_h: u64, log_h: u64) void {
    const w = key_wait orelse return;
    if (fifo_head == fifo_tail or shm_va == 0) return;
    const dst: [*]volatile u32 = @ptrFromInt(shm_va);
    var n: u64 = 0;
    const limit = @min(w.max, shm_len / 4);
    while (n < limit and fifo_head != fifo_tail) : (n += 1) {
        dst[n] = fifo[fifo_head];
        fifo_head = (fifo_head + 1) % fifo.len;
    }
    key_wait = null;
    if (!first_key_said) {
        first_key_said = true;
        _ = usys.log(log_h, "input: first key from the virtio keyboard");
    }
    _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .n = .{ .n = n } }, 0, w.token);
}

// The status queue (queue 1): the driver tells the device its lights,
// as evdev events (EV_LED, then EV_SYN). QEMU's keyboard passes them to
// the host's.
const q_status = 1;
const st_num = 8;
const ev_led = 0x11;
var st_shadow: u16 = 0;
var st_next: u16 = 0;
var leds_ok = false;

fn statusSetup() void {
    // Page 0's upper half: the status queue's ring; page 1's upper half
    // its buffers (8 events of 8 bytes).
    leds_ok = dev.queueSetup(q_status, st_num, vq_dev + 2048, vq_dev + 2048 + 512, vq_dev + 3072);
}

fn setLeds(mask: u64) bool {
    if (!leds_ok) return false;
    const descs: [*]volatile Desc = @ptrFromInt(vq_va + 2048);
    const avail: [*]volatile u16 = @ptrFromInt(vq_va + 2048 + 512 + 4);
    const events = [_][3]u32{ .{ ev_led, 0, @intCast(mask & 1) }, .{ ev_led, 1, @intCast(mask >> 1 & 1) }, .{ ev_led, 2, @intCast(mask >> 2 & 1) }, .{ ev_syn, 0, 0 } };
    for (events) |e| {
        const slot = st_next % st_num;
        st_next +%= 1;
        const at = buf_va + 2048 + @as(u64, slot) * ev_bytes;
        const p: [*]volatile u16 = @ptrFromInt(at);
        p[0] = @intCast(e[0]);
        p[1] = @intCast(e[1]);
        @as(*volatile u32, @ptrFromInt(at + 4)).* = e[2];
        descs[slot] = .{ .addr = buf_dev + 2048 + @as(u64, slot) * ev_bytes, .len = ev_bytes, .flags = 0, .next = 0 };
        avail[st_shadow % st_num] = slot;
        st_shadow +%= 1;
    }
    const idx: *volatile u16 = @ptrFromInt(vq_va + 2048 + 512 + 2);
    usys.barrier();
    idx.* = st_shadow;
    usys.barrier();
    dev.notify(q_status);
    return true;
}

/// Serve the raw keyboard protocol to its one reader (keysvc): a `read`
/// is held by its token until a key goes down or up, so `leds` can be
/// answered meanwhile.
fn serveLoop(chan_h: u64, log_h: u64) noreturn {
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(irq_notif);
            _ = dev.isrRead();
            _ = usys.irqAck(dev_h, 0); // re-enable a level line (INTx, no ITS); nothing under MSI-X
            drainEvents();
            answerWaiting(chan_h, log_h);
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(175);
        const req = shared.decodeMsg(shared.KbdReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .kbd_err = .{ .code = 1 } }, 0, r.token);
            continue;
        };
        switch (req) {
            .setup => {
                if (r.cap != 0) {
                    const m = usys.shmMap(r.cap);
                    if (m.err == .ok) {
                        if (shm_va != 0) _ = usys.shmUnmap(shm_va);
                        shm_va = m.data[0];
                        shm_len = m.data[1] * 4096;
                    }
                    _ = usys.capDrop(r.cap);
                }
                // A new reader (a keyboard service started again) reads
                // from now: what was pressed while there was none is
                // not typed late.
                fifo_head = fifo_tail;
                _ = usys.replyTypedTo(shared.KbdResp, chan_h, .ok, 0, r.token);
            },
            .read => |q| {
                if (shm_va == 0) {
                    _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .kbd_err = .{ .code = 3 } }, 0, r.token);
                    continue;
                }
                // One reader; a second read answers the first with nothing.
                if (key_wait) |w| _ = usys.replyTypedTo(shared.KbdResp, chan_h, .{ .n = .{ .n = 0 } }, 0, w.token);
                key_wait = .{ .token = r.token, .max = q.max };
                drainEvents();
                answerWaiting(chan_h, log_h);
            },
            .leds => |q| {
                const ok = setLeds(q.mask);
                _ = usys.replyTypedTo(shared.KbdResp, chan_h, if (ok) .ok else .{ .kbd_err = .{ .code = 4 } }, 0, r.token);
            },
        }
    }
}

// ------------------------------------------------- pointer (tablet) modes

// A tablet reports absolute position on EV_ABS and buttons on EV_KEY,
// framed by EV_SYN. We accumulate the current position/buttons across an
// event group, and on each SYN push a frame into a small ring. Frames are
// coalesced ONLY across position changes with the same button state, so a
// fast click (button down then up) is never dropped by move traffic, while
// a stream of pure moves collapses to the latest.
var ptr_x: u32 = 0;
var ptr_y: u32 = 0;
var ptr_buttons: u32 = 0;

const PtrFrame = struct { x: u32, y: u32, buttons: u32 };
var pframes: [32]PtrFrame = undefined;
var pf_head: usize = 0;
var pf_tail: usize = 0;

fn pushFrame() void {
    // Preserve the transition frame; only later moves may replace a move.
    if (pf_head != pf_tail) {
        const last = (pf_tail + pframes.len - 1) % pframes.len;
        const before: ?u32 = if (last != pf_head) pframes[(last + pframes.len - 1) % pframes.len].buttons else null;
        if (shared.pointerCanCoalesce(before, pframes[last].buttons, ptr_buttons)) {
            pframes[last] = .{ .x = ptr_x, .y = ptr_y, .buttons = ptr_buttons };
            return;
        }
    }
    const nt = (pf_tail + 1) % pframes.len;
    if (nt == pf_head) return; // full: drop the newest (moves are lossy)
    pframes[pf_tail] = .{ .x = ptr_x, .y = ptr_y, .buttons = ptr_buttons };
    pf_tail = nt;
}

fn applyPointerEvent(e: Event) void {
    switch (e.etype) {
        2 => { // EV_REL / REL_WHEEL: positive scrolls toward the beginning.
            if (e.code == 8) {
                const delta: i32 = @bitCast(e.value);
                const sum = @as(i32, shared.ptrWheel(ptr_buttons)) +| delta;
                const steps: i8 = @intCast(std.math.clamp(sum, -127, 127));
                ptr_buttons = (ptr_buttons & 0xff) | (@as(u32, @as(u8, @bitCast(steps))) << 8);
            }
        },
        ev_abs => switch (e.code) {
            abs_x => ptr_x = e.value,
            abs_y => ptr_y = e.value,
            else => {},
        },
        ev_key => {
            const bit: u32 = switch (e.code) {
                btn_left => 1,
                btn_right => 2,
                btn_middle => 4,
                else => 0,
            };
            if (bit != 0) {
                if (e.value != 0) ptr_buttons |= bit else ptr_buttons &= ~bit;
            }
        },
        ev_syn => {
            pushFrame();
            ptr_buttons &= 0xff;
        },
        else => {},
    }
}

fn drainPointer() void {
    while (used_seen != usedIdx()) applyPointerEvent(nextEvent());
    kick();
}

fn frameReady() bool {
    return pf_head != pf_tail;
}
fn popFrame() PtrFrame {
    const f = pframes[pf_head];
    pf_head = (pf_head + 1) % pframes.len;
    return f;
}

// -------------------------------------------------- mode 3: pointer drill

fn drillPointer(log_h: u64) noreturn {
    _ = usys.log(log_h, "ptr: ready");
    var clicks: u64 = 0;
    while (clicks < 1) {
        while (!frameReady()) {
            _ = usys.notifyWait(irq_notif);
            _ = dev.isrRead();
            _ = usys.irqAck(dev_h, 0); // re-enable a level line (INTx, no ITS); nothing under MSI-X
            drainPointer();
        }
        const f = popFrame();
        var line: [48]u8 = undefined;
        const s = std.fmt.bufPrint(&line, "ptr: x={d} y={d} b={d}", .{ f.x, f.y, f.buttons }) catch continue;
        _ = usys.log(log_h, s);
        if (f.buttons & 1 != 0) clicks += 1; // a left-button press
    }
    _ = usys.log(log_h, "ptr: click");
    usys.exit(0);
}

// -------------------------------------------------- mode 2: pointer serve

/// Serve the pointer protocol: a `read` blocks until the next pointer
/// frame and returns the absolute position + button bitmask (single
/// client, like the keyboard serve).
fn servePointer(chan_h: u64) noreturn {
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            // Drain the doorbell (clear the latched bit) as well as the
            // device, or the still-set notification re-fires recv forever.
            _ = usys.notifyWait(irq_notif);
            _ = dev.isrRead();
            _ = usys.irqAck(dev_h, 0); // re-enable a level line (INTx, no ITS); nothing under MSI-X
            drainPointer();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) usys.exit(175);
        const req = shared.decodeMsg(shared.PtrReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTyped(shared.PtrResp, chan_h, .{ .ptr_err = .{ .code = 1 } }, 0);
            continue;
        };
        switch (req) {
            .read => {
                drainPointer();
                while (!frameReady()) {
                    _ = usys.notifyWait(irq_notif);
                    _ = dev.isrRead();
                    _ = usys.irqAck(dev_h, 0); // re-enable a level line (INTx, no ITS); nothing under MSI-X
                    drainPointer();
                }
                const f = popFrame();
                _ = usys.replyTyped(shared.PtrResp, chan_h, .{ .moved = .{ .x = f.x, .y = f.y, .buttons = f.buttons } }, 0);
            },
        }
    }
}
