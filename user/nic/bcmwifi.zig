//! The Raspberry Pi 5's Wi-Fi card as the network stack's card: a
//! Broadcom/Cypress FullMAC chip (CYW43455) on the SoC's second SD
//! controller. The chip's firmware does the radio's work; this arm
//! brings the chip up, and from then on a `Station` (lib/wifista.zig)
//! joins networks and passes Ethernet frames both ways.
//!
//! The layers, each of which names nothing below the next:
//!   lib/wifista.zig   scanning, joining, the WPA2 handshake, keys
//!   lib/bcm43.zig     the chip: its firmware, messages and frames
//!   lib/sdio.zig      the SDIO protocol
//!   ../sdiohost.zig   the SD host controller
//!
//! What it holds: the controller (the service's `sdio` device), seven
//! of the SoC's pins (the chip's power, then clock, command and four
//! data lines), and the boot archive, where the chip's firmware is
//! when the build had it (tools/fetch-wifi-firmware.sh).
//!
//! Unlike the other arms, a card that does not come up does not end
//! the service: the board's Ethernet is the service's too, and the
//! machine is updated over it. The interface is then there and dead,
//! and the log says at which step.
//!
//! The chip's interrupt wakes the service: the chip asks on the bus
//! (the SDIO card interrupt), its controller raises its line for that
//! alone, and the service looks at the chip then. The service's clock
//! still looks every 10 ms, and the tally in the log counts what only
//! the clock found, until that is known to be nothing. Without the
//! interrupt (the kernel has no line for the device, or it stormed)
//! the card is polled. Data moves through the controller's data
//! register a word at a time, which is what is left to do for speed.
//!
//! There is one such card, so its state is this file's, not the
//! value's: the chip's buffers are large and hold pointers to each
//! other.

const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const bcm43 = mosslib.bcm43;
const wifista = mosslib.wifista;
const wifinets = mosslib.wifinets;
const usys = @import("../usys.zig");
const sdiohost = @import("../sdiohost.zig");
const nic = @import("../nic.zig");

const Sta = wifista.Station(sdiohost.Host);
var host: sdiohost.Host = undefined;
var chip: Sta.Chip = undefined;
pub var sta: Sta = undefined;
var scratch: [8192]u8 = undefined;
var log_h: u64 = 0;
var host_open = false;
/// The controller's registers, mapped once.
var mapped: u64 = 0;

/// The networks this machine joins by itself (lib/wifinets.zig): read
/// from the system's settings by the service (net/conf.zig), which
/// are on the system volume, so there are none before it is opened.
pub var saved: wifinets.List = .{};
/// Someone said to leave: nothing is joined until they say to join.
pub var held = false;
/// When next to look for a saved network; 0: now.
pub var look_at_ms: u64 = 0;
var looking = false;
/// The network last joined was one the list chose.
var chose = false;
const look_every_ms = 20_000;
/// How long one look at the card may go on while frames keep coming.
const linger_ms = 3;
const storm_per_second = 5000;

/// A network is about to be joined because someone named it.
pub fn byHand() void {
    held = false;
    chose = false;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&line, "wifi: " ++ fmt, args) catch return);
}
fn warn(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, "wifi: " ++ fmt, args) catch return);
}

fn pin(chan: u64, req: shared.PinReq) bool {
    return switch (usys.callTyped(shared.PinReq, shared.PinResp, chan, req, 0)) {
        .ok => |r| r == .ok,
        .err => false,
    };
}

fn random(out: *[32]u8) bool {
    return usys.getrandom(out) == .ok;
}

/// The clock the controller divides, in MHz (the devicetree's, and
/// what the controller itself says on this board).
const base_mhz = 200;

pub const Wifi = struct {
    mac: [6]u8 = @splat(0),
    counters: nic.Counters = .{},
    /// The chip is running and a station is on it.
    up: bool = false,
    last_poll: u64 = 0,
    dev_h: u64 = 0,
    notif: u64 = 0,
    /// The chip's interrupt wakes the service; the clock still looks
    /// every 10 ms, and `by_clock` counts what only it found.
    irq: bool = false,
    irqs: u64 = 0,
    /// An interrupt came and the card has not been looked at since.
    due: bool = false,
    by_clock: u64 = 0,
    irq_second_ms: u64 = 0,
    idle_this_second: u32 = 0,
    moved_at_irq: u64 = 0,
    said: wifista.State = .idle,
    said_why: wifista.Why = .none,
    polls: u64 = 0,
    polls_empty: u64 = 0,
    polls_cut: u64 = 0,
    tallied_ms: u64 = 0,
    tallied_wrong: u64 = 0,
    tallied_moved: u64 = 0,

    pub fn open(dev_h: u64, notif: u64, aux: nic.Aux) Wifi {
        log_h = aux.log;
        var w: Wifi = .{ .dev_h = dev_h, .notif = notif };
        // The bus at DDR50 first, which the board's devicetree says
        // it does (`sd-uhs-ddr50`) and Linux runs it at: twice what
        // high speed carries. If the card does not come up that way it
        // is said, the card's power is cut (a card told to change its
        // signalling answers nothing else until then), and it is
        // brought up at high speed, as it ran before.
        w.bring(dev_h, aux, true) catch |first| {
            const missing = first == Missing.NoPins or first == Missing.NoController or first == Missing.NoFirmware;
            if (!missing) {
                warn("the card did not come up with its bus at DDR50: {s} at {s}; SD command {d}, controller error bits {x:0>4}. Its power is cut and it is brought up at high speed", .{
                    @errorName(first), @tagName(chip.stage), chip.card.failed_cmd, host.last_error,
                });
                if (host_open) host.close();
                host_open = false;
            }
            const again: anyerror!void = if (missing) first else w.bring(dev_h, aux, false);
            again catch |e| {
                switch (e) {
                    Missing.NoPins => warn("the card did not come up: its power pin or one of its six lines was not handed over, or would not be set", .{}),
                    Missing.NoController => warn("the card did not come up: its SD controller did not map or did not reset", .{}),
                    Missing.NoFirmware => warn("the card did not come up: this build holds no firmware for it (tools/fetch-wifi-firmware.sh, then build again)", .{}),
                    else => warn("the card did not come up: {s} at {s}; last read {x:0>8}, firmware status {d}; controller error bits {x:0>4}", .{
                        @errorName(e), @tagName(chip.stage), chip.seen, chip.fw_status, host.last_error,
                    }),
                }
                if (host_open) host.close();
                return w;
            };
        };
        return w;
    }

    const Missing = error{ NoPins, NoController, NoFirmware };

    fn bring(w: *Wifi, dev_h: u64, aux: nic.Aux, ddr50: bool) (bcm43.Error || Missing)!void {
        // The lines: the clock not pulled, command and data pulled up.
        const power = aux.wifi_pins[0];
        if (power == 0) return Missing.NoPins;
        for (aux.wifi_pins[1..], 1..) |line, i| {
            if (line == 0 or !pin(line, .{ .function = .{ .alt = 1 } }) or !pin(line, .{ .pull = .{ .mode = if (i == 1) 0 else 2 } })) return Missing.NoPins;
        }
        // Power: off long enough to be off, then on and the time the
        // devicetree gives it to start.
        if (!pin(power, .{ .drive = .{ .high = 0 } })) return Missing.NoPins;
        usys.sleepMs(10);
        if (!pin(power, .{ .drive = .{ .high = 1 } })) return Missing.NoPins;
        usys.sleepMs(150);

        if (mapped == 0) {
            const m = usys.mmioMap(dev_h);
            if (m.err != .ok) return Missing.NoController;
            mapped = m.data[0];
        }
        host = sdiohost.Host.open(mapped, true, base_mhz) orelse return Missing.NoController;
        host.try_ddr50 = ddr50;
        host_open = true;
        try chip.attach(&host);

        const fw = shared.marcFind(aux.archive, "firmware/cypress/43455.bin") orelse return Missing.NoFirmware;
        const settings = shared.marcFind(aux.archive, "firmware/cypress/43455.txt") orelse return Missing.NoFirmware;
        try chip.download(fw, settings, &scratch);
        try chip.start();
        var none: Nobody = .{};
        if (shared.marcFind(aux.archive, "firmware/cypress/43455.clm")) |blob| try chip.loadClm(blob, &none);
        try chip.setInt(bcm43.c_up, 1, &none);
        sta = try Sta.start(&chip, random);
        w.mac = sta.mac;
        w.up = true;
        w.irq = w.interruptOn();
        say("chip {x} revision {d} up, address {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}; {s}; not joined to anything (`wifi-join NAME`)", .{
            chip.id, chip.rev, w.mac[0], w.mac[1], w.mac[2], w.mac[3], w.mac[4], w.mac[5], if (w.irq) "interrupts" else "polled",
        });
        const card = &chip.card;
        if (card.ddr50) {
            say("bus: DDR50, data on both edges of 50 MHz ({s}; the card's UHS register {x:0>2})", .{ if (card.low_voltage) "the card changed to 1.8 V signalling" else "the card did not offer to change its signalling, as one already at 1.8 V does not", card.uhs_caps });
        } else {
            say("bus: {s}{s} (the card's UHS register {x:0>2})", .{ if (card.high_speed) "high speed, 50 MHz" else "25 MHz", if (ddr50) "; DDR50 was asked for and the card does not offer it" else "", card.uhs_caps });
        }
    }

    /// The chip's interrupt: it asks on the bus (the card interrupt,
    /// enabled in the card's common registers for the card and both
    /// of the chip's functions), the controller raises its line for
    /// that and nothing else, and the kernel turns the line into the
    /// service's notification. False, and why in the log, when the
    /// card is to be polled.
    fn interruptOn(w: *Wifi) bool {
        if (usys.irqBind(w.dev_h, w.notif, 0) != .ok) {
            warn("the kernel did not bind the interrupt (no line with this device); polled", .{});
            return false;
        }
        chip.card.writeByte(0, mosslib.sdio.cccr_int_enable, 0x07) catch {
            warn("the card would not have its interrupt enabled; polled", .{});
            return false;
        };
        host.cardInterrupt(true);
        return true;
    }

    /// Before there is a station: nothing to hand anything to.
    const Nobody = struct {
        pub fn event(_: *Nobody, _: []const u8) void {}
        pub fn data(_: *Nobody, _: []const u8) void {}
    };

    pub fn setMac(_: *Wifi, _: [6]u8) bool {
        return false;
    }

    pub fn link(w: *const Wifi) bool {
        return w.up and sta.linkUp();
    }

    pub fn send(w: *Wifi, frame: []const u8) bool {
        if (!w.up or !sta.send(frame)) return false;
        w.counters.tx_frames += 1;
        return true;
    }

    pub fn poll(w: *Wifi, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) void) void {
        if (!w.up) return;
        // The service polls its cards on every request it answers; a
        // look at this one is a command on a bus, so no more often
        // than every millisecond.
        const now = usys.cycles();
        if (w.irq) {
            // Looked at when it asked, when the last look left frames
            // behind, and by the clock in case it did not ask.
            if (!w.due and !chip.more and now -% w.last_poll < usys.cycleHz() / 100) return;
        } else if (now -% w.last_poll < usys.cycleHz() / 1000) return;
        const asked = w.due or chip.more or !w.irq;
        w.due = false;
        w.last_poll = now;
        const Up = struct {
            w: *Wifi,
            ctx: @TypeOf(ctx),
            fn frame(u: *@This(), f: []const u8) void {
                u.w.counters.rx_frames += 1;
                onFrame(u.ctx, f);
            }
        };
        var up: Up = .{ .w = w, .ctx = ctx };
        const now_ms = usys.nowMs();
        // While frames keep coming, keep taking them: the card raises
        // no interrupt here, so a burst that outruns one look would
        // wait for the clock (10 ms) or the next request. Until two
        // looks in a row find nothing, or `linger_ms` is up so that
        // the service's clients are not kept waiting.
        const began = usys.cycles();
        const budget = usys.cycleHz() / 1000 * linger_ms;
        var empty: u32 = 0;
        var any = false;
        while (true) {
            w.polls += 1;
            const got = sta.poll(now_ms, &up, Up.frame);
            if (got != 0) {
                if (!any and !asked) w.by_clock += 1;
                any = true;
                empty = 0;
            } else {
                w.polls_empty += 1;
                empty += 1;
            }
            if (!any or empty == 2 or sta.state != .joined) break;
            if (usys.cycles() -% began > budget) {
                w.polls_cut += 1;
                break;
            }
        }
        w.last_poll = usys.cycles();
        w.tell();
        w.tally(now_ms);
        w.auto(now_ms);
        w.tell();
    }

    /// Join a saved network when joined to none. The station asks
    /// again for a network that went quiet, and that is all there is
    /// to do with one network; with a list, another of them may be the
    /// one in range, so the looking is done here instead: a scan, and
    /// the loudest saved network it found.
    fn auto(_: *Wifi, now_ms: u64) void {
        if (held or saved.n == 0 or sta.state != .idle) return;
        if (sta.want) {
            // A network named by hand and not in the list is the
            // station's to ask for again.
            if (saved.find(sta.network()) == null) return;
            sta.giveUp();
            look_at_ms = 0;
        } else if (chose and sta.why == .refused) {
            // The key in the list is no longer the network's: not
            // tried again until the list is read again.
            if (saved.find(sta.network())) |s| {
                if (!s.refused) warn("the saved key for \"{s}\" was not taken; that network is passed over until it is joined by hand again (`wifi-join`)", .{printable(s.name()).slice()});
                s.refused = true;
            }
        }
        chose = false;
        if (looking) {
            if (sta.scanning) return;
            looking = false;
            const s = saved.pick(sta.nets[0..sta.n_nets]) orelse return;
            chose = true;
            sta.join(s.name(), s.key, now_ms);
            return;
        }
        if (now_ms < look_at_ms) return;
        look_at_ms = now_ms + look_every_ms;
        sta.scan(now_ms) catch return;
        looking = true;
    }

    /// Say in the log what the card has moved and what went wrong on
    /// the way, when something has and not more often than every five
    /// seconds: the numbers that tell a slow link from a lossy one.
    fn tally(w: *Wifi, now_ms: u64) void {
        if (now_ms -% w.tallied_ms < 5000) return;
        const wrong: u64 = @as(u64, sta.bus_errors) + chip.bad_frames + chip.glom_lost + chip.rx_gaps + sta.dropped + sta.no_room;
        const moved = chip.frames_in + chip.frames_out;
        if (wrong == w.tallied_wrong and (moved -% w.tallied_moved < 2000)) return;
        w.tallied_ms = now_ms;
        w.tallied_wrong = wrong;
        w.tallied_moved = moved;
        say("{d} frames in ({d} of them several as one), {d} out; {d} looks, {d} found nothing, {d} cut short; {d} interrupts, {d} times only the clock found frames", .{ chip.frames_in, chip.glommed, chip.frames_out, w.polls, w.polls_empty, w.polls_cut, w.irqs, w.by_clock });
        if (wrong != 0) warn("so far: {d} bus errors (last {s}; SD command {d}, controller error bits {x:0>4}), {d} bad headers, {d} superframes given up, {d} out of sequence, {d} frames dropped while a command was answered, {d} not sent for want of room", .{
            sta.bus_errors, if (sta.last_error) |e| @errorName(e) else "none", chip.card.failed_cmd, host.last_error, chip.bad_frames, chip.glom_lost, chip.rx_gaps, sta.dropped, sta.no_room,
        });
    }

    /// The card as it is being driven, and its counts, as lines of
    /// text: for whoever asks (`wifi-tally`), whatever the log's level.
    pub fn tallyText(w: *const Wifi, out: []u8) []const u8 {
        if (!w.up) return std.fmt.bufPrint(out, "the card did not come up", .{}) catch "";
        const card = &chip.card;
        return std.fmt.bufPrint(out,
            \\bus:        {s}{s}; the card's UHS register {x:0>2}
            \\woken by:   {s} ({d} interrupts; {d} times only the clock found frames)
            \\frames:     {d} in ({d} of them several as one), {d} out
            \\looks:      {d}, {d} found nothing, {d} cut short
            \\lost:       {d} bus errors (last {s}; SD command {d}, controller error bits {x:0>4}), {d} bad headers, {d} superframes given up, {d} out of sequence, {d} dropped while a command was answered, {d} not sent for want of room
            \\joins:      {d} begun; the firmware said no to {d} asks (the last: status {d}, reason {d})
        , .{
            if (card.ddr50) "DDR50, both edges of 50 MHz" else if (card.high_speed) "high speed, 50 MHz" else "25 MHz",
            if (card.low_voltage) ", 1.8 V signalling changed to" else "",
            card.uhs_caps,
            if (w.irq) "the chip's interrupt" else "the clock, every 10 ms (polled)",
            w.irqs,
            w.by_clock,
            chip.frames_in,
            chip.glommed,
            chip.frames_out,
            w.polls,
            w.polls_empty,
            w.polls_cut,
            sta.bus_errors,
            if (sta.last_error) |e| @errorName(e) else "none",
            chip.card.failed_cmd,
            host.last_error,
            chip.bad_frames,
            chip.glom_lost,
            chip.rx_gaps,
            sta.dropped,
            sta.no_room,
            sta.joins,
            sta.join_noes,
            sta.last_no_status,
            sta.last_no_reason,
        }) catch "";
    }

    /// Say in the log what changed.
    fn tell(w: *Wifi) void {
        if (sta.state == w.said and sta.why == w.said_why) return;
        const was = w.said;
        w.said = sta.state;
        w.said_why = sta.why;
        const name = printable(sta.network());
        switch (sta.state) {
            .joining => if (was != .joining) say("joining \"{s}\"", .{name.slice()}),
            .handshake => say("\"{s}\" answered on channel {d}; proving the passphrase", .{ name.slice(), sta.channel }),
            .joined => say("joined \"{s}\" on channel {d} ({x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}){s}", .{
                name.slice(),                                                                      sta.channel, sta.bssid[0], sta.bssid[1], sta.bssid[2], sta.bssid[3], sta.bssid[4], sta.bssid[5],
                if (sta.pmk == null) "; an open network: nothing sent over it is private" else "",
            }),
            .idle => switch (sta.why) {
                .none, .left => say("left \"{s}\"", .{name.slice()}),
                .not_found => warn("no network called \"{s}\" answered; looking again in a while", .{name.slice()}),
                .refused => warn("\"{s}\" did not take the passphrase (the handshake's last refusal: {s})", .{ name.slice(), if (sta.last_wpa) |e| @errorName(e) else "none, it stopped answering" }),
                .lost => warn("\"{s}\" is gone; joining again in a while", .{name.slice()}),
                .unsupported => warn("\"{s}\" is not protected the way that was asked for (WPA2 with a passphrase, or open with none)", .{name.slice()}),
                .tampered => warn("\"{s}\": what the network announced and what its handshake said differ; not joined", .{name.slice()}),
                .chip => warn("the chip failed: {s} at {s}; firmware status {d}; SD command {d}, controller error bits {x:0>4}", .{
                    if (sta.last_error) |e| @errorName(e) else "?", @tagName(chip.stage), chip.fw_status, chip.card.failed_cmd, host.last_error,
                }),
            },
        }
    }

    /// The service woke for an interrupt, this card's or another's.
    /// The controller holds what it heard until it is told to let go
    /// (sdiohost.zig, `cardInterrupt`), which is done here; the chip
    /// is looked at next, by the stack's pass; and `rearm` has the
    /// controller listen again and the kernel deliver again.
    pub fn ack(w: *Wifi) void {
        if (!w.irq) return;
        if (!host.cardAsking()) return;
        host.cardHeard();
        w.due = true;
        w.irqs += 1;
        // An interrupt that keeps coming and brings nothing would
        // take the service's whole time; as for the Ethernet's.
        const now = usys.nowMs();
        if (now -% w.irq_second_ms >= 1000) {
            w.irq_second_ms = now;
            w.idle_this_second = 0;
        }
        const moved = chip.frames_in + chip.frames_out;
        if (moved == w.moved_at_irq) w.idle_this_second += 1;
        w.moved_at_irq = moved;
        if (w.idle_this_second > storm_per_second) {
            host.cardInterrupt(false);
            w.irq = false;
            warn("{d} interrupts in a second that brought nothing: turned off; polled from here", .{w.idle_this_second});
        }
    }
    pub fn quietAgain(_: *Wifi) void {}
    pub fn rearm(w: *Wifi) void {
        if (!w.irq) return;
        host.cardListen();
        _ = usys.irqAck(w.dev_h, 0);
        // Frames the last look left behind are not something the chip
        // asks about again: the service wakes itself for them (bit 1
        // is the cards' interrupt bit of its notification).
        if (chip.more) _ = usys.notifySignal(w.notif, 1);
    }
    pub fn waiting(_: *Wifi) bool {
        return false;
    }
};

const Name = struct {
    b: [32]u8 = undefined,
    n: usize = 0,
    pub fn slice(s: *const Name) []const u8 {
        return s.b[0..s.n];
    }
};

/// A network's name with what a log line cannot hold replaced.
pub fn printable(name: []const u8) Name {
    var out: Name = .{ .n = name.len };
    for (name, 0..) |ch, i| out.b[i] = if (ch >= 0x20 and ch < 0x7f) ch else '?';
    return out;
}
