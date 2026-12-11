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
//! The device is this driver's alone once it has claimed the console
//! (`console_claim`): the kernel, which printed its log here polled
//! until then, stops touching the UART and only appends log lines to
//! its ring; the driver reads them (`console_read`) and transmits them
//! between whatever the shell writes, each on a line of its own. One
//! writer per device — two, each polling "the FIFO has room", lost and
//! interleaved bytes on the Raspberry Pi 5. The kernel takes the
//! console back if this driver dies, and to panic. The driver leaves
//! the line settings as it finds them (firmware's, or the kernel's own
//! on a UART it found disabled) and only enables the receive interrupts.
//!
//! The log's times. The kernel stamps each line with the time of day in
//! UTC (it knows no zone, and never will); this driver is what writes
//! them for a person, so it is what writes them in the system's zone,
//! once it is told one (`zone`, from the serial line's shell, which
//! reads the system's default from its settings and the zone's data
//! from the same database the locale service reads). Until then a time
//! of day goes out marked `Z`, UTC; from then on it goes out unmarked,
//! in the zone, and a line of its own says so — again whenever the
//! zone's offset changes (summer time), so the times never seem to run
//! back without a word. A time since boot (`+12.345`) is written as it
//! is. Nothing stored changes: the ring, the kept log and its files
//! stay UTC; only what this driver transmits is converted.

const std = @import("std");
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
    _ = usys.log(log_h, "uart: PL011 console up; the log's times are UTC (marked Z) until the system's time zone is told");
    // From here the console is ours: the log is read, not written past us.
    const claim = usys.consoleClaim(dev_h);
    if (claim.err != .ok) usys.exit(164);
    log_from = claim.data[0];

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
            .take => |q| {
                drainRx();
                replyRead(chan_h, q.max);
            },
            // Nothing was put up for the caller: the line is the line.
            .done => _ = usys.replyTyped(shared.ConsResp, chan_h, .ok, 0),
            // A serial line has no window to be focused.
            .focused => _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 4 } }, 0),
            .zone => |z| {
                const ok = r.cap != 0 and takeZone(r.cap, z.len);
                if (r.cap != 0) _ = usys.capDrop(r.cap);
                _ = usys.replyTyped(shared.ConsResp, chan_h, if (ok) .ok else .{ .cons_err = .{ .code = 5 } }, 0);
            },
            .write => |w| {
                if (shm_va == 0 or w.len == 0 or w.len > shm_len) {
                    _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .cons_err = .{ .code = 2 } }, 0);
                    continue;
                }
                // What was logged before this was written goes first.
                drainLog();
                const src: [*]const volatile u8 = @ptrFromInt(shm_va);
                for (0..w.len) |i| put(src[i]);
                _ = usys.replyTyped(shared.ConsResp, chan_h, .{ .n = .{ .n = w.len } }, 0);
            },
        }
    }
}

/// Woken — by the UART's interrupt, or by the kernel with log lines to
/// print (the same notification): take what the UART holds, clear its
/// causes, let the line (level-triggered, masked by the kernel at
/// delivery) through again, and print the log.
fn service() void {
    drainRx();
    reg(icr).* = int_rx | int_rt;
    _ = usys.irqAck(dev_h, 0);
    drainLog();
}

/// The log offset the next read starts at: everything before it has
/// been transmitted.
var log_from: u64 = 0;
/// Whether the terminal's cursor is past the start of a line.
var mid_line = false;

fn put(byte: u8) void {
    while (reg(fr).* & fr_txff != 0) {}
    reg(dr).* = byte;
    mid_line = byte != '\n' and byte != '\r';
}

/// Transmit every log line the kernel holds for us, each on a line of
/// its own: if the shell left the cursor mid-line (a prompt, a partial
/// line of output), a line break goes first.
fn drainLog() void {
    var buf: [512]u8 = undefined;
    while (true) {
        const r = usys.consoleRead(dev_h, log_from, &buf);
        if (r.err != .ok or r.data[0] == 0) return;
        if (r.data[1] > log_from and log_from != 0) {
            for ("\r\n[uart: log lines lost — the console fell behind]\r\n") |c| put(c);
            line_start = true;
            head_len = 0;
        }
        if (mid_line and line_start and head_len == 0) {
            put('\r');
            put('\n');
        }
        for (buf[0..r.data[0]]) |c| logByte(c);
        log_from = r.data[1] + r.data[0];
    }
}

// ------------------------------------------------------------ the times

/// The zone the log's times are written in, as the shell sent it: its
/// name and its data from the time zone database. None: UTC, marked.
var zone_name: [48]u8 = undefined;
var zone_name_len: usize = 0;
var zone_data: [8192]u8 = undefined;
var zone: ?shared.tz.Zone = null;
/// The offset the last converted time was written at, so a change of
/// it (summer time, a new zone) is said before the first line it moves.
var written_offset: ?i32 = null;

/// Take the zone from the page the shell sent: copied, checked, and
/// the page let go. A zone whose data does not read is refused, and the
/// times stay UTC and marked.
fn takeZone(cap: u64, len: u64) bool {
    const m = usys.shmMap(cap);
    if (m.err != .ok) return false;
    defer _ = usys.shmUnmap(m.data[0]);
    const page: [*]const u8 = @ptrFromInt(m.data[0]);
    const have = @min(len, m.data[1] * 4096);
    if (have < 6) return false;
    const nlen = std.mem.readInt(u16, page[0..2], .little);
    if (nlen == 0 or nlen > zone_name.len or 2 + nlen + 4 > have) return false;
    const dlen = std.mem.readInt(u32, page[2 + nlen ..][0..4], .little);
    if (dlen == 0 or dlen > zone_data.len or 2 + nlen + 4 + dlen > have) return false;
    @memcpy(zone_name[0..nlen], page[2 .. 2 + nlen]);
    @memcpy(zone_data[0..dlen], page[2 + nlen + 4 ..][0..dlen]);
    const z: shared.tz.Zone = .{ .name = zone_name[0..nlen], .data = zone_data[0..dlen] };
    zone_name_len = nlen;
    zone = z;
    written_offset = null;
    return true;
}

/// Whether the next log byte starts a line, and the start of the line
/// held back until its stamp is known whole.
var line_start = true;
var head: [16]u8 = undefined;
var head_len: usize = 0;

fn logByte(c: u8) void {
    if (line_start) {
        if (c != ' ' and c != '\n' and head_len < head.len) {
            head[head_len] = c;
            head_len += 1;
            return;
        }
        writeHead();
        line_start = false;
    }
    if (c == '\n') {
        put('\r');
        put('\n');
        line_start = true;
        return;
    }
    put(c);
}

/// The start of a line: a time of day (`03:14:22.123`, UTC) written in
/// the zone, or marked `Z` while there is none; anything else as it is.
fn writeHead() void {
    const h = head[0..head_len];
    head_len = 0;
    if (!isClock(h)) {
        for (h) |c| put(c);
        return;
    }
    const z = zone orelse {
        for (h) |c| put(c);
        put('Z');
        return;
    };
    const now = usys.wallMs() orelse {
        for (h) |c| put(c);
        put('Z');
        return;
    };
    // The stamp is a time of day: the instant is today's, or the day
    // before's when today's would be ahead of now (the line is older).
    const day: u64 = 86_400_000;
    const d = clockMs(h);
    var w = (now / day) * day + d;
    if (w > now + 60_000) w -|= day;
    const info = z.at(@intCast(w / 1000));
    if (written_offset == null or written_offset.? != info.offset) {
        written_offset = info.offset;
        sayZone(info);
    }
    var b: [16]u8 = undefined;
    const local: i64 = @as(i64, @intCast(w)) + @as(i64, info.offset) * 1000;
    for (shared.civil.clockText(&b, @intCast(@max(local, 0)))) |c| put(c);
}

/// `[log times are America/Chicago (UTC-06:00, CST) from here]`: the
/// times before it were marked Z (UTC) or were at another offset.
fn sayZone(info: shared.tz.Info) void {
    var b: [128]u8 = undefined;
    const off: i32 = info.offset;
    const a: u32 = @abs(off);
    const text = std.fmt.bufPrint(&b, "[log times are {s} (UTC{c}{d:0>2}:{d:0>2}, {s}) from here]\r\n", .{ zone_name[0..zone_name_len], @as(u8, if (off < 0) '-' else '+'), a / 3600, (a % 3600) / 60, info.abbrev }) catch return;
    for (text) |c| put(c);
}

fn isClock(t: []const u8) bool {
    if (t.len != 12 or t[2] != ':' or t[5] != ':' or t[8] != '.') return false;
    for (t, 0..) |c, i| {
        if (i == 2 or i == 5 or i == 8) continue;
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn clockMs(t: []const u8) u64 {
    const n = struct {
        fn of(s: []const u8) u64 {
            var v: u64 = 0;
            for (s) |c| v = v * 10 + (c - '0');
            return v;
        }
    }.of;
    return ((n(t[0..2]) * 60 + n(t[3..5])) * 60 + n(t[6..8])) * 1000 + n(t[9..12]);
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
