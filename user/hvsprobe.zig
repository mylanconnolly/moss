//! A look at the Raspberry Pi 5's display hardware as the firmware left
//! it, and nothing more: the compositor (HVS), the pixel valve behind
//! each channel it is running, the clocks the firmware keeps for them,
//! and the monitor's EDID if the firmware will say it. Everything read
//! goes to the log under `hvs:`. It writes to no register: the kernel
//! maps both devices read-only for it (`mmio_read_only`), so a store
//! would fault this program and never reach the hardware.
//!
//! Why: the next step for the Pi's screen is a driver that takes over
//! the pipeline the firmware is already running (DESIGN, "The Pi's
//! display hardware"), and what that pipeline is (which channel, which
//! pixel valve, the plane's format, size, address and row length, the
//! mode on the wire, the refresh) is known only by reading it. Nothing
//! here was run on a board when it was written.
//!
//! Started only by hand: its unit (hvsprobe.msh) is in no profile and
//! nothing gives it, so a boot never runs it. At the machine's shell,
//! `call (dial hvsprobe)?` starts it and asks for one look; the answer
//! is a short record and the detail is in the log. `call (dial
//! hvsprobe)? { force: true }` reads the HVS although the firmware says
//! its clock is off, a stage at a time with a pause between, and
//! `{ force: true, pixelvalve: true }` reads the pixel valves last too.
//! `mem: true` beside `force` logs the whole display list memory as it
//! is read (`hvs: mem` lines, runs of equal words as one line, at most
//! 96 lines), to show what free list memory holds on a normal boot.
//! `watch: SECONDS` beside `force` (at most 30) then samples the whole
//! list memory over and over for that long, as fast as it reads, and
//! logs every word that read differently between two samples (`hvs:
//! watch` lines, `hvs.watchLoop`): each such word read twice more at
//! once and classified (read wrong once, a transient read; changed and
//! stayed; still moving), the first lines a second in, then the first
//! changes whole, each word with its counts by kind, values and the
//! time between, the misread rate, and whether the changes come at the
//! frame rate), with the channels' `lptrs`, `dl` and status once a
//! second: who writes the list memory, and when, read-only. The list
//! memory of a look is read word by word until two reads agree. It
//! stays up after (exiting would read as a failure to init) and looks
//! again on every call.
//!
//! The order is the safe one. The HVS is read only when the firmware
//! says it is showing a picture through it; the clocks and the EDID
//! are questions to the firmware's driver (it holds the mailbox, this
//! does not); and a pixel valve is read only behind an HVS channel that
//! is running, last, after a pause in which the log keeper has written
//! everything before it. A register block whose clock is off can stop
//! the machine when read; if that happens the last `hvs:` line says
//! where.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const mosslib = @import("mosslib");
const hvs = mosslib.hvs;
const edid = mosslib.edid;

comptime {
    asm (usys.imageHeader("hvsprobe"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var glog: u64 = 0;
var fw: u64 = 0;
var hvs_dev: u64 = 0;
var pv_dev: [2]u64 = .{ 0, 0 };
var hvs_va: u64 = 0;
var hvs_len: u64 = 0;
var pv_va: [2]u64 = .{ 0, 0 };
/// The display list memory, copied out word by word for each look.
var mem: [8192]u32 = undefined;
/// The watch's samples, two at a time.
var wbufs: [2][hvs.max_mem_words]u32 = undefined;
var watch: hvs.Watch = undefined;

/// The HVS as `hvs.watchLoop` reads it: read-only, a yield between
/// samples, lines to the log.
const Bus = struct {
    pub fn rd(_: *Bus, off: u32) u32 {
        return rdHvs(hvs_va, off);
    }
    pub fn nowMs(_: *Bus) u64 {
        return usys.nowMs();
    }
    pub fn pause(_: *Bus) void {
        usys.yield();
    }
    /// Cut at the log line's length rather than lost.
    pub fn say(_: *Bus, comptime fmt: []const u8, args: anytype) void {
        var line: [usys.log_line_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        w.print(fmt, args) catch {};
        _ = usys.log(glog, w.buffered());
    }
};

fn sayf(comptime fmt: []const u8, args: anytype) void {
    say(fmt, args);
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, fmt, args) catch "hvs: (a line too long to log)");
}

/// Said whatever the level, and written to the disk by the log keeper
/// at once: what a reader needs if the machine stops on the next read.
fn warnf(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&line, fmt, args) catch "hvs: (a line too long to log)");
}

fn rd(va: u64, off: u64) u32 {
    const p: *const volatile u32 = @ptrFromInt(va + off);
    return p.*;
}

fn rdHvs(va: u64, off: u32) u32 {
    return rd(va, off);
}

// The firmware's clocks for the display (raspberrypi-firmware.h).
const clk_core = 4;
const clk_m2mc = 13; // the HDMI encoders'
const clk_pixel_bvb = 14; // the pixel valves'
const clk_disp = 16; // the HVS's

const Clock = struct { hz: u64 = 0, max_hz: u64 = 0, state: u64 = 0, answered: bool = false };

fn clock(id: u64) Clock {
    return switch (usys.callTyped(shared.FwReq, shared.FwResp, fw, .{ .clock = .{ .id = id } }, 0)) {
        .ok => |rep| switch (rep) {
            .clock => |c| .{ .hz = c.hz, .max_hz = c.max_hz, .state = c.state, .answered = true },
            else => .{},
        },
        .err => .{},
    };
}

const Summary = hvs.Summary;

/// Between the stages of a forced look: long enough for the log keeper
/// to have written every line before it, so that if the next read stops
/// the machine, the kept ring says which read it was.
fn stage(o: hvs.Options, comptime what: []const u8) void {
    if (!o.force) return;
    usys.sleepMs(3000);
    warnf("hvs: (forced) next: " ++ what ++ "; if the machine stops here, that read stopped it", .{});
}

fn look(o: hvs.Options) Summary {
    var s: Summary = .{};
    warnf("hvs: a look at the display hardware, read-only (the firmware's pipeline as it stands){s}", .{if (o.force) "; FORCED past the firmware's clock report" else ""});

    // The clocks first: questions to the firmware, no register read.
    const clocks = [_]struct { id: u64, name: []const u8 }{
        .{ .id = clk_disp, .name = "disp (HVS)" },
        .{ .id = clk_core, .name = "core" },
        .{ .id = clk_pixel_bvb, .name = "pixel-bvb (pixel valves)" },
        .{ .id = clk_m2mc, .name = "m2mc (HDMI)" },
    };
    var disp: Clock = .{};
    var pixel_hz: u64 = 0;
    for (clocks) |c| {
        const k = clock(c.id);
        if (c.id == clk_disp) disp = k;
        if (c.id == clk_pixel_bvb) pixel_hz = k.hz;
        if (!k.answered) {
            say("hvs: clock {d} {s}: the firmware did not answer", .{ c.id, c.name });
            continue;
        }
        say("hvs: clock {d} {s}: {d} Hz now, at most {d}; state {x} ({s})", .{ c.id, c.name, k.hz, k.max_hz, k.state, if (k.state & 2 != 0) "no such clock" else if (k.state & 1 != 0) "on" else "off" });
    }
    // The EDID the firmware read, if it says it on this board.
    s.edid = readEdid(&s);

    // The HVS's clock, as the firmware says it. Off (and a clock the
    // firmware has): the registers are not touched.
    // The firmware reports a clock as on only when an operating system
    // has asked for it (Linux's clk-raspberrypi notes that turning one
    // off does not even stop it), so "off" here does not mean the HVS is
    // stopped: on the Pi 5 (2026-12-11) it said disp off at 0 Hz while
    // the screen showed the firmware's picture through the HVS. Linux's
    // vc4 reads the HVS's version register before it enables either of
    // the two clocks the tree gives the HVS (core, 4, and disp, 16), and
    // enables both before configuring it; core was on at 500 MHz. Which
    // of the two gates register access is not documented. So the look
    // stops here unless asked to go on, and says how.
    if (disp.answered and disp.state & 3 == 0 and !o.force) {
        // Three lines: a log line holds usys.log_line_max (256) bytes,
        // and as one this was cut to "(a line too long to log)".
        warnf("hvs: the firmware says the HVS's clock (disp, 16) is off; its registers are not read. It reports only what an OS asked for, and core (4) is on, so the HVS is probably running", .{});
        warnf("hvs: to read it anyway: `call (dial hvsprobe)? {{ force: true }}` (and `{{ force: true, pixelvalve: true }}` for the pixel valves last)", .{});
        warnf("hvs: the risk: a read of an unclocked block can freeze the machine; then power it off and on. Nothing is written and nothing persists", .{});
        s.why = "the HVS clock is off (force: true reads it anyway)";
        return s;
    }
    if (hvs_va == 0) {
        s.why = "no HVS was given";
        return s;
    }

    if (o.force) warnf("hvs: (forced) reading ONE register first, the HVS's version; if the machine stops here, reading the HVS with disp off stops it (power off and on)", .{});
    if (o.force) usys.sleepMs(3000);
    const version = rd(hvs_va, hvs.r_version);
    const g = hvs.gen(version) orelse {
        warnf("hvs: version register {x:0>8}: not a stepping this knows (0x53 C, 0x54 D); nothing more is read", .{version});
        s.why = "unknown HVS version";
        return s;
    };
    s.stepping = if (g == .c) "c" else "d";
    say("hvs: version {x:0>8}: stepping {s}", .{ version, s.stepping });
    stage(o, "the global registers");
    var line: [usys.log_line_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    w.writeAll("hvs: regs") catch {};
    for (hvs.globals(g)) |r| {
        if (w.end > line.len - 32) {
            _ = usys.log(glog, w.buffered());
            w = .fixed(&line);
            w.writeAll("hvs: regs") catch {};
        }
        w.print(" {s}={x}", .{ r.name, rd(hvs_va, r.off) }) catch {};
    }
    _ = usys.log(glog, w.buffered());

    stage(o, "the display list memory and the channels");
    // The display list memory: its size in words, bounded by the block.
    const cxm = rd(hvs_va, hvs.r_cxm_size);
    const room: u32 = @intCast((hvs_len - hvs.dlist_start) / 4);
    const words: u32 = if (cxm == 0 or cxm > room) room else cxm;
    const nmem = @min(words, mem.len);
    // Each word read until three spaced reads in a row agree: a single
    // read of list memory can come back as the word the HVS is fetching
    // (the board's kept trial, 2026-12-11), and two back-to-back reads
    // can both (its adoption, 2026-12-12; DESIGN, "Misreads").
    var bus: Bus = .{};
    var late: u32 = 0;
    var unsettled: u32 = 0;
    for (0..nmem) |i| {
        const r = hvs.readSettled(&bus, hvs.memOffOf(i));
        mem[i] = r.value;
        if (!r.agreed) unsettled += 1 else if (!r.atOnce()) late += 1;
    }
    say("hvs: list memory read word by word until {d} spaced reads in a row agreed: {d} words not on their first {d} reads (misreads), {d} never in {d} reads", .{ hvs.settle_agree, late, hvs.settle_agree, unsettled, hvs.settle_max });
    if (o.mem) dumpMem(mem[0..nmem]);

    var ch_info: [hvs.channels]hvs.Channel = undefined;
    for (0..hvs.channels) |ci| {
        const ch: u32 = @intCast(ci);
        const ctrl0 = rd(hvs_va, hvs.chanReg(g, ch, .ctrl0));
        const ctrl1 = rd(hvs_va, hvs.chanReg(g, ch, .ctrl1));
        const bgnd = rd(hvs_va, hvs.chanReg(g, ch, .bgnd));
        const lptrs = rd(hvs_va, hvs.chanReg(g, ch, .lptrs));
        const cob = rd(hvs_va, hvs.chanReg(g, ch, .cob));
        const status = rd(hvs_va, hvs.chanReg(g, ch, .status));
        const dl = rd(hvs_va, hvs.chanReg(g, ch, .dl));
        const c = hvs.channel(ctrl0, ctrl1, status, lptrs, dl);
        ch_info[ci] = c;
        say("hvs: channel {d}: ctrl0={x:0>8} ctrl1={x:0>8} bgnd={x:0>8} lptrs={x:0>8} cob={x:0>8} status={x:0>8} dl={x:0>8}", .{ ch, ctrl0, ctrl1, bgnd, lptrs, cob, status, dl });
        say("hvs: channel {d}: {s}, {s}, {d}x{d}, at line {d}, frame {d}; list at word {d}, running word {d}{s}", .{ ch, if (c.enabled) "enabled" else "disabled", @tagName(c.mode), c.width, c.lines, c.line, c.frame_count, c.head, c.active, if (c.background) ", background fill" else "" });
        if (!c.running()) continue;
        s.running += 1;
        // Its list, word by word and decoded.
        const start = c.active;
        const wk = hvs.walk(mem[0..nmem], start);
        const last = @min(wk.stopped_at + 1, nmem);
        var r: hvs.Rle = .{ .words = mem[@min(start, last)..last], .base = start };
        var rl: [96]u8 = undefined;
        var shown: u32 = 0;
        while (r.next(&rl)) |t| : (shown += 1) {
            if (shown == 40) {
                say("hvs: channel {d} list: ({d} more lines not shown)", .{ ch, r.remaining() + 1 });
                break;
            }
            say("hvs: channel {d} list {s}", .{ ch, t });
        }
        say("hvs: channel {d}: {d} plane(s), {d} disabled slots passed over; the walk stopped at word {d} ({s})", .{ ch, wk.n, wk.skipped, wk.stopped_at, @tagName(wk.stop) });
        for (wk.planes[0..wk.n], 0..) |p, pi| {
            say("hvs: channel {d} plane {d}: {s} order {s}, {d}x{d} read, shown {d}x{d} at {d},{d}{s}", .{ ch, pi, hvs.formatName(p.format), hvs.order_names[p.order], p.src_w, p.src_h, p.shown_w, p.shown_h, p.x, p.y, if (p.unity) " (unscaled)" else " (scaled)" });
            say("hvs: channel {d} plane {d}: address {x} (as the HVS sees it), {d} bytes a row, addressing mode {d}, alpha mask {d}, ctl2 {x:0>8}{s}", .{ ch, pi, p.addr, p.pitch, p.addr_mode, p.alpha_mask, p.ctl2, if (p.vflip or p.hflip) ", flipped" else "" });
            if (pi == 0 and s.planes == 0) {
                s.src_w = p.src_w;
                s.src_h = p.src_h;
                s.shown_w = p.shown_w;
                s.shown_h = p.shown_h;
                s.format = hvs.formatName(p.format);
                s.pitch = p.pitch;
                s.addr = p.addr;
            }
        }
        s.planes += @intCast(wk.n);
    }

    stage(o, "the frame counters, twice");
    // The refresh, by the frame counters over half a second.
    var before: [hvs.channels]u32 = undefined;
    for (0..hvs.channels) |ci| before[ci] = hvs.channel(0, 0, rd(hvs_va, hvs.chanReg(g, @intCast(ci), .status)), 0, 0).frame_count;
    const t0 = usys.nowMs();
    usys.sleepMs(500);
    const elapsed = usys.nowMs() - t0;
    for (0..hvs.channels) |ci| {
        if (!ch_info[ci].running()) continue;
        const after = hvs.channel(0, 0, rd(hvs_va, hvs.chanReg(g, @intCast(ci), .status)), 0, 0).frame_count;
        const frames = hvs.framesBetween(before[ci], after);
        const mhz = if (elapsed == 0) 0 else @as(u64, frames) * 1_000_000 / elapsed;
        say("hvs: channel {d}: {d} frames in {d} ms, about {d}.{d:0>3} Hz (a 6-bit counter: above 120 Hz this undercounts)", .{ ci, frames, elapsed, mhz / 1000, mhz % 1000 });
        if (s.milli_hz == 0) s.milli_hz = mhz;
    }

    // The pixel valves, last: only the one behind a running channel
    // (channel n feeds valve n), after the log keeper has had time to
    // write all of the above.
    var paused = false;
    for (0..2) |vi| {
        if (o.force and !o.pixelvalve) {
            say("hvs: pixelvalve{d} not read: a forced look reads the pixel valves only when asked as well (`{{ force: true, pixelvalve: true }}`)", .{vi});
            continue;
        }
        if (!ch_info[vi].running()) {
            say("hvs: pixelvalve{d} not read: its channel is not running", .{vi});
            continue;
        }
        if (pv_va[vi] == 0) {
            say("hvs: pixelvalve{d} not read: not given", .{vi});
            continue;
        }
        if (!paused) {
            usys.sleepMs(3000);
            paused = true;
        }
        warnf("hvs: reading pixelvalve{d}; if the machine stops here, that block was not clocked", .{vi});
        var pw: [hvs.pv_words]u32 = undefined;
        for (0..hvs.pv_words) |i| pw[i] = rd(pv_va[vi], i * 4);
        var lw: std.Io.Writer = .fixed(&line);
        lw.print("hvs: pixelvalve{d} regs", .{vi}) catch {};
        for (pw) |x| lw.print(" {x:0>8}", .{x}) catch {};
        _ = usys.log(glog, lw.buffered());
        const t = hvs.timing(&pw);
        const mhz = t.refreshMilliHz(pixel_hz);
        say("hvs: pixelvalve{d}: {s}, video {s}, {d}x{d}{s}, clock select {d}, output format {d}", .{ vi, if (t.enabled) "on" else "off", if (t.video) "on" else "off", t.hactive, t.vactive, if (t.interlaced) " interlaced" else "", t.clock_select, t.format });
        say("hvs: pixelvalve{d}: h {d}/{d}/{d}/{d} total {d}, v {d}/{d}/{d}/{d} total {d} (active/front/sync/back); at the pixel-bvb clock's rate, {d}.{d:0>3} Hz", .{ vi, t.hactive, t.hfp, t.hsync, t.hbp, t.htotal(), t.vactive, t.vfp, t.vsync, t.vbp, t.vtotal(), mhz / 1000, mhz % 1000 });
        if (s.mode_w == 0) {
            s.mode_w = t.hactive;
            s.mode_h = t.vactive;
        }
    }
    if (o.watch != 0) watchMem(o.watch, g, nmem, &ch_info);
    say("hvs: done; nothing was written", .{});
    return s;
}

/// Sample the whole list memory for `secs` seconds and log what
/// changed (`hvs.watchLoop`, `hvs.Watch`: each word that reads
/// differently read twice more at once and classified, every count
/// bounded). The context words of the lists the channels run are the
/// quiet ones (the HVS's own, at every frame: the report's control).
/// Read-only like the rest.
fn watchMem(secs: u32, g: hvs.Gen, n_in: u32, ch_info: *const [hvs.channels]hvs.Channel) void {
    const n = @min(n_in, hvs.max_mem_words);
    warnf("hvs: watch: sampling the whole list memory ({d} words) for {d} s, as fast as it reads, read-only; a word that reads differently is read twice more at once: read once (a transient read), stayed, or moving", .{ n, secs });
    watch = hvs.Watch.init(usys.nowMs());
    var running: ?u32 = null;
    for (0..hvs.channels) |ci| {
        if (!ch_info[ci].running()) continue;
        if (running == null) running = @intCast(ci);
        const wk = hvs.walk(mem[0..n], ch_info[ci].active);
        for (wk.planes[0..wk.n]) |p| watch.addQuiet(hvs.contextWord(p));
    }
    var bus: Bus = .{};
    hvs.watchLoop(&bus, &watch, &wbufs, n, @as(u64, secs) * 1000, g, running orelse 1, "hvs: watch");
}

/// The most lines `mem: true` writes: the whole memory is 4096 words,
/// and the log keeper writes every line to the disk.
const mem_lines_max = 96;

/// The display list memory as read, every word, run-length compressed
/// (`hvs.Rle`: `A..B: VALUE xN` for a run, eight words a line else).
fn dumpMem(words: []const u32) void {
    say("hvs: mem: the whole display list memory, {d} words, as read (A..B: VALUE xN is a run of N equal words, A and B included)", .{words.len});
    var r: hvs.Rle = .{ .words = words, .base = 0 };
    var line: [96]u8 = undefined;
    var n: u32 = 0;
    while (n < mem_lines_max) : (n += 1) {
        const t = r.next(&line) orelse return;
        say("hvs: mem {s}", .{t});
    }
    const more = r.remaining();
    if (more != 0) say("hvs: mem: {d} more lines not shown (from word {d})", .{ more, r.i });
}

/// Block 0 of the monitor's EDID through the firmware's driver, to the
/// log as hex and decoded; then block 1 as hex if the first says there
/// is one. False when the firmware does not answer.
fn readEdid(s: *Summary) bool {
    var block: [128]u8 = undefined;
    if (!edidBlock(0, &block)) {
        say("hvs: edid: the firmware did not give the monitor's EDID (GET_EDID_BLOCK refused or not answered)", .{});
        return false;
    }
    dumpBlock(0, &block);
    if (edid.parse(&block)) |info| {
        if (info.preferred) |m| {
            s.monitor_w = m.w;
            s.monitor_h = m.h;
        }
        say("hvs: edid: {s} \"{s}\", preferred {d}x{d}; {d} extension block(s)", .{ info.idSlice(), info.nameSlice(), s.monitor_w, s.monitor_h, block[126] });
    } else say("hvs: edid: block 0 does not parse (header or checksum)", .{});
    if (block[126] > 0) {
        var ext: [128]u8 = undefined;
        if (edidBlock(1, &ext)) dumpBlock(1, &ext) else say("hvs: edid: block 1 not given", .{});
    }
    return true;
}

fn edidBlock(n: u64, out: *[128]u8) bool {
    var at: u64 = 0;
    while (at < 128) : (at += 24) {
        const b = switch (usys.callTyped(shared.FwReq, shared.FwResp, fw, .{ .edid = .{ .block = n, .at = at } }, 0)) {
            .ok => |rep| switch (rep) {
                .bytes => |x| x,
                else => return false,
            },
            .err => return false,
        };
        var chunk: [24]u8 = undefined;
        std.mem.writeInt(u64, chunk[0..8], b.a, .little);
        std.mem.writeInt(u64, chunk[8..16], b.b, .little);
        std.mem.writeInt(u64, chunk[16..24], b.c, .little);
        const n_bytes = @min(24, 128 - at);
        @memcpy(out[at..][0..n_bytes], chunk[0..n_bytes]);
    }
    return true;
}

fn dumpBlock(n: u64, b: *const [128]u8) void {
    var row: usize = 0;
    while (row < 128) : (row += 32) {
        say("hvs: edid {d} [{d:0>3}] {s}", .{ n, row, &std.fmt.bytesToHex(b[row..][0..32].*, .lower) });
    }
}

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    glog = log_h;
    const setup = boot.take(chan_h);
    fw = setup.cap(.firmware);
    hvs_dev = setup.device(.hvs);
    pv_dev = .{ setup.deviceAt(.pixelvalve, 0), setup.deviceAt(.pixelvalve, 1) };
    if (fw == 0) {
        _ = usys.warn(log_h, "hvsprobe: not given the firmware's driver; nothing is read");
        usys.exit(1);
    }
    // Mapping reads nothing; the reads are made when asked.
    if (hvs_dev != 0) {
        const m = usys.mmioMapReadOnly(hvs_dev);
        if (m.err == .ok and m.data[1] >= hvs.dlist_start + 4) {
            hvs_va = m.data[0];
            hvs_len = @min(m.data[1], hvs.regs_len);
        } else _ = usys.warn(log_h, "hvsprobe: the HVS could not be mapped read-only");
    }
    for (0..2) |i| {
        if (pv_dev[i] == 0) continue;
        const m = usys.mmioMapReadOnly(pv_dev[i]);
        if (m.err == .ok and m.data[1] >= hvs.pv_words * 4) pv_va[i] = m.data[0];
    }
    say("hvsprobe: ready; HVS {s}, pixel valves {s}/{s}, all read-only; nothing is read until asked", .{ if (hvs_va != 0) "mapped" else "absent", if (pv_va[0] != 0) "0" else "-", if (pv_va[1] != 0) "1" else "-" });

    var buf: ?[*]u8 = null;
    var buf_len: usize = 0;
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .client_dead) continue;
        if (r.err != .ok) usys.exit(2);
        const req = shared.decodeMsg(shared.WorkReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
            continue;
        };
        switch (req) {
            .attach_buf => {
                var ok = false;
                if (r.cap != 0) {
                    const m = usys.shmMap(r.cap);
                    _ = usys.capDrop(r.cap);
                    if (m.err == .ok) {
                        if (buf) |old| _ = usys.shmUnmap(@intFromPtr(old));
                        buf = @ptrFromInt(m.data[0]);
                        buf_len = m.data[1] * 4096;
                        ok = true;
                    }
                }
                _ = usys.replyTyped(shared.WorkResp, chan_h, if (ok) .ok else .refused, 0);
            },
            .call => |q| {
                const b = buf orelse {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                };
                const asked: []const u8 = if (q.len == 0 or q.len > buf_len) "" else b[0..q.len];
                const n = look(hvs.Options.parse(asked)).write(b[0..buf_len]);
                _ = usys.replyTyped(shared.WorkResp, chan_h, .{ .value = .{ .len = n } }, 0);
            },
            else => {
                if (r.cap != 0) _ = usys.capDrop(r.cap);
                _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
            },
        }
    }
}
