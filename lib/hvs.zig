//! The Raspberry Pi 5's display compositor (BCM2712 "HVS", generation
//! 6) and its pixel valves, as numbers: where each register is, what
//! its fields mean, and how a display list reads. Pure and host-tested;
//! the display probe (user/hvsprobe.zig) reads the hardware and hands
//! the words here.
//!
//! Every layout is Linux's vc4 driver's (drivers/gpu/drm/vc4/vc4_regs.h,
//! vc4_hvs.c, vc4_plane.c `vc6_plane_mode_set`, vc4_crtc.c's
//! bcm2712 pixel valve data), mainline 7.3. Two steppings of the chip
//! put the per-channel registers in different places: the version
//! register (offset 0, low byte) says which, 0x53 for C and 0x54 for D.
//! Nothing here was checked against a running board yet.
//!
//! A display list is words in the HVS's own memory (from 0x4000 of its
//! registers, `SCALER5_DLIST_START`). Each element begins with a
//! control word: bit 31 ends the list, bit 30 says the element is
//! valid, bits 29..24 are how many words to the next element. A plane
//! element is, in order: control 0, position 0 (where it lands),
//! control 2 (alpha, colour conversion), position 1 (the size it is
//! scaled to) only when it is not shown at its own size (control 0's
//! unity bit clear), position 2 (its size in its buffer), position 3
//! (context, the hardware's), then three pointer words for each of the
//! pixel format's planes (the upper 8 bits of the address and the
//! buffer's line memory handle; the lower 32 bits; the bytes in a row),
//! then scaling words the probe does not decode.

const std = @import("std");

/// Where the display list lives within the HVS's registers, in bytes.
pub const dlist_start: u64 = 0x4000;
/// The extent of the HVS's registers (the devicetree's `reg`).
pub const regs_len: u64 = 0x1a000;
/// The display list's words the firmware's own elements stay within
/// (vc4's HVS_BOOTLOADER_DLIST_END).
pub const bootloader_dlist_end: u32 = 32;

pub const Gen = enum { c, d };

/// The stepping, from the version register; null for one this does
/// not know (and then nothing per channel is read).
pub fn gen(version: u32) ?Gen {
    return switch (version & 0xff) {
        0x53 => .c,
        0x54 => .d,
        else => null,
    };
}

// Registers both steppings keep in one place.
pub const r_version: u32 = 0x00;
pub const r_cxm_size: u32 = 0x04; // display list memory, in words
pub const r_lbm_size: u32 = 0x08;
pub const r_ubm_size: u32 = 0x0c;
pub const r_coba_size: u32 = 0x10;
pub const r_cob_size: u32 = 0x14;
pub const r_control: u32 = 0x20;
pub const r_fetcher_status: u32 = 0x24;
pub const r_fetch_status: u32 = 0x28;
pub const r_handle_error: u32 = 0x2c;
pub const r_hvs_id: u32 = 0xfc;

/// The registers read whole, by name, for the log: the common ones and
/// the stepping's own.
pub const Named = struct { name: []const u8, off: u32 };
pub fn globals(g: Gen) []const Named {
    return switch (g) {
        .c => &.{
            .{ .name = "version", .off = r_version },
            .{ .name = "cxm_size", .off = r_cxm_size },
            .{ .name = "lbm_size", .off = r_lbm_size },
            .{ .name = "ubm_size", .off = r_ubm_size },
            .{ .name = "coba_size", .off = r_coba_size },
            .{ .name = "cob_size", .off = r_cob_size },
            .{ .name = "control", .off = r_control },
            .{ .name = "fetcher_status", .off = r_fetcher_status },
            .{ .name = "fetch_status", .off = r_fetch_status },
            .{ .name = "handle_error", .off = r_handle_error },
            .{ .name = "eoln", .off = 0x90 },
            .{ .name = "dl_status", .off = 0x94 },
            .{ .name = "bfg_misc", .off = 0x9c },
            .{ .name = "col_space", .off = 0xf8 },
            .{ .name = "hvs_id", .off = r_hvs_id },
            .{ .name = "bad_cob", .off = 0x224 },
            .{ .name = "bad_lbm", .off = 0x228 },
            .{ .name = "bad_upm", .off = 0x22c },
            .{ .name = "bad_axi", .off = 0x230 },
        },
        .d => &.{
            .{ .name = "version", .off = r_version },
            .{ .name = "cxm_size", .off = r_cxm_size },
            .{ .name = "lbm_size", .off = r_lbm_size },
            .{ .name = "ubm_size", .off = r_ubm_size },
            .{ .name = "coba_size", .off = r_coba_size },
            .{ .name = "cob_size", .off = r_cob_size },
            .{ .name = "control", .off = r_control },
            .{ .name = "fetcher_status", .off = r_fetcher_status },
            .{ .name = "fetch_status", .off = r_fetch_status },
            .{ .name = "handle_error", .off = r_handle_error },
            .{ .name = "eoln", .off = 0x30 },
            .{ .name = "dl_status", .off = 0x34 },
            .{ .name = "hvs_id", .off = r_hvs_id },
        },
    };
}

/// The HVS's three output channels; channel n feeds pixel valve n on
/// this chip (vc4_crtc.c: pv0 takes channel 0, pv1 channel 1; channel
/// 2 goes to the writeback blocks).
pub const channels = 3;

pub const ChanReg = enum { ctrl0, ctrl1, bgnd, lptrs, cob, status, dl, run };

/// A channel's register, by stepping: C keeps each channel's eight in
/// 0x20 bytes from 0x30, D in 0x40 from 0x100 (with a second
/// background word that moves the rest up by one).
pub fn chanReg(g: Gen, ch: u32, r: ChanReg) u32 {
    return switch (g) {
        .c => 0x30 + ch * 0x20 + @as(u32, switch (r) {
            .ctrl0 => 0x00,
            .ctrl1 => 0x04,
            .bgnd => 0x08,
            .lptrs => 0x0c,
            .cob => 0x10,
            .status => 0x14,
            .dl => 0x18,
            .run => 0x1c,
        }),
        .d => 0x100 + ch * 0x40 + @as(u32, switch (r) {
            .ctrl0 => 0x00,
            .ctrl1 => 0x04,
            .bgnd => 0x08,
            .lptrs => 0x10,
            .cob => 0x14,
            .status => 0x18,
            .dl => 0x1c,
            .run => 0x20,
        }),
    };
}

fn field(w: u32, comptime hi: u5, comptime lo: u5) u32 {
    const width = @as(u6, hi) - lo + 1;
    return (w >> lo) & @as(u32, @intCast((@as(u64, 1) << width) - 1));
}

pub const Mode = enum(u2) { disabled = 0, init = 1, run = 2, eof = 3 };

/// A channel's control and status words, decoded.
pub const Channel = struct {
    enabled: bool,
    reset: bool,
    oneshot: bool,
    /// The width and height the channel composes (control 0).
    width: u32,
    lines: u32,
    /// Background fill on (control 1).
    background: bool,
    interlaced: bool,
    mode: Mode,
    /// Frames counted, modulo 64: two readings a known time apart give
    /// the refresh rate.
    frame_count: u32,
    empty: bool,
    /// The line being composed.
    line: u32,
    /// The display list the channel starts each frame at (`lptrs`) and
    /// the one it is running (`dl`), in words.
    head: u32,
    active: u32,

    pub fn running(c: Channel) bool {
        return c.mode == .run or c.mode == .init;
    }
};

pub fn channel(ctrl0: u32, ctrl1: u32, status: u32, lptrs: u32, dl: u32) Channel {
    return .{
        .enabled = ctrl0 & (1 << 31) != 0,
        .reset = ctrl0 & (1 << 30) != 0,
        .oneshot = ctrl0 & (1 << 15) != 0,
        .width = field(ctrl0, 28, 16),
        .lines = field(ctrl0, 12, 0),
        .background = ctrl1 & (1 << 8) != 0,
        .interlaced = ctrl1 & 1 != 0,
        .mode = @enumFromInt(field(status, 14, 13)),
        .frame_count = field(status, 21, 16),
        .empty = status & (1 << 22) != 0,
        .line = field(status, 12, 0),
        .head = field(lptrs, 11, 0),
        .active = field(dl, 11, 0),
    };
}

/// Frames between two readings of a channel's 6-bit counter.
pub fn framesBetween(first: u32, second: u32) u32 {
    return (second -% first) & 0x3f;
}

pub const ctl0_end: u32 = 1 << 31;
pub const ctl0_valid: u32 = 1 << 30;

pub const format_names = [_][]const u8{
    "rgb332",     "rgba4444",    "rgb555",      "rgba5551",    "rgb565",    "rgb888", "rgba6666",
    "rgba8888",   "yuv420-3p",   "yuv420-2p",   "yuv422-3p",   "yuv422-2p", "h264",   "palette",
    "yuv444-rgb", "ayuv444-rgb", "rgba1010102", "ycbcr-10bit",
};

pub fn formatName(f: u32) []const u8 {
    return if (f < format_names.len) format_names[f] else "unknown";
}

/// Bytes a pixel takes in the format's first plane; 0 for the planar
/// and packed formats this does not size.
pub fn bytesPerPixel(f: u32) u32 {
    return switch (f) {
        0 => 1,
        1, 2, 3, 4 => 2,
        5 => 3,
        6 => 3,
        7, 16 => 4,
        else => 0,
    };
}

/// How many pixel planes (each with its three pointer words) a format has.
pub fn pixelPlanes(f: u32) u32 {
    return switch (f) {
        8, 10 => 3,
        9, 11, 17 => 2,
        else => 1,
    };
}

pub const order_names = [_][]const u8{ "rgba", "bgra", "argb", "abgr" };

/// One plane of a display list, decoded.
pub const Plane = struct {
    /// Word index of its control word, and how many words to the next.
    at: u32,
    next: u32,
    format: u32,
    order: u32,
    /// Shown at its own size: no position 1 word, no scaling.
    unity: bool,
    addr_mode: u32,
    alpha_mask: u32,
    /// Where it lands on the channel's picture.
    x: u32,
    y: u32,
    hflip: bool,
    /// The size it is shown at (its own when unity).
    shown_w: u32,
    shown_h: u32,
    /// The size it is read at from its buffer.
    src_w: u32,
    src_h: u32,
    /// The first pixel plane: its bus address and bytes in a row.
    addr: u64,
    pitch: u32,
    vflip: bool,
    ctl2: u32,
};

pub const Walk = struct {
    planes: [8]Plane = undefined,
    n: usize = 0,
    /// How the walk stopped.
    stop: Stop = .end,
    /// The word index the walk stopped at.
    stopped_at: u32 = 0,

    pub const Stop = enum { end, invalid, zero_next, out_of_memory, too_many, short };
};

/// Decode one plane element at `at` in `mem` (the display list memory,
/// as words). Null when the element runs past `mem`.
pub fn plane(mem: []const u32, at: u32) ?Plane {
    var i: usize = at;
    const need = struct {
        fn ok(m: []const u32, j: usize) bool {
            return j < m.len;
        }
    }.ok;
    if (!need(mem, i + 5)) return null;
    const c0 = mem[i];
    const pos0 = mem[i + 1];
    const c2 = mem[i + 2];
    const unity = c0 & (1 << 15) != 0;
    i += 3;
    var pos1: u32 = 0;
    if (!unity) {
        pos1 = mem[i];
        i += 1;
    }
    if (!need(mem, i + 4)) return null;
    const pos2 = mem[i];
    i += 2; // position 2 and position 3 (context)
    const p0 = mem[i];
    const p1 = mem[i + 1];
    const p2 = mem[i + 2];
    const src_w = field(pos2, 12, 0) + 1;
    const src_h = field(pos2, 28, 16) + 1;
    return .{
        .at = at,
        .next = field(c0, 29, 24),
        .format = field(c0, 4, 0),
        .order = field(c0, 14, 13),
        .unity = unity,
        .addr_mode = field(c0, 22, 20),
        .alpha_mask = field(c0, 19, 18),
        .x = field(pos0, 12, 0),
        .y = field(pos0, 28, 16),
        .hflip = pos0 & (1 << 15) != 0,
        .shown_w = if (unity) src_w else field(pos1, 12, 0) + 1,
        .shown_h = if (unity) src_h else field(pos1, 28, 16) + 1,
        .src_w = src_w,
        .src_h = src_h,
        .addr = @as(u64, field(p0, 7, 0)) << 32 | p1,
        .pitch = field(p2, 16, 0),
        .vflip = p0 & (1 << 31) != 0,
        .ctl2 = c2,
    };
}

/// Walk the display list from word `head`: each element's control word
/// says how far the next is; the list ends at a word with bit 31.
pub fn walk(mem: []const u32, head: u32) Walk {
    var w: Walk = .{};
    var at = head;
    while (true) {
        w.stopped_at = at;
        if (at >= mem.len) {
            w.stop = .out_of_memory;
            return w;
        }
        const c0 = mem[at];
        if (c0 & ctl0_end != 0) {
            w.stop = .end;
            return w;
        }
        if (c0 & ctl0_valid == 0) {
            w.stop = .invalid;
            return w;
        }
        const next = field(c0, 29, 24);
        if (next == 0) {
            w.stop = .zero_next;
            return w;
        }
        if (w.n == w.planes.len) {
            w.stop = .too_many;
            return w;
        }
        w.planes[w.n] = plane(mem, at) orelse {
            w.stop = .short;
            return w;
        };
        w.n += 1;
        at += next;
    }
}

// ------------------------------------------------------------ pixel valves

/// A pixel valve's registers (vc4_regs.h PV_*), each a word.
pub const pv_control: u32 = 0x00;
pub const pv_v_control: u32 = 0x04;
pub const pv_vsyncd_even: u32 = 0x08;
pub const pv_horza: u32 = 0x0c;
pub const pv_horzb: u32 = 0x10;
pub const pv_verta: u32 = 0x14;
pub const pv_vertb: u32 = 0x18;
pub const pv_verta_even: u32 = 0x1c;
pub const pv_vertb_even: u32 = 0x20;
pub const pv_inten: u32 = 0x24;
pub const pv_intstat: u32 = 0x28;
pub const pv_stat: u32 = 0x2c;
pub const pv_hact_act: u32 = 0x30;
pub const pv_mux_cfg: u32 = 0x34;
/// The words read, in order, from 0 to here.
pub const pv_words = 14;

pub const Timing = struct {
    enabled: bool,
    video: bool,
    continuous: bool,
    interlaced: bool,
    clock_select: u32,
    format: u32,
    hactive: u32,
    hfp: u32,
    hsync: u32,
    hbp: u32,
    vactive: u32,
    vfp: u32,
    vsync: u32,
    vbp: u32,

    pub fn htotal(t: Timing) u32 {
        return t.hactive + t.hfp + t.hsync + t.hbp;
    }
    pub fn vtotal(t: Timing) u32 {
        return t.vactive + t.vfp + t.vsync + t.vbp;
    }
    /// The refresh rate in millihertz for a pixel clock in Hz; 0 when
    /// the timing is empty.
    pub fn refreshMilliHz(t: Timing, pixel_hz: u64) u64 {
        const total = @as(u64, t.htotal()) * t.vtotal();
        if (total == 0) return 0;
        return pixel_hz * 1000 / total;
    }
};

/// Decode a pixel valve's words (`pv_words` of them, from offset 0).
pub fn timing(w: []const u32) Timing {
    return .{
        .enabled = w[0] & 1 != 0,
        .video = w[1] & 1 != 0,
        .continuous = w[1] & 2 != 0,
        .interlaced = w[1] & (1 << 4) != 0,
        .clock_select = field(w[0], 3, 2),
        .format = field(w[0], 23, 21),
        .hbp = field(w[3], 31, 16),
        .hsync = field(w[3], 15, 0),
        .hfp = field(w[4], 31, 16),
        .hactive = field(w[4], 15, 0),
        .vbp = field(w[5], 31, 16),
        .vsync = field(w[5], 15, 0),
        .vfp = field(w[6], 31, 16),
        .vactive = field(w[6], 15, 0),
    };
}

// ---------------------------------------------------------------- summary

/// What the display probe answers its caller, besides the log: the
/// first running channel's first plane, the mode its pixel valve
/// sends, the refresh counted, and the monitor's preferred mode.
/// What the probe was asked for (`call (dial hvsprobe)? { force: true }`):
/// `force` reads the HVS although the firmware says its clock is off
/// (the firmware reports a clock as on only when an operating system
/// asked for it, and the screen may be showing a picture regardless);
/// `pixelvalve` (with `force`) reads the pixel valve behind each running
/// channel last. Read from the call's data literal by hand: the probe
/// carries no interpreter. Anything else is ignored.
pub const Options = struct {
    force: bool = false,
    pixelvalve: bool = false,

    pub fn parse(text: []const u8) Options {
        return .{ .force = flag(text, "force"), .pixelvalve = flag(text, "pixelvalve") };
    }

    /// `name: true` as a key of the record, not inside a string or
    /// another name.
    fn flag(text: []const u8, name: []const u8) bool {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, text, at, name)) |i| {
            at = i + name.len;
            if (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_' or text[i - 1] == '-' or text[i - 1] == '"')) continue;
            var j = at;
            while (j < text.len and text[j] == ' ') j += 1;
            if (j >= text.len or text[j] != ':') continue;
            j += 1;
            while (j < text.len and text[j] == ' ') j += 1;
            if (!std.mem.startsWith(u8, text[j..], "true")) continue;
            const end = j + 4;
            if (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '-')) continue;
            return true;
        }
        return false;
    }
};

test "the probe's options" {
    try std.testing.expectEqual(Options{}, Options.parse(""));
    try std.testing.expectEqual(Options{ .force = true }, Options.parse("{ force: true }"));
    try std.testing.expectEqual(Options{ .force = true, .pixelvalve = true }, Options.parse("{ force: true, pixelvalve: true }"));
    try std.testing.expectEqual(Options{}, Options.parse("{ force: false }"));
    try std.testing.expectEqual(Options{}, Options.parse("{ forced: true }"));
    try std.testing.expectEqual(Options{}, Options.parse("{ note: \"force: true\" }"[0..0]));
    try std.testing.expectEqual(Options{}, Options.parse("{ unforce: true, force: trueish }"));
    try std.testing.expectEqual(Options{ .pixelvalve = true }, Options.parse("{pixelvalve:true}"));
}

pub const Summary = struct {
    stepping: []const u8 = "none",
    running: u32 = 0,
    planes: u32 = 0,
    src_w: u32 = 0,
    src_h: u32 = 0,
    shown_w: u32 = 0,
    shown_h: u32 = 0,
    format: []const u8 = "none",
    pitch: u32 = 0,
    addr: u64 = 0,
    mode_w: u32 = 0,
    mode_h: u32 = 0,
    milli_hz: u64 = 0,
    edid: bool = false,
    monitor_w: u32 = 0,
    monitor_h: u32 = 0,
    /// Why the look stopped short; empty when it did not. Only this
    /// file's own words go here (no quote marks).
    why: []const u8 = "",

    /// As a data literal (a record the shell reads back), into `out`;
    /// the bytes written, 0 when it does not fit.
    pub fn write(s: Summary, out: []u8) usize {
        var w: std.Io.Writer = .fixed(out);
        w.print("{{ stepping: \"{s}\", running: {d}, planes: {d}, plane: \"{d}x{d} {s}, {d} bytes a row\", shown: \"{d}x{d}\", address: {d}, mode: \"{d}x{d}\", millihz: {d}, edid: {}, monitor: \"{d}x{d}\", stopped: \"{s}\", detail: \"the hvs: lines in the log\" }}", .{
            s.stepping, s.running, s.planes, s.src_w, s.src_h, s.format, s.pitch, s.shown_w, s.shown_h, s.addr, s.mode_w, s.mode_h, s.milli_hz, s.edid, s.monitor_w, s.monitor_h, s.why,
        }) catch return 0;
        return w.buffered().len;
    }
};

// ------------------------------------------------------------------ tests

const T = std.testing;

/// Build a plane element the way vc4's vc6_plane_mode_set writes one
/// (a linear RGB plane), for the tests.
fn putPlane(mem: []u32, at: u32, f: struct {
    format: u32,
    order: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    w: u32,
    h: u32,
    shown_w: ?u32 = null,
    shown_h: ?u32 = null,
    addr: u64,
    pitch: u32,
}) u32 {
    var i = at;
    const unity = f.shown_w == null;
    mem[i] = ctl0_valid | (f.order << 13) | (if (unity) @as(u32, 1 << 15) else 0) | f.format;
    i += 1;
    mem[i] = (f.y << 16) | f.x; // position 0
    i += 1;
    mem[i] = 0xfff0; // control 2: opaque
    i += 1;
    if (!unity) {
        mem[i] = ((f.shown_h.? - 1) << 16) | (f.shown_w.? - 1); // position 1
        i += 1;
    }
    mem[i] = ((f.h - 1) << 16) | (f.w - 1); // position 2
    i += 1;
    mem[i] = 0xc0c0c0c0; // position 3: context
    i += 1;
    mem[i] = @intCast((f.addr >> 32) & 0xff); // pointer 0
    mem[i + 1] = @truncate(f.addr); // pointer 1
    mem[i + 2] = f.pitch; // pointer 2
    i += 3;
    mem[i] = ctl0_end; // the element's own end word, as vc4 writes it
    i += 1;
    const n = i - at;
    mem[at] |= n << 24;
    return n;
}

test "the firmware's picture: one 1920x1080 5-6-5 plane at its own size" {
    var mem: [64]u32 = @splat(0);
    const n = putPlane(&mem, 0, .{ .format = 4, .w = 1920, .h = 1080, .addr = 0x3f80_0000, .pitch = 3840 });
    mem[n] = ctl0_end;
    const w = walk(&mem, 0);
    try T.expectEqual(Walk.Stop.end, w.stop);
    try T.expectEqual(@as(usize, 1), w.n);
    const p = w.planes[0];
    try T.expectEqualStrings("rgb565", formatName(p.format));
    try T.expect(p.unity);
    try T.expectEqual(@as(u32, 1920), p.src_w);
    try T.expectEqual(@as(u32, 1080), p.src_h);
    try T.expectEqual(@as(u32, 1920), p.shown_w);
    try T.expectEqual(@as(u64, 0x3f80_0000), p.addr);
    try T.expectEqual(@as(u32, 3840), p.pitch);
    try T.expectEqual(@as(u32, 2), bytesPerPixel(p.format));
    try T.expectEqual(n, w.stopped_at);
}

test "a scaled plane and a pointer plane above 4 GB, after the firmware's words" {
    var mem: [128]u32 = @splat(0);
    var at: u32 = bootloader_dlist_end;
    at += putPlane(&mem, at, .{ .format = 7, .order = 2, .w = 1920, .h = 1080, .shown_w = 3840, .shown_h = 2160, .addr = 0x1_2345_6000, .pitch = 7680 });
    const cursor_at = at;
    at += putPlane(&mem, at, .{ .format = 7, .order = 2, .x = 1000, .y = 700, .w = 64, .h = 64, .addr = 0x2000_0000, .pitch = 256 });
    mem[at] = ctl0_end;
    const w = walk(&mem, bootloader_dlist_end);
    try T.expectEqual(Walk.Stop.end, w.stop);
    try T.expectEqual(@as(usize, 2), w.n);
    const bg = w.planes[0];
    try T.expect(!bg.unity);
    try T.expectEqual(@as(u32, 3840), bg.shown_w);
    try T.expectEqual(@as(u32, 2160), bg.shown_h);
    try T.expectEqual(@as(u32, 1920), bg.src_w);
    try T.expectEqual(@as(u64, 0x1_2345_6000), bg.addr);
    try T.expectEqualStrings("argb", order_names[bg.order]);
    const cur = w.planes[1];
    try T.expectEqual(cursor_at, cur.at);
    try T.expectEqual(@as(u32, 1000), cur.x);
    try T.expectEqual(@as(u32, 700), cur.y);
    try T.expectEqual(@as(u32, 64), cur.shown_w);
    try T.expectEqual(@as(u32, 256), cur.pitch);
}

test "a walk stops at what is not a list: an invalid word, a zero step, the end of memory" {
    var mem: [16]u32 = @splat(0);
    try T.expectEqual(Walk.Stop.invalid, walk(&mem, 0).stop);
    mem[0] = ctl0_valid; // valid, no step
    try T.expectEqual(Walk.Stop.zero_next, walk(&mem, 0).stop);
    mem[0] = ctl0_valid | (12 << 24) | (1 << 15); // runs past the memory
    try T.expectEqual(Walk.Stop.short, walk(mem[0..6], 0).stop);
    try T.expectEqual(Walk.Stop.out_of_memory, walk(&mem, 40).stop);
    // Eight elements and no end word: the walk runs off the memory.
    var big: [64]u32 = @splat(0);
    for (0..8) |k| big[k * 8] = ctl0_valid | (8 << 24) | (1 << 15);
    try T.expectEqual(Walk.Stop.out_of_memory, walk(&big, 0).stop);
    // More planes than a channel is decoded for: the walk says so.
    var huge: [128]u32 = @splat(0);
    for (0..16) |k| huge[k * 8] = ctl0_valid | (8 << 24) | (1 << 15);
    try T.expectEqual(Walk.Stop.too_many, walk(&huge, 0).stop);
}

test "channel registers sit where vc4_regs.h puts them, per stepping" {
    // C: SCALER6_DISP0_CTRL0 0x30, DISP1_STATUS 0x64, DISP2_DL 0x88.
    try T.expectEqual(@as(u32, 0x30), chanReg(.c, 0, .ctrl0));
    try T.expectEqual(@as(u32, 0x64), chanReg(.c, 1, .status));
    try T.expectEqual(@as(u32, 0x88), chanReg(.c, 2, .dl));
    try T.expectEqual(@as(u32, 0x3c), chanReg(.c, 0, .lptrs));
    // D: SCALER6D_DISP0_LPTRS 0x110, DISP1_STATUS 0x158, DISP2_DL 0x19c.
    try T.expectEqual(@as(u32, 0x110), chanReg(.d, 0, .lptrs));
    try T.expectEqual(@as(u32, 0x158), chanReg(.d, 1, .status));
    try T.expectEqual(@as(u32, 0x19c), chanReg(.d, 2, .dl));
    try T.expectEqual(@as(u32, 0x1a0), chanReg(.d, 2, .run));
    try T.expectEqual(Gen.c, gen(0x0000_0053).?);
    try T.expectEqual(Gen.d, gen(0x1234_0054).?);
    try T.expect(gen(0x52) == null);
}

test "a channel's words decoded; frames counted across the counter's wrap" {
    const ctrl0: u32 = (1 << 31) | (1920 << 16) | 1080;
    const status: u32 = (2 << 13) | (61 << 16) | 540;
    const c = channel(ctrl0, 1 << 8, status, 0, 0);
    try T.expect(c.enabled and c.background and c.running());
    try T.expectEqual(@as(u32, 1920), c.width);
    try T.expectEqual(@as(u32, 1080), c.lines);
    try T.expectEqual(@as(u32, 61), c.frame_count);
    try T.expectEqual(@as(u32, 540), c.line);
    try T.expectEqual(@as(u32, 30), framesBetween(61, 27));
    try T.expectEqual(@as(u32, 30), framesBetween(0, 30));
}

test "a pixel valve's timing: CEA 1080p60 and 2160p30 add up" {
    // 1920x1080 at 148.5 MHz: 88/44/148 and 4/5/36.
    var w: [pv_words]u32 = @splat(0);
    w[0] = 1 | (1 << 2);
    w[1] = 1 | 2;
    w[3] = (148 << 16) | 44;
    w[4] = (88 << 16) | 1920;
    w[5] = (36 << 16) | 5;
    w[6] = (4 << 16) | 1080;
    const t = timing(&w);
    try T.expect(t.enabled and t.video and t.continuous);
    try T.expectEqual(@as(u32, 2200), t.htotal());
    try T.expectEqual(@as(u32, 1125), t.vtotal());
    try T.expectEqual(@as(u64, 60_000), t.refreshMilliHz(148_500_000));
    // 3840x2160 at 297 MHz: 176/88/296 and 8/10/72 (30 Hz).
    w[3] = (296 << 16) | 88;
    w[4] = (176 << 16) | 3840;
    w[5] = (72 << 16) | 10;
    w[6] = (8 << 16) | 2160;
    const k = timing(&w);
    try T.expectEqual(@as(u64, 30_000), k.refreshMilliHz(297_000_000));
}

test "the probe's answer reads back as a record" {
    const mshl = @import("mshl.zig");
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s: Summary = .{ .stepping = "d", .running = 1, .planes = 1, .src_w = 1920, .src_h = 1080, .shown_w = 3840, .shown_h = 2160, .format = "rgb565", .pitch = 3840, .addr = 0x3f80_0000, .mode_w = 3840, .mode_h = 2160, .milli_hz = 60_000, .edid = true, .monitor_w = 3840, .monitor_h = 2160 };
    var buf: [512]u8 = undefined;
    const n = s.write(&buf);
    try T.expect(n > 0);
    const noHost = struct {
        fn f(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
            return null;
        }
    }.f;
    var it = mshl.Interp.init(a, a, .{ .ctx = undefined, .call = noHost });
    const v = try it.parseData(buf[0..n]);
    try T.expect(v == .record);
    try T.expectEqualStrings("d", v.record.get("stepping").?.str);
    try T.expectEqual(@as(i64, 60_000), v.record.get("millihz").?.int);
    try T.expectEqual(@as(i64, 0x3f80_0000), v.record.get("address").?.int);
    try T.expectEqualStrings("3840x2160", v.record.get("mode").?.str);
    try T.expect(v.record.get("edid").?.asBool());
    try T.expectEqual(@as(usize, 0), s.write(buf[0..16]));
}
