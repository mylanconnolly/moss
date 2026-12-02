//! The Raspberry Pi's firmware, as moss reaches it: the one holder of
//! the mailbox (`brcm,bcm2835-mbox`) to the VideoCore, which on this
//! board keeps the processor's clock and voltage for itself.
//!
//! The mailbox is a register that takes the address of a message in
//! memory; the firmware reads the request there and writes its answer
//! over it. The firmware is behind no IOMMU and reaches all of memory,
//! so whoever holds this register can have any address written to, and
//! the messages themselves reach every power domain, pin and voltage on
//! the board. That is the kernel's level of trust, and on this board
//! this program has it (ROADMAP, "DMA trust": the Pi 5's firmware
//! driver, by name). It is handed to this program and no other, and
//! what it offers everyone else is `FwReq`: questions with numbers for
//! answers. No message, no address and no tag crosses that channel.
//!
//! To read: the processor's clock (now, least, most, and as the
//! firmware measures it), the core voltage, and the firmware's record
//! of under-voltage and throttling. To set: the processor's clock, and
//! only on the control endpoint this program exports to init, which a
//! unit file must ask for (`control: true`); the firmware moves the
//! voltage with it.
//!
//! The registers are bcm2835-mailbox.c's, the messages the firmware's
//! property interface (raspberrypi-firmware.h), both the vendor
//! kernel's.

const std = @import("std");
const builtin = @import("builtin");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("vcfw"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// The mailbox within its page (the tree's `mailbox@7c013880`).
const in_page = 0x880;
// Mailbox 0 is the firmware's to us, mailbox 1 ours to it.
const mail0_read = 0x00;
const mail0_status = 0x18;
const mail1_write = 0x20;
const mail1_status = 0x38;
const status_full: u32 = 1 << 31;
const status_empty: u32 = 1 << 30;
/// The channel of the property interface, in an address's low bits.
const channel_property: u32 = 8;

const tag_firmware_revision = 0x0000_0001;
const tag_clock_rate = 0x0003_0002;
const tag_voltage = 0x0003_0003;
const tag_max_clock_rate = 0x0003_0004;
const tag_min_clock_rate = 0x0003_0007;
const tag_throttled = 0x0003_0046;
const tag_clock_measured = 0x0003_0047;
const tag_set_clock_rate = 0x0003_8002;
/// The badge of the endpoint that may set what the others only read.
const control_badge: u64 = 1;
const clock_arm = 3;
const voltage_core = 1;
const code_request: u32 = 0;
const code_done: u32 = 0x8000_0000;

var glog: u64 = 0;
var base: u64 = 0;
/// One page for the message, and the address the firmware knows it by.
var msg: [*]volatile u32 = undefined;
var msg_addr: u32 = 0;

fn reg(off: u64) *volatile u32 {
    return @ptrFromInt(base + in_page + off);
}

fn logf(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, fmt, args) catch "vcfw: (a line too long to log)");
}

/// Write the message out to memory and drop it from the cache: the
/// firmware reads and writes behind the CPU's caches.
fn flush() void {
    if (builtin.cpu.arch != .aarch64) return;
    var a = @intFromPtr(msg);
    const end = a + 256;
    while (a < end) : (a += 64) {
        asm volatile ("dc civac, %[a]"
            :
            : [a] "r" (a),
        );
    }
    asm volatile ("dsb ish");
}

/// Wait for `status` to lose `bit`; false after about a second.
fn waitClear(status: u64, bit: u32) bool {
    var spins: u32 = 0;
    while (reg(status).* & bit != 0) : (spins += 1) {
        if (spins < 1000) continue;
        if (spins > 1100) return false;
        usys.sleep(1);
    }
    return true;
}

/// One tag with `values` as its request; the answer's words are left
/// in `values`. False when the firmware does not answer or refuses.
fn ask(tag: u32, values: []u32) bool {
    const n = values.len;
    msg[0] = @intCast((6 + n) * 4);
    msg[1] = code_request;
    msg[2] = tag;
    msg[3] = @intCast(n * 4);
    msg[4] = 0;
    for (values, 0..) |v, i| msg[5 + i] = v;
    msg[5 + n] = 0;
    flush();
    if (!waitClear(mail1_status, status_full)) return false;
    reg(mail1_write).* = msg_addr | channel_property;
    while (true) {
        if (!waitClear(mail0_status, status_empty)) return false;
        const got = reg(mail0_read).*;
        if (got & 0xf == channel_property) break;
    }
    flush();
    if (msg[1] != code_done or msg[4] & code_done == 0) return false;
    for (values, 0..) |*v, i| v.* = msg[5 + i];
    return true;
}

/// A clock question: `tag` of the processor's clock, in Hz; 0 when the
/// firmware does not say.
fn clock(tag: u32) u64 {
    var v = [_]u32{ clock_arm, 0 };
    return if (ask(tag, &v)) v[1] else 0;
}

fn coreMicrovolts() u64 {
    var v = [_]u32{ voltage_core, 0 };
    return if (ask(tag_voltage, &v)) v[1] else 0;
}

/// The firmware's record: bit 0 under-voltage now, 1 frequency capped,
/// 2 throttled, 3 soft temperature limit; 16..19 the same, since boot.
fn throttled() u64 {
    var v = [_]u32{0};
    return if (ask(tag_throttled, &v)) v[0] else 0;
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const control = usys.chanMint(chan_h, control_badge);
    if (control.err != .ok) usys.exit(160);
    const setup = boot.takeExport(chan_h, control.data[1]);
    _ = usys.capDrop(control.data[1]);
    const dev_h = setup.device(.vc_mailbox);
    if (dev_h == 0) usys.exit(169);
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    base = m.data[0];
    const d = usys.dmaAlloc(1);
    if (d.err != .ok) usys.exit(162);
    // The register holds 28 bits of address above the channel's four:
    // the message must sit below 4 GB, sixteen-byte aligned.
    if (d.data[1] >= (1 << 32) or d.data[1] & 0xf != 0) {
        logf("vcfw: the message page is at {x}, out of the mailbox's reach; not serving", .{d.data[1]});
        usys.exit(163);
    }
    msg = @ptrFromInt(d.data[0]);
    msg_addr = @intCast(d.data[1]);

    var rev = [_]u32{0};
    const answers = ask(tag_firmware_revision, &rev);
    if (!answers) {
        logf("vcfw: the firmware does not answer its mailbox; every question will fail", .{});
    } else {
        logf("vcfw: firmware {x}; processor clock {d} Hz now ({d} measured), {d} to {d}; core {d} uV; throttle record {x}", .{ rev[0], clock(tag_clock_rate), clock(tag_clock_measured), clock(tag_min_clock_rate), clock(tag_max_clock_rate), coreMicrovolts(), throttled() });
    }

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) continue;
        if (r.err != .ok) usys.exit(165);
        const req = shared.decodeMsg(shared.FwReq, r.data) orelse {
            _ = usys.replyTyped(shared.FwResp, chan_h, .failed, 0);
            continue;
        };
        const resp: shared.FwResp = switch (req) {
            .cpu => blk: {
                const hz = clock(tag_clock_rate);
                if (hz == 0) break :blk .failed;
                break :blk .{ .cpu = .{ .hz = hz, .min_hz = clock(tag_min_clock_rate), .max_hz = clock(tag_max_clock_rate) } };
            },
            .power => blk: {
                const uv = coreMicrovolts();
                if (uv == 0) break :blk .failed;
                break :blk .{ .power = .{ .core_uv = uv, .measured_hz = clock(tag_clock_measured), .throttled = throttled() } };
            },
            .set_cpu => |q| blk: {
                if (r.badge != control_badge) break :blk .failed;
                const lo = clock(tag_min_clock_rate);
                const hi = clock(tag_max_clock_rate);
                if (lo == 0 or hi < lo) break :blk .failed;
                // Clock, rate, and "leave turbo as it is" = 0.
                var v = [_]u32{ clock_arm, @intCast(std.math.clamp(q.hz, lo, hi)), 0 };
                if (!ask(tag_set_clock_rate, &v)) break :blk .failed;
                break :blk .{ .cpu = .{ .hz = v[1], .min_hz = lo, .max_hz = hi } };
            },
        };
        _ = usys.replyTyped(shared.FwResp, chan_h, resp, 0);
    }
}
