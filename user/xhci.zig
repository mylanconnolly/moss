//! A USB host controller (xHCI): the one owner of the controller and
//! of every port on it. For a PC's controller, QEMU's `qemu-xhci`,
//! and (not yet) the two inside the Raspberry Pi 5's RP1.
//!
//! What it does today: takes the controller from the firmware, resets
//! and starts it, and for every device on one of its own ports gives
//! it an address and reads what it says it is (its device and
//! configuration descriptors, its names). A device plugged in or
//! pulled out later is seen through the controller's interrupt and
//! handled the same way.
//!
//! Anyone given this service may ask what is plugged in (`UsbReq`).
//! A device itself is driven by another program: the supervisor asks
//! for a channel held to one class of interface (keyboards and mice,
//! say) and gives it to that class's driver, which may then start the
//! interfaces of that class and no other, send them their class's own
//! requests, and wait for their reports. This program stays the one
//! owner of the controller and of every ring; a class driver never
//! touches either.
//!
//! On the Raspberry Pi 5 the controllers are the two inside RP1: the
//! same xHCI registers inside Synopsys's wrapper (Linux's dwc3), whose
//! own registers are set for host mode first; reached through the
//! PCIe link's driver, which also arms the interrupt; and, for the
//! first of the two, with the two pins that switch the sockets' power.
//!
//! Not done, in the order planned: hubs, so only devices plugged
//! straight into the machine are found; bulk endpoints, so a drive
//! is listed and cannot be read.
//!
//! On a machine with no such controller it stays up and answers that
//! nothing is there.
//!
//! How the controller is talked to. It reads and writes memory itself
//! (DMA), all of it this program's own DMA memory: a table of device
//! contexts, a ring of commands, a ring of events it writes, and for
//! each device a context, a ring for its control endpoint and one
//! page its descriptors are read into. Work is put on a ring as
//! 16-byte entries and a doorbell register is written; the answer
//! comes back as an entry on the event ring. A command or a control
//! transfer here is waited for by reading the event ring until its
//! answer is there; what is not asked for (a port changing) raises
//! the interrupt.
//!
//! From the eXtensible Host Controller Interface specification 1.2:
//! the registers (5), the rings and their entries (4.9, 6.4), the
//! device contexts (6.2), starting the controller (4.2), and
//! attaching a device (4.3).

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const usb = @import("mosslib").usb;

comptime {
    asm (usys.imageHeader("xhci"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// Capability registers, from the start of the device's memory.
const c_caplength = 0x00; // u8; the version in the u16 at 2
const c_hcsparams1 = 0x04;
const c_hcsparams2 = 0x08;
const c_hccparams1 = 0x10;
const c_dboff = 0x14;
const c_rtsoff = 0x18;

// Operational registers, `caplength` further on.
const o_usbcmd = 0x00;
const o_usbsts = 0x04;
const o_pagesize = 0x08;
const o_crcr = 0x18; // u64
const o_dcbaap = 0x30; // u64
const o_config = 0x38;
const o_ports = 0x400; // 16 bytes a port, the first PORTSC

const cmd_run: u32 = 1 << 0;
const cmd_reset: u32 = 1 << 1;
const cmd_interrupts: u32 = 1 << 2;
const sts_halted: u32 = 1 << 0;
const sts_event: u32 = 1 << 3;
const sts_not_ready: u32 = 1 << 11;

// A port's status and control register. Writing it is delicate: the
// "enabled" bit is cleared by writing 1, and so is every "changed"
// bit, so a write names exactly what it means and nothing read back.
const p_connected: u32 = 1 << 0;
const p_enabled: u32 = 1 << 1;
const p_reset: u32 = 1 << 4;
const p_power: u32 = 1 << 9;
const p_connect_changed: u32 = 1 << 17;
const p_reset_changed: u32 = 1 << 21;
/// Every "this changed" bit (connect, enable, warm reset, over-current,
/// reset, link state, configuration error).
const p_changes: u32 = 0x00fe_0000;

// The first interrupter, from the runtime registers' start.
const i_iman = 0x20;
const i_imod = 0x24;
const i_erstsz = 0x28;
const i_erstba = 0x30; // u64
const i_erdp = 0x38; // u64

// Ring entries (TRBs): their kind is bits 10-15 of the last word.
const t_normal = 1;
const t_setup = 2;
const t_data = 3;
const t_status = 4;
const t_link = 6;
const t_enable_slot = 9;
const t_disable_slot = 10;
const t_address_device = 11;
const t_configure_endpoint = 12;
const t_evaluate_context = 13;
const t_reset_endpoint = 14;
const t_set_dequeue = 16;
const t_ev_transfer = 32;
const t_ev_command = 33;
const t_ev_port = 34;

const cc_success = 1;
const cc_short = 13;

const Trb = extern struct { param: u64, status: u32, control: u32 };

comptime {
    std.debug.assert(@sizeOf(Trb) == 16);
}

/// Entries in a ring's one page; the last links back to the first.
const ring_len = 4096 / 16;

/// A ring this program fills and the controller empties.
const Ring = struct {
    va: u64 = 0,
    dev: u64 = 0,
    at: u32 = 0,
    cycle: u32 = 1,

    fn init(r: *Ring, va: u64, dev: u64) void {
        @memset(@as([*]u8, @ptrFromInt(va))[0..4096], 0);
        flush(va, 4096);
        r.* = .{ .va = va, .dev = dev };
    }

    fn entry(r: *const Ring, i: u32) *volatile Trb {
        return @ptrFromInt(r.va + @as(u64, i) * 16);
    }

    /// Put one entry on; where the controller will see it, which is
    /// how its answer names it.
    fn put(r: *Ring, param: u64, status: u32, control: u32) u64 {
        const e = r.entry(r.at);
        const where = r.dev + @as(u64, r.at) * 16;
        e.param = param;
        e.status = status;
        e.control = (control & ~@as(u32, 1)) | r.cycle;
        flush(@intFromPtr(e), 16);
        r.at += 1;
        if (r.at == ring_len - 1) {
            // The link back, handed over with the cycle it is in; the
            // controller flips its own as it passes (the toggle bit).
            const l = r.entry(r.at);
            l.param = r.dev;
            l.status = 0;
            l.control = (t_link << 10) | (1 << 1) | r.cycle;
            flush(@intFromPtr(l), 16);
            r.at = 0;
            r.cycle ^= 1;
        }
        return where;
    }
};

const Event = struct {
    kind: u8 = 0,
    code: u8 = 0,
    slot: u8 = 0,
    endpoint: u8 = 0,
    param: u64 = 0,
    /// A transfer's bytes not moved; a command's own answer.
    low: u32 = 0,
};

/// The most devices this driver holds at once.
const max_slots = 16;

/// An interface of a device, as its configuration says, and the one
/// endpoint this drives for it: its first interrupt endpoint towards
/// the host.
const Iface = struct {
    number: u8 = 0,
    class: u8 = 0,
    subclass: u8 = 0,
    protocol: u8 = 0,
    /// The endpoint's address (0: it has none), largest packet and
    /// how often it says to be asked.
    ep: u8 = 0,
    max_packet: u16 = 0,
    interval: u8 = 0,
    open: bool = false,
    ring: Ring = .{},

    /// Where the controller keeps the endpoint: twice its number,
    /// plus one for towards the host.
    fn dci(i: *const Iface) u8 {
        return (i.ep & 0xf) * 2 + 1;
    }
};

const max_ifaces = 4;

const Device = struct {
    /// Two pages for each interface that has been started, kept as
    /// the four below are: its endpoint's ring, and what is read.
    ep_va: [max_ifaces]u64 = @splat(0),
    ep_dev: [max_ifaces]u64 = @splat(0),
    ifaces: [max_ifaces]Iface = @splat(.{}),
    n_ifaces: u8 = 0,
    /// Its configuration's number for itself, and whether it has
    /// been put in it.
    config: u8 = 0,
    configured: bool = false,
    /// Which plugging-in this is, of all this driver has seen: part
    /// of an interface's id, so an id does not outlive its device.
    serial: u32 = 0,
    /// Four pages, kept once a slot number has been used: the context
    /// the controller is told of a device with, the one it keeps, the
    /// control endpoint's ring, and the page descriptors are read into.
    mem_va: u64 = 0,
    mem_dev: u64 = 0,
    live: bool = false,
    port: u8 = 0,
    speed: usb.Speed = .unknown,
    ep0: Ring = .{},
    desc: ?usb.Device = null,
    /// The first interface's class, subclass and protocol.
    class: [3]u8 = .{ 0, 0, 0 },
    interfaces: u8 = 0,
    /// Its names as it gave them, cut to what a reply carries.
    product: [24]u8 = @splat(0),
    maker: [24]u8 = @splat(0),

    fn input(d: *const Device) u64 {
        return d.mem_va;
    }
    fn data(d: *const Device) [*]u8 {
        return @ptrFromInt(d.mem_va + 3 * 4096);
    }
    fn dataDev(d: *const Device) u64 {
        return d.mem_dev + 3 * 4096;
    }
};

var base: u64 = 0;
var op: u64 = 0;
var rt: u64 = 0;
var db: u64 = 0;
var log_h: u64 = 0;
var dev_h: u64 = 0;
var irq_notif: u64 = 0;
/// The driver of the link the controller is behind (RP1's), 0 on a
/// PCI bus the firmware set up; and which of RP1's interrupt sources
/// the controller is.
var bus: u64 = 0;
var rp1_source: u64 = 0;
/// Which of the machine's controllers this is (the device's index: 0
/// for `usb`, 1 for `usb1`): both drivers are `[xhci]` in the log, so
/// the lines naming DMA memory say `xhci#0` or `xhci#1`.
var which: u8 = 0;
/// Whether the controller came up, and whether its interrupt is armed.
var up: bool = false;
var irq_on: bool = false;
var hz: u64 = 0;
var n_ports: u32 = 0;
/// Bytes in one context: 32, or 64 where the controller says so.
var ctx_size: u64 = 32;
var dcbaa: [*]volatile u64 = undefined;
var commands: Ring = .{};
var events_va: u64 = 0;
var events_dev: u64 = 0;
var events_at: u32 = 0;
var events_cycle: u32 = 1;
/// Which slot the device on each port has (0: none); ports count from 1.
var port_slot: [256]u8 = @splat(0);
var devices: [max_slots + 1]Device = @splat(.{});
/// The answers `pump` has read and no one has taken.
var command_done: ?Event = null;
var transfers: [8]Event = @splat(.{});
var n_transfers: usize = 0;
var ports_changed: bool = false;
/// Ports with something plugged in that has been looked at (read, or
/// tried and left alone): not looked at again until it is pulled out.
var port_tried: [256]bool = @splat(false);
/// For whoever asks (`usb-tally`): interrupts taken, port-change
/// events read, and the times a question found a port changed that no
/// interrupt had told of.
var n_interrupts: u32 = 0;
var n_port_events: u32 = 0;
var n_finds: u32 = 0;
var n_plugs: u32 = 0;
/// Reports read from started interfaces (a key, a mouse's movement).
var n_reports: u32 = 0;

/// A report from an interface, for its class's holder.
const Report = struct { id: u64 = 0, len: u8 = 0, bytes: [16]u8 = @splat(0) };

/// The holder of a class: the one program given the channel held to
/// it. Its `next` is kept open (by its token) until there is
/// something to say.
const Holder = struct {
    class: u8 = 0,
    /// Only interfaces of this protocol of the class (a keyboard's,
    /// a mouse's); `any_protocol` for all of the class.
    protocol: u16 = any_protocol,
    held: bool = false,
    parked: bool = false,
    token: u64 = 0,
    /// The interfaces of its class are not what it was last told.
    changed: bool = true,
    reports: [16]Report = @splat(.{}),
    head: u8 = 0,
    tail: u8 = 0,
};
const any_protocol = 0x100;

/// Whether an interface is one of a holder's.
fn holds(h: *const Holder, i: *const Iface) bool {
    return h.held and i.class == h.class and (h.protocol == any_protocol or h.protocol == i.protocol);
}

var holders: [4]Holder = @splat(.{});
/// A badge of 0 is the supervisor, 1 a channel that may only ask what
/// is plugged in, and from 2 a class's holder.
const badge_list = 1;
const badge_holder = 2;
/// Events of endpoints other than a control one, read and not yet
/// acted on.
var ep_events: [16]Event = @splat(.{});
var n_ep_events: usize = 0;
var chan: u64 = 0;

fn r32(at: u64) *volatile u32 {
    return @ptrFromInt(at);
}
fn r64(at: u64) *align(4) volatile u64 {
    return @ptrFromInt(at);
}
fn portsc(port: u32) *volatile u32 {
    return r32(op + o_ports + 16 * @as(u64, port - 1));
}

fn say(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var line: [240]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

fn warn(comptime fmt: []const u8, args: anytype) void {
    var line: [240]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

/// Write these bytes out to memory and drop them from the CPU's cache:
/// after writing what the controller will read, before reading what it
/// wrote. As in user/nvme.zig, for boards whose devices are not
/// cache-coherent.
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

fn deadline(ms: u64) u64 {
    return usys.cycles() +% ms * hz / 1000;
}
fn past(end: u64) bool {
    return @as(i64, @bitCast(end -% usys.cycles())) <= 0;
}

/// Wait until `reg & mask == want`.
fn waitFor(reg: *volatile u32, mask: u32, want: u32, ms: u64) bool {
    const end = deadline(ms);
    while (true) {
        if (reg.* & mask == want) return true;
        if (past(end)) return false;
        usys.sleepMs(1);
    }
}

// ------------------------------------------------------------ events

/// Read every event the controller has written and file each: a
/// command's answer, a transfer's, or a port that changed.
var pumped = false;

fn pump() void {
    var took = false;
    while (true) {
        const e: *volatile Trb = @ptrFromInt(events_va + @as(u64, events_at) * 16);
        flush(@intFromPtr(e), 16);
        const control = e.control;
        if (control & 1 != events_cycle) break;
        took = true;
        const ev: Event = .{
            .kind = @truncate(control >> 10 & 0x3f),
            .code = @truncate(e.status >> 24),
            .slot = @truncate(control >> 24),
            .endpoint = @truncate(control >> 16 & 0x1f),
            .param = e.param,
            .low = e.status & 0xff_ffff,
        };
        switch (ev.kind) {
            t_ev_command => command_done = ev,
            t_ev_transfer => if (ev.endpoint > 1) {
                if (n_ep_events < ep_events.len) {
                    ep_events[n_ep_events] = ev;
                    n_ep_events += 1;
                }
            } else if (n_transfers < transfers.len) {
                transfers[n_transfers] = ev;
                n_transfers += 1;
            },
            t_ev_port => {
                ports_changed = true;
                n_port_events += 1;
            },
            else => {},
        }
        events_at += 1;
        if (events_at == ring_len) {
            events_at = 0;
            events_cycle ^= 1;
        }
    }
    // Where this has read to; bit 3 says the interrupt was handled.
    if (took) {
        r64(rt + i_erdp).* = (events_dev + @as(u64, events_at) * 16) | (1 << 3);
        pumped = true;
    }
}

/// Run one command and wait for its answer. Null: none came, or the
/// controller said no (logged).
fn command(what: []const u8, param: u64, control: u32, ms: u64) ?Event {
    command_done = null;
    const where = commands.put(param, 0, control);
    r32(db).* = 0;
    const end = deadline(ms);
    while (true) {
        pump();
        if (command_done) |ev| {
            command_done = null;
            if (ev.param != where) continue;
            if (ev.code == cc_success) return ev;
            warn("xhci: {s}: the controller answered {d}", .{ what, ev.code });
            return null;
        }
        if (past(end)) {
            warn("xhci: {s}: the controller did not answer in {d} ms (status {x:0>8})", .{ what, ms, r32(op + o_usbsts).* });
            return null;
        }
        usys.sleepMs(1);
    }
}

fn takeTransfer(slot: u8) ?Event {
    for (transfers[0..n_transfers], 0..) |ev, i| {
        if (ev.slot != slot) continue;
        std.mem.copyForwards(Event, transfers[i .. n_transfers - 1], transfers[i + 1 .. n_transfers]);
        n_transfers -= 1;
        return ev;
    }
    return null;
}

/// One control transfer on a device's control endpoint: the request,
/// its data (into or out of the device's page), the status. How many
/// bytes of data moved; null if the device refused or did not answer,
/// with the endpoint put back in working order.
fn request(slot: u8, setup: usb.Setup, quiet: bool) ?usize {
    const d = &devices[slot];
    const len: u32 = setup.length;
    const in = setup.in();
    // Setup: the eight bytes ride in the entry itself (bit 6); bits
    // 16-17 say whether data follows and which way.
    const kind: u32 = if (len == 0) 0 else if (in) 3 else 2;
    _ = d.ep0.put(@bitCast(setup.bytes()), 8, (t_setup << 10) | (1 << 6) | (kind << 16));
    var data_at: u64 = 0;
    if (len != 0) {
        // Written back and dropped from the cache before the transfer,
        // whichever way it goes. Out: the controller reads memory, not
        // the cache. In: a line of the buffer still waiting to be
        // written back would be written over what the device sent by
        // the flush after it (which cleans as it drops).
        flush(@intFromPtr(d.data()), len);
        // Reported when it ends (bit 5) so a short answer's length is known.
        data_at = d.ep0.put(d.dataDev(), len, (t_data << 10) | (1 << 5) | (@as(u32, @intFromBool(in)) << 16));
    }
    // The status goes the other way from the data, towards the host
    // when there was none.
    const status_at = d.ep0.put(0, 0, (t_status << 10) | (1 << 5) | (@as(u32, @intFromBool(len == 0 or !in)) << 16));
    r32(db + 4 * @as(u64, slot)).* = 1;

    var moved: usize = len;
    const end = deadline(2000);
    while (true) {
        pump();
        while (takeTransfer(slot)) |ev| {
            if (ev.code != cc_success and ev.code != cc_short) {
                if (!quiet) warn("xhci: port {d}: request {x:0>2} {x:0>2} was refused (the controller's code {d})", .{ d.port, setup.request_type, setup.request, ev.code });
                recover(slot);
                return null;
            }
            if (ev.param == data_at) moved = len - @min(len, ev.low);
            if (ev.param == status_at) {
                if (in and moved != 0) flush(@intFromPtr(d.data()), moved);
                return moved;
            }
        }
        if (past(end)) {
            if (!quiet) warn("xhci: port {d}: request {x:0>2} {x:0>2} was not answered", .{ d.port, setup.request_type, setup.request });
            recover(slot);
            return null;
        }
        usys.sleepMs(1);
    }
}

/// A control endpoint that stopped at a failed transfer: started
/// again, at the ring's next free entry.
fn recover(slot: u8) void {
    const d = &devices[slot];
    _ = command("Reset Endpoint", 0, (t_reset_endpoint << 10) | (1 << 16) | (@as(u32, slot) << 24), 1000);
    _ = command("Set TR Dequeue Pointer", (d.ep0.dev + @as(u64, d.ep0.at) * 16) | d.ep0.cycle, (t_set_dequeue << 10) | (1 << 16) | (@as(u32, slot) << 24), 1000);
    n_transfers = 0;
}

// ---------------------------------------------------------- bring-up

/// The firmware may be driving the controller (a PC's, for its own
/// keyboard): ask for it, and stop it interrupting the firmware.
fn takeFromFirmware() void {
    var at: u64 = (r32(base + c_hccparams1).* >> 16) * 4;
    var guard: u32 = 0;
    while (at != 0 and guard < 64) : (guard += 1) {
        const cap = r32(base + at).*;
        if (cap & 0xff == 1) {
            if (cap & (1 << 16) != 0) {
                r32(base + at).* = cap | (1 << 24);
                if (!waitFor(r32(base + at), 1 << 16, 0, 1000)) warn("xhci: the firmware did not give the controller up; taken anyway", .{});
            }
            const ctl = r32(base + at + 4);
            ctl.* = (ctl.* & 0x000e_1fee) | 0xe000_0000;
            return;
        }
        const next = (cap >> 8) & 0xff;
        if (next == 0) return;
        at += next * 4;
    }
}

fn bringUp() bool {
    const caplength = r32(base + c_caplength).* & 0xff;
    const version = r32(base + c_caplength).* >> 16;
    const p1 = r32(base + c_hcsparams1).*;
    const p2 = r32(base + c_hcsparams2).*;
    const cc = r32(base + c_hccparams1).*;
    op = base + caplength;
    rt = base + (r32(base + c_rtsoff).* & ~@as(u32, 0x1f));
    db = base + (r32(base + c_dboff).* & ~@as(u32, 3));
    n_ports = p1 >> 24;
    ctx_size = if (cc & (1 << 2) != 0) 64 else 32;
    const scratch: u32 = ((p2 >> 21 & 0x1f) << 5) | (p2 >> 27);
    if (r32(op + o_pagesize).* & 1 == 0) return failed("the controller does not use 4096-byte pages");
    if (scratch > 256) return failed("the controller wants more scratch memory than this driver gives");

    takeFromFirmware();

    // Stopped, reset, and waited for.
    r32(op + o_usbcmd).* = r32(op + o_usbcmd).* & ~cmd_run;
    if (!waitFor(r32(op + o_usbsts), sts_halted, sts_halted, 1000)) return failed("the controller did not stop");
    r32(op + o_usbcmd).* = cmd_reset;
    if (!waitFor(r32(op + o_usbcmd), cmd_reset, 0, 2000)) return failed("the controller did not finish its reset");
    if (!waitFor(r32(op + o_usbsts), sts_not_ready, 0, 2000)) return failed("the controller did not become ready");

    // The table of device contexts, the command ring, the event ring,
    // and a page for the event ring's one-row table and the list of
    // scratch pages.
    const sys = usys.dmaAlloc(4);
    if (sys.err != .ok) return failed("no DMA memory");
    const va = sys.data[0];
    const dev = sys.data[1];
    if (cc & 1 == 0 and (dev + 4 * 4096) >> 32 != 0) return failed("the controller takes 32-bit addresses and this driver's memory is above them");
    @memset(@as([*]u8, @ptrFromInt(va))[0 .. 4 * 4096], 0);
    dcbaa = @ptrFromInt(va);
    commands.init(va + 4096, dev + 4096);
    events_va = va + 2 * 4096;
    events_dev = dev + 2 * 4096;
    const table: [*]volatile u64 = @ptrFromInt(va + 3 * 4096);
    comptime std.debug.assert(usb.xhci.scratch_list_at == 256 * 8);
    table[0] = events_dev;
    table[1] = ring_len;
    if (scratch != 0) {
        // Memory the controller keeps for itself; its list is what
        // the context table's first row points at.
        const s = usys.dmaAlloc(scratch);
        if (s.err != .ok) return failed("no DMA memory for the controller's scratch pages");
        @memset(@as([*]u8, @ptrFromInt(s.data[0]))[0 .. @as(usize, scratch) * 4096], 0);
        flush(s.data[0], @as(u64, scratch) * 4096);
        for (0..scratch) |i| table[256 + i] = s.data[1] + i * 4096;
        dcbaa[0] = dev + 3 * 4096 + usb.xhci.scratch_list_at;
        say("xhci#{d}: DMA {x}+{d}: the controller's {d} scratch pages", .{ which, s.data[1], @as(u64, scratch) * 4096, scratch });
    }
    flush(va, 4 * 4096);

    const slots = @min(p1 & 0xff, max_slots);
    // Every structure the controller reads is inside its page (lib/usb's
    // `xhci`, host-tested with both context sizes); and the memory, as
    // the controller is to address it, said once for a refusal to be
    // matched against (the IOMMU's report names the physical address:
    // RP1's addresses here are that plus 0x10_0000_0000).
    if (!usb.xhci.layoutFits(ctx_size, slots, scratch)) return failed("the controller's structures do not fit this driver's pages");
    say("xhci#{d}: DMA {x}+16384: device-context table {x} ({d} bytes, {d} slots), command ring {x}, event ring {x} ({d} entries), its table {x} ({d} bytes), scratch list {x} ({d} bytes)", .{
        which,                    dev,                                dev,      usb.xhci.dcbaaBytes(slots), slots,
        dev + 4096,               dev + 2 * 4096,                     ring_len, dev + 3 * 4096,             usb.xhci.erstBytes(1),
        dev + 3 * 4096 + 256 * 8, usb.xhci.scratchListBytes(scratch),
    });
    r32(op + o_config).* = slots;
    r64(op + o_dcbaap).* = dev;
    r64(op + o_crcr).* = commands.dev | 1;
    r32(rt + i_erstsz).* = 1;
    r64(rt + i_erdp).* = events_dev;
    r64(rt + i_erstba).* = dev + 3 * 4096;
    r32(rt + i_imod).* = 4000; // an interrupt a millisecond at most
    r32(rt + i_iman).* = 3; // enabled, and any old one let go
    r32(op + o_usbcmd).* = cmd_run | cmd_interrupts;
    if (!waitFor(r32(op + o_usbsts), sts_halted, 0, 1000)) return failed("the controller did not start");

    say("xhci: version {x}, {d} ports, {d} device slots of {d}, {d}-byte contexts, {d} scratch pages", .{ version, n_ports, slots, p1 & 0xff, ctx_size, scratch });
    return true;
}

fn failed(what: []const u8) bool {
    warn("xhci: {s} (command {x:0>8}, status {x:0>8})", .{ what, r32(op + o_usbcmd).*, r32(op + o_usbsts).* });
    return false;
}

// ------------------------------------------------------------- ports

/// Look at every port: let go of what it says changed, attach what is
/// newly there, forget what has gone.
fn scanPorts() void {
    ports_changed = false;
    var port: u32 = 1;
    while (port <= n_ports) : (port += 1) {
        const sc = portsc(port).*;
        if (sc & p_changes != 0) portsc(port).* = p_power | (sc & p_changes);
        const there = sc & p_connected != 0;
        // A device that is there and was there may still not be the
        // same one: the port says its connection changed (one pulled
        // out and one put in between two looks), or it is no longer
        // enabled under a device this started. The old one is
        // forgotten and the one there now is started.
        const replaced = there and port_tried[port] and
            (sc & p_connect_changed != 0 or (port_slot[port] != 0 and sc & p_enabled == 0));
        if (replaced) {
            if (port_slot[port] != 0) detach(port);
            port_tried[port] = false;
        }
        if (there and !port_tried[port]) {
            port_tried[port] = true;
            attach(port);
        } else if (!there) {
            port_tried[port] = false;
            if (port_slot[port] != 0) detach(port);
        }
    }
}

/// Before a question is answered: has a port changed that no
/// interrupt told of? Then it is read now, and counted, so a machine
/// whose interrupt does not arrive still answers truly and says so.
fn catchUp() void {
    if (!up) return;
    pump();
    var differs = ports_changed;
    var port: u32 = 1;
    while (port <= n_ports) : (port += 1) {
        const sc = portsc(port).*;
        if ((sc & p_connected != 0) != port_tried[port]) differs = true;
        if (sc & p_connect_changed != 0) differs = true;
        if (port_slot[port] != 0 and sc & p_enabled == 0) differs = true;
    }
    if (!differs) return;
    n_finds += 1;
    scanPorts();
}

fn ctx(at: u64, index: u64) [*]volatile u32 {
    return @ptrFromInt(at + index * ctx_size);
}

fn attach(port: u32) void {
    // A USB 2 port waits to be reset before it is enabled; a USB 3
    // port trains by itself and is enabled already.
    if (portsc(port).* & p_enabled == 0) {
        usys.sleepMs(100); // the plug settling
        portsc(port).* = p_power | p_reset;
        if (!waitFor(portsc(port), p_reset_changed, p_reset_changed, 1000)) {
            warn("xhci: port {d}: something is plugged in and the port's reset did not finish", .{port});
            return;
        }
        portsc(port).* = p_power | p_reset_changed;
        usys.sleepMs(10); // what a device is given after a reset
    }
    const sc = portsc(port).*;
    if (sc & p_enabled == 0) {
        warn("xhci: port {d}: something is plugged in and the port did not come up (its status {x:0>8})", .{ port, sc });
        return;
    }
    const speed: usb.Speed = std.enums.fromInt(usb.Speed, sc >> 10 & 0xf) orelse .unknown;

    const got = command("Enable Slot", 0, t_enable_slot << 10, 1000) orelse return;
    const slot = got.slot;
    if (slot == 0 or slot > max_slots) {
        warn("xhci: port {d}: the controller gave a device slot this driver has no room for ({d})", .{ port, slot });
        return;
    }
    const d = &devices[slot];
    if (d.mem_va == 0) {
        const m = usys.dmaAlloc(4);
        if (m.err != .ok) {
            warn("xhci: port {d}: no DMA memory for a device", .{port});
            _ = command("Disable Slot", 0, (t_disable_slot << 10) | (@as(u32, slot) << 24), 1000);
            return;
        }
        d.mem_va = m.data[0];
        d.mem_dev = m.data[1];
        say("xhci#{d}: DMA {x}+16384 for slot {d}: input context {x} ({d} bytes), device context {x} ({d} bytes), control ring {x}, descriptor page {x}", .{
            which,            m.data[1],                             slot,                 m.data[1],            usb.xhci.inputContextBytes(ctx_size),
            m.data[1] + 4096, usb.xhci.deviceContextBytes(ctx_size), m.data[1] + 2 * 4096, m.data[1] + 3 * 4096,
        });
    }
    @memset(@as([*]u8, @ptrFromInt(d.mem_va))[0 .. 4 * 4096], 0);
    n_plugs += 1;
    d.* = .{ .mem_va = d.mem_va, .mem_dev = d.mem_dev, .ep_va = d.ep_va, .ep_dev = d.ep_dev, .port = @intCast(port), .speed = speed, .serial = n_plugs };
    d.ep0.init(d.mem_va + 2 * 4096, d.mem_dev + 2 * 4096);

    // What the controller is told of the device: the slot (context 1
    // of the input: its speed, that it has one endpoint context, the
    // port it is on) and the control endpoint (context 2).
    const input = d.input();
    ctx(input, 0)[1] = 0b11;
    const s = ctx(input, 1);
    s[0] = (@as(u32, @intFromEnum(speed)) << 20) | (1 << 27);
    s[1] = port << 16;
    writeEp0(d, speed.firstPacket());
    flush(d.mem_va, 4 * 4096);
    dcbaa[slot] = d.mem_dev + 4096;
    flush(@intFromPtr(&dcbaa[slot]), 8);

    port_slot[port] = slot;
    d.live = true;
    if (command("Address Device", d.mem_dev, (t_address_device << 10) | (@as(u32, slot) << 24), 2000) == null) return drop(port, "it took no address");
    usys.sleepMs(2);

    // A full-speed device's control packets may be larger than the 8
    // bytes assumed: its descriptor's first eight say, and the
    // controller is told before more is asked.
    if (speed == .full) {
        if (request(slot, usb.getDescriptor(usb.desc_device, 0, 0, 8), false) orelse 0 < 8) return drop(port, "it did not say what it is");
        const mps = usb.packet0(d.data()[0..8], speed) orelse return drop(port, "its descriptor is not one");
        if (mps != 8) {
            ctx(input, 0)[1] = 0b10;
            writeEp0(d, mps);
            flush(d.mem_va, 4096);
            if (command("Evaluate Context", d.mem_dev, (t_evaluate_context << 10) | (@as(u32, slot) << 24), 1000) == null) return drop(port, "the controller did not take its packet size");
        }
    }
    if (request(slot, usb.getDescriptor(usb.desc_device, 0, 0, usb.Device.size), false) orelse 0 < usb.Device.size) return drop(port, "it did not say what it is");
    const desc = usb.Device.parse(d.data()[0..usb.Device.size]) orelse return drop(port, "its descriptor is not one");
    d.desc = desc;

    // Its first configuration: the header for the length, then all.
    d.class = .{ desc.class, desc.subclass, desc.protocol };
    if (request(slot, usb.getDescriptor(usb.desc_configuration, 0, 0, 9), false)) |n| if (n >= 9) {
        if (usb.Configuration.parse(d.data()[0..9])) |head| {
            const total = @min(head.total, 4096);
            if (request(slot, usb.getDescriptor(usb.desc_configuration, 0, 0, total), false)) |m| {
                if (usb.Configuration.parse(d.data()[0..m])) |conf| {
                    d.interfaces = conf.interfaces;
                    d.config = conf.value;
                    var it = conf.items();
                    // Each interface (its first setting) and, of the
                    // endpoints listed after it, its first interrupt
                    // one towards the host.
                    var cur: ?*Iface = null;
                    while (it.next()) |item| switch (item) {
                        .interface => |i| {
                            cur = null;
                            if (i.alternate != 0 or d.n_ifaces == max_ifaces) continue;
                            if (desc.class == 0 and d.n_ifaces == 0) d.class = .{ i.class, i.subclass, i.protocol };
                            cur = &d.ifaces[d.n_ifaces];
                            cur.?.* = .{ .number = i.number, .class = i.class, .subclass = i.subclass, .protocol = i.protocol };
                            d.n_ifaces += 1;
                        },
                        .endpoint => |e| if (cur) |c| {
                            if (c.ep == 0 and e.transfer == .interrupt and e.in() and e.number() != 0 and e.max_packet != 0) {
                                c.ep = e.address;
                                c.max_packet = e.max_packet;
                                c.interval = e.interval;
                            }
                        },
                        else => {},
                    };
                }
            }
        }
    };

    // Its names, where it has them. A device may refuse a string.
    var maker_buf: [48]u8 = undefined;
    var product_buf: [64]u8 = undefined;
    const maker = name(slot, desc.i_maker, &maker_buf);
    const product = name(slot, desc.i_product, &product_buf);
    @memcpy(d.maker[0..@min(maker.len, 24)], maker[0..@min(maker.len, 24)]);
    @memcpy(d.product[0..@min(product.len, 24)], product[0..@min(product.len, 24)]);
    say("xhci: port {d}: {x:0>4}:{x:0>4} \"{s}\" by \"{s}\", {s}; class {x:0>2}/{x:0>2}/{x:0>2}: {s}", .{
        port, desc.vendor, desc.product, product, maker, speed.text(), d.class[0], d.class[1], d.class[2], usb.className(d.class[0]),
    });
    for (&holders) |*h| h.changed = true;
}

// ------------------------------------------------- a class's holder

fn ifaceId(slot: usize, d: *const Device, i: *const Iface) u64 {
    return @as(u64, d.serial) << 16 | @as(u64, slot) << 8 | i.number;
}

const Found = struct { slot: u8, d: *Device, i: *Iface, n: usize };

/// The interface an id names, if it is still there and the holder's.
fn byId(id: u64, h: *const Holder) ?Found {
    const slot: usize = @intCast(id >> 8 & 0xff);
    if (slot == 0 or slot > max_slots) return null;
    const d = &devices[slot];
    if (!d.live or d.desc == null or d.serial != id >> 16) return null;
    for (d.ifaces[0..d.n_ifaces], 0..) |*i, n| {
        if (i.number == id & 0xff and holds(h, i)) return .{ .slot = @intCast(slot), .d = d, .i = i, .n = n };
    }
    return null;
}

/// The `index`-th of a holder's interfaces on any device.
fn nthIface(h: *const Holder, index: u64) ?Found {
    var seen: u64 = 0;
    for (devices[1..], 1..) |*d, slot| {
        if (!d.live or d.desc == null) continue;
        for (d.ifaces[0..d.n_ifaces], 0..) |*i, n| {
            if (!holds(h, i)) continue;
            if (seen == index) return .{ .slot = @intCast(slot), .d = d, .i = i, .n = n };
            seen += 1;
        }
    }
    return null;
}

/// How often the controller is to ask an interrupt endpoint: its
/// field is a power of two of 125 microseconds. A low- or full-speed
/// device gives milliseconds; a faster one gives the power, plus one.
fn intervalField(speed: usb.Speed, interval: u8) u32 {
    return switch (speed) {
        .low, .full => blk: {
            const ms: u32 = @max(interval, 1);
            break :blk @min(@max(@as(u32, 31 - @clz(ms)) + 3, 3), 10);
        },
        else => @min(@as(u32, @max(interval, 1)) - 1, 15),
    };
}

/// Ask the endpoint once more: one entry, reported when it ends
/// (bit 5) or ends short (bit 2). The buffer is flushed first (the
/// lesson of the Pi's first descriptor).
fn askAgain(f: Found) void {
    const buf = f.d.ep_va[f.n] + 4096;
    flush(buf, f.i.max_packet);
    _ = f.i.ring.put(f.d.ep_dev[f.n] + 4096, f.i.max_packet, (t_normal << 10) | (1 << 5) | (1 << 2));
    r32(db + 4 * @as(u64, f.slot)).* = f.i.dci();
}

/// Put a device in its configuration, once: its interfaces answer
/// nothing of their class before that.
fn configure(f: Found) bool {
    if (f.d.configured) return true;
    if (request(f.slot, usb.setConfiguration(f.d.config), false) == null) return false;
    f.d.configured = true;
    return true;
}

/// Start an interface: its device configured, its endpoint made known
/// to the controller, and the first report asked for.
fn openIface(f: Found) bool {
    const d = f.d;
    const i = f.i;
    if (i.open) return true;
    if (i.ep == 0 or i.max_packet > 4096) return false;
    if (!configure(f)) return false;
    if (d.ep_va[f.n] == 0) {
        const m = usys.dmaAlloc(2);
        if (m.err != .ok) {
            warn("xhci: port {d}: no DMA memory for an endpoint", .{d.port});
            return false;
        }
        d.ep_va[f.n] = m.data[0];
        d.ep_dev[f.n] = m.data[1];
        say("xhci#{d}: DMA {x}+8192 for slot {d} endpoint {x:0>2}: ring {x}, report buffer {x} ({d} bytes)", .{
            which, m.data[1], f.slot, i.ep, m.data[1], m.data[1] + 4096, i.max_packet,
        });
    }
    @memset(@as([*]u8, @ptrFromInt(d.ep_va[f.n]))[0 .. 2 * 4096], 0);
    flush(d.ep_va[f.n], 2 * 4096);
    i.ring.init(d.ep_va[f.n], d.ep_dev[f.n]);

    // The controller is told of the endpoint: the slot again (its
    // count of contexts now reaches this one) and the endpoint's own.
    var top: u8 = 1;
    for (d.ifaces[0..d.n_ifaces]) |*o| {
        if (o.open or o == i) top = @max(top, o.dci());
    }
    const input = d.input();
    const dci = i.dci();
    ctx(input, 0)[0] = 0;
    ctx(input, 0)[1] = 1 | (@as(u32, 1) << @intCast(dci));
    const s = ctx(input, 1);
    s[0] = (@as(u32, @intFromEnum(d.speed)) << 20) | (@as(u32, top) << 27);
    s[1] = @as(u32, d.port) << 16;
    const e = ctx(input, @as(u64, dci) + 1);
    e[0] = intervalField(d.speed, i.interval) << 16;
    // Three tries at a failed packet; an interrupt endpoint towards
    // the host (7); its packet size.
    e[1] = (3 << 1) | (7 << 3) | (@as(u32, i.max_packet) << 16);
    const ring = i.ring.dev | 1;
    e[2] = @truncate(ring);
    e[3] = @truncate(ring >> 32);
    e[4] = @as(u32, i.max_packet) | (@as(u32, i.max_packet) << 16);
    flush(d.mem_va, 4096);
    if (command("Configure Endpoint", d.mem_dev, (t_configure_endpoint << 10) | (@as(u32, f.slot) << 24), 1000) == null) return false;
    i.open = true;
    askAgain(f);
    return true;
}

/// Act on the events of started endpoints: each a report, handed to
/// its class's holder, and the endpoint asked again.
fn takeReports() void {
    while (n_ep_events != 0) {
        const ev = ep_events[0];
        std.mem.copyForwards(Event, ep_events[0 .. n_ep_events - 1], ep_events[1..n_ep_events]);
        n_ep_events -= 1;
        if (ev.slot == 0 or ev.slot > max_slots) continue;
        const d = &devices[ev.slot];
        if (!d.live) continue;
        for (d.ifaces[0..d.n_ifaces], 0..) |*i, n| {
            if (!i.open or i.dci() != ev.endpoint) continue;
            const f: Found = .{ .slot = ev.slot, .d = d, .i = i, .n = n };
            if (ev.code != cc_success and ev.code != cc_short) {
                warn("xhci: port {d}: an endpoint stopped (the controller's code {d}); its interface is not asked again", .{ d.port, ev.code });
                i.open = false;
                break;
            }
            n_reports +%= 1;
            const len: usize = i.max_packet - @min(@as(u32, i.max_packet), ev.low);
            const buf = d.ep_va[n] + 4096;
            flush(buf, i.max_packet);
            for (&holders) |*h| {
                if (!holds(h, i)) continue;
                const next = (h.tail + 1) % @as(u8, h.reports.len);
                if (next == h.head) break; // full: this one is lost
                var r: Report = .{ .id = ifaceId(ev.slot, d, i), .len = @intCast(@min(len, 16)) };
                @memcpy(r.bytes[0..r.len], @as([*]const u8, @ptrFromInt(buf))[0..r.len]);
                h.reports[h.tail] = r;
                h.tail = next;
            }
            askAgain(f);
            break;
        }
    }
}

/// Answer every holder whose `next` is open and now has an answer.
fn deliver() void {
    takeReports();
    for (&holders) |*h| {
        if (!h.held or !h.parked) continue;
        if (h.changed) {
            h.changed = false;
            h.parked = false;
            _ = usys.replyTypedTo(shared.UsbResp, chan, .changed, 0, h.token);
        } else if (h.head != h.tail) {
            const r = h.reports[h.head];
            h.head = (h.head + 1) % @as(u8, h.reports.len);
            h.parked = false;
            _ = usys.replyTypedTo(shared.UsbResp, chan, .{ .report = .{
                .from = r.id | @as(u64, r.len) << 48,
                .a = std.mem.readInt(u64, r.bytes[0..8], .little),
                .b = std.mem.readInt(u64, r.bytes[8..16], .little),
            } }, 0, h.token);
        }
    }
}

/// What a class's holder asked, but `next`.
fn holderAnswer(h: *Holder, req: shared.UsbReq) shared.UsbResp {
    switch (req) {
        .iface => |q| {
            const f = nthIface(h, q.index) orelse return .none;
            return .{ .iface = .{
                .id = ifaceId(f.slot, f.d, f.i),
                .kind = @as(u64, f.i.subclass) << 8 | f.i.protocol,
                .endpoint = if (f.i.ep == 0) 0 else f.i.max_packet,
            } };
        },
        .open => |q| {
            const f = byId(q.id, h) orelse return .none;
            return if (openIface(f)) .ok else .none;
        },
        .control => |q| {
            const f = byId(q.id, h) orelse return .none;
            const b: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, q.setup));
            const setup: usb.Setup = .{
                .request_type = b[0],
                .request = b[1],
                .value = std.mem.readInt(u16, b[2..4], .little),
                .index = std.mem.readInt(u16, b[4..6], .little),
                .length = std.mem.readInt(u16, b[6..8], .little),
            };
            // The class's own request, to this interface, with at most
            // eight bytes of data towards the device (SET_REPORT's
            // lights).
            if (setup.request_type != 0x21 or setup.index != f.i.number or setup.length > 8) return .none;
            if (!configure(f)) return .none;
            if (setup.length != 0) {
                const bytes: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, q.data));
                @memcpy(devices[f.slot].data()[0..setup.length], bytes[0..setup.length]);
            }
            return if (request(f.slot, setup, true) != null) .ok else .none;
        },
        else => return .none,
    }
}

fn writeEp0(d: *Device, max_packet: u16) void {
    const e = ctx(d.input(), 2);
    // Three tries at a failed packet; a control endpoint; its packet size.
    e[1] = (3 << 1) | (4 << 3) | (@as(u32, max_packet) << 16);
    const ring = d.ep0.dev | 1;
    e[2] = @truncate(ring);
    e[3] = @truncate(ring >> 32);
    e[4] = 8;
}

fn name(slot: u8, index: u8, out: []u8) []const u8 {
    if (index == 0) return out[0..0];
    const n = request(slot, usb.getDescriptor(usb.desc_string, index, 0x0409, 255), true) orelse return out[0..0];
    return usb.string(devices[slot].data()[0..n], out);
}

fn drop(port: u32, why: []const u8) void {
    warn("xhci: port {d}: a device is plugged in and {s}; left alone", .{ port, why });
    forget(port);
}

fn detach(port: u32) void {
    say("xhci: port {d}: unplugged", .{port});
    forget(port);
}

fn forget(port: u32) void {
    const slot = port_slot[port];
    if (slot == 0) return;
    port_slot[port] = 0;
    devices[slot].live = false;
    for (&holders) |*h| h.changed = true;
    _ = command("Disable Slot", 0, (t_disable_slot << 10) | (@as(u32, slot) << 24), 1000);
    dcbaa[slot] = 0;
    flush(@intFromPtr(&dcbaa[slot]), 8);
    n_transfers = 0;
}

/// Leave the controller able to interrupt again. Its line stays up
/// while its pending bit is set, and that bit is set by every event,
/// those read by polling in the middle of a command or a transfer
/// too; where the line is heard as a pulse (RP1), a line left up is
/// never heard again. So after anything that may have read events:
/// let go of the bit, read what is there, act on it, and go round
/// until a pass that let go of the bit read nothing after. An event
/// after that raises the line from low.
fn service() void {
    if (!up) return;
    while (true) {
        pumped = false;
        r32(op + o_usbsts).* = sts_event;
        r32(rt + i_iman).* = 3;
        pump();
        // The controller's "being handled" mark is let go of whether
        // or not this pass read anything: an event read by polling
        // just before the controller set the mark leaves it set with
        // nothing to read, and while it is set no event raises the
        // pending bit, so no interrupt comes until something else
        // reads the ring.
        r64(rt + i_erdp).* = (events_dev + @as(u64, events_at) * 16) | (1 << 3);
        // Again while a port changed during the scan itself (reading
        // a device takes a while, and its events are read on the way).
        while (ports_changed) scanPorts();
        deliver();
        if (!pumped) break;
    }
}

fn count(class: u8) u32 {
    var n: u32 = 0;
    for (devices[1..]) |d| {
        if (d.live and d.desc != null and d.class[0] == class) n += 1;
    }
    return n;
}

/// Let the next interrupt come: RP1's side first where there is one,
/// then the kernel's.
fn rearm() void {
    if (!irq_on) return;
    // RP1's side needs no word: the controller's source pulses, and
    // is armed so that every pulse is sent.
    _ = usys.irqAck(dev_h, 0);
}

/// The drill (profile `usb`): a keyboard is there at the start; the
/// host then plugs a second device in and pulls it out again, which
/// only the interrupt tells this of.
fn drill() noreturn {
    if (!up or !irq_on) usys.exit(171);
    if (count(3) != 1) {
        warn("usb-test: FAIL: {d} keyboards or mice found at the start, 1 expected", .{count(3)});
        usys.exit(1);
    }
    _ = usys.log(log_h, "usb: ready");
    for ([_]u32{ 2, 1 }) |want| {
        while (count(3) != want) {
            _ = usys.notifyWait(irq_notif);
            rearm();
            service();
        }
        _ = usys.log(log_h, if (want == 2) "usb: a second device was plugged in and read" else "usb: it was pulled out and forgotten");
    }
    _ = usys.log(log_h, "usb-test: PASS");
    usys.exit(0);
}

fn busAsk(what: shared.BusReq) bool {
    return switch (usys.callTyped(shared.BusReq, shared.BusResp, bus, what, 0)) {
        .ok => |r| r == .up,
        .err => false,
    };
}

// Synopsys's own registers around the xHCI ones (Linux's dwc3:
// drivers/usb/dwc3/core.h), from the start of the device's memory.
const g_sbuscfg1 = 0xc104;
const g_txthrcfg = 0xc108;
const g_ctl = 0xc110;
const g_uctl1 = 0xc11c;
const g_snpsid = 0xc120;
const g_usb2phycfg = 0xc200;
const g_usb3pipectl = 0xc2c0;

/// RP1's controller as the boot left it, said, stopped and reset
/// before anything else is touched; true when it is quiet. The Pi's
/// bootloader drives these controllers itself (it can boot from USB)
/// and leaves both running, their rings in the bootloader's memory
/// (read on a Pi 5, 2026-12-11: command 0000000d, rings at 3ba0d200
/// and 3bb0d200). RP1's IOMMU refuses what a running one reads there
/// once RP1 is a bus master: one such refusal was logged ("refused DMA
/// from RP1 ... near address 3ba35080"), in the first controller's
/// memory, most likely read in the 9 ms between this driver asking for
/// mastering and stopping its controller (the kernel polls the IOMMU
/// once a second, so the line came later; the second controller ran
/// 280 ms with mastering on). So the controller is halted and reset
/// first, reported quiet (`BusReq.quiet`), and mastering asked for
/// only after, which the link's driver gives when both controllers
/// have reported. The line
/// names where the boot's rings were, so a refusal can be matched to
/// them; and all this before the wrapper's transceivers are woken or
/// put to sleep (which can post port changes into those rings). Only
/// when the wrapper says the core is a host: in device mode the xHCI
/// registers are not there to read.
fn haltAsFound() bool {
    const host = (r32(base + g_ctl).* >> 12) & 3 == 1;
    if (!host) return true;
    const caplength = r32(base + c_caplength).* & 0xff;
    const opr = base + caplength;
    const rtr = base + (r32(base + c_rtsoff).* & ~@as(u32, 0x1f));
    const cmd = r32(opr + o_usbcmd).*;
    const sts = r32(opr + o_usbsts).*;
    say("xhci: as the boot left it: command {x:0>8}, status {x:0>8}, device contexts at {x}, event ring table at {x}, dequeue {x}", .{
        cmd, sts, r64(opr + o_dcbaap).*, r64(rtr + i_erstba).*, r64(rtr + i_erdp).*,
    });
    if (cmd & cmd_run != 0) {
        // Interrupts off, then stopped: the xHCI halts within 16 ms of
        // the run bit clearing.
        r32(opr + o_usbcmd).* = cmd & ~(cmd_run | cmd_interrupts);
        if (!waitFor(r32(opr + o_usbsts), sts_halted, sts_halted, 100)) {
            warn("xhci: the controller the boot left running did not stop (status {x:0>8})", .{r32(opr + o_usbsts).*});
            return false;
        }
        say("xhci: the controller the boot left running is stopped", .{});
    }
    // And reset, so that it holds none of the boot's addresses either.
    r32(opr + o_usbcmd).* = cmd_reset;
    if (!waitFor(r32(opr + o_usbcmd), cmd_reset, 0, 2000)) {
        warn("xhci: the controller did not finish the reset after the boot's (command {x:0>8})", .{r32(opr + o_usbcmd).*});
        return false;
    }
    say("xhci: reset: device contexts at {x}, event ring table at {x}", .{ r64(opr + o_dcbaap).*, r64(rtr + i_erstba).* });
    return true;
}

/// RP1's controller, before it is treated as any xHCI: set to be a
/// host, with what the board's devicetree asks of Linux's driver for
/// it (the `snps,` properties of the two `usb@` nodes, written here
/// as constants: a driver is handed a device, not the tree).
fn wrapperSetup() bool {
    const id = r32(base + g_snpsid).*;
    say("xhci: Synopsys's controller {x:0>8}; as found: control {x:0>8}, USB 2 PHY {x:0>8}, USB 3 PHY {x:0>8}, user control {x:0>8}", .{
        id, r32(base + g_ctl).*, r32(base + g_usb2phycfg).*, r32(base + g_usb3pipectl).*, r32(base + g_uctl1).*,
    });
    if (id >> 16 != 0x5533 and id >> 16 != 0x3331 and id >> 16 != 0x3332) {
        warn("xhci: the controller behind the link is not Synopsys's (it says {x:0>8}); not started", .{id});
        return false;
    }
    // The transceivers awake while the controller is set up.
    r32(base + g_usb2phycfg).* = r32(base + g_usb2phycfg).* & ~@as(u32, 1 << 6);
    r32(base + g_usb2phycfg + 4).* = r32(base + g_usb2phycfg + 4).* & ~@as(u32, 1 << 6);
    // `snps,dis_rxdet_inp3_quirk`: no receiver detection in the P3 state.
    r32(base + g_usb3pipectl).* = (r32(base + g_usb3pipectl).* & ~@as(u32, 1 << 17)) | (1 << 28);
    // A host (bits 12-13: 1).
    r32(base + g_ctl).* = (r32(base + g_ctl).* & ~@as(u32, 3 << 12)) | (1 << 12);
    // `snps,enhanced-nak-fs-quirk`, `snps,parkmode-disable-ss-quirk`
    // and `-fsls-quirk`.
    r32(base + g_uctl1).* = r32(base + g_uctl1).* | (1 << 19) | (1 << 17) | (1 << 15);
    // `snps,axi-pipe-limit = 8` (the field holds one less).
    r32(base + g_sbuscfg1).* = (r32(base + g_sbuscfg1).* & ~@as(u32, 0xf << 8)) | (7 << 8);
    // `snps,tx-thr-num-pkt = 2`, `snps,tx-max-burst = 8`.
    r32(base + g_txthrcfg).* = (r32(base + g_txthrcfg).* & ~@as(u32, (0xf << 24) | (0xff << 16))) | (1 << 29) | (2 << 24) | (8 << 16);
    // Set up, the transceivers may sleep again, as Linux lets them
    // "soon after initialization": its note is that some of what a
    // transceiver does happens only in its lower power states, and
    // with these left awake a USB 3 drive came up on its USB 2 wires
    // (the USB 3 port never left looking for a receiver). Both USB 2
    // ports' registers, and the one USB 3 port's.
    r32(base + g_usb3pipectl).* = r32(base + g_usb3pipectl).* | (1 << 17);
    r32(base + g_usb2phycfg).* = r32(base + g_usb2phycfg).* | (1 << 6);
    r32(base + g_usb2phycfg + 4).* = r32(base + g_usb2phycfg + 4).* | (1 << 6);
    return true;
}

/// Everything from the device being handed over to its ports read.
/// Behind RP1's link, only the first half: the controller halted,
/// reset and reported quiet. The rest (`finish`) asks for bus
/// mastering, which RP1's link driver gives only when both of RP1's
/// controllers have reported (`shared.busgate`); the second
/// controller's driver is started by init only once this one has
/// answered its first caller, so the rest waits for that.
fn start(setup: *const boot.Setup) void {
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) return warn("xhci: the controller's registers could not be mapped", .{});
    base = m.data[0];
    hz = usys.cycleHz();

    bus = setup.cap(.bus);
    if (bus == 0) return finish();
    if (!busAsk(.ready)) return warn("xhci: the link the controller is behind is not up; not started", .{});
    rp1_source = usys.deviceInfo(dev_h).data[3];
    // The sockets' power switch and its over-current line: handed
    // to the controller (the pins' alternate function 2, "vbus1").
    for (0..2) |i| {
        const pin = setup.capAt(.pin, i);
        if (pin == 0) continue;
        switch (usys.callTyped(shared.PinReq, shared.PinResp, pin, .{ .function = .{ .alt = 2 } }, 0)) {
            .ok => |r| if (r != .ok) warn("xhci: a power pin was refused its function", .{}),
            .err => warn("xhci: the pin driver did not answer", .{}),
        }
    }
    if (haltAsFound()) {
        _ = busAsk(.quiet);
        say("xhci: halted and reset; reported quiet to the link's driver", .{});
    }
    // The first answer, or a moment at most if no one asks (a restart
    // with nobody holding the old channel): then the rest.
    const n = usys.notifyCreate();
    if (n.err != .ok or usys.notifyBind(n.data[0]) != .ok) return finish();
    irq_notif = n.data[0];
    finish_due = true;
    if (usys.timerArm(irq_notif, usys.msToTicks(finish_within_ms), finish_bit) != .ok) {
        finish_due = false;
        finish();
    }
}

/// The start-up's second half is owed (`start`).
var finish_due = false;
const finish_within_ms = 500;
/// The notification's bit for that deadline; the controller's
/// interrupt is bit 0.
const finish_bit: u64 = 1 << 1;

/// The rest of the start-up, when it is owed.
fn finishIfDue() void {
    if (!finish_due) return;
    finish_due = false;
    _ = usys.timerArm(irq_notif, 0, 0);
    finish();
}

fn finish() void {
    if (bus != 0) {
        if (!busAsk(.master)) return warn("xhci: the link the controller is behind may not do DMA; not started", .{});
        if (!wrapperSetup()) return;
    }

    if (!bringUp()) return;
    up = true;

    if (irq_notif == 0) {
        const n = usys.notifyCreate();
        if (n.err == .ok and usys.notifyBind(n.data[0]) == .ok) irq_notif = n.data[0];
    }
    if (irq_notif != 0) {
        irq_on = (bus == 0 or busAsk(.{ .interrupt = .{ .line = rp1_source, .edge = 1 } })) and
            usys.irqBind(dev_h, irq_notif, 0) == .ok;
    }
    if (!irq_on) warn("xhci: no interrupt (the link's driver or the kernel refused it): what is plugged in now is read, what is plugged in later is not seen", .{});

    scanPorts();
    service();
    rearm();
    var n_devices: u32 = 0;
    for (devices[1..]) |d| n_devices += @intFromBool(d.live and d.desc != null);
    say("xhci: up: {d} ports, {d} devices plugged in", .{ n_ports, n_devices });
}

fn nth(index: u64) ?*const Device {
    var i: u64 = 0;
    for (devices[1..]) |*d| {
        if (!d.live or d.desc == null) continue;
        if (i == index) return d;
        i += 1;
    }
    return null;
}

fn answer(req: shared.UsbReq) shared.UsbResp {
    switch (req) {
        .port => |q| {
            if (!up or q.port == 0 or q.port > n_ports) return .none;
            const port: u32 = @intCast(q.port);
            return .{ .port = .{ .status = portsc(port).*, .slot = port_slot[port], .tried = @intFromBool(port_tried[port]) } };
        },
        .tally => {
            if (!up) return .none;
            return .{ .tally = .{
                .woken = @as(u64, n_interrupts) | @as(u64, n_finds) << 32,
                .state = @as(u64, r32(op + o_usbsts).*) | @as(u64, r32(op + o_usbcmd).*) << 32,
                .events = blk: {
                    var held: u64 = 0;
                    for (&holders) |*h| held += @intFromBool(h.held);
                    break :blk @as(u64, n_port_events) | @as(u64, @intFromBool(irq_on)) << 32 | @as(u64, n_reports & 0x7f_ffff) << 33 | held << 56;
                },
            } };
        },
        .wrapper => {
            if (!up or bus == 0) return .none;
            return .{ .wrapper = .{
                .a = @as(u64, r32(base + g_ctl).*) | @as(u64, r32(base + g_usb2phycfg).*) << 32,
                .b = @as(u64, r32(base + g_usb3pipectl).*) | @as(u64, r32(base + g_uctl1).*) << 32,
                .id = r32(base + g_snpsid).*,
            } };
        },
        .count => {
            catchUp();
            var n: u64 = 0;
            while (nth(n) != null) n += 1;
            return .{ .count = .{ .n = n, .ports = n_ports, .up = @intFromBool(up) } };
        },
        .device => |q| {
            const d = nth(q.index) orelse return .none;
            const desc = d.desc.?;
            return .{ .device = .{
                .where = @as(u64, d.port) | @as(u64, @intFromEnum(d.speed)) << 8,
                .ids = @as(u64, desc.vendor) << 16 | desc.product,
                .class = blk: {
                    var started: u64 = 0;
                    for (d.ifaces[0..d.n_ifaces]) |*i| started += @intFromBool(i.open);
                    break :blk @as(u64, d.class[0]) << 16 | @as(u64, d.class[1]) << 8 | d.class[2] | @as(u64, d.n_ifaces) << 24 | started << 32;
                },
            } };
        },
        .name => |q| {
            const d = nth(q.index) orelse return .none;
            const text = std.mem.sliceTo(if (q.which == 0) &d.product else &d.maker, 0);
            const w = shared.strToWords(text);
            return .{ .name = .{ .a = w[0], .b = w[1], .c = w[2] } };
        },
        // The supervisor's and a holder's: not asked this way.
        else => return .none,
    }
}

export fn umain(log: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    dev_h = setup.device(.xhci);
    if (dev_h == 0) {
        dev_h = setup.deviceAt(.xhci, 1);
        which = 1;
    }
    if (dev_h != 0) start(&setup);
    if (arg & 0xff == 1) drill();

    chan = chan_h;
    while (true) : ({
        finishIfDue();
        service();
    }) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .interrupted) {
            _ = usys.notifyWait(irq_notif);
            n_interrupts += 1;
            // The kernel's side first, so a pulse during the reading
            // below is not one that falls while no one listens.
            rearm();
            continue;
        }
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) {
            // A class's holder is gone: the class may be held again.
            // Its interfaces stay as they are; the next holder's
            // first `next` says to look.
            if (r.badge >= badge_holder and r.badge - badge_holder < holders.len) holders[r.badge - badge_holder] = .{};
            continue;
        }
        if (r.err != .ok) continue;
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        // Every reply names its caller: a holder's `next` may be open.
        const req = shared.decodeMsg(shared.UsbReq, r.data) orelse {
            _ = usys.replyTypedTo(shared.UsbResp, chan_h, .none, 0, r.token);
            continue;
        };
        if (r.badge >= badge_holder) {
            const at = r.badge - badge_holder;
            if (at >= holders.len or !holders[at].held) {
                _ = usys.replyTypedTo(shared.UsbResp, chan_h, .none, 0, r.token);
                continue;
            }
            const h = &holders[at];
            if (req == .next) {
                // One open `next` a holder; a second answers the first.
                if (h.parked) _ = usys.replyTypedTo(shared.UsbResp, chan_h, .none, 0, h.token);
                h.parked = true;
                h.token = r.token;
            } else {
                _ = usys.replyTypedTo(shared.UsbResp, chan_h, holderAnswer(h, req), 0, r.token);
            }
            deliver();
            continue;
        }
        if (req == .derive) {
            // The supervisor only: a channel that may only ask what
            // is plugged in (class 0), or one held to a class no one
            // else holds.
            const class = req.derive.class & 0xff;
            const protocol: u16 = if (req.derive.class & (1 << 16) != 0) @intCast(req.derive.class >> 8 & 0xff) else any_protocol;
            var badge: u64 = 0;
            if (r.badge == 0 and class == 0) badge = badge_list;
            if (r.badge == 0 and class != 0) {
                var free: ?usize = null;
                var taken = false;
                for (&holders, 0..) |*h, i| {
                    // No interface may have two holders.
                    if (h.held and h.class == class and (h.protocol == protocol or h.protocol == any_protocol or protocol == any_protocol)) taken = true;
                    if (!h.held and free == null) free = i;
                }
                if (!taken) if (free) |i| {
                    badge = badge_holder + i;
                };
            }
            const minted = if (badge != 0) usys.chanMint(chan_h, badge) else usys.IpcResult{ .err = .bad_arg, .data = @splat(0), .cap = 0 };
            if (minted.err != .ok) {
                _ = usys.replyTypedTo(shared.UsbResp, chan_h, .none, 0, r.token);
                continue;
            }
            if (badge >= badge_holder) holders[badge - badge_holder] = .{ .class = @intCast(class), .protocol = protocol, .held = true };
            _ = usys.replyTypedTo(shared.UsbResp, chan_h, .ok, minted.data[1], r.token);
            _ = usys.capDrop(minted.data[1]);
            continue;
        }
        _ = usys.replyTypedTo(shared.UsbResp, chan_h, answer(req), 0, r.token);
        deliver();
    }
}
