//! Bring the Raspberry Pi 5's Wi-Fi chip up as far as it will go and
//! say, at every step, what was found: a program to run once by hand
//! (`start wifi-probe`) while the driver is being written, since
//! nothing but the board can say whether the reading of the chip is
//! right. It leaves nothing running: when it exits its pins are let
//! go and the chip is off again.
//!
//! What it is given (conf/units/wifi-probe.msh): the SoC's second SD
//! controller, seven of the SoC's pins (the chip's power, then its
//! clock, command and four data lines), and the boot archive, which
//! holds the chip's firmware when the build had it
//! (tools/fetch-wifi-firmware.sh).
//!
//! The steps, each logged:
//!   1. the six lines to the controller, pulled as the board wants;
//!   2. the chip powered (off 10 ms, on, 150 ms to start);
//!   3. the controller reset and clocking, as found and as set;
//!   4. the card's start-up and the chip's identity, cores and memory;
//!   5. the firmware and settings written, the processor released;
//!   6. the firmware's version and the card's address read from it,
//!      the regulatory table loaded, the interface brought up;
//!   7. a scan: every network in range, with what it would take to
//!      join it.
//! A failure says which step, what was last read, and the last SD
//! command that went wrong.

const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const bcm43 = mosslib.bcm43;
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const sdiohost = @import("sdiohost.zig");

comptime {
    asm (usys.imageHeader("wifiprobe"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var log_h: u64 = 0;

fn say(comptime fmt: []const u8, args: anytype) void {
    var line: [220]u8 = undefined;
    // Said whatever the level: this program exists to be read.
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, "wifi-probe: " ++ fmt, args) catch return);
}

fn pin(chan: u64, req: shared.PinReq) bool {
    return switch (usys.callTyped(shared.PinReq, shared.PinResp, chan, req, 0)) {
        .ok => |r| r == .ok,
        .err => false,
    };
}

const Sink = struct {
    events: u32 = 0,
    frames: u32 = 0,
    networks: u32 = 0,
    scan_done: bool = false,
    seen: [32][6]u8 = undefined,

    /// A scan's results, one network an event; each is said once.
    pub fn event(s: *Sink, frame: []const u8) void {
        s.events += 1;
        const ev = bcm43.parseEvent(frame) orelse return;
        if (ev.kind != bcm43.ev_escan_result) return;
        if (ev.status != bcm43.status_partial) {
            s.scan_done = true;
            return;
        }
        const b = bcm43.parseScanResult(ev.data) orelse return;
        for (s.seen[0..@min(s.networks, s.seen.len)]) |known| {
            if (std.mem.eql(u8, &known, &b.bssid)) return;
        }
        if (s.networks < s.seen.len) s.seen[s.networks] = b.bssid;
        s.networks += 1;
        // What it would take to join: its RSN element, or none.
        const kind: []const u8 = if (b.element(0x30)) |ie|
            (if (mosslib.wpa.Network.parse(ie)) |n| (if (n.usable()) "WPA2 passphrase" else "protected another way") else "protected, unreadable")
        else if (b.capability & (1 << 4) != 0) "protected the old way (WPA or WEP)" else "open";
        var name: [32]u8 = undefined;
        for (b.ssid, 0..) |ch, i| name[i] = if (ch >= 0x20 and ch < 0x7f) ch else '?';
        say("  \"{s}\" channel {d}, {d} dBm, {s} ({x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2})", .{
            name[0..b.ssid.len], b.channel, b.rssi, kind, b.bssid[0], b.bssid[1], b.bssid[2], b.bssid[3], b.bssid[4], b.bssid[5],
        });
    }
    pub fn data(s: *Sink, _: []const u8) void {
        s.frames += 1;
    }
};

const Chip = bcm43.Chip(sdiohost.Host);
var chip: Chip = undefined;
var host: sdiohost.Host = undefined;
var scratch: [8192]u8 = undefined;

export fn umain(log: u64, chan_h: u64, arg: u64, blob_va: u64, blob_len: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    const dev_h = setup.device(.sdio);
    if (dev_h == 0) {
        say("not handed the SD controller the chip is on (this board has none, or its unit file is wrong)", .{});
        usys.exit(169);
    }

    // 1. The lines. Index 0 is the chip's power; 1 the clock (not
    // pulled), 2 the command line and 3 to 6 the data lines (pulled up).
    const power = setup.capAt(.pin, 0);
    if (power == 0) {
        say("not handed the chip's power pin", .{});
        usys.exit(170);
    }
    for (1..7) |i| {
        const line = setup.capAt(.pin, i);
        if (line == 0 or !pin(line, .{ .function = .{ .alt = 1 } }) or !pin(line, .{ .pull = .{ .mode = if (i == 1) 0 else 2 } })) {
            say("line {d} of six to the controller could not be connected", .{i});
            usys.exit(171);
        }
    }
    say("step 1: six lines connected to the controller", .{});

    // 2. Power: off long enough to be off, then on and time to start
    // (the devicetree's 150 ms).
    if (!pin(power, .{ .drive = .{ .high = 0 } })) usys.exit(172);
    usys.sleepMs(10);
    if (!pin(power, .{ .drive = .{ .high = 1 } })) usys.exit(172);
    usys.sleepMs(150);
    say("step 2: chip powered", .{});

    // 3. The controller. The unit's arg is the clock it divides, in MHz.
    const m = usys.mmioMap(dev_h);
    if (m.err != .ok) usys.exit(161);
    host = sdiohost.Host.open(m.data[0], true, arg & 0xffff) orelse {
        say("step 3 FAILED: the controller did not reset, or says no clock (capabilities {x:0>8})", .{@as(*volatile u32, @ptrFromInt(m.data[0] + 0x40)).*});
        usys.exit(173);
    };
    say("step 3: controller reset; as found: capabilities {x:0>8}, present {x:0>8}, Broadcom control {x:0>8}; dividing {d} MHz", .{
        host.found_caps, host.found_present, host.found_ctrl, host.base_clock / 1_000_000,
    });

    // 4. The card and the chip.
    chip.attach(&host) catch |e| {
        say("step 4 FAILED at {s}: {s}; last read {x:0>8}; SD command {d} argument {x:0>8}, controller error bits {x:0>4}, {d} commands issued", .{
            @tagName(chip.stage), @errorName(e), chip.seen, chip.card.failed_cmd, chip.card.failed_arg, host.last_error, host.commands,
        });
        usys.exit(174);
    };
    say("step 4: chip {x} revision {d} (identity word {x:0>8}); card: {d} functions, {s}, {s}", .{
        chip.id,                                           chip.rev, chip.id_word, chip.card.functions,
        if (chip.card.high_speed) "50 MHz" else "25 MHz", if (chip.card.multi_block) "blocks" else "bytes only",
    });
    say("step 4: cores: common {x:0>8} rev {d}, processor {x:0>8}/{x:0>8}, SDIO {x:0>8} rev {d}, radio {x:0>8}; memory {d} KB at {x}", .{
        chip.cc.base, chip.cc.rev, chip.arm.base, chip.arm.wrap, chip.sdiod.base, chip.sdiod.rev, chip.d11.base, chip.ram_size / 1024, chip.ram_base,
    });

    // 5. The firmware.
    const archive: []const u8 = if (blob_va != 0) @as([*]const u8, @ptrFromInt(blob_va))[0..blob_len] else &.{};
    const fw = shared.marcFind(archive, "firmware/cypress/43455.bin");
    const settings = shared.marcFind(archive, "firmware/cypress/43455.txt");
    const clm = shared.marcFind(archive, "firmware/cypress/43455.clm");
    if (fw == null or settings == null) {
        say("step 5 not run: this build holds no firmware for the chip (tools/fetch-wifi-firmware.sh, then build again)", .{});
        host.close();
        usys.exit(0);
    }
    const t0 = usys.nowMs();
    chip.download(fw.?, settings.?, &scratch) catch |e| return failed(5, e);
    say("step 5: {d} KB of firmware written in {d} ms, processor released", .{ fw.?.len / 1024, usys.nowMs() - t0 });
    chip.start() catch |e| return failed(5, e);
    say("step 5: firmware running; frame path open", .{});

    // 6. Talking to it.
    var sink: Sink = .{};
    var mac: [6]u8 = undefined;
    _ = chip.getVar("cur_etheraddr", &mac, &sink) catch |e| return failed(6, e);
    say("step 6: address {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}", .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] });
    if (clm) |blob| {
        chip.loadClm(blob, &sink) catch |e| return failed(6, e);
        say("step 6: regulatory table loaded ({d} bytes)", .{blob.len});
    }
    var ver: [200]u8 = undefined;
    const n = chip.getVar("ver", &ver, &sink) catch |e| return failed(6, e);
    const text = std.mem.sliceTo(ver[0..n], 0);
    say("step 6: firmware says: {s}", .{std.mem.trimEnd(u8, text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], " \r")});
    chip.setInt(bcm43.c_up, 1, &sink) catch |e| return failed(6, e);
    say("step 6: interface up", .{});

    // 7. What networks are in range.
    chip.setVar("event_msgs", &bcm43.eventMask(&.{bcm43.ev_escan_result}), &sink) catch |e| return failed(7, e);
    chip.setVar("escan", &bcm43.scanRequest(), &sink) catch |e| return failed(7, e);
    say("step 7: scanning", .{});
    const began = usys.nowMs();
    while (!sink.scan_done and usys.nowMs() - began < 15_000) {
        _ = chip.poll(&sink) catch |e| return failed(7, e);
        usys.sleepMs(5);
    }
    say("step 7: {d} networks in {d} ms{s}", .{ sink.networks, usys.nowMs() - began, if (sink.scan_done) "" else "; the scan did not say it was done" });
    say("done: {d} frames in ({d} of them sent several as one, {d} such lost), {d} out, {d} events, {d} out of sequence, {d} SD commands; powering the chip off", .{
        chip.frames_in, chip.glommed, chip.glom_lost, chip.frames_out, sink.events, chip.rx_gaps, host.commands,
    });
    badFrames();
    host.close();
    usys.exit(0);
}

fn badFrames() void {
    if (chip.bad_frames == 0) return;
    say("{d} frames refused for their header; the first began {x}", .{ chip.bad_frames, chip.bad_header });
}

fn failed(step: u32, e: anyerror) noreturn {
    say("step {d} FAILED at {s}: {s}; last read {x:0>8}, firmware status {d}; SD command {d} argument {x:0>8}, controller error bits {x:0>4}", .{
        step, @tagName(chip.stage), @errorName(e), chip.seen, chip.fw_status, chip.card.failed_cmd, chip.card.failed_arg, host.last_error,
    });
    badFrames();
    host.close();
    usys.exit(175);
}
