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
    /// Control words passed over: neither END nor VALID, with a size
    /// (the firmware's `20000000`, a disabled 32-word slot).
    skipped: u32 = 0,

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
/// says how far the next is; the list ends at a word with bit 31, and
/// only there. A control word that is not valid but has a size is
/// passed over by its size, as vc4's own walker does
/// (vc6_hvs_debugfs_dlist: it stops at SCALER_CTL0_END alone and steps
/// by SCALER_CTL0_SIZE otherwise), and as the firmware's lists need:
/// each is its plane, then disabled 32-word slots (`20000000`), then
/// END (`80000000`), 257 words.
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
        const next = field(c0, 29, 24);
        if (c0 & ctl0_valid == 0) {
            if (next == 0) {
                w.stop = .invalid;
                return w;
            }
            w.skipped += 1;
            at += next;
            continue;
        }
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

// ------------------------------------------------------ the vertical blank

/// A pixel valve's interrupt bits (vc4_regs.h `PV_INT_*`), one per
/// event, in the order a frame meets them (sync, back porch, active,
/// front porch; the horizontal ones each line). The same bit in
/// `pv_inten` enables the event and in `pv_intstat` says it happened;
/// INTSTAT is cleared a bit at a time by writing that bit
/// (vc4_crtc_irq_handler writes `PV_INT_VFP_START` back).
pub const pv_int_hsync_start: u32 = 1 << 0;
pub const pv_int_hbp_start: u32 = 1 << 1;
pub const pv_int_hact_start: u32 = 1 << 2;
pub const pv_int_hfp_start: u32 = 1 << 3;
pub const pv_int_vsync_start: u32 = 1 << 4;
pub const pv_int_vbp_start: u32 = 1 << 5;
pub const pv_int_vact_start: u32 = 1 << 6;
pub const pv_int_vfp_start: u32 = 1 << 7;
pub const pv_int_vfp_end: u32 = 1 << 8;
pub const pv_int_vid_idle: u32 = 1 << 9;
/// The one interrupt the display driver enables, as vc4's
/// `vc4_crtc_enable_vblank` does: the start of the vertical front porch,
/// just after a frame's last active line has gone out, which is where
/// vc4 looks for the HVS running the list a flip installed
/// (`vc4_crtc_handle_page_flip`).
pub const pv_vblank_bit: u32 = pv_int_vfp_start;

/// How long the interrupt is watched before the first list is written:
/// about fifteen frames, to hold it to the HVS's own frame counter.
pub const vblank_try_ms: u64 = 250;
/// While flipping, no vertical blank for this long ends the try (its
/// interrupt is how a flip is seen taken).
pub const vblank_lost_ms: u64 = 250;
/// With the interrupt's sleep (the display driver's arg bit 13): nothing
/// asked of the display and nothing pending for this long (thirty
/// frames) puts it to sleep (`Vblank.sleep`).
pub const vblank_idle_ms: u64 = 500;

/// The vertical blanks since the last costs' line.
pub const VblankStats = struct {
    irqs: u32 = 0,
    /// The line rose and INTSTAT did not hold the vertical blank's bit.
    not_ours: u32 = 0,
    /// Frames the HVS counted between two interrupts, past one.
    missed: u32 = 0,
    /// Interrupts with the HVS's frame counter where it was at the last.
    still: u32 = 0,
    line_min: u32 = std.math.maxInt(u32),
    line_max: u32 = 0,
    line_sum: u64 = 0,
    us_sum: u64 = 0,
    us_max: u64 = 0,

    /// What an interrupt cost the driver, from its wake to its ack.
    pub fn handled(s: *VblankStats, us: u64) void {
        s.us_sum +|= us;
        s.us_max = @max(s.us_max, us);
    }

    /// "N irqs (R.r/s), missed M, counter still S, not ours X; HVS line
    /// at irq a/b/c; handled D/E us; flips seen at irq K (1st/2nd/3rd+
    /// after lptrs p/q/r)": interrupts and their rate; frames the HVS
    /// counted past one between two; interrupts with its counter still;
    /// rises without our bit; the line it composed when one came
    /// (min/avg/max); the handling's avg/max; and from the flips'
    /// `Stats`, buffer flips seen taken at an interrupt and at which one
    /// after their write. Short: the log takes 256 bytes a line.
    pub fn write(s: *const VblankStats, out: *std.Io.Writer, span_ms: u64, flips: *const Stats) void {
        const rate10 = if (span_ms == 0) 0 else @as(u64, s.irqs) * 10_000 / span_ms;
        const lavg = if (s.irqs == 0) 0 else s.line_sum / s.irqs;
        const uavg = if (s.irqs == 0) 0 else s.us_sum / s.irqs;
        out.print("{d} irqs ({d}.{d}/s), missed {d}, counter still {d}, not ours {d}; HVS line at irq {d}/{d}/{d}; handled {d}/{d} us; flips seen at irq {d} (1st/2nd/3rd+ after lptrs {d}/{d}/{d})", .{
            s.irqs,   rate10 / 10,     rate10 % 10,       s.missed,          s.still,           s.not_ours, if (s.irqs == 0) 0 else s.line_min, lavg, s.line_max, uavg,
            s.us_max, flips.at_vblank, flips.vb_after[0], flips.vb_after[1], flips.vb_after[2],
        }) catch {};
    }
};

/// The vertical blank by the pixel valve's interrupt (DESIGN, "Vblank
/// by interrupt"). The driver owns the pixel valve behind the channel
/// it adopted by the device capability its unit gives, and the
/// interrupt comes as that device's, bound to the driver's
/// notification. This is all it does with the block: one bit of INTEN
/// written (and written back as found at the end), one bit of INTSTAT
/// cleared at each interrupt. The timing registers are the firmware's
/// and are never written.
pub const Vblank = struct {
    /// INTEN and INTSTAT as found, before any write.
    found_inten: u32 = 0,
    found_stat: u32 = 0,
    /// INTEN holds our bit (and `end` puts it back).
    on: bool = false,
    /// Ours, but put to sleep (`sleep`): INTEN as found until `wake`.
    asleep: bool = false,
    /// Our interrupts in all.
    total: u64 = 0,
    /// The HVS's frame counter at the last one, and when it came.
    last_count: ?u32 = null,
    last_ms: u64 = 0,
    s: VblankStats = .{},

    pub const Begin = union(enum) {
        ok,
        /// INTEN held these bits already: someone else's (the firmware's)
        /// interrupts; not shared, nothing written.
        busy: u32,
        /// INTEN read back as this after our write (put back as found).
        not_set: u32,
    };

    /// Enable the vertical blank alone: INTEN and INTSTAT read (the
    /// caller logged the block's words first); if INTEN is clear, our
    /// bit's stale latch cleared, our bit enabled, INTEN read back.
    pub fn begin(v: *Vblank, pv: anytype) Begin {
        v.found_inten = pv.rd(pv_inten);
        v.found_stat = pv.rd(pv_intstat);
        if (v.found_inten != 0) return .{ .busy = v.found_inten };
        pv.wr(pv_intstat, pv_vblank_bit);
        pv.wr(pv_inten, pv_vblank_bit);
        v.on = true;
        const back = pv.rd(pv_inten);
        if (back != pv_vblank_bit) {
            v.end(pv);
            return .{ .not_set = back };
        }
        return .ok;
    }

    /// INTEN back as found and our latch cleared; nothing else.
    pub fn end(v: *Vblank, pv: anytype) void {
        if (!v.on) return;
        v.on = false;
        v.asleep = false;
        pv.wr(pv_inten, v.found_inten);
        pv.wr(pv_intstat, pv_vblank_bit);
    }

    /// The interrupt put to sleep while nobody needs it (the display
    /// driver's arg bit 13; DESIGN, "The interrupt sleeps"): INTEN as
    /// found (our bit off) and our latch cleared, as `end` writes them,
    /// but the valve stays ours and `wake` turns it on again. INTSTAT
    /// goes on latching the vertical blank meanwhile (the hardware
    /// latches an event whether or not it is enabled).
    pub fn sleep(v: *Vblank, pv: anytype) void {
        if (!v.on or v.asleep) return;
        pv.wr(pv_inten, v.found_inten);
        pv.wr(pv_intstat, pv_vblank_bit);
        v.asleep = true;
    }

    /// Awake again: the latch the blanks slept through left cleared
    /// first (else the line would rise at once, at no blank), then our
    /// bit enabled and read back. The frames slept through are not
    /// blanks missed: the next interrupt counts from itself
    /// (`last_count` forgotten), and the lost-interrupt clock starts
    /// now. False: INTEN did not take the write.
    pub fn wake(v: *Vblank, pv: anytype, now_ms: u64) bool {
        if (!v.on or !v.asleep) return true;
        pv.wr(pv_intstat, pv_vblank_bit);
        pv.wr(pv_inten, pv_vblank_bit);
        v.asleep = false;
        v.last_count = null;
        v.last_ms = now_ms;
        return pv.rd(pv_inten) == pv_vblank_bit;
    }

    /// `stat`: INTSTAT as read.
    pub const Seen = struct { ours: bool, moved: u32 = 0, stat: u32 = 0 };

    /// An interrupt: INTSTAT read and our bit, only it, cleared by
    /// writing it; counted with where the HVS was (its frame counter
    /// and the line it composed). The caller acks the line after.
    pub fn at(v: *Vblank, pv: anytype, count: u32, line: u32, now_ms: u64) Seen {
        const st = pv.rd(pv_intstat);
        if (st & pv_vblank_bit == 0) {
            v.s.not_ours +|= 1;
            return .{ .ours = false, .stat = st };
        }
        pv.wr(pv_intstat, pv_vblank_bit);
        v.total += 1;
        v.s.irqs +|= 1;
        v.last_ms = now_ms;
        const moved: u32 = if (v.last_count) |lc| framesBetween(lc, count) else 1;
        v.last_count = count;
        if (moved == 0) v.s.still +|= 1 else if (moved > 1) v.s.missed +|= moved - 1;
        v.s.line_min = @min(v.s.line_min, line);
        v.s.line_max = @max(v.s.line_max, line);
        v.s.line_sum +|= line;
        return .{ .ours = true, .moved = moved, .stat = st };
    }

    /// Whether the interrupt behaved as the vertical blank over the try
    /// before the first write: `irqs` of ours and `not_ours` against
    /// the `frames` the HVS counted meanwhile. Null: it did; else why
    /// not. Lenient on a short count (the drill's stand-in for the line
    /// wakes on a 10 ms clock), strict on a storm or another source.
    pub fn verdict(irqs: u64, not_ours: u64, frames: u64) ?[]const u8 {
        if (irqs == 0) return "no interrupt came";
        if (irqs < 3) return "fewer than three interrupts came";
        if (not_ours > 2) return "the line rose without the vertical blank's bit in INTSTAT (something else on the line)";
        if (irqs > frames + 2) return "more interrupts than frames (a storm)";
        if (irqs * 2 < frames) return "fewer than half as many interrupts as frames";
        return null;
    }
};

/// The frame clock the display driver offers the compositor for a
/// present timed to the frame (`FlipReq.clock`; DESIGN, "A present timed
/// to the frame"). The driver owns the interrupt, so it owns the clock:
/// at each vertical blank's interrupt it reads the system counter (the
/// one every domain reads, `usys.cycles`, a clock and not an authority)
/// and the HVS's frame count, and from those samples this estimates when
/// the blanks come. The compositor reads the same counter, so the times
/// it is told mean the same thing to it; it never reads the HVS or the
/// pixel valve.
///
/// A sample is late by however long the interrupt took to reach the
/// driver (the kernel's dispatch, the thread's wake), never early. So
/// the blank's time is the lowest of the recent samples projected to
/// the latest frame (the least delayed is the truest), and the period
/// is taken between the least delayed samples near each end of a span,
/// once the span is long enough for their delays to be small against
/// it. A span is the run of interrupts with an unbroken frame count: it
/// starts again when the driver looked away (a marked line's pause) or
/// woke the interrupt from its sleep; the period, a property of the
/// mode, is kept across spans from the longest baseline yet.
pub const FrameClock = struct {
    /// Recent samples the blank's time is drawn from, and early ones the
    /// period is measured from.
    pub const window = 16;
    /// Samples in a span before a blank's time is offered.
    pub const ready_samples = 8;
    /// Frames of baseline before a period is trusted at all (about a
    /// second at 60 Hz: a delay of 1 ms at each end errs 33 us a frame).
    pub const period_frames = 60;

    pub const Sample = struct { f: u64, t: u64 };

    /// Samples in this span; the frame index of the last (from 0 at the
    /// span's first sample) and its time.
    n: u64 = 0,
    f_now: u64 = 0,
    t0: u64 = 0,
    t_last: u64 = 0,
    early: [window]Sample = undefined,
    early_n: u32 = 0,
    late: [window]Sample = undefined,
    late_n: u64 = 0,
    /// Counter ticks a frame (0: not known yet) and the baseline in
    /// frames it was measured over.
    period: u64 = 0,
    period_base: u64 = 0,
    /// The frame (this span's index) at which the last buffer flip was
    /// seen taken, if in this span.
    taken_f: ?u64 = null,
    /// Spans started (for the driver's line).
    spans: u32 = 0,
    /// The handling delay above the estimate, a sample at a time
    /// (counter ticks), since the driver's last line.
    late_sum: u64 = 0,
    late_max: u64 = 0,
    late_count: u32 = 0,

    /// A new span: the frame count was broken (a pause, or a wake).
    pub fn restart(c: *FrameClock) void {
        c.n = 0;
        c.f_now = 0;
        c.early_n = 0;
        c.late_n = 0;
        c.taken_f = null;
    }

    /// An interrupt at counter time `t`, the HVS's frame counter
    /// `moved` frames on from the last (`Vblank.Seen.moved`; the first
    /// of a span says 1). A counter that did not move places nothing.
    pub fn sample(c: *FrameClock, t: u64, moved: u32) void {
        if (moved == 0) return;
        if (c.n == 0) {
            c.f_now = 0;
            c.t0 = t;
            c.spans +|= 1;
        } else {
            if (t < c.t_last) return;
            c.f_now += moved;
        }
        // The delay above the estimate before this one counts (stats).
        if (c.latest()) |est| {
            const want = est + (c.f_now - c.lastF()) * c.period;
            const d = t -| want;
            c.late_sum +|= d;
            c.late_max = @max(c.late_max, d);
            c.late_count +|= 1;
        }
        const s: Sample = .{ .f = c.f_now, .t = t };
        if (c.early_n < window) {
            c.early[c.early_n] = s;
            c.early_n += 1;
        }
        c.late[c.late_n % window] = s;
        c.late_n += 1;
        c.n += 1;
        c.t_last = t;
        c.refine();
    }

    fn lastF(c: *const FrameClock) u64 {
        return c.late[(c.late_n - 1) % window].f;
    }

    /// The sample of `set` lowest against a line of slope `p` from the
    /// span's start.
    fn lowest(c: *const FrameClock, set: []const Sample, p: u64) Sample {
        var best = set[0];
        var best_r: i64 = std.math.maxInt(i64);
        for (set) |s| {
            const r: i64 = @as(i64, @intCast(s.t - c.t0)) - @as(i64, @intCast(s.f * p));
            if (r < best_r) {
                best_r = r;
                best = s;
            }
        }
        return best;
    }

    fn lateSlice(c: *const FrameClock) []const Sample {
        return c.late[0..@min(c.late_n, window)];
    }

    /// The period, measured again once this span is longer than the
    /// baseline it was last measured over: the least delayed sample of
    /// the span's first `window` and of its last, found against a first
    /// guess (the span's ends), then again against the period they give.
    fn refine(c: *FrameClock) void {
        if (c.f_now < period_frames or c.f_now <= c.period_base) return;
        var p = (c.t_last - c.t0) / c.f_now;
        var base: u64 = 0;
        for (0..2) |_| {
            const a = c.lowest(c.early[0..c.early_n], p);
            const b = c.lowest(c.lateSlice(), p);
            if (b.f <= a.f or b.t <= a.t) return;
            p = (b.t - a.t) / (b.f - a.f);
            base = b.f - a.f;
        }
        if (base < period_frames or p == 0) return;
        c.period = p;
        c.period_base = c.f_now;
    }

    /// The latest frame's blank (counter ticks), estimated: the lowest
    /// of the recent samples, each projected to that frame. Null until
    /// the period is known and the span has `ready_samples`.
    pub fn latest(c: *const FrameClock) ?u64 {
        if (c.period == 0 or c.n < ready_samples) return null;
        var best: u64 = std.math.maxInt(u64);
        for (c.lateSlice()) |s| best = @min(best, s.t + (c.lastF() - s.f) * c.period);
        return best;
    }

    /// The blank of this span's frame `f` (counter ticks), estimated.
    pub fn at(c: *const FrameClock, f: u64) ?u64 {
        const l = c.latest() orelse return null;
        const last = c.lastF();
        return if (f <= last) l -| (last - f) * c.period else l + (f - last) * c.period;
    }

    /// The flip seen taken at the latest interrupt.
    pub fn markTaken(c: *FrameClock) void {
        if (c.n != 0) c.taken_f = c.f_now;
    }

    /// When the frame the last buffer flip was taken at began, as this
    /// clock has it (0: not in this span).
    pub fn takenAt(c: *const FrameClock) u64 {
        const f = c.taken_f orelse return 0;
        return c.at(f) orelse 0;
    }

    /// Fresh: the last interrupt came within `frames` periods of `now`
    /// (the interrupt runs; asleep, or stopped, it is not).
    pub fn fresh(c: *const FrameClock, now: u64, frames: u64) bool {
        if (c.period == 0 or c.n == 0) return false;
        return now -| c.t_last <= frames * c.period;
    }
};

/// What the interrupt's sleep came to since the driver's last line
/// (the display driver's arg bit 13; DESIGN, "The interrupt sleeps").
pub const SleepStats = struct {
    spells: u32 = 0,
    slept_ms: u64 = 0,
    by_flip: u32 = 0,
    by_ptr: u32 = 0,
    by_clock: u32 = 0,
    /// The first buffer flip after each wake, seen taken at the 1st,
    /// 2nd, 3rd or later vertical blank after its `lptrs` write.
    first_after: [3]u32 = @splat(0),

    /// "N spells begun in S.s s, asleep A.a s in those that ended;
    /// woken F/P/C (by a flip, the pointer, a clock ask); the first flip
    /// after a wake seen at the 1st/2nd/3rd+ vertical blank a/b/c".
    /// Short: under 256 bytes.
    pub fn write(s: *const SleepStats, out: *std.Io.Writer, span_ms: u64) void {
        out.print("{d} spells begun in {d}.{d} s, asleep {d}.{d} s in those that ended; woken {d}/{d}/{d} (by a flip, the pointer, a clock ask); the first flip after a wake seen at the 1st/2nd/3rd+ vertical blank {d}/{d}/{d}", .{
            s.spells, span_ms / 1000, span_ms % 1000 / 100, s.slept_ms / 1000, s.slept_ms % 1000 / 100, s.by_flip, s.by_ptr, s.by_clock, s.first_after[0], s.first_after[1], s.first_after[2],
        }) catch {};
    }

    pub fn wakes(s: *const SleepStats) u32 {
        return s.by_flip +| s.by_ptr +| s.by_clock;
    }
};

// ---------------------------------------------------------------- summary

/// What the display probe answers its caller, besides the log: the
/// first running channel's first plane, the mode its pixel valve
/// sends, the refresh counted, and the monitor's preferred mode.
/// What the probe was asked for (`call (dial hvsprobe)? { force: true }`):
/// `force` reads the HVS although the firmware says its clock is off
/// (the firmware reports a clock as on only when an operating system
/// asked for it, and the screen may be showing a picture regardless);
/// `pixelvalve` (with `force`) reads the pixel valve behind each running
/// channel last; `mem` logs the whole display list memory as it reads
/// it (run-length compressed, `Rle`), to see what free list memory
/// holds; `watch: SECONDS` (with `force`, at most `watch_max_s`)
/// samples the whole list memory over and over for that long and logs
/// every word that changed (`Watch`), read-only. Read from the call's
/// data literal by hand: the probe carries no interpreter. Anything
/// else is ignored.
pub const Options = struct {
    force: bool = false,
    pixelvalve: bool = false,
    mem: bool = false,
    /// Seconds to watch the list memory; 0 for no watch.
    watch: u32 = 0,

    pub const watch_max_s = 30;

    pub fn parse(text: []const u8) Options {
        const w = int(text, "watch") orelse 0;
        return .{ .force = flag(text, "force"), .pixelvalve = flag(text, "pixelvalve"), .mem = flag(text, "mem"), .watch = @min(w, watch_max_s) };
    }

    /// Where `name:` starts a key of the record (not inside a string or
    /// another name): the index just past the colon and any spaces.
    fn key(text: []const u8, name: []const u8, from: usize) ?struct { value: usize, next: usize } {
        var at: usize = from;
        while (std.mem.indexOfPos(u8, text, at, name)) |i| {
            at = i + name.len;
            if (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_' or text[i - 1] == '-' or text[i - 1] == '"')) continue;
            var j = at;
            while (j < text.len and text[j] == ' ') j += 1;
            if (j >= text.len or text[j] != ':') continue;
            j += 1;
            while (j < text.len and text[j] == ' ') j += 1;
            return .{ .value = j, .next = at };
        }
        return null;
    }

    /// `name: true` as a key of the record.
    fn flag(text: []const u8, name: []const u8) bool {
        var from: usize = 0;
        while (key(text, name, from)) |k| {
            from = k.next;
            const j = k.value;
            if (!std.mem.startsWith(u8, text[j..], "true")) continue;
            const end = j + 4;
            if (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '-')) continue;
            return true;
        }
        return false;
    }

    /// `name: N` (decimal digits) as a key of the record.
    fn int(text: []const u8, name: []const u8) ?u32 {
        var from: usize = 0;
        while (key(text, name, from)) |k| {
            from = k.next;
            var j = k.value;
            var v: u32 = 0;
            var digits: u32 = 0;
            while (j < text.len and std.ascii.isDigit(text[j]) and digits < 6) : (j += 1) {
                v = v * 10 + (text[j] - '0');
                digits += 1;
            }
            if (digits == 0) continue;
            if (j < text.len and (std.ascii.isAlphanumeric(text[j]) or text[j] == '_' or text[j] == '-' or text[j] == '.')) continue;
            return v;
        }
        return null;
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
    try std.testing.expectEqual(Options{ .force = true, .mem = true }, Options.parse("{ force: true, mem: true }"));
    try std.testing.expectEqual(Options{}, Options.parse("{ memory: true, dlmem: true }"));
    try std.testing.expectEqual(Options{ .force = true, .watch = 10 }, Options.parse("{ force: true, watch: 10 }"));
    try std.testing.expectEqual(Options{ .watch = Options.watch_max_s }, Options.parse("{ watch: 300 }"));
    try std.testing.expectEqual(Options{}, Options.parse("{ watch: true, stopwatch: 5, watch: 1.5 }"));
    try std.testing.expectEqual(Options{ .watch = 2 }, Options.parse("{watch:2}"));
}

/// How many equal words in a row `Rle` says as one run.
pub const rle_run = 4;

/// Display list memory as log lines: a run of `rle_run` or more equal
/// words as `A..B: VALUE xN` (A and B the first and last word, both
/// included), anything else eight words a line as `A: w w w ...`. One
/// line per `next`, into `out` (90 bytes is enough); null at the end.
pub const Rle = struct {
    words: []const u32,
    /// The word index of `words[0]`.
    base: u32,
    i: usize = 0,

    fn runAt(r: *const Rle, i: usize) usize {
        var j = i + 1;
        while (j < r.words.len and r.words[j] == r.words[i]) j += 1;
        return j - i;
    }

    pub fn next(r: *Rle, out: []u8) ?[]const u8 {
        if (r.i >= r.words.len) return null;
        var w: std.Io.Writer = .fixed(out);
        const i = r.i;
        const run = r.runAt(i);
        if (run >= rle_run) {
            w.print("{d}..{d}: {x:0>8} x{d}", .{ r.base + i, r.base + i + run - 1, r.words[i], run }) catch {};
            r.i += run;
            return w.buffered();
        }
        w.print("{d}:", .{r.base + i}) catch {};
        var k: usize = 0;
        while (k < 8 and r.i < r.words.len) : (k += 1) {
            if (k > 0 and r.runAt(r.i) >= rle_run) break;
            w.print(" {x:0>8}", .{r.words[r.i]}) catch {};
            r.i += 1;
        }
        return w.buffered();
    }

    /// How many lines are left: for a "N more lines not shown" note.
    pub fn remaining(r: Rle) usize {
        var c = r;
        var line: [96]u8 = undefined;
        var n: usize = 0;
        while (c.next(&line)) |_| n += 1;
        return n;
    }
};

test "list memory as lines: runs as one, the rest eight a line" {
    var words: [64]u32 = @splat(0x20000000);
    // A 33-word slot all one value: one line.
    {
        var r: Rle = .{ .words = words[0..33], .base = 2048 };
        var line: [96]u8 = undefined;
        try T.expectEqualStrings("2048..2080: 20000000 x33", r.next(&line).?);
        try T.expect(r.next(&line) == null);
    }
    // The board's element, then its end word and free memory.
    @memcpy(words[0..board.list1.len], &board.list1);
    var r: Rle = .{ .words = &words, .base = 352 };
    var line: [96]u8 = undefined;
    try T.expectEqualStrings("352: 6000c004 00000000 4000fff0 0437077f 800001c2 03332000 3f800000 00000f00", r.next(&line).?);
    try T.expectEqualStrings("360..383: b0b0b0b0 x24", r.next(&line).?);
    try T.expectEqual(@as(usize, 1), r.remaining());
    try T.expectEqualStrings("384..415: 20000000 x32", r.next(&line).?);
    try T.expect(r.next(&line) == null);
    // Short runs stay in a stretch; a long run breaks it.
    const mixed = [_]u32{ 1, 1, 1, 2, 3, 3, 4, 4, 4, 4, 5 };
    var m: Rle = .{ .words = &mixed, .base = 0 };
    try T.expectEqualStrings("0: 00000001 00000001 00000001 00000002 00000003 00000003", m.next(&line).?);
    try T.expectEqualStrings("6..9: 00000004 x4", m.next(&line).?);
    try T.expectEqualStrings("10: 00000005", m.next(&line).?);
    try T.expect(m.next(&line) == null);
}

/// The word of a plane element the HVS writes back as it composes
/// (position 3, "Context.  Written by the HVS.": vc4_plane.c's gen 4/5
/// element, and the same word, after position 2, in vc6_plane_mode_set):
/// 4 words in for an unscaled plane, 5 for a scaled one.
pub fn contextWord(p: Plane) u32 {
    return p.at + @as(u32, if (p.unity) 4 else 5);
}

/// What vc4 writes into the context word when it builds an element
/// (vc4_plane.c, `vc4_dlist_write(vc4_state, 0xc0c0c0c0)` after
/// position 2), and what the firmware's spare list holds there.
pub const context_placeholder: u32 = 0xc0c0c0c0;

/// A watch of the display list memory: whole samples taken one after
/// another, each word that differs from the sample before it recorded
/// (word, old, new, ms since the start) and, when the watch reads the
/// memory itself (`sample`), read twice more at once (`retry_gap_reads`
/// apart) and classified
/// (`Kind`): a read that came back different once and then as before
/// (a transient read), a change that stayed (a write), or a word still
/// moving as it was read. The first `full_max` differences outside the
/// quiet words (`full_per_word` at most of one word) are kept whole,
/// sample 1's first `first_max` against sample 0 too, and every word
/// that differed is counted with its values by kind and the intervals
/// between its differences (the first `per_max` words; the rest
/// counted). "Quiet" words (the context words
/// of the lists being run, which the HVS rewrites every frame) are
/// counted but kept out of the list of differences and of the timing of
/// the rest. Every counter saturates and every table is bounded: a
/// memory that reads differently everywhere at every sample is counted,
/// not a crash (the board's first watch, 2026-12-11, died of a 16-bit
/// counter at its 65536th sample). The driver (during a trial) and the
/// probe (`watchLoop`) read the memory through a bus and feed it here;
/// `sayEarly` and `report` write the lines.
pub const Watch = struct {
    pub const full_max = 40;
    pub const full_per_word = 3;
    pub const per_max = 64;
    pub const per_lines_max = 48;
    pub const quiet_max = 32;
    pub const first_max = 16;
    /// Intervals between samples with a change, by the millisecond, up
    /// to a second (the last bucket is "longer").
    pub const hist_len = 1001;
    /// The first lines are said this far in (`earlyDue`).
    pub const early_ms = 1000;
    /// The most a line of the report holds after its prefix: a log line
    /// is 256 bytes.
    pub const line_max = 250;

    /// How a word that read differently read on the two reads made at
    /// once after it.
    pub const Kind = enum(u2) {
        /// Both as before: that one read was off.
        transient,
        /// Both as the new value: written, and it stayed.
        lasting,
        /// Anything else: still changing as it was read.
        moving,

        pub fn word(k: Kind) []const u8 {
            return switch (k) {
                .transient => "once",
                .lasting => "stayed",
                .moving => "moving",
            };
        }
    };

    pub fn classify(old: u32, new: u32, again: [2]u32) Kind {
        if (again[0] == old and again[1] == old) return .transient;
        if (again[0] == new and again[1] == new) return .lasting;
        return .moving;
    }

    pub const Change = struct { word: u32, old: u32, new: u32, ms: u32, kind: Kind = .lasting, again: [2]u32 = .{ 0, 0 } };

    /// Up to four distinct values.
    pub const Vals = struct {
        v: [4]u32 = undefined,
        n: u8 = 0,
        more: bool = false,

        fn add(s: *Vals, x: u32) void {
            for (s.v[0..s.n]) |y| if (y == x) return;
            if (s.n == s.v.len) {
                s.more = true;
                return;
            }
            s.v[s.n] = x;
            s.n += 1;
        }

        fn write(s: *const Vals, out: *std.Io.Writer) void {
            for (s.v[0..s.n]) |x| out.print(" {x:0>8}", .{x}) catch {};
            if (s.more) out.writeAll(" ...") catch {};
        }
    };

    pub const Per = struct {
        word: u32,
        quiet: bool,
        /// The value before its first difference.
        old: u32,
        count: u32 = 0,
        by: [3]u32 = .{ 0, 0, 0 },
        first_ms: u32 = 0,
        last_ms: u32 = 0,
        min_iv: u32 = std.math.maxInt(u32),
        max_iv: u32 = 0,
        /// By kind: the value read once (transient), the value it
        /// changed to (lasting), the value read first (moving).
        vals: [3]Vals = .{ .{}, .{}, .{} },
    };

    start_ms: u64,
    samples: u32 = 0,
    last_sample_ms: u32 = 0,
    max_gap_ms: u32 = 0,
    quiet: [quiet_max]u32 = undefined,
    nquiet: usize = 0,
    full: [full_max]Change = undefined,
    nfull: usize = 0,
    per: [per_max]Per = undefined,
    nper: usize = 0,
    /// Differences in words that did not fit in `per`.
    unlisted: u32 = 0,
    /// Every difference seen, and those in the quiet words.
    diffs: u32 = 0,
    quiet_diffs: u32 = 0,
    /// By kind, outside the quiet words and in them.
    kinds: [3]u32 = .{ 0, 0, 0 },
    quiet_kinds: [3]u32 = .{ 0, 0, 0 },
    /// Every word that differed, as a bit.
    seen: [max_mem_words / 64]u64 = @splat(0),
    /// Sample 1 against sample 0: how many words, by kind, the first
    /// `first_max` whole, and when.
    first: [first_max]Change = undefined,
    nfirst: usize = 0,
    first_words: u32 = 0,
    first_kinds: [3]u32 = .{ 0, 0, 0 },
    first_gap_ms: u32 = 0,
    early_said: bool = false,
    /// Samples with a change outside the quiet words that was not a
    /// transient read, and the intervals between them.
    events: u32 = 0,
    last_event_ms: ?u32 = null,
    hist: [hist_len]u32 = @splat(0),
    /// The transient reads by value, and every read made (the rate).
    mis: Misreads = .{},
    /// The sample being taken.
    now_ms: u32 = 0,
    index: u32 = 0,
    loud_here: bool = false,

    pub fn init(start_ms: u64) Watch {
        return .{ .start_ms = start_ms };
    }

    pub fn addQuiet(w: *Watch, word: u32) void {
        for (w.quiet[0..w.nquiet]) |q| if (q == word) return;
        if (w.nquiet == quiet_max) return;
        w.quiet[w.nquiet] = word;
        w.nquiet += 1;
    }

    fn isQuiet(w: *const Watch, word: u32) bool {
        for (w.quiet[0..w.nquiet]) |q| if (q == word) return true;
        return false;
    }

    /// The changes outside the quiet words that were not transient
    /// reads: what the hand-over compares before and after.
    pub fn loud(w: *const Watch) u32 {
        return w.kinds[@intFromEnum(Kind.lasting)] +| w.kinds[@intFromEnum(Kind.moving)];
    }

    /// The reads outside the quiet words that came back different once.
    pub fn transients(w: *const Watch) u32 {
        return w.kinds[@intFromEnum(Kind.transient)];
    }

    pub fn distinct(w: *const Watch) u32 {
        var n: u32 = 0;
        for (w.seen) |b| n += @popCount(b);
        return n;
    }

    fn msOf(w: *const Watch, now_ms: u64) u32 {
        return @intCast(@min(now_ms -| w.start_ms, std.math.maxInt(u32)));
    }

    fn begin(w: *Watch, now_ms: u64) void {
        const ms = w.msOf(now_ms);
        w.index = w.samples;
        if (w.samples > 0) w.max_gap_ms = @max(w.max_gap_ms, ms -| w.last_sample_ms);
        if (w.samples == 1) w.first_gap_ms = ms -| w.last_sample_ms;
        w.samples +|= 1;
        w.last_sample_ms = ms;
        w.now_ms = ms;
        w.loud_here = false;
    }

    fn end(w: *Watch) void {
        if (!w.loud_here) return;
        const ms = w.now_ms;
        if (w.last_event_ms) |le| {
            const b = &w.hist[@min(ms -| le, hist_len - 1)];
            b.* +|= 1;
        }
        w.last_event_ms = ms;
        w.events +|= 1;
    }

    /// Word `i` read `new` where the sample before had `old`, and then
    /// `again` on the two reads made at once after.
    fn note(w: *Watch, i: usize, old: u32, new: u32, again: [2]u32) void {
        if (i >= max_mem_words) return;
        const word: u32 = @intCast(i);
        const ms = w.now_ms;
        const kind = classify(old, new, again);
        const k = @intFromEnum(kind);
        const quiet = w.isQuiet(word);
        w.diffs +|= 1;
        w.seen[i / 64] |= @as(u64, 1) << @intCast(i % 64);
        const c: Change = .{ .word = word, .old = old, .new = new, .ms = ms, .kind = kind, .again = again };
        if (w.index == 1) {
            w.first_words +|= 1;
            w.first_kinds[k] +|= 1;
            if (w.nfirst < first_max) {
                w.first[w.nfirst] = c;
                w.nfirst += 1;
            }
        }
        const per = w.perFor(word, quiet, old);
        if (quiet) {
            w.quiet_diffs +|= 1;
            w.quiet_kinds[k] +|= 1;
        } else {
            w.kinds[k] +|= 1;
            if (kind != .transient) w.loud_here = true;
            // At most `full_per_word` of one word, so a word that moves
            // at every sample does not fill the list alone.
            const few = if (per) |p| p.count < full_per_word else false;
            if (few and w.nfull < full_max) {
                w.full[w.nfull] = c;
                w.nfull += 1;
            }
        }
        if (kind == .transient) w.mis.add(new);
        const p = per orelse {
            w.unlisted +|= 1;
            return;
        };
        if (p.count == 0) p.first_ms = ms else {
            const iv = ms -| p.last_ms;
            p.min_iv = @min(p.min_iv, iv);
            p.max_iv = @max(p.max_iv, iv);
        }
        p.count +|= 1;
        p.by[k] +|= 1;
        p.last_ms = ms;
        p.vals[k].add(new);
    }

    fn perFor(w: *Watch, word: u32, quiet: bool, old: u32) ?*Per {
        for (w.per[0..w.nper]) |*p| if (p.word == word) return p;
        if (w.nper == per_max) return null;
        w.per[w.nper] = .{ .word = word, .quiet = quiet, .old = old };
        w.nper += 1;
        return &w.per[w.nper - 1];
    }

    /// One sample, `cur`, against the one before it, `prev` (word 0 of
    /// both is list memory word 0), taken at `now_ms`, both already
    /// read: nothing is read again, so every difference counts as one
    /// that stayed.
    pub fn feed(w: *Watch, prev: []const u32, cur: []const u32, now_ms: u64) void {
        w.begin(now_ms);
        const n = @min(prev.len, cur.len, max_mem_words);
        w.mis.reads +|= n;
        for (0..n) |i| {
            if (prev[i] != cur[i]) w.note(i, prev[i], cur[i], .{ cur[i], cur[i] });
        }
        w.end();
    }

    /// Sample 0: the memory read into `buf` through `bus` (`rd(off)`),
    /// each word until three spaced reads agree (`readSettled`), so a
    /// misread is not taken as the baseline.
    pub fn baseline(w: *Watch, bus: anytype, buf: []u32, now_ms: u64) void {
        w.begin(now_ms);
        for (buf, 0..) |*x, i| {
            const r = readSettled(bus, memOffOf(i));
            w.mis.reads +|= r.reads;
            x.* = r.value;
        }
    }

    /// One sample read through `bus` into `cur` and set against `prev`.
    /// A word that reads differently is read twice more at once and
    /// classified; `cur` keeps the re-reads' value when they agree (and
    /// else the word read until two reads agree), so a transient read
    /// is not counted again as a change back.
    pub fn sample(w: *Watch, bus: anytype, prev: []const u32, cur: []u32, now_ms: u64) void {
        w.begin(now_ms);
        const n = @min(prev.len, cur.len, max_mem_words);
        w.mis.reads +|= n;
        for (0..n) |i| {
            const off = memOffOf(i);
            const v = bus.rd(off);
            if (v == prev[i]) {
                cur[i] = v;
                continue;
            }
            retryGap(bus);
            const a = bus.rd(off);
            retryGap(bus);
            const b = bus.rd(off);
            w.mis.reads +|= 2;
            w.note(i, prev[i], v, .{ a, b });
            if (a == b) cur[i] = b else {
                const r = readSettled(bus, off);
                w.mis.reads +|= r.reads;
                cur[i] = r.value;
            }
        }
        w.end();
    }

    /// Time for the first lines (once, `early_ms` in).
    pub fn earlyDue(w: *const Watch, now_ms: u64) bool {
        return !w.early_said and w.samples >= 2 and now_ms -| w.start_ms >= early_ms;
    }

    fn rate(w: *const Watch) u64 {
        const span = w.last_sample_ms;
        return if (span == 0) 0 else @as(u64, w.samples) * 1000 / span;
    }

    /// A line of at most `line_max` bytes after the prefix, said.
    fn emit(sayer: anytype, comptime prefix: []const u8, out: *std.Io.Writer) void {
        sayer.say(prefix ++ "{s}", .{out.buffered()});
    }

    /// Pieces packed into lines, a head on the first.
    fn Packer(comptime prefix: []const u8) type {
        return struct {
            const cap = line_max -| prefix.len;
            buf: [line_max]u8 = undefined,
            out: std.Io.Writer = undefined,
            started: bool = false,

            const P = @This();
            fn start(p: *P, sayer: anytype, comptime fmt: []const u8, args: anytype) void {
                _ = sayer;
                p.out = .fixed(p.buf[0..cap]);
                p.out.print(fmt, args) catch {};
                p.started = true;
            }
            fn add(p: *P, sayer: anytype, text: []const u8) void {
                if (p.out.end + text.len > cap) {
                    emit(sayer, prefix, &p.out);
                    p.out = .fixed(p.buf[0..cap]);
                    p.out.writeAll(":  ") catch {};
                }
                p.out.writeAll(text) catch {};
            }
            fn done(p: *P, sayer: anytype) void {
                if (p.started) emit(sayer, prefix, &p.out);
                p.started = false;
            }
        };
    }

    fn piece(buf: []u8, c: Change, quiet: bool) []const u8 {
        var out: std.Io.Writer = .fixed(buf);
        out.print(" {d}{s} {x:0>8}->{x:0>8} @{d} {s}", .{ c.word, if (quiet) "(ctx)" else "", c.old, c.new, c.ms, c.kind.word() }) catch {};
        if (c.kind == .moving) out.print(" ({x:0>8} {x:0>8})", .{ c.again[0], c.again[1] }) catch {};
        out.writeAll(";") catch {};
        return out.buffered();
    }

    /// The first lines, a second in: how fast it samples, how sample 1
    /// differed from sample 0 and its first differences whole, and the
    /// counts so far. Said once; `report` says them if they were not.
    pub fn sayEarly(w: *Watch, sayer: anytype, comptime prefix: []const u8) void {
        w.early_said = true;
        const t = @intFromEnum(Kind.transient);
        const l = @intFromEnum(Kind.lasting);
        const m = @intFromEnum(Kind.moving);
        if (w.samples < 2) {
            sayer.say(prefix ++ ": the first lines: only sample 0 was taken", .{});
            return;
        }
        if (w.first_words == 0) {
            sayer.say(prefix ++ ": the first {d} ms: {d} samples ({d} a second); sample 1 ({d} ms after sample 0) did not differ from it", .{ w.last_sample_ms, w.samples, w.rate(), w.first_gap_ms });
        } else {
            sayer.say(prefix ++ ": the first {d} ms: {d} samples ({d} a second); sample 1 ({d} ms after sample 0) differed from it in {d} words: {d} read once, {d} stayed, {d} moving", .{ w.last_sample_ms, w.samples, w.rate(), w.first_gap_ms, w.first_words, w.first_kinds[t], w.first_kinds[l], w.first_kinds[m] });
        }
        sayer.say(prefix ++ ": so far {d} differences in {d} words; outside the context words {d} read differently once, {d} changed and stayed, {d} still moving", .{ w.diffs, w.distinct(), w.kinds[t], w.kinds[l], w.kinds[m] });
        if (w.nfirst == 0) return;
        var p: Packer(prefix) = .{};
        p.start(sayer, ": sample 1's first {d} differing words (word old->new @ms, then on two reads at once: once, stayed, or moving):", .{w.nfirst});
        for (w.first[0..w.nfirst]) |c| {
            var tmp: [80]u8 = undefined;
            p.add(sayer, piece(&tmp, c, w.isQuiet(c.word)));
        }
        p.done(sayer);
    }

    /// Intervals between samples with a change that lie within `tol_ms`
    /// of a whole number (at least one) of frames of `frame_us`; and how
    /// many intervals there were.
    pub fn atFrameRate(w: *const Watch, frame_us: u64, tol_ms: u64) struct { near: u32, all: u32 } {
        var near: u32 = 0;
        var all: u32 = 0;
        for (w.hist, 0..) |c, ms| {
            if (c == 0) continue;
            all +|= c;
            if (frame_us == 0 or ms == hist_len - 1) continue;
            const us: u64 = @as(u64, ms) * 1000;
            const k = (us + frame_us / 2) / frame_us;
            if (k == 0) continue;
            const off = if (us > k * frame_us) us - k * frame_us else k * frame_us - us;
            if (off <= tol_ms * 1000) near +|= c;
        }
        return .{ .near = near, .all = all };
    }

    fn perLine(p: *const Per, sayer: anytype, comptime prefix: []const u8) void {
        var buf: [line_max]u8 = undefined;
        var out: std.Io.Writer = .fixed(buf[0..line_max -| prefix.len]);
        const t = p.by[@intFromEnum(Kind.transient)];
        const l = p.by[@intFromEnum(Kind.lasting)];
        const m = p.by[@intFromEnum(Kind.moving)];
        const verdict = if (t == p.count) "transient reads only" else if (l == p.count) "lasting changes only" else if (m == p.count) "still moving" else "mixed";
        out.print(": word {d}{s}: was {x:0>8}; {s}:", .{ p.word, if (p.quiet) " (context)" else "", p.old, verdict }) catch {};
        if (t != 0) {
            out.print(" {d} read once as", .{t}) catch {};
            p.vals[@intFromEnum(Kind.transient)].write(&out);
            out.writeAll(", then as before;") catch {};
        }
        if (l != 0) {
            out.print(" {d} changed and stayed, to", .{l}) catch {};
            p.vals[@intFromEnum(Kind.lasting)].write(&out);
            out.writeAll(";") catch {};
        }
        if (m != 0) {
            out.print(" {d} still moving, read as", .{m}) catch {};
            p.vals[@intFromEnum(Kind.moving)].write(&out);
            out.writeAll(";") catch {};
        }
        if (p.count > 1) {
            out.print(" @{d}..@{d}, {d}..{d} ms apart", .{ p.first_ms, p.last_ms, p.min_iv, p.max_iv }) catch {};
        } else out.print(" @{d}", .{p.first_ms}) catch {};
        emit(sayer, prefix, &out);
    }

    /// The report, as `hvs: watch...` lines through `sayer.say`.
    /// `frame_us`: the channel's frame time as counted during the watch
    /// (0 if not known).
    pub fn report(w: *Watch, sayer: anytype, comptime prefix: []const u8, frame_us: u64) void {
        if (!w.early_said) w.sayEarly(sayer, prefix);
        const t = @intFromEnum(Kind.transient);
        const l = @intFromEnum(Kind.lasting);
        const m = @intFromEnum(Kind.moving);
        sayer.say(prefix ++ ": {d} samples in {d} ms ({d} a second, the longest gap {d} ms); {d} differences in {d} words, {d} of them in the {d} context words", .{ w.samples, w.last_sample_ms, w.rate(), w.max_gap_ms, w.diffs, w.distinct(), w.quiet_diffs, w.nquiet });
        sayer.say(prefix ++ ": each difference read twice more at once; outside the context words {d} read differently once (transient reads), {d} changed and stayed, {d} still moving; in them {d}/{d}/{d}", .{ w.kinds[t], w.kinds[l], w.kinds[m], w.quiet_kinds[t], w.quiet_kinds[l], w.quiet_kinds[m] });
        {
            var buf: [line_max]u8 = undefined;
            var out: std.Io.Writer = .fixed(buf[0..line_max -| prefix.len]);
            out.print(": transient reads (a read wrong, then right on both re-reads; not changes): {d} in {d} reads, {d} per million", .{ w.mis.total, w.mis.reads, w.mis.perMillion() }) catch {};
            if (w.mis.total != 0) {
                out.writeAll("; read as") catch {};
                w.mis.write(&out);
            }
            emit(sayer, prefix, &out);
        }
        const outside = w.diffs -| w.quiet_diffs;
        if (outside == 0) {
            sayer.say(prefix ++ ": no word changed outside the context words", .{});
        } else {
            if (w.loud() == 0) sayer.say(prefix ++ ": no word changed and stayed outside the context words: every difference there was a read that came back as before", .{});
            var p: Packer(prefix) = .{};
            p.start(sayer, ": the first {d} differences outside the context words (word old->new @ms how):", .{w.nfull});
            for (w.full[0..w.nfull]) |c| {
                var tmp: [80]u8 = undefined;
                p.add(sayer, piece(&tmp, c, false));
            }
            p.done(sayer);
            if (outside > w.nfull) sayer.say(prefix ++ ": ({d} more differences outside the context words, not listed one by one)", .{outside - w.nfull});
        }
        // Each word, the context words included (they are the control:
        // the HVS's own writes, at the frame rate).
        const shown = @min(w.nper, per_lines_max);
        for (w.per[0..shown]) |*p| perLine(p, sayer, prefix);
        if (w.nper > shown or w.unlisted != 0) {
            var more: u32 = w.unlisted;
            for (w.per[shown..w.nper]) |p| more +|= p.count;
            sayer.say(prefix ++ ": (and {d} more words, {d} differences, not listed one by one)", .{ w.distinct() -| @as(u32, @intCast(shown)), more });
        }
        if (w.events >= 2) {
            const fr = w.atFrameRate(frame_us, 2);
            var lo: usize = hist_len;
            var hi: usize = 0;
            for (w.hist, 0..) |c, ms| if (c != 0) {
                lo = @min(lo, ms);
                hi = @max(hi, ms);
            };
            sayer.say(prefix ++ ": the changes outside the context words (not transient) came in {d} samples, {d}..{d}{s} ms apart; {d} of the {d} intervals within 2 ms of a whole number of frames ({d}.{d:0>2} ms a frame{s})", .{ w.events, lo, hi, if (hi == hist_len - 1) "+" else "", fr.near, fr.all, frame_us / 1000, (frame_us % 1000) / 10, if (frame_us == 0) ", not counted" else "" });
        } else if (w.events == 1) sayer.say(prefix ++ ": the changes outside the context words (not transient) came in one sample", .{});
    }
};

/// A channel's frame counter, through `bus`.
fn frameCountOf(bus: anytype, g: Gen, ch: u32) u32 {
    return channel(0, 0, bus.rd(chanReg(g, ch, .status)), 0, 0).frame_count;
}

/// The probe's watch (`hvsprobe { force: true, watch: SECONDS }`): the
/// first `words` of the list memory sampled through `bus` (`rd`,
/// `nowMs`, `pause`, `say`; read-only, nothing is written) for `ms`, as
/// fast as it reads (a `pause` between samples), into `bufs` two at a
/// time; the channels' `lptrs`, `dl` and status and the counts once a
/// second, the first lines a second in, and the report at the end,
/// timed against channel `ch`'s frame counter. `w` is set up already
/// (`init`, the quiet words). Bounded whatever the memory reads.
pub fn watchLoop(bus: anytype, w: *Watch, bufs: *[2][max_mem_words]u32, words: u32, ms: u64, g: Gen, ch: u32, comptime prefix: []const u8) void {
    const n = @min(words, max_mem_words);
    const t0 = w.start_ms;
    var prev: []u32 = bufs[0][0..n];
    var cur: []u32 = bufs[1][0..n];
    w.baseline(bus, prev, t0);
    var last_count = frameCountOf(bus, g, ch);
    var frames: u64 = 0;
    var next_line = t0;
    while (true) {
        const now = bus.nowMs();
        if (now -| t0 >= ms) break;
        if (now >= next_line) {
            next_line +|= 1000;
            var regs: [2][3]u32 = undefined;
            for (0..2) |ci| {
                const c: u32 = @intCast(ci);
                regs[ci] = .{ bus.rd(chanReg(g, c, .lptrs)), bus.rd(chanReg(g, c, .dl)), bus.rd(chanReg(g, c, .status)) };
            }
            bus.say(prefix ++ " @{d}: ch0 lptrs={x} dl={x} status={x:0>8}; ch1 lptrs={x} dl={x} status={x:0>8}; {d} samples, {d} differences ({d} once, {d} stayed, {d} moving outside the context words)", .{ now -| t0, regs[0][0], regs[0][1], regs[0][2], regs[1][0], regs[1][1], regs[1][2], w.samples, w.diffs, w.kinds[0], w.kinds[1], w.kinds[2] });
        }
        if (w.earlyDue(now)) w.sayEarly(bus, prefix);
        w.sample(bus, prev, cur, now);
        const c = frameCountOf(bus, g, ch);
        frames +|= framesBetween(last_count, c);
        last_count = c;
        const tmp = prev;
        prev = cur;
        cur = tmp;
        bus.pause();
    }
    const span_us = (bus.nowMs() -| t0) *| 1000;
    const frame_us = if (frames == 0) 0 else span_us / frames;
    bus.say(prefix ++ ": channel {d} counted {d} frames ({d}.{d:0>2} ms a frame)", .{ ch, frames, frame_us / 1000, (frame_us % 1000) / 10 });
    w.report(bus, prefix, frame_us);
}

test "the watch: changes listed, words counted, context words kept apart, timing against the frame" {
    var prev: [64]u32 = @splat(0xb0b0b0b0);
    var cur = prev;
    var w = Watch.init(1000);
    w.addQuiet(4);
    w.feed(&prev, &cur, 1000);
    try T.expectEqual(@as(u32, 0), w.diffs);
    // The context word moves at every frame; word 20 is written at
    // frames 3, 4 and 6 (a list of the firmware's appearing).
    var t: u64 = 1000;
    var k: u32 = 0;
    while (k < 10) : (k += 1) {
        t += 17;
        prev = cur;
        cur[4] = 0x80000000 | k;
        if (k == 3) cur[20] = 0x20000000;
        if (k == 4) cur[20] = 0x80000000;
        if (k == 6) {
            cur[20] = 0x20000000;
            cur[21] = 0x20000000;
        }
        w.feed(&prev, &cur, t);
    }
    try T.expectEqual(@as(u32, 11), w.samples);
    try T.expectEqual(@as(u32, 10), w.quiet_diffs);
    try T.expectEqual(@as(u32, 4), w.loud());
    try T.expectEqual(@as(u32, 0), w.transients());
    try T.expectEqual(@as(u32, 3), w.distinct());
    try T.expectEqual(@as(usize, 4), w.nfull);
    try T.expectEqual(Watch.Change{ .word = 20, .old = 0xb0b0b0b0, .new = 0x20000000, .ms = 68, .kind = .lasting, .again = .{ 0x20000000, 0x20000000 } }, w.full[0]);
    try T.expectEqual(@as(u32, 3), w.events);
    // Intervals: 17 and 34 ms, both whole frames of 17 ms.
    const fr = w.atFrameRate(17_000, 2);
    try T.expectEqual(@as(u32, 2), fr.all);
    try T.expectEqual(@as(u32, 2), fr.near);
    try T.expectEqual(@as(u32, 0), w.atFrameRate(25_000, 2).near);
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.attach();
    w.report(&l.m, "hvs: watch", 16_700);
    try l.expect("hvs: watch: the first 170 ms: 11 samples (64 a second); sample 1 (17 ms after sample 0) differed from it in 1 words: 0 read once, 1 stayed, 0 moving");
    try l.expect("hvs: watch: sample 1's first 1 differing words (word old->new @ms, then on two reads at once: once, stayed, or moving): 4(ctx) b0b0b0b0->80000000 @17 stayed;");
    try l.expect("hvs: watch: 11 samples in 170 ms (64 a second, the longest gap 17 ms); 14 differences in 3 words, 10 of them in the 1 context words");
    try l.expect("hvs: watch: each difference read twice more at once; outside the context words 0 read differently once (transient reads), 4 changed and stayed, 0 still moving; in them 0/10/0");
    try l.expect("hvs: watch: the first 4 differences outside the context words (word old->new @ms how): 20 b0b0b0b0->20000000 @68 stayed; 20 20000000->80000000 @85 stayed;");
    try l.expect("hvs: watch: word 4 (context): was b0b0b0b0; lasting changes only: 10 changed and stayed, to 80000000 80000001 80000002 80000003 ...; @17..@170, 17..17 ms apart");
    try l.expect("hvs: watch: word 20: was b0b0b0b0; lasting changes only: 3 changed and stayed, to 20000000 80000000; @68..@119, 17..34 ms apart");
    try l.expect("hvs: watch: word 21: was b0b0b0b0; lasting changes only: 1 changed and stayed, to 20000000; @119");
    try l.expect("hvs: watch: the changes outside the context words (not transient) came in 3 samples, 17..34 ms apart; 2 of the 2 intervals within 2 ms of a whole number of frames (16.70 ms a frame)");
    // Nothing but the context word: said so.
    var q = Watch.init(0);
    q.addQuiet(4);
    prev = cur;
    cur[4] +%= 1;
    q.feed(&prev, &prev, 0);
    q.feed(&prev, &cur, 17);
    var l2 = Logged.init(Model.fromBoard());
    defer l2.deinit();
    l2.attach();
    q.report(&l2.m, "hvs: watch", 0);
    try l2.expect("hvs: watch: no word changed outside the context words");
}

test "the watch is capped: a storm of changes is counted, not listed, and lines stay short" {
    var prev: [max_mem_words]u32 = @splat(0);
    var cur = prev;
    var w = Watch.init(0);
    var t: u64 = 0;
    w.feed(&prev, &prev, 0);
    for (0..5) |s| {
        prev = cur;
        for (0..200) |i| cur[1000 + i] = @intCast(s + 1);
        t += 2;
        w.feed(&prev, &cur, t);
    }
    try T.expectEqual(@as(u32, 1000), w.diffs);
    try T.expectEqual(@as(usize, Watch.full_max), w.nfull);
    try T.expectEqual(@as(usize, Watch.per_max), w.nper);
    try T.expectEqual(@as(u32, (200 - Watch.per_max) * 5), w.unlisted);
    try T.expectEqual(@as(u32, 200), w.distinct());
    try T.expectEqual(@as(u32, 200), w.first_words);
    try T.expectEqual(@as(usize, Watch.first_max), w.nfirst);
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.attach();
    const prefix = "hvs: watch during the trial (cut short by the revert)";
    w.report(&l.m, prefix, 16_700);
    try l.expect(prefix ++ ": (960 more differences outside the context words, not listed one by one)");
    try l.expect(prefix ++ ": (and 152 more words, 760 differences, not listed one by one)");
    try T.expectEqual(@as(usize, Watch.per_lines_max), std.mem.count(u8, l.lines.items, prefix ++ ": word "));
    var it = std.mem.splitScalar(u8, l.lines.items, '\n');
    while (it.next()) |ln| try T.expect(ln.len <= 256);
}

test "the watch survives a memory that differs at every sample, many samples a millisecond (the board's first watch died of it)" {
    // The board, 2026-12-11: about 1.17 million differences a second,
    // and the probe dead 2.6 s in. Every word that differs at every
    // sample, samples 25 a millisecond: the 16-bit interval bucket for
    // 0 ms overflowed at its 65536th sample.
    var a: [64]u32 = @splat(0xb0b0b0b0);
    var b = a;
    var w = Watch.init(0);
    w.feed(&a, &a, 0);
    var s: u32 = 1;
    while (s < 70_000) : (s += 1) {
        for (0..45) |k| b[10 + k] = a[10 + k] +% 1;
        w.feed(&a, &b, s / 25);
        a = b;
    }
    try T.expectEqual(@as(u32, 70_000), w.samples);
    try T.expectEqual(@as(u32, 69_999 * 45), w.diffs);
    try T.expectEqual(@as(u32, 69_999), w.events);
    try T.expect(w.hist[0] > 65_535);
    // Counters saturate rather than overflow.
    w.diffs = std.math.maxInt(u32);
    w.kinds[1] = std.math.maxInt(u32);
    w.hist[0] = std.math.maxInt(u32);
    for (0..45) |k| b[10 + k] = a[10 + k] +% 1;
    w.feed(&a, &b, 3000);
    try T.expectEqual(@as(u32, std.math.maxInt(u32)), w.diffs);
    try T.expectEqual(@as(u32, std.math.maxInt(u32)), w.loud());
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.attach();
    w.report(&l.m, "hvs: watch", 16_700);
    try l.expect("hvs: watch: word 10: was b0b0b0b0; lasting changes only: 70000 changed and stayed, to b0b0b0b1 b0b0b0b2 b0b0b0b3 b0b0b0b4 ...; @0..@3000, 0..");
}

/// The model's memory as the probe reads it, with time passing as it
/// reads: `per_ms` reads a millisecond.
const Timed = struct {
    m: *Model,
    per_ms: u32,
    reads: u32 = 0,

    pub fn rd(t: *Timed, off: u32) u32 {
        t.reads += 1;
        if (t.reads % t.per_ms == 0) t.m.advance(1);
        return t.m.rd(off);
    }
    pub fn nowMs(t: *Timed) u64 {
        return t.m.now;
    }
    pub fn pause(_: *Timed) void {}
    pub fn say(t: *Timed, comptime fmt: []const u8, args: anytype) void {
        t.m.say(fmt, args);
    }
};

/// The probe's watch set up as the probe sets it up: the context word
/// of each plane of each running channel's list quiet.
fn probeWatch(m: *Model, mem: []const u32) Watch {
    var w = Watch.init(m.now);
    for (0..channels) |ci| {
        const c = channel(m.regs[chanReg(.c, @intCast(ci), .ctrl0) / 4], 0, m.regs[chanReg(.c, @intCast(ci), .status) / 4], 0, m.regs[chanReg(.c, @intCast(ci), .dl) / 4]);
        if (!c.enabled) continue;
        const wk = walk(mem, c.active);
        for (wk.planes[0..wk.n]) |p| w.addQuiet(contextWord(p));
    }
    return w;
}

test "the probe's watch over the board's memory: only the context word moves, and only it is reported" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.attach();
    l.m.fault.live_context = true;
    const n: u32 = 1024;
    var w = probeWatch(&l.m, &l.m.mem);
    try T.expectEqual(@as(usize, 1), w.nquiet);
    try T.expectEqual(board.list1_at + 4, w.quiet[0]);
    var bus: Timed = .{ .m = &l.m, .per_ms = n * 10 };
    var bufs: [2][max_mem_words]u32 = undefined;
    watchLoop(&bus, &w, &bufs, n, 1500, .c, 1, "hvs: watch");
    // About ten samples a millisecond (each a little more than 1024
    // reads), every one compared against the one before.
    try T.expect(w.samples > 14_000 and w.samples < 15_100);
    try T.expectEqual(@as(u32, 1), w.distinct());
    try T.expectEqual(@as(u32, 0), w.diffs - w.quiet_diffs);
    try T.expectEqual(w.quiet_diffs, w.quiet_kinds[@intFromEnum(Watch.Kind.lasting)]);
    // One difference a frame (16 ms in the model).
    try T.expect(w.quiet_diffs >= 92 and w.quiet_diffs <= 94);
    // Sample 0 reads each word until three spaced reads agree: 3 ms.
    try l.expect("hvs: watch @3: ch0 lptrs=20 dl=20 status=");
    try l.expect("hvs: watch @1000: ");
    try l.expect("hvs: watch: the first ");
    try l.expect("did not differ from it");
    try l.expect("hvs: watch: so far 62 differences in 1 words; outside the context words 0 read differently once, 0 changed and stayed, 0 still moving");
    try l.expect("hvs: watch: no word changed outside the context words");
    try l.expect("hvs: watch: word 356 (context): was ");
    try T.expectEqual(@as(usize, 1), std.mem.count(u8, l.lines.items, "hvs: watch: word "));
}

test "the probe's watch tells a read that came back different once from a change that stayed and a word still moving" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.attach();
    // Word 45 reads 20000000 once in every 3000 reads of it (the board's
    // second trial saw 45 b0b0b0b0->20000000); word 3000 is written
    // 20000000 at frame 10 and stays; word 700 reads differently every
    // time (a counter, as a word the HVS rewrote every line would).
    l.m.fault.flaky = .{ .word = 45, .value = 0x20000000, .every = 3000 };
    l.m.addStray(.{ .word = 3000, .value = 0x20000000, .at_frame = 10 });
    l.m.fault.counting_word = 700;
    const n: u32 = 4096;
    var w = probeWatch(&l.m, &l.m.mem);
    var bus: Timed = .{ .m = &l.m, .per_ms = n * 4 };
    var bufs: [2][max_mem_words]u32 = undefined;
    watchLoop(&bus, &w, &bufs, n, 2000, .c, 1, "hvs: watch");
    const t = @intFromEnum(Watch.Kind.transient);
    const ls = @intFromEnum(Watch.Kind.lasting);
    const mv = @intFromEnum(Watch.Kind.moving);
    try T.expectEqual(@as(u32, 3), w.distinct());
    try T.expect(w.kinds[t] >= 2);
    try T.expectEqual(@as(u32, 1), w.kinds[ls]);
    try T.expectEqual(w.samples - 1, w.kinds[mv]);
    // Sample 0 reads each word until three spaced reads agree (word
    // 700 never does: its ninth read, 8, is taken): 8 ms.
    try l.expect("sample 1 (8 ms after sample 0) differed from it in 1 words: 0 read once, 0 stayed, 1 moving");
    try l.expect(": 700 00000008->00000009 @8 moving (0000000a 0000000b);");
    try l.expect("hvs: watch: word 45: was b0b0b0b0; transient reads only: ");
    try l.expect(" read once as 20000000, then as before;");
    try l.expect("hvs: watch: word 3000: was b0b0b0b0; lasting changes only: 1 changed and stayed, to 20000000; @");
    try l.expect("hvs: watch: word 700: was 00000008; still moving: ");
    var it = std.mem.splitScalar(u8, l.lines.items, '\n');
    while (it.next()) |ln| try T.expect(ln.len <= 256);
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

// ================================================================ adoption
//
// Stage 2 of the display work (DESIGN, "The Pi's display controller,
// stage 2"): take over the pipeline the firmware left running instead
// of setting a mode. Everything below is pure: the driver
// (user/hvsdrv.zig) reads and writes the hardware through a `Bus`, and
// the same code runs against `Model` (a software HVS) in the host tests
// and in the QEMU drill's fake driver.
//
// A Bus is any type with
//   rd(off: u32) u32, wr(off: u32, v: u32) void   registers, and the
//                                                 display list memory
//                                                 from `dlist_start`
//   nowMs() u64, pause() void                     time, and a short wait
//   say(comptime fmt, args) void                  a line for the log
//   mark(comptime fmt, args) void                 a line the log keeper
//                                                 writes to disk before
//                                                 the next write is made

/// The display list memory's words this reads (the HVS's `cxm_size`
/// on the Pi 5 is 4096; vc4 sizes its allocator by that register).
pub const max_mem_words = 4096;
/// A plane element is copied whole; the firmware's is 32 words.
pub const max_elem = 48;
/// Where this driver writes its lists unless something runs there: past
/// the firmware's (channel 0 at word 32, channel 1 at 352 on the board,
/// a 320-word stride), well inside the 4096.
pub const lists_from: u32 = 2048;
/// One list's slot: an element and its end word, rounded up.
pub const list_slot: u32 = 64;
/// All our slots: four lists (two buffers, two formats) and two twins
/// of each (`Flipper.twinAt`).
pub const lists_words: u32 = 12 * list_slot;
/// The unified pixel memory's size, in its 256-byte units (vc4's
/// `drm_mm_init(&hvs->upm_mm, 0, 1024 * HVS_UBM_WORD_SIZE)`).
pub const upm_units: u32 = 1024;
/// The HVS takes 40-bit addresses (pointer word 0's upper 8 bits).
pub const addr_limit: u64 = 1 << 40;

pub const fmt_rgb565: u32 = 4;
pub const fmt_rgba8888: u32 = 7;
/// vc4's `pixel_order_hvs5` for both DRM_FORMAT_RGB565 (XRGB) and
/// XRGB8888 (ARGB): 2.
pub const order_argb: u32 = 2;

/// The error registers, read as one: zero when the firmware handed over.
pub const Errors = struct {
    handle_error: u32 = 0,
    /// Stepping C's bad_cob, bad_lbm, bad_upm, bad_axi; zero on D.
    bad: [4]u32 = .{ 0, 0, 0, 0 },

    pub fn any(e: Errors) bool {
        return e.handle_error != 0 or e.bad[0] != 0 or e.bad[1] != 0 or e.bad[2] != 0 or e.bad[3] != 0;
    }
    pub fn eql(a: Errors, b: Errors) bool {
        return a.handle_error == b.handle_error and std.mem.eql(u32, &a.bad, &b.bad);
    }
};

pub fn readErrors(bus: anytype, g: Gen) Errors {
    var e: Errors = .{ .handle_error = bus.rd(r_handle_error) };
    if (g == .c) {
        for (0..4) |i| e.bad[i] = bus.rd(0x224 + @as(u32, @intCast(i)) * 4);
    }
    return e;
}

pub const ChanWords = struct { ctrl0: u32 = 0, ctrl1: u32 = 0, lptrs: u32 = 0, status: u32 = 0, dl: u32 = 0 };

// ------------------------------------------------- reading list memory
//
// A single CPU read of the list memory is not to be trusted while the
// HVS runs. The board's kept trial (2026-12-11, build a9bed61) watched
// the whole memory at 92 samples a second for 20 s and saw words read,
// for one sample, as the vocabulary of the list the HVS was walking
// (20000000, 80000000, 6000c004, 6000c007; runs of seven 20000000 and
// an 80000000 at consecutive addresses, the firmware list's tail) and
// read right again at the next: about 2 reads in 1000. The reading
// (an inference): a read that coincides with the HVS's own fetch of
// list words returns the word it fetches. So a word is verified by up
// to `verify_reads` reads (right on any is right; only a word wrong on
// every read has changed), and a word read with nothing to hold it to
// is read until `settle_agree` reads in a row agree, each read apart
// from the last by `retry_gap_reads` (`readSettled`). The reads that
// came back wrong and then right are counted (`Misreads`), by the
// value seen, and said apart from real changes.
//
// Two reads made back to back are not two witnesses. The board's
// adoption of 2026-12-12 read word 483 of the firmware's list as
// 20000000 twice in a row (the snapshot's settle then read without a
// gap between its first two reads), adopted that, and the later
// verify, whose reads are spaced, read the true word on all four: one
// fetch window spans both back-to-back reads, so they misread
// together (an inference from that log). Every read of a word with no
// expected value is spaced now, three must agree, and the adopted list
// is read again (`confirm`) and a misread found there corrected.

/// Reads of a word held to an expected value: right on any of these is
/// right. At the board's 2 misreads in 1000, if independent, a word is
/// wrongly found changed once in (1/0.002)^4 = 6e10 checks.
pub const verify_reads = 4;
/// Reads of a word with no expected value: taken when this many spaced
/// reads in a row agree. Three, not two: two back-to-back reads agreed
/// on a misread on the board, and with the reads spaced a misread must
/// repeat across three fetch windows to be taken ((0.002)^3, about one
/// word in 10^8, if the spaced reads are independent).
pub const settle_agree = 3;
/// ... at most this many reads; a word whose reads never agreed so is
/// said (`agreed` false).
pub const settle_max = 9;
/// Between two reads of the same word (verify's retries, and every
/// read of a settle): this many reads of the version register. The
/// board's misreads came in runs of up to eight consecutive addresses
/// (one HVS fetch spanning several CPU reads, by the inference above),
/// so a re-read at once could land in the same fetch; these move it
/// past one.
pub const retry_gap_reads = 16;

fn retryGap(bus: anytype) void {
    for (0..retry_gap_reads) |_| _ = bus.rd(r_version);
}

pub fn memOffOf(i: usize) u32 {
    return @intCast(dlist_start + i * 4);
}

pub const Verified = struct {
    ok: bool,
    /// The first read and the last.
    first: u32,
    last: u32,
    reads: u32,
    /// The reads that were wrong before one was right (misreads, when
    /// `ok`), or every read (when not).
    wrong: [verify_reads]u32 = undefined,
    nwrong: u32 = 0,

    /// Not `ok`, and every read the same value: the word holds another
    /// value, steadily (four spaced reads agreeing).
    pub fn steady(v: *const Verified) bool {
        if (v.ok or v.nwrong == 0) return false;
        for (v.wrong[1..v.nwrong]) |x| if (x != v.wrong[0]) return false;
        return true;
    }
};

/// Read the list word at `off` until it reads `want`, at most
/// `verify_reads` times.
pub fn readVerify(bus: anytype, off: u32, want: u32) Verified {
    var v: Verified = .{ .ok = false, .first = 0, .last = 0, .reads = 0 };
    while (v.reads < verify_reads) {
        const x = bus.rd(off);
        if (v.reads == 0) v.first = x;
        v.reads += 1;
        v.last = x;
        if (x == want) {
            v.ok = true;
            return v;
        }
        v.wrong[v.nwrong] = x;
        v.nwrong += 1;
        if (v.reads < verify_reads) retryGap(bus);
    }
    return v;
}

pub const Settled = struct {
    value: u32,
    reads: u32,
    agreed: bool,

    /// Agreed on its first `settle_agree` reads: no read was off.
    pub fn atOnce(s: Settled) bool {
        return s.agreed and s.reads == settle_agree;
    }
};

/// Read the list word at `off` until `settle_agree` reads in a row
/// agree, every read `retry_gap_reads` apart, at most `settle_max`
/// reads; `agreed` false when they never did (the last read is the
/// value then). `settle_agree` reads when nothing is wrong.
pub fn readSettled(bus: anytype, off: u32) Settled {
    var val = bus.rd(off);
    var run: u32 = 1;
    var reads: u32 = 1;
    while (reads < settle_max) {
        retryGap(bus);
        const x = bus.rd(off);
        reads += 1;
        if (x == val) {
            run += 1;
            if (run == settle_agree) return .{ .value = x, .reads = reads, .agreed = true };
        } else {
            val = x;
            run = 1;
        }
    }
    return .{ .value = val, .reads = reads, .agreed = false };
}

/// Reads that came back wrong and then right: how many, in how many
/// reads, and by the value seen (the first `vals_max`; the rest
/// counted as `other`). Saturating.
pub const Misreads = struct {
    pub const vals_max = 8;
    total: u32 = 0,
    reads: u64 = 0,
    vals: [vals_max]u32 = undefined,
    counts: [vals_max]u32 = undefined,
    n: usize = 0,
    other: u32 = 0,

    pub fn add(m: *Misreads, v: u32) void {
        m.total +|= 1;
        for (m.vals[0..m.n], 0..) |x, i| if (x == v) {
            m.counts[i] +|= 1;
            return;
        };
        if (m.n == vals_max) {
            m.other +|= 1;
            return;
        }
        m.vals[m.n] = v;
        m.counts[m.n] = 1;
        m.n += 1;
    }

    pub fn perMillion(m: *const Misreads) u64 {
        return if (m.reads == 0) 0 else @as(u64, m.total) * 1_000_000 / m.reads;
    }

    /// " 20000000 x12, 80000000 x3, ..." for a log line.
    pub fn write(m: *const Misreads, out: *std.Io.Writer) void {
        for (m.vals[0..m.n], m.counts[0..m.n], 0..) |v, c, i| out.print("{s} {x:0>8} x{d}", .{ if (i == 0) "" else ",", v, c }) catch {};
        if (m.other != 0) out.print(", {d} other", .{m.other}) catch {};
    }
};

test "a word is right if any of its reads is; a word with nothing to hold it to, when two reads agree" {
    var m = Model.fromBoard();
    m.fault.glitch = .{ .every = 2 };
    // Every second list memory read is wrong: the first read here is
    // the glitch's first (read 2 of the count, so read 1 is right).
    const v = readVerify(&m, memOffOf(2048), 0xb0b0b0b0);
    try T.expect(v.ok and v.reads == 1);
    const w = readVerify(&m, memOffOf(2048), 0xb0b0b0b0);
    try T.expect(w.ok and w.reads == 2 and w.nwrong == 1);
    try T.expectEqual(@as(u32, 0x20000000), w.wrong[0]);
    // Never right: a real change.
    const x = readVerify(&m, memOffOf(2048), 0x12345678);
    try T.expect(!x.ok and x.reads == verify_reads);
    // Settled: with every second (or third) read wrong three never
    // agree in a row.
    m.fault.glitch = .{ .every = 2 };
    const st = readSettled(&m, memOffOf(352));
    try T.expect(!st.agreed and st.reads == settle_max);
    m.fault.glitch = .{ .every = 3 };
    try T.expect(!readSettled(&m, memOffOf(352)).agreed);
    m.fault.glitch = .{ .every = 4 };
    const s2 = readSettled(&m, memOffOf(352));
    try T.expect(s2.agreed and s2.value == 0x6000c004 and s2.reads == settle_agree and s2.atOnce());
    // The fourth read is wrong: the three after it agree.
    const s3 = readSettled(&m, memOffOf(352));
    try T.expect(s3.agreed and s3.value == 0x6000c004 and s3.reads == settle_agree + 1 and !s3.atOnce());
    var mr: Misreads = .{};
    for ([_]u32{ 1, 2, 1, 3, 4, 5, 6, 7, 8, 9, 10 }) |k| mr.add(k);
    mr.reads = 1_000_000;
    try T.expectEqual(@as(u64, 11), mr.perMillion());
    var buf: [200]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    mr.write(&out);
    try T.expectEqualStrings(" 00000001 x2, 00000002 x1, 00000003 x1, 00000004 x1, 00000005 x1, 00000006 x1, 00000007 x1, 00000008 x1, 2 other", out.buffered());
}

/// What adoption is decided from: the registers that matter and the
/// display list memory, read once, nothing written.
pub const Snapshot = struct {
    version: u32 = 0,
    cxm: u32 = 0,
    errors: Errors = .{},
    ch: [channels]ChanWords = @splat(.{}),
    /// List memory words whose first `settle_agree` reads did not all
    /// agree (settled on later reads), and words whose reads never
    /// agreed so in `settle_max` (the first of them in `unsettled_at`).
    late: u32 = 0,
    unsettled: u32 = 0,
    unsettled_at: u32 = 0,
};

/// Read a snapshot through `bus`, the list memory into `mem` (its first
/// `min(cxm_size, mem.len)` words, each read until `settle_agree`
/// spaced reads in a row agree, `readSettled`). Null when the stepping is unknown: then no
/// per-channel register is read at all.
pub fn snapshot(bus: anytype, mem: []u32) ?Snapshot {
    var s: Snapshot = .{ .version = bus.rd(r_version) };
    const g = gen(s.version) orelse return null;
    s.cxm = bus.rd(r_cxm_size);
    s.errors = readErrors(bus, g);
    for (0..channels) |ci| {
        const c: u32 = @intCast(ci);
        s.ch[ci] = .{
            .ctrl0 = bus.rd(chanReg(g, c, .ctrl0)),
            .ctrl1 = bus.rd(chanReg(g, c, .ctrl1)),
            .lptrs = bus.rd(chanReg(g, c, .lptrs)),
            .status = bus.rd(chanReg(g, c, .status)),
            .dl = bus.rd(chanReg(g, c, .dl)),
        };
    }
    const n = @min(memWords(s), mem.len);
    for (0..n) |i| {
        const r = readSettled(bus, memOffOf(i));
        mem[i] = r.value;
        if (!r.agreed) {
            if (s.unsettled == 0) s.unsettled_at = @intCast(i);
            s.unsettled += 1;
        } else if (!r.atOnce()) s.late += 1;
    }
    return s;
}

/// What reading the adopted list again found (`confirm`).
pub const Confirmed = union(enum) {
    ok: struct {
        a: Adopted,
        /// Words of the list whose adopted value was a misread: every
        /// later read agreed on another value, which the copy now
        /// holds. The first of them: where, as adopted, and as it is.
        corrected: u32 = 0,
        first: u32 = 0,
        was: u32 = 0,
        is: u32 = 0,
    },
    no: Why,
};

/// Corrections at most this many times before a list is taken to move.
pub const confirm_rounds = 2;

/// The adopted list read again against the snapshot it was adopted
/// from, every word from its head to its END but the context word (the
/// HVS's to write), each by `readVerify`. A word that reads otherwise
/// on all `verify_reads` reads and the same value on every one of them
/// was adopted from a misread (or written once between, which is the
/// same to the driver: the word is what it is now): `mem` takes that
/// value and the list is decided again (`adopt`) and read again. A word
/// whose later reads disagree among themselves, or a list still
/// needing corrections after `confirm_rounds`, is a list that moves:
/// declined. So is a list that, corrected, is no longer one to adopt.
pub fn confirm(bus: anytype, s: Snapshot, mem: []u32, scr: Screen, adopted: Adopted) Confirmed {
    var a = adopted;
    var corrected: u32 = 0;
    var first: u32 = 0;
    var was: u32 = 0;
    var is: u32 = 0;
    var round: u32 = 0;
    while (true) : (round += 1) {
        var here: u32 = 0;
        var i = a.head;
        while (i <= a.list_end and i < mem.len) : (i += 1) {
            if (i == a.head + a.ctx_at) continue;
            const v = readVerify(bus, memOffOf(i), mem[i]);
            if (v.ok) continue;
            if (!v.steady()) return .{ .no = Why.of("word {d} of the firmware's list read {x:0>8} at adoption, then {x:0>8} {x:0>8} {x:0>8} {x:0>8} (a list that moves)", .{ i, mem[i], v.wrong[0], v.wrong[1], v.wrong[2], v.wrong[3] }) };
            if (round == confirm_rounds) return .{ .no = Why.of("word {d} of the firmware's list read {x:0>8}, then {x:0>8}, after {d} words were corrected (a list that moves)", .{ i, mem[i], v.wrong[0], corrected }) };
            if (corrected == 0) {
                first = @intCast(i);
                was = mem[i];
                is = v.wrong[0];
            }
            mem[i] = v.wrong[0];
            corrected += 1;
            here += 1;
        }
        if (here == 0) return .{ .ok = .{ .a = a, .corrected = corrected, .first = first, .was = was, .is = is } };
        a = switch (adopt(s, mem, scr)) {
            .ok => |x| x,
            .no => |w| return .{ .no = Why.of("{d} words adopted from a misread, corrected (the first, word {d}, read {x:0>8}, is {x:0>8}); then: {s}", .{ corrected, first, was, is, w.text() }) },
        };
    }
}

pub fn memWords(s: Snapshot) u32 {
    return if (s.cxm == 0 or s.cxm > max_mem_words) max_mem_words else s.cxm;
}

/// The firmware's frame buffer, as its driver (the mailbox) reports it.
pub const Screen = struct { addr: u64, w: u32, h: u32, pitch: u32 };

/// The firmware's pipeline, taken as found.
pub const Adopted = struct {
    gen: Gen,
    channel: u32,
    /// The list's first word and the channel's `lptrs` as read: what a
    /// revert writes back.
    head: u32,
    fw_lptrs: u32,
    plane: Plane,
    /// The plane element, word for word, and the word after it (the
    /// board's is 0x20000000: not END but a disabled 32-word slot; the
    /// firmware's list runs on to an END at word 608).
    words: [max_elem]u32 = @splat(0),
    n: u32,
    term: u32,
    /// Where the firmware's list ends (its END word), and the disabled
    /// slots before it.
    list_end: u32,
    skipped: u32,
    /// Pointer word 0's index within the element.
    ptr_at: u32,
    /// The context word's index (position 3, just before pointer word
    /// 0): the HVS's to write, so `buildList` puts vc4's placeholder
    /// there and no read-back holds it to what was written.
    ctx_at: u32,
    /// The error registers at hand-over: a later change is a fault.
    errors: Errors,
    cxm: u32,
};

pub const Why = struct {
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn text(w: *const Why) []const u8 {
        return w.buf[0..w.len];
    }
    /// Cut short, not lost, when it does not fit.
    fn of(comptime fmt: []const u8, args: anytype) Why {
        var w: Why = .{};
        var out: std.Io.Writer = .fixed(&w.buf);
        out.print(fmt, args) catch {};
        w.len = out.buffered().len;
        return w;
    }
};

pub const Adoption = union(enum) { ok: Adopted, no: Why };

/// Decide whether the pipeline in `s` is exactly the one the board
/// showed (DESIGN, "What the board said"): a known stepping, no error
/// bits, one running channel whose list holds one plane, that plane the
/// firmware's frame buffer at its own size and place, linear, 5-6-5 (or
/// 8888 when the firmware was told 32 bits), and the channel running
/// the list it points at. Anything else is declined and said why: the
/// driver then touches nothing.
pub fn adopt(s: Snapshot, mem: []const u32, scr: Screen) Adoption {
    const g = gen(s.version) orelse return .{ .no = Why.of("version {x:0>8} is not a stepping this knows (0x53 C, 0x54 D)", .{s.version}) };
    if (s.errors.any()) return .{ .no = Why.of("error registers already set: handle_error={x} bad={x}/{x}/{x}/{x}", .{ s.errors.handle_error, s.errors.bad[0], s.errors.bad[1], s.errors.bad[2], s.errors.bad[3] }) };
    const words = @min(memWords(s), mem.len);
    var found: ?u32 = null;
    var others: u32 = 0;
    // Channels 0 and 1 feed the pixel valves; 2 the writeback blocks.
    for (0..2) |ci| {
        const c = channel(s.ch[ci].ctrl0, s.ch[ci].ctrl1, s.ch[ci].status, s.ch[ci].lptrs, s.ch[ci].dl);
        if (!c.enabled or !c.running()) continue;
        const wk = walk(mem[0..words], c.head);
        for (wk.planes[0..wk.n]) |p| {
            if (p.addr == scr.addr) {
                if (found != null) others += 1 else found = @intCast(ci);
                break;
            }
        }
    }
    if (others != 0) return .{ .no = Why.of("more than one channel shows the frame buffer at {x}", .{scr.addr}) };
    const ci = found orelse return .{ .no = Why.of("no running channel shows the firmware's frame buffer at {x}", .{scr.addr}) };
    const cw = s.ch[ci];
    const c = channel(cw.ctrl0, cw.ctrl1, cw.status, cw.lptrs, cw.dl);
    if (c.active != c.head) return .{ .no = Why.of("channel {d} runs the list at word {d}, but points at word {d}", .{ ci, c.active, c.head }) };
    if (c.width + 1 != scr.w or c.lines + 1 != scr.h) return .{ .no = Why.of("channel {d} composes {d}x{d}, the frame buffer is {d}x{d}", .{ ci, c.width + 1, c.lines + 1, scr.w, scr.h }) };
    if (c.interlaced) return .{ .no = Why.of("channel {d} is interlaced", .{ci}) };
    const wk = walk(mem[0..words], c.head);
    if (wk.n != 1) return .{ .no = Why.of("channel {d}'s list has {d} planes; one was expected", .{ ci, wk.n }) };
    if (wk.stop != .end) return .{ .no = Why.of("channel {d}'s list does not end with END ({s} at word {d})", .{ ci, @tagName(wk.stop), wk.stopped_at }) };
    const p = wk.planes[0];
    if (p.at != c.head) return .{ .no = Why.of("channel {d}'s list does not begin with its plane (word {d})", .{ ci, p.at }) };
    if (!p.unity) return .{ .no = Why.of("the plane is scaled ({d}x{d} shown {d}x{d})", .{ p.src_w, p.src_h, p.shown_w, p.shown_h }) };
    if (p.x != 0 or p.y != 0 or p.src_w != scr.w or p.src_h != scr.h) return .{ .no = Why.of("the plane is {d}x{d} at {d},{d}, not the whole {d}x{d} screen", .{ p.src_w, p.src_h, p.x, p.y, scr.w, scr.h }) };
    if (p.hflip or p.vflip) return .{ .no = Why.of("the plane is flipped", .{}) };
    if (p.addr_mode != 0) return .{ .no = Why.of("the plane's addressing mode is {d}, not linear", .{p.addr_mode}) };
    if (p.pitch != scr.pitch) return .{ .no = Why.of("the plane has {d} bytes a row, the frame buffer {d}", .{ p.pitch, scr.pitch }) };
    const want_fmt: u32 = if (scr.pitch == scr.w * 2) fmt_rgb565 else if (scr.pitch == scr.w * 4) fmt_rgba8888 else 0xff;
    if (p.format != want_fmt) return .{ .no = Why.of("the plane's format is {s}, the frame buffer's is {d} bytes a pixel", .{ formatName(p.format), scr.pitch / @max(scr.w, 1) }) };
    if (p.order != order_argb) return .{ .no = Why.of("the plane's pixel order is {s}", .{order_names[p.order]}) };
    if (p.next > max_elem or p.next < 8) return .{ .no = Why.of("the plane element is {d} words long", .{p.next}) };
    var a: Adopted = .{
        .gen = g,
        .channel = ci,
        .head = c.head,
        .fw_lptrs = cw.lptrs,
        .plane = p,
        .n = p.next,
        .term = mem[c.head + p.next],
        .list_end = wk.stopped_at,
        .skipped = wk.skipped,
        .ptr_at = 5, // control 0, position 0, control 2, position 2, position 3
        .ctx_at = 4,
        .errors = s.errors,
        .cxm = memWords(s),
    };
    @memcpy(a.words[0..a.n], mem[c.head..][0..a.n]);
    return .{ .ok = a };
}

/// Where this driver's lists may go: `need` words from `lists_from`,
/// clear of every running channel's list (its head, the word it runs,
/// and the extent of its walk) and inside the list memory. Null when
/// that place is taken.
pub fn freeSpace(s: Snapshot, mem: []const u32, need: u32) ?u32 {
    const words = @min(memWords(s), mem.len);
    const at = lists_from;
    if (at + need > words) return null;
    for (0..channels) |ci| {
        const c = channel(s.ch[ci].ctrl0, s.ch[ci].ctrl1, s.ch[ci].status, s.ch[ci].lptrs, s.ch[ci].dl);
        if (!c.enabled) continue;
        const wk = walk(mem[0..words], c.head);
        const lo = @min(c.head, c.active);
        const hi = @max(wk.stopped_at, @max(c.head, c.active)) + 1;
        if (lo < at + need and hi > at) return null;
    }
    return at;
}

pub const Pixels = enum(u1) {
    rgb565 = 0,
    xrgb8888 = 1,

    pub fn bytes(p: Pixels) u32 {
        return if (p == .rgb565) 2 else 4;
    }
    pub fn format(p: Pixels) u32 {
        return if (p == .rgb565) fmt_rgb565 else fmt_rgba8888;
    }
};

/// The unified pixel memory a linear plane of `pitch` bytes a row needs,
/// in 256-byte units, for pointer word 0's buffer-size field `lines`
/// (0: 2 lines, 1: 4, 2: 8, 3: 16): vc4's `vc6_upm_size`.
pub fn upmSize(pitch: u32, lines: u32) u32 {
    const words_per_line = (pitch + 62) / 32;
    const region = words_per_line * 32;
    const size = region * (@as(u32, 2) << @intCast(lines));
    return (size + 255) / 256;
}

/// The adopted element as a list for another buffer: identical but for
/// the pointer (upper bits in pointer word 0, lower in word 1), the
/// context word (vc4's placeholder, `context_placeholder`, where the
/// firmware's live list holds whatever the HVS last wrote), and for
/// `xrgb8888` the format in control word 0 and the pitch in pointer word
/// 2, and pointer word 0's pixel memory base moved down if 32 bits a
/// pixel would run past the end of that memory. Written to `out`
/// followed by END (`ctl0_end`, as vc4 ends every list:
/// vc4_hvs_atomic_flush's `writel(SCALER_CTL0_END, dlist_next)`), not
/// the word that follows the firmware's element: that is a disabled
/// 32-word slot, and a list ended by it runs on into whatever lies 32
/// words on (on the board's second trial, our next list's plane). The
/// words written, or null when the address is past the HVS's reach or
/// `out` too short.
pub fn buildList(a: Adopted, out: []u32, addr: u64, px: Pixels, pitch: u32) ?u32 {
    if (addr >= addr_limit or a.n + 1 > out.len) return null;
    if (pitch == 0 or pitch > 0x1ffff) return null;
    @memcpy(out[0..a.n], a.words[0..a.n]);
    // Control word 0: the format (bits 4..0) and order (14..13).
    out[0] = (out[0] & ~@as(u32, 0x1f | (3 << 13))) | px.format() | (order_argb << 13);
    // Pointer word 0: the upper 8 bits of the address; the pixel memory
    // fields (base 28..16, handle 14..10, lines 9..8) as the firmware
    // set them, the base moved only if the 32-bit rows need more room
    // than is left after it.
    var p0 = (out[a.ptr_at] & ~@as(u32, 0xff)) | @as(u32, @intCast((addr >> 32) & 0xff));
    const base = field(p0, 28, 16);
    const need = upmSize(pitch, field(p0, 9, 8));
    if (base + need > upm_units) {
        const moved = upm_units - need;
        p0 = (p0 & ~@as(u32, 0x1fff << 16)) | (moved << 16);
    }
    out[a.ptr_at] = p0;
    out[a.ptr_at + 1] = @truncate(addr);
    out[a.ptr_at + 2] = (out[a.ptr_at + 2] & ~@as(u32, 0x1ffff)) | pitch;
    out[a.ctx_at] = context_placeholder;
    out[a.n] = ctl0_end;
    return a.n + 1;
}

// ------------------------------------------------- the pointer's plane
//
// Display stage 3, the hardware pointer (DESIGN, "The pointer as a
// plane"): a second element after the screen's plane in every one of
// our lists, a 64x64 ARGB8888 image (premultiplied, as vc4 blends a
// plane with per-pixel alpha by default: `vc4_hvs5_get_alpha_blend_mode`
// gives ALPHA_MODE_PIPELINE | ALPHA_PREMULT on stepping C) from a small
// `dma_shm` buffer of its own, built as `vc6_plane_mode_set` builds a
// unity linear plane: control 0, position 0, control 2, position 2, the
// context word, three pointer words, and the element's own END word
// inside its size (vc4 writes `SCALER6_CTL0_END` and counts it in
// `SCALER6_CTL0_NEXT`; the walk steps past it). Its own unified pixel
// memory range (3 units of 256 bytes for 256-byte rows at two lines,
// `vc6_upm_size`) and handle, apart from the screen plane's. Partly off
// an edge, the source is clipped and the address moved to the first
// pixel shown, as vc4's `vc4_plane_setup_clipping_and_scaling` and the
// `offsets` of vc6_plane_mode_set do (the position fields are unsigned).
// Hidden: the element stays with VALID clear and its size kept, as the
// firmware leaves its disabled 32-word slots: the HVS steps over it.

pub const ptr_size: u32 = 64;

/// A plane blended by its pixels' alpha (control word 2's alpha mode
/// "pipeline", 0): the pointer's; the screen's planes are fixed alpha.
pub fn perPixelAlpha(p: Plane) bool {
    return field(p.ctl2, 31, 30) == 0;
}
pub const ptr_pitch: u32 = ptr_size * 4;
pub const ptr_words: u32 = 9;
pub const ptr_image_bytes: u32 = ptr_size * ptr_pitch;
const ctl0_unity: u32 = 1 << 15;
/// Control word 2 for a plane with per-pixel alpha, premultiplied
/// (SCALER5_CTL2_ALPHA_MODE_PIPELINE, SCALER5_CTL2_ALPHA_PREMULT), at
/// full plane alpha (0xfff in 15..4, `state->alpha >> 4`).
pub const ptr_ctl2: u32 = (1 << 29) | (0xfff << 4);

/// What the compositor asks the pointer to be: where its image's top
/// left pixel goes (may be off any edge), which of its two images, and
/// whether it is shown.
pub const Pointer = struct { x: i32 = 0, y: i32 = 0, image: u1 = 0, shown: bool = false };

/// The pointer's place on a `w` x `h` screen after clipping: the source
/// offset in its image, the size shown, the screen position; `visible`
/// false when nothing of it is on the screen (or it is hidden).
pub const PtrPlace = struct { x: u32, y: u32, sx: u32, sy: u32, w: u32, h: u32, visible: bool };

pub fn ptrPlace(p: Pointer, w: u32, h: u32) PtrPlace {
    const s: i64 = ptr_size;
    const x0: i64 = @max(@as(i64, p.x), 0);
    const y0: i64 = @max(@as(i64, p.y), 0);
    const x1: i64 = @min(@as(i64, p.x) + s, @as(i64, w));
    const y1: i64 = @min(@as(i64, p.y) + s, @as(i64, h));
    if (!p.shown or x1 <= x0 or y1 <= y0) return .{ .x = 0, .y = 0, .sx = 0, .sy = 0, .w = 1, .h = 1, .visible = false };
    return .{ .x = @intCast(x0), .y = @intCast(y0), .sx = @intCast(x0 - p.x), .sy = @intCast(y0 - p.y), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0), .visible = true };
}

/// The pointer's pixel memory: 3 units at the top of the 1024, below the
/// screen plane's range if that reaches there; its handle the one after
/// the screen plane's.
pub fn ptrUpm(main_p0: u32, main_pitch: u32) struct { base: u32, handle: u32 } {
    const need = upmSize(ptr_pitch, 0);
    const mbase = field(main_p0, 28, 16);
    const mend = mbase + upmSize(main_pitch, field(main_p0, 9, 8));
    const base = if (mend <= upm_units - need) upm_units - need else mbase -| need;
    return .{ .base = base, .handle = (field(main_p0, 14, 10) + 1) % 32 };
}

/// The pointer's element (`ptr_words` words) for a screen `w` x `h`,
/// its image at `img` (bus address), pixel memory as `ptrUpm` says.
pub fn ptrElement(out: *[ptr_words]u32, p: Pointer, img: u64, w: u32, h: u32, upm_base: u32, handle: u32) void {
    const pl = ptrPlace(p, w, h);
    const addr = img + @as(u64, pl.sy) * ptr_pitch + @as(u64, pl.sx) * 4;
    out[0] = (ptr_words << 24) | ctl0_unity | (order_argb << 13) | fmt_rgba8888 | (if (pl.visible) ctl0_valid else 0);
    out[1] = (pl.y << 16) | pl.x;
    out[2] = ptr_ctl2;
    out[3] = ((pl.h - 1) << 16) | (pl.w - 1);
    out[4] = context_placeholder;
    out[5] = (upm_base << 16) | (handle << 10) | @as(u32, @intCast((addr >> 32) & 0xff));
    out[6] = @truncate(addr);
    out[7] = ptr_pitch;
    out[8] = ctl0_end;
}

test "the pointer's element: as vc6_plane_mode_set builds a unity ARGB plane, clipped at every edge, hidden" {
    var e: [ptr_words]u32 = undefined;
    const img: u64 = 0x2c00_0000;
    ptrElement(&e, .{ .x = 100, .y = 200, .shown = true }, img, 1920, 1080, 1021, 9);
    try T.expectEqual(@as(u32, 0x4900c007), e[0]);
    try T.expectEqual(@as(u32, (200 << 16) | 100), e[1]);
    try T.expectEqual(@as(u32, 0x2000fff0), e[2]);
    try T.expectEqual(@as(u32, (63 << 16) | 63), e[3]);
    try T.expectEqual(@as(u32, (1021 << 16) | (9 << 10)), e[5]);
    try T.expectEqual(@as(u32, 0x2c00_0000), e[6]);
    try T.expectEqual(@as(u32, 256), e[7]);
    try T.expectEqual(ctl0_end, e[8]);
    // As a list: the screen's plane, then this; the walk steps past its
    // inner END to the list's.
    var lm: [64]u32 = @splat(0);
    lm[0] = 0x6000c004 & ~@as(u32, 0x3f << 24) | (8 << 24);
    lm[1] = 0;
    lm[2] = 0x4000fff0;
    lm[3] = (1079 << 16) | 1919;
    lm[4] = context_placeholder;
    lm[5] = 0x03332000;
    lm[6] = 0x2a00_0000;
    lm[7] = 7680;
    @memcpy(lm[8..17], &e);
    lm[17] = ctl0_end;
    const wk = walk(&lm, 0);
    try T.expectEqual(Walk.Stop.end, wk.stop);
    try T.expectEqual(@as(usize, 2), wk.n);
    try T.expectEqual(@as(u32, 100), wk.planes[1].x);
    try T.expectEqual(@as(u32, 64), wk.planes[1].src_w);
    // Off the right and bottom: the size shrinks.
    ptrElement(&e, .{ .x = 1900, .y = 1070, .shown = true }, img, 1920, 1080, 1021, 9);
    try T.expectEqual(@as(u32, (9 << 16) | 19), e[3]);
    try T.expectEqual(@as(u32, (1070 << 16) | 1900), e[1]);
    // Off the left and top: placed at 0, the source moved in.
    ptrElement(&e, .{ .x = -10, .y = -3, .shown = true }, img, 1920, 1080, 1021, 9);
    try T.expectEqual(@as(u32, 0), e[1]);
    try T.expectEqual(@as(u32, (60 << 16) | 53), e[3]);
    try T.expectEqual(@as(u32, 0x2c00_0000 + 3 * 256 + 10 * 4), e[6]);
    // Hidden, or wholly off: not valid, the size kept.
    ptrElement(&e, .{ .x = 5, .y = 5, .shown = false }, img, 1920, 1080, 1021, 9);
    try T.expectEqual(@as(u32, 0x0900c007), e[0]);
    ptrElement(&e, .{ .x = -64, .y = 5, .shown = true }, img, 1920, 1080, 1021, 9);
    try T.expectEqual(@as(u32, 0), e[0] & ctl0_valid);
    lm[8] = 0x0900c007;
    try T.expectEqual(@as(usize, 1), walk(&lm, 0).n);
    // Its pixel memory: at the top, clear of the screen plane's at
    // 0x333 for 32-bit rows (819 + 61 = 880); below a plane moved up.
    const u = ptrUpm(0x03332000, 7680);
    try T.expectEqual(@as(u32, 1021), u.base);
    try T.expectEqual(@as(u32, 9), u.handle);
    try T.expectEqual(@as(u32, 3), upmSize(ptr_pitch, 0));
    const hi = ptrUpm((963 << 16) | (8 << 10), 7680);
    try T.expectEqual(@as(u32, 960), hi.base);
}

// ------------------------------------------------------------ the flips

pub const Doubt = enum {
    none,
    errors,
    stalled,
    lptrs_moved,
    not_taken,
    readback,
    asked,
    client_gone,
    foreign,
    storm,
    handover,
    dma_refused,
    vblank_lost,

    pub fn text(d: Doubt) []const u8 {
        return switch (d) {
            .none => "nothing",
            .errors => "an error register changed after a write",
            .stalled => "the channel's frame counter stopped for half a second",
            .lptrs_moved => "the channel's list pointer is not the one this wrote (someone else wrote it)",
            .not_taken => "the channel did not take the new list within two frames",
            .readback => "the list memory did not read back as written (or a word rewritten in it did not stick)",
            .asked => "the compositor asked (the keep question was not answered yes, or it left the flips)",
            .client_gone => "the compositor went away while our list was shown",
            .foreign => "list memory this driver does not own changed when its first list was written (put back as it was)",
            .storm => "the lists kept changing after they were written: " ++ repair_bound_text,
            .handover => "the firmware hand-over (hvsown) did not go as it should",
            .dma_refused => "iommu@5200 refused a read by the HVS (an address no grant covers)",
            .vblank_lost => "the pixel valve's vertical blank interrupt stopped coming (it is how a flip is seen taken)",
        };
    }
};

/// A frame takes at most this long at the slowest rate this adopts (24
/// Hz); the frame counter not moving for `stall_ms` is a fault.
pub const frame_ms_max: u64 = 42;
pub const stall_ms: u64 = 500;

/// A frame at the board's 59.88 Hz, rounded up: the wait that lets the
/// HVS read its lists once between two of ours.
pub const frame_wait_ms: u64 = 17;
/// Between the two read-backs of a list just written.
pub const second_read_ms: u64 = 20;
/// The repair: a word that did not read back is written again alone
/// and read after each of these waits in turn, until it reads back.
pub const repair_waits = [_]u64{ 0, 3, frame_wait_ms, 3 };
/// The list memory outside our slots watched around the first write:
/// words 0..guard_low-1 (where list memory aliased at 2048 or 1024
/// words would land) and the adopted channel's live list.
pub const guard_low: u32 = 64;

/// The bound on repairs (a word of one of our lists found changed since
/// it was written, written again and verified): past it the try ends
/// as any doubt does. A word now and then is something to count and
/// report (the board's second trial, 2026-12-11, saw words of free list
/// memory written by something other than this driver); a stream of
/// them is not a list memory this driver can rely on.
pub const repair_window_ms: u64 = 10_000;
pub const repair_window_max: u32 = 8;
pub const repair_presents_max: u32 = 3;
pub const repair_bound_text = "more than 8 words repaired in any 10 s, or 3 presents in a row needing a repair";
/// Repairs said word for word; after these, a count every tenth.
pub const repair_said_max: u32 = 8;
/// The misreads are said at the first, then at most this often.
pub const misread_say_ms: u64 = 30_000;
/// A list read back whole is trusted for this long (`Flipper.check_period_ms`).
pub const check_period_default_ms: u64 = 1000;

/// What the flips cost, from the driver's side, since the last line:
/// flips asked, the list checks made for them (and by the periodic
/// check) and their time, the time from the `lptrs` write to the flip
/// seen taken (bounded below by the frame, above by when it was next
/// asked), the frames between flips taken (1 is every frame: smooth),
/// the questions asked, and flips that had to wait for the one before.
pub const Stats = struct {
    flips: u32 = 0,
    checks: u32 = 0,
    check_us_sum: u64 = 0,
    check_us_max: u64 = 0,
    latched: u32 = 0,
    latch_us_sum: u64 = 0,
    latch_us_max: u64 = 0,
    /// Frames between consecutive flips taken: 1, 2, 3, 4 or more.
    frames: [4]u32 = @splat(0),
    queries: u32 = 0,
    waited: u32 = 0,
    ptr_moves: u32 = 0,
    /// The vertical blank by interrupt: buffer flips seen taken at an
    /// interrupt, and at which interrupt after their `lptrs` write (the
    /// first vertical blank after it, the second, the third or later).
    at_vblank: u32 = 0,
    vb_after: [3]u32 = @splat(0),

    pub fn checkTook(s: *Stats, us: u64) void {
        s.checks +|= 1;
        s.check_us_sum +|= us;
        s.check_us_max = @max(s.check_us_max, us);
    }

    /// "N in S s; taken at frame gaps 1:a 2:b 3:c 4+:d (frames between
    /// consecutive flips taken: all 1 is every frame); checks N avg/max
    /// A/B us; lptrs to taken avg/max C/D ms; N asks (the compositor's
    /// `settle`), N waited (flips asked while one was pending)".
    pub fn write(s: *const Stats, out: *std.Io.Writer, span_ms: u64) void {
        const cavg = if (s.checks == 0) 0 else s.check_us_sum / s.checks;
        const lavg = if (s.latched == 0) 0 else s.latch_us_sum / s.latched;
        out.print("{d} flips, {d} pointer moves in {d}.{d} s; taken at frame gaps 1:{d} 2:{d} 3:{d} 4+:{d}; checks {d} avg/max {d}/{d} us; lptrs to taken avg/max {d}.{d}/{d}.{d} ms; {d} asks, {d} waited", .{
            s.flips,  s.ptr_moves, span_ms / 1000, span_ms % 1000 / 100, s.frames[0],       s.frames[1],           s.frames[2],                 s.frames[3],
            s.checks, cavg,        s.check_us_max, lavg / 1000,          lavg % 1000 / 100, s.latch_us_max / 1000, s.latch_us_max % 1000 / 100, s.queries,
            s.waited,
        }) catch {};
    }
};

/// How a list is written. `burst`: every word, then every word read
/// back. `paced`: each word read back as soon as it is written. After a
/// list whose words did not all read back, the next is paced, so one
/// boot shows whether the way of writing matters (the board's first
/// write, 2026-12-11, lost one word of a 33-word burst).
pub const Discipline = enum { burst, paced };

/// The driver's state machine: lists for two buffers in two formats,
/// written to free list memory, then a flip per present by one register
/// write (`lptrs`, which the HVS reads at the start of each frame:
/// vc4's `vc4_hvs_install_dlist`), confirmed by the channel's running
/// word (`dl`) moving into the new list within two frames, and undone
/// by writing the firmware's `lptrs` back. Every write is said first.
pub fn Flipper(comptime Bus: type) type {
    return struct {
        const Self = @This();

        bus: *Bus,
        a: Adopted,
        base: u32,
        /// The list for (buffer, format): its first word, 0 when not
        /// written.
        lists: [2][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 } },
        lens: [2][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 } },
        /// Each list's two twins (`slots` of a (buffer, format): the
        /// list above is twin 0), the same words but the pointer's, at
        /// `twinAt`; 0 when not written. A list the HVS runs, or the one
        /// `lptrs` points at, is never written: a change (the pointer
        /// moved, a flip) goes into an idle twin, read back whole, and
        /// `lptrs` moves to it, so the HVS only ever takes a list whole
        /// at a frame's start.
        twins: [2][2][slots - 1]u32 = @splat(@splat(@splat(0))),
        state: State = .adopted,
        /// What the channel was last confirmed to show.
        showing: ?Showing = null,
        last_count: u32 = 0,
        last_moved_ms: u64 = 0,
        flips: u64 = 0,
        /// Lists attempted (installed or not): the first is said as the
        /// first write and watched for aliasing.
        slots_tried: u32 = 0,
        /// The next list is written `paced` (a list before it did not
        /// read back whole).
        paced: bool = false,
        /// How the last list attempted was written.
        last_discipline: Discipline = .burst,
        /// Memory outside our slots changed around the first write (and
        /// was put back): something shown may have been touched.
        foreign_changed: bool = false,
        /// Each installed list's words: read back again before each
        /// flip to it (and the shown one at each present), so a list
        /// changed since (by anyone) is repaired before it is shown.
        saved: [2][2][slots][slot_max]u32 = undefined,
        /// The repairs: list checks made, words repaired, presents that
        /// needed one (and in a row), when the last few were made (the
        /// bound), what each word offset was found holding, and the
        /// context word's readings (not verified, only counted).
        checks: u32 = 0,
        repairs: u32 = 0,
        repair_presents: u32 = 0,
        in_a_row: u32 = 0,
        repair_said: u32 = 0,
        recent: [repair_window_max + 1]u64 = @splat(0),
        recent_n: u32 = 0,
        by_word: [slot_max]WordSeen = @splat(.{}),
        ctx_differed: u32 = 0,
        ctx_last: u32 = 0,
        /// Reads of our lists and the guarded memory that came back
        /// wrong and then right (`verify_reads`): not changes, counted
        /// by value and said apart, at most every `misread_say_ms`.
        mis: Misreads = .{},
        mis_said: u32 = 0,
        mis_said_ms: u64 = 0,
        /// Words wrong on every read just after they were written (the
        /// list's own write, or a repair's): a write that did not land.
        lost_writes: u32 = 0,
        /// A list is trusted this long after it was last read back
        /// whole: a flip to it, or the periodic check of the list shown
        /// (`checkShown`), reads it again only when it is older. The
        /// tests set 0 (every flip checks, as before 2026-12-11's
        /// "jitter" round); the driver keeps the second.
        check_period_ms: u64 = check_period_default_ms,
        /// When each list was last read back whole (null: never since
        /// it was installed, which read it whole).
        checked_ms: [2][2][slots]?u64 = @splat(@splat(@splat(null))),
        /// A flip written (`lptrs`) and not yet seen taken: `settle`
        /// confirms it (the frame counter moved and `dl` runs it) or
        /// gives up on it after three frames. The compositor does not
        /// draw into either buffer while one is pending.
        pending: ?Pending = null,
        /// The outcome of a pending flip resolved by the watch's tick,
        /// not yet asked for (`report`).
        resolved: ?Outcome = null,
        /// What this driver last wrote to `lptrs` (0: never).
        lptrs_now: u32 = 0,
        /// The frame counter at the last flip seen taken.
        last_latch_count: ?u32 = null,
        /// Costs, for the driver's line every few seconds (`Stats`).
        stats: Stats = .{},
        /// Flips seen taken, in all (the pointer's moves not counted).
        taken_total: u64 = 0,
        /// The pointer's plane (stage 3): its two images' bus addresses
        /// (null: our lists carry no pointer element), the screen it is
        /// clipped to, its pixel memory, what the compositor asked for,
        /// and how far it has come: `hidden` until first shown,
        /// `trying` until that list is seen taken with no error bit,
        /// then `on`; `failed` after an error bit it caused (said, and
        /// the composited pointer is the compositor's again).
        ptr_img: ?[2]u64 = null,
        ptr_scr_w: u32 = 0,
        ptr_scr_h: u32 = 0,
        ptr: Pointer = .{},
        ptr_mode: PtrMode = .none,
        ptr_moves: u64 = 0,
        /// `ptr` was asked to go with the next flip and no list pointed
        /// at since carries it (`pointerWithFlip`).
        ptr_unsent: bool = false,
        /// A flip is seen taken at the pixel valve's vertical blank
        /// (`atVblank`), not when asked: `report` without `wait` and the
        /// watch's tick then only say what the last interrupt found.
        vblank_mode: bool = false,
        /// Vertical blanks seen (`atVblank`), and whether one is being
        /// handled now (for the stats).
        vblanks: u64 = 0,
        in_vblank: bool = false,
        /// The refusal probe (`RefusalProbe`, the `hvsrefuse` trial):
        /// while set, every list written carries the pointer's element
        /// shown at `probe.x`, `probe.y` reading this address (the
        /// probe's buffer, never granted) instead of the pointer's
        /// image; null again for the put-back. `probe_slot` is the slot
        /// the last probe list went into (`probeList`).
        probe_img: ?u64 = null,
        probe_slot: ?Showing = null,

        pub const State = enum { adopted, flipped, reverted };
        pub const Showing = struct { buf: u1, px: Pixels, k: u2 = 0 };
        pub const PtrMode = enum { none, hidden, trying, on, failed };
        /// Lists a (buffer, format) has: the one installed and its twins.
        pub const slots = 3;
        /// `queued`: `lptrs` is written, the flip waits for a frame
        /// (`settle`). `pending`: asked, and still waiting.
        pub const Outcome = enum { shown, refused, reverted, queued, pending };
        /// `ptr_only`: written for the pointer alone (no buffer flip in
        /// it): its outcome is nobody's question. `head`, `count0` and
        /// `t0_*` are the last `lptrs` write's; `flip_count0` and
        /// `flip_t0_*` the buffer flip's own, kept across the pointer's
        /// moves into other slots of the same buffer (each of which shows
        /// that buffer), so a move never restarts the flip's clock.
        pub const Pending = struct {
            buf: u1,
            px: Pixels,
            k: u2 = 0,
            head: u32,
            len: u32,
            count0: u32,
            t0_ms: u64,
            t0_us: u64,
            ptr_only: bool = false,
            flip_count0: u32 = 0,
            flip_t0_ms: u64 = 0,
            flip_t0_us: u64 = 0,
            /// `vblanks` at the buffer flip's own write.
            flip_vb0: u64 = 0,
        };
        pub const Check = enum { clean, repaired, failed };
        pub const WordSeen = struct { count: u32 = 0, vals: [3]u32 = undefined, nv: u8 = 0, more: bool = false };

        pub fn init(bus: *Bus, a: Adopted, base: u32) Self {
            return .{ .bus = bus, .a = a, .base = base };
        }

        fn reg(f: *Self, r: ChanReg) u32 {
            return chanReg(f.a.gen, f.a.channel, r);
        }

        fn status(f: *Self) Channel {
            return channel(0, 0, f.bus.rd(f.reg(.status)), f.bus.rd(f.reg(.lptrs)), f.bus.rd(f.reg(.dl)));
        }

        /// Nothing shown was changed on this boot: no `lptrs` write was
        /// ever made and no memory outside our slots changed. A trial
        /// that ends so may be tried again (the driver removes its
        /// marker).
        pub fn untouched(f: *const Self) bool {
            return f.flips == 0 and !f.foreign_changed;
        }

        const slot_max = max_elem + 1 + ptr_words;
        /// A bit per word of a slot.
        const Mask = u64;
        comptime {
            std.debug.assert(slot_max <= 64 and slot_max <= list_slot);
        }

        fn memOff(i: u32) u32 {
            return @intCast(dlist_start + @as(u64, i) * 4);
        }

        fn waitMs(f: *Self, ms: u64) void {
            const t0 = f.bus.nowMs();
            while (f.bus.nowMs() -% t0 < ms) f.bus.pause();
        }

        /// Microseconds, for the costs: the bus's own clock when it has
        /// one (the driver's cycle counter), else its milliseconds.
        fn nowUs(f: *Self) u64 {
            return if (@hasDecl(Bus, "nowUs")) f.bus.nowUs() else f.bus.nowMs() * 1000;
        }

        /// `checkList`, timed for the stats.
        fn checkTimed(f: *Self, s: Showing, comptime role: []const u8) Check {
            const t0 = f.nowUs();
            const c = f.checkList(s.buf, s.px, s.k, role);
            f.stats.checkTook(f.nowUs() -| t0);
            if (c != .failed) f.checked_ms[s.buf][@intFromEnum(s.px)][s.k] = f.bus.nowMs();
            return c;
        }

        /// A list due a check: read back whole longer ago than the
        /// period (writing it reads it whole and starts the clock).
        fn checkDue(f: *Self, s: Showing) bool {
            const at = f.checked_ms[s.buf][@intFromEnum(s.px)][s.k] orelse return true;
            return f.bus.nowMs() -| at >= f.check_period_ms;
        }

        /// The words of a list of `n` held to what was written: all but
        /// the context words (the screen plane's and, when the list has
        /// one, the pointer's), which are the HVS's (vc4: "Context.
        /// Written by the HVS.").
        fn care(f: *const Self, n: usize) Mask {
            const all: Mask = if (n >= 64) ~@as(Mask, 0) else (@as(Mask, 1) << @intCast(n)) - 1;
            var m = all & ~(@as(Mask, 1) << @intCast(f.a.ctx_at));
            if (f.ptr_img != null and n > f.a.n + 4) m &= ~(@as(Mask, 1) << @intCast(f.a.n + 4));
            return m;
        }

        /// A context word of our lists: the screen plane's, or the
        /// pointer's.
        fn isCtx(f: *const Self, i: usize) bool {
            return i == f.a.ctx_at or (f.ptr_img != null and i == f.a.n + 4);
        }

        /// Where twin `k` (1 or 2) of the list for (`buf`, `px`) lives:
        /// after the four lists, two slots each.
        pub fn twinAt(f: *const Self, buf: u1, px: Pixels, k: u2) u32 {
            return f.base + (4 + (@as(u32, buf) * 2 + @intFromEnum(px)) * 2 + (k - 1)) * list_slot;
        }

        /// The head of slot `k` of (`buf`, `px`): 0 when not written.
        pub fn slotHead(f: *const Self, buf: u1, px: Pixels, k: u2) u32 {
            return if (k == 0) f.lists[buf][@intFromEnum(px)] else f.twins[buf][@intFromEnum(px)][k - 1];
        }

        fn headOf(f: *const Self, s: Showing) u32 {
            return f.slotHead(s.buf, s.px, s.k);
        }

        /// The pointer as our lists carry it now: as asked, unless the
        /// plane is not (yet, or any more) to be shown.
        fn ptrNow(f: *const Self) Pointer {
            if (f.probe_img != null) return .{ .x = probe.x, .y = probe.y, .image = 0, .shown = true };
            var p = f.ptr;
            if (f.ptr_mode == .none or f.ptr_mode == .hidden or f.ptr_mode == .failed) p.shown = false;
            return p;
        }

        /// The pointer's element words for `p` in a list for `px`.
        fn ptrWords(f: *const Self, out: *[ptr_words]u32, p: Pointer, px: Pixels, main_p0: u32) void {
            const img = f.ptr_img.?;
            const pitch: u32 = f.ptr_scr_w * px.bytes();
            const u = ptrUpm(main_p0, pitch);
            ptrElement(out, p, f.probe_img orelse img[p.image], f.ptr_scr_w, f.ptr_scr_h, u.base, u.handle);
        }

        /// The words slot `s` should hold now: the screen's plane as
        /// installed, the pointer as it is now, END.
        fn content(f: *const Self, s: Showing, out: []u32) u32 {
            const n = f.lens[s.buf][@intFromEnum(s.px)];
            @memcpy(out[0..n], f.saved[s.buf][@intFromEnum(s.px)][0][0..n]);
            if (f.ptr_img != null) {
                var e: [ptr_words]u32 = undefined;
                f.ptrWords(&e, f.ptrNow(), s.px, out[f.a.ptr_at]);
                @memcpy(out[f.a.n..][0..ptr_words], &e);
            }
            return n;
        }

        /// Bring slot `s` to `want`: only the words that differ from what
        /// it was last written with (all of them the first time), each
        /// read back (`verify_reads`) at once; one wrong on every read is
        /// said, repaired as at install, and the slot is used only if it
        /// then reads back. Read back whole too when its check is due.
        /// The slot is idle (neither run nor pointed at): no order of
        /// these writes can be seen.
        fn writeSlot(f: *Self, s: Showing, want: []const u32, fresh: bool) Check {
            const at = f.headOf(s);
            const saved = &f.saved[s.buf][@intFromEnum(s.px)][s.k];
            var bad: Mask = 0;
            var got: [slot_max]u32 = undefined;
            var wrote: u32 = 0;
            for (want, 0..) |w, i| {
                if (!fresh and saved[i] == w) continue;
                const off = memOff(at + @as(u32, @intCast(i)));
                f.bus.wr(off, w);
                wrote += 1;
                if (f.care(want.len) & (@as(Mask, 1) << @intCast(i)) == 0) continue;
                const v = f.verify(off, w);
                got[i] = if (v.ok) w else v.first;
                if (!v.ok) bad |= @as(Mask, 1) << @intCast(i);
            }
            @memcpy(saved[0..want.len], want);
            if (bad != 0) {
                f.sayLost("a list written for a flip or the pointer", at, want, got[0..want.len], bad);
                f.repair(at, want, bad);
                const again = f.readBack(at, want, got[0..want.len]);
                if (again != 0) {
                    f.sayMisses("after the repair", at, want, got[0..want.len], again);
                    return .failed;
                }
                f.checked_ms[s.buf][@intFromEnum(s.px)][s.k] = f.bus.nowMs();
                return .repaired;
            }
            if (fresh) {
                f.checked_ms[s.buf][@intFromEnum(s.px)][s.k] = f.bus.nowMs();
                return .clean;
            }
            if (f.checkDue(s)) return f.checkTimed(s, "next");
            return .clean;
        }

        /// A slot of (`buf`, `px`) neither run (`dl`) nor pointed at
        /// (`lptrs`): one always is, of three.
        fn idleSlot(f: *Self, buf: u1, px: Pixels) u2 {
            const running_at = f.status().active;
            const pointed = f.lptrs_now & 0xfff;
            const len = f.lens[buf][@intFromEnum(px)];
            var k: u2 = 0;
            while (k < slots) : (k += 1) {
                const h = f.slotHead(buf, px, k);
                if (h == 0) continue;
                if (running_at >= h and running_at <= h + len) continue;
                if (f.lptrs_now != 0 and pointed == h) continue;
                return k;
            }
            return 0;
        }
        /// Read the slot at `at` into `got`; the words that differ from
        /// `want` on every one of `verify_reads` reads (a read wrong and
        /// then right is a misread, counted, and the word is right),
        /// the context word (read once, the HVS's) left out.
        fn readBack(f: *Self, at: u32, want: []const u32, got: []u32) Mask {
            var m: Mask = 0;
            for (want, 0..) |w, i| {
                const off = memOff(at + @as(u32, @intCast(i)));
                if (f.isCtx(i)) {
                    got[i] = f.bus.rd(off);
                    f.mis.reads +|= 1;
                    continue;
                }
                const v = f.verify(off, w);
                got[i] = if (v.ok) w else v.first;
                if (!v.ok) m |= @as(Mask, 1) << @intCast(i);
            }
            return m & f.care(want.len);
        }

        /// `readVerify`, its misreads counted.
        fn verify(f: *Self, off: u32, want: u32) Verified {
            const v = readVerify(f.bus, off, want);
            f.mis.reads +|= v.reads;
            if (v.ok) for (v.wrong[0..v.nwrong]) |x| f.mis.add(x);
            return v;
        }

        /// `readSettled`, counted.
        fn settled(f: *Self, off: u32) Settled {
            const r = readSettled(f.bus, off);
            f.mis.reads +|= r.reads;
            return r;
        }

        /// Words just written that read wrong on every read: said as
        /// writes that did not land, and counted.
        fn sayLost(f: *Self, comptime what: []const u8, at: u32, want: []const u32, got: []const u32, m: Mask) void {
            if (m == 0) return;
            f.lost_writes +|= @popCount(m);
            var l: Lines = .{};
            l.add(f, "A WRITE DID NOT LAND (" ++ what ++ "): {d} word(s) of the list at {d} wrong on all {d} reads:", .{ @popCount(m), at, verify_reads });
            for (want, 0..) |w, i| {
                if (m & (@as(Mask, 1) << @intCast(i)) == 0) continue;
                l.add(f, " +{d} ({d}) read {x:0>8} wrote {x:0>8};", .{ i, at + i, got[i], w });
            }
            l.add(f, " {d} lost so far", .{f.lost_writes});
            l.done(f);
        }

        /// The misreads so far, if there are new ones: the first at
        /// once, then at most every `misread_say_ms`.
        pub fn sayMisreads(f: *Self, force: bool) void {
            if (f.mis.total == f.mis_said) return;
            const now = f.bus.nowMs();
            if (!force and f.mis_said != 0 and now -| f.mis_said_ms < misread_say_ms) return;
            f.mis_said = f.mis.total;
            f.mis_said_ms = now;
            var buf: [160]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buf);
            f.mis.write(&out);
            f.bus.say("hvs: list memory reads that came back wrong and then right (misreads, not changes): {d} in {d} reads ({d} per million); read as{s}", .{ f.mis.total, f.mis.reads, f.mis.perMillion(), out.buffered() });
        }

        /// Log lines built a piece at a time, each under the log's 256
        /// bytes, at most `max_lines`, then a count of what was left out.
        const Lines = struct {
            buf: [200]u8 = undefined,
            len: usize = 0,
            lines: u32 = 0,
            left_out: u32 = 0,
            /// Said whatever the level: the words of a doubt that ends the
            /// display's run are the evidence, not a debugging aid.
            loud: bool = false,
            const max_lines = 5;

            fn add(l: *Lines, f: *Self, comptime fmt: []const u8, args: anytype) void {
                var tmp: [128]u8 = undefined;
                const piece = std.fmt.bufPrint(&tmp, fmt, args) catch return;
                if (l.lines >= max_lines) {
                    l.left_out += 1;
                    return;
                }
                if (l.len + piece.len > 180) {
                    l.flush(f);
                    if (l.lines >= max_lines) {
                        l.left_out += 1;
                        return;
                    }
                    const indent = "  ";
                    @memcpy(l.buf[0..indent.len], indent);
                    l.len = indent.len;
                }
                @memcpy(l.buf[l.len..][0..piece.len], piece);
                l.len += piece.len;
            }
            fn flush(l: *Lines, f: *Self) void {
                if (l.len == 0) return;
                if (l.loud) f.bus.urgent("hvs: {s}", .{l.buf[0..l.len]}) else f.bus.say("hvs: {s}", .{l.buf[0..l.len]});
                l.lines += 1;
                l.len = 0;
            }
            fn done(l: *Lines, f: *Self) void {
                l.flush(f);
                if (l.left_out != 0) f.bus.say("hvs:   ({d} more not shown)", .{l.left_out});
            }
        };

        /// The words that differ, compactly: offset in the slot, word,
        /// what was read, what was written.
        fn sayMisses(f: *Self, comptime what: []const u8, at: u32, want: []const u32, got: []const u32, m: Mask) void {
            if (m == 0) return;
            var l: Lines = .{};
            l.add(f, what ++ " of the list at {d}: {d} of {d} words differ:", .{ at, @popCount(m), want.len });
            for (want, 0..) |w, i| {
                if (m & (@as(Mask, 1) << @intCast(i)) == 0) continue;
                l.add(f, " +{d} ({d}) read {x:0>8} wrote {x:0>8};", .{ i, at + i, got[i], w });
            }
            l.done(f);
        }

        /// Words as they stand, run-length compressed (`Rle`).
        fn sayWords(f: *Self, comptime what: []const u8, at: u32, words: []const u32) void {
            var r: Rle = .{ .words = words, .base = at };
            var line: [96]u8 = undefined;
            var n: u32 = 0;
            while (n < 6) : (n += 1) {
                const t = r.next(&line) orelse return;
                f.bus.say("hvs: " ++ what ++ " {s}", .{t});
            }
            const more = r.remaining();
            if (more != 0) f.bus.say("hvs: " ++ what ++ " ({d} more lines not shown)", .{more});
        }

        /// List memory outside our slots, read twice a frame apart
        /// before the first write: words the HVS changes by itself are
        /// left out of the comparison after. The live list's context
        /// word is the HVS's and is never in it: it can hold one value
        /// across those two reads and change after (the board,
        /// 2026-12-15: 80000007 twice, then 800000cd, and a boot lost
        /// its display to a write that was not ours).
        const Guard = struct {
            idx: [guard_low + slot_max]u32 = undefined,
            val: [guard_low + slot_max]u32 = undefined,
            moving: [guard_low + slot_max]bool = undefined,
            len: usize = 0,
            fn add(g: *Guard, i: u32) void {
                for (g.idx[0..g.len]) |j| if (j == i) return;
                g.idx[g.len] = i;
                g.len += 1;
            }
        };

        fn guardTake(f: *Self, g: *Guard, at: u32, n: u32) void {
            var i: u32 = 0;
            while (i < guard_low) : (i += 1) if (i < at or i >= at + n) g.add(i);
            i = f.a.head;
            while (i <= f.a.head + f.a.n) : (i += 1) {
                if (i == f.a.head + f.a.ctx_at) continue;
                if (i < at or i >= at + n) g.add(i);
            }
            for (g.idx[0..g.len], 0..) |w, k| g.val[k] = f.settled(memOff(w)).value;
            f.waitMs(frame_wait_ms);
            var moved: u32 = 0;
            var l: Lines = .{};
            for (g.idx[0..g.len], 0..) |w, k| {
                const v = f.settled(memOff(w)).value;
                g.moving[k] = v != g.val[k];
                if (g.moving[k]) {
                    if (moved == 0) l.add(f, "words that changed by themselves in a frame (left out of the aliasing check):", .{});
                    l.add(f, " {d} {x:0>8}->{x:0>8};", .{ w, g.val[k], v });
                    moved += 1;
                }
                g.val[k] = v;
            }
            l.done(f);
        }

        /// Whether the guarded words changed; if they did, each is said,
        /// written back as it was, and `foreign_changed` set.
        fn guardCheck(f: *Self, g: *const Guard, comptime when: []const u8) bool {
            var changed: [guard_low + slot_max]bool = @splat(false);
            var now: [guard_low + slot_max]u32 = undefined;
            var count: u32 = 0;
            for (g.idx[0..g.len], 0..) |w, k| {
                if (g.moving[k]) continue;
                const v = f.verify(memOff(w), g.val[k]);
                now[k] = v.first;
                if (!v.ok) {
                    changed[k] = true;
                    count += 1;
                }
            }
            if (count == 0) {
                f.bus.say("hvs: aliasing check " ++ when ++ ": words 0..{d} and the live list at {d}..{d} unchanged", .{ guard_low - 1, f.a.head, f.a.head + f.a.n });
                return false;
            }
            f.foreign_changed = true;
            f.bus.urgent("hvs: LIST MEMORY THIS DRIVER DOES NOT OWN CHANGED " ++ when ++ ": {d} words of 0..{d} and the live list at {d}..{d}; putting them back as they were", .{ count, guard_low - 1, f.a.head, f.a.head + f.a.n });
            var l: Lines = .{ .loud = true };
            for (g.idx[0..g.len], 0..) |w, k| {
                if (changed[k]) l.add(f, " {d} was {x:0>8} now {x:0>8};", .{ w, g.val[k], now[k] });
            }
            l.done(f);
            var back: u32 = 0;
            for (g.idx[0..g.len], 0..) |w, k| {
                if (!changed[k]) continue;
                f.bus.wr(memOff(w), g.val[k]);
                if (f.verify(memOff(w), g.val[k]).ok) back += 1;
            }
            f.bus.urgent("hvs: put back: {d} of {d} read as they were; the trying marker stays", .{ back, count });
            return true;
        }

        /// Write each word of `bad` again alone and read it back, up to
        /// `repair_waits.len` times; said per word.
        fn repair(f: *Self, at: u32, want: []const u32, bad: Mask) void {
            var l: Lines = .{};
            l.add(f, "repair at {d}, each word written again alone, read after 0 ms, 3 ms, a frame, 3 ms:", .{at});
            for (want, 0..) |w, i| {
                if (bad & (@as(Mask, 1) << @intCast(i)) == 0) continue;
                const off = memOff(at + @as(u32, @intCast(i)));
                var stuck: ?usize = null;
                var last: u32 = 0;
                for (repair_waits, 0..) |ms, t| {
                    f.bus.wr(off, w);
                    f.waitMs(ms);
                    const v = f.verify(off, w);
                    last = v.last;
                    if (v.ok) {
                        stuck = t + 1;
                        break;
                    }
                }
                if (stuck) |t| {
                    l.add(f, " word {d}: stuck on try {d};", .{ at + i, t });
                } else l.add(f, " word {d}: never (reads {x:0>8});", .{ at + i, last });
            }
            l.done(f);
        }

        /// Write the list for (`buf`, `px`) at its slot and verify it.
        /// The list memory there is used by no channel, so this changes
        /// nothing on the screen. The evidence is gathered whole, not
        /// stopped at the first mismatch: the slot's words before the
        /// write; every word read back twice, 20 ms apart; around the
        /// first list, the memory outside our slots (aliasing); a repair
        /// of each word that did not read back, then a final check twice
        /// a frame apart. The list is used only if it reads back whole
        /// (at once, or at the final check after the repair).
        pub fn install(f: *Self, buf: u1, px: Pixels, addr: u64, pitch: u32) bool {
            if (f.state == .reverted or f.foreign_changed) return false;
            var words: [slot_max]u32 = undefined;
            var n = buildList(f.a, &words, addr, px, pitch) orelse {
                f.bus.say("hvs: no list for buffer {d} ({s}) at {x}: past the HVS's 40-bit reach or a bad row length", .{ buf, @tagName(px), addr });
                return false;
            };
            // The pointer's element (stage 3), hidden, before the END.
            if (f.ptr_img != null) {
                var e: [ptr_words]u32 = undefined;
                f.ptrWords(&e, f.ptrNow(), px, words[f.a.ptr_at]);
                @memcpy(words[f.a.n..][0..ptr_words], &e);
                words[f.a.n + ptr_words] = ctl0_end;
                n += ptr_words;
            }
            const want = words[0..n];
            const at = f.base + (@as(u32, buf) * 2 + @intFromEnum(px)) * list_slot;
            const first = f.slots_tried == 0;
            f.slots_tried += 1;
            const disc: Discipline = if (f.paced) .paced else .burst;
            f.last_discipline = disc;
            var got: [slot_max]u32 = undefined;
            for (0..n) |i| got[i] = f.settled(memOff(at + @as(u32, @intCast(i)))).value;
            // The first write to the controller: said, and kept on the
            // disk, before it is made. The later lists are only said.
            if (first) {
                f.bus.mark("hvs: FIRST WRITE: the list for buffer {d} ({s}, address {x}, {d} bytes a row) at word {d}: {d} words of free list memory, not yet shown; written as a {s}", .{ buf, @tagName(px), addr, pitch, at, n, if (disc == .burst) "burst" else "word at a time" });
            } else f.bus.say("hvs: writing the list for buffer {d} ({s}, address {x}, {d} bytes a row) at word {d}: {d} words, not yet shown; {s}", .{ buf, @tagName(px), addr, pitch, at, n, if (disc == .burst) "a burst" else "a word at a time, each read back at once" });
            f.sayWords("before, words", at, got[0..n]);
            var guard: Guard = .{};
            if (first) f.guardTake(&guard, at, n);

            var at_once: Mask = 0;
            switch (disc) {
                .burst => for (want, 0..) |w, i| f.bus.wr(memOff(at + @as(u32, @intCast(i))), w),
                .paced => for (want, 0..) |w, i| {
                    const off = memOff(at + @as(u32, @intCast(i)));
                    f.bus.wr(off, w);
                    if (f.isCtx(i)) continue;
                    const v = f.verify(off, w);
                    got[i] = if (v.ok) w else v.first;
                    if (!v.ok) at_once |= @as(Mask, 1) << @intCast(i);
                },
            }
            at_once &= f.care(n);
            if (disc == .paced) {
                if (at_once == 0) f.bus.say("hvs: every word read back as written at once", .{}) else f.sayMisses("read at once, a word at a time,", at, want, got[0..n], at_once);
            }
            const m1 = f.readBack(at, want, got[0..n]);
            f.sayMisses("read-back 1", at, want, got[0..n], m1);
            f.sayLost("the list's own write", at, want, got[0..n], m1 | at_once);
            f.waitMs(second_read_ms);
            const m2 = f.readBack(at, want, got[0..n]);
            f.sayMisses("read-back 2, 20 ms later,", at, want, got[0..n], m2);
            if (m1 == 0 and m2 == 0) f.bus.say("hvs: the list at {d} read back as written, twice, 20 ms apart", .{at});
            if (first and f.guardCheck(&guard, "around the first write")) return false;

            var clean = m1 == 0 and m2 == 0;
            if (!clean) {
                f.repair(at, want, m1 | m2);
                const v1 = f.readBack(at, want, got[0..n]);
                f.sayMisses("final check 1", at, want, got[0..n], v1);
                f.waitMs(frame_wait_ms);
                const v2 = f.readBack(at, want, got[0..n]);
                f.sayMisses("final check 2, a frame later,", at, want, got[0..n], v2);
                clean = v1 == 0 and v2 == 0;
                if (clean) f.bus.say("hvs: final check of the list at {d}: read back whole twice, a frame apart", .{at});
                if (first and f.guardCheck(&guard, "after the repair")) return false;
            }
            if (!f.paced and (at_once | m1 | m2) != 0) {
                f.paced = true;
                f.bus.say("hvs: the next list is written a word at a time, each word read back at once, to compare with this {s}", .{if (disc == .burst) "burst" else "one"});
            }
            if (!clean) {
                f.bus.say("hvs: the list at {d} did not read back whole; that list is not used", .{at});
                return false;
            }
            f.lists[buf][@intFromEnum(px)] = at;
            f.lens[buf][@intFromEnum(px)] = n;
            f.checked_ms[buf][@intFromEnum(px)][0] = f.bus.nowMs();
            @memcpy(f.saved[buf][@intFromEnum(px)][0][0..n], want);
            f.bus.say("hvs: list {d}/{s} at word {d}: {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} ... end {x:0>8}", .{ buf, @tagName(px), at, words[0], words[1], words[2], words[3], words[4], words[5], words[6], words[7], words[n - 1] });
            if (f.ptr_img != null) {
                f.bus.say("hvs: and the pointer's plane in it, hidden: {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8} {x:0>8}", .{ words[f.a.n], words[f.a.n + 1], words[f.a.n + 2], words[f.a.n + 3], words[f.a.n + 4], words[f.a.n + 5], words[f.a.n + 6], words[f.a.n + 7], words[f.a.n + 8] });
            }
            // Its twins: the same words in two more slots, each written
            // whole and read back, so a change always has a list neither
            // run nor pointed at to go into.
            var k: u2 = 1;
            while (k < slots) : (k += 1) {
                const tat = f.twinAt(buf, px, k);
                f.twins[buf][@intFromEnum(px)][k - 1] = tat;
                if (f.writeSlot(.{ .buf = buf, .px = px, .k = k }, want, true) == .failed) {
                    f.twins[buf][@intFromEnum(px)][k - 1] = 0;
                    f.lists[buf][@intFromEnum(px)] = 0;
                    f.bus.say("hvs: the twin at {d} did not read back whole; the list for buffer {d} ({s}) is not used", .{ tat, buf, @tagName(px) });
                    return false;
                }
            }
            f.bus.say("hvs: twins at {d} and {d}, read back whole", .{ f.twinAt(buf, px, 1), f.twinAt(buf, px, 2) });
            return true;
        }

        /// Wait for the channel to run the list at `head` (`len` words):
        /// the frame counter moved and `dl` within the list. False after
        /// three frames, or `frame_ms_max * 3` with the counter still.
        fn taken(f: *Self, head: u32, len: u32) bool {
            const t0 = f.bus.nowMs();
            const c0 = f.status().frame_count;
            while (true) {
                const c = f.status();
                const frames = framesBetween(c0, c.frame_count);
                if (frames >= 1 and c.active >= head and c.active <= head + len) {
                    f.last_count = c.frame_count;
                    f.last_moved_ms = f.bus.nowMs();
                    return true;
                }
                if (frames >= 3 or f.bus.nowMs() - t0 > frame_ms_max * 3) return false;
                f.bus.pause();
            }
        }

        /// Show `buf` in `px` and wait until the channel runs it: `flipAsync`
        /// then `report(true)`. What the tests drive; the driver answers
        /// the compositor with the two halves apart, so it never waits a
        /// frame on the compositor's behalf.
        pub fn flip(f: *Self, buf: u1, px: Pixels) Outcome {
            const q = f.flipAsync(buf, px);
            if (q != .queued) return q;
            return f.report(true);
        }

        /// Show `buf` in `px`: an idle slot of that list brought to the
        /// pointer as it is now (`writeSlot`: only the words that differ,
        /// each read back), then one write of `lptrs`, taken by the HVS
        /// at the start of the next frame; `.queued` at once, and
        /// `settle` (or `report`) confirms it. A flip still pending from
        /// before is settled first (waited for: the compositor asks only
        /// once it is taken, so this is the rare case, and counted). The
        /// list shown is read back first when its last check is older
        /// than `check_period_ms`, and the slot to show when it is. A
        /// word changed since it was written is said, written again and
        /// verified; a list is shown only whole.
        pub fn flipAsync(f: *Self, buf: u1, px: Pixels) Outcome {
            if (f.state == .reverted) return .reverted;
            // A buffer flip still pending is waited for. A pointer's list
            // alone is not: the flip's list carries the pointer as it is
            // now and replaces it in `lptrs` (the HVS takes whatever
            // `lptrs` holds at a frame's start). Until 2026-12-12 that
            // waited too, up to a frame inside the compositor's call.
            if (f.pending) |p| if (!p.ptr_only) {
                f.stats.waited +|= 1;
                const o = f.report(true);
                if (o != .shown) return o;
            };
            f.resolved = null;
            if (f.lists[buf][@intFromEnum(px)] == 0) return .refused;
            var needed = false;
            if (f.showing) |was| if ((was.buf != buf or was.px != px) and f.checkDue(was)) {
                switch (f.checkTimed(was, "shown")) {
                    .clean => {},
                    .repaired => needed = true,
                    .failed => return f.fallBack(.readback),
                }
            };
            const s: Showing = .{ .buf = buf, .px = px, .k = f.idleSlot(buf, px) };
            switch (f.prepare(s)) {
                .clean => {},
                .repaired => needed = true,
                .failed => {
                    f.bus.say("hvs: the list at {d} is not shown: a word written again in it did not read back", .{f.headOf(s)});
                    return f.fallBack(.readback);
                },
            }
            if (needed) {
                f.repair_presents += 1;
                f.in_a_row += 1;
            } else f.in_a_row = 0;
            f.sayMisreads(false);
            if (f.pastBound()) |why| {
                f.bus.urgent("hvs: repairs past the bound ({s}): {s}", .{ why, repair_bound_text });
                return f.fallBack(.storm);
            }
            const value = (f.a.fw_lptrs & ~@as(u32, 0xfff)) | f.headOf(s);
            if (f.flips == 0) {
                f.bus.mark("hvs: FIRST FLIP: channel {d} lptrs {x:0>8} -> {x:0>8} (buffer {d}, {s}); if the screen goes black here, power off and on: the next boot is the firmware's", .{ f.a.channel, f.a.fw_lptrs, value, buf, @tagName(px) });
            } else if (f.showing != null and f.showing.?.px != px) {
                f.bus.mark("hvs: the pixel format changes: {s} -> {s} (buffer {d}); lptrs -> {x:0>8}", .{ @tagName(f.showing.?.px), @tagName(px), buf, value });
            }
            f.point(s, false);
            f.stats.flips +|= 1;
            return .queued;
        }

        /// Slot `s` brought to what it should hold now (`content`).
        fn prepare(f: *Self, s: Showing) Check {
            var want: [slot_max]u32 = undefined;
            const n = f.content(s, &want);
            return f.writeSlot(s, want[0..n], false);
        }

        /// `lptrs` to slot `s`: the HVS takes it at the next frame. What
        /// was pending is replaced (the HVS takes whatever `lptrs` holds
        /// when the frame starts); a buffer flip in it stays one.
        fn point(f: *Self, s: Showing, ptr_only: bool) void {
            const head = f.headOf(s);
            const value = (f.a.fw_lptrs & ~@as(u32, 0xfff)) | head;
            const still = if (f.pending) |p| p.ptr_only else true;
            const count0 = f.status().frame_count;
            f.bus.wr(f.reg(.lptrs), value);
            f.lptrs_now = value;
            f.flips += 1;
            f.ptr_unsent = false;
            const now_ms = f.bus.nowMs();
            const now_us = f.nowUs();
            var p: Pending = .{ .buf = s.buf, .px = s.px, .k = s.k, .head = head, .len = f.lens[s.buf][@intFromEnum(s.px)], .count0 = count0, .t0_ms = now_ms, .t0_us = now_us, .ptr_only = ptr_only and still, .flip_count0 = count0, .flip_t0_ms = now_ms, .flip_t0_us = now_us, .flip_vb0 = f.vblanks };
            // A pointer move over a buffer flip still waiting: the move
            // goes into another slot of the same buffer, and the flip
            // keeps its own clock (`settle`). Until 2026-12-12 the move
            // restarted it, and a flip was seen taken only in a frame
            // with no move: while dragging, the board's flips came every
            // fourth frame or later.
            if (f.pending) |was| if (!was.ptr_only and ptr_only) {
                p.flip_count0 = was.flip_count0;
                p.flip_t0_ms = was.flip_t0_ms;
                p.flip_t0_us = was.flip_t0_us;
                p.flip_vb0 = was.flip_vb0;
            };
            f.pending = p;
        }

        /// The slot of (`buf`, `px`) whose list holds word `active`, if any.
        fn slotRunning(f: *const Self, buf: u1, px: Pixels, active: u32) ?u2 {
            const len = f.lens[buf][@intFromEnum(px)];
            var k: u2 = 0;
            while (k < slots) : (k += 1) {
                const h = f.slotHead(buf, px, k);
                if (h != 0 and active >= h and active <= h + len) return k;
            }
            return null;
        }

        /// The refusal probe's list (`RefusalProbe`): an idle slot of the
        /// buffer shown brought to what it should hold with the pointer's
        /// element reading `img` (null: as the pointer is again, the
        /// put-back), read back as any list, and `lptrs` moved to it. No
        /// flip is left pending: the probe watches the channel itself
        /// (`probeTaken`), and an error bit meanwhile is its evidence,
        /// not a fallback. Null: not written (no buffer shown, a flip
        /// pending, no pointer element in our lists, or the slot did not
        /// read back); `lptrs` was then not touched.
        pub fn probeList(f: *Self, img: ?u64) ?u32 {
            if (f.state != .flipped or f.pending != null or f.ptr_img == null) return null;
            const was = f.showing orelse return null;
            const keep = f.probe_img;
            f.probe_img = img;
            const s: Showing = .{ .buf = was.buf, .px = was.px, .k = f.idleSlot(was.buf, was.px) };
            if (f.prepare(s) == .failed) {
                f.probe_img = keep;
                f.bus.say("hvs: the list at {d} is not shown: a word written again in it did not read back", .{f.headOf(s)});
                return null;
            }
            const head = f.headOf(s);
            f.lptrs_now = (f.a.fw_lptrs & ~@as(u32, 0xfff)) | head;
            f.bus.wr(f.reg(.lptrs), f.lptrs_now);
            f.flips += 1;
            f.probe_slot = s;
            return head;
        }

        /// Whether the channel runs the last probe list now (then it is
        /// what is shown).
        pub fn probeTaken(f: *Self) bool {
            const s = f.probe_slot orelse return false;
            const c = f.status();
            const head = f.headOf(s);
            if (head == 0 or c.active < head or c.active > head + f.lens[s.buf][@intFromEnum(s.px)]) return false;
            f.showing = s;
            f.last_count = c.frame_count;
            f.last_moved_ms = f.bus.nowMs();
            return true;
        }

        /// The pointer's plane: its two images (bus addresses of
        /// `ptr_image_bytes` each, premultiplied ARGB, `ptr_pitch` bytes
        /// a row) and the screen it is clipped to. Before `install`: the
        /// lists are then written with the pointer's element, hidden.
        pub fn setPointer(f: *Self, img0: u64, img1: u64, w: u32, h: u32) void {
            f.ptr_img = .{ img0, img1 };
            f.ptr_scr_w = w;
            f.ptr_scr_h = h;
            f.ptr_mode = .hidden;
        }

        /// The pointer moved, changed its image, or was shown or hidden:
        /// an idle slot of the list on the screen (or the one going to
        /// it) is brought to it and `lptrs` moves there; no buffer is
        /// flipped and nothing is composed. `.queued`; `.refused` when
        /// the plane is not to be had on this boot (none, or it failed:
        /// the compositor draws the pointer itself); `.reverted`. The
        /// first time it is shown it is `trying` until that list is seen
        /// taken with no error bit (`settle`); a buffer flip asked
        /// meanwhile waits for that.
        pub fn pointer(f: *Self, p: Pointer) Outcome {
            if (f.state == .reverted) return .reverted;
            if (f.ptr_img == null or f.ptr_mode == .none or f.ptr_mode == .failed) return .refused;
            if (f.ptr_mode == .hidden and p.shown) {
                if (f.pending != null and f.report(true) == .reverted) return .reverted;
                f.ptr_mode = .trying;
                f.bus.urgent("hvs: the pointer's plane, shown for the first time: {d},{d}; an error bit after it puts the composited pointer back for this boot", .{ p.x, p.y });
            }
            f.ptr = p;
            f.ptr_moves += 1;
            f.stats.ptr_moves +|= 1;
            const on: Showing = if (f.pending) |q| .{ .buf = q.buf, .px = q.px, .k = q.k } else f.showing orelse return .queued;
            const s: Showing = .{ .buf = on.buf, .px = on.px, .k = f.idleSlot(on.buf, on.px) };
            switch (f.prepare(s)) {
                .clean, .repaired => {},
                .failed => {
                    f.bus.say("hvs: the list at {d} is not shown: a word written again in it did not read back", .{f.headOf(s)});
                    return f.fallBack(.readback);
                },
            }
            f.point(s, true);
            return .queued;
        }

        /// The pending flip, if any, looked at once (or waited for, with
        /// `wait`, at most three frames): taken (the frame counter moved
        /// since `lptrs` was written and `dl` runs the new list: the
        /// error registers are read, and a change goes back as
        /// `fallBack` does, or, when the list only moved or first showed
        /// the pointer, as `ptrFallBack` does), not yet, or not taken in
        /// three frames (the firmware's list back). Null while still
        /// pending; else the outcome, kept in `resolved` for `report`
        /// unless the pending list was the pointer's alone.
        pub fn settle(f: *Self, wait: bool) ?Outcome {
            const p = f.pending orelse return null;
            while (true) {
                const c = f.status();
                // A buffer flip is taken once the channel runs any slot of
                // its buffer a frame after the flip's own write (a pointer
                // move since went into another slot of the same buffer);
                // a pointer's list alone once it runs that list.
                const frames = framesBetween(if (p.ptr_only) p.count0 else p.flip_count0, c.frame_count);
                const k: ?u2 = if (p.ptr_only)
                    (if (c.active >= p.head and c.active <= p.head + p.len) p.k else null)
                else
                    f.slotRunning(p.buf, p.px, c.active);
                if (frames >= 1 and k != null) return f.latched(p, c, k.?);
                if (frames >= 3 or f.bus.nowMs() -| (if (p.ptr_only) p.t0_ms else p.flip_t0_ms) > frame_ms_max * 3) {
                    f.pending = null;
                    f.bus.say("hvs: channel {d} did not run the list at word {d} within two frames (dl={x}, status={x})", .{ f.a.channel, p.head, f.bus.rd(f.reg(.dl)), f.bus.rd(f.reg(.status)) });
                    return f.resolve(f.fallBack(.not_taken));
                }
                if (!wait) return null;
                f.bus.pause();
            }
        }

        /// `p` seen taken, the channel running slot `k` of its buffer.
        /// When that is not the last list pointed at (a pointer move
        /// since, not yet taken), the buffer flip is settled and the
        /// move stays pending, as the pointer's alone. The error
        /// registers are read; the frame gaps count buffer flips only.
        fn latched(f: *Self, p: Pending, c: Channel, k: u2) Outcome {
            const whole = k == p.k and framesBetween(p.count0, c.frame_count) >= 1;
            if (whole) f.pending = null else {
                var rest = p;
                rest.ptr_only = true;
                f.pending = rest;
            }
            f.last_count = c.frame_count;
            f.last_moved_ms = f.bus.nowMs();
            const us = f.nowUs() -| (if (p.ptr_only) p.t0_us else p.flip_t0_us);
            f.stats.latched +|= 1;
            f.stats.latch_us_sum +|= us;
            f.stats.latch_us_max = @max(f.stats.latch_us_max, us);
            if (!p.ptr_only) {
                f.taken_total += 1;
                if (f.in_vblank) {
                    f.stats.at_vblank +|= 1;
                    const after = f.vblanks -| p.flip_vb0;
                    f.stats.vb_after[@min(@max(after, 1), 3) - 1] +|= 1;
                }
                if (f.last_latch_count) |lc| {
                    const between = framesBetween(lc, c.frame_count);
                    f.stats.frames[@min(@max(between, 1), 4) - 1] +|= 1;
                }
                f.last_latch_count = c.frame_count;
            }
            const e = readErrors(f.bus, f.a.gen);
            if (!e.eql(f.a.errors)) {
                f.pending = null;
                f.bus.say("hvs: after the flip the error registers read handle_error={x} bad={x}/{x}/{x}/{x}", .{ e.handle_error, e.bad[0], e.bad[1], e.bad[2], e.bad[3] });
                if (p.ptr_only or f.ptr_mode == .trying) return f.ptrFallBack(p.ptr_only);
                return f.resolve(f.fallBack(.errors));
            }
            const was = f.showing;
            f.showing = .{ .buf = p.buf, .px = p.px, .k = k };
            f.state = .flipped;
            const head = f.slotHead(p.buf, p.px, k);
            if (f.flips == 1) f.bus.say("hvs: the first flip took: channel {d} runs our list at word {d} (buffer {d}, {s})", .{ f.a.channel, head, p.buf, @tagName(p.px) });
            if (was != null and was.?.px != p.px) f.bus.say("hvs: the {s} list runs with no error bits", .{@tagName(p.px)});
            if (whole and f.ptr_mode == .trying and f.ptr.shown) {
                f.ptr_mode = .on;
                f.bus.urgent("hvs: the pointer's plane runs with no error bits (list at {d}): the pointer moves without a flip from here", .{head});
            }
            if (p.ptr_only) return .shown;
            return f.resolve(.shown);
        }

        /// The pointer's place for the next buffer flip to carry, with no
        /// list written for it now: it moves in the frame that shows the
        /// buffer composed with it (`FlipReq.pointer` bit 2). Not while
        /// the plane is hidden or on trial: then as `pointer`.
        pub fn pointerWithFlip(f: *Self, p: Pointer) Outcome {
            if (f.state == .reverted) return .reverted;
            if (f.ptr_mode != .on) return f.pointer(p);
            f.ptr = p;
            f.ptr_moves += 1;
            f.stats.ptr_moves +|= 1;
            f.ptr_unsent = true;
            return .queued;
        }

        /// An error bit after a list that moved or first showed the
        /// pointer: the pointer's plane is given up for this boot (said
        /// loudly: the compositor draws the pointer itself again), a
        /// list with it hidden is shown in its place, and if the
        /// registers then read clean the flips go on; else the
        /// firmware's list, as any error.
        fn ptrFallBack(f: *Self, ptr_only: bool) Outcome {
            f.ptr_mode = .failed;
            f.bus.urgent("hvs: POINTER PLANE GIVEN UP for this boot: an error bit after the list that {s} it; the compositor draws the pointer again", .{if (ptr_only) "moved or showed" else "carried"});
            const was = f.showing orelse {
                _ = f.revert(.errors);
                return f.resolve(.reverted);
            };
            const s: Showing = .{ .buf = was.buf, .px = was.px, .k = f.idleSlot(was.buf, was.px) };
            if (f.prepare(s) == .failed) return f.resolve(f.fallBack(.readback));
            const head = f.headOf(s);
            f.lptrs_now = (f.a.fw_lptrs & ~@as(u32, 0xfff)) | head;
            f.bus.wr(f.reg(.lptrs), f.lptrs_now);
            if (f.taken(head, f.lens[s.buf][@intFromEnum(s.px)]) and readErrors(f.bus, f.a.gen).eql(f.a.errors)) {
                f.showing = s;
                f.bus.urgent("hvs: the list without the pointer runs with no error bits; the flips go on", .{});
                return if (ptr_only) .shown else f.resolve(.refused);
            }
            _ = f.revert(.errors);
            return f.resolve(.reverted);
        }

        fn resolve(f: *Self, o: Outcome) Outcome {
            f.resolved = o;
            return o;
        }

        /// The compositor's question: what is shown now. `.pending`
        /// while a flip waits for its frame (`wait`: until it is taken,
        /// at most three frames); else the outcome of the last flip not
        /// yet reported (`shown`; `refused` when a format change set an
        /// error bit and the buffer before is shown again; `reverted`),
        /// or `shown` (the buffer in `showing`) when there is none.
        pub fn report(f: *Self, wait: bool) Outcome {
            f.stats.queries +|= 1;
            if (f.pending != null) {
                // By interrupt, only a wait looks at the channel (a flip
                // asked over a pending one, the pointer's first showing);
                // the question alone is answered from the last vertical
                // blank: a buffer flip it saw taken is told even while a
                // pointer move since waits for its own frame.
                if (f.vblank_mode and !wait) {
                    const r = f.resolved orelse return .pending;
                    f.resolved = null;
                    return r;
                }
                if (f.settle(wait) == null) return .pending;
            }
            const r = f.resolved orelse return if (f.state == .reverted) .reverted else .shown;
            f.resolved = null;
            return r;
        }

        /// A vertical blank (the pixel valve's interrupt, `vblank_mode`):
        /// the flip pending, if any, looked at once, as `settle` does
        /// (taken: the frame counter moved since its write and the
        /// channel runs a slot of its buffer; given up after three
        /// frames). True when a buffer flip's outcome came of it (in
        /// `resolved`, for `report`): the compositor is to be told.
        pub fn atVblank(f: *Self) bool {
            f.vblanks += 1;
            if (f.state == .reverted) return false;
            const p = f.pending orelse return false;
            f.in_vblank = true;
            defer f.in_vblank = false;
            _ = f.settle(false);
            return !p.ptr_only and f.resolved != null;
        }

        /// The list shown, read back when its last check is older than
        /// the period (the driver's tick): a word changed is repaired as
        /// at a flip; one that does not stick, or repairs past the bound,
        /// end the try. Not while a flip is pending (its own check came
        /// just before it).
        pub fn checkShown(f: *Self) Doubt {
            if (f.state != .flipped or f.pending != null) return .none;
            const s = f.showing orelse return .none;
            if (!f.checkDue(s)) return .none;
            switch (f.checkTimed(s, "shown")) {
                .clean => f.in_a_row = 0,
                .repaired => {
                    f.repair_presents += 1;
                    f.in_a_row += 1;
                },
                .failed => return .readback,
            }
            f.sayMisreads(false);
            if (f.pastBound()) |why| {
                f.bus.urgent("hvs: repairs past the bound ({s}): {s}", .{ why, repair_bound_text });
                return .storm;
            }
            return .none;
        }

        /// Read the list for (`buf`, `px`) against what was written, the
        /// context word left out (counted when it differs, as the HVS's
        /// own); each word that changed is written again, and the list
        /// read whole once more. Said word for word (`repair_said_max`
        /// times, then a count every tenth), counted by offset for the
        /// summary, timed for the bound.
        pub fn checkList(f: *Self, buf: u1, px: Pixels, k: u2, comptime role: []const u8) Check {
            const at = f.slotHead(buf, px, k);
            const n = f.lens[buf][@intFromEnum(px)];
            if (at == 0) return .clean;
            const want = f.saved[buf][@intFromEnum(px)][k][0..n];
            var got: [slot_max]u32 = undefined;
            f.checks += 1;
            const m = f.readBack(at, want, got[0..n]);
            if (got[f.a.ctx_at] != want[f.a.ctx_at]) {
                f.ctx_differed += 1;
                f.ctx_last = got[f.a.ctx_at];
            }
            if (m == 0) return .clean;
            const now = f.bus.nowMs();
            for (want, 0..) |w, i| {
                if (m & (@as(Mask, 1) << @intCast(i)) == 0) continue;
                f.noteRepair(i, got[i], now);
                f.bus.wr(memOff(at + @as(u32, @intCast(i))), w);
            }
            var again: [slot_max]u32 = undefined;
            const m2 = f.readBack(at, want, again[0..n]);
            f.sayLost("a repair at a present", at, want, again[0..n], m2);
            if (f.repair_said < repair_said_max or m2 != 0) {
                f.repair_said += 1;
                var l: Lines = .{};
                l.add(f, "the " ++ role ++ " list at {d} (buffer {d}, {s}) changed since it was written: {d} word(s):", .{ at, buf, @tagName(px), @popCount(m) });
                for (want, 0..) |w, i| {
                    if (m & (@as(Mask, 1) << @intCast(i)) == 0) continue;
                    l.add(f, " +{d} ({d}) read {x:0>8} wrote {x:0>8};", .{ i, at + i, got[i], w });
                }
                if (m2 == 0) l.add(f, " written again: verified", .{}) else {
                    l.add(f, " written again: STILL WRONG", .{});
                    for (want, 0..) |w, i| {
                        if (m2 & (@as(Mask, 1) << @intCast(i)) == 0) continue;
                        l.add(f, " +{d} reads {x:0>8} (wrote {x:0>8});", .{ i, again[i], w });
                    }
                }
                l.done(f);
                if (f.repair_said == repair_said_max) f.bus.say("hvs: (repairs from here on are counted, said every tenth, and summed at the end)", .{});
            } else if (f.repairs % 10 < @popCount(m)) {
                f.bus.say("hvs: {d} words repaired so far, in {d} presents", .{ f.repairs, f.repair_presents + 1 });
            }
            return if (m2 == 0) .repaired else .failed;
        }

        fn noteRepair(f: *Self, i: usize, seen: u32, now: u64) void {
            f.repairs += 1;
            const ws = &f.by_word[i];
            ws.count += 1;
            var known = false;
            for (ws.vals[0..ws.nv]) |v| known = known or v == seen;
            if (!known) {
                if (ws.nv < ws.vals.len) {
                    ws.vals[ws.nv] = seen;
                    ws.nv += 1;
                } else ws.more = true;
            }
            f.recent[f.recent_n % f.recent.len] = now;
            f.recent_n += 1;
        }

        /// Past the bound: which half, or null.
        fn pastBound(f: *const Self) ?[]const u8 {
            if (f.in_a_row >= repair_presents_max) return "3 presents in a row needed a repair";
            if (f.recent_n > repair_window_max) {
                // The oldest of the last nine repairs.
                const oldest = f.recent[(f.recent_n - repair_window_max - 1) % f.recent.len];
                const newest = f.recent[(f.recent_n - 1) % f.recent.len];
                if (newest - oldest <= repair_window_ms) return "more than 8 words repaired within 10 s";
            }
            return null;
        }

        /// One account of the try so far, at its end (kept, reverted,
        /// timed out): flips, checks, repairs by word offset with the
        /// values found there, the context word's readings.
        pub fn summary(f: *Self, comptime when: []const u8) void {
            {
                var buf: [160]u8 = undefined;
                var out: std.Io.Writer = .fixed(&buf);
                f.mis.write(&out);
                f.bus.say("hvs: trial summary (" ++ when ++ "): misreads (a read wrong, then right; not changes): {d} in {d} reads ({d} per million){s}{s}; writes that did not land: {d}", .{ f.mis.total, f.mis.reads, f.mis.perMillion(), if (f.mis.total != 0) ", read as" else "", out.buffered(), f.lost_writes });
            }
            if (f.ctx_differed == 0) {
                f.bus.say("hvs: trial summary (" ++ when ++ "): {d} flips, {d} list checks, {d} words repaired in {d} presents; the context word (+{d}, the HVS's, not verified) always read as written", .{ f.flips, f.checks, f.repairs, f.repair_presents, f.a.ctx_at });
            } else f.bus.say("hvs: trial summary (" ++ when ++ "): {d} flips, {d} list checks, {d} words repaired in {d} presents; the context word (+{d}, the HVS's, not verified) read other than written {d} times, last {x:0>8}", .{ f.flips, f.checks, f.repairs, f.repair_presents, f.a.ctx_at, f.ctx_differed, f.ctx_last });
            if (f.repairs == 0) {
                f.bus.say("hvs: trial summary: no list word needed a repair", .{});
                return;
            }
            var l: Lines = .{};
            l.add(f, "trial summary, repairs by offset in the list:", .{});
            for (f.by_word, 0..) |ws, i| {
                if (ws.count == 0) continue;
                var vb: [40]u8 = undefined;
                var vw: std.Io.Writer = .fixed(&vb);
                for (ws.vals[0..ws.nv]) |v| vw.print(" {x:0>8}", .{v}) catch {};
                if (ws.more) vw.writeAll(" ...") catch {};
                l.add(f, " +{d}: {d}x, found{s};", .{ i, ws.count, vw.buffered() });
            }
            l.done(f);
        }

        /// A flip went wrong. A change of format that set an error bit
        /// goes back to the list that was shown (it still holds its
        /// picture), if the registers read clean again; anything else
        /// to the firmware's.
        fn fallBack(f: *Self, why: Doubt) Outcome {
            if (f.showing) |was| {
                const head = f.headOf(was);
                if (head != 0 and why == .errors) {
                    f.bus.urgent("hvs: back to buffer {d} ({s}) after: {s}", .{ was.buf, @tagName(was.px), why.text() });
                    f.lptrs_now = (f.a.fw_lptrs & ~@as(u32, 0xfff)) | head;
                    f.bus.wr(f.reg(.lptrs), f.lptrs_now);
                    if (f.taken(head, f.lens[was.buf][@intFromEnum(was.px)]) and readErrors(f.bus, f.a.gen).eql(f.a.errors)) return .refused;
                }
            }
            _ = f.revert(why);
            return .reverted;
        }

        /// The firmware's list back: its `lptrs` as read at adoption.
        /// After this nothing is written again on this boot. True when
        /// the channel is seen running it.
        pub fn revert(f: *Self, why: Doubt) bool {
            if (f.state == .reverted) return true;
            const was = f.state;
            f.state = .reverted;
            f.showing = null;
            f.pending = null;
            if (was == .adopted and f.flips == 0) {
                f.bus.say("hvs: reverted before any flip ({s}): lptrs was never written; nothing more is written on this boot", .{why.text()});
                return true;
            }
            f.bus.urgent("hvs: REVERT ({s}): channel {d} lptrs -> {x:0>8}, the firmware's list at word {d}", .{ why.text(), f.a.channel, f.a.fw_lptrs, f.a.head });
            f.bus.wr(f.reg(.lptrs), f.a.fw_lptrs);
            f.lptrs_now = f.a.fw_lptrs;
            const ok = f.taken(f.a.head, f.a.n);
            f.bus.say("hvs: {s}", .{if (ok) "the firmware's list runs again; nothing more is written on this boot" else "the channel was not seen taking the firmware's list back; nothing more is written on this boot"});
            return ok;
        }

        /// Which of our lists the channel runs now, read from `dl`: what
        /// the screen holds, from the hardware's word and not ours.
        pub fn running(f: *Self) ?Showing {
            const active = f.status().active;
            for (0..2) |b| for (0..2) |p| for (0..slots) |k| {
                const s: Showing = .{ .buf = @intCast(b), .px = @enumFromInt(p), .k = @intCast(k) };
                const head = f.headOf(s);
                if (head != 0 and active >= head and active <= head + f.lens[b][p]) return s;
            };
            return null;
        }

        /// The watch between flips: the frame counter still moving, no
        /// new error bits, `lptrs` still ours. `.none` when all is well.
        pub fn watch(f: *Self) Doubt {
            // A flip still pending is looked at first (the compositor may
            // not ask for a while): its outcome waits in `resolved`. By
            // interrupt, the vertical blank looks (`atVblank`).
            if (f.pending != null and !f.vblank_mode) _ = f.settle(false);
            if (f.state != .flipped) return .none;
            const c = f.status();
            const now = f.bus.nowMs();
            if (c.frame_count != f.last_count) {
                f.last_count = c.frame_count;
                f.last_moved_ms = now;
            } else if (now - f.last_moved_ms >= stall_ms) return .stalled;
            if (!readErrors(f.bus, f.a.gen).eql(f.a.errors)) return .errors;
            if (f.lptrs_now != 0 and c.head != f.lptrs_now & 0xfff) return .lptrs_moved;
            return .none;
        }
    };
}

// ---------------------------------------------------- a software HVS

/// The board's dump of 2026-12-11 (build 390b197, forced probe): what
/// the firmware leaves running on a Pi 5 with a monitor on HDMI1.
pub const board = struct {
    pub const version: u32 = 0x0000_2453;
    pub const cxm: u32 = 0x1000;
    pub const ch0 = ChanWords{ .ctrl0 = 0x827f01df, .ctrl1 = 0x00000100, .lptrs = 0x00000020, .status = 0x00964110, .dl = 0x00000020 };
    pub const ch1 = ChanWords{ .ctrl0 = 0x877f0437, .ctrl1 = 0x00000100, .lptrs = 0x00000160, .status = 0x009641c8, .dl = 0x00000160 };
    pub const list0_at: u32 = 32;
    pub const list0 = [_]u32{0x20000000};
    pub const list1_at: u32 = 352;
    pub const list1 = [_]u32{ 0x6000c004, 0x00000000, 0x4000fff0, 0x0437077f, 0x800001c2, 0x03332000, 0x3f800000, 0x00000f00 } ++ [_]u32{0xb0b0b0b0} ** 24 ++ [_]u32{0x20000000};
    pub const screen = Screen{ .addr = 0x3f80_0000, .w = 1920, .h = 1080, .pitch = 3840 };

    /// The whole list memory as the forced probe dumped it on a normal
    /// boot (2026-12-11, build cc6e443, `mem: true`): `b0b0b0b0`
    /// everywhere else; word 0 an END; words 1..11 vc4's own scaling
    /// filter (vc4_hvs.c's mitchell_netravali_1_3_1_3_kernel, mirrored,
    /// word for word); four lists of 257 words at a 320-word stride (32
    /// and 672 empty, channel 0's two; 352 and 992 the plane, channel
    /// 1's two, the spare with vc4's context placeholder), each its
    /// plane or a disabled slot, then disabled 32-word slots to eight,
    /// then END; and two runs of `20000000` ended by END at 2362 and
    /// 2630, written by no one this system knows of.
    pub const kernel = [_]u32{ 0x07ebfc00, 0x07e3edf8, 0x004805fd, 0x01dca432, 0x0355769b, 0x0001c6e3, 0x0355769b, 0x01dca432, 0x004805fd, 0x07e3edf8, 0x07ebfc00 };
    pub fn fillMem(mem: *[max_mem_words]u32) void {
        @memset(mem, 0xb0b0b0b0);
        mem[0] = ctl0_end;
        @memcpy(mem[1..][0..kernel.len], &kernel);
        for ([_]u32{ 32, 352, 672, 992 }) |at| {
            for (0..8) |k| mem[at + k * 32] = 0x20000000;
            mem[at + 256] = ctl0_end;
        }
        @memcpy(mem[list1_at..][0..32], list1[0..32]);
        @memcpy(mem[992..][0..32], list1[0..32]);
        mem[992 + 4] = context_placeholder;
        @memset(mem[2362..2370], 0x20000000);
        mem[2370] = ctl0_end;
        @memset(mem[2630..2636], 0x20000000);
        mem[2636] = ctl0_end;
    }
};

/// Pixel valve 1 as the model holds it: CEA 1080p60 as the board's probe
/// decoded it (2026-12-11: 2200x1125, two pixels a clock; the words are
/// built from that decoding, not the board's own), enabled, video on and
/// continuous, no interrupt enabled.
pub const board_pv: [pv_words]u32 = blk: {
    var w: [pv_words]u32 = @splat(0);
    w[0] = 1 | (1 << 2);
    w[1] = 1 | 2;
    w[3] = (148 << 16) | 44;
    w[4] = (88 << 16) | 1920;
    w[5] = (36 << 16) | 5;
    w[6] = (4 << 16) | 1080;
    break :blk w;
};

/// A software HVS (stepping C's register layout): registers and list
/// memory as words, channels that take `lptrs` at each frame's start
/// and count frames, and faults to inject. What `scanout` answers is
/// the plane the channel shows: which buffer the screen holds. The
/// host tests run the driver's state machine on it, and the QEMU
/// drill's fake driver runs the whole driver on it.
pub const Model = struct {
    regs: [0x400 / 4]u32 = @splat(0),
    /// Memory its planes read, by bus address (`bind`, `pixel`).
    bound: [6]?Bound = @splat(null),
    mem: [max_mem_words]u32 = @splat(0),
    now: u64 = 0,
    /// The time the next frame starts.
    next_frame: u64 = 16,
    frame_ms: u64 = 16,
    writes: u32 = 0,
    /// Words written to list memory since the last list memory read.
    burst: u32 = 0,
    /// The model's notion of the HVS's fetch windows: one passes at
    /// every register read (not a list memory read) and every
    /// millisecond. Reads of list memory with none between are in one
    /// window (`Fault.correlated`).
    ticks: u64 = 0,
    fault: Fault = .{},
    /// The IOMMU in front of the HVS, as the model plays it (the
    /// hvsiommu trial): off as the firmware leaves it; on, every plane a
    /// running list shows must lie in a grant, or its read is refused.
    dma: Dma = .{},
    /// The pixel valve behind channel 1 (`pvRd`, `pvWr`): its timing
    /// words as the probe decoded the board's (CEA 1080p60), INTEN clear
    /// as the model's firmware leaves it, and INTSTAT latching every
    /// vertical event at each frame's start, after the HVS took `lptrs`
    /// (the order vc4's page flip check assumes). The line it raises
    /// (`pvLine`) is what the drill's stand-in for the kernel delivers.
    pv: [pv_words]u32 = board_pv,
    /// Writes to the pixel valve's words other than INTEN and INTSTAT
    /// (the firmware's timing: the driver must never make one).
    pv_other_writes: u32 = 0,
    /// When the pixel valve's events of the frame just started come
    /// (`Fault.latch_lead_ms`), and whether INTEN was ever cleared after
    /// being set (`Fault.silent_at_wake`).
    pv_due: ?u64 = null,
    pv_inten_cleared: bool = false,
    /// For the tests: every line said, kept.
    log: ?*std.ArrayList(u8) = null,
    log_gpa: std.mem.Allocator = undefined,

    pub const Fault = struct {
        /// The frame counter stops (from this many frames on).
        stall_after: ?u64 = null,
        /// `lptrs` is never taken.
        ignore_lptrs: bool = false,
        /// A list with a 32-bit plane sets an error bit.
        error_on_8888: bool = false,
        /// ... and clears once a frame runs without one.
        error_clears: bool = false,
        /// A list showing a plane with per-pixel alpha (the pointer's)
        /// sets an error bit (cleared, with `error_clears`, once a frame
        /// runs without one).
        error_on_ptr: bool = false,
        /// List memory from this word reads back wrong.
        bad_word: ?u32 = null,
        /// List memory words written back to back (no list memory read
        /// between) are counted, and the one that makes the count this
        /// is dropped: one reading of the board's first write
        /// (2026-12-11), which lost the 21st word of a 33-word burst.
        drop_burst: ?u32 = null,
        /// A word whose writes never land.
        stuck_word: ?u32 = null,
        /// The memory is really this many words, repeated: word i is
        /// word i mod this (an aliasing fault).
        alias_words: ?u32 = null,
        /// The HVS writes the shown list's context word (position 3)
        /// at each frame, as vc4 says it does.
        live_context: bool = false,
        /// ...but not for its first frames: it holds still that many,
        /// then moves (the board, 2026-12-15: the same value a frame
        /// apart, another 40 ms on).
        context_still: u32 = 0,
        /// Words something other than the driver writes into list
        /// memory (the board's second trial, 2026-12-11, saw them):
        /// each lands at a frame's start, see `Stray`.
        strays: [4]?Stray = @splat(null),
        /// A word that reads `value` once in every `every` reads of it
        /// and as it holds otherwise: a read that comes back wrong and
        /// then right again (the watch's transient read).
        flaky: ?Flaky = null,
        /// A word that reads differently at every read, a count of its
        /// reads (as a word the HVS rewrote every line would).
        counting_word: ?u32 = null,
        /// Every `every`-th read of list memory (whatever word) comes
        /// back wrong, as the board's reads did while the HVS ran:
        /// alternately a word of the list vocabulary (20000000,
        /// 80000000, 6000c007, 6000c004 in turn) and the word 8 on
        /// from the one addressed. Reads only; writes land.
        glitch: ?Glitch = null,
        /// A word that misreads as `value` in the first `windows` fetch
        /// windows in which it is read, on every read of it in each of
        /// them: back-to-back reads agree on the misread, reads spaced
        /// by a register read see it only that many times (the board's
        /// adoption of 2026-12-12, by the inference in "reading list
        /// memory").
        correlated: ?Correlated = null,
        /// The pixel valve raises no vertical event (its interrupt never
        /// comes).
        pv_silent: bool = false,
        /// The HVS takes `lptrs` this many milliseconds before the pixel
        /// valve's vertical events (less than a frame): a flip written in
        /// between is taken at the frame after (a present timed too close
        /// to the interrupt misses its blank). 0: at the same moment, as
        /// vc4's page flip check assumes.
        latch_lead_ms: u64 = 0,
        /// The pixel valve falls silent the first time INTEN is enabled
        /// again after it was cleared (the vertical blank's interrupt
        /// woken from its sleep and never coming).
        silent_at_wake: bool = false,
        counted: u32 = 0,
        frames: u64 = 0,
        /// The frame channel 1 first ran a list other than the
        /// firmware's (a stray's `after_flip` counts from it).
        flipped_at: ?u64 = null,
    };

    /// A write into list memory by someone else: `value` into `word`
    /// at the start of frame `at_frame`, or, with `after_flip`, that
    /// many frames after channel 1 first runs a list other than the
    /// firmware's; then again every `every` frames if that is not 0 (a
    /// storm).
    pub const Stray = struct {
        word: u32,
        value: u32,
        at_frame: u64 = 0,
        after_flip: ?u64 = null,
        every: u64 = 0,
        landed: u32 = 0,
    };

    pub const Dma = struct {
        on: bool = false,
        grants: [8]?Span = @splat(null),
        /// Refused plane reads, a frame each (the kernel's count), and
        /// the last one's address.
        refusals: u64 = 0,
        last: u64 = 0,
        /// A grant the model's "kernel" does not make (a buffer whose
        /// grant failed): its address.
        forget: ?u64 = null,
        /// The IOMMU is not in the HVS's path at all: switched on and
        /// granting as asked, but the HVS's reads go to memory as
        /// addressed, so nothing is ever refused (the refusal probe's
        /// "not proven"). Off: a refused read is sent to the trap page,
        /// the kernel's zeroed page (`pixel` composes zeros for it).
        bypass: bool = false,

        pub const Span = struct { addr: u64, len: u64 };

        pub fn grant(d: *Dma, addr: u64, len: u64) bool {
            if (d.forget) |f| if (f == addr) return false;
            for (&d.grants) |*g| if (g.* == null) {
                g.* = .{ .addr = addr, .len = len };
                return true;
            };
            return false;
        }

        fn granted(d: *const Dma, addr: u64, len: u64) bool {
            for (d.grants) |og| if (og) |g| {
                if (addr >= g.addr and addr + len <= g.addr + g.len) return true;
            };
            return false;
        }
    };

    /// Each plane channel `ch`'s list shows, held to the grants.
    fn dmaFrame(m: *Model, head: u32) void {
        if (!m.dma.on or m.dma.bypass) return;
        const wk = walk(&m.mem, head);
        for (wk.planes[0..wk.n]) |p| {
            const bpp: u64 = if (p.format == fmt_rgb565) 2 else 4;
            const len = @as(u64, p.pitch) * (p.src_h -| 1) + @as(u64, p.src_w) * bpp;
            if (m.dma.granted(p.addr, len)) continue;
            m.dma.refusals += 1;
            m.dma.last = p.addr;
        }
    }

    pub const Flaky = struct { word: u32, value: u32, every: u32, reads: u32 = 0 };
    pub const Glitch = struct { every: u32, reads: u32 = 0, hits: u32 = 0 };
    pub const Correlated = struct { word: u32, value: u32, windows: u32 = 1, hit: u32 = 0, at: ?u64 = null };
    pub const glitch_vocab = [_]u32{ 0x20000000, 0x80000000, 0x6000c007, 0x6000c004 };

    pub fn addStray(m: *Model, st: Stray) void {
        for (&m.fault.strays) |*slot| if (slot.* == null) {
            slot.* = st;
            return;
        };
    }

    fn strayWrites(m: *Model) void {
        const fr = m.fault.frames;
        if (m.fault.flipped_at == null and m.regs[chanReg(.c, 1, .dl) / 4] & 0xfff != board.list1_at) m.fault.flipped_at = fr;
        for (&m.fault.strays) |*slot| {
            const st: *Stray = if (slot.*) |*x| x else continue;
            const due = if (st.after_flip) |a| (if (m.fault.flipped_at) |f| f + a else continue) else st.at_frame;
            if (fr < due) continue;
            const now = st.landed == 0 or (st.every != 0 and (fr - due) % st.every == 0);
            if (!now) continue;
            if (st.word < m.mem.len) m.mem[st.word] = st.value;
            st.landed += 1;
        }
    }

    /// Fill list memory from `lists_from` on with `v` (the board's free
    /// memory read back `20000000` where a write was lost).
    pub fn prefillFree(m: *Model, v: u32) void {
        @memset(m.mem[lists_from..], v);
    }

    /// The board's readback fault of 2026-12-11, as one hypothesis
    /// reproduces it: free memory holding `20000000`, the 21st word of
    /// a burst lost.
    pub fn boardReadback(m: *Model) void {
        m.prefillFree(0x20000000);
        m.fault.drop_burst = 21;
    }

    pub fn fromBoard() Model {
        var m: Model = .{};
        m.regs[r_version / 4] = board.version;
        m.regs[r_cxm_size / 4] = board.cxm;
        m.regs[r_control / 4] = 0x802000f0;
        inline for (.{ board.ch0, board.ch1 }, 0..) |cw, ci| {
            m.regs[chanReg(.c, ci, .ctrl0) / 4] = cw.ctrl0;
            m.regs[chanReg(.c, ci, .ctrl1) / 4] = cw.ctrl1;
            m.regs[chanReg(.c, ci, .lptrs) / 4] = cw.lptrs;
            m.regs[chanReg(.c, ci, .status) / 4] = cw.status;
            m.regs[chanReg(.c, ci, .dl) / 4] = cw.dl;
        }
        board.fillMem(&m.mem);
        return m;
    }

    /// The board's pipeline reshaped to another screen: the same words
    /// but channel 1's size and the plane's size, address and row
    /// length. What the QEMU drill's fake driver adopts, for whatever
    /// size the virtual screen is.
    pub fn forScreen(scr: Screen) Model {
        var m = fromBoard();
        const ctrl0 = chanReg(.c, 1, .ctrl0) / 4;
        m.regs[ctrl0] = (m.regs[ctrl0] & ~@as(u32, (0x1fff << 16) | 0x1fff)) | ((scr.w - 1) << 16) | (scr.h - 1);
        const at = board.list1_at;
        m.mem[at + 3] = ((scr.h - 1) << 16) | (scr.w - 1);
        m.mem[at + 5] = (m.mem[at + 5] & ~@as(u32, 0xff)) | @as(u32, @intCast((scr.addr >> 32) & 0xff));
        m.mem[at + 6] = @truncate(scr.addr);
        m.mem[at + 7] = scr.pitch;
        if (scr.pitch == scr.w * 4) m.mem[at] = (m.mem[at] & ~@as(u32, 0x1f)) | fmt_rgba8888;
        return m;
    }

    pub fn rd(m: *Model, off: u32) u32 {
        if (off >= dlist_start) {
            m.burst = 0;
            var i = (off - dlist_start) / 4;
            if (i >= m.mem.len) return 0;
            if (m.fault.alias_words) |a| i %= a;
            if (m.fault.bad_word) |b| if (i >= b) return m.mem[i] ^ 1;
            if (m.fault.glitch) |*g| {
                g.reads +%= 1;
                if (g.every != 0 and g.reads % g.every == 0) {
                    g.hits +%= 1;
                    return if (g.hits % 2 == 1) glitch_vocab[(g.hits / 2) % glitch_vocab.len] else m.mem[(i + 8) % m.mem.len];
                }
            }
            if (m.fault.correlated) |*c| if (i == c.word) {
                if (c.at == m.ticks) return c.value;
                if (c.hit < c.windows) {
                    c.hit += 1;
                    c.at = m.ticks;
                    return c.value;
                }
            };
            if (m.fault.flaky) |*f| if (i == f.word) {
                f.reads +%= 1;
                if (f.every != 0 and f.reads % f.every == 0) return f.value;
            };
            if (m.fault.counting_word) |cw| if (i == cw) {
                const v = m.fault.counted;
                m.fault.counted +%= 1;
                return v;
            };
            return m.mem[i];
        }
        m.ticks +%= 1;
        if (off / 4 >= m.regs.len) return 0;
        return m.regs[off / 4];
    }

    pub fn wr(m: *Model, off: u32, v: u32) void {
        m.writes += 1;
        if (off >= dlist_start) {
            var i = (off - dlist_start) / 4;
            m.burst += 1;
            if (m.fault.drop_burst) |d| if (m.burst == d) return;
            if (m.fault.stuck_word) |w| if (i == w) return;
            if (m.fault.alias_words) |a| i %= a;
            if (i < m.mem.len) m.mem[i] = v;
            return;
        }
        if (off / 4 < m.regs.len) m.regs[off / 4] = v;
    }

    /// The pixel valve's word at `off` (a register read: a fetch window
    /// passes, as for the HVS's registers).
    pub fn pvRd(m: *Model, off: u32) u32 {
        m.ticks +%= 1;
        if (off / 4 >= m.pv.len) return 0;
        return m.pv[off / 4];
    }

    /// INTSTAT clears the bits written; INTEN holds what is written;
    /// any other word is written too, and counted (`pv_other_writes`).
    pub fn pvWr(m: *Model, off: u32, v: u32) void {
        if (off / 4 >= m.pv.len) return;
        if (off == pv_intstat) {
            m.pv[off / 4] &= ~v;
            return;
        }
        if (off != pv_inten) m.pv_other_writes += 1;
        if (off == pv_inten) {
            const was = m.pv[off / 4];
            if (was != 0 and v == 0) m.pv_inten_cleared = true;
            if (was == 0 and v != 0 and m.pv_inten_cleared and m.fault.silent_at_wake) m.fault.pv_silent = true;
        }
        m.pv[off / 4] = v;
    }

    /// The pixel valve's interrupt line: an enabled event latched.
    pub fn pvLine(m: *const Model) bool {
        return m.pv[pv_intstat / 4] & m.pv[pv_inten / 4] != 0;
    }

    pub fn nowMs(m: *Model) u64 {
        return m.now;
    }

    /// Time passes: a millisecond, and every frame that starts in it.
    pub fn pause(m: *Model) void {
        m.advance(1);
    }

    pub fn advance(m: *Model, ms: u64) void {
        m.now += ms;
        m.ticks +%= ms;
        // Frame starts and the pixel valve's events in the order they
        // come (the events trail a frame start by `latch_lead_ms`).
        while (true) {
            const pv_at = m.pv_due orelse std.math.maxInt(u64);
            if (m.next_frame <= m.now and m.next_frame <= pv_at) {
                const t = m.next_frame;
                m.next_frame += m.frame_ms;
                m.frameStart();
                if (m.fault.latch_lead_ms == 0) m.pvEvent() else m.pv_due = t + @min(m.fault.latch_lead_ms, m.frame_ms - 1);
            } else if (pv_at <= m.now) {
                m.pv_due = null;
                m.pvEvent();
            } else break;
        }
    }

    /// The pixel valve's vertical events of a frame, latched in INTSTAT
    /// (whether enabled or not, as the hardware latches them).
    fn pvEvent(m: *Model) void {
        if (m.fault.pv_silent) return;
        m.pv[pv_intstat / 4] |= pv_int_vsync_start | pv_int_vbp_start | pv_int_vact_start | pv_int_vfp_start | pv_int_vfp_end;
    }

    /// Bring the model's clock to `ms` (the fake driver's wall clock).
    pub fn advanceTo(m: *Model, ms: u64) void {
        if (ms > m.now) m.advance(ms - m.now);
    }

    fn frameStart(m: *Model) void {
        m.fault.frames += 1;
        m.strayWrites();
        // The pixel valve keeps its own time: its events go on when the
        // HVS's counter stops (raised by `advance` after the HVS's frame
        // start, `pvEvent`).
        const stalled = if (m.fault.stall_after) |n| m.fault.frames > n else false;
        if (stalled) return;
        for (0..2) |ci| {
            const c: u32 = @intCast(ci);
            const st = chanReg(.c, c, .status) / 4;
            if (m.regs[chanReg(.c, c, .ctrl0) / 4] & (1 << 31) == 0) continue;
            const count = (field(m.regs[st], 21, 16) + 1) & 0x3f;
            m.regs[st] = (m.regs[st] & ~@as(u32, 0x3f << 16)) | (count << 16);
            if (m.fault.ignore_lptrs) continue;
            const head = m.regs[chanReg(.c, c, .lptrs) / 4] & 0xfff;
            m.regs[chanReg(.c, c, .dl) / 4] = head;
            m.dmaFrame(head);
            if (m.fault.live_context and m.fault.frames > m.fault.context_still and m.mem[head] & ctl0_valid != 0 and head + 4 < m.mem.len) m.mem[head + 4] +%= 1;
            if (m.fault.error_on_8888) {
                const wk = walk(&m.mem, head);
                var deep = false;
                for (wk.planes[0..wk.n]) |p| deep = deep or (p.format == fmt_rgba8888 and !perPixelAlpha(p));
                if (deep) m.regs[r_handle_error / 4] |= 1 else if (m.fault.error_clears) m.regs[r_handle_error / 4] = 0;
            }
            if (m.fault.error_on_ptr) {
                const wk = walk(&m.mem, head);
                var ptr = false;
                for (wk.planes[0..wk.n]) |p| ptr = ptr or perPixelAlpha(p);
                if (ptr) m.regs[r_handle_error / 4] |= 4 else if (m.fault.error_clears) m.regs[r_handle_error / 4] = 0;
            }
        }
    }

    /// The screen's plane channel `ch` shows on top now, if any: the
    /// last opaque plane of its list (later elements are composed over
    /// earlier ones, as vc4 orders planes by zpos); the pointer's plane,
    /// with per-pixel alpha, is `pointerShown`.
    pub fn scanout(m: *Model, ch: u32) ?Plane {
        const head = m.regs[chanReg(.c, ch, .dl) / 4] & 0xfff;
        const wk = walk(&m.mem, head);
        var k = wk.n;
        while (k > 0) {
            k -= 1;
            if (!perPixelAlpha(wk.planes[k])) return wk.planes[k];
        }
        return null;
    }

    /// The pointer's plane channel `ch` shows now (valid, per-pixel
    /// alpha), if any.
    pub fn pointerShown(m: *Model, ch: u32) ?Plane {
        const head = m.regs[chanReg(.c, ch, .dl) / 4] & 0xfff;
        const wk = walk(&m.mem, head);
        var k = wk.n;
        while (k > 0) {
            k -= 1;
            if (perPixelAlpha(wk.planes[k])) return wk.planes[k];
        }
        return null;
    }

    /// Memory the model's planes read, by bus address (`bind`): the
    /// buffers' and the pointer images' pixels, for `pixel`.
    pub const Bound = struct { addr: u64, bytes: []const u8 };
    pub fn bind(m: *Model, addr: u64, bytes: []const u8) void {
        for (&m.bound) |*b| if (b.* == null) {
            b.* = .{ .addr = addr, .bytes = bytes };
            return;
        };
    }
    fn fetch(m: *const Model, addr: u64, n: usize) ?[]const u8 {
        for (m.bound) |ob| if (ob) |b| {
            if (addr >= b.addr and addr + n <= b.addr + b.bytes.len) return b.bytes[addr - b.addr ..][0..n];
        };
        return null;
    }

    /// The pixel channel `ch` composes at (`x`, `y`), as XRGB: every
    /// valid plane of its list that covers the point, bottom to top, an
    /// opaque one replacing what is under it (5-6-5 widened), one with
    /// per-pixel alpha blended over it premultiplied (out = src + dst x
    /// (255 - a) / 255, per channel). Null when a plane's memory is not
    /// bound, or nothing covers the point.
    pub fn pixel(m: *Model, ch: u32, x: u32, y: u32) ?u32 {
        const head = m.regs[chanReg(.c, ch, .dl) / 4] & 0xfff;
        const wk = walk(&m.mem, head);
        var out: ?u32 = null;
        for (wk.planes[0..wk.n]) |p| {
            if (x < p.x or y < p.y or x >= p.x + p.src_w or y >= p.y + p.src_h) continue;
            const bpp: u32 = if (p.format == fmt_rgb565) 2 else 4;
            const at = p.addr + @as(u64, y - p.y) * p.pitch + @as(u64, x - p.x) * bpp;
            // A read the IOMMU refuses is sent to its trap page (zeros).
            const trap = [4]u8{ 0, 0, 0, 0 };
            const refused = m.dma.on and !m.dma.bypass and !m.dma.granted(at, bpp);
            const raw = if (refused) trap[0..bpp] else m.fetch(at, bpp) orelse return null;
            if (bpp == 2) {
                const v = std.mem.readInt(u16, raw[0..2], .little);
                const r: u32 = (v >> 11) & 0x1f;
                const g: u32 = (v >> 5) & 0x3f;
                const b: u32 = v & 0x1f;
                out = (r << 3 | r >> 2) << 16 | (g << 2 | g >> 4) << 8 | (b << 3 | b >> 2);
                continue;
            }
            const v = std.mem.readInt(u32, raw[0..4], .little);
            if (!perPixelAlpha(p)) {
                out = v & 0x00ff_ffff;
                continue;
            }
            const a = v >> 24;
            const under = out orelse 0;
            var px: u32 = 0;
            inline for (.{ 0, 8, 16 }) |sh| {
                const sc = (v >> sh) & 0xff;
                const dc = (under >> sh) & 0xff;
                px |= @as(u32, @min(255, sc + dc * (255 - a) / 255)) << @as(u5, sh);
            }
            out = px;
        }
        return out;
    }

    /// How many planes channel `ch` composes now.
    pub fn planesShown(m: *Model, ch: u32) usize {
        return walk(&m.mem, m.regs[chanReg(.c, ch, .dl) / 4] & 0xfff).n;
    }

    pub fn say(m: *Model, comptime fmt: []const u8, args: anytype) void {
        const l = m.log orelse return;
        var line: [400]u8 = undefined;
        const s = std.fmt.bufPrint(&line, fmt ++ "\n", args) catch return;
        l.appendSlice(m.log_gpa, s) catch {};
    }

    pub fn mark(m: *Model, comptime fmt: []const u8, args: anytype) void {
        m.say(fmt, args);
    }

    pub fn urgent(m: *Model, comptime fmt: []const u8, args: anytype) void {
        m.say(fmt, args);
    }
};

// ------------------------------------------------------- confinement

/// How long the firmware's list is left to run through the IOMMU just
/// switched on before its refusals are looked at: ten frames at the
/// board's 59.88 Hz, and the kernel's look is made at the ask.
pub const confine_settle_ms: u64 = 170;

/// The `hvsiommu` trial's confinement of the HVS's reads by
/// `iommu@5200` (the kernel's, switched on at this driver's ask:
/// `dma_confine`). `D` is the ask's side: the kernel on the board, the
/// model's `Dma` in the drill and the tests. It has
/// `confine(on: bool) ?Confined` (null: refused, the kernel's log says
/// why), `refused() ?Refused`, `wait(ms)`, and `say`/`urgent`.
pub const Confined = struct { ctrl: u64, already: bool };
pub const Refused = struct { count: u64, last: u64, on: bool };

pub fn Confinement(comptime D: type) type {
    return struct {
        const Self = @This();
        d: *D,
        /// Switched on at this driver's ask on this boot: what the HVS
        /// can read was changed (the trying marker stays).
        asked: bool = false,
        /// Translating now, by this driver's ask.
        on: bool = false,
        /// The refusals counted at the last look.
        seen: u64 = 0,

        pub const Begin = enum { on, not_switched, refused };

        /// Switch it on (the kernel grants the firmware's frame buffer
        /// first), let the firmware's list run through it, and look:
        /// a refusal of those reads means the HVS's addresses are not
        /// what the grant covers, and it goes off again.
        pub fn begin(c: *Self, fb: u64, fb_len: u64) Begin {
            const base: u64 = if (c.d.refused()) |r| r.count else 0;
            const r = c.d.confine(true) orelse {
                c.d.urgent("hvs: NOT TRIED: iommu@5200 was not switched on (the kernel's log says why: iommu: lines); nothing was written to the controller", .{});
                return .not_switched;
            };
            c.asked = true;
            c.on = true;
            // Two lines: one was past the log's 256 bytes with a long
            // address in it.
            c.d.urgent("hvs: iommu@5200 switched on at this driver's ask (control {x:0>8}{s}), the firmware's frame buffer {x}+{d} granted read-only first", .{ r.ctrl, if (r.already) ", already on" else "", fb, fb_len });
            c.d.say("hvs: the firmware's list is read through iommu@5200 for {d} ms before anything is written", .{confine_settle_ms});
            c.d.wait(confine_settle_ms);
            const now = c.d.refused() orelse Refused{ .count = base, .last = 0, .on = true };
            if (now.count > base) {
                c.d.urgent("hvs: the HVS's reads of the firmware's frame buffer were REFUSED through iommu@5200: {d} refusal(s) in {d} ms, the last near {x}; so the IOMMU is in its path but its addresses are not the ones granted", .{ now.count - base, confine_settle_ms, now.last });
                c.off("its reads of the firmware's buffer were refused");
                return .refused;
            }
            c.seen = now.count;
            c.d.say("hvs: {d} ms (about {d} frames) of the firmware's list read through iommu@5200 with no refusal", .{ confine_settle_ms, confine_settle_ms / 17 });
            return .on;
        }

        pub const New = struct { n: u64, last: u64 };

        /// Refusals since the last look, if any.
        pub fn check(c: *Self) ?New {
            if (!c.on) return null;
            const r = c.d.refused() orelse return null;
            if (r.count <= c.seen) return null;
            const n = r.count - c.seen;
            c.seen = r.count;
            return .{ .n = n, .last = r.last };
        }

        /// Back off, as the firmware left it (a refusal's revert).
        pub fn off(c: *Self, comptime why: []const u8) void {
            if (!c.on) return;
            c.on = false;
            if (c.d.confine(false)) |r| {
                c.d.urgent("hvs: iommu@5200 switched back off (" ++ why ++ "): control {x:0>8}, as the firmware left it; the HVS's reads are not confined from here on", .{r.ctrl});
            } else c.d.urgent("hvs: iommu@5200 could NOT be switched back off (" ++ why ++ "); the kernel's log says how it stands", .{});
        }
    };
}

/// The model's side of the ask (the tests', and the QEMU drill's under
/// the driver's own lock): the frame buffer granted, then on.
pub const ModelDma = struct {
    m: *Model,
    fb: u64,
    fb_len: u64,

    pub fn confine(d: *ModelDma, on: bool) ?Confined {
        if (on) {
            const already = d.m.dma.on;
            if (!already and !d.m.dma.granted(d.fb, d.fb_len) and !d.m.dma.grant(d.fb, d.fb_len)) return null;
            d.m.dma.on = true;
            return .{ .ctrl = 0x040d0801, .already = already };
        }
        d.m.dma.on = false;
        return .{ .ctrl = 0, .already = false };
    }
    pub fn refused(d: *ModelDma) ?Refused {
        return .{ .count = d.m.dma.refusals, .last = d.m.dma.last, .on = d.m.dma.on };
    }
    pub fn wait(d: *ModelDma, ms: u64) void {
        d.m.advance(ms);
    }
    pub fn say(d: *ModelDma, comptime fmt: []const u8, args: anytype) void {
        d.m.say(fmt, args);
    }
    pub fn urgent(d: *ModelDma, comptime fmt: []const u8, args: anytype) void {
        d.m.say(fmt, args);
    }
};

test "confinement: the firmware's buffer granted first, its list read with no refusal" {
    const scr: Screen = .{ .addr = 0x3f80_0000, .w = 1280, .h = 1024, .pitch = 2560 };
    var m = Model.forScreen(scr);
    var d: ModelDma = .{ .m = &m, .fb = scr.addr, .fb_len = 0x80_0000 };
    var c: Confinement(ModelDma) = .{ .d = &d };
    try T.expectEqual(Confinement(ModelDma).Begin.on, c.begin(d.fb, d.fb_len));
    try T.expect(c.asked and c.on and m.dma.on);
    m.advance(500);
    try T.expect(c.check() == null);
    try T.expectEqual(@as(u64, 0), m.dma.refusals);
}

test "confinement: a list naming memory no grant covers is refused, every frame it runs" {
    const scr: Screen = .{ .addr = 0x3f80_0000, .w = 1280, .h = 1024, .pitch = 2560 };
    var m = Model.forScreen(scr);
    var d: ModelDma = .{ .m = &m, .fb = scr.addr, .fb_len = 0x80_0000 };
    var c: Confinement(ModelDma) = .{ .d = &d };
    _ = c.begin(d.fb, d.fb_len);
    // A buffer granted, and the firmware's plane moved to it: no refusal.
    try T.expect(m.dma.grant(0x2a00_0000, 1280 * 1024 * 2));
    const at = board.list1_at;
    const was = m.mem[at + 6];
    m.mem[at + 6] = 0x2a00_0000;
    m.advance(100);
    try T.expect(c.check() == null);
    // Past the grant's end by a row: refused at each frame.
    m.mem[at + 6] = 0x2a00_0000 + 2560;
    m.advance(100);
    const n = c.check().?;
    try T.expect(n.n >= 5);
    try T.expectEqual(@as(u64, 0x2a00_0000 + 2560), n.last);
    m.mem[at + 6] = was;
    // Off: as the firmware left it, nothing refused.
    c.off("the test's");
    m.mem[at + 6] = 0x2a00_0000 + 2560;
    m.advance(100);
    try T.expect(!m.dma.on);
    try T.expect(c.check() == null);
}

test "confinement: the firmware's own reads refused at the ask: off again, not tried" {
    const scr: Screen = .{ .addr = 0x3f80_0000, .w = 1280, .h = 1024, .pitch = 2560 };
    var m = Model.forScreen(scr);
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(T.allocator);
    m.log = &lines;
    m.log_gpa = T.allocator;
    // The HVS reads at addresses the grant does not cover (as it would
    // if it presented them in another window): the grant is made where
    // the list does not read.
    var d: ModelDma = .{ .m = &m, .fb = 0x3000_0000, .fb_len = 0x80_0000 };
    var c: Confinement(ModelDma) = .{ .d = &d };
    try T.expectEqual(Confinement(ModelDma).Begin.refused, c.begin(scr.addr, 0x80_0000));
    try T.expect(c.asked and !c.on and !m.dma.on);
    try T.expect(std.mem.indexOf(u8, lines.items, "were REFUSED through iommu@5200") != null);
    try T.expect(std.mem.indexOf(u8, lines.items, "switched back off (its reads of the firmware's buffer were refused)") != null);
}

// ------------------------------------------------------- the refusal probe

/// The `hvsrefuse` trial's proof that the HVS's reads go through
/// `iommu@5200` (DESIGN, "The refusal probe"): a clean confined trial
/// is what an IOMMU in the path and an IOMMU beside it both look like,
/// so for a bounded moment the pointer's plane is pointed at a buffer
/// of this driver's that was made before the ask (`dma_shm` grants only
/// buffers made while confined, so it never is), and the refusals are
/// counted frame by frame, by the vertical blank, before, during and
/// after; then it is put back. Reads only: the buffer is the driver's
/// own shared memory, filled with `probe.fill`'s pattern.
pub const probe = struct {
    /// Where the plane is shown: 64x64 near the top left corner.
    pub const x: i32 = 32;
    pub const y: i32 = 32;
    /// The buffer: one pointer image's worth (64x64 ARGB, 4 pages).
    pub const bytes: u32 = ptr_image_bytes;
    pub const pages: u64 = (bytes + 4095) / 4096;
    /// Frames counted (by the HVS's own counter, looked at each
    /// vertical blank) before the plane is pointed at the buffer, while
    /// it is, and after it is put back.
    pub const before_frames: u32 = 6;
    pub const shown_frames: u32 = 12;
    pub const after_frames: u32 = 12;
    /// How long after the first flip shown it waits (the picture
    /// settled), and how long it waits for the pointer's plane to be on
    /// before it takes a plane not yet shown on this boot.
    pub const delay_ms: u64 = 3000;
    pub const hidden_ms: u64 = 10_000;
    /// The pattern: 8x8 checks of opaque magenta and green
    /// (premultiplied ARGB), which no desktop draws in a corner.
    pub const pat_magenta: u32 = 0xffff00ff;
    pub const pat_green: u32 = 0xff00ff00;

    pub fn fill(img: []u8) void {
        var i: usize = 0;
        while (i + 4 <= img.len and i < bytes) : (i += 4) {
            const px = i / 4;
            const cx = (px % ptr_size) / 8;
            const cy = (px / ptr_size) / 8;
            std.mem.writeInt(u32, img[i..][0..4], if ((cx + cy) % 2 == 0) pat_magenta else pat_green, .little);
        }
    }

    /// What the bcm2712 IOMMU gives the HVS for a refused read, as the
    /// kernel programs it (bcmiommu.zig `switchOn`): the illegal-address
    /// register sends it to the kernel's trap page (zeroed), and the
    /// abort bits are set as the vendor driver sets them; which of the
    /// two the HVS sees is not documented.
    pub const on_refusal = "iommu@5200 sends a refused read to the kernel's trap page (zeros: transparent here, the desktop shows through) and also has its abort bits set: if the abort wins, black, garbage or an error bit";
};

pub const Verdict = enum { proven, not_proven, inconclusive };

/// What the probe counted. Refusals are the kernel's count (one per
/// look that found the IOMMU's sticky flags set, looked at each
/// vertical blank), so they count frames refused more than reads.
pub const Tally = struct {
    buf: u64,
    len: u64,
    /// The refusals could not be read (`dma_refused` not answered).
    no_count: bool = false,
    /// The vertical blank or the frame counter stopped meanwhile.
    lost: bool = false,
    written: bool = false,
    taken: bool = false,
    back: bool = false,
    before: u64 = 0,
    before_frames: u32 = 0,
    /// Refusals from the probe list's write until a frame after the
    /// put-back was seen taken, the looks in which they came, the
    /// frames the probe list ran, and the first refused frame (1: the
    /// first frame that ran it).
    during: u64 = 0,
    refused_frames: u32 = 0,
    shown: u32 = 0,
    first_at: u32 = 0,
    last: u64 = 0,
    outside: bool = false,
    after: u64 = 0,
    after_frames: u32 = 0,
    after_last: u64 = 0,
    /// The error registers left adoption's values meanwhile, and were
    /// adoption's again at the end.
    errs_seen: bool = false,
    errs_clear: bool = true,
    count_end: u64 = 0,

    fn inside(t: *const Tally, addr: u64) bool {
        return addr >= t.buf and addr < t.buf + t.len;
    }

    pub const Said = struct { v: Verdict, why: []const u8 };

    pub fn verdict(t: *const Tally) Said {
        if (t.no_count) return .{ .v = .inconclusive, .why = "the refusals could not be read (dma_refused not answered)" };
        if (t.before != 0) return .{ .v = .inconclusive, .why = "refusals came before anything was pointed at the buffer (something else is refused)" };
        if (!t.written) return .{ .v = .inconclusive, .why = if (t.lost) "the vertical blank or the frame counter stopped before anything was pointed at the buffer" else "the probe's list could not be written (nothing was pointed at the buffer)" };
        if (!t.taken) return .{ .v = .inconclusive, .why = if (t.lost) "the vertical blank or the frame counter stopped before the probe's list ran" else "the channel never ran the probe's list" };
        if (!t.back) return .{ .v = .inconclusive, .why = if (t.lost) "the vertical blank or the frame counter stopped before the put-back was seen" else "the put-back list was not seen taken" };
        if (t.during == 0 and t.after == 0) return .{ .v = .not_proven, .why = "no refusal while the HVS was pointed at the ungranted buffer: its reads bypass iommu@5200, or a refusal is not reported" };
        if (t.during == 0) return .{ .v = .inconclusive, .why = "refusals came only after the put-back" };
        if (t.outside) return .{ .v = .inconclusive, .why = "refused meanwhile, but outside the buffer (the violation register read as on RP1's IOMMU: address >> 5)" };
        if (t.after != 0) return .{ .v = .inconclusive, .why = "refusals went on after the put-back" };
        if (t.lost) return .{ .v = .inconclusive, .why = "the vertical blank or the frame counter stopped while the frames after were counted" };
        return .{ .v = .proven, .why = "refused at the ungranted buffer while it was shown, and only then" };
    }

    /// The verdict in one line (the log takes 256 bytes).
    pub fn write(t: *const Tally, out: *std.Io.Writer) void {
        const s = t.verdict();
        switch (s.v) {
            .proven => out.print("hvs: refusal probe: PROVEN: iommu@5200 refused the HVS's reads of the ungranted buffer {x}+{d}: {d} refusal(s) in {d} looks over the {d} frames shown (from frame {d}), the last near {x}; none in {d} frames before, {d} after", .{ t.buf, t.len, t.during, t.refused_frames, t.shown, t.first_at, t.last, t.before_frames, t.after_frames }) catch {},
            .not_proven => out.print("hvs: refusal probe: NOT PROVEN: {s}; the plane read {x}+{d} for {d} frames ({d} before and {d} after clean too)", .{ s.why, t.buf, t.len, t.shown, t.before_frames, t.after_frames }) catch {},
            .inconclusive => out.print("hvs: refusal probe: INCONCLUSIVE: {s}; refusals/frames before {d}/{d}, during {d}/{d} (near {x}), after {d}/{d}", .{ s.why, t.before, t.before_frames, t.during, t.shown, t.last, t.after, t.after_frames }) catch {},
        }
    }
};

/// The probe's run, generic as `Flipper` and `Confinement` are: on the
/// board, the driver's registers and the kernel's IOMMU; in the tests
/// and the drills, the model. `clock.frame()` waits for the next
/// vertical blank (null: none came, `vblank_lost_ms`); an optional
/// `clock.shownOnce()` is called at the first look after the probe's
/// list is seen running (the drill composes the model's pixel there).
/// Synchronous: the driver's serve loop waits through it (about half a
/// second, and the marked line's pause), so no flip or pointer move
/// comes between the looks. Every way out puts the pointer back unless
/// nothing was pointed at the buffer.
pub fn RefusalProbe(comptime Bus: type, comptime D: type) type {
    return struct {
        const New = struct { n: u64, last: u64 };
        const Look = struct {
            f: *Flipper(Bus),
            c: *Confinement(D),
            t: *Tally,
            count: u64,

            /// New refusals since the last look.
            fn delta(l: *Look) ?New {
                const r = l.c.d.refused() orelse return null;
                if (r.count <= l.count) return null;
                const n = r.count - l.count;
                l.count = r.count;
                return .{ .n = n, .last = r.last };
            }

            fn errors(l: *Look) void {
                if (!readErrors(l.f.bus, l.f.a.gen).eql(l.f.a.errors)) l.t.errs_seen = true;
            }

            fn frameNow(l: *Look) u32 {
                return l.f.status().frame_count;
            }

            fn during(l: *Look, d: New) void {
                l.t.during += d.n;
                l.t.refused_frames += 1;
                l.t.last = d.last;
                if (!l.t.inside(d.last)) l.t.outside = true;
            }
        };

        pub fn run(f: *Flipper(Bus), c: *Confinement(D), clock: anytype, buf: u64, len: u64) Tally {
            var t: Tally = .{ .buf = buf, .len = len };
            const r0 = c.d.refused() orelse {
                t.no_count = true;
                return t;
            };
            var l: Look = .{ .f = f, .c = c, .t = &t, .count = r0.count };
            // Each said in lines the log takes whole (256 bytes): the
            // marked line and the screen's were past it on the board
            // (2026-12-12, "a line too long to log" twice).
            f.bus.say("hvs: refusal probe: {d} frames are counted before the plane is pointed and {d} after the put-back", .{ probe.before_frames, probe.after_frames });
            f.bus.mark("hvs: REFUSAL PROBE: the pointer's plane is pointed next, for {d} frames, at {x}+{d}, a buffer of this driver's never granted (made before iommu@5200 was switched on)", .{ probe.shown_frames, buf, len });
            f.bus.say("hvs: refusal probe: on the screen, a 64x64 square at {d},{d} for about {d} ms (the pointer is gone meanwhile); BYPASSED: a magenta-and-green checkerboard, the buffer's own pixels", .{ probe.x, probe.y, probe.shown_frames * 17 });
            f.bus.say("hvs: refusal probe: IN THE PATH: {s}", .{probe.on_refusal});
            // Before: nothing changed, the refusals counted.
            const c0 = l.frameNow();
            var looks: u32 = 0;
            while (framesBetween(c0, l.frameNow()) < probe.before_frames) : (looks += 1) {
                if (looks > probe.before_frames + 6 or clock.frame() == null) {
                    t.lost = true;
                    break;
                }
                if (l.delta()) |d| t.before += d.n;
                l.errors();
            }
            t.before_frames = framesBetween(c0, l.frameNow());
            if (t.lost or t.before != 0) {
                t.count_end = l.count;
                return t;
            }
            // During: the plane at the ungranted buffer.
            _ = f.probeList(buf) orelse {
                t.count_end = l.count;
                return t;
            };
            t.written = true;
            const cw = l.frameNow();
            var ct: ?u32 = null;
            looks = 0;
            while (true) : (looks += 1) {
                if (looks > probe.shown_frames + 8 or clock.frame() == null) {
                    t.lost = true;
                    break;
                }
                const now = l.frameNow();
                if (ct == null) {
                    if (f.probeTaken()) {
                        ct = now;
                        if (@hasDecl(@TypeOf(clock.*), "shownOnce")) clock.shownOnce();
                    } else if (framesBetween(cw, now) >= 3) {
                        if (l.delta()) |d| l.during(d);
                        break;
                    }
                }
                if (l.delta()) |d| {
                    l.during(d);
                    if (t.first_at == 0) t.first_at = if (ct) |x| framesBetween(x, now) + 1 else 1;
                }
                l.errors();
                if (ct) |x| if (framesBetween(x, now) + 1 >= probe.shown_frames) break;
            }
            t.taken = ct != null;
            if (ct) |x| t.shown = framesBetween(x, l.frameNow()) + 1;
            // The put-back, whatever came of it: the pointer as it is.
            _ = f.probeList(null) orelse {
                f.probe_img = null;
                t.count_end = l.count;
                return t;
            };
            const cb = l.frameNow();
            var cp: ?u32 = null;
            looks = 0;
            const lost_before = t.lost;
            while (!lost_before) : (looks += 1) {
                if (looks > probe.after_frames + 10 or clock.frame() == null) {
                    t.lost = true;
                    break;
                }
                const now = l.frameNow();
                if (cp == null) {
                    if (f.probeTaken()) cp = now else if (framesBetween(cb, now) >= 3) break;
                }
                // The frame the put-back is seen in, and one more, may
                // still hold the last probe frame's refusal (the kernel's
                // flags are looked at after the frame that set them).
                const grace = if (cp) |x| framesBetween(x, now) <= 1 else true;
                if (l.delta()) |d| {
                    if (grace) l.during(d) else {
                        t.after += d.n;
                        t.after_last = d.last;
                    }
                }
                l.errors();
                if (cp) |x| if (framesBetween(x, now) >= 1 + probe.after_frames) break;
            }
            t.back = cp != null;
            if (cp) |x| t.after_frames = framesBetween(x, l.frameNow()) -| 1;
            t.errs_clear = readErrors(f.bus, f.a.gen).eql(f.a.errors);
            t.count_end = l.count;
            return t;
        }
    };
}

/// The model's clock for the probe: time passes to the next frame's
/// start (the pixel valve's interrupt comes with it).
const ProbeModelClock = struct {
    m: *Model,
    stop_after: ?u32 = null,
    frames: u32 = 0,
    shown_px: ?u32 = null,
    pub fn frame(c: *ProbeModelClock) ?void {
        if (c.stop_after) |n| if (c.frames >= n) return null;
        c.frames += 1;
        const n = c.m.fault.frames;
        while (c.m.fault.frames == n) c.m.advance(1);
        return {};
    }
    pub fn shownOnce(c: *ProbeModelClock) void {
        c.shown_px = c.m.pixel(1, probe.x + 4, probe.y + 4);
    }
};

const ProbeRig = struct {
    rig: PtrRig,
    d: ModelDma = undefined,
    c: Confinement(ModelDma) = undefined,
    pbuf: []u8,
    lines: std.ArrayList(u8) = .empty,
    const pbuf_at: u64 = 0x2d00_0000;

    fn init(r: *ProbeRig) !void {
        r.rig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
        r.pbuf = try T.allocator.alloc(u8, probe.bytes);
        probe.fill(r.pbuf);
        r.rig.m.log = &r.lines;
        r.rig.m.log_gpa = T.allocator;
        // The probe's buffer is made (and bound) before the ask: never
        // granted. Then confined, then the buffers granted as made.
        r.rig.m.bind(pbuf_at, r.pbuf);
        r.d = .{ .m = &r.rig.m, .fb = board.screen.addr, .fb_len = 0x80_0000 };
        r.c = .{ .d = &r.d };
        try T.expectEqual(Confinement(ModelDma).Begin.on, r.c.begin(r.d.fb, r.d.fb_len));
        for ([_]u64{ buf_a, buf_b }) |b| try T.expect(r.rig.m.dma.grant(b, 1920 * 1080 * 4));
        for ([_]u64{ img_a, img_b }) |b| try T.expect(r.rig.m.dma.grant(b, ptr_image_bytes));
        try r.rig.init();
        const f = &r.rig.f;
        try T.expectEqual(Out.shown, f.flip(0, .rgb565));
        try T.expectEqual(Out.queued, f.pointer(.{ .x = 600, .y = 400, .shown = true }));
        try T.expectEqual(Out.shown, f.report(true));
        try T.expectEqual(Flipper(Model).PtrMode.on, f.ptr_mode);
        try T.expect(r.c.check() == null);
    }
    fn deinit(r: *ProbeRig) void {
        r.rig.deinit();
        T.allocator.free(r.pbuf);
        r.lines.deinit(T.allocator);
    }
    fn run(r: *ProbeRig, clock: anytype) Tally {
        return RefusalProbe(Model, ModelDma).run(&r.rig.f, &r.c, clock, pbuf_at, probe.bytes);
    }
    fn said(r: *ProbeRig, t: *const Tally) ![]const u8 {
        var line: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        t.write(&w);
        try T.expect(w.buffered().len < line.len);
        const at = r.lines.items.len;
        try r.lines.appendSlice(T.allocator, w.buffered());
        return r.lines.items[at..];
    }
    /// After the probe: the pointer back at its own image and place, the
    /// screen's buffer as before, the flips and moves going on.
    fn putBack(r: *ProbeRig) !void {
        const m = &r.rig.m;
        const f = &r.rig.f;
        try T.expect(f.probe_img == null);
        try T.expectEqual(@as(u32, 600), m.pointerShown(1).?.x);
        try T.expectEqual(img_a, m.pointerShown(1).?.addr);
        try T.expectEqual(white, m.pixel(1, 601, 401).?);
        try T.expectEqual(blue, m.pixel(1, probe.x + 4, probe.y + 4).?);
        try T.expectEqual(buf_a, m.scanout(1).?.addr);
        try T.expectEqual(Out.queued, f.pointer(.{ .x = 610, .y = 400, .shown = true }));
        try T.expectEqual(Out.shown, f.report(true));
        try T.expectEqual(Out.shown, f.flip(1, .rgb565));
        try T.expectEqual(green, m.pixel(1, 900, 900).?);
        try T.expectEqual(Doubt.none, f.watch());
    }
};

test "the refusal probe in the path: refused at the ungranted buffer while shown and only then, the square the trap page's zeros, put back clean" {
    var r: ProbeRig = .{ .rig = undefined, .pbuf = &.{} };
    try r.init();
    defer r.deinit();
    var clock: ProbeModelClock = .{ .m = &r.rig.m };
    const t = r.run(&clock);
    try T.expectEqual(Verdict.proven, t.verdict().v);
    try T.expect(t.taken and t.back and t.errs_clear and !t.outside and !t.lost);
    try T.expectEqual(@as(u64, 0), t.before);
    try T.expectEqual(@as(u64, 0), t.after);
    try T.expectEqual(probe.shown_frames, t.shown);
    try T.expect(t.refused_frames >= probe.shown_frames);
    try T.expectEqual(@as(u32, 1), t.first_at);
    try T.expectEqual(ProbeRig.pbuf_at, t.last);
    try T.expect(t.after_frames >= probe.after_frames);
    // The trap page's zeros, premultiplied: the screen shows through.
    try T.expectEqual(blue, clock.shown_px.?);
    const line = try r.said(&t);
    try T.expect(std.mem.startsWith(u8, line, "hvs: refusal probe: PROVEN: iommu@5200 refused the HVS's reads of the ungranted buffer 2d000000+16384: "));
    try T.expect(std.mem.indexOf(u8, r.lines.items, "hvs: REFUSAL PROBE: the pointer's plane is pointed next") != null);
    // The confinement takes the probe's refusals as explained, and
    // nothing is refused from here on.
    r.c.seen = t.count_end;
    try r.putBack();
    r.rig.m.advance(200);
    try T.expect(r.c.check() == null);
}

test "the refusal probe bypassed: nothing refused, the buffer's own pattern on the screen, NOT PROVEN, put back clean" {
    var r: ProbeRig = .{ .rig = undefined, .pbuf = &.{} };
    try r.init();
    defer r.deinit();
    r.rig.m.dma.bypass = true;
    var clock: ProbeModelClock = .{ .m = &r.rig.m };
    const t = r.run(&clock);
    try T.expectEqual(Verdict.not_proven, t.verdict().v);
    try T.expectEqual(@as(u64, 0), t.during);
    try T.expectEqual(probe.pat_magenta & 0x00ff_ffff, clock.shown_px.?);
    const line = try r.said(&t);
    try T.expect(std.mem.startsWith(u8, line, "hvs: refusal probe: NOT PROVEN: no refusal while the HVS was pointed at the ungranted buffer"));
    try r.putBack();
}

test "the refusal probe: refusals before it, a list never taken, a stopped clock: INCONCLUSIVE, nothing left pointed at the buffer" {
    // Something else refused before anything is pointed: not tried.
    {
        var r: ProbeRig = .{ .rig = undefined, .pbuf = &.{} };
        try r.init();
        defer r.deinit();
        const Bump = struct {
            inner: ProbeModelClock,
            n: u32 = 0,
            pub fn frame(b: *@This()) ?void {
                b.n += 1;
                if (b.n == 2) b.inner.m.dma.refusals += 1;
                return b.inner.frame();
            }
        };
        var bump: Bump = .{ .inner = .{ .m = &r.rig.m } };
        const t = r.run(&bump);
        try T.expectEqual(Verdict.inconclusive, t.verdict().v);
        try T.expect(!t.written);
        try T.expect(t.before >= 1);
        try T.expect(std.mem.indexOf(u8, t.verdict().why, "before anything was pointed") != null);
        try T.expect(r.rig.f.probe_img == null);
        try T.expectEqual(img_a, r.rig.m.pointerShown(1).?.addr);
    }
    // The channel does not take the probe's list: put back, said.
    {
        var r: ProbeRig = .{ .rig = undefined, .pbuf = &.{} };
        try r.init();
        defer r.deinit();
        const Ignore = struct {
            inner: ProbeModelClock,
            n: u32 = 0,
            pub fn frame(b: *@This()) ?void {
                b.n += 1;
                b.inner.m.fault.ignore_lptrs = b.n > probe.before_frames and b.n <= probe.before_frames + 4;
                return b.inner.frame();
            }
        };
        var ig: Ignore = .{ .inner = .{ .m = &r.rig.m } };
        const t = r.run(&ig);
        try T.expectEqual(Verdict.inconclusive, t.verdict().v);
        try T.expect(t.written and !t.taken and t.back);
        try T.expect(std.mem.indexOf(u8, t.verdict().why, "never ran the probe's list") != null);
        try T.expect(r.rig.f.probe_img == null);
        try T.expectEqual(img_a, r.rig.m.pointerShown(1).?.addr);
    }
    // The vertical blank stops while the plane reads the buffer: the
    // put-back is still written (the HVS takes lptrs at the next frame).
    {
        var r: ProbeRig = .{ .rig = undefined, .pbuf = &.{} };
        try r.init();
        defer r.deinit();
        var clock: ProbeModelClock = .{ .m = &r.rig.m, .stop_after = probe.before_frames + 3 };
        const t = r.run(&clock);
        try T.expectEqual(Verdict.inconclusive, t.verdict().v);
        try T.expect(t.lost and t.written and !t.back);
        try T.expect(r.rig.f.probe_img == null);
        r.rig.m.advance(20);
        try T.expectEqual(img_a, r.rig.m.pointerShown(1).?.addr);
    }
}

test "the refusal probe's verdicts, each said in one line under 256 bytes" {
    const base: Tally = .{ .buf = 0x0b02_1000, .len = 16384, .written = true, .taken = true, .back = true, .shown = 12, .before_frames = 6, .after_frames = 12 };
    var t = base;
    try T.expectEqual(Verdict.not_proven, t.verdict().v);
    t.during = 13;
    t.refused_frames = 13;
    t.first_at = 1;
    t.last = 0x0b02_1000;
    try T.expectEqual(Verdict.proven, t.verdict().v);
    t.after = 1;
    try T.expectEqual(Verdict.inconclusive, t.verdict().v);
    t.after = 0;
    t.outside = true;
    try T.expectEqual(Verdict.inconclusive, t.verdict().v);
    t = base;
    t.after = 2;
    try T.expectEqual(Verdict.inconclusive, t.verdict().v);
    t = base;
    t.before = 1;
    try T.expectEqual(Verdict.inconclusive, t.verdict().v);
    t = base;
    t.back = false;
    t.during = 3;
    try T.expectEqual(Verdict.inconclusive, t.verdict().v);
    t = base;
    t.no_count = true;
    try T.expectEqual(Verdict.inconclusive, t.verdict().v);
    // The longest lines, with the widest numbers.
    const wide: Tally = .{ .buf = 0xff_ffff_f000, .len = 16384, .written = true, .taken = true, .back = true, .during = 99999, .refused_frames = 99999, .shown = 99999, .first_at = 99999, .last = 0xff_ffff_ffe0, .before = 0, .before_frames = 99999, .after = 99999, .after_frames = 99999, .outside = true };
    var proven = wide;
    proven.outside = false;
    proven.after = 0;
    var clean = wide;
    clean.during = 0;
    clean.after = 0;
    clean.outside = false;
    for ([_]Tally{ wide, proven, clean }, [_]Verdict{ .inconclusive, .proven, .not_proven }) |x, v| {
        try T.expectEqual(v, x.verdict().v);
        var line: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        x.write(&w);
        try T.expect(w.end < line.len);
        try T.expect(std.mem.startsWith(u8, w.buffered(), "hvs: refusal probe: "));
    }
}

test "the board's pipeline reshaped for another screen is adopted as the board's is" {
    const scr: Screen = .{ .addr = 0x3f80_0000, .w = 1280, .h = 1024, .pitch = 2560 };
    var m = Model.forScreen(scr);
    var mem: [max_mem_words]u32 = undefined;
    const a = adopt(snapshot(&m, &mem).?, &mem, scr).ok;
    try T.expectEqual(@as(u32, 1280), a.plane.src_w);
    try T.expectEqual(@as(u32, 2560), a.plane.pitch);
    try T.expect(adopt(snapshot(&m, &mem).?, &mem, board.screen) == .no);
}

// ------------------------------------------------------- stage-2 tests

test "the board's pipeline is adopted, word for word" {
    var m = Model.fromBoard();
    var mem: [max_mem_words]u32 = undefined;
    const s = snapshot(&m, &mem).?;
    try T.expectEqual(@as(u32, 0), m.writes);
    const a = switch (adopt(s, &mem, board.screen)) {
        .ok => |a| a,
        .no => |w| {
            std.debug.print("declined: {s}\n", .{w.text()});
            return error.Declined;
        },
    };
    try T.expectEqual(Gen.c, a.gen);
    try T.expectEqual(@as(u32, 1), a.channel);
    try T.expectEqual(@as(u32, 352), a.head);
    try T.expectEqual(@as(u32, 0x160), a.fw_lptrs);
    try T.expectEqual(@as(u32, 32), a.n);
    try T.expectEqual(@as(u32, 0x20000000), a.term);
    try T.expectEqual(@as(u32, 608), a.list_end);
    try T.expectEqual(@as(u32, 7), a.skipped);
    try T.expectEqualSlices(u32, board.list1[0..32], a.words[0..32]);
    try T.expectEqual(@as(u64, 0x3f80_0000), a.plane.addr);
    try T.expectEqual(@as(u32, 3840), a.plane.pitch);
    try T.expectEqual(@as(u32, 0x03332000), a.words[a.ptr_at]);
    try T.expectEqual(@as(u32, 0x3f800000), a.words[a.ptr_at + 1]);
    try T.expectEqual(@as(u32, 0xf00), a.words[a.ptr_at + 2]);
    try T.expectEqual(@as(?u32, lists_from), freeSpace(s, &mem, 4 * list_slot));
}

fn declined(m: *Model, scr: Screen, want: []const u8) !void {
    var mem: [max_mem_words]u32 = undefined;
    const s = snapshot(m, &mem) orelse {
        try T.expectEqualStrings(want, "unknown stepping");
        return;
    };
    switch (adopt(s, &mem, scr)) {
        .ok => return error.Adopted,
        .no => |w| if (std.mem.indexOf(u8, w.text(), want) == null) {
            std.debug.print("said: {s}\n", .{w.text()});
            return error.WrongReason;
        },
    }
}

test "near misses are declined, each said why" {
    // An unknown stepping: nothing per channel is even read.
    {
        var m = Model.fromBoard();
        m.regs[0] = 0x2452;
        try declined(&m, board.screen, "unknown stepping");
    }
    // A scaled plane: control 0's unity bit clear, a position 1 word.
    {
        var m = Model.fromBoard();
        const at = board.list1_at;
        const n = putPlane(&m.mem, at, .{ .format = 4, .order = 2, .w = 1920, .h = 1080, .shown_w = 3840, .shown_h = 2160, .addr = 0x3f80_0000, .pitch = 3840 });
        m.mem[at + n] = 0x20000000;
        try declined(&m, board.screen, "scaled");
    }
    // Two planes.
    {
        var m = Model.fromBoard();
        var at: u32 = board.list1_at;
        at += putPlane(&m.mem, at, .{ .format = 4, .order = 2, .w = 1920, .h = 1080, .addr = 0x3f80_0000, .pitch = 3840 });
        at += putPlane(&m.mem, at, .{ .format = 7, .order = 2, .x = 10, .y = 10, .w = 64, .h = 64, .addr = 0x2000_0000, .pitch = 256 });
        m.mem[at] = 0x20000000;
        try declined(&m, board.screen, "2 planes");
    }
    // Error bits at hand-over.
    {
        var m = Model.fromBoard();
        m.regs[0x22c / 4] = 4; // bad_upm
        try declined(&m, board.screen, "error registers");
    }
    // The plane points somewhere other than the frame buffer reported.
    {
        var m = Model.fromBoard();
        try declined(&m, .{ .addr = 0x3e80_0000, .w = 1920, .h = 1080, .pitch = 3840 }, "no running channel");
    }
    // The frame buffer is another size than the channel.
    {
        var m = Model.fromBoard();
        try declined(&m, .{ .addr = 0x3f80_0000, .w = 1280, .h = 720, .pitch = 2560 }, "composes 1920x1080");
    }
    // The channel runs another list than the one it points at.
    {
        var m = Model.fromBoard();
        m.regs[chanReg(.c, 1, .dl) / 4] = 0x170;
        try declined(&m, board.screen, "runs the list at word 368");
    }
    // A stopped channel shows nothing to adopt.
    {
        var m = Model.fromBoard();
        m.regs[chanReg(.c, 1, .status) / 4] &= ~@as(u32, 3 << 13);
        try declined(&m, board.screen, "no running channel");
    }
}

test "the copies of the list: 5-6-5 changes only the pointer, 8888 as vc4 builds it" {
    var m = Model.fromBoard();
    var mem: [max_mem_words]u32 = undefined;
    const a = adopt(snapshot(&m, &mem).?, &mem, board.screen).ok;
    var out: [max_elem + 1]u32 = undefined;
    // 5-6-5 at a buffer below 4 GB: every word as the firmware's but
    // pointer word 1 and the context word (vc4's placeholder, not the
    // value the HVS last wrote into the live list), and the firmware's
    // end word after.
    const n = buildList(a, &out, 0x2a00_0000, .rgb565, 3840).?;
    try T.expectEqual(@as(u32, 33), n);
    for (0..32) |i| {
        if (i == a.ptr_at + 1 or i == a.ctx_at) continue;
        try T.expectEqual(board.list1[i], out[i]);
    }
    try T.expectEqual(@as(u32, 4), a.ctx_at);
    try T.expectEqual(context_placeholder, out[a.ctx_at]);
    try T.expectEqual(@as(u32, 0x2a00_0000), out[a.ptr_at + 1]);
    try T.expectEqual(ctl0_end, out[32]);
    // Above 4 GB: the upper bits in pointer word 0's low byte.
    _ = buildList(a, &out, 0x1_2345_6000, .rgb565, 3840).?;
    try T.expectEqual(@as(u32, 0x03332001), out[a.ptr_at]);
    try T.expectEqual(@as(u32, 0x2345_6000), out[a.ptr_at + 1]);
    try T.expect(buildList(a, &out, addr_limit, .rgb565, 3840) == null);
    // XRGB8888: vc6_plane_mode_set's words for a linear unscaled RGB
    // plane: control 0 = VALID | UNITY | ORDER(ARGB=2) | FORMAT(RGBA8888=7)
    // | NEXT, control 2 the fixed opaque alpha (alpha mode 1, 0xfff), and
    // pointer 2 the 7680-byte pitch; the walker decodes it so.
    const n8 = buildList(a, &out, 0x2a00_0000, .xrgb8888, 7680).?;
    try T.expectEqual(@as(u32, 33), n8);
    try T.expectEqual(ctl0_valid | (32 << 24) | (1 << 15) | (order_argb << 13) | fmt_rgba8888, out[0]);
    try T.expectEqual(@as(u32, 0x4000fff0), out[2]);
    try T.expectEqual(@as(u32, 7680), out[a.ptr_at + 2]);
    var lm: [64]u32 = @splat(0);
    @memcpy(lm[0..n8], out[0..n8]);
    const wk = walk(&lm, 0);
    try T.expectEqual(@as(usize, 1), wk.n);
    try T.expectEqualStrings("rgba8888", formatName(wk.planes[0].format));
    try T.expectEqual(@as(u32, 7680), wk.planes[0].pitch);
    try T.expectEqual(@as(u32, 1920), wk.planes[0].src_w);
    // The pixel memory: 31 units for 3840-byte rows at the firmware's
    // base 0x333, 61 for 7680 (still fits under 1024, so the base stays).
    try T.expectEqual(@as(u32, 31), upmSize(3840, 0));
    try T.expectEqual(@as(u32, 61), upmSize(7680, 0));
    try T.expectEqual(@as(u32, 0x0333), field(out[a.ptr_at], 28, 16));
    // A base too near the end moves down to fit.
    var high = a;
    high.words[a.ptr_at] = (1000 << 16) | (8 << 10);
    _ = buildList(high, &out, 0x2a00_0000, .xrgb8888, 7680).?;
    try T.expectEqual(@as(u32, upm_units - 61), field(out[a.ptr_at], 28, 16));
    try T.expectEqual(@as(u32, 8), field(out[a.ptr_at], 14, 10));
}

const buf_a: u64 = 0x2a00_0000;
const buf_b: u64 = 0x2b00_0000;

fn flipperOn(m: *Model) !Flipper(Model) {
    var mem: [max_mem_words]u32 = undefined;
    const s = snapshot(m, &mem).?;
    const a = adopt(s, &mem, board.screen).ok;
    var f = Flipper(Model).init(m, a, freeSpace(s, &mem, 4 * list_slot).?);
    f.check_period_ms = 0;
    try T.expect(f.install(0, .rgb565, buf_a, 3840));
    try T.expect(f.install(1, .rgb565, buf_b, 3840));
    return f;
}

const Out = Flipper(Model).Outcome;

test "flips: the screen shows the buffer asked for, at the next frame" {
    var m = Model.fromBoard();
    var f = try flipperOn(&m);
    // Installing lists writes list memory only: the firmware's plane
    // is still what the channel shows.
    try T.expectEqual(@as(u64, 0x3f80_0000), m.scanout(1).?.addr);
    try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(buf_a, m.scanout(1).?.addr);
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try T.expectEqual(buf_b, m.scanout(1).?.addr);
    // Channel 0 never changed.
    try T.expectEqual(@as(u32, 0x20), m.regs[chanReg(.c, 0, .lptrs) / 4]);
    // The watch: all well while frames go by.
    for (0..40) |_| {
        m.advance(10);
        try T.expectEqual(Doubt.none, f.watch());
    }
    // Revert: the firmware's list, and nothing more is written.
    try T.expect(f.revert(.asked));
    try T.expectEqual(@as(u64, 0x3f80_0000), m.scanout(1).?.addr);
    const w = m.writes;
    try T.expectEqual(Out.reverted, f.flip(0, .rgb565));
    try T.expect(!f.install(0, .rgb565, buf_a, 3840));
    try T.expectEqual(w, m.writes);
}

test "flips: each failure puts the firmware's list back" {
    // The list never taken.
    {
        var m = Model.fromBoard();
        var f = try flipperOn(&m);
        m.fault.ignore_lptrs = true;
        try T.expectEqual(Out.reverted, f.flip(0, .rgb565));
        try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
        try T.expectEqual(Flipper(Model).State.reverted, f.state);
    }
    // The frame counter stops: the flip is not confirmed and goes back.
    {
        var m = Model.fromBoard();
        var f = try flipperOn(&m);
        m.fault.stall_after = 0;
        try T.expectEqual(Out.reverted, f.flip(0, .rgb565));
        try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
    }
    // Once flipped, the watch says so after half a second.
    {
        var m = Model.fromBoard();
        var f = try flipperOn(&m);
        try T.expectEqual(Out.shown, f.flip(0, .rgb565));
        m.fault.stall_after = m.fault.frames;
        var doubt = Doubt.none;
        var waited: u64 = 0;
        while (doubt == .none and waited < 2000) : (waited += 50) {
            m.advance(50);
            doubt = f.watch();
        }
        try T.expectEqual(Doubt.stalled, doubt);
        try T.expect(waited >= stall_ms - 100 and waited <= stall_ms + 50);
        _ = f.revert(doubt);
        try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
    }
    // Someone else writes lptrs.
    {
        var m = Model.fromBoard();
        var f = try flipperOn(&m);
        try T.expectEqual(Out.shown, f.flip(1, .rgb565));
        m.regs[chanReg(.c, 1, .lptrs) / 4] = 0x160;
        m.advance(20);
        try T.expectEqual(Doubt.lptrs_moved, f.watch());
    }
    // An error bit after a flip.
    {
        var m = Model.fromBoard();
        var f = try flipperOn(&m);
        try T.expectEqual(Out.shown, f.flip(0, .rgb565));
        m.regs[r_handle_error / 4] = 2;
        m.advance(20);
        try T.expectEqual(Doubt.errors, f.watch());
    }
    // List memory that does not read back: the list is not installed,
    // nothing is flipped, lptrs never written.
    {
        var m = Model.fromBoard();
        var mem: [max_mem_words]u32 = undefined;
        const s = snapshot(&m, &mem).?;
        var f = Flipper(Model).init(&m, adopt(s, &mem, board.screen).ok, lists_from);
        f.check_period_ms = 0;
        m.fault.bad_word = lists_from + 5;
        try T.expect(!f.install(0, .rgb565, buf_a, 3840));
        try T.expectEqual(Out.refused, f.flip(0, .rgb565));
        try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
        try T.expect(f.revert(.readback));
        try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
    }
}

test "the 32-bit step: an error bit goes back to the 5-6-5 buffer when it reads clean" {
    var m = Model.fromBoard();
    var f = try flipperOn(&m);
    try T.expect(f.install(1, .xrgb8888, buf_b, 7680));
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    m.fault.error_on_8888 = true;
    // The model's error bit is sticky, as a latched hardware bit would
    // be: the fallback reads it again, finds it set, and goes to the
    // firmware's list.
    try T.expectEqual(Out.reverted, f.flip(1, .xrgb8888));
    try T.expectEqual(@as(u64, 0x3f80_0000), m.scanout(1).?.addr);
    // A bit that clears once the 32-bit list is gone: back on buffer A.
    var m1 = Model.fromBoard();
    var f1 = try flipperOn(&m1);
    try T.expect(f1.install(1, .xrgb8888, buf_b, 7680));
    try T.expectEqual(Out.shown, f1.flip(0, .rgb565));
    m1.fault.error_on_8888 = true;
    m1.fault.error_clears = true;
    try T.expectEqual(Out.refused, f1.flip(1, .xrgb8888));
    try T.expectEqual(buf_a, m1.scanout(1).?.addr);
    try T.expectEqual(fmt_rgb565, m1.scanout(1).?.format);
    try T.expectEqual(Flipper(Model).State.flipped, f1.state);
    try T.expectEqual(Pixels.rgb565, f1.showing.?.px);
    // Without the fault the format change runs.
    var m2 = Model.fromBoard();
    var f2 = try flipperOn(&m2);
    try T.expect(f2.install(1, .xrgb8888, buf_b, 7680));
    try T.expectEqual(Out.shown, f2.flip(0, .rgb565));
    try T.expectEqual(Out.shown, f2.flip(1, .xrgb8888));
    try T.expectEqual(fmt_rgba8888, m2.scanout(1).?.format);
    try T.expectEqual(@as(u32, 7680), m2.scanout(1).?.pitch);
    try T.expectEqual(buf_b, m2.scanout(1).?.addr);
}

test "flips without waiting: queued at once, taken at the next frame, the outcome asked for after" {
    var m = Model.fromBoard();
    var f = try flipperOn(&m);
    f.check_period_ms = check_period_default_ms;
    const t0 = m.now;
    // Queued: lptrs written, nothing waited for, the firmware's plane
    // still shown until the frame starts.
    try T.expectEqual(Out.queued, f.flipAsync(0, .rgb565));
    try T.expectEqual(t0, m.now);
    try T.expectEqual(@as(u64, 0x3f80_0000), m.scanout(1).?.addr);
    try T.expectEqual(Out.pending, f.report(false));
    m.advance(frame_wait_ms);
    try T.expectEqual(Out.shown, f.report(false));
    try T.expectEqual(buf_a, m.scanout(1).?.addr);
    // A flip resolved by the driver's tick (the watch) is reported
    // when asked.
    try T.expectEqual(Out.queued, f.flipAsync(1, .rgb565));
    m.advance(frame_wait_ms);
    try T.expectEqual(Doubt.none, f.watch());
    try T.expect(f.pending == null);
    try T.expectEqual(Out.shown, f.report(false));
    try T.expectEqual(@as(u1, 1), f.showing.?.buf);
    // Asked again with nothing new: what is shown.
    try T.expectEqual(Out.shown, f.report(false));
    // A flip asked while one is pending waits for it (counted).
    try T.expectEqual(Out.queued, f.flipAsync(0, .rgb565));
    try T.expectEqual(Out.queued, f.flipAsync(1, .rgb565));
    try T.expectEqual(@as(u32, 1), f.stats.waited);
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(buf_b, m.scanout(1).?.addr);
    try T.expectEqual(@as(u32, 4), f.stats.flips);
    try T.expectEqual(@as(u32, 4), f.stats.latched);
    // Within the period no list was read back at a flip (install had
    // just read each whole).
    try T.expectEqual(@as(u32, 0), f.stats.checks);
    // Never taken: the firmware's list back after three frames.
    var m2 = Model.fromBoard();
    var f2 = try flipperOn(&m2);
    m2.fault.ignore_lptrs = true;
    try T.expectEqual(Out.queued, f2.flipAsync(0, .rgb565));
    m2.advance(frame_ms_max * 3 + 1);
    try T.expectEqual(Out.reverted, f2.report(false));
    try T.expectEqual(@as(u32, 0x160), m2.regs[chanReg(.c, 1, .lptrs) / 4]);
}

test "the list shown is read back once a period, on the tick, and repaired there" {
    var m = Model.fromBoard();
    var f = try flipperOn(&m);
    f.check_period_ms = check_period_default_ms;
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    // A word of the shown list changed: not looked at within the period.
    m.mem[f.lists[0][0] + 20] = 0x20000000;
    try T.expectEqual(Doubt.none, f.checkShown());
    try T.expectEqual(@as(u32, 0), f.repairs);
    m.advance(check_period_default_ms);
    try T.expectEqual(Doubt.none, f.checkShown());
    try T.expectEqual(@as(u32, 1), f.repairs);
    try T.expectEqual(@as(u32, 0xb0b0b0b0), m.mem[f.lists[0][0] + 20]);
    try T.expectEqual(@as(u32, 1), f.stats.checks);
    // And just after, not due again.
    try T.expectEqual(Doubt.none, f.checkShown());
    try T.expectEqual(@as(u32, 1), f.stats.checks);
}

const img_a: u64 = 0x2c00_0000;
const img_b: u64 = 0x2c01_0000;

/// The board's pipeline with the pointer's plane in our lists: both
/// buffers at both formats, each buffer's pixels and both images bound
/// to the model, so `pixel` composes what the screen would show. The
/// screen is all one colour per buffer; image A an opaque white square
/// with a black top-left pixel and a transparent bottom-right quarter,
/// image B half-transparent grey.
const PtrRig = struct {
    m: Model,
    f: Flipper(Model) = undefined,
    bufa: []u8,
    bufb: []u8,
    ia: []u8,
    ib: []u8,

    fn init(rig: *PtrRig) !void {
        const a = T.allocator;
        rig.bufa = try a.alloc(u8, 1920 * 1080 * 4);
        rig.bufb = try a.alloc(u8, 1920 * 1080 * 4);
        rig.ia = try a.alloc(u8, ptr_image_bytes);
        rig.ib = try a.alloc(u8, ptr_image_bytes);
        // Buffer A: 5-6-5 blue (and 32-bit blue); B: green.
        var i: usize = 0;
        while (i < rig.bufa.len) : (i += 4) {
            std.mem.writeInt(u32, rig.bufa[i..][0..4], if (i < 1920 * 1080 * 2) 0x001f001f else 0x000000ff, .little);
            std.mem.writeInt(u32, rig.bufb[i..][0..4], if (i < 1920 * 1080 * 2) 0x07e007e0 else 0x0000ff00, .little);
        }
        for (0..ptr_size) |y| for (0..ptr_size) |x| {
            const o = y * ptr_pitch + x * 4;
            const va: u32 = if (x == 0 and y == 0) 0xff000000 else if (x >= 32 and y >= 32) 0 else 0xffffffff;
            std.mem.writeInt(u32, rig.ia[o..][0..4], va, .little);
            std.mem.writeInt(u32, rig.ib[o..][0..4], 0x80404040, .little);
        };
        rig.m.bind(buf_a, rig.bufa);
        rig.m.bind(buf_b, rig.bufb);
        rig.m.bind(img_a, rig.ia);
        rig.m.bind(img_b, rig.ib);
        var mem: [max_mem_words]u32 = undefined;
        const s = snapshot(&rig.m, &mem).?;
        rig.f = Flipper(Model).init(&rig.m, adopt(s, &mem, board.screen).ok, freeSpace(s, &mem, lists_words).?);
        rig.f.setPointer(img_a, img_b, 1920, 1080);
        try T.expect(rig.f.install(0, .rgb565, buf_a, 3840));
        try T.expect(rig.f.install(0, .xrgb8888, buf_a, 7680));
        try T.expect(rig.f.install(1, .rgb565, buf_b, 3840));
        try T.expect(rig.f.install(1, .xrgb8888, buf_b, 7680));
    }
    fn deinit(rig: *PtrRig) void {
        T.allocator.free(rig.bufa);
        T.allocator.free(rig.bufb);
        T.allocator.free(rig.ia);
        T.allocator.free(rig.ib);
    }
};

const white: u32 = 0x00ff_ffff;
const blue: u32 = 0x0000_00ff;
const green: u32 = 0x0000_ff00;

test "the pointer's plane: hidden at first, moved without a buffer flip, never by writing a list the HVS runs" {
    var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
    try rig.init();
    defer rig.deinit();
    const f = &rig.f;
    const m = &rig.m;
    // Each list is 42 words: the screen's 32, the pointer's 9, END.
    try T.expectEqual(@as(u32, 42), f.lens[0][0]);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    // Hidden: one plane composed, the screen's pixel.
    try T.expectEqual(@as(usize, 1), m.planesShown(1));
    try T.expectEqual(blue, m.pixel(1, 101, 101).?);
    const flips_before = f.stats.flips;
    // Shown at 100,100: tried, then on.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 100, .y = 100, .shown = true }));
    try T.expectEqual(Flipper(Model).PtrMode.trying, f.ptr_mode);
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(Flipper(Model).PtrMode.on, f.ptr_mode);
    try T.expectEqual(@as(u32, 100), m.pointerShown(1).?.x);
    try T.expectEqual(@as(u32, 0), m.pixel(1, 100, 100).?); // its black tip
    try T.expectEqual(white, m.pixel(1, 101, 101).?);
    try T.expectEqual(blue, m.pixel(1, 140, 140).?); // its clear quarter
    try T.expectEqual(blue, m.pixel(1, 99, 101).?);
    // A hundred moves: each into a slot neither run nor pointed at, the
    // buffer the same, no buffer flip counted, the pixels following.
    var x: i32 = 100;
    for (0..100) |i| {
        x += 7;
        const running = f.running().?;
        const run_head = f.headOf(running);
        var before: [64]u32 = undefined;
        @memcpy(&before, m.mem[run_head..][0..64]);
        try T.expectEqual(Out.queued, f.pointer(.{ .x = x, .y = 300, .shown = true }));
        try T.expectEqualSlices(u32, &before, m.mem[run_head..][0..64]);
        if (i % 3 != 0) m.advance(frame_wait_ms);
        if (i % 3 == 2) {
            try T.expectEqual(Out.shown, f.report(false));
            try T.expectEqual(@as(u32, @intCast(x)), m.pointerShown(1).?.x);
            try T.expectEqual(white, m.pixel(1, @intCast(x + 1), 301).?);
            try T.expectEqual(buf_a, m.scanout(1).?.addr);
        }
    }
    try T.expectEqual(flips_before, f.stats.flips);
    try T.expectEqual(@as(u64, 101), f.ptr_moves);
    // Hidden again: the element stays, not valid.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 500, .y = 300, .shown = false }));
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(@as(usize, 1), m.planesShown(1));
    try T.expect(m.pointerShown(1) == null);
    try T.expectEqual(blue, m.pixel(1, 501, 301).?);
}

test "the pointer's plane at every edge, across a flip and the format change, and its other image" {
    var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
    try rig.init();
    defer rig.deinit();
    const f = &rig.f;
    const m = &rig.m;
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    // Partly off the right and the bottom: 20x10 of it shown.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 1900, .y = 1070, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    const pr = m.pointerShown(1).?;
    try T.expectEqual(@as(u32, 20), pr.src_w);
    try T.expectEqual(@as(u32, 10), pr.src_h);
    try T.expectEqual(white, m.pixel(1, 1919, 1079).?);
    // Off the left and the top: placed at 0,0, its image read from
    // (10,3): the black tip is off the screen, the white is at 0,0.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = -10, .y = -3, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(@as(u32, 0), m.pointerShown(1).?.x);
    try T.expectEqual(@as(u32, 54), m.pointerShown(1).?.src_w);
    try T.expectEqual(white, m.pixel(1, 0, 0).?);
    // The tip itself at 0,0.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 0, .y = 0, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(@as(u32, 0), m.pixel(1, 0, 0).?);
    // Wholly off: nothing shown, nothing refused.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = -64, .y = 10, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    try T.expect(m.pointerShown(1) == null);
    // A flip to the other buffer carries the pointer where it is.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 640, .y = 480, .shown = true }));
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try T.expectEqual(buf_b, m.scanout(1).?.addr);
    try T.expectEqual(@as(u32, 640), m.pointerShown(1).?.x);
    try T.expectEqual(white, m.pixel(1, 641, 481).?);
    try T.expectEqual(green, m.pixel(1, 710, 481).?);
    // A move asked while a flip is pending goes into the list the flip
    // goes to: the flip is not lost, the pointer not lagged.
    try T.expectEqual(Out.queued, f.flipAsync(0, .xrgb8888));
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 650, .y = 490, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(fmt_rgba8888, m.scanout(1).?.format);
    try T.expectEqual(buf_a, m.scanout(1).?.addr);
    try T.expectEqual(@as(u32, 650), m.pointerShown(1).?.x);
    try T.expectEqual(white, m.pixel(1, 651, 491).?);
    try T.expectEqual(blue, m.pixel(1, 900, 900).?);
    // The other image, half-transparent grey over blue.
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 650, .y = 900, .image = 1, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(@as(u32, 0x0040_40bf), m.pixel(1, 651, 901).?);
}

test "the pointer's plane given up after an error bit, said, and the flips go on; or the firmware's list if it stays" {
    {
        var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
        try rig.init();
        defer rig.deinit();
        const f = &rig.f;
        const m = &rig.m;
        try T.expectEqual(Out.shown, f.flip(0, .rgb565));
        m.fault.error_on_ptr = true;
        m.fault.error_clears = true;
        try T.expectEqual(Out.queued, f.pointer(.{ .x = 100, .y = 100, .shown = true }));
        try T.expectEqual(Out.shown, f.report(true));
        try T.expectEqual(Flipper(Model).PtrMode.failed, f.ptr_mode);
        try T.expect(m.pointerShown(1) == null);
        try T.expectEqual(Flipper(Model).State.flipped, f.state);
        try T.expectEqual(Out.refused, f.pointer(.{ .x = 120, .y = 100, .shown = true }));
        // The flips go on, the pointer hidden in every list from here.
        try T.expectEqual(Out.shown, f.flip(1, .rgb565));
        try T.expectEqual(buf_b, m.scanout(1).?.addr);
        try T.expect(m.pointerShown(1) == null);
        try T.expectEqual(Doubt.none, f.watch());
    }
    {
        var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
        try rig.init();
        defer rig.deinit();
        const f = &rig.f;
        const m = &rig.m;
        try T.expectEqual(Out.shown, f.flip(0, .rgb565));
        m.fault.error_on_ptr = true; // and it stays
        try T.expectEqual(Out.queued, f.pointer(.{ .x = 100, .y = 100, .shown = true }));
        try T.expectEqual(Out.reverted, f.report(true));
        try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
    }
}

test "a buffer flip is seen taken at its frame while the pointer moves faster than frames" {
    // The board's drag of 2026-12-12: a pointer move every few ms (faster
    // than the 16.7 ms frame) re-pointed `lptrs` at another slot of the
    // buffer flipped to, and each re-point restarted the flip's clock, so
    // `settle` saw the flip taken only in a gap of a frame between moves:
    // 28 presents in 5 s while dragging. Every slot of the buffer flipped
    // to shows that buffer; the flip is taken when the channel runs any
    // of them a frame after the flip's own write.
    var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
    try rig.init();
    defer rig.deinit();
    const f = &rig.f;
    const m = &rig.m;
    m.frame_ms = 17;
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 10, .y = 10, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    var x: i32 = 10;
    var buf: u1 = 1;
    var presents: u32 = 0;
    var waited_ms: u64 = 0;
    var waited_max: u64 = 0;
    var t: u64 = 0;
    while (t < 1000) {
        try T.expectEqual(Out.queued, f.flipAsync(buf, .rgb565));
        presents += 1;
        const t_flip = t;
        // Moves every 4 ms until the flip is seen taken, each asked
        // about just after the move, as the compositor asks at the end
        // of the batch that moved the pointer.
        while (true) {
            m.advance(4);
            t += 4;
            x += 3;
            try T.expectEqual(Out.queued, f.pointer(.{ .x = x, .y = 10, .shown = true }));
            const o = f.report(false);
            if (o == .shown) break;
            try T.expectEqual(Out.pending, o);
            // Never a running list written (the twins' rule), and no
            // flip takes more than a frame and a move to be seen.
            try T.expect(t - t_flip <= 17 + 4);
        }
        waited_ms += t - t_flip;
        waited_max = @max(waited_max, t - t_flip);
        try T.expectEqual(if (buf == 0) buf_a else buf_b, m.scanout(1).?.addr);
        try T.expectEqual(buf, f.showing.?.buf);
        buf = ~buf;
    }
    // A present every frame or so, not one in a gap between moves.
    try T.expect(presents >= 45);
    try T.expect(waited_max <= 21);
    // A flip over a pointer's list still pending does not wait for it,
    // and every buffer flip's frame gap is counted, none of the moves'.
    try T.expectEqual(@as(u32, 0), f.stats.waited);
    try T.expectEqual(presents, f.stats.frames[0] + f.stats.frames[1] + f.stats.frames[2] + f.stats.frames[3]);
    // The pointer's last list is taken too, in its turn.
    m.advance(17);
    try T.expectEqual(Out.shown, f.report(false));
    try T.expect(f.pending == null);
    try T.expectEqual(@as(u32, @intCast(x)), m.pointerShown(1).?.x);
    try T.expectEqual(Flipper(Model).State.flipped, f.state);
    try T.expectEqual(@as(u32, 0), f.repairs);
}

test "the pointer carried by the next flip: it moves in the frame that shows the buffer, not before" {
    var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
    try rig.init();
    defer rig.deinit();
    const f = &rig.f;
    const m = &rig.m;
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    // On trial it moves now, as `pointer` does.
    try T.expectEqual(Out.queued, f.pointerWithFlip(.{ .x = 100, .y = 100, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    try T.expectEqual(Flipper(Model).PtrMode.on, f.ptr_mode);
    try T.expectEqual(@as(u32, 100), m.pointerShown(1).?.x);
    // On: nothing written, nothing pointed, until the flip.
    const w = m.writes;
    try T.expectEqual(Out.queued, f.pointerWithFlip(.{ .x = 300, .y = 200, .shown = true }));
    try T.expectEqual(w, m.writes);
    try T.expect(f.pending == null);
    m.advance(frame_wait_ms * 2);
    try T.expectEqual(@as(u32, 100), m.pointerShown(1).?.x);
    try T.expectEqual(buf_a, m.scanout(1).?.addr);
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try T.expectEqual(buf_b, m.scanout(1).?.addr);
    try T.expectEqual(@as(u32, 300), m.pointerShown(1).?.x);
    try T.expectEqual(white, m.pixel(1, 301, 201).?);
}

test "misreads while the pointer moves: counted apart, nothing repaired, nothing reverted" {
    var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
    try rig.init();
    defer rig.deinit();
    const f = &rig.f;
    const m = &rig.m;
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 10, .y = 10, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    // Misreads while moving: counted, nothing repaired, nothing reverted.
    m.fault.glitch = .{ .every = 37 };
    for (0..60) |i| {
        try T.expectEqual(Out.queued, f.pointer(.{ .x = @intCast(10 + i), .y = 10, .shown = true }));
        m.advance(frame_wait_ms);
        try T.expectEqual(Out.shown, f.report(false));
    }
    try T.expectEqual(@as(u32, 0), f.repairs);
    try T.expect(f.mis.total > 0);
    try T.expectEqual(@as(u32, 69), m.pointerShown(1).?.x);
}

test "every write is said before it is made" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(T.allocator);
    var m = Model.fromBoard();
    m.log = &lines;
    m.log_gpa = T.allocator;
    var f = try flipperOn(&m);
    _ = f.flip(0, .rgb565);
    _ = f.revert(.asked);
    const text = lines.items;
    const first = std.mem.indexOf(u8, text, "hvs: FIRST WRITE: the list for buffer 0").?;
    const flip_at = std.mem.indexOf(u8, text, "hvs: FIRST FLIP: channel 1 lptrs 00000160 -> 00000800").?;
    const revert_at = std.mem.indexOf(u8, text, "hvs: REVERT").?;
    try T.expect(first < flip_at and flip_at < revert_at);
}

/// A model that keeps its log, and the driver's lists on it, for the
/// install tests.
const Logged = struct {
    lines: std.ArrayList(u8) = .empty,
    m: Model,

    fn init(m: Model) Logged {
        return .{ .m = m };
    }
    fn attach(l: *Logged) void {
        l.m.log = &l.lines;
        l.m.log_gpa = T.allocator;
    }
    fn deinit(l: *Logged) void {
        l.lines.deinit(T.allocator);
    }
    fn has(l: *const Logged, want: []const u8) bool {
        return std.mem.indexOf(u8, l.lines.items, want) != null;
    }
    fn expect(l: *const Logged, want: []const u8) !void {
        if (!l.has(want)) {
            std.debug.print("not in the log: \"{s}\"\n--- log ---\n{s}\n", .{ want, l.lines.items });
            return error.NotLogged;
        }
    }
    fn flipper(l: *Logged) Flipper(Model) {
        var mem: [max_mem_words]u32 = undefined;
        const s = snapshot(&l.m, &mem).?;
        var f = Flipper(Model).init(&l.m, adopt(s, &mem, board.screen).ok, freeSpace(s, &mem, 4 * list_slot).?);
        f.check_period_ms = 0;
        return f;
    }
};

test "install on a clean board: one burst a list, read back twice, nothing repaired" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.attach();
    var f = l.flipper();
    const w0 = l.m.writes;
    try T.expect(f.install(0, .rgb565, buf_a, 3840));
    try T.expect(f.install(1, .rgb565, buf_b, 3840));
    // Exactly the list's words, once each in each of its three slots
    // (the list and its two twins): no repair, no put-back.
    try T.expectEqual(w0 + 2 * 3 * 33, l.m.writes);
    try T.expectEqual(Discipline.burst, f.last_discipline);
    try T.expect(!f.paced and !f.foreign_changed and f.untouched());
    try l.expect("hvs: FIRST WRITE: the list for buffer 0 (rgb565, address 2a000000, 3840 bytes a row) at word 2048: 33 words of free list memory, not yet shown; written as a burst");
    try l.expect("hvs: before, words 2048..2080: b0b0b0b0 x33");
    try l.expect("hvs: aliasing check around the first write: words 0..63 and the live list at 352..384 unchanged");
    try l.expect("hvs: the list at 2048 read back as written, twice, 20 ms apart");
    try T.expect(!l.has("repair"));
    try T.expect(!l.has("differ"));
    // The aliasing check is the first list's only.
    try T.expectEqual(@as(usize, 1), std.mem.count(u8, l.lines.items, "aliasing check"));
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expect(!f.untouched());
}

test "the board's readback: a lost burst word is repaired and the list used; the next list is paced and clean" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.m.boardReadback();
    l.attach();
    var f = l.flipper();
    try T.expect(f.install(0, .rgb565, buf_a, 3840));
    try l.expect("hvs: before, words 2048..2080: 20000000 x33");
    try l.expect("hvs: read-back 1 of the list at 2048: 1 of 33 words differ: +20 (2068) read 20000000 wrote b0b0b0b0;");
    try l.expect("hvs: read-back 2, 20 ms later, of the list at 2048: 1 of 33 words differ: +20 (2068)");
    try l.expect("unchanged");
    try l.expect("hvs: A WRITE DID NOT LAND (the list's own write): 1 word(s) of the list at 2048 wrong on all 4 reads: +20 (2068) read 20000000 wrote b0b0b0b0; 1 lost so far");
    try l.expect(" word 2068: stuck on try 1;");
    try l.expect("hvs: final check of the list at 2048: read back whole twice, a frame apart");
    try l.expect("hvs: the next list is written a word at a time, each word read back at once, to compare with this burst");
    try T.expect(f.paced);
    try T.expectEqual(@as(u32, 2048), f.lists[0][0]);
    // The next list: a word at a time, and with this fault nothing is lost.
    try T.expect(f.install(1, .rgb565, buf_b, 3840));
    try T.expectEqual(Discipline.paced, f.last_discipline);
    try l.expect("a word at a time, each read back at once");
    try l.expect("hvs: every word read back as written at once");
    try l.expect("hvs: the list at 2176 read back as written, twice, 20 ms apart");
    // And the lists work.
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(buf_a, l.m.scanout(1).?.addr);
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try T.expectEqual(buf_b, l.m.scanout(1).?.addr);
}

test "a word that never sticks: that list is not used, nothing shown changed, the paced list after is evidence" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.m.prefillFree(0x20000000);
    l.m.fault.stuck_word = 2068;
    l.attach();
    var f = l.flipper();
    try T.expect(!f.install(0, .rgb565, buf_a, 3840));
    try l.expect(" word 2068: never (reads 20000000);");
    try l.expect("hvs: final check 1 of the list at 2048: 1 of 33 words differ");
    try l.expect("hvs: final check 2, a frame later, of the list at 2048: 1 of 33 words differ");
    try l.expect("hvs: the list at 2048 did not read back whole; that list is not used");
    try T.expectEqual(@as(u32, 0), f.lists[0][0]);
    try T.expect(f.untouched());
    try T.expectEqual(Discipline.burst, f.last_discipline);
    // The one more list the driver writes, paced, for the comparison.
    try T.expect(f.install(1, .rgb565, buf_b, 3840));
    try T.expectEqual(Discipline.paced, f.last_discipline);
    // Declined: lptrs never written, so the marker may go.
    try T.expectEqual(Out.refused, f.flip(0, .rgb565));
    try T.expect(f.revert(.readback));
    try T.expect(f.untouched());
    try T.expectEqual(@as(u32, 0x160), l.m.regs[chanReg(.c, 1, .lptrs) / 4]);
    try T.expectEqual(@as(u64, 0x3f80_0000), l.m.scanout(1).?.addr);
}

test "aliasing: memory the driver does not own changed is said, put back, and nothing more is written" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    // The memory is 2048 words, repeated: our slot at 2048 is words 0..32
    // (13 of them change: the END at 0, the filter kernel at 1..11, and
    // channel 0's first slot at 32; words 12..31 are b0b0b0b0 in both).
    l.m.fault.alias_words = 2048;
    var before: [guard_low]u32 = undefined;
    @memcpy(&before, l.m.mem[0..guard_low]);
    l.attach();
    var f = l.flipper();
    try T.expect(!f.install(0, .rgb565, buf_a, 3840));
    try T.expect(f.foreign_changed and !f.untouched());
    // The read-back alone could not tell: it reads the same words.
    try l.expect("hvs: the list at 2048 read back as written, twice, 20 ms apart");
    try l.expect("hvs: LIST MEMORY THIS DRIVER DOES NOT OWN CHANGED around the first write: 13 words of 0..63 and the live list at 352..384; putting them back as they were");
    try l.expect(" 0 was 80000000 now 6000c004;");
    try l.expect("hvs: put back: 13 of 13 read as they were; the trying marker stays");
    try T.expectEqualSlices(u32, &before, l.m.mem[0..guard_low]);
    // The firmware's list is as it was, and nothing more is written.
    try T.expectEqualSlices(u32, board.list1[0..], l.m.mem[board.list1_at..][0..board.list1.len]);
    const w = l.m.writes;
    try T.expect(!f.install(1, .rgb565, buf_b, 3840));
    try T.expect(f.revert(.foreign));
    try T.expectEqual(w, l.m.writes);
    try T.expect(!f.untouched());
}

test "a context word the HVS writes by itself is left out of the aliasing check" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.m.fault.live_context = true;
    l.attach();
    var f = l.flipper();
    try T.expect(f.install(0, .rgb565, buf_a, 3840));
    try l.expect("unchanged");
    try T.expect(!f.foreign_changed);
}

test "a context word that holds still for the guard's two reads and moves after is not a fault" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.m.fault.live_context = true;
    l.m.fault.context_still = 1;
    l.attach();
    var f = l.flipper();
    try T.expect(f.install(0, .rgb565, buf_a, 3840));
    try l.expect("unchanged");
    try T.expect(!f.foreign_changed);
}

test "the board's memory walks as vc4 walks it: four lists of 257 words, each ended by END" {
    var m = Model.fromBoard();
    const w0 = walk(&m.mem, 32);
    try T.expectEqual(Walk.Stop.end, w0.stop);
    try T.expectEqual(@as(usize, 0), w0.n);
    try T.expectEqual(@as(u32, 8), w0.skipped);
    try T.expectEqual(@as(u32, 288), w0.stopped_at);
    const w1 = walk(&m.mem, 352);
    try T.expectEqual(Walk.Stop.end, w1.stop);
    try T.expectEqual(@as(usize, 1), w1.n);
    try T.expectEqual(@as(u32, 7), w1.skipped);
    try T.expectEqual(@as(u32, 608), w1.stopped_at);
    try T.expectEqual(@as(u32, 356), contextWord(w1.planes[0]));
    // The spare at 992 holds vc4's placeholder in its context word.
    try T.expectEqual(context_placeholder, m.mem[996]);
    // A walk from word 0 ends at once (an END: the empty list there).
    try T.expectEqual(@as(u32, 0), walk(&m.mem, 0).stopped_at);
    // free memory, b0b0b0b0, has bit 31: an END as a control word.
    try T.expect(m.mem[2048] & ctl0_end != 0);
}

test "a list ended by the firmware's 20000000 runs on into the next slot; ended by END it does not" {
    // The lists as the board's second trial wrote them: each element
    // followed by the word after the firmware's (20000000, a disabled
    // 32-word slot), at a 64-word stride. Channel 1 pointed at the
    // first composes all four planes, the last on top.
    var m = Model.fromBoard();
    var mem: [max_mem_words]u32 = undefined;
    const s = snapshot(&m, &mem).?;
    const a = adopt(s, &mem, board.screen).ok;
    var out: [max_elem + 1]u32 = undefined;
    for (0..4) |k| {
        const addr: u64 = 0x2a00_0000 + @as(u64, k) * 0x0100_0000;
        const n = buildList(a, &out, addr, if (k % 2 == 0) .rgb565 else .xrgb8888, if (k % 2 == 0) 3840 else 7680).?;
        out[n - 1] = a.term;
        @memcpy(m.mem[2048 + k * 64 ..][0..n], out[0..n]);
    }
    m.regs[chanReg(.c, 1, .lptrs) / 4] = 0x800;
    m.advance(20);
    try T.expectEqual(@as(usize, 4), m.planesShown(1));
    // The 32-bit list for buffer 1, whose context word the HVS was
    // writing (00008000 at 2244) though it was "not yet shown".
    try T.expectEqual(@as(u64, 0x2d00_0000), m.scanout(1).?.addr);
    // As built now, each list ends with END: one plane.
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    try T.expect(f.install(0, .xrgb8888, buf_a, 7680));
    try T.expect(f.install(1, .xrgb8888, buf_b, 7680));
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(@as(usize, 1), l.m.planesShown(1));
    try T.expectEqual(buf_a, l.m.scanout(1).?.addr);
    try T.expectEqual(ctl0_end, l.m.mem[2048 + 32]);
}

/// A flipper on the board's model with both 5-6-5 lists installed.
fn twoLists(l: *Logged) !Flipper(Model) {
    l.attach();
    var f = l.flipper();
    try T.expect(f.install(0, .rgb565, buf_a, 3840));
    try T.expect(f.install(1, .rgb565, buf_b, 3840));
    return f;
}

test "a stray word in the next list is said, written again, verified, and the flip made" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    // Something writes our list memory after the check (the board's
    // first trial saw 20000000 at 2068, offset 20).
    l.m.mem[2176 + 20] = 0x20000000;
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try l.expect("hvs: the next list at 2176 (buffer 1, rgb565) changed since it was written: 1 word(s): +20 (2196) read 20000000 wrote b0b0b0b0; written again: verified");
    try T.expectEqual(buf_b, l.m.scanout(1).?.addr);
    try T.expectEqual(@as(u32, 0xb0b0b0b0), l.m.mem[2196]);
    try T.expectEqual(@as(u32, 1), f.repairs);
    try T.expectEqual(@as(u32, 1), f.repair_presents);
    // The summary: the flips, the checks, the repair by offset.
    f.summary("kept");
    try l.expect("hvs: trial summary (kept): 2 flips, 3 list checks, 1 words repaired in 1 presents; the context word (+4, the HVS's, not verified) always read as written");
    try l.expect("hvs: trial summary, repairs by offset in the list: +20: 1x, found 20000000;");
}

test "a stray END in the shown list is repaired at the next present" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    // An END written into the live list, a frame after the channel is
    // first seen running ours.
    l.m.addStray(.{ .word = 2048 + 8, .value = ctl0_end, .after_flip = 1 });
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    l.m.advance(60);
    try T.expectEqual(@as(u32, ctl0_end), l.m.mem[2056]);
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try l.expect("hvs: the shown list at 2048 (buffer 0, rgb565) changed since it was written: 1 word(s): +8 (2056) read 80000000 wrote b0b0b0b0; written again: verified");
    try T.expectEqual(@as(u32, 0xb0b0b0b0), l.m.mem[2056]);
    try T.expectEqual(@as(u32, 1), f.repairs);
    // A clean present after: nothing more said, and the row is broken.
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(@as(u32, 0), f.in_a_row);
}

test "the context word of a list not yet shown is the HVS's: not counted, not repaired" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    try T.expect(f.install(1, .xrgb8888, buf_b, 7680));
    try T.expectEqual(@as(u32, context_placeholder), l.m.mem[2240 + 4]);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    // The board's second trial: 00008000 in word +4 of the list at 2240.
    l.m.mem[2240 + 4] = 0x00008000;
    try T.expectEqual(Out.shown, f.flip(1, .xrgb8888));
    try T.expectEqual(@as(u32, 0), f.repairs);
    try T.expectEqual(@as(u32, 0x00008000), l.m.mem[2244]);
    try T.expect(!l.has("changed since it was written"));
    f.summary("kept");
    try l.expect("the context word (+4, the HVS's, not verified) read other than written 1 times, last 00008000");
    try l.expect("hvs: trial summary: no list word needed a repair");
}

test "a storm: 3 presents in a row needing a repair go back to the firmware's list" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    // Something writes both lists at every frame.
    l.m.addStray(.{ .word = 2048 + 20, .value = 0x20000000, .every = 1 });
    l.m.addStray(.{ .word = 2176 + 20, .value = 0x20000000, .every = 1 });
    l.m.advance(20);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try T.expectEqual(@as(u32, 2), f.in_a_row);
    try T.expectEqual(Out.reverted, f.flip(0, .rgb565));
    try l.expect("hvs: repairs past the bound (3 presents in a row needed a repair): more than 8 words repaired in any 10 s, or 3 presents in a row needing a repair");
    try l.expect("hvs: REVERT (the lists kept changing after they were written: ");
    try T.expectEqual(@as(u32, 0x160), l.m.regs[chanReg(.c, 1, .lptrs) / 4]);
    try T.expectEqual(@as(u64, 0x3f80_0000), l.m.scanout(1).?.addr);
}

test "a storm: more than 8 words repaired within 10 s, before anything is shown" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    for (10..19) |i| l.m.mem[2048 + i] = 0x20000000;
    try T.expectEqual(Out.reverted, f.flip(0, .rgb565));
    try l.expect("hvs: repairs past the bound (more than 8 words repaired within 10 s)");
    try l.expect("hvs: reverted before any flip (the lists kept changing");
    try T.expectEqual(@as(u32, 0x160), l.m.regs[chanReg(.c, 1, .lptrs) / 4]);
    try T.expect(f.untouched());
}

test "a word written again that does not stick: that list is never shown" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    l.m.mem[2196] = 0x20000000;
    l.m.fault.stuck_word = 2196;
    try T.expectEqual(Out.reverted, f.flip(1, .rgb565));
    try l.expect("+20 (2196) read 20000000 wrote b0b0b0b0; written again: STILL WRONG");
    try l.expect(" +20 reads 20000000 (wrote b0b0b0b0);");
    try l.expect("hvs: A WRITE DID NOT LAND (a repair at a present): 1 word(s) of the list at 2176 wrong on all 4 reads: +20 (2196) read 20000000 wrote b0b0b0b0;");
    try T.expectEqual(@as(u32, 1), f.lost_writes);
    try l.expect("hvs: the list at 2176 is not shown: a word written again in it did not read back");
    try T.expectEqual(@as(u32, 0x160), l.m.regs[chanReg(.c, 1, .lptrs) / 4]);
    try T.expect(!f.untouched());
}

test "repairs now and then: said word for word eight times, then counted" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    var f = try twoLists(&l);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    for (0..12) |_| {
        l.m.mem[2176 + 20] = 0x20000000;
        try T.expectEqual(Out.shown, f.flip(1, .rgb565));
        try T.expectEqual(Out.shown, f.flip(0, .rgb565));
        l.m.advance(3000);
    }
    try T.expectEqual(@as(u32, 12), f.repairs);
    try T.expectEqual(@as(usize, repair_said_max), std.mem.count(u8, l.lines.items, "changed since it was written"));
    try l.expect("hvs: (repairs from here on are counted, said every tenth, and summed at the end)");
    try l.expect("hvs: 10 words repaired so far, in 10 presents");
    f.summary("reverted");
    try l.expect("hvs: trial summary (reverted): 25 flips, ");
    try l.expect("12 words repaired in 12 presents");
}

test "misreads: a trial whose reads come back wrong now and then repairs nothing, reverts nothing, and counts them" {
    // The board's kept trial (2026-12-11): about 2 reads in 1000 came
    // back as the list vocabulary or another word. Here one in 37.
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.m.fault.glitch = .{ .every = 37 };
    l.m.fault.live_context = true;
    var f = try twoLists(&l);
    try T.expect(f.install(0, .xrgb8888, buf_a, 7680));
    try T.expect(f.install(1, .xrgb8888, buf_b, 7680));
    try T.expect(!f.foreign_changed);
    var k: u32 = 0;
    while (k < 300) : (k += 1) {
        try T.expectEqual(Out.shown, f.flip(@intCast(k % 2), if (k % 3 == 0) .rgb565 else .xrgb8888));
        l.m.advance(17);
    }
    try T.expectEqual(Flipper(Model).State.flipped, f.state);
    try T.expectEqual(@as(u32, 0), f.repairs);
    try T.expectEqual(@as(u32, 0), f.lost_writes);
    try T.expect(f.mis.total > 100);
    try T.expect(!l.has("changed since it was written"));
    try T.expect(!l.has("DID NOT LAND"));
    try l.expect("hvs: list memory reads that came back wrong and then right (misreads, not changes): ");
    // Said at the first and then at most every 30 s: 300 presents of
    // 17 ms are 5 s, so once.
    try T.expectEqual(@as(usize, 1), std.mem.count(u8, l.lines.items, "(misreads, not changes)"));
    f.summary("kept");
    try l.expect("hvs: trial summary (kept): misreads (a read wrong, then right; not changes): ");
    try l.expect(" per million), read as 20000000 x");
    try l.expect("; writes that did not land: 0");
    try l.expect("hvs: trial summary: no list word needed a repair");
}

test "misreads and a real change together: the change is repaired and said, the misreads counted apart" {
    var l = Logged.init(Model.fromBoard());
    defer l.deinit();
    l.m.fault.glitch = .{ .every = 41 };
    var f = try twoLists(&l);
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    l.m.mem[2176 + 20] = 0x20000000;
    try T.expectEqual(Out.shown, f.flip(1, .rgb565));
    try l.expect("hvs: the next list at 2176 (buffer 1, rgb565) changed since it was written: 1 word(s): +20 (2196) read 20000000 wrote b0b0b0b0; written again: verified");
    try T.expectEqual(@as(u32, 1), f.repairs);
    try T.expectEqual(@as(u32, 0xb0b0b0b0), l.m.mem[2196]);
    try T.expect(f.mis.total > 0);
    try T.expectEqual(@as(u32, 0), f.lost_writes);
}

test "adoption survives misreads: the snapshot reads until three spaced reads agree, and the list adopted is read again" {
    var clean = Model.fromBoard();
    var cmem: [max_mem_words]u32 = undefined;
    const cs = snapshot(&clean, &cmem).?;
    try T.expect(cs.late == 0 and cs.unsettled == 0);
    const ca = adopt(cs, &cmem, board.screen).ok;
    var m = Model.fromBoard();
    m.fault.glitch = .{ .every = 5 };
    var mem: [max_mem_words]u32 = undefined;
    const s = snapshot(&m, &mem).?;
    try T.expectEqualSlices(u32, &cmem, &mem);
    try T.expect(s.late > 0 and s.unsettled == 0);
    const a = adopt(s, &mem, board.screen).ok;
    try T.expectEqualSlices(u32, &ca.words, &a.words);
    const c = confirm(&m, s, &mem, board.screen, a).ok;
    try T.expectEqual(@as(u32, 0), c.corrected);
    // Reads that never agree are counted.
    var w = Model.fromBoard();
    w.fault.glitch = .{ .every = 2 };
    const s2 = snapshot(&w, &mem).?;
    try T.expect(s2.unsettled > 0);
}

test "a misread that back-to-back reads agree on is not adopted: the settle's reads are spaced" {
    // The board, 2026-12-12: word 483 (in a disabled slot of the
    // firmware's list) read 20000000 on two reads in a row at adoption
    // and its true value on all four spaced reads after. Two
    // back-to-back reads (no register read between, so one fetch
    // window here) agree on the misread; the settle's spaced reads do
    // not.
    var m = Model.fromBoard();
    const truth = m.mem[483];
    try T.expect(truth != 0x20000000);
    m.fault.correlated = .{ .word = 483, .value = 0x20000000 };
    try T.expectEqual(@as(u32, 0x20000000), m.rd(memOffOf(483)));
    try T.expectEqual(@as(u32, 0x20000000), m.rd(memOffOf(483)));
    m.fault.correlated.?.hit = 0;
    m.fault.correlated.?.at = null;
    var mem: [max_mem_words]u32 = undefined;
    const s = snapshot(&m, &mem).?;
    try T.expectEqual(truth, mem[483]);
    try T.expect(s.late == 1 and s.unsettled == 0);
    const a = adopt(s, &mem, board.screen).ok;
    try T.expectEqual(@as(u32, 0), confirm(&m, s, &mem, board.screen, a).ok.corrected);
}

test "a misread adopted is corrected at the reading again; a list that moves is still declined" {
    // A misread that lands in three spaced reads in a row (more than
    // the board showed) is adopted; the reading again sees the true
    // word on all four reads, corrects the copy and says so.
    var m = Model.fromBoard();
    const truth = m.mem[483];
    m.fault.correlated = .{ .word = 483, .value = 0x20000000, .windows = settle_agree };
    var mem: [max_mem_words]u32 = undefined;
    const s = snapshot(&m, &mem).?;
    try T.expectEqual(@as(u32, 0x20000000), mem[483]);
    const a = adopt(s, &mem, board.screen).ok;
    const c = confirm(&m, s, &mem, board.screen, a).ok;
    try T.expectEqual(@as(u32, 1), c.corrected);
    try T.expectEqual(@as(u32, 483), c.first);
    try T.expectEqual(@as(u32, 0x20000000), c.was);
    try T.expectEqual(truth, c.is);
    try T.expectEqual(truth, mem[483]);
    try T.expectEqual(a.head, c.a.head);
    // A corrected word that changes the list's shape is decided again:
    // a disabled slot's first word (480) misread as END (80000000, of
    // the vocabulary) is adopted as a list ending there; corrected, the
    // list runs on to its END at 608, and that is what is adopted.
    var m2 = Model.fromBoard();
    m2.fault.correlated = .{ .word = 480, .value = ctl0_end, .windows = settle_agree };
    var mem2: [max_mem_words]u32 = undefined;
    const s2 = snapshot(&m2, &mem2).?;
    const a2 = adopt(s2, &mem2, board.screen).ok;
    try T.expectEqual(@as(u32, 480), a2.list_end);
    const c2 = confirm(&m2, s2, &mem2, board.screen, a2).ok;
    try T.expectEqual(@as(u32, 1), c2.corrected);
    try T.expectEqual(@as(u32, 608), c2.a.list_end);
    try T.expectEqual(@as(u32, 0x20000000), c2.is);
    // A word in the list that reads differently at every read: its
    // later reads disagree among themselves, declined.
    var mv = Model.fromBoard();
    var mvmem: [max_mem_words]u32 = undefined;
    const sv = snapshot(&mv, &mvmem).?;
    const av = adopt(sv, &mvmem, board.screen).ok;
    mv.fault.counting_word = 483;
    const nv = confirm(&mv, sv, &mvmem, board.screen, av).no;
    try T.expect(std.mem.indexOf(u8, nv.text(), "word 483 of the firmware's list read") != null);
    try T.expect(std.mem.endsWith(u8, nv.text(), "(a list that moves)"));
    // A word that keeps changing to a steady new value between each
    // reading again: corrected twice, then declined.
    var ch = Model.fromBoard();
    var chmem: [max_mem_words]u32 = undefined;
    const sc = snapshot(&ch, &chmem).?;
    const ac = adopt(sc, &chmem, board.screen).ok;
    const Stepping = struct {
        m: *Model,
        n: u32 = 0,
        pub fn rd(t: *@This(), off: u32) u32 {
            // Each pass of the reading again over the list (one read of
            // word 483 when it holds) sees 483 one higher.
            if (off == memOffOf(483)) {
                t.n += 1;
                if (t.n % verify_reads == 1) t.m.mem[483] +%= 1;
            }
            return t.m.rd(off);
        }
    };
    var st: Stepping = .{ .m = &ch };
    const nc = confirm(&st, sc, &chmem, board.screen, ac).no;
    try T.expect(std.mem.indexOf(u8, nc.text(), "words were corrected (a list that moves)") != null);
}

/// The model's pixel valve as the driver's bus sees it.
const TestPv = struct {
    m: *Model,
    pub fn rd(p: *TestPv, off: u32) u32 {
        return p.m.pvRd(off);
    }
    pub fn wr(p: *TestPv, off: u32, v: u32) void {
        p.m.pvWr(off, v);
    }
};

/// The driver's interrupt path on the model, as the kernel delivers a
/// level line (masked from delivery until acked): time passes a
/// millisecond at a time and each rise is handled at once. True when a
/// buffer flip's outcome came of an interrupt.
fn vblankFor(m: *Model, pv: *TestPv, v: *Vblank, f: *Flipper(Model), ms: u64) bool {
    var told = false;
    for (0..ms) |_| {
        m.advance(1);
        if (!m.pvLine()) continue;
        const c = channel(0, 0, m.rd(chanReg(.c, 1, .status)), 0, 0);
        if (v.at(pv, c.frame_count, c.line, m.now).ours and f.atVblank()) told = true;
    }
    return told;
}

test "the vertical blank: one bit enabled, one bit cleared, the timing never written; INTEN in use is left alone" {
    var m = Model.fromBoard();
    var pv: TestPv = .{ .m = &m };
    var v: Vblank = .{};
    // A stale latch from before is cleared, only the one bit enabled.
    m.advance(20);
    try T.expect(m.pv[pv_intstat / 4] & pv_int_vfp_start != 0);
    try T.expect(!m.pvLine());
    try T.expectEqual(Vblank.Begin.ok, v.begin(&pv));
    try T.expectEqual(pv_vblank_bit, m.pv[pv_inten / 4]);
    try T.expect(m.pv[pv_intstat / 4] & pv_vblank_bit == 0);
    // The other events stay latched (not ours to clear) and raise
    // nothing: the line is an enabled latch.
    try T.expect(m.pv[pv_intstat / 4] & pv_int_vact_start != 0);
    try T.expect(!m.pvLine());
    // An interrupt a frame, each cleared by writing its bit alone.
    var irqs: u32 = 0;
    var t: u64 = 0;
    while (t < 160) : (t += 1) {
        m.advance(1);
        if (!m.pvLine()) continue;
        const c = channel(0, 0, m.rd(chanReg(.c, 1, .status)), 0, 0);
        try T.expect(v.at(&pv, c.frame_count, c.line, m.now).ours);
        try T.expect(!m.pvLine());
        try T.expect(m.pv[pv_intstat / 4] & pv_int_vact_start != 0);
        irqs += 1;
    }
    try T.expectEqual(@as(u32, 10), irqs);
    try T.expectEqual(@as(u32, 0), v.s.missed);
    try T.expectEqual(@as(?[]const u8, null), Vblank.verdict(irqs, v.s.not_ours, 10));
    // A frame not handled: the next interrupt says one frame missed.
    m.advance(32);
    const c = channel(0, 0, m.rd(chanReg(.c, 1, .status)), 0, 0);
    try T.expectEqual(@as(u32, 2), v.at(&pv, c.frame_count, c.line, m.now).moved);
    try T.expectEqual(@as(u32, 1), v.s.missed);
    // The end: INTEN as found, nothing else in the block ever written.
    v.end(&pv);
    try T.expectEqual(@as(u32, 0), m.pv[pv_inten / 4]);
    try T.expectEqual(@as(u32, 0), m.pv_other_writes);
    try T.expectEqualSlices(u32, board_pv[0..9], m.pv[0..9]);
    // INTEN already holding someone's bits: nothing written, said busy.
    var m2 = Model.fromBoard();
    m2.pv[pv_inten / 4] = pv_int_vid_idle;
    var pv2: TestPv = .{ .m = &m2 };
    var v2: Vblank = .{};
    try T.expectEqual(Vblank.Begin{ .busy = pv_int_vid_idle }, v2.begin(&pv2));
    try T.expectEqual(pv_int_vid_idle, m2.pv[pv_inten / 4]);
    try T.expect(!v2.on);
    // The verdicts on a try that went wrong.
    try T.expect(Vblank.verdict(0, 0, 15) != null);
    try T.expect(Vblank.verdict(2, 0, 15) != null);
    try T.expect(Vblank.verdict(15, 5, 15) != null);
    try T.expect(Vblank.verdict(40, 0, 15) != null);
    try T.expect(Vblank.verdict(5, 0, 15) != null);
    try T.expectEqual(@as(?[]const u8, null), Vblank.verdict(14, 0, 15));
    // A silent pixel valve raises nothing.
    var m3 = Model.fromBoard();
    m3.fault.pv_silent = true;
    var pv3: TestPv = .{ .m = &m3 };
    var v3: Vblank = .{};
    try T.expectEqual(Vblank.Begin.ok, v3.begin(&pv3));
    m3.advance(250);
    try T.expect(!m3.pvLine());
    // The costs' line fits the log's 256 bytes with big numbers in it.
    var line: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    w.writeAll("hvs: vblank: ") catch {};
    const big: VblankStats = .{ .irqs = 99999, .not_ours = 99999, .missed = 99999, .still = 99999, .line_min = 2159, .line_max = 2250, .line_sum = 2200 * 99999, .us_sum = 99999 * 99999, .us_max = 999999 };
    const fs: Stats = .{ .at_vblank = 99999, .vb_after = .{ 99999, 99999, 99999 } };
    big.write(&w, 5000, &fs);
    try T.expect(w.buffered().len < line.len);
    try T.expect(std.mem.endsWith(u8, w.buffered(), "99999/99999/99999)"));
}

test "flips by the vertical blank: seen taken at the first interrupt after lptrs, asks answered from it" {
    var m = Model.fromBoard();
    var f = try flipperOn(&m);
    f.check_period_ms = check_period_default_ms;
    f.vblank_mode = true;
    var pv: TestPv = .{ .m = &m };
    var v: Vblank = .{};
    try T.expectEqual(Vblank.Begin.ok, v.begin(&pv));
    try T.expectEqual(Out.queued, f.flipAsync(0, .rgb565));
    // The frame passes but no interrupt is handled: the question is
    // answered from the last vertical blank, and the tick does not look.
    m.advance(frame_wait_ms);
    try T.expectEqual(buf_a, m.scanout(1).?.addr);
    try T.expectEqual(Out.pending, f.report(false));
    try T.expectEqual(Doubt.none, f.watch());
    try T.expect(f.pending != null);
    // The interrupt, latched meanwhile, handled: taken, and the
    // compositor is to be told.
    try T.expect(vblankFor(&m, &pv, &v, &f, 1));
    try T.expectEqual(Out.shown, f.report(false));
    try T.expectEqual(@as(u32, 1), f.stats.at_vblank);
    // A run of flips, one asked as soon as the last was told: each seen
    // at the first vertical blank after its write.
    var buf: u1 = 1;
    for (0..30) |_| {
        try T.expectEqual(Out.queued, f.flipAsync(buf, .rgb565));
        try T.expect(vblankFor(&m, &pv, &v, &f, 17));
        try T.expectEqual(Out.shown, f.report(false));
        try T.expectEqual(if (buf == 0) buf_a else buf_b, m.scanout(1).?.addr);
        buf = ~buf;
    }
    try T.expectEqual(@as(u32, 31), f.stats.at_vblank);
    try T.expectEqual(@as(u32, 31), f.stats.vb_after[0]);
    try T.expectEqual(@as(u32, 0), f.stats.vb_after[2]);
    try T.expectEqual(@as(u32, 0), f.stats.waited);
    // No vertical blank but its own: the interrupts with nothing pending
    // tell no one.
    try T.expect(!vblankFor(&m, &pv, &v, &f, 100));
    try T.expectEqual(@as(u32, 0), m.pv_other_writes);
    // Never taken: given up at the third vertical blank, the firmware's
    // list back, and that outcome told.
    m.fault.ignore_lptrs = true;
    try T.expectEqual(Out.queued, f.flipAsync(buf, .rgb565));
    try T.expect(vblankFor(&m, &pv, &v, &f, 3 * 17));
    try T.expectEqual(Out.reverted, f.report(false));
    try T.expectEqual(@as(u32, 0x160), m.regs[chanReg(.c, 1, .lptrs) / 4]);
}

test "flips by the vertical blank while the pointer moves faster than frames: a flip each frame, seen at its interrupt" {
    var rig: PtrRig = .{ .m = Model.fromBoard(), .bufa = &.{}, .bufb = &.{}, .ia = &.{}, .ib = &.{} };
    try rig.init();
    defer rig.deinit();
    const f = &rig.f;
    const m = &rig.m;
    m.frame_ms = 17;
    try T.expectEqual(Out.shown, f.flip(0, .rgb565));
    try T.expectEqual(Out.queued, f.pointer(.{ .x = 10, .y = 10, .shown = true }));
    try T.expectEqual(Out.shown, f.report(true));
    f.vblank_mode = true;
    var pv: TestPv = .{ .m = m };
    var v: Vblank = .{};
    try T.expectEqual(Vblank.Begin.ok, v.begin(&pv));
    var x: i32 = 10;
    var buf: u1 = 1;
    var presents: u32 = 0;
    var t: u64 = 0;
    while (t < 1000) {
        try T.expectEqual(Out.queued, f.flipAsync(buf, .rgb565));
        presents += 1;
        const t_flip = t;
        while (true) {
            const told = vblankFor(m, &pv, &v, f, 4);
            t += 4;
            x += 3;
            try T.expectEqual(Out.queued, f.pointer(.{ .x = x, .y = 10, .shown = true }));
            if (told) break;
            try T.expectEqual(Out.pending, f.report(false));
            try T.expect(t - t_flip <= 17 + 4);
        }
        try T.expectEqual(Out.shown, f.report(false));
        try T.expectEqual(if (buf == 0) buf_a else buf_b, m.scanout(1).?.addr);
        buf = ~buf;
    }
    try T.expect(presents >= 45);
    try T.expectEqual(presents, f.stats.at_vblank);
    try T.expectEqual(@as(u32, 0), f.stats.waited);
    try T.expectEqual(@as(u32, 0), f.repairs);
}

test "the frame clock: the blank from the least delayed interrupts, the period from a span's ends, kept across spans" {
    const P: u64 = 903_000; // 54 MHz at 59.8 Hz
    const t0: u64 = 1_000_000_000;
    var c: FrameClock = .{};
    // Delays of up to 50,000 ticks (about a millisecond), none early, a
    // few of them none at all.
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    var k: u64 = 0;
    while (k < 100) : (k += 1) {
        const d: u64 = if (k % 7 == 0) 0 else r.uintLessThan(u64, 50_000);
        c.sample(t0 + k * P + d, 1);
        if (k < 59) try T.expectEqual(@as(?u64, null), c.latest());
    }
    // The period from the least delayed samples near each end: exact
    // (to the integer division), and the latest blank exact too.
    try T.expect(c.period + 20 >= P and c.period <= P + 20);
    const l = c.latest().?;
    try T.expect(l + 2000 >= t0 + 99 * P and l <= t0 + 99 * P + 2000);
    try T.expect(c.at(98).? + 2000 >= t0 + 98 * P and c.at(98).? <= t0 + 98 * P + 2000);
    try T.expect(c.fresh(t0 + 100 * P, 3));
    try T.expect(!c.fresh(t0 + 104 * P, 3));
    // A flip taken at the latest interrupt: its blank's time.
    c.markTaken();
    try T.expectEqual(c.latest().?, c.takenAt());
    // A new span (the interrupt slept): the period kept, a blank offered
    // after `ready_samples`, a missed interrupt (two frames) placed right.
    c.restart();
    try T.expectEqual(@as(u64, 0), c.takenAt());
    k = 500;
    var n: u32 = 0;
    while (n < FrameClock.ready_samples) : (n += 1) {
        try T.expectEqual(@as(?u64, null), c.latest());
        const step: u32 = if (n == 3) 2 else 1;
        if (n != 0) k += step;
        c.sample(t0 + k * P + 30_000, if (n == 0) 1 else step);
    }
    const l2 = c.latest().?;
    try T.expect(l2 + 2000 >= t0 + k * P + 30_000 and l2 <= t0 + k * P + 30_000 + 2000);
    // A counter that did not move places nothing.
    const before = c.n;
    c.sample(t0 + k * P + 40_000, 0);
    try T.expectEqual(before, c.n);
    // Big delays now and then do not move the estimate: it is the lowest.
    k += 1;
    c.sample(t0 + k * P + 800_000, 1);
    try T.expect(c.latest().? <= t0 + k * P + 30_000 + 2000);
}

test "the vertical blank asleep: off when nobody needs it, on for the next flip, that flip seen at the blank after it, nothing counted missed" {
    var m = Model.fromBoard();
    var f = try flipperOn(&m);
    f.check_period_ms = 1 << 40;
    f.vblank_mode = true;
    var pv: TestPv = .{ .m = &m };
    var v: Vblank = .{};
    try T.expectEqual(Vblank.Begin.ok, v.begin(&pv));
    try T.expectEqual(Out.queued, f.flipAsync(0, .rgb565));
    try T.expect(vblankFor(&m, &pv, &v, &f, 17));
    try T.expectEqual(Out.shown, f.report(false));
    // Asleep: INTEN as found, our latch cleared; the frames go on, the
    // blank latches in INTSTAT, and nothing is raised.
    v.sleep(&pv);
    try T.expect(v.asleep and v.on);
    try T.expectEqual(@as(u32, 0), m.pv[pv_inten / 4]);
    m.advance(300);
    try T.expect(m.pv[pv_intstat / 4] & pv_vblank_bit != 0);
    try T.expect(!m.pvLine());
    try T.expect(!vblankFor(&m, &pv, &v, &f, 100));
    // Awake for a flip: the stale latch cleared before the bit is
    // enabled (no rise at no blank), the flip written after, seen at the
    // first blank after it; the frames slept through are not missed.
    const missed0 = v.s.missed;
    try T.expect(v.wake(&pv, m.now));
    try T.expect(!m.pvLine());
    try T.expectEqual(pv_vblank_bit, m.pv[pv_inten / 4]);
    const vb_first = f.stats.vb_after[0];
    try T.expectEqual(Out.queued, f.flipAsync(1, .rgb565));
    try T.expect(vblankFor(&m, &pv, &v, &f, 17));
    try T.expectEqual(Out.shown, f.report(false));
    try T.expectEqual(buf_b, m.scanout(1).?.addr);
    try T.expectEqual(vb_first + 1, f.stats.vb_after[0]);
    try T.expectEqual(missed0, v.s.missed);
    // The race: woken, and a blank comes before the flip's write (its
    // interrupt handled after the write). Not taken at that one (the
    // counter has not moved since the write), taken at the next.
    v.sleep(&pv);
    m.advance(200);
    try T.expect(v.wake(&pv, m.now));
    while (!m.pvLine()) m.advance(1);
    try T.expectEqual(Out.queued, f.flipAsync(0, .rgb565));
    const c = channel(0, 0, m.rd(chanReg(.c, 1, .status)), 0, 0);
    try T.expect(v.at(&pv, c.frame_count, c.line, m.now).ours);
    try T.expect(!f.atVblank());
    try T.expectEqual(Out.pending, f.report(false));
    try T.expectEqual(buf_b, m.scanout(1).?.addr);
    try T.expect(vblankFor(&m, &pv, &v, &f, 17));
    try T.expectEqual(Out.shown, f.report(false));
    try T.expectEqual(buf_a, m.scanout(1).?.addr);
    try T.expectEqual(missed0, v.s.missed);
    try T.expectEqual(@as(u32, 0), m.pv_other_writes);
    // The end while asleep: INTEN as found.
    v.sleep(&pv);
    v.end(&pv);
    try T.expect(!v.on and !v.asleep);
    try T.expectEqual(@as(u32, 0), m.pv[pv_inten / 4]);
    // A valve that falls silent when woken: nothing comes (the driver's
    // tick calls that the vertical blank lost, a doubt as ever).
    var m2 = Model.fromBoard();
    m2.fault.silent_at_wake = true;
    var pv2: TestPv = .{ .m = &m2 };
    var v2: Vblank = .{};
    try T.expectEqual(Vblank.Begin.ok, v2.begin(&pv2));
    m2.advance(40);
    try T.expect(m2.pvLine());
    _ = v2.at(&pv2, 0, 0, m2.now);
    v2.sleep(&pv2);
    m2.advance(100);
    try T.expect(v2.wake(&pv2, m2.now));
    m2.advance(250);
    try T.expect(!m2.pvLine());
    // The sleep's line fits the log's 256 bytes at its widest.
    var line: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    w.writeAll("hvs: vblank sleep: ") catch {};
    const big: SleepStats = .{ .spells = 99999, .slept_ms = 99_999_999, .by_flip = 99999, .by_ptr = 99999, .by_clock = 99999, .first_after = .{ 99999, 99999, 99999 } };
    big.write(&w, 99_999_999);
    try T.expect(w.buffered().len < line.len);
    try T.expect(std.mem.endsWith(u8, w.buffered(), "99999/99999/99999"));
}

test "a present that misses its blank costs one frame: the HVS takes lptrs before the interrupt, a flip written between is shown whole at the next" {
    var m = Model.fromBoard();
    m.fault.latch_lead_ms = 4;
    var f = try flipperOn(&m);
    f.check_period_ms = 1 << 40;
    f.vblank_mode = true;
    var pv: TestPv = .{ .m = &m };
    var v: Vblank = .{};
    try T.expectEqual(Vblank.Begin.ok, v.begin(&pv));
    try T.expectEqual(Out.queued, f.flipAsync(0, .rgb565));
    try T.expect(vblankFor(&m, &pv, &v, &f, 40));
    try T.expectEqual(Out.shown, f.report(false));
    // The interrupt comes 4 ms after the HVS's frame start.
    const frameNow = struct {
        fn count(mm: *Model) u32 {
            return channel(0, 0, mm.rd(chanReg(.c, 1, .status)), 0, 0).frame_count;
        }
    }.count;
    // Made: written 2 ms before a frame starts, taken at that frame and
    // told at its interrupt, 6 ms after the write.
    while (m.next_frame - m.now != 2) m.advance(1);
    try T.expectEqual(Out.queued, f.flipAsync(1, .rgb565));
    const t_made = m.now;
    try T.expect(vblankFor(&m, &pv, &v, &f, 6));
    try T.expectEqual(Out.shown, f.report(false));
    try T.expectEqual(t_made + 6, m.now);
    try T.expectEqual(buf_b, m.scanout(1).?.addr);
    // Missed: written 1 ms after a frame started (before its interrupt).
    // The buffer before stays on the screen, whole, through that frame;
    // the new one is taken at the next frame start and told at its
    // interrupt: one frame late, no more.
    const second0 = f.stats.vb_after[1];
    const c0 = frameNow(&m);
    while (frameNow(&m) == c0) m.advance(1);
    m.advance(1);
    try T.expectEqual(Out.queued, f.flipAsync(0, .rgb565));
    const t_miss = m.now;
    var told_at: ?u64 = null;
    var t: u64 = 0;
    while (t < 40) : (t += 1) {
        m.advance(1);
        // Until the frame after, the screen is the buffer before.
        if (m.now < t_miss + 15) try T.expectEqual(buf_b, m.scanout(1).?.addr);
        if (!m.pvLine()) continue;
        const c = channel(0, 0, m.rd(chanReg(.c, 1, .status)), 0, 0);
        if (v.at(&pv, c.frame_count, c.line, m.now).ours and f.atVblank() and told_at == null) told_at = m.now;
    }
    try T.expectEqual(Out.shown, f.report(false));
    try T.expectEqual(buf_a, m.scanout(1).?.addr);
    // Its own frame's interrupt (3 ms after the write) did not tell; the
    // next one (a frame later) did.
    try T.expectEqual(t_miss + 3 + m.frame_ms, told_at.?);
    try T.expectEqual(second0 + 1, f.stats.vb_after[1]);
}
