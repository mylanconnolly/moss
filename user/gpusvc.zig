//! virtio-gpu (device type 16), in userspace — moss's display server.
//! Stage 1 brings up scanout 0 and proves the whole 2D path: negotiate
//! and set up the control queue, GET_DISPLAY_INFO, create a
//! host resource, attach a guest-memory backing for it, fill the
//! framebuffer with a known colour, set it as the scanout, transfer it to
//! the host and flush — then confirm the device accepted every command
//! and read its own backing back before logging "gpu: scanout up". The
//! host side of the drill screendumps the scanout over QMP and checks the
//! pixels are that colour.
//!
//! The framebuffer (1280x1024x4 = 1280 pages) is larger than dma_alloc's
//! per-call cap, so its backing is a scatter-gather list of chunks —
//! exactly what RESOURCE_ATTACH_BACKING takes. A solid fill needs no
//! offset arithmetic across chunks (every chunk holds the same pattern);
//! glyph rendering, when the terminal (a surface client) arrives, will.
//!
//! Same driver interface as the other virtio drivers (device cap over the
//! boot channel, IRQ-as-notification, DMA grant); the surface protocol
//! that clients drive comes in the next stage.

const std = @import("std");
const shared = @import("shared");
const ui = @import("mosslib").ui;
const edid = @import("mosslib").edid;
const usys = @import("usys.zig");
const virtio = @import("virtio.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("gpusvc"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

// The device arrives over the boot channel (BootReq cap{device}).
var dev_h: u64 = 0;

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    const control = usys.chanMint(chan_h, control_badge);
    if (control.err != .ok) usys.exit(168);
    const setup = boot.takeExport(chan_h, control.data[1]);
    _ = usys.capDrop(control.data[1]);
    dev_h = setup.device(.gpu);
    if (dev_h == 0) {
        // No virtio-gpu: a frame buffer the firmware shows, then, and
        // the firmware's driver to ask what it is. Chosen by what the
        // unit file gave, not found by trying.
        plain_dev = setup.device(.framebuffer);
        plain_fw = setup.cap(.firmware);
        if (plain_dev == 0 or plain_fw == 0) usys.exit(169);
        plain = true;
    }
    keys_chan = setup.cap(.keys);
    again_chan = setup.cap(.again);
    late_chan = setup.cap(.late);
    // The font service (optional): the keep question's text and theme.
    font_chan = setup.cap(.font);
    ptr_chan = setup.cap(.ptr);
    // The trusted-path token: the seat gives it to the compositor and to
    // the login greeter alike. A client that presents it over
    // `attach_trusted` earns a badged channel whose surfaces are the
    // login surface. No token (the display-only drills) = no trusted path.
    const sec = setup.secret();
    if (sec.len >= 8) trust_token = std.mem.readInt(u64, sec[0..8], .little);
    gpudrv(log_h, chan_h);
}

// ------------------------------------------------------------ constants

const desc_f_next = 1;
const desc_f_write = 2;

var fb_w: u32 = 1280;
var fb_h: u32 = 1024;
const fb_bpp = 4;
var fb_stride: usize = 1280 * fb_bpp;
const fb_pages = shared.display.max_pages;
const chunk_pages = 64; // dma_alloc's per-call cap; big chunks keep the
// framebuffer's mapping-window count low so the
// compositor stays well under a domain's max_mappings alongside its surfaces.
const n_chunks = (fb_pages + chunk_pages - 1) / chunk_pages;

const q_ctl = 0;
const q_num = 16;

// virtio-gpu control commands (§5.7.6.7) and responses.
const cmd_get_display_info = 0x0100;
const cmd_get_edid = 0x010a;
const resp_ok_edid = 0x1104;
const f_edid: u32 = 1 << 1; // VIRTIO_GPU_F_EDID
const cmd_resource_create_2d = 0x0101;
const cmd_set_scanout = 0x0103;
const cmd_resource_flush = 0x0104;
const cmd_transfer_to_host_2d = 0x0105;
const cmd_resource_attach_backing = 0x0106;
const resp_ok_nodata = 0x1100;
const resp_ok_display_info = 0x1101;

const format_b8g8r8x8 = 2; // VIRTIO_GPU_FORMAT_B8G8R8X8_UNORM
var res_id: u32 = 1;
const scanout_id = 0;

/// The fill: B=0xCC, G=0x99, R=0x33, X=0x00 — a blue, laid out for
/// B8G8R8X8 (byte order B,G,R,X), so as a little-endian word it is this.
/// A screendump reads it back as RGB (0x33, 0x99, 0xCC).
const fill_word: u32 = 0x0033_99CC;

const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };

var dev: virtio.Dev = undefined;
var irq_notif: u64 = 0;
var vq_va: u64 = 0;
var vq_dev: u64 = 0;
var cmd_va: u64 = 0; // the command buffer (device-readable)
var cmd_dev: u64 = 0;
var resp_va: u64 = 0; // the response buffer (device-writable)
var resp_dev: u64 = 0;
var used_seen: u16 = 0;
var avail_shadow: u16 = 0;
var fb_va: [n_chunks]u64 = @splat(0);
var fb_dev: [n_chunks]u64 = @splat(0);
var fb_chunk_pages: [n_chunks]u64 = @splat(0);
var fb_chunk_start: [n_chunks]u64 = @splat(0); // linear byte offset of each chunk

const max_surfaces = 16;
/// One published custom menu item (see shared/menus.zig).
const MenuItemRec = struct {
    used: bool = false,
    menu: u8 = 0,
    key: u8 = 0,
    sub: u8 = 0,
    label: [shared.menus.label_bytes]u8 = @splat(0),
    label_len: u8 = 0,
    shortcut: [shared.menus.shortcut_bytes]u8 = @splat(0),
    shortcut_len: u8 = 0,
};
const Surface = struct {
    used: bool = false,
    shm: u64 = 0,
    va: u64 = 0,
    len: usize = 0,
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
    z: u32 = 0, // stacking order; higher is nearer the top
    owner: u64 = 0, // the badge that created it; keys route to the owner alone
    trusted: bool = false, // the login surface: wears the secure indicator
    rounded: bool = false,
    dialog: bool = false, // a panel for `dialog_for` (gpu_dialog)
    no_focus: bool = false, // never focused, not even by a press (gpu_no_focus)
    /// The top layer (`top_layer`, the control endpoint's to grant):
    /// stacked above every window, never focused, and not shown at all
    /// while a trusted surface is up.
    top: bool = false,
    dialog_for: u64 = 0, // the surface focused when the dialog was created
    hidden: bool = false, // minimized: retained but not composited, not focusable
    /// Shown only once its owner has committed it: before that its
    /// buffer is blank or half drawn (a window used to flash black, and
    /// the compositor's self-check read it as stale pixels).
    committed: bool = false,
    /// Pixels of this surface composed while its owner may have been
    /// drawing (it was neither parked for input nor in this commit):
    /// recomposed when the owner is next still (`payOwed`).
    /// A few rectangles, not their bounding box: an arrow's read at one
    /// end of the bar and one at the other are two small repaints, not
    /// the whole bar.
    owed: [max_owed]?Rect = @splat(null),
    /// A restore (3) or a dock hide (5) the owner has not heard yet: it
    /// had no reader parked when it happened, so pumpFocus delivers it
    /// when one is — an event to an unparked owner used to be lost.
    wake_kind: u64 = 0,
    title: [shared.window_title_bytes]u8 = @splat(0), // the window title, so the dock can restore it by name
    title_len: u8 = 0,
    menu_profile: shared.menus.Profile = .generic,
    menu_enabled: u64 = 0,
    menu_key: u8 = 0,
    /// The custom profile's schema: slot titles and items, as the owner
    /// published them (shared/menus.zig). Cleared when the owner publishes
    /// a catalog profile instead.
    menu_titles: [shared.menus.max_menus][shared.menus.title_bytes]u8 = @splat(@splat(0)),
    menu_title_len: [shared.menus.max_menus]u8 = @splat(0),
    menu_items: [shared.menus.max_app_items]MenuItemRec = @splat(.{}),
    incarnation: u64 = 0,
    // What we last told this surface's owner about its focus. Defaults true
    // to match a client's assumption that a fresh window is focused: a
    // window created focused needs no event, but one that opens behind the
    // focus (a second window) is told it is unfocused so it dims its chrome.
    notified_focus: bool = true,
    pointer_tracking: bool = false,
    output_dirty: bool = false,
    // Pointer events that arrived while this surface's owner had no reader
    // parked (it was busy — e.g. the dock blocked launching an app). Rather
    // than wedge the whole pointer ring on the undeliverable event (which
    // stalls every later event and, under a real mouse's steady stream,
    // fills the 64-slot ring so a subsequent click is dropped — the "second
    // app won't open" bug), we queue them here and pop the ring. They are
    // delivered one per re-park. Consecutive moves coalesce onto the tail so
    // move spam can't overflow the queue, but every button transition is
    // kept, so a whole click that lands while the client is busy still
    // arrives as a press then a release. Keys for a busy surface queue
    // here too, behind whatever pointer events precede them: the key ring
    // and this queue drained in the serve loop's order, not arrival's,
    // so a click on a field and the text typed straight after it reached
    // a busy window text first (the browser drill's second tab, under
    // three drills at once, 2026-09-28).
    pend: [pend_cap]PendEv = undefined,
    pend_head: usize = 0,
    pend_tail: usize = 0,
};
/// A key is its event word (`shared.keyboard.Event`): what the owner is
/// told is decided as it is delivered (a rich reader gets the word, any
/// other the legacy byte, and nothing when there is none).
const PendEv = union(enum) { ptr: struct { lx: u64, ly: u64, buttons: u32 }, key: u64 };
/// Room for a typed line behind a click, presses and releases; the oldest
/// goes on overflow.
const pend_cap = 128;
var surfaces: [max_surfaces]Surface = @splat(.{});
var next_z: u32 = 1;
/// The compositor's ground, seen wherever no surface covers the scanout.
var bg_word: u32 = 0x0020_2830; // a dark slate until the session's chrome declares its theme's

// The trusted path. The compositor holds a boot-provisioned token; a
// client that echoes it over `attach_trusted` gets a channel badged
// `trusted_badge`, and every surface it makes is the login surface. The
// secure indicator is a strip along the very top of the scanout, painted
// last (a client cannot draw over it) in `secure_word` whenever the
// focused surface is the trusted one — the user's cue that the keyboard
// truly reaches the login and nothing else.
const trusted_badge: u64 = 1;
// Ordinary GUI clients register for a unique badge (3..). Identity values
// are independent of the reusable surface/reader slots.
const control_badge: u64 = 2;
var next_client_badge: u64 = 3;

const trust_strip = 8; // px, the reserved indicator band at the top
const secure_word: u32 = 0x0000_66CC; // X<<24|R<<16|G<<8|B -> RGB(0,0x66,0xCC), a deep blue
var trust_token: u64 = 0; // 0 = the trusted path is disabled (no token)

// Focus: the compositor reads the keyboard (if it holds one) and routes
// keystrokes to the focused surface; Alt-Tab cycles focus.
var keys_chan: u64 = 0; // keysvc's channel, 0 when the seat gives no keyboard
var keys_buf: [*]volatile u64 = undefined;
var next_incarnation: u64 = 1;
var menu_bar: u64 = 0;
// The desktop's struts: the top bar and the dock reserve an edge each
// (set_strut over the control endpoint), so the work area — what a
// maximized window fills — is one fact, published by work_area, instead
// of a guess every client rebuilt from its own font snapshot.
const Strut = struct { surface: u64 = 0, size: u32 = 0 };
var strut_top: Strut = .{};
var strut_bottom: Strut = .{};
fn workArea() struct { x: u32, y: u32, w: u32, h: u32 } {
    const top = @min(strut_top.size, fb_h);
    const bottom = @min(strut_bottom.size, fb_h - top);
    return .{ .x = 0, .y = top, .w = fb_w, .h = fb_h - top - bottom };
}
var menu_bar_incarnation: u64 = 0;
var menu_app: u64 = 0;
var menu_incarnation: u64 = 0;
var menu_token: u64 = 1;
var focused: u64 = 0; // focused surface id, 0 = none
var comp_log: u64 = 0; // the compositor's log handle (set in gpudrv)

// Rich keys: the clients (by badge) that asked for every key event as a
// word (`rich_keys`): presses, repeats and releases, modifiers too, the
// character beyond ASCII. Every other client gets `kind` 0's byte, as
// before keysvc.
var rich_badges: [max_readers]u64 = @splat(0);
fn isRich(badge: u64) bool {
    if (badge == 0) return false;
    for (rich_badges) |b| if (b == badge) return true;
    return false;
}
fn setRich(badge: u64, on: bool) void {
    for (&rich_badges) |*b| if (b.* == badge) {
        if (!on) b.* = 0;
        return;
    };
    if (!on) return;
    for (&rich_badges) |*b| if (b.* == 0) {
        b.* = badge;
        return;
    };
}

/// Which surface each key's press went to (by evdev code; 0: none, or
/// the compositor took it), so its release goes there too, wherever the
/// focus has gone meanwhile.
var press_target: [512]u8 = @splat(0);

/// The windows most recently focused first, by id and incarnation (a
/// slot reused is a new window). Alt-Tab walks it; releasing Alt commits
/// the walk, and the window it ended on moves to the front.
const MruEntry = struct { id: u64 = 0, incarnation: u64 = 0 };
var mru: [max_surfaces]MruEntry = @splat(.{});
var walk: [max_surfaces]u64 = @splat(0);
var walk_len: usize = 0;
var walk_at: usize = 0;
var walking = false;
/// The focus as keysvc and the recency list last heard of it.
var focus_seen: u64 = 0;

// ---------------------------------------------------- command building

fn wr32(off: usize, v: u32) void {
    @as(*volatile u32, @ptrFromInt(cmd_va + off)).* = v;
}
fn wr64(off: usize, v: u64) void {
    @as(*volatile u64, @ptrFromInt(cmd_va + off)).* = v;
}

/// The 24-byte control header at `off` of the command buffer.
fn hdr(cmd_type: u32) void {
    wr32(0, cmd_type);
    wr32(4, 0); // flags
    wr64(8, 0); // fence_id
    wr32(16, 0); // ctx_id
    wr32(20, 0); // padding
}

/// A rect {x, y, width, height} at `off`.
fn rect(off: usize, x: u32, y: u32, w: u32, h: u32) void {
    wr32(off, x);
    wr32(off + 4, y);
    wr32(off + 8, w);
    wr32(off + 12, h);
}

fn cmdDisplayInfo() usize {
    hdr(cmd_get_display_info);
    return 24;
}
fn cmdGetEdid() usize {
    hdr(cmd_get_edid);
    wr32(24, 0); // scanout 0
    wr32(28, 0); // padding
    return 32;
}
fn cmdCreate2d() usize {
    hdr(cmd_resource_create_2d);
    wr32(24, res_id);
    wr32(28, format_b8g8r8x8);
    wr32(32, fb_w);
    wr32(36, fb_h);
    return 40;
}
fn cmdAttachBacking() usize {
    hdr(cmd_resource_attach_backing);
    wr32(24, res_id);
    wr32(28, n_chunks);
    var off: usize = 32;
    for (0..n_chunks) |i| {
        wr64(off, fb_dev[i]);
        wr32(off + 8, @intCast(fb_chunk_pages[i] * 4096));
        wr32(off + 12, 0); // padding
        off += 16;
    }
    return off;
}
fn cmdSetScanout() usize {
    hdr(cmd_set_scanout);
    rect(24, 0, 0, fb_w, fb_h);
    wr32(40, scanout_id);
    wr32(44, res_id);
    return 48;
}
fn cmdTransfer(x: u32, y: u32, w: u32, h: u32) usize {
    hdr(cmd_transfer_to_host_2d);
    rect(24, x, y, w, h);
    // The backing is laid out as the linear resource, so the offset of the
    // rect's top-left pixel is its scanline offset — the device walks the
    // scatter-gather list from there, one resource-stride row at a time.
    wr64(40, @as(u64, y) * fb_stride + @as(u64, x) * fb_bpp);
    wr32(48, res_id);
    wr32(52, 0); // padding
    return 56;
}
fn cmdFlush(x: u32, y: u32, w: u32, h: u32) usize {
    hdr(cmd_resource_flush);
    rect(24, x, y, w, h);
    wr32(40, res_id);
    wr32(44, 0); // padding
    return 48;
}

// ---------------------------------------------------- the control queue

/// Submit one command (cmd_len bytes, device-readable) with a writable
/// response of `resp_cap` bytes, wait for completion, and return the
/// response's control-header type. Commands are issued one at a time, so
/// descriptor 0 is reused every call.
fn submitCmd(cmd_len: usize, resp_cap: usize) u32 {
    const descs: [*]volatile Desc = @ptrFromInt(vq_va);
    descs[0] = .{ .addr = cmd_dev, .len = @intCast(cmd_len), .flags = desc_f_next, .next = 1 };
    descs[1] = .{ .addr = resp_dev, .len = @intCast(resp_cap), .flags = desc_f_write, .next = 0 };
    const avail_ring: [*]volatile u16 = @ptrFromInt(vq_va + 512 + 4);
    avail_ring[avail_shadow % q_num] = 0; // head descriptor index
    avail_shadow +%= 1;
    const avail_idx: *volatile u16 = @ptrFromInt(vq_va + 512 + 2);
    usys.barrier();
    avail_idx.* = avail_shadow;
    usys.barrier();
    dev.notify(q_ctl);

    const used_idx: *volatile u16 = @ptrFromInt(vq_va + 1024 + 2);
    while (used_seen == used_idx.*) {
        _ = usys.notifyWait(irq_notif);
        _ = dev.isrRead();
        _ = usys.irqAck(dev_h, 0); // re-enable a level line (INTx, no ITS); nothing under MSI-X
    }
    used_seen +%= 1;
    usys.barrier();
    return @as(*volatile u32, @ptrFromInt(resp_va)).*;
}

// ------------------------------------------------------- framebuffer

fn fillFb() void {
    for (0..n_chunks) |i| {
        const words = fb_chunk_pages[i] * 4096 / 4;
        const p: [*]volatile u32 = @ptrFromInt(fb_va[i]);
        var j: usize = 0;
        while (j < words) : (j += 1) p[j] = fill_word;
    }
}

/// Read the backing back: the deterministic half of the proof. Sample the
/// ends and middle of every chunk (a full scan would be gratuitous).
fn readbackOk() bool {
    for (0..n_chunks) |i| {
        const words = fb_chunk_pages[i] * 4096 / 4;
        const p: [*]volatile u32 = @ptrFromInt(fb_va[i]);
        if (p[0] != fill_word or p[words / 2] != fill_word or p[words - 1] != fill_word) return false;
    }
    return true;
}

/// Write `len` bytes from `src` into the framebuffer backing at linear
/// byte offset `off`, walking the scatter-gather chunks. Offsets within
/// one call only increase, so the chunk cursor advances monotonically.
fn fbWrite(off: usize, src: [*]const u8, len: usize) void {
    var o = off;
    var s: usize = 0;
    var rem = len;
    while (rem > 0) {
        // Every chunk but the last is chunk_pages long: the one holding
        // `o` is found by division, not by walking from the first (a scan
        // of ~36 chunks for every row of every blit).
        const c = o / (chunk_pages * 4096);
        if (c >= n_chunks) return; // past the framebuffer: drop the rest
        const chunk_end = fb_chunk_start[c] + fb_chunk_pages[c] * 4096;
        if (o >= chunk_end) return;
        const within = o - fb_chunk_start[c];
        const n = @min(rem, chunk_end - o);
        const dst: [*]u8 = @ptrFromInt(fb_va[c] + within);
        @memcpy(dst[0..n], src[s .. s + n]);
        o += n;
        s += n;
        rem -= n;
    }
}

/// Ship the whole framebuffer to the host resource and flush it. Called
/// at bring-up and after every commit (a per-rect transfer is a later
/// optimisation; correctness only needs the damage rect to bound the
/// copy into the backing, which commit does).
/// Ship one rectangle of the backing to the host resource and flush it to
/// the scanout — the per-rect path a commit takes, so only the damaged
/// region crosses the virtio boundary instead of the whole scanout.
fn transferFlushRect(r: Rect) bool {
    // Presenting by flips: the rectangle is owed to the buffers and goes
    // out at the next present. Under QEMU the virtio scanout is still
    // shipped as below, so the drill's screen is the backing's.
    if (flip_on) {
        flipDamage(r);
        if (plain) return true;
    }
    if (plain) {
        copyOut(r);
        return true;
    }
    const x: u32 = @intCast(r.x);
    const y: u32 = @intCast(r.y);
    const w: u32 = @intCast(r.w);
    const h: u32 = @intCast(r.h);
    if (submitCmd(cmdTransfer(x, y, w, h), 64) != resp_ok_nodata) return false;
    if (submitCmd(cmdFlush(x, y, w, h), 64) != resp_ok_nodata) return false;
    return true;
}

// ------------------------------------------------ a plain frame buffer

// The other way out to a monitor: memory the machine's firmware shows
// (the Raspberry Pi 5's). There is no device to tell: what is drawn in
// the backing is copied to it, a rectangle at a time. One mode, the
// firmware's; its pixels are 32 bits laid out as the backing's, or 16.
var plain = false;
var plain_dev: u64 = 0;
var plain_fw: u64 = 0;
var plain_va: u64 = 0;
var plain_pitch: usize = 0;
var plain_bytes: usize = 4;

fn plainFail(log_h: u64, comptime fmt: []const u8, args: anytype) noreturn {
    var line: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, fmt, args) catch "gpusvc: the firmware's frame buffer cannot be used");
    usys.exit(178);
}

/// Ask the firmware what it shows, hold that against the device this
/// was given, and map it. Nothing is drawn unless every number agrees.
fn plainStart(log_h: u64) void {
    const s = switch (usys.callTyped(shared.FwReq, shared.FwResp, plain_fw, .screen, 0)) {
        .ok => |rep| switch (rep) {
            .screen => |x| x,
            else => plainFail(log_h, "gpusvc: the firmware's driver did not say what the screen is", .{}),
        },
        .err => plainFail(log_h, "gpusvc: the firmware's driver did not answer", .{}),
    };
    const w: u32 = @truncate(s.size);
    const h: u32 = @truncate(s.size >> 32);
    const pitch: u32 = @truncate(s.format);
    const at = s.where & 0xffff_ffff;
    const len = s.where >> 32;
    if (len == 0) plainFail(log_h, "gpusvc: the firmware shows no picture (no monitor was found when the board started?)", .{});
    const info = usys.deviceInfo(plain_dev);
    if (info.err != .ok) usys.exit(179);
    if (at != info.data[3] or len > info.data[2]) plainFail(log_h, "gpusvc: the firmware's frame buffer is at {x} for {d} bytes, and the device given is at {x} for {d}; not drawn to", .{ at, len, info.data[3], info.data[2] });
    if (!shared.display.valid(w, h)) plainFail(log_h, "gpusvc: the firmware's picture is {d}x{d}, which this does not draw (1024x720 to {d}x{d})", .{ w, h, shared.display.max_w, shared.display.max_h });
    if (pitch != w * 4 and pitch != w * 2) plainFail(log_h, "gpusvc: the firmware's picture has {d} bytes in a row of {d} pixels; 16 or 32 bits a pixel are drawn", .{ pitch, w });
    if (@as(u64, pitch) * h > len) plainFail(log_h, "gpusvc: the firmware's frame buffer is {d} bytes, too few for {d} rows of {d}", .{ len, h, pitch });
    const m = usys.mmioMap(plain_dev);
    if (m.err != .ok) plainFail(log_h, "gpusvc: the frame buffer could not be mapped", .{});
    plain_va = m.data[0];
    plain_at = at;
    plain_pitch = pitch;
    plain_bytes = pitch / w;
    fb_w = w;
    fb_h = h;
    fb_stride = @as(usize, w) * 4;
    preferred_mode = .{ .w = w, .h = h };
    var idbuf: [24]u8 = undefined;
    monitor_id = shared.strToWords(std.fmt.bufPrint(&idbuf, "screen-{d}x{d}", .{ w, h }) catch "screen");
    var l: [96]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "gpu: the firmware's screen, {d}x{d}, {d} bits a pixel", .{ w, h, plain_bytes * 8 }) catch "gpu: the firmware's screen");
}

/// Copy one rectangle of the backing to the screen (shared/display.zig
/// `copyRect`, host-tested over 16 and 32 bits; the screen is memory
/// mapped uncached but gathering, never read back here).
fn copyOut(r: Rect) void {
    shared.display.copyRect(
        .{ .chunks = fb_va[0..n_chunks], .chunk_bytes = chunk_pages * 4096, .stride = fb_stride },
        .{ .base = plain_va, .pitch = plain_pitch, .bytes = plain_bytes, .w = fb_w, .h = fb_h },
        .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h },
    );
}

// ------------------------------------------------- a page flip (stage 2)
//
// The third way out to a monitor: a display controller's driver (the
// Pi 5's `hvs`, DESIGN "The Pi's display controller, stage 2") hands
// two buffers it can show, and shows whichever is asked for at the
// start of a frame. Composition is unchanged (into the backing, which
// is cached memory a blend may read); what changes is the copy out: a
// frame's damage goes into the buffer not on the screen, which is then
// flipped to, so nothing tears and the firmware's buffer is no longer
// written. The buffer drawn into holds the picture of two frames ago:
// `Owed` (shared/display.zig) carries each frame's damage to both.
//
// The driver's channel arrives late (init, `late: true`): the driver
// starts after the system volume, whose passphrase this screen may be
// asked for. The first picture shown through it carries the keep
// question; no answer in 15 s, Escape, or any doubt the driver has
// puts the firmware's picture back (`leaveFlips`), on this boot,
// without a restart. Under QEMU the same path runs against the driver
// on a software model of the controller (the `flipfake` drill): the
// virtio scanout is still shipped as before, and `debug=gfx` compares
// the buffer the driver says is shown with the backing.

var late_chan: u64 = 0;
var late_flip: u64 = 0; // the flip cap, handed over by the late reader
var late_reader_stack: [16 << 10]u8 align(16) = undefined;
const late_bit: u64 = 4;
var flip_chan: u64 = 0;
var flip_on = false;
var flip_va: [2]u64 = .{ 0, 0 };
var flip_len: [2]usize = .{ 0, 0 };
var flip_pitch: [2]usize = .{ 0, 0 }; // [0] 5-6-5 rows, [1] 32-bit rows
var flip_buf_px: [2]?u1 = .{ null, null }; // the format each buffer holds
var flip_want_px: u1 = 0;
var flip_deep = false; // the driver allows the 32-bit step
/// The standing display (`FlipResp.adopted` flags bit 1): no keep
/// question, and the costs' lines only under `debug=`.
var flip_standing = false;
var flip_front: ?u1 = null;
var flip_owed: shared.display.Owed(2) = .{};
var flip_pending = false;
var flip_count: u64 = 0;
/// The buffer a flip was asked for and not yet seen taken: until it is,
/// neither buffer is written (the one it leaves is on the screen until
/// the frame starts; the one it goes to, after).
var flip_inflight: ?u1 = null;
var plain_at: u64 = 0;

/// The late channel's reader: init hands the flip cap over it once
/// the driver is up (a `BootReq.cap` only init can send: it holds the
/// other end alone). Rings the serve loop's doorbell.
fn lateReader(_: u64) callconv(.c) void {
    while (true) {
        const r = usys.recvMsg(late_chan);
        if (r.err == .peer_dead) return;
        if (r.err != .ok) continue;
        const req = shared.decodeMsg(shared.BootReq, r.data);
        var ok = false;
        if (req) |q| switch (q) {
            .cap => |c| if (c.tag == @intFromEnum(shared.CapTag.flip) and r.cap != 0 and @atomicLoad(u64, &late_flip, .acquire) == 0) {
                @atomicStore(u64, &late_flip, r.cap, .release);
                ok = true;
            },
            else => {},
        };
        if (!ok and r.cap != 0) _ = usys.capDrop(r.cap);
        _ = usys.replyTyped(shared.BootResp, late_chan, if (ok) .ok else .refused, 0);
        if (ok and key_bell != 0) _ = usys.notifySignal(key_bell, late_bit);
    }
}

fn flipCall(req: shared.FlipReq) ?shared.FlipResp {
    return switch (usys.callTyped(shared.FlipReq, shared.FlipResp, flip_chan, req, 0)) {
        .ok => |r| r,
        .err => null,
    };
}

/// The driver is up: adopt, take its buffers, and show the first
/// picture through them. Anything short of that leaves this screen as
/// it was (the firmware's buffer, or the virtio scanout) and says why.
fn flipStart() void {
    const cap = @atomicRmw(u64, &late_flip, .Xchg, 0, .acq_rel);
    if (cap == 0 or flip_chan != 0) {
        if (cap != 0) _ = usys.capDrop(cap);
        return;
    }
    flip_chan = cap;
    var l: [160]u8 = undefined;
    const pitch: u64 = if (plain) plain_pitch else fb_w * 2;
    const addr: u64 = if (plain) plain_at else 0x3f80_0000;
    const got = switch (usys.callTypedCap(shared.FlipReq, shared.FlipResp, flip_chan, .{ .attach = .{ .size = fb_w | @as(u64, fb_h) << 32, .pitch = pitch, .addr = addr } }, 0)) {
        .ok => |x| x,
        .err => {
            _ = usys.warn(comp_log, "gpu: the display driver did not answer; drawing as before");
            return;
        },
    };
    // Adopted: from here on this screen's own end of the driver (badged
    // for it: if this program dies, the driver hears so and puts the
    // firmware's picture back).
    if (got.cap != 0) {
        _ = usys.capDrop(flip_chan);
        flip_chan = got.cap;
    }
    const rep = got.rep;
    switch (rep) {
        .adopted => |a| {
            if (a.w != fb_w or a.h != fb_h) return flipGiveUp("the driver adopted another size");
            flip_deep = a.flags & 1 != 0;
            flip_standing = a.flags & 2 != 0;
        },
        .failed => |f| {
            _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gpu: the display driver declined ({s}); drawing as before", .{if (std.enums.fromInt(shared.FlipWhy, f.why)) |w| @tagName(w) else "?"}) catch "gpu: the display driver declined");
            return;
        },
        else => return flipGiveUp("the driver answered attach oddly"),
    }
    for (0..2) |i| {
        const r = usys.callTypedCap(shared.FlipReq, shared.FlipResp, flip_chan, .{ .buffer = .{ .index = i } }, 0);
        const given = switch (r) {
            .ok => |x| x,
            .err => return flipGiveUp("a buffer was not handed over"),
        };
        const b = switch (given.rep) {
            .buffer => |b| b,
            else => {
                if (given.cap != 0) _ = usys.capDrop(given.cap);
                return flipGiveUp("a buffer was refused");
            },
        };
        if (given.cap == 0) return flipGiveUp("a buffer came without its memory");
        const m = usys.shmMap(given.cap);
        _ = usys.capDrop(given.cap);
        if (m.err != .ok) return flipGiveUp("a buffer could not be mapped");
        flip_va[i] = m.data[0];
        flip_len[i] = m.data[1] * 4096;
        flip_pitch = .{ @truncate(b.pitch & 0xffff_ffff), @truncate(b.pitch >> 32) };
        const need = flip_pitch[if (flip_deep) 1 else 0] * fb_h;
        if (flip_pitch[0] < fb_w * 2 or flip_len[i] < need) return flipGiveUp("a buffer is too small for the screen");
    }
    if (key_bell == 0) return flipGiveUp("no doorbell for the keep question's clock");
    flipBell();
    paceStart();
    hwPtrTake();
    flip_on = true;
    flip_owed = .{};
    flip_want_px = 0;
    flip_pending = true;
    _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gpu: presenting by page flips through the display driver: two buffers, {d} bytes a row at 5-6-5{s}{s}", .{ flip_pitch[0], if (flip_deep) ", then 32 bits" else "", if (flip_standing) "; the standing display, no keep question" else "" }) catch "gpu: presenting by page flips");
    presentNow();
    if (!flip_on) return;
    // The standing display asks nothing: the driver confirms its flips
    // itself, and any doubt it has puts the firmware's picture back as
    // a No would (DESIGN, "The standing display").
    if (!flip_standing) keepAsk();
}

/// The driver's bell (`FlipReq.bell`): when it sees flips taken at the
/// display's vertical blank (its pixel valve's interrupt), it hands over
/// a notification of its own that it signals then, and a thread here
/// waits on it and rings this loop's doorbell (`shown_bit`), so a flip
/// in flight is asked about once, when it was taken, and needs no tick.
/// A driver that polls refuses, and `settle` is asked at each batch and
/// tick as before.
const shown_bit: u64 = 8;
var flip_rings = false;
/// The bell rang since the serve loop last looked.
var flip_rang = false;
var flip_shown_n: u64 = 0;
var shown_reader_stack: [8 << 10]u8 align(16) = undefined;

fn shownReader(_: u64) callconv(.c) void {
    while (true) {
        const w = usys.notifyWait(flip_shown_n);
        if (w.err != .ok) return;
        _ = usys.notifySignal(key_bell, shown_bit);
    }
}

fn flipBell() void {
    const r = usys.callTypedCap(shared.FlipReq, shared.FlipResp, flip_chan, .bell, 0);
    const got = switch (r) {
        .ok => |x| x,
        .err => {
            _ = usys.warn(comp_log, "gpu: the display driver did not answer for its bell: a flip in flight is asked about at each batch and tick");
            return;
        },
    };
    if (got.rep != .ok or got.cap == 0) {
        if (got.cap != 0) _ = usys.capDrop(got.cap);
        _ = usys.log(comp_log, "gpu: the display driver polls for the frame: a flip in flight is asked about at each batch and tick");
        return;
    }
    flip_shown_n = got.cap;
    if (usys.threadCreate(shownReader, 0, &shown_reader_stack) != .ok) {
        _ = usys.warn(comp_log, "gpu: no thread for the display driver's bell: a flip in flight is asked about at each batch and tick");
        return;
    }
    flip_rings = true;
    _ = usys.log(comp_log, "gpu: told by the display driver's bell at the vertical blank that shows each flip: no tick while one is in flight");
}

// ------------------------------------------- a present timed to the frame
//
// DESIGN, "A present timed to the frame". Without it a frame owed goes
// out as soon as no flip is in flight: at the bell that says the last
// was taken, just after a vertical blank, so what it shows is most of a
// frame old when the HVS takes it at the next. When the display driver
// offers its frame clock (`FlipReq.clock`: its unit's choice, the
// standing display, hvsflip) a frame owed waits, composed into the backing as
// ever, until the last wake this loop can count on before its slot (the
// next blank less a margin and the longest recent present,
// `shared.display.Pacer`), so input that came during the frame is in it.
// The wakes it counts on are its own 10 ms tick: user space has no finer
// timer, so a present lands within the tick before the slot, not at it.
// A driver that offers no clock (its unit's choice), a driver that polls
// (no bell), the firmware's frame buffer and the virtio scanout present
// as before, unchanged: `pace_on` is false and nothing below runs.

var pace_on = false;
var pacer: shared.display.Pacer = undefined;
/// A frame is owed and waits for its slot (the tick is armed for it).
var pace_waiting = false;
/// When the last tick woke this loop (cycles), to predict the next.
var pace_last_tick: u64 = 0;
/// Misses said in their own line (the first three; counted after).
var pace_missed_said: u32 = 0;

/// Once the flips run: does the driver offer its clock? `pending` is an
/// offer with nothing to give yet.
fn paceStart() void {
    pace_on = false;
    pace_waiting = false;
    if (!flip_rings) return;
    const rep = flipCall(.clock) orelse return;
    switch (rep) {
        .clock, .pending => {
            pacer = shared.display.Pacer.init(usys.cycleHz());
            if (rep == .clock) pacer.setClock(rep.clock.at, rep.clock.period, usys.cycles());
            pace_on = true;
            _ = usys.log(comp_log, "gpu: presents timed to the frame: the display driver offers its frame clock; a frame owed goes out at the last tick before its slot (the next blank less a margin and the longest recent present)");
        },
        else => _ = usys.log(comp_log, "gpu: each present goes out as soon as a frame is owed: the display driver offers no frame clock (its unit does not time presents to the frame)"),
    }
}

/// The driver's clock asked again. False: none to plan by now (the
/// interrupt was asleep, or too few blanks seen since): present now.
fn paceClock(now: u64) bool {
    const rep = flipCall(.clock) orelse {
        leaveFlips("the display driver did not answer");
        return false;
    };
    switch (rep) {
        .clock => |c| {
            pacer.setClock(c.at, c.period, now);
            return c.period != 0;
        },
        .pending => return false,
        .reverted => {
            leaveFlips("the driver put the firmware's picture back (its log says why)");
            return false;
        },
        else => {
            pace_on = false;
            _ = usys.warn(comp_log, "gpu: the display driver no longer offers its frame clock; each present goes out as soon as a frame is owed");
            return false;
        },
    }
}

/// The latest this loop can count on being woken again: its next tick
/// (predicted from the last, when the tick runs every 10 ms), and a
/// millisecond for the wake itself.
fn paceNextWake(now: u64) u64 {
    const per_ms = @max(usys.cycleHz() / 1000, 1);
    const tick = per_ms * usys.tick_ms;
    if (tick_armed == 1 and pace_last_tick != 0 and now -| pace_last_tick < tick + per_ms) return pace_last_tick + tick + per_ms;
    return now + tick + per_ms;
}

/// A frame is owed and no flip is in flight: true to present now, false
/// to wait for a later wake before the slot. Always true without the
/// driver's clock, and for what wants out at once (the first picture,
/// the 32-bit step, the pointer plane's trial).
fn paceNow() bool {
    pace_waiting = false;
    if (!pace_on) return true;
    const front = flip_front orelse return true;
    if (flip_buf_px[front] != flip_want_px or hw_ptr == .asking) return true;
    const now = usys.cycles();
    if (!pacer.fresh(now) and !paceClock(now)) return true;
    if (!flip_on or !pace_on) return true;
    switch (pacer.plan(now, paceNextWake(now))) {
        .now => return true,
        .wait => {
            pace_waiting = true;
            return false;
        },
    }
}

/// The flip in flight seen taken: at the blank it aimed at, or later
/// (the driver's clock says which blank took it).
fn paceShown() void {
    if (!pace_on or pacer.target == 0) return;
    const rep = flipCall(.clock) orelse return leaveFlips("the display driver did not answer");
    switch (rep) {
        .clock => |c| {
            pacer.setClock(c.at, c.period, usys.cycles());
            if (pacer.shown(c.taken) == .missed and pace_missed_said < 3) {
                pace_missed_said += 1;
                var l: [160]u8 = undefined;
                _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gpu: a present timed to the frame missed its blank (shown a frame later, whole); the margin is now {d} us", .{pacer.toUs(pacer.margin)}) catch "gpu: a present timed to the frame missed its blank");
            }
        },
        .reverted => leaveFlips("the driver put the firmware's picture back (its log says why)"),
        else => pacer.target = 0,
    }
}

fn flipGiveUp(why: []const u8) void {
    var l: [160]u8 = undefined;
    _ = usys.warn(comp_log, std.fmt.bufPrint(&l, "gpu: not presenting by flips: {s}; drawing as before", .{why}) catch "gpu: not presenting by flips");
    if (flip_chan != 0) _ = flipCall(.revert);
    flip_on = false;
}

/// A rectangle of the backing changed (and was composed): owed to both
/// buffers, shown at the next present.
fn flipDamage(r: Rect) void {
    flip_owed.damage(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
    flip_pending = true;
}

/// At the end of a batch: what the last flip came to, if it is still in
/// flight (asked, never waited for); then present if a frame is owed and
/// no flip is in flight. A flip in flight is taken at the next frame, so
/// this presents at most once a frame without a clock of its own: until
/// 2026-12-11 the flip call waited for its frame (the serve loop, and
/// with it every pointer move, stood still for up to a frame) and the
/// next present waited 16 ms after that answer, then for the next event
/// or tick, so frames went out every second or third refresh, unevenly.
fn presentDue() void {
    if (!flip_on) return;
    // The driver's bell with no flip in flight: it rings so at a revert
    // (a flip's outcome rings with one in flight, asked below). Asked
    // now, the picture goes back to the firmware's buffer at once, not
    // at the next present (until 2026-12-13 it waited for that).
    if (flip_rang) {
        flip_rang = false;
        if (flip_inflight == null and hw_ptr != .asking) {
            const rep = flipCall(.{ .settle = .{ .wait = 0 } }) orelse return leaveFlips("the display driver did not answer");
            if (rep == .reverted) return leaveFlips("the driver put the firmware's picture back (its log says why)");
        }
    }
    // A drag's hold run out (no move for a while): the pointer is its own.
    if (drag_held and !dragHeld() and hw_ptr == .on) hwPtrMove();
    if (hw_ptr == .asking) {
        hwPtrPoll();
        if (!flip_on) return;
        if (hw_ptr == .asking) {
            refreshTicks();
            return;
        }
    }
    if (hw_ptr == .idle and flip_inflight == null and cursor_shown) {
        if (flip_front) |f| if (!flip_deep or flip_buf_px[f] == 1) {
            hwPtrAsk();
            if (!flip_on) return;
            if (hw_ptr == .asking) {
                refreshTicks();
                return;
            }
        };
    }
    if (flip_inflight != null) {
        flipSettle(false);
        if (!flip_on) return;
        if (flip_inflight != null) {
            if (flip_pending) pstats.waited +|= 1;
            refreshTicks();
            return;
        }
    }
    if (!flip_pending) {
        refreshTicks();
        return;
    }
    // Timed to the frame (only with the driver's clock): the frame owed
    // waits for the last wake before its slot.
    if (!paceNow()) {
        refreshTicks();
        return;
    }
    presentNow();
}

/// Ask the driver what the flip in flight came to (`wait`: until it is
/// taken, three frames at most). `shown`: the buffer it left may be
/// drawn into now.
fn flipSettle(wait: bool) void {
    const inflight = flip_inflight orelse return;
    const t0 = usys.cycles();
    const rep = flipCall(.{ .settle = .{ .wait = @intFromBool(wait) } }) orelse return leaveFlips("the display driver did not answer");
    pstats.queries +|= 1;
    pstats.query_us.add(cyclesToUs(usys.cycles() - t0));
    var l: [160]u8 = undefined;
    switch (rep) {
        .pending => return,
        .shown => |s| {
            flip_inflight = null;
            if (s.index != inflight) {
                _ = usys.warn(comp_log, std.fmt.bufPrint(&l, "gpu: the driver shows buffer {d}, {d} was asked for", .{ s.index, inflight }) catch "gpu: the driver shows another buffer");
                return leaveFlips("the driver showed another buffer than the one asked for");
            }
            const px = flip_buf_px[inflight] orelse 0;
            const first_deep = px == 1 and (flip_front == null or flip_buf_px[~inflight] != 1);
            flip_front = inflight;
            flip_count += 1;
            const now_us = absUs(usys.cycles());
            pstats.until_us.add(now_us -| flip_asked_us);
            if (dragging()) dstats.until_us.add(now_us -| flip_asked_us);
            if (flip_ptr_us != 0) pstats.ptp_us.add(now_us -| flip_ptr_us);
            flip_ptr_us = 0;
            paceShown();
            if (!flip_on) return;
            if (flip_count == 1) _ = usys.log(comp_log, "gpu: the first flip is shown");
            if (first_deep) _ = usys.log(comp_log, "gpu: 32 bits a pixel through the flips; no packing to 5-6-5 from here");
            // Step 5: once 5-6-5 runs, 32 bits (the driver allows it or not).
            if (flip_deep and px == 0 and flip_want_px == 0) {
                flip_want_px = 1;
                flip_pending = true;
            }
            // A trial's log says the costs every 5 s; the standing
            // display's only under `debug=` (and once at its end).
            if (!flip_standing or usys.debugOn()) presentStatsLine(false);
        },
        .refused => {
            // A format change set an error bit: the driver shows the
            // buffer before again (still `flip_front`), and that buffer's
            // picture is whole. The one asked for is not to be trusted.
            flip_inflight = null;
            flip_ptr_us = 0;
            if (flip_buf_px[inflight] == 1) {
                _ = usys.warn(comp_log, "gpu: the 32-bit list was refused (an error bit, said in the driver's lines); staying at 5-6-5");
                flip_deep = false;
                flip_want_px = 0;
                flip_buf_px[inflight] = null;
                flip_owed.forget(inflight);
                flip_pending = true;
                refreshTicks();
                return;
            }
            return leaveFlips("the driver refused a flip");
        },
        .reverted => return leaveFlips("the driver put the firmware's picture back (its log says why)"),
        else => return leaveFlips("the driver answered a flip oddly"),
    }
}

/// Bring the buffer off the screen up to date and flip to it: the call
/// returns at once (`queued`), the buffer in flight until `flipSettle`
/// says it is taken. Never with a flip in flight: then both buffers are
/// the screen's (the one it leaves until the frame starts, the one it
/// goes to after).
fn presentNow() void {
    if (!flip_on or !flip_pending or flip_inflight != null) return;
    const back: u1 = if (flip_front) |f| ~f else 0;
    const px = flip_want_px;
    if (flip_buf_px[back] == null or flip_buf_px[back].? != px) flip_owed.forget(back);
    const scr: shared.display.Screen = .{ .base = flip_va[back], .pitch = flip_pitch[px], .bytes = if (px == 1) 4 else 2, .w = fb_w, .h = fb_h };
    const backing: shared.display.Backing = .{ .chunks = fb_va[0..n_chunks], .chunk_bytes = chunk_pages * 4096, .stride = fb_stride };
    const t0 = usys.cycles();
    var bytes: u64 = 0;
    var px_n: u64 = 0;
    var rects_n: u64 = 0;
    switch (flip_owed.take(back)) {
        .whole => {
            shared.display.copyRect(backing, scr, .{ .x = 0, .y = 0, .w = fb_w, .h = fb_h });
            px_n = @as(u64, fb_w) * fb_h;
            rects_n = 1;
        },
        .rects => |rs| for (rs) |r| {
            shared.display.copyRect(backing, scr, r);
            px_n += @as(u64, r.w) * r.h;
            rects_n += 1;
        },
    }
    bytes = px_n * scr.bytes;
    pstats.damage_px.add(px_n);
    if (dragging()) {
        dstats.presents +|= 1;
        dstats.damage_px.add(px_n);
        dstats.copy_us.add(cyclesToUs(usys.cycles() - t0));
        dstats.compose_us.add(cyclesToUs(flip_compose_cyc));
    }
    pstats.damage_rects +|= rects_n;
    const t1 = usys.cycles();
    flip_buf_px[back] = px;
    flip_pending = false;
    dragPointer();
    if (!flip_on) return;
    const rep = flipCall(.{ .flip = .{ .index = back, .px = px } }) orelse return leaveFlips("the display driver did not answer a flip");
    const t2 = usys.cycles();
    // What a present costs, the copy and the call (the pacer's bound).
    if (pace_on) pacer.cost(t2 - t0);
    if (pace_on and rep != .queued) pacer.target = 0;
    pstats.presents +|= 1;
    pstats.compose_us.add(cyclesToUs(flip_compose_cyc));
    flip_compose_cyc = 0;
    pstats.copy_us.add(cyclesToUs(t1 - t0));
    pstats.call_us.add(cyclesToUs(t2 - t1));
    pstats.written +|= bytes;
    // The first two whole copies into the driver's buffers (uncached,
    // written once, never read here), said once each: what a frame's
    // worth of copy out costs on this machine.
    if (px_n == @as(u64, fb_w) * fb_h and whole_copies_said < 2) {
        whole_copies_said += 1;
        var l: [128]u8 = undefined;
        const us = cyclesToUs(t1 - t0);
        _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gpu: perf whole copy into the display driver's buffer {d} ({d}x{d}, {d} bits): {d} us, {d} MB/s", .{ back, fb_w, fb_h, scr.bytes * 8, us, bytes / @max(us, 1) }) catch "gpu: perf whole copy");
    }
    flip_asked_us = absUs(t1);
    flip_ptr_us = flip_ptr_first_us;
    flip_ptr_first_us = 0;
    switch (rep) {
        .queued => |q| {
            if (q.index != back) return leaveFlips("the driver queued another buffer than the one asked for");
            flip_inflight = back;
        },
        .refused => {
            if (px == 1) {
                _ = usys.warn(comp_log, "gpu: the 32-bit list was refused (an error bit, said in the driver's lines); staying at 5-6-5");
                flip_deep = false;
                flip_want_px = 0;
                flip_buf_px[back] = null;
                flip_pending = true;
                refreshTicks();
                return;
            }
            return leaveFlips("the driver refused a flip");
        },
        .reverted => return leaveFlips("the driver put the firmware's picture back (its log says why)"),
        else => return leaveFlips("the driver answered a flip oddly"),
    }
    refreshTicks();
}

/// Back to drawing as before, on this boot: the picture is copied to
/// the firmware's buffer first, then the driver puts that buffer back
/// on the screen. What was drawn through the flips is not lost.
fn leaveFlips(why: []const u8) void {
    if (!flip_on) return;
    flip_on = false;
    flip_inflight = null;
    pace_waiting = false;
    const asked = keep_state == .asking;
    keep_state = if (keep_state == .kept) .kept else .gone;
    if (asked) {
        recompose(keepRect(), .top);
        keepRelease();
    }
    // The standing display keeps its cost lines for the debug level, at
    // its end too: a shutdown that reached here before the compositor
    // was stopped said one (flipstand on x86_64, 2026-12-15, once).
    if (!flip_standing or usys.debugOn()) presentStatsLine(true);
    pace_on = false;
    // The pointer back in the picture (the composited arrow), before the
    // picture goes back to the firmware's buffer.
    const had_hw = hw_ptr == .on;
    hw_ptr = .none;
    if (had_hw) {
        cursor_on_screen = null;
        flushCursor();
    }
    if (plain) copyOut(.{ .x = 0, .y = 0, .w = fb_w, .h = fb_h });
    _ = flipCall(.revert);
    var l: [200]u8 = undefined;
    _ = usys.warn(comp_log, std.fmt.bufPrint(&l, "gpu: back on the {s} ({s})", .{ if (plain) "firmware's frame buffer" else "screen as before", why }) catch "gpu: back on the firmware's frame buffer");
    refreshTicks();
}

// ------------------------------------------- the pointer as a plane
//
// Display stage 3 (DESIGN, "The pointer as a plane"): when the display
// driver offers the pointer's two images (`FlipReq.buffer` 2 and 3), the
// arrow is drawn into them once, premultiplied ARGB, and from then on a
// pointer move is one `FlipReq.pointer` message: the driver writes the
// new place into a list the HVS is not running and points the channel at
// it, so the pointer moves at the next frame with nothing composed and
// no buffer flipped. The compositor stays the only one who knows where
// the pointer is and what it looks like; no client reaches this. It is
// tried once the flips run (and the 32-bit step is settled): shown, it
// is on trial until the driver has seen that list run with no error bit
// (`settle` answers `ptr`), and until then the arrow is still composed,
// in the same place. An error bit gives it up for the boot (the driver's
// lines say so) and the arrow is composed as before; so is a revert.

const HwPtr = enum { none, idle, asking, on, failed };
var hw_ptr: HwPtr = .none;
var hw_ptr_va: [2]u64 = .{ 0, 0 };
var hw_ptr_image: u1 = 0;
var hw_ptr_at: ?[2]i64 = null;

/// The driver's pointer images, if it has them: mapped and drawn.
fn hwPtrTake() void {
    hw_ptr = .none;
    for (0..2) |i| {
        const r = usys.callTypedCap(shared.FlipReq, shared.FlipResp, flip_chan, .{ .buffer = .{ .index = 2 + i } }, 0);
        const given = switch (r) {
            .ok => |x| x,
            .err => return,
        };
        switch (given.rep) {
            .buffer => {},
            else => {
                if (given.cap != 0) _ = usys.capDrop(given.cap);
                _ = usys.log(comp_log, "gpu: the display driver has no pointer plane on this boot; the pointer is composed");
                return;
            },
        }
        if (given.cap == 0) return;
        const m = usys.shmMap(given.cap);
        _ = usys.capDrop(given.cap);
        if (m.err != .ok or m.data[1] * 4096 < 64 * 64 * 4) return;
        hw_ptr_va[i] = m.data[0];
        hwPtrDraw(m.data[0]);
    }
    hw_ptr = .idle;
    _ = usys.log(comp_log, "gpu: the pointer can be the display controller's own plane (two 64x64 images, drawn); tried once the flips run");
}

/// The arrow into a 64x64 image, premultiplied ARGB (opaque or clear,
/// so premultiplying changes nothing), its tip at the top left.
fn hwPtrDraw(va: u64) void {
    const img: [*]volatile u32 = @ptrFromInt(va);
    for (0..64) |y| for (0..64) |x| {
        var px: u32 = 0;
        if (y < cursor_h and x < cursor_w) {
            const ch = cursor_rows[y][x];
            if (ch == '#') px = 0xff00_0000 | cursor_fill else if (ch == '.') px = 0xff00_0000 | cursor_edge;
        }
        img[y * 64 + x] = px;
    };
}

fn hwPtrCall(x: i64, y: i64, visible: bool) ?shared.FlipResp {
    const t0 = usys.cycles();
    const r = flipCall(.{ .pointer = .{ .x = @bitCast(x), .y = @bitCast(y), .flags = @as(u64, hw_ptr_image) | (if (visible) @as(u64, 2) else 0) } });
    pstats.ptr_call_us.add(cyclesToUs(usys.cycles() - t0));
    return r;
}

/// The first time: shown where the arrow is, on trial.
fn hwPtrAsk() void {
    const x: i64 = @intCast(cursor_x);
    const y: i64 = @intCast(cursor_y);
    const rep = hwPtrCall(x, y, true) orelse return leaveFlips("the display driver did not answer");
    switch (rep) {
        .queued => {
            hw_ptr = .asking;
            hw_ptr_at = .{ x, y };
            _ = usys.log(comp_log, "gpu: the pointer as the controller's plane: asked; the arrow is composed until the driver has seen it run");
        },
        .reverted => leaveFlips("the driver put the firmware's picture back (its log says why)"),
        else => {
            hw_ptr = .failed;
            _ = usys.log(comp_log, "gpu: the driver refused the pointer plane; the pointer is composed");
        },
    }
}

/// On trial: has the driver seen it run?
fn hwPtrPoll() void {
    const rep = flipCall(.{ .settle = .{ .wait = 0 } }) orelse return leaveFlips("the display driver did not answer");
    switch (rep) {
        .pending => {},
        .shown => |sh| {
            if (sh.ptr == 1) {
                hw_ptr = .on;
                _ = usys.log(comp_log, "gpu: the pointer is the controller's plane: it moves without a present from here");
                // The composed arrow goes; the plane is in its place.
                if (cursor_on_screen) |r| {
                    cursor_on_screen = null;
                    recompose(r, .cursor);
                }
                hwPtrMove();
            } else {
                hw_ptr = .failed;
                _ = usys.warn(comp_log, "gpu: the pointer plane was given up (an error bit: the driver's lines say); the pointer is composed as before");
            }
        },
        .reverted => leaveFlips("the driver put the firmware's picture back (its log says why)"),
        else => {
            hw_ptr = .failed;
            _ = usys.warn(comp_log, "gpu: the pointer plane's trial was answered oddly; the pointer is composed as before");
        },
    }
}

/// A move: one message, when the place changed. While a window is
/// dragged (`dragHeld`) the pointer waits for the present instead.
fn hwPtrMove() void {
    if (!cursor_shown) return;
    if (dragHeld()) return;
    hwPtrSend(@intCast(cursor_x), @intCast(cursor_y), false);
}

fn hwPtrSend(x: i64, y: i64, with_flip: bool) void {
    if (hw_ptr_at) |at| if (at[0] == x and at[1] == y) return;
    const t0 = usys.cycles();
    const rep = flipCall(.{ .pointer = .{ .x = @bitCast(x), .y = @bitCast(y), .flags = @as(u64, hw_ptr_image) | 2 | (if (with_flip) @as(u64, 4) else 0) } }) orelse return leaveFlips("the display driver did not answer");
    pstats.ptr_call_us.add(cyclesToUs(usys.cycles() - t0));
    switch (rep) {
        .queued => {
            hw_ptr_at = .{ x, y };
            // Carried by the flip: its time is counted when that is shown.
            if (!with_flip and flip_ptr_first_us != 0) {
                pstats.ptp_us.add(absUs(usys.cycles()) -| flip_ptr_first_us);
                flip_ptr_first_us = 0;
            }
        },
        .reverted => leaveFlips("the driver put the firmware's picture back (its log says why)"),
        else => {
            hw_ptr = .failed;
            _ = usys.warn(comp_log, "gpu: the driver no longer takes the pointer plane (its lines say why); the pointer is composed as before");
            cursor_on_screen = null;
            flushCursor();
        },
    }
}

// ------------------------------------------- the pointer with a dragged window
//
// The pointer's plane moves at the next frame after the mouse does; a
// window dragged by its client moves a round trip later (the event to
// the client, its move, the compose, the present, the frame), so on
// the board the window trailed the arrow by one to three frames and
// the two visibly came apart. While a window is dragged (a press on a
// surface, then that surface moved by its owner with the button still
// held) the pointer is not moved on its own: it goes with the present,
// carried by the flip (`FlipReq.pointer` bit 2), at the grab point of
// the window as composed in that present: where the press landed in
// the window, which the client's move keeps under the pointer. At an
// edge where the window stops (it is clamped to the screen) the real
// pointer is used. No move for `drag_hold_ms` (the client stopped, or
// the drag was not a window's) and the pointer is immediate again;
// with no drag it always is.

var drag_sf: u64 = 0;
var drag_gx: i64 = 0;
var drag_gy: i64 = 0;
var drag_held = false;
var drag_move_ms: u64 = 0;
const drag_hold_ms: u64 = 50;

/// One drag's account, said when it ends (a line a drag, through the
/// flips only): what a person feels as smooth or not, by itself.
const DragStats = struct {
    t0_ms: u64 = 0,
    moves: u32 = 0,
    presents: u32 = 0,
    carried: u32 = 0,
    damage_px: Acc = .{},
    copy_us: Acc = .{},
    compose_us: Acc = .{},
    until_us: Acc = .{},
};
var dstats: DragStats = .{};

/// A drag under way: the pressed surface has moved since the press.
fn dragging() bool {
    return drag_sf != 0 and dstats.moves != 0;
}

fn dragSay() void {
    const d = &dstats;
    if (d.moves == 0 or !flip_on) return;
    // The standing display says a drag's account only under `debug=`.
    if (flip_standing and !usys.debugOn()) return;
    var line: [usys.log_line_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    const span = usys.nowMs() -| d.t0_ms;
    const davg = if (d.damage_px.n == 0) 0 else d.damage_px.sum / d.damage_px.n;
    w.print("gpu: flips: a window dragged: {d} moves, {d} presents in {d}.{d} s (the pointer carried by {d}); damage avg/max {d}/{d} kpx; avg/max ms: compose ", .{ d.moves, d.presents, span / 1000, span % 1000 / 100, d.carried, davg / 1000, d.damage_px.max / 1000 }) catch {};
    d.compose_us.write(&w);
    w.writeAll(", copy ") catch {};
    d.copy_us.write(&w);
    w.writeAll(", asked to shown ") catch {};
    d.until_us.write(&w);
    _ = usys.log(comp_log, w.buffered());
}

/// A press on surface `id`: the grab point, should its owner drag it.
fn dragPress(id: u64) void {
    if (drag_sf != 0) dragSay();
    dstats = .{ .t0_ms = usys.nowMs() };
    drag_held = false;
    drag_sf = 0;
    const sf = findSurface(id) orelse return;
    drag_sf = id;
    drag_gx = @as(i64, @intCast(cursor_x)) - @as(i64, sf.x);
    drag_gy = @as(i64, @intCast(cursor_y)) - @as(i64, sf.y);
}

/// The button let go: the pointer is its own again.
fn dragRelease() void {
    if (drag_sf != 0) dragSay();
    dstats = .{};
    drag_sf = 0;
    drag_held = false;
}

/// The pressed surface moved by its owner, the button held.
fn dragMoved(id: u64) void {
    if (id != drag_sf or prev_buttons == 0) return;
    dstats.moves +|= 1;
    if (!flip_on or hw_ptr != .on) return;
    drag_held = true;
    drag_move_ms = usys.nowMs();
    refreshTicks();
}

/// Whether the pointer goes with the present now (a drag held, its
/// last move recent).
fn dragHeld() bool {
    if (!drag_held) return false;
    if (!flip_on or hw_ptr != .on or usys.nowMs() -| drag_move_ms > drag_hold_ms) {
        drag_held = false;
        return false;
    }
    return true;
}

/// Just before a flip: the pointer where the window composed in it puts
/// the grab point, carried by that flip.
fn dragPointer() void {
    if (!cursor_shown or !dragHeld()) return;
    const sf = findSurface(drag_sf) orelse return dragRelease();
    const x: i64 = if (sf.x == 0 or sf.x + sf.w >= fb_w) @intCast(cursor_x) else @as(i64, sf.x) + drag_gx;
    const y: i64 = if (sf.y == 0 or sf.y + sf.h >= fb_h) @intCast(cursor_y) else @as(i64, sf.y) + drag_gy;
    pstats.drag_ptrs +|= 1;
    dstats.carried +|= 1;
    hwPtrSend(x, y, true);
}

// ------------------------------------------------- what presenting costs
//
// Counted always (a few adds a present), said every `pstats_every_ms`:
// through the flips always (a trial's log is how a smooth screen is told
// from a jittery one, on a machine with no console), on the firmware's
// frame buffer under `debug=gfx` (or the unit's name), so the two ways
// out can be set side by side on the same machine. The driver says its
// side in its own `hvs: flips:` line.

const Acc = struct {
    n: u32 = 0,
    sum: u64 = 0,
    max: u64 = 0,
    fn add(a: *Acc, v: u64) void {
        a.n +|= 1;
        a.sum +|= v;
        a.max = @max(a.max, v);
    }
    /// " A.a/B.b" in milliseconds from microseconds.
    fn write(a: *const Acc, w: *std.Io.Writer) void {
        const avg = if (a.n == 0) 0 else a.sum / a.n;
        w.print("{d}.{d}/{d}.{d}", .{ avg / 1000, avg % 1000 / 100, a.max / 1000, a.max % 1000 / 100 }) catch {};
    }
};

const PresentStats = struct {
    since_ms: u64 = 0,
    presents: u32 = 0,
    ptr_moves: u32 = 0,
    compose_us: Acc = .{},
    copy_us: Acc = .{},
    call_us: Acc = .{},
    query_us: Acc = .{},
    until_us: Acc = .{},
    ptp_us: Acc = .{},
    ptr_call_us: Acc = .{},
    /// Pixels copied into the buffer flipped to, a present (what it was
    /// owed: its own damage since it was last brought up to date).
    damage_px: Acc = .{},
    damage_rects: u64 = 0,
    /// Window moves asked for (a drag is one a pointer event).
    moves: u32 = 0,
    /// Pointer places carried by a flip (a window dragged).
    drag_ptrs: u32 = 0,
    written: u64 = 0,
    read: u64 = 0,
    queries: u32 = 0,
    waited: u32 = 0,
};
var pstats: PresentStats = .{};
const pstats_every_ms: u64 = 5000;
/// What the composition cost since the last present (cycles).
var flip_compose_cyc: u64 = 0;
/// The first pointer move not yet in a present, and the one the flip in
/// flight carries (cycle-clock microseconds; 0: none).
var flip_ptr_first_us: u64 = 0;
var flip_ptr_us: u64 = 0;
/// When the flip in flight was asked for.
var flip_asked_us: u64 = 0;

fn mbWrite(w: *std.Io.Writer, bytes: u64) void {
    const tenths = bytes * 10 / (1 << 20);
    w.print("{d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch {};
}

/// The line, if the time has come (or `force`: at the end of the flips).
fn presentStatsLine(force: bool) void {
    const now = usys.nowMs();
    if (pstats.since_ms == 0) pstats.since_ms = now;
    const span = now -| pstats.since_ms;
    if (!force and span < pstats_every_ms) return;
    if (pstats.presents == 0 and pstats.ptr_moves == 0) {
        pstats = .{ .since_ms = now };
        return;
    }
    var line: [usys.log_line_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    const p = &pstats;
    if (flip_on or force) {
        w.print("gpu: flips: {d} presents, {d} pointer moves in {d}.{d} s; avg/max ms: compose ", .{ p.presents, p.ptr_moves, span / 1000, span % 1000 / 100 }) catch {};
        p.compose_us.write(&w);
        w.writeAll(", copy ") catch {};
        p.copy_us.write(&w);
        w.writeAll(", flip call ") catch {};
        p.call_us.write(&w);
        w.writeAll(", asked to shown ") catch {};
        p.until_us.write(&w);
        w.writeAll(", pointer to shown ") catch {};
        p.ptp_us.write(&w);
        w.print(" ({d})", .{p.ptp_us.n}) catch {};
        _ = usys.log(comp_log, w.buffered());
        w = .fixed(&line);
        w.writeAll("gpu: flips: written ") catch {};
        mbWrite(&w, p.written);
        w.writeAll(", read back ") catch {};
        mbWrite(&w, p.read);
        w.print("; {d} asks avg/max ", .{p.queries}) catch {};
        p.query_us.write(&w);
        w.print(" ms; {d} times a frame was owed while one was in flight; {d} pointer calls avg/max ", .{ p.waited, p.ptr_call_us.n }) catch {};
        p.ptr_call_us.write(&w);
        w.writeAll(" ms") catch {};
        _ = usys.log(comp_log, w.buffered());
        // What each present copied (the buffer's own damage since it was
        // last flipped to): a window drag should be about the window.
        w = .fixed(&line);
        const davg = if (p.damage_px.n == 0) 0 else p.damage_px.sum / p.damage_px.n;
        const screen_px = @max(@as(u64, fb_w) * fb_h, 1);
        w.print("gpu: flips: damage a present avg/max {d}/{d} kpx ({d}%/{d}% of the screen), {d}.{d} rectangles a present; {d} window moves, the pointer carried by {d} flips", .{ davg / 1000, p.damage_px.max / 1000, davg * 100 / screen_px, p.damage_px.max * 100 / screen_px, if (p.presents == 0) 0 else p.damage_rects / p.presents, if (p.presents == 0) 0 else p.damage_rects * 10 / p.presents % 10, p.moves, p.drag_ptrs }) catch {};
    } else {
        w.print("gpu: plain: {d} copies, {d} pointer moves in {d}.{d} s; avg/max ms: compose ", .{ p.presents, p.ptr_moves, span / 1000, span % 1000 / 100 }) catch {};
        p.compose_us.write(&w);
        w.writeAll(", copy ") catch {};
        p.copy_us.write(&w);
        w.writeAll(", pointer to copied ") catch {};
        p.ptp_us.write(&w);
        w.print(" ({d}; then up to a frame of scanout); written ", .{p.ptp_us.n}) catch {};
        mbWrite(&w, p.written);
        w.writeAll(", read back ") catch {};
        mbWrite(&w, p.read);
    }
    _ = usys.log(comp_log, w.buffered());
    // Timed to the frame: what the timing came to (asked to shown and
    // pointer to shown above are the same numbers a boot without it
    // says, to set beside them).
    if ((flip_on or force) and pace_on) {
        w = .fixed(&line);
        w.writeAll("gpu: flips: paced: ") catch {};
        pacer.write(&w);
        _ = usys.log(comp_log, w.buffered());
        pacer.s = .{};
    }
    pstats = .{ .since_ms = now };
}

// The keep question: drawn by the compositor over everything (no client
// can draw above it or take its keys), through the new path only, so a
// yes means the new path shows a picture someone saw.
//
// It wears the system's look when it can: the font service (the
// optional `font` give) is asked, at the moment the question is asked,
// for the theme and for the question's every string laid out (each
// countdown second too) — by the font worker, a thread of its own, so
// the asking waits at most `keep_font_bound_ms` for it. What comes back
// is recorded (ui.typeface.Recorded: glyph runs over the atlas, which
// fontsvc only ever appends to) and the toolkit's question sheet
// (ui.paint.question) is painted over it in the served palette. From
// then on the question asks nothing of anyone: a font service that dies
// or hangs mid-question cannot take it down. When the font service is
// not given, not reached in time, or answers oddly, the built-in box
// (8x16 glyphs at 2x) asks instead, and the log says which and why.
const KeepState = enum { none, asking, kept, gone };
var keep_state: KeepState = .none;
var keep_deadline_ms: u64 = 0;
var keep_drawn_secs: u64 = 0;
const keep_ms = 15_000;
const keep_secs = keep_ms / 1000;
const keep_scale = 2;
const keep_lines = [_][]const u8{ "Keep this display?", "Enter or Y keeps it. Escape or N goes back.", "" };
/// How long the asking waits for the font service before the built-in
/// box asks instead.
const keep_font_bound_ms = 250;
var keep_styled = false;
var keep_box: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var keep_face: ui.typeface.Recorded = undefined;
var keep_pal: ui.Palette = undefined;
var keep_icons: ui.icons.Cache = undefined; // a brush's; the question draws no icon
// The styled box is painted into this, over what is under it, then
// written back: the backing is scatter-gather chunks, a canvas one run.
var keep_scratch: [*]u32 = undefined;
var keep_scratch_va: u64 = 0;
var keep_scratch_shm: u64 = 0;

// The question's words, in the system's look. Every string here is laid
// out when it is asked, so painting needs nothing more.
const keep_title = "Keep this display?";
const keep_body = "This picture comes through the new display driver.";
const keep_keys = [_]ui.paint.QuestionKey{
    .{ .key = "Enter", .action = "Keep", .primary = true },
    .{ .key = "Esc", .action = "Go back" },
};
fn keepCountdown(buf: *[24]u8, secs: u64) []const u8 {
    return std.fmt.bufPrint(buf, "Going back in {d} s.", .{@min(secs, keep_secs)}) catch "";
}
var keep_countdown: [24]u8 = undefined;
var keep_qlines: [2]ui.paint.QuestionLine = undefined;
fn keepQuestion(secs: u64) ui.paint.Question {
    keep_qlines = .{ .{ .text = keep_body }, .{ .text = keepCountdown(&keep_countdown, secs), .muted = true } };
    return .{ .title = keep_title, .lines = &keep_qlines, .keys = &keep_keys };
}

fn keepAsk() void {
    var l: [200]u8 = undefined;
    const t0 = usys.nowMs();
    if (keepGather()) |why| {
        keep_styled = false;
        const w = @min(fb_w, 46 * shared.font8x16.width * keep_scale + 64);
        const h = @min(fb_h, keep_lines.len * shared.font8x16.height * keep_scale + 48);
        keep_box = .{ .x = (fb_w - w) / 2, .y = (fb_h - h) / 3, .w = w, .h = h };
        _ = usys.warn(comp_log, std.fmt.bufPrint(&l, "gpu: the keep question in the built-in box ({s}): a box {d}x{d} at {d},{d} filled {x:0>6}", .{ why, keep_box.w, keep_box.h, keep_box.x, keep_box.y, keep_ground }) catch "gpu: the keep question in the built-in box");
    } else {
        keep_styled = true;
        _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gpu: the keep question in the system's look: ui {d} px, title {d} px, {s} theme, {s} contrast, laid out in {d} ms; a box {d}x{d} at {d},{d} filled {x:0>6}", .{
            font_work_px[0],                           font_work_px[1],
            @tagName(shared.apTheme(font_work_flags)), @tagName(shared.apContrast(font_work_flags)),
            usys.nowMs() -| t0,                        keep_box.w,
            keep_box.h,                                keep_box.x,
            keep_box.y,                                keep_pal.surface,
        }) catch "gpu: the keep question in the system's look");
    }
    keep_state = .asking;
    keep_deadline_ms = usys.nowMs() + keep_ms;
    keep_drawn_secs = keep_secs;
    _ = usys.warn(comp_log, "gpu: keep this display? asked on the screen; reverting in 15 s unless Enter or Y");
    recompose(keepRect(), .top);
    refreshTicks();
}

/// The system's look for the question, or why not (the built-in box
/// asks then). Waits for the font worker at most `keep_font_bound_ms`.
fn keepGather() ?[]const u8 {
    if (font_chan == 0) return "no font service was given to the compositor";
    if (font_wait == 0) return "the font worker did not start";
    const job = @atomicLoad(u64, &font_job, .acquire) + 1;
    @atomicStore(u64, &font_job, job, .release);
    _ = usys.notifySignal(font_bell, 1);
    const t0 = usys.nowMs();
    if (usys.timerArm(font_wait, usys.msToTicks(keep_font_bound_ms), 2) != .ok) return "no timer to bound the wait for the font service";
    defer _ = usys.timerArm(font_wait, 0, 0);
    while (@atomicLoad(u64, &font_done, .acquire) != job) {
        if (usys.nowMs() -| t0 >= keep_font_bound_ms) return "the font service did not lay the question out within 250 ms";
        _ = usys.notifyWait(font_wait);
    }
    if (font_work_why.len != 0) return font_work_why;
    keep_face = font_work;
    keep_pal = ui.palette.resolve(@enumFromInt(@intFromEnum(shared.apTheme(font_work_flags))), @enumFromInt(@intFromEnum(shared.apContrast(font_work_flags))), @enumFromInt(@intFromEnum(shared.apColors(font_work_flags))));
    const b = keepBrush(&ui.Canvas.empty);
    const size = ui.paint.questionSize(b, keepQuestion(keep_secs));
    const w = @min(fb_w, size.w);
    const h = @min(fb_h, size.h);
    keep_box = .{ .x = (fb_w - w) / 2, .y = (fb_h - h) / 3, .w = w, .h = h };
    const sh = usys.shmCreate((w * h * 4 + 4095) / 4096);
    if (sh.err != .ok) return "no memory to paint the question in";
    const m = usys.shmMap(sh.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(sh.data[0]);
        return "no memory to paint the question in";
    }
    keep_scratch_shm = sh.data[0];
    keep_scratch_va = m.data[0];
    keep_scratch = @ptrFromInt(m.data[0]);
    return null;
}

fn keepBrush(c: *const ui.Canvas) ui.Brush {
    return .{ .canvas = c, .face = keep_face.face(), .pal = &keep_pal, .icons = &keep_icons, .icon_px = 20 };
}

/// The question is over: its paint memory goes back.
fn keepRelease() void {
    if (keep_scratch_va != 0) _ = usys.shmUnmap(keep_scratch_va);
    if (keep_scratch_shm != 0) _ = usys.capDrop(keep_scratch_shm);
    keep_scratch_va = 0;
    keep_scratch_shm = 0;
    keep_styled = false;
}

fn keepSecondsLeft() u64 {
    const now = usys.nowMs();
    return if (keep_deadline_ms > now) (keep_deadline_ms - now + 999) / 1000 else 0;
}

fn keepRect() Rect {
    return keep_box;
}

/// The built-in box's ground.
const keep_ground: u32 = 0x0010_1820;

/// Paint the keep question where it meets `clip` (the last thing
/// composed but the arrow).
fn drawKeep(clip: Rect) void {
    if (keep_state != .asking) return;
    if (keep_styled) return drawKeepStyled(clip);
    const box = keepRect();
    const ir = intersect(box, clip) orelse return;
    fillRect(ir, keep_ground);
    // A border in the trusted path's colour.
    for ([_]Rect{
        .{ .x = box.x, .y = box.y, .w = box.w, .h = 3 },
        .{ .x = box.x, .y = box.y + box.h - 3, .w = box.w, .h = 3 },
        .{ .x = box.x, .y = box.y, .w = 3, .h = box.h },
        .{ .x = box.x + box.w - 3, .y = box.y, .w = 3, .h = box.h },
    }) |edge| if (intersect(edge, clip)) |e| fillRect(e, secure_word);
    var countdown: [48]u8 = undefined;
    const third = std.fmt.bufPrint(&countdown, "Going back in {d} s.", .{keep_drawn_secs}) catch "";
    for (keep_lines, 0..) |line0, li| {
        const line = if (li == 2) third else line0;
        const y0 = box.y + 24 + li * shared.font8x16.height * keep_scale;
        for (line, 0..) |ch, ci| {
            const x0 = box.x + 32 + ci * shared.font8x16.width * keep_scale;
            const gi: usize = if (ch < shared.font8x16.first or ch > shared.font8x16.last) 0 else ch - shared.font8x16.first;
            const glyph = shared.font8x16.glyphs[gi];
            for (0..shared.font8x16.height * keep_scale) |gy| {
                const py = y0 + gy;
                if (py < clip.y or py >= clip.y + clip.h) continue;
                const bits = glyph[gy / keep_scale];
                for (0..shared.font8x16.width * keep_scale) |gx| {
                    const px = x0 + gx;
                    if (px < clip.x or px >= clip.x + clip.w or px >= box.x + box.w - 4) continue;
                    if (bits & (@as(u8, 0x80) >> @intCast(gx / keep_scale)) != 0) fbPx(px, py, 0x00f0_f0f0);
                }
            }
        }
    }
}

/// The styled question where it meets `clip`: what is under the box
/// there is read into the scratch canvas (the sheet's rounded corners
/// blend over it), the toolkit paints the whole sheet clipped to that,
/// and the rows go back. Composed in the backing like everything else,
/// so the flips carry it whole: a countdown second is a recomposed box
/// in the buffer off the screen, never a half-drawn one on it.
fn drawKeepStyled(clip: Rect) void {
    const box = keep_box;
    const ir = intersect(box, clip) orelse return;
    const px = keep_scratch;
    for (ir.y..ir.y + ir.h) |y| fbRead(y * fb_stride + ir.x * fb_bpp, @ptrCast(px + (y - box.y) * box.w + (ir.x - box.x)), ir.w * fb_bpp);
    var c = ui.Canvas.init(px, box.w, box.h);
    c.clip_x0 = ir.x - box.x;
    c.clip_y0 = ir.y - box.y;
    c.clip_x1 = c.clip_x0 + ir.w;
    c.clip_y1 = c.clip_y0 + ir.h;
    ui.paint.question(keepBrush(&c), .{ .x = 0, .y = 0, .w = box.w, .h = box.h }, keepQuestion(keep_drawn_secs));
    for (ir.y..ir.y + ir.h) |y| fbWrite(y * fb_stride + ir.x * fb_bpp, @ptrCast(px + (y - box.y) * box.w + (ir.x - box.x)), ir.w * fb_bpp);
}

// ------------------------------------------------------ the font worker
//
// The one thread that talks to the font service, so a font service that
// is slow, hung or gone never holds the compositor: the asking waits on
// it with a bound (`keepGather`). It connects when it starts (a badged
// channel, a request buffer, the atlas mapped), and lays the question
// out for each job: the theme, the roles' metrics, every string.
var font_chan: u64 = 0; // the `font` give: fontsvc (0 = not given)
var font_bell: u64 = 0; // the worker waits here for a job
var font_wait: u64 = 0; // the asking waits here: bit 1 the worker's answer, bit 2 the bound
var font_stack: [32 << 10]u8 align(16) = undefined;
var font_job: u64 = 0; // the newest job asked for
var font_done: u64 = 0; // the last job the worker finished
// What the worker made for the job it finished last (read by the asking
// only once `font_done` says that job is done, and before it asks again).
var font_work: ui.typeface.Recorded = undefined;
var font_work_flags: u64 = 0;
var font_work_px: [2]u64 = .{ 0, 0 };
var font_work_why: []const u8 = "";
// The worker's own connection.
var fw_chan: u64 = 0;
var fw_buf: [*]u8 = undefined;
var fw_buf_len: usize = 0;
var fw_atlas: [*]const u8 = undefined;
var fw_atlas_w: usize = 0;
var fw_atlas_h: usize = 0;

fn fontStart() void {
    if (font_chan == 0) return;
    const a = usys.notifyCreate();
    if (a.err != .ok) return;
    const b = usys.notifyCreate();
    if (b.err != .ok) return;
    font_bell = a.data[0];
    if (usys.threadCreate(fontWorker, 0, &font_stack) != .ok) {
        _ = usys.warn(comp_log, "gpu: no thread for the font worker; the keep question will be the built-in box");
        return;
    }
    font_wait = b.data[0];
}

fn fontWorker(_: u64) callconv(.c) void {
    // Warm the font service's glyph cache with the question's strings
    // at the size of the moment, so the asking (bounded) seldom waits on
    // rasterizing; the job at the asking lays them out again, as they are
    // then, and its result is the one used.
    if (fontConnect()) _ = fontPrepare();
    while (true) {
        _ = usys.notifyWait(font_bell);
        const job = @atomicLoad(u64, &font_job, .acquire);
        if (job == @atomicLoad(u64, &font_done, .acquire)) continue;
        font_work_why = fontPrepare();
        @atomicStore(u64, &font_done, job, .release);
        _ = usys.notifySignal(font_wait, 1);
    }
}

var fw_why: []const u8 = "";
fn fontConnect() bool {
    if (fw_atlas_w != 0) return true;
    if (fw_chan == 0) {
        const reg = switch (usys.callTypedCap(shared.FontReq, shared.FontResp, font_chan, .register, 0)) {
            .ok => |ok| ok,
            .err => {
                fw_why = "the font service did not answer";
                return false;
            },
        };
        if (reg.rep != .registered or reg.cap == 0) {
            if (reg.cap != 0) _ = usys.capDrop(reg.cap);
            fw_why = "the font service refused a client";
            return false;
        }
        fw_chan = reg.cap;
    }
    if (fw_buf_len == 0) {
        const sh = usys.shmCreate(2);
        if (sh.err != .ok) {
            fw_why = "no memory for the font service's buffer";
            return false;
        }
        const m = usys.shmMap(sh.data[0]);
        if (m.err != .ok) {
            _ = usys.capDrop(sh.data[0]);
            fw_why = "no memory for the font service's buffer";
            return false;
        }
        const ok = switch (usys.callTyped(shared.FontReq, shared.FontResp, fw_chan, .attach_buf, sh.data[0])) {
            .ok => |rep| rep == .ok,
            .err => false,
        };
        _ = usys.capDrop(sh.data[0]);
        if (!ok) {
            _ = usys.shmUnmap(m.data[0]);
            fw_why = "the font service did not take a buffer";
            return false;
        }
        fw_buf = @ptrFromInt(m.data[0]);
        fw_buf_len = m.data[1] * 4096;
    }
    const at = switch (usys.callTypedCap(shared.FontReq, shared.FontResp, fw_chan, .atlas, 0)) {
        .ok => |ok| ok,
        .err => {
            fw_why = "the font service did not hand its atlas over";
            return false;
        },
    };
    const wh: u64 = switch (at.rep) {
        .atlas => |a| a.wh,
        else => 0,
    };
    if (at.cap == 0 or wh == 0) {
        if (at.cap != 0) _ = usys.capDrop(at.cap);
        fw_why = "the font service did not hand its atlas over";
        return false;
    }
    const am = usys.shmMap(at.cap);
    _ = usys.capDrop(at.cap);
    const aw: usize = shared.unpackHi(wh);
    const ah: usize = shared.unpackLo(wh);
    if (am.err != .ok or aw * ah > am.data[1] * 4096) {
        if (am.err == .ok) _ = usys.shmUnmap(am.data[0]);
        fw_why = "the font service's atlas could not be mapped";
        return false;
    }
    fw_atlas = @ptrFromInt(am.data[0]);
    fw_atlas_h = ah;
    fw_atlas_w = aw;
    return true;
}

/// Lay the question out into `font_work`: "" when it all came back.
fn fontPrepare() []const u8 {
    if (!fontConnect()) return fw_why;
    font_work_flags = switch (usys.callTyped(shared.FontReq, shared.FontResp, fw_chan, .appearance, 0)) {
        .ok => |rep| switch (rep) {
            .appearance => |a| a.flags,
            else => return "the font service did not give the theme",
        },
        .err => return "the font service did not give the theme",
    };
    font_work = ui.typeface.Recorded.init(fw_atlas, fw_atlas_w, fw_atlas_h);
    for ([_]ui.typeface.Role{ .ui, .title }, 0..) |role, i| {
        switch (usys.callTyped(shared.FontReq, shared.FontResp, fw_chan, .{ .metrics = .{ .role = @intFromEnum(role) } }, 0)) {
            .ok => |rep| switch (rep) {
                .metrics => |mm| {
                    if (mm.line == 0 or mm.line > 512 or mm.ascent > mm.line) return "the font service gave odd metrics";
                    font_work.setMetrics(role, .{ .line = @intCast(mm.line), .ascent = @intCast(mm.ascent) });
                    font_work_px[i] = mm.px;
                },
                else => return "the font service did not give its metrics",
            },
            .err => return "the font service did not give its metrics",
        }
    }
    if (!fontLay(.title, keep_title)) return "the font service did not lay the question out";
    if (!fontLay(.ui, keep_body)) return "the font service did not lay the question out";
    for (keep_keys) |k| {
        if (!fontLay(.ui, k.key) or !fontLay(.ui, k.action)) return "the font service did not lay the question out";
    }
    var cb: [24]u8 = undefined;
    for (0..keep_secs + 1) |s| {
        if (!fontLay(.ui, keepCountdown(&cb, s))) return "the font service did not lay the question out";
    }
    return "";
}

fn fontLay(role: ui.typeface.Role, s: []const u8) bool {
    if (s.len > fw_buf_len) return false;
    @memcpy(fw_buf[0..s.len], s);
    const laid = switch (usys.callTyped(shared.FontReq, shared.FontResp, fw_chan, .{ .layout = .{ .role = @intFromEnum(role), .px = 0, .len = s.len } }, 0)) {
        .ok => |rep| switch (rep) {
            .laid => |l| l,
            else => return false,
        },
        .err => return false,
    };
    var run: [96]ui.typeface.Glyph = undefined;
    if (laid.count > run.len or laid.count * @sizeOf(shared.FontGlyph) > fw_buf_len) return false;
    const src: [*]const shared.FontGlyph = @ptrCast(@alignCast(fw_buf));
    for (run[0..laid.count], src[0..laid.count]) |*d, g| d.* = .{ .pen_x = g.pen_x, .atlas_x = g.atlas_x, .atlas_y = g.atlas_y, .w = g.w, .h = g.h, .left = g.left, .top = g.top };
    return font_work.add(role, s, run[0..laid.count], shared.unpackHi(laid.pen));
}

/// A key while the question is up: the compositor's alone. True when
/// it was taken.
fn keepKey(c: u8) bool {
    if (keep_state != .asking) return false;
    switch (c) {
        '\r', '\n', 'y', 'Y' => {
            keep_state = .kept;
            recompose(keepRect(), .top);
            keepRelease();
            refreshTicks();
            const ok = if (flipCall(.keep)) |r| r == .ok else false;
            _ = usys.warn(comp_log, if (ok) "gpu: kept: the person said keep; the flips stay for this boot" else "gpu: keep was answered, and the driver did not take it");
        },
        27, 'n', 'N' => leaveFlips("the person said go back"),
        else => {},
    }
    return true;
}

/// The question's clock (each tick while it is up): the countdown
/// redrawn as it changes, and no answer in time is a no.
fn keepTick() void {
    if (keep_state != .asking) return;
    const left = keepSecondsLeft();
    if (left == 0) return leaveFlips("the keep question was not answered in 15 s");
    if (left != keep_drawn_secs) {
        keep_drawn_secs = left;
        recompose(keepRect(), .top);
    }
}

/// Under `debug=gfx`: the buffer on the screen against the backing (as
/// the copy packs it). A frame owed is presented first; then the front
/// buffer must hold every pixel the backing does: a two-buffer damage
/// fault (a rectangle owed to one buffer and not the other) is a stale
/// pixel here.
fn verifyFlip() void {
    if (!flip_on) return;
    flipSettle(true);
    if (!flip_on) return;
    presentNow();
    flipSettle(true);
    if (!flip_on or flip_inflight != null) return;
    const front = flip_front orelse return;
    pstats.read +|= @as(u64, fb_w) * fb_h * (if (flip_buf_px[front] == 1) @as(u64, 4) else 2);
    const px = flip_buf_px[front] orelse return;
    var bad: usize = 0;
    var fx: usize = 0;
    var fy: usize = 0;
    for (0..fb_h) |y| {
        fbRead(y * fb_stride, @ptrCast(&verify_row), fb_w * fb_bpp);
        const row = flip_va[front] + y * flip_pitch[px];
        for (verify_row[0..fb_w], 0..) |p, x| {
            const same = if (px == 1)
                @as(*const volatile u32, @ptrFromInt(row + x * 4)).* == p
            else
                @as(*const volatile u16, @ptrFromInt(row + x * 2)).* == shared.display.rgb565(p);
            if (same) continue;
            if (bad == 0) {
                fx = x;
                fy = y;
            }
            bad += 1;
        }
    }
    var l: [128]u8 = undefined;
    _ = usys.log(comp_log, if (bad == 0) std.fmt.bufPrint(&l, "gfx: verify flip clean (buffer {d}, {s}, flip {d})", .{ front, if (px == 1) "32-bit" else "5-6-5", flip_count }) catch "gfx: verify flip clean" else std.fmt.bufPrint(&l, "gfx: verify flip STALE {d} px, the first at {d},{d} (buffer {d})", .{ bad, fx, fy, front }) catch "gfx: verify flip STALE");
}

// -------------------------------------------------------- surfaces

/// The frontmost visible window — what a pill's toggle hides when it is
/// the one clicked. The desktop's chrome (the strut surfaces: the click
/// itself focused and raised the dock) and dialogs do not count; a window
/// that has not named itself yet does (a terminal is one before its
/// title, and it is in front of what it covers).
fn topmostWindow() u64 {
    var best_id: u64 = 0;
    var best_z: u32 = 0;
    for (&surfaces, 0..) |*sf, i| {
        if (!sf.used or sf.hidden or sf.dialog or sf.top) continue;
        if (i + 1 == strut_top.surface or i + 1 == strut_bottom.surface) continue;
        if (best_id == 0 or sf.z >= best_z) {
            best_id = i + 1;
            best_z = sf.z;
        }
    }
    return best_id;
}

/// Focus the topmost (highest-z) live surface, or none (0) — used when
/// the focused surface is destroyed (a GUI login closing leaves the
/// terminal beneath it focused, so keys reach the shell).
/// The surface titled by the two words `a`/`b`, or 0.
fn surfaceByTitle(a: u64, b: u64) u64 {
    var nbuf: [24]u8 = undefined;
    const want = shared.wordsToStr(&nbuf, .{ a, b, 0 });
    for (&surfaces, 0..) |*sf, i| {
        if (sf.used and std.mem.eql(u8, sf.title[0..sf.title_len], want)) return i + 1;
    }
    return 0;
}

/// A surface's id from its record.
fn surfaceId(sf: *const Surface) u64 {
    return (@intFromPtr(sf) - @intFromPtr(&surfaces)) / @sizeOf(Surface) + 1;
}

/// Bring a window forward: unhide it, raise and focus it (its dialog in
/// front of it, since a window waiting on its dialog cannot take keys),
/// and wake its owner to repaint with a `kind` 3 — only when it had been
/// hidden; a raise from behind changes no pixels of its own.
fn showWindow(chan_h: u64, id: u64) void {
    const sf = findSurface(id) orelse return;
    const was_hidden = sf.hidden;
    sf.hidden = false;
    raiseSurface(id); // recomposes its footprint if the stacking changed
    focusSurface(id);
    if (was_hidden) recompose(surfaceRect(sf), .show);
    if (dialogFor(id)) |d| {
        d.hidden = false;
        const did = surfaceId(d);
        raiseSurface(did);
        focusSurface(did);
        if (was_hidden) recompose(surfaceRect(d), .show);
    }
    if (was_hidden) wakeReader(chan_h, sf.owner, id, 3);
}

fn focusTopmost() void {
    var best_id: u64 = 0;
    var best_z: u32 = 0;
    var best_window = false;
    for (&surfaces, 0..) |*sf, i| {
        if (!sf.used or sf.hidden or sf.top) continue;
        // A menu temporarily raises titleless resident chrome. When its
        // target closes, keyboard focus belongs to the surviving application,
        // matching the active menu profile. Keep titleless console-only boots
        // as a fallback, and retain trusted surfaces as eligible windows.
        const window = sf.title_len != 0 or sf.trusted;
        if (best_id == 0 or (window and !best_window) or (window == best_window and sf.z >= best_z)) {
            best_id = i + 1;
            best_z = sf.z;
            best_window = window;
        }
    }
    focused = best_id;
}

/// Resident chrome is titleless and does not replace the active application.
/// The incarnation prevents recycled surface slots from inheriting old actions.
fn syncMenuApp() void {
    var candidate: u64 = 0;
    if (findSurface(focused)) |sf| {
        if (!sf.hidden and sf.title_len != 0) candidate = focused;
    }
    if (candidate == 0) {
        if (findSurface(menu_app)) |sf| {
            if (!sf.hidden and sf.title_len != 0 and sf.incarnation == menu_incarnation) candidate = menu_app;
        }
    }
    if (candidate == 0) {
        var z: u32 = 0;
        for (&surfaces, 0..) |*sf, i| {
            if (sf.used and !sf.hidden and sf.title_len != 0 and sf.z >= z) {
                candidate = i + 1;
                z = sf.z;
            }
        }
    }
    const incarnation = if (findSurface(candidate)) |sf| sf.incarnation else 0;
    if (candidate != menu_app or incarnation != menu_incarnation) {
        menu_app = candidate;
        menu_incarnation = incarnation;
        menu_token += 1;
    }
}
fn menuTarget(token: u64) ?*Surface {
    syncMenuApp();
    if (token == 0 or (token & shared.menus.token_bits) != (menu_token & shared.menus.token_bits)) return null;
    const sf = findSurface(menu_app) orelse return null;
    if (sf.trusted or sf.hidden) return null;
    if (findSurface(focused)) |f| if (f.trusted) return null;
    return sf;
}

fn anyTrusted() bool {
    for (&surfaces) |*sf| {
        if (sf.used and sf.trusted) return true;
    }
    return false;
}

/// Stacking key: the top layer above every ordinary surface, each layer
/// in its own z order.
fn layerZ(sf: *const Surface) u64 {
    return (@as(u64, @intFromBool(sf.top)) << 32) | sf.z;
}

/// Composited and hit by the pointer: not minimized, and not the top
/// layer while a login surface is up (a banner must never sit over or
/// beside the trusted prompt looking like part of it).
fn shown(sf: *const Surface) bool {
    if (!sf.used or sf.hidden or !sf.committed) return false;
    if (sf.top and anyTrusted()) return false;
    return true;
}

fn findSurface(id: u64) ?*Surface {
    if (id == 0 or id > max_surfaces) return null;
    const sf = &surfaces[id - 1];
    return if (sf.used) sf else null;
}

/// A surface at (x, y) of size w x h owned by `owner` (the caller's
/// badge): a fresh shm both we and the client map — the client draws into
/// it, we read it when compositing. It stacks above every existing
/// surface. A surface owned by the trusted badge is the login surface.
/// Returns the surface id and the cap.
/// Nudge a new window off any visible one it would land right on top of, so
/// two apps that both open centred (the file explorer and settings both do —
/// same x, a dozen pixels apart) don't perfectly overlap and read as a
/// single window. Windows the client placed at distinct spots (the desktop
/// drill's Alpha and Beta, a demo's explicit `at`) are far apart and never
/// collide, so they keep their exact positions. Stops before running the
/// window off the scanout — a heavily populated desktop just stacks again.
fn cascadePlace(xp: *u32, yp: *u32, w: u32, h: u32) void {
    const step: u32 = 28;
    var tries: u32 = 0;
    while (tries < max_surfaces) : (tries += 1) {
        var hit = false;
        for (&surfaces) |*sf| {
            if (!sf.used or sf.hidden) continue;
            const dx = if (sf.x > xp.*) sf.x - xp.* else xp.* - sf.x;
            const dy = if (sf.y > yp.*) sf.y - yp.* else yp.* - sf.y;
            if (dx < step and dy < step) {
                hit = true;
                break;
            }
        }
        if (!hit) return;
        if (@as(usize, xp.*) + step + w > fb_w or @as(usize, yp.*) + step + h > fb_h) return;
        xp.* += step;
        yp.* += step;
    }
}

fn createSurface(owner: u64, x_req: u32, y_req: u32, w: u32, h: u32, cascade: bool, activate: bool) ?struct { id: u64, shm: u64, x: u32, y: u32 } {
    var idx: usize = 0;
    while (idx < max_surfaces and surfaces[idx].used) idx += 1;
    if (idx == max_surfaces) return null;
    var x = x_req;
    var y = y_req;
    if (cascade) cascadePlace(&x, &y, w, h);
    const pages = (@as(usize, w) * h * fb_bpp + 4095) / 4096;
    if (pages == 0 or pages > fb_pages) return null;
    const s = usys.shmCreate(pages);
    if (s.err != .ok) return null;
    const m = usys.shmMap(s.data[0]);
    if (m.err != .ok) {
        _ = usys.capDrop(s.data[0]);
        return null;
    }
    surfaces[idx] = .{ .incarnation = next_incarnation, .used = true, .shm = s.data[0], .va = m.data[0], .len = m.data[1] * 4096, .x = x, .y = y, .w = w, .h = h, .z = next_z, .owner = owner, .trusted = owner == trusted_badge };
    next_incarnation += 1;
    next_z += 1;
    // A new surface takes focus — but a non-trusted surface may not steal
    // focus from the login surface: a hostile client cannot pull the
    // keyboard away from a trusted prompt (a small secure-attention rule).
    const trusted_has_focus = if (findSurface(focused)) |f| f.trusted else false;
    if (activate and (!trusted_has_focus or owner == trusted_badge)) focused = idx + 1;
    // Nothing is composed yet: the new surface's first commit shows it
    // (its damage is the whole surface). The compositor draws no focus
    // cue of its own, so a focus change here moves no other pixel; the
    // secure strip, which does follow focus, is `syncTrust`'s.
    return .{ .id = idx + 1, .shm = s.data[0], .x = x, .y = y };
}

fn destroySurface(sf: *Surface) void {
    // A strut goes with the chrome that declared it.
    const id = (@intFromPtr(sf) - @intFromPtr(&surfaces)) / @sizeOf(Surface) + 1;
    if (strut_top.surface == id) strut_top = .{};
    if (strut_bottom.surface == id) strut_bottom = .{};
    if (findSurface(pointer_capture)) |old| {
        if (old == sf) pointer_capture = 0;
    }
    if (findSurface(hover_surface)) |old| {
        if (old == sf) hover_surface = 0;
    }
    // A dialog that served this window serves nobody now: the id will be
    // reused, and a stranger must not inherit the panel.
    for (&surfaces) |*o| if (o.used and o.dialog and o.dialog_for == id) {
        o.dialog_for = 0;
    };
    if (sf.va != 0) _ = usys.shmUnmap(sf.va);
    if (sf.shm != 0) _ = usys.capDrop(sf.shm);
    sf.* = .{};
}

/// A client's channel died — it exited without `destroy_surface`, i.e. it
/// crashed (the crash-only case). Reap every window it owned: without this
/// the surface slot stays `used`, its buffer stays mapped and its shm cap
/// stays charged to the shared account, and the ghost keeps compositing
/// (and may hold focus). A clean exit already destroys its surfaces first
/// (guicmds' `defer closeSurface`), so this is the badge-teardown backstop
/// the model requires. Its parked input reader goes too.
fn reapClient(chan_h: u64, badge: u64) void {
    dropReader(badge);
    var reaped = false;
    var gone: [max_surfaces]Rect = undefined;
    var ngone: usize = 0;
    for (&surfaces, 0..) |*sf, i| {
        if (!sf.used or sf.owner != badge) continue;
        const was_focused = focused == i + 1;
        if (shown(sf)) {
            gone[ngone] = surfaceRect(sf);
            ngone += 1;
        }
        destroySurface(sf);
        if (was_focused) focusTopmost();
        reaped = true;
    }
    if (reaped) {
        // A menu had raised titleless chrome and the application it was
        // for died under it: the chrome's later `menu_restore` is refused
        // (the token moved on), so focus would stay stranded on the bar
        // until a click. Hand it to the topmost application instead.
        if (findSurface(focused)) |sf| {
            if (sf.title_len == 0 and !sf.trusted) focusTopmost();
        }
        for (gone[0..ngone]) |r| recompose(r, .destroy); // what was under them
        pumpFocus(chan_h); // a surviving window may have just gained focus
    }
}

/// A scanout rectangle, in pixels. Compositing is expressed as rectangles
/// so a commit can recompose (and ship) just its damage instead of the
/// whole scanout.
const Rect = struct { x: usize, y: usize, w: usize, h: usize };

/// The overlap of two rects, or null when they are disjoint.
fn intersect(a: Rect, b: Rect) ?Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// A surface's footprint on the scanout, clipped to it.
fn surfaceRect(sf: *const Surface) Rect {
    var w: usize = sf.w;
    if (@as(usize, sf.x) + w > fb_w) w = fb_w - @as(usize, sf.x);
    var h: usize = sf.h;
    if (@as(usize, sf.y) + h > fb_h) h = fb_h - @as(usize, sf.y);
    return .{ .x = sf.x, .y = sf.y, .w = w, .h = h };
}

/// A commit's damage rect (surface-local `xy`/`wh`, a zero size meaning
/// the whole surface) translated to scanout coordinates and clipped to
/// the surface's footprint. A bogus rect falls back to the whole surface.
fn damageRect(sf: *const Surface, xy: u64, wh: u64) Rect {
    const sr = surfaceRect(sf);
    const dw = shared.unpackHi(wh);
    const dh = shared.unpackLo(wh);
    if (dw == 0 or dh == 0) return sr;
    const local: Rect = .{
        .x = @as(usize, sf.x) + shared.unpackHi(xy),
        .y = @as(usize, sf.y) + shared.unpackLo(xy),
        .w = dw,
        .h = dh,
    };
    return intersect(local, sr) orelse sr;
}

/// Fill a scanout rect (already clipped) with one colour word.
fn fillRect(r: Rect, word: u32) void {
    var y = r.y;
    while (y < r.y + r.h) : (y += 1) fbSpan(y * fb_stride + r.x * fb_bpp, r.w, word);
}

/// Blit the part of a surface that falls in `r` (a rect within the
/// surface's scanout footprint) onto the framebuffer. The surface is
/// contiguous (w*bpp per row); the framebuffer is the scatter-gather
/// chunks, so each row goes through fbWrite.
fn blitRect(sf: *const Surface, r: Rect) void {
    const src: [*]const u8 = @ptrFromInt(sf.va);
    const radius = if (sf.rounded) ui.shape.radius(sf.w, sf.h) else 0;
    const left = r.x - sf.x;
    const right = left + r.w;
    var y = r.y;
    while (y < r.y + r.h) : (y += 1) {
        const local_y = y - sf.y;
        const row = local_y * @as(usize, sf.w) * fb_bpp;
        if (radius == 0 or (local_y >= radius and local_y < sf.h - radius)) {
            fbWrite(y * fb_stride + r.x * fb_bpp, src + row + left * fb_bpp, r.w * fb_bpp);
            continue;
        }
        // Only the two small corner squares need coverage and blending.
        // The opaque middle keeps the ordinary contiguous-row copy path.
        const middle_left = @max(left, radius);
        const middle_right = @min(right, sf.w - radius);
        if (middle_left < middle_right) fbWrite(y * fb_stride + (sf.x + middle_left) * fb_bpp, src + row + middle_left * fb_bpp, (middle_right - middle_left) * fb_bpp);
        var x = left;
        while (x < right) {
            if (x >= radius and x < sf.w - radius) {
                x = @min(right, sf.w - radius);
                continue;
            }
            const alpha = ui.shape.coverage(x, local_y, sf.w, sf.h, radius);
            if (alpha != 0) {
                const source = std.mem.readInt(u32, src[row + x * fb_bpp ..][0..4], .little);
                const off = y * fb_stride + (sf.x + x) * fb_bpp;
                var word = if (alpha == 255) source else ui.shape.blend(source, fbReadPixel(off), alpha);
                fbWrite(off, @ptrCast(&word), fb_bpp);
            }
            x += 1;
        }
    }
}

/// Pixel offsets and chunk boundaries are four-byte aligned, so a pixel
/// cannot straddle the framebuffer's separately mapped backing chunks.
fn fbReadPixel(off: usize) u32 {
    for (0..n_chunks) |c| {
        if (off >= fb_chunk_start[c] and off < fb_chunk_start[c] + fb_chunk_pages[c] * 4096) {
            const p: *const [4]u8 = @ptrFromInt(fb_va[c] + off - fb_chunk_start[c]);
            return std.mem.readInt(u32, p, .little);
        }
    }
    unreachable; // callers only access an already clipped scanout rectangle
}

/// Fill `n` pixels of the framebuffer starting at byte offset `off` with
/// one colour word (through the scatter-gather chunks).
fn fbSpan(off: usize, n: usize, word: u32) void {
    var run: [256]u32 = undefined;
    for (&run) |*p| p.* = word;
    const src: [*]const u8 = @ptrCast(&run);
    var done: usize = 0;
    while (done < n) {
        // The `: usize` is load-bearing: @min against the comptime length
        // narrows its result type to fit 256, and `take * fb_bpp` would then
        // overflow that narrow type (256*4 > its max). Keep the width.
        const take: usize = @min(n - done, run.len);
        fbWrite(off + done * fb_bpp, src, take * fb_bpp);
        done += take;
    }
}

/// Recompose the scanout: paint the ground, then every surface bottom to
/// top, then ship it to the host. Full recompose per commit — simple and
/// correct; per-rect composition is a later optimisation.
/// Recompose one scanout rectangle and ship just that rectangle to the
/// host. `clip` must already be within the scanout. The full-scanout
/// `composite()` is this over the whole framebuffer; a commit passes its
/// (translated, clipped) damage rect so only what changed is repainted
/// and transferred. Every step is clipped to `clip`, so pixels outside it
/// keep the value the host already holds.
fn compositeRect(clip: Rect, cause: Cause) bool {
    const t0 = usys.cycles();
    composeRect(clip);
    const t1 = usys.cycles();
    const ok = transferFlushRect(clip);
    const t2 = usys.cycles();
    tallyFrame(clip, cause, t1 - t0, t2 - t1);
    if (flip_on) {
        flip_compose_cyc += t1 - t0;
    } else if (plain and usys.debugOn()) {
        // The firmware's frame buffer: each rectangle is a copy out.
        pstats.presents +|= 1;
        pstats.compose_us.add(cyclesToUs(t1 - t0));
        pstats.copy_us.add(cyclesToUs(t2 - t1));
        pstats.written +|= @as(u64, clip.w) * clip.h * plain_bytes;
        if (cause == .cursor and flip_ptr_first_us != 0) {
            pstats.ptp_us.add(absUs(t2) -| flip_ptr_first_us);
            flip_ptr_first_us = 0;
        }
        presentStatsLine(false);
    }
    return ok;
}

/// Paint one scanout rectangle of the backing from the ground, the
/// surfaces, the secure strip and the cursor — without shipping it.
fn composeRect(clip: Rect) void {
    // The surfaces that reach into `clip`, bottom to top.
    var list: [max_surfaces]*Surface = undefined;
    var n: usize = 0;
    for (&surfaces) |*sf| {
        if (!shown(sf) or intersect(surfaceRect(sf), clip) == null) continue;
        var i = n;
        while (i > 0 and layerZ(list[i - 1]) > layerZ(sf)) : (i -= 1) list[i] = list[i - 1];
        list[i] = sf;
        n += 1;
    }
    // Occlusion: cut `clip` into cells along every surface's edges (and
    // a rounded surface's corner lines), so each cell lies wholly inside
    // or wholly outside each surface and its opaque middle. A cell is
    // painted from the topmost surface that covers it opaquely upward;
    // what is under that is never painted (the ground included). A run
    // of cells with the same plan is painted as one rectangle.
    var xs: [2 + 4 * max_surfaces]usize = undefined;
    var ys: [2 + 4 * max_surfaces]usize = undefined;
    var nx: usize = 0;
    var ny: usize = 0;
    addCut(&xs, &nx, clip.x, clip.x, clip.x + clip.w);
    addCut(&xs, &nx, clip.x + clip.w, clip.x, clip.x + clip.w);
    addCut(&ys, &ny, clip.y, clip.y, clip.y + clip.h);
    addCut(&ys, &ny, clip.y + clip.h, clip.y, clip.y + clip.h);
    for (list[0..n]) |sf| {
        const r = surfaceRect(sf);
        const rad = if (sf.rounded) ui.shape.radius(sf.w, sf.h) else 0;
        addCut(&xs, &nx, r.x, clip.x, clip.x + clip.w);
        addCut(&xs, &nx, r.x + r.w, clip.x, clip.x + clip.w);
        addCut(&ys, &ny, r.y, clip.y, clip.y + clip.h);
        addCut(&ys, &ny, r.y + r.h, clip.y, clip.y + clip.h);
        if (rad != 0) {
            addCut(&xs, &nx, @as(usize, sf.x) + rad, clip.x, clip.x + clip.w);
            addCut(&xs, &nx, @as(usize, sf.x) + sf.w -| rad, clip.x, clip.x + clip.w);
            addCut(&ys, &ny, @as(usize, sf.y) + rad, clip.y, clip.y + clip.h);
            addCut(&ys, &ny, @as(usize, sf.y) + sf.h -| rad, clip.y, clip.y + clip.h);
        }
    }
    std.sort.insertion(usize, xs[0..nx], {}, std.sort.asc(usize));
    std.sort.insertion(usize, ys[0..ny], {}, std.sort.asc(usize));
    for (0..ny - 1) |j| {
        const y0 = ys[j];
        const h = ys[j + 1] - y0;
        var run_x: usize = xs[0];
        var run_plan: ?Plan = null;
        for (0..nx - 1) |i| {
            const cell: Rect = .{ .x = xs[i], .y = y0, .w = xs[i + 1] - xs[i], .h = h };
            const plan = planCell(list[0..n], cell);
            if (run_plan) |rp| {
                if (rp.start == plan.start and rp.mask == plan.mask) continue;
                paintCells(list[0..n], .{ .x = run_x, .y = y0, .w = cell.x - run_x, .h = h }, rp);
            }
            run_x = cell.x;
            run_plan = plan;
        }
        if (run_plan) |rp| paintCells(list[0..n], .{ .x = run_x, .y = y0, .w = xs[nx - 1] - run_x, .h = h }, rp);
    }
    // Focus is shown by the client dimming its own chrome (titlebar +
    // traffic lights) when it is not focused — see `pumpFocus`, which tells
    // each window its focus state — so the compositor draws no focus border.
    // The trusted-path indicator: a strip across the very top of the
    // scanout, painted last of all so no client surface can forge it. It
    // is the secure colour only while the focused surface is the login
    // surface — the user's proof that the keyboard reaches login alone.
    // Only when a login surface actually exists: otherwise an ordinary
    // fullscreen client (a terminal) would have its top row overpainted.
    if (trust_token != 0 and anyTrusted()) {
        const secure = if (findSurface(focused)) |sf| sf.trusted else false;
        const word = if (secure) secure_word else bg_word;
        if (intersect(.{ .x = 0, .y = 0, .w = fb_w, .h = trust_strip }, clip)) |ir| fillRect(ir, word);
        // The layout the keyboard types, on the strip, while the login
        // has the keys: a field there cannot say it, nor fake it.
        if (secure) drawLayoutTag(clip);
    }
    // The pointer cursor, last of all — the compositor draws it (trusted),
    // so it may sit over any surface and even the secure strip.
    drawKeep(clip);
    drawCursor(clip);
}

/// Recompose and ship one rectangle (clipped to the scanout), unless the
/// ground has never been laid: then the first composite lays it all.
fn recompose(r: Rect, cause: Cause) void {
    if (!laid_ground) {
        _ = composite(cause);
        return;
    }
    if (intersect(r, .{ .x = 0, .y = 0, .w = fb_w, .h = fb_h })) |c| _ = compositeRect(c, cause);
}

/// What the screen shows of the trusted path, kept in step with the
/// surfaces: the secure strip's colour (none, ground, secure) and
/// whether the top layer is hidden because a login surface is up. Run
/// after every request and input batch; recomposes only the strip, or
/// the top layer's surfaces, when what they should show changed.
var strip_drawn: u2 = 0;
var trust_drawn = false;
fn stripState() u2 {
    if (trust_token == 0 or !anyTrusted()) return 0;
    const secure = if (findSurface(focused)) |sf| sf.trusted else false;
    return if (secure) 2 else 1;
}
fn syncTrust() void {
    const up = anyTrusted();
    if (up != trust_drawn) {
        trust_drawn = up;
        for (&surfaces) |*sf| if (sf.used and sf.top and !sf.hidden) recompose(surfaceRect(sf), .show);
    }
    const st = stripState();
    if (st != strip_drawn) {
        strip_drawn = st;
        recompose(.{ .x = 0, .y = 0, .w = fb_w, .h = trust_strip }, .focus);
        recompose(layoutTagRect(), .focus);
        if (st == 2 and !layout_tag_drawn) {
            layout_tag_drawn = true;
            var lb: [48]u8 = undefined;
            _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: secure strip shows {s}", .{layout_tag[0..layout_tag_len]}) catch "comp: secure strip");
        }
    } else if (st == 2 and !layout_tag_drawn) {
        layout_tag_drawn = true;
        var lb: [48]u8 = undefined;
        _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: secure strip shows {s}", .{layout_tag[0..layout_tag_len]}) catch "comp: secure strip");
    }
}

/// A cut at `v`, kept when it falls inside [lo, hi] and is not there yet.
fn addCut(cuts: []usize, n: *usize, v: usize, lo: usize, hi: usize) void {
    if (v < lo or v > hi) return;
    for (cuts[0..n.*]) |c| if (c == v) return;
    cuts[n.*] = v;
    n.* += 1;
}

/// How a cell is painted: from surface `start` up (null: the ground and
/// every surface), and which of the surfaces from there reach into it.
const Plan = struct { start: ?usize, mask: u32 };

fn planCell(list: []const *Surface, cell: Rect) Plan {
    var start: ?usize = null;
    var k = list.len;
    while (k > 0) {
        k -= 1;
        if (coversOpaquely(list[k], cell)) {
            start = k;
            break;
        }
    }
    var mask: u32 = 0;
    for (list, 0..) |sf, i| {
        if (start != null and i < start.?) continue;
        if (intersect(surfaceRect(sf), cell) != null) mask |= @as(u32, 1) << @intCast(i);
    }
    return .{ .start = start, .mask = mask };
}

/// The cell lies inside the surface's pixels that hide what is under
/// them: all of it, or for a rounded one all but its corner squares.
fn coversOpaquely(sf: *const Surface, cell: Rect) bool {
    const r = surfaceRect(sf);
    if (cell.x < r.x or cell.y < r.y or cell.x + cell.w > r.x + r.w or cell.y + cell.h > r.y + r.h) return false;
    if (!sf.rounded) return true;
    const rad = ui.shape.radius(sf.w, sf.h);
    const sx: usize = sf.x;
    const sy: usize = sf.y;
    const rows_ok = cell.y >= sy + rad and cell.y + cell.h <= sy + sf.h -| rad;
    const cols_ok = cell.x >= sx + rad and cell.x + cell.w <= sx + sf.w -| rad;
    return rows_ok or cols_ok;
}

fn paintCells(list: []const *Surface, r: Rect, plan: Plan) void {
    if (r.w == 0 or r.h == 0) return;
    if (plan.start == null) {
        fillRect(r, bg_word);
        gfx.ground_px += r.w * r.h;
    }
    for (list, 0..) |sf, i| {
        if (plan.mask & (@as(u32, 1) << @intCast(i)) == 0) continue;
        if (intersect(surfaceRect(sf), r)) |ir| {
            blitRect(sf, ir);
            gfx.blit_px += ir.w * ir.h;
            if (!verifying and !ownerStill(sf.owner)) owe(sf, ir);
        }
    }
}

// ------------------------------------------- reading a client's buffer
//
// A client draws its window in place, in the buffer it shares with this
// service, and then commits what changed. Its buffer says what it means
// only while it is still: blocked in a commit, or parked for input. Any
// other recompose that reads it (a raise, the pointer's arrow, what a
// destroyed window uncovers, a commit of the window beneath it) may read
// it half drawn, and the client's next commit covers only what its own
// diff says changed from its last frame, not what this service read in
// between. Until 2026-12-11 that left half-drawn pieces on the screen:
// the dock's band after a press raised it mid-draw (the gfx drill's
// "verify STALE" at y=968, one run in four under load), and dark
// arrow-sized blocks where the pointer had been. So whatever is read
// while its owner may be drawing is owed, and composed again as soon as
// the owner is still. Nothing is deferred: what is composed now is shown
// now, and corrected moments later if it was read mid-draw.

/// The client whose request is being served (its buffers are still: it
/// is blocked in that call until it is answered).
var committing_owner: ?u64 = null;

const max_owed = 8;
var verifying = false;

/// Add `r` to what `sf` owes: into a rectangle whose union with it adds
/// little (a quarter more than the two), else a free slot, else the one
/// whose union grows least. Arrows read along a sweep are neighbours
/// whose bounding box is a long diagonal band: kept apart, they cost
/// what was read.
fn owe(sf: *Surface, r: Rect) void {
    const ra = r.w * r.h;
    for (&sf.owed) |*o| if (o.*) |x| {
        const u = unionRect(x, r);
        if (contains(x, r)) return;
        if (u.w * u.h * 4 <= (x.w * x.h + ra) * 5) {
            o.* = u;
            return;
        }
    };
    for (&sf.owed) |*o| if (o.* == null) {
        o.* = r;
        return;
    };
    var best: usize = 0;
    var best_growth: usize = std.math.maxInt(usize);
    for (sf.owed, 0..) |o, i| {
        const x = o.?;
        const u = unionRect(x, r);
        const growth = u.w * u.h - x.w * x.h;
        if (growth < best_growth) {
            best_growth = growth;
            best = i;
        }
    }
    sf.owed[best] = unionRect(sf.owed[best].?, r);
}

fn contains(outer: Rect, inner: Rect) bool {
    return inner.x >= outer.x and inner.y >= outer.y and inner.x + inner.w <= outer.x + outer.w and inner.y + inner.h <= outer.y + outer.h;
}

fn ownerStill(owner: u64) bool {
    if (committing_owner) |c| if (c == owner) return true;
    for (&readers) |*rd| if (rd.used and rd.badge == owner and rd.token != 0) return true;
    return false;
}

/// The owner is still now: what was read of its surfaces while it might
/// not have been is composed again. (Composing it may read another
/// client mid-draw: that one then owes in its turn.)
fn payOwed(owner: u64) void {
    const saved = committing_owner;
    committing_owner = owner;
    defer committing_owner = saved;
    for (&surfaces) |*sf| {
        if (!sf.used or sf.owner != owner) continue;
        for (&sf.owed) |*o| {
            const r = o.* orelse continue;
            o.* = null;
            if (shown(sf)) recompose(r, .owed);
        }
    }
}

/// Recompose and ship the whole scanout. Used at bring-up and whenever a
/// change is not confined to one damage rect (a focus switch moves the
/// cue and can flip the secure strip; a destroy uncovers whatever was
/// beneath). It also lays the ground across the scanout, which the
/// per-rect commits below then preserve outside their own rects.
fn composite(cause: Cause) bool {
    laid_ground = true;
    cursor_on_screen = if (flip_on and hw_ptr == .on) null else cursorOnScanout();
    arrow_x = cursor_x;
    arrow_y = cursor_y;
    strip_drawn = stripState();
    trust_drawn = anyTrusted();
    gfx.full += 1;
    return compositeRect(.{ .x = 0, .y = 0, .w = fb_w, .h = fb_h }, cause);
}
var laid_ground: bool = false;

// ------------------------------------------------- the drawing tally
//
// What drawing costs, counted always (a handful of adds a frame) and
// said only when the boot says `debug=gfx` (or names this unit): one
// `gfx: burst` line per burst of frames — from the first frame after a
// quiet spell to 300 ms without one — with what was composed (the
// rectangles recomposed), how much of it was ground and how much was
// copied from surfaces (overdraw: more than composed means pixels
// painted twice), what was shipped to the scanout, the commits that
// asked for it, and the time each stage took. Then the compositor checks
// itself: it recomposes the whole scanout band by band into a scratch
// and counts the pixels that differ from what partial updates left
// (`gfx: verify clean` or `gfx: verify STALE …`). A drill reads both.

const Cause = enum { commit, cursor, move, focus, raise, create, destroy, show, ground, mode, top, owed, other };

const Tally = struct {
    frames: u64 = 0,
    full: u64 = 0,
    composed_px: u64 = 0,
    ground_px: u64 = 0,
    blit_px: u64 = 0,
    shipped_px: u64 = 0,
    commits_whole: u64 = 0,
    commits_rect: u64 = 0,
    commit_px: u64 = 0,
    cause_px: [@typeInfo(Cause).@"enum".fields.len]u64 = @splat(0),
    compose_cycles: u64 = 0,
    ship_cycles: u64 = 0,
    began_ms: u64 = 0,
    last_ms: u64 = 0,
};
var gfx: Tally = .{};
var gfx_open = false;
/// A burst ends after this long without a frame.
const gfx_quiet_ms = 300;

fn tallyFrame(clip: Rect, cause: Cause, compose: u64, ship: u64) void {
    const now = usys.nowMs();
    if (!gfx_open) {
        // What was counted since the last burst closed (this frame's
        // ground and blits, the commit that asked for it) is this burst's.
        gfx.began_ms = now;
        gfx_open = true;
        if (usys.debugOn()) refreshTicks();
    }
    gfx.last_ms = now;
    gfx.frames += 1;
    const px = clip.w * clip.h;
    gfx.composed_px += px;
    gfx.shipped_px += px;
    gfx.cause_px[@intFromEnum(cause)] += px;
    gfx.compose_cycles += compose;
    gfx.ship_cycles += ship;
}

/// Once at start, before anything is composed: what the composition
/// target costs to read and to blend into, per pixel, said in the log
/// (DESIGN "Measuring the machine: bench"). The blend mixes each pixel
/// with itself, so the backing is unchanged. Cached memory blends at a
/// nanosecond or two a pixel on the Raspberry Pi; uncached, many times
/// that.
var self_test_weights = [2]u32{ 128, 128 };
var whole_copies_said: u32 = 0;

fn backingSelfTest(log_h: u64) void {
    const t0 = usys.cycles();
    var sum: u32 = 0;
    var px: u64 = 0;
    for (0..n_chunks) |i| {
        const p: [*]const u32 = @ptrFromInt(fb_va[i]);
        const words = fb_chunk_pages[i] * 4096 / 4;
        for (p[0..words]) |w| sum +%= w;
        px += words;
    }
    std.mem.doNotOptimizeAway(sum);
    // Two weights the compiler cannot see sum to 256: the mix is a real
    // read, multiply and write, and comes back to the same pixel.
    const wa: u32 = @as(*const volatile u32, &self_test_weights[0]).*;
    const wb: u32 = @as(*const volatile u32, &self_test_weights[1]).*;
    const t1 = usys.cycles();
    for (0..n_chunks) |i| {
        const p: [*]u32 = @ptrFromInt(fb_va[i]);
        const words = fb_chunk_pages[i] * 4096 / 4;
        for (p[0..words]) |*d| {
            const v = d.*;
            const rb = ((v & 0xff00ff) * wa + (v & 0xff00ff) * wb) >> 8 & 0xff00ff;
            const ag = (((v >> 8) & 0xff00ff) * wa + ((v >> 8) & 0xff00ff) * wb) & 0xff00ff00;
            d.* = rb | ag;
        }
    }
    const t2 = usys.cycles();
    var l: [128]u8 = undefined;
    const blend_ns10 = cyclesToUs(t2 - t1) * 10_000 / @max(px, 1);
    _ = usys.log(log_h, std.fmt.bufPrint(&l, "gpu: perf backing {d} MB: read {d} MB/s, blend {d}.{d} ns/px", .{ px * 4 >> 20, px * 4 / @max(cyclesToUs(t1 - t0), 1), blend_ns10 / 10, blend_ns10 % 10 }) catch "gpu: perf backing");
}

fn cyclesToUs(c: u64) u64 {
    return c * 1_000_000 / @max(usys.cycleHz(), 1);
}

/// A cycle count since boot as microseconds (no overflow however long
/// the machine has run: divided first).
fn absUs(c: u64) u64 {
    return c / @max(usys.cycleHz() / 1_000_000, 1);
}

/// Close a burst that has gone quiet: say it, check the screen, start
/// afresh. Called on every wake of the serve loop and on the timer the
/// open burst keeps armed.
fn gfxIdleCheck() void {
    if (!gfx_open) {
        if (gfx_recheck_at != 0 and usys.nowMs() >= gfx_recheck_at and usys.debugOn()) gfxVerify();
        return;
    }
    if (usys.nowMs() -| gfx.last_ms < gfx_quiet_ms) return;
    gfx_open = false;
    const t = gfx;
    gfx = .{};
    refreshTicks();
    if (!usys.debugOn()) return;
    var l: [256]u8 = undefined;
    _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gfx: burst frames={d} full={d} composed={d} ground={d} blitted={d} shipped={d} commits={d}/{d} commit_px={d} ms={d} compose_us={d} ship_us={d}", .{
        t.frames,       t.full,          t.composed_px, t.ground_px,             t.blit_px,                    t.shipped_px,
        t.commits_rect, t.commits_whole, t.commit_px,   t.last_ms -| t.began_ms, cyclesToUs(t.compose_cycles), cyclesToUs(t.ship_cycles),
    }) catch "gfx: burst");
    var c: [256]u8 = undefined;
    var n: usize = 0;
    const head = "gfx: causes";
    @memcpy(c[0..head.len], head);
    n = head.len;
    inline for (@typeInfo(Cause).@"enum".fields, 0..) |f, i| {
        if (t.cause_px[i] != 0) {
            const part = std.fmt.bufPrint(c[n..], " {s}={d}", .{ f.name, t.cause_px[i] }) catch c[n..n];
            n += part.len;
        }
    }
    _ = usys.log(comp_log, c[0..n]);
    gfxVerify();
}

/// When a check found pixels that differ, it is made once more after
/// this many quiet milliseconds before they are called stale: a client
/// may have been drawing into its buffer, not yet committed, as the
/// first one looked (its commit then comes, and is composed, between
/// the two). Pixels nobody recomposed are still wrong at the second.
var gfx_recheck_at: u64 = 0;
/// Second looks taken since the first found a difference.
var gfx_rechecks: u32 = 0;
/// How many second looks a difference that lies only under drawing
/// clients gets before it is called stale anyway: 3 s of looks, every
/// 300 ms. A client that is never still at any of them (none draws
/// that much) is reported as before, so this delays a verdict and never
/// drops one.
const gfx_max_rechecks = 10;

fn gfxVerify() void {
    const final = gfx_recheck_at != 0;
    const last = final and gfx_rechecks + 1 >= gfx_max_rechecks;
    // Only the last look may fix: one that puts back what it composed
    // leaves the evidence for the next (and owes nothing, so no repaint
    // covers a real miss before that look sees it).
    var v = verifyScreen(last);
    if (v.sure + v.unsure != 0 and !last and (!final or v.sure == 0)) {
        // A first look that differed, or a second whose every differing
        // pixel lies under a client that was drawing: look again.
        if (final) {
            // What the check before 2026-12-12 called stale, said.
            gfx_rechecks += 1;
            var lb: [128]u8 = undefined;
            _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "gfx: verify again: {d} px under a client drawing, the first at {d},{d}", .{ v.unsure, v.ux, v.uy }) catch "gfx: verify again");
        }
        gfx_recheck_at = usys.nowMs() + gfx_quiet_ms;
        refreshTicks();
        return;
    }
    // A sure difference at a look that put it back: once more, to fix
    // the screen and owe what a drawing client's buffer gave (the
    // verdict is this look's).
    if (v.sure != 0 and !last) _ = verifyScreen(true);
    gfx_recheck_at = 0;
    const rechecks = gfx_rechecks;
    gfx_rechecks = 0;
    refreshTicks();
    if (plain and !flip_on) verifyCopyOut();
    verifyFlip();
    var l: [160]u8 = undefined;
    if (v.sure + v.unsure == 0) {
        _ = usys.log(comp_log, if (rechecks == 0) "gfx: verify clean" else std.fmt.bufPrint(&l, "gfx: verify clean (after {d} looks while a client drew)", .{rechecks + 1}) catch "gfx: verify clean");
    } else if (v.sure != 0) {
        _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gfx: verify STALE {d} px, the first at {d},{d} (where every client was still)", .{ v.sure + v.unsure, v.x, v.y }) catch "gfx: verify STALE");
    } else {
        v.x = v.ux;
        v.y = v.uy;
        _ = usys.log(comp_log, std.fmt.bufPrint(&l, "gfx: verify STALE {d} px, the first at {d},{d} (under a client drawing at each of {d} looks)", .{ v.unsure, v.x, v.y, rechecks + 1 }) catch "gfx: verify STALE");
    }
}

/// On a plain frame buffer, under `debug=gfx` only: what the screen
/// holds against what the backing says it should (packed as the copy
/// out packs). The composed buffer can be right while the copy out is
/// wrong, and the check above reads only the composed buffer. The
/// screen is ordinary memory (the Pi's firmware frame buffer, mapped
/// uncached), so reading it is slow and safe; it is never read in
/// normal operation.
fn verifyCopyOut() void {
    pstats.read +|= @as(u64, fb_w) * fb_h * plain_bytes;
    var bad: usize = 0;
    var fx: usize = 0;
    var fy: usize = 0;
    for (0..fb_h) |y| {
        fbRead(y * fb_stride, @ptrCast(&verify_row), fb_w * fb_bpp);
        const row = plain_va + y * plain_pitch;
        for (verify_row[0..fb_w], 0..) |px, x| {
            const same = if (plain_bytes == 4)
                @as(*const volatile u32, @ptrFromInt(row + x * 4)).* == px
            else
                @as(*const volatile u16, @ptrFromInt(row + x * 2)).* == shared.display.rgb565(px);
            if (same) continue;
            if (bad == 0) {
                fx = x;
                fy = y;
            }
            bad += 1;
        }
    }
    var l: [96]u8 = undefined;
    _ = usys.log(comp_log, if (bad == 0) "gfx: verify copy-out clean" else std.fmt.bufPrint(&l, "gfx: verify copy-out STALE {d} px, the first at {d},{d}", .{ bad, fx, fy }) catch "gfx: verify copy-out STALE");
}

const verify_rows = 16;
var verify_saved: [verify_rows * shared.display.max_w]u32 = undefined;
var verify_row: [shared.display.max_w]u32 = undefined;

/// Recompose the whole scanout a band at a time over what partial
/// updates left there, and count the pixels that come out different: a
/// rectangle someone forgot to recompose (or a client that drew and did
/// not commit) is a stale pixel here. With `fix` (the last look) a band
/// that differed is shipped, so the screen is right afterwards either
/// way. Not counted in the tally.
///
/// A differing pixel under a surface whose owner is not still (not
/// parked for input, not in a call being served) is `unsure`: that
/// owner may be drawing into the buffer this look just read, its commit
/// not yet made. Until 2026-12-12 the second look counted those as
/// stale like any other, and once in about twenty runs under load the
/// gfx drill failed with "verify STALE 6368 px, the first at 1134,16":
/// the top bar's clock, which redraws its whole bar in place every
/// second, read mid-draw, its commit logged just after the verdict.
/// Pixels where every client was still are `sure`.
const Verdict = struct { sure: usize = 0, unsure: usize = 0, x: usize = 0, y: usize = 0, ux: usize = 0, uy: usize = 0 };
fn verifyScreen(fix: bool) Verdict {
    const saved = gfx;
    defer gfx = saved;
    // A look that puts back what it composed is not a frame, so what it
    // reads of a client mid-draw is not owed. The last look ships the
    // bands that differ, and owes as any frame does.
    verifying = !fix;
    defer verifying = false;
    var v: Verdict = .{};
    var y: usize = 0;
    while (y < fb_h) : (y += verify_rows) {
        const h = @min(verify_rows, fb_h - y);
        for (0..h) |r| fbRead((y + r) * fb_stride, @ptrCast(verify_saved[r * fb_w ..].ptr), fb_w * fb_bpp);
        const band: Rect = .{ .x = 0, .y = y, .w = fb_w, .h = h };
        composeRect(band);
        // The surfaces in this band whose owners may be drawing.
        var busy: [max_surfaces]Rect = undefined;
        var nb: usize = 0;
        for (&surfaces) |*sf| {
            if (!shown(sf) or ownerStill(sf.owner)) continue;
            if (intersect(surfaceRect(sf), band)) |ir| {
                busy[nb] = ir;
                nb += 1;
            }
        }
        var bad = false;
        for (0..h) |r| {
            fbRead((y + r) * fb_stride, @ptrCast(&verify_row), fb_w * fb_bpp);
            for (verify_row[0..fb_w], verify_saved[r * fb_w ..][0..fb_w], 0..) |now, was, x| {
                if (now == was) continue;
                bad = true;
                const under_busy = for (busy[0..nb]) |b| {
                    if (x >= b.x and x < b.x + b.w and y + r >= b.y and y + r < b.y + b.h) break true;
                } else false;
                if (under_busy) {
                    if (v.unsure == 0) {
                        v.ux = x;
                        v.uy = y + r;
                    }
                    v.unsure += 1;
                } else {
                    if (v.sure == 0) {
                        v.x = x;
                        v.y = y + r;
                    }
                    v.sure += 1;
                }
            }
        }
        // A band that differed: shipped as recomposed when this is the
        // last look, else put back as it was until the second.
        if (bad) {
            if (fix) {
                _ = transferFlushRect(band);
            } else for (0..h) |r| fbWrite((y + r) * fb_stride, @ptrCast(verify_saved[r * fb_w ..].ptr), fb_w * fb_bpp);
        }
    }
    return v;
}

/// Read `len` bytes of the backing at linear offset `off` (fbWrite's
/// mirror, across the scatter-gather chunks).
fn fbRead(off: usize, dst: [*]u8, len: usize) void {
    var o = off;
    var d: usize = 0;
    var rem = len;
    while (rem > 0) {
        const c = o / (chunk_pages * 4096);
        if (c >= n_chunks) return;
        const chunk_end = fb_chunk_start[c] + fb_chunk_pages[c] * 4096;
        if (o >= chunk_end) return;
        const n = @min(rem, chunk_end - o);
        const src: [*]const u8 = @ptrFromInt(fb_va[c] + (o - fb_chunk_start[c]));
        @memcpy(dst[d .. d + n], src[0..n]);
        o += n;
        d += n;
        rem -= n;
    }
}

// ------------------------------------------------------------- focus

/// The layout the seat types with, as the secure strip shows it: up to
/// eight ASCII bytes (its label when that is ASCII, else its xkb name in
/// capitals: "EN", "DE", "RU", "IN(DEVA)"), and whether it changed since
/// the strip was drawn.
var layout_tag: [8]u8 = @splat(0);
var layout_tag_len: usize = 0;
var layout_tag_drawn = false;
fn refreshKeyState() void {
    if (keys_chan == 0) return;
    const st = switch (usys.callTyped(shared.KeyReq, shared.KeyResp, @atomicLoad(u64, &keys_chan, .acquire), .state, 0)) {
        .ok => |rep| switch (rep) {
            .state => |x| x,
            else => return,
        },
        .err => return,
    };
    var name: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, st.name));
    const label: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, st.label));
    const label_len = std.mem.indexOfScalar(u8, &label, 0) orelse 8;
    var ascii = label_len > 0;
    for (label[0..label_len]) |c| {
        if (c < 32 or c >= 127) ascii = false;
    }
    var tag: [8]u8 = @splat(0);
    var n: usize = 0;
    if (ascii) {
        @memcpy(tag[0..label_len], label[0..label_len]);
        n = label_len;
    } else {
        n = std.mem.indexOfScalar(u8, &name, 0) orelse 8;
        for (name[0..n], 0..) |c, i| tag[i] = std.ascii.toUpper(c);
    }
    if (n == layout_tag_len and std.mem.eql(u8, tag[0..n], layout_tag[0..n])) return;
    layout_tag = tag;
    layout_tag_len = n;
    layout_tag_drawn = false;
    var lb: [48]u8 = undefined;
    _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: the keyboard types {s}", .{tag[0..n]}) catch "comp: layout");
    if (stripState() == 2) recompose(layoutTagRect(), .focus);
}

/// Where the secure strip shows the layout: a tab hanging from the strip
/// at the right, in the strip's colour, the compositor's alone.
fn layoutTagRect() Rect {
    const w = layout_tag_len * shared.font8x16.width + 12;
    return .{ .x = fb_w -| w -| 16, .y = trust_strip, .w = w, .h = shared.font8x16.height + 4 };
}

fn drawLayoutTag(clip: Rect) void {
    if (layout_tag_len == 0) return;
    const box = layoutTagRect();
    const ir = intersect(box, clip) orelse return;
    fillRect(ir, secure_word);
    for (layout_tag[0..layout_tag_len], 0..) |ch, ci| {
        const x0 = box.x + 6 + ci * shared.font8x16.width;
        const gi: usize = if (ch < shared.font8x16.first or ch > shared.font8x16.last) 0 else ch - shared.font8x16.first;
        const glyph = shared.font8x16.glyphs[gi];
        for (0..shared.font8x16.height) |gy| {
            const py = box.y + 2 + gy;
            if (py < ir.y or py >= ir.y + ir.h) continue;
            for (0..shared.font8x16.width) |gx| {
                const px = x0 + gx;
                if (px < ir.x or px >= ir.x + ir.w) continue;
                if (glyph[gy] & (@as(u8, 0x80) >> @intCast(gx)) != 0) fbPx(px, py, 0x00ff_ffff);
            }
        }
    }
}

/// Set up the keyboard the seat gave us: our own shm buffer for
/// keysvc's read replies. Called once if we hold a keys channel.
fn setupKeyboard() void {
    const ks = usys.shmCreate(1);
    if (ks.err != .ok) usys.exit(171);
    const km = usys.shmMap(ks.data[0]);
    if (km.err != .ok) usys.exit(172);
    keys_buf = @ptrFromInt(km.data[0]);
    keys_shm = ks.data[0];
    keys_attached = 1;
    _ = usys.callTyped(shared.KeyReq, shared.KeyResp, keys_chan, .setup, ks.data[0]);
}

/// The key events keysvc has (blocks until one): how many words are at
/// `keys_buf`; null when keysvc did not answer.
fn readKeys() ?usize {
    return switch (usys.callTyped(shared.KeyReq, shared.KeyResp, keys_chan, .{ .read = .{ .max = key_ring_cap / 2 } }, 0)) {
        .ok => |rep| switch (rep) {
            .n => |x| @intCast(x.n),
            else => null,
        },
        .err => null,
    };
}

/// A window that may be walked to: the same rule focusTopmost applies.
/// Only windows take part once any exist: titleless resident chrome
/// (the bar, the dock) is never a keyboard target here, with the same
/// fallback for a display of raw titleless surfaces (the focus drill, a
/// console-only boot); never a surface that takes no keys, nor one in
/// the top layer (a notice banner).
fn walkable(sf: *const Surface, any_window: bool) bool {
    if (any_window and sf.title_len == 0 and !sf.trusted) return false;
    return !sf.no_focus and !sf.top;
}

/// The focus moved (by any path: a click, a new window, a minimize, a
/// step of a walk): the recency list hears it unless a walk is open
/// (the walk commits when Alt is let go), and keysvc hears it so a
/// pending dead key is not finished in another window.
fn noteFocus() void {
    if (focused == focus_seen) return;
    focus_seen = focused;
    if (!walking) mruTouch(focused);
    // A trusted surface (the login) gets no Compose key: keysvc is told
    // with the focus, and again when a new instance is taken.
    const trusted = if (findSurface(focused)) |sf| sf.trusted else false;
    @atomicStore(bool, &focus_trusted, trusted, .release);
    if (keys_chan != 0) _ = usys.callTyped(shared.KeyReq, shared.KeyResp, @atomicLoad(u64, &keys_chan, .acquire), .{ .focus = .{ .trusted = @intFromBool(trusted) } }, 0);
}

/// Whether the focus is on a trusted surface, as keysvc was last told.
var focus_trusted = false;

fn mruTouch(id: u64) void {
    const sf = findSurface(id) orelse return;
    const entry: MruEntry = .{ .id = id, .incarnation = sf.incarnation };
    var at: usize = mru.len - 1;
    for (mru, 0..) |m, i| if (m.id == id and m.incarnation == entry.incarnation) {
        at = i;
        break;
    };
    std.mem.copyBackwards(MruEntry, mru[1 .. at + 1], mru[0..at]);
    mru[0] = entry;
}

/// One step of an Alt-Tab walk (Shift: backwards): the first step takes
/// the windows in recency order, most recent first, and moves to the
/// second; each step after moves on. The window stepped to is shown,
/// raised and focused at once (a window that has the keys and is
/// covered is a window typed into blind, 2026-12-10); the walk is
/// committed when Alt is let go (`commitWalk`), and only then does the
/// recency list change. A switcher drawn over the screen will be built
/// on this walk.
fn walkStep(chan_h: u64, back: bool) void {
    // Focus never leaves a login surface: a trusted prompt keeps the
    // keyboard (secure attention), and its Tab is its own (field
    // navigation), not the compositor's to steal.
    if (findSurface(focused)) |sf| {
        if (sf.trusted) return;
    }
    if (!walking) {
        var any_window = false;
        for (&surfaces) |*sf| {
            if (sf.used and (sf.title_len != 0 or sf.trusted)) any_window = true;
        }
        walk_len = 0;
        // The focused window first, then the rest by recency, then any
        // never focused, by slot.
        if (findSurface(focused)) |sf| if (walkable(sf, any_window)) {
            walk[0] = focused;
            walk_len = 1;
        };
        for (mru) |m| {
            const sf = findSurface(m.id) orelse continue;
            if (sf.incarnation != m.incarnation or !walkable(sf, any_window)) continue;
            if (std.mem.indexOfScalar(u64, walk[0..walk_len], m.id) != null) continue;
            walk[walk_len] = m.id;
            walk_len += 1;
        }
        for (1..max_surfaces + 1) |id| {
            const sf = findSurface(id) orelse continue;
            if (!walkable(sf, any_window)) continue;
            if (std.mem.indexOfScalar(u64, walk[0..walk_len], id) != null) continue;
            walk[walk_len] = id;
            walk_len += 1;
        }
        // When the focus is on no window (the bar, the dock, a window
        // just minimized), the first step goes to the most recent one.
        walk_at = if (walk_len > 0 and walk[0] == focused) 0 else walk_len -| 1;
        walking = true;
    }
    if (walk_len == 0 or (walk_len == 1 and walk[0] == focused)) return;
    walk_at = if (back) (walk_at + walk_len - 1) % walk_len else (walk_at + 1) % walk_len;
    const id = walk[walk_at];
    const sf = findSurface(id) orelse return;
    if (id == focused) return;
    const was_hidden = sf.hidden;
    // Switching to a minimized window restores it — the dock pill's
    // restore, by keyboard: unhide, raise, focus, and wake the owner
    // to repaint (kind 3). A covered one is raised and focused.
    showWindow(chan_h, id);
    var lb: [64]u8 = undefined;
    _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: switch to {s}{s}", .{ sf.title[0..sf.title_len], if (was_hidden) " (restored)" else "" }) catch "comp: switch");
    if (was_hidden) _ = usys.log(comp_log, "comp: switch restored");
}

/// Alt let go: the walk ends where it is, and that window is now the
/// most recent.
fn commitWalk() void {
    if (!walking) return;
    walking = false;
    mruTouch(focused);
    focus_seen = focused;
    var lb: [64]u8 = undefined;
    const title = if (findSurface(focused)) |sf| sf.title[0..sf.title_len] else "";
    _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: walk committed on {s}", .{title}) catch "comp: walk committed");
}

/// The next keystroke for the focused surface: keys go to whoever has
/// focus, and Alt-Tab cycles focus here rather than reaching a client.
// Concurrent input readers. Reading the keyboard is a blocking call to
// inputsvc, so it cannot happen on the serve loop without stalling every
// other client. Instead a dedicated reader thread does the blocking read,
// pushes each key into a single-producer/single-consumer ring, and rings
// the doorbell; the serve loop parks each `next_input` (its reply token)
// and, woken by the doorbell, hands each key to the parked reader that
// owns the focused surface. So any number of clients can have a read
// pending at once and the compositor never blocks.
var key_bell: u64 = 0;
var key_reader_stack: [32 << 10]u8 align(16) = undefined;

const key_ring_cap = 256;
var key_ring: [key_ring_cap]u64 = undefined;
var key_head: usize = 0; // consumer (serve loop)
var key_tail: usize = 0; // producer (reader thread)

fn keyRingPush(c: u64) void {
    const t = @atomicLoad(usize, &key_tail, .monotonic);
    const nt = (t + 1) % key_ring_cap;
    if (nt == @atomicLoad(usize, &key_head, .acquire)) return; // full: drop
    key_ring[t] = c;
    @atomicStore(usize, &key_tail, nt, .release);
}
fn keyRingPeek() ?u64 {
    const h = @atomicLoad(usize, &key_head, .monotonic);
    if (h == @atomicLoad(usize, &key_tail, .acquire)) return null;
    return key_ring[h];
}
fn keyRingPop() void {
    const h = @atomicLoad(usize, &key_head, .monotonic);
    @atomicStore(usize, &key_head, (h + 1) % key_ring_cap, .release);
}

/// The reader thread: block on keysvc for key events, buffer them, ring
/// the doorbell. keysvc not answering is the keyboard stopped: said once,
/// and nothing stands in for it (no driver is read here). Meanwhile this
/// thread asks init, slowly, for the keyboard service again (`again`:
/// init answers with the instance that is up, and refuses while the unit
/// is down — it comes back by its unit file's restart budget, or a
/// `start`, never because the compositor asked) and reads from the new
/// one when there is one.
var keys_lost = false;
/// How many keyboard services this compositor has read from: 1 from the
/// start, one more for each it took back (`keyboard_seat` says it, so a
/// client that slept through a stop sees the return).
var keys_attached: u64 = 0;
/// The `again` give: an end of init's that answers `reintroduce` for
/// this unit's own gives. 0: a stopped keyboard stays stopped.
var again_chan: u64 = 0;
/// The shared buffer keysvc's read replies are written in (ours, mapped
/// at `keys_buf`): lent again to a new instance.
var keys_shm: u64 = 0;

/// A new instance of the keyboard service, if init has one up: its
/// channel replaces the dead one's, and it is lent the same buffer. The
/// dead channel's cap is not dropped (the serve thread may be in a call
/// on it; a handle freed under it could name something else): one cap a
/// restart, and restarts are bounded by keysvc's budget.
fn reattachKeys() bool {
    if (again_chan == 0) return false;
    const cap = switch (usys.callTypedCap(shared.InitRequest, shared.InitReply, again_chan, .{ .reintroduce = .{ .tag = @intFromEnum(shared.CapTag.keys), .index = 0 } }, 0)) {
        .ok => |ok| blk: {
            if (ok.rep != .connected or ok.cap == 0) {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                return false;
            }
            break :blk ok.cap;
        },
        .err => return false,
    };
    switch (usys.callTyped(shared.KeyReq, shared.KeyResp, cap, .setup, keys_shm)) {
        .ok => |rep| if (rep != .ok) {
            _ = usys.capDrop(cap);
            return false;
        },
        .err => {
            _ = usys.capDrop(cap);
            return false;
        },
    }
    @atomicStore(u64, &keys_chan, cap, .release);
    _ = @atomicRmw(u64, &keys_attached, .Add, 1, .acq_rel);
    _ = usys.callTyped(shared.KeyReq, shared.KeyResp, cap, .{ .focus = .{ .trusted = @intFromBool(@atomicLoad(bool, &focus_trusted, .acquire)) } }, 0);
    return true;
}

fn keyReader(_: u64) callconv(.c) void {
    while (true) {
        const n = readKeys() orelse {
            if (!keys_lost) {
                @atomicStore(bool, &keys_lost, true, .release);
                _ = usys.warn(comp_log, "comp: the keyboard service is not answering: nothing types until it is back");
            }
            usys.sleepMs(250);
            if (reattachKeys()) {
                // Back now, not at its first key: a read waits for one.
                @atomicStore(bool, &keys_lost, false, .release);
                _ = usys.log(comp_log, "comp: the keyboard service is back (a new instance)");
                // The serve loop asks it which layout types (the secure
                // strip, `keyboard_seat`), as for a change of layout.
                keyRingPush((shared.keyboard.keymap.Event{ .action = shared.keyboard.keymap.action.layout_changed }).pack());
                _ = usys.notifySignal(key_bell, 1);
            }
            continue;
        };
        if (keys_lost) {
            @atomicStore(bool, &keys_lost, false, .release);
            _ = usys.log(comp_log, "comp: the keyboard service is back");
        }
        for (0..n) |i| keyRingPush(keys_buf[i]);
        if (n != 0) _ = usys.notifySignal(key_bell, 1);
    }
}

// Parked readers: one outstanding `next_input` per client, named by the
// reply token so the serve loop can answer it later. `tick_ticks` > 0 (a
// `next_input_tick` reader) also wants a periodic wake — see the timer.
const max_readers = max_surfaces;
/// `tick_ticks` is the period this reader asked for; `tick_elapsed` counts
/// the timer's fires toward it, so a client asking for a second is woken
/// once a second however fast the timer runs for a faster client.
/// `wake_owed`: an `appearance_changed` came while this reader was not
/// parked (busy rendering); its next read is answered at once with the
/// tick it missed.
const Reader = struct { used: bool = false, badge: u64 = 0, token: u64 = 0, tick_ticks: u64 = 0, tick_elapsed: u64 = 0, tick_due: bool = false, yield_to_input: bool = false, wake_owed: bool = false };
var readers: [max_readers]Reader = @splat(.{});

// The tick timer rides the input doorbell (`key_bell`) with a distinct bit
// so the serve loop can tell a tick from a keystroke; it is armed only
// while some reader wants ticks, at the shortest period any of them asked.
const tick_bit: u64 = 2;
var tick_armed: u64 = 0; // the period currently armed (ticks); 0 = off

fn parkReader(badge: u64, token: u64, tick_ticks: u64) void {
    for (&readers) |*rd| if (rd.used and rd.badge == badge) {
        rd.token = token; // a client re-reads: replace its (already answered) token
        if (tick_ticks != rd.tick_ticks) rd.tick_elapsed = 0;
        rd.tick_ticks = tick_ticks;
        if (tick_ticks == 0) rd.tick_due = false;
        refreshTicks();
        return;
    };
    for (&readers) |*rd| if (!rd.used) {
        rd.* = .{ .used = true, .badge = badge, .token = token, .tick_ticks = tick_ticks };
        refreshTicks();
        return;
    };
}

/// Arm the tick timer at the shortest period any reader wants, or disarm
/// it when none do — so an idle compositor (no ticking client) never wakes.
fn refreshTicks() void {
    var want: u64 = if (preview_deadline != 0) 1 else 0;
    // A frame owed to the flips comes back within a tick; the keep
    // question's countdown four times a second. With the driver's bell
    // a flip in flight is told when taken, and a frame owed meanwhile
    // goes out then: no tick for either.
    const flight = flip_pending or flip_inflight != null;
    if (flip_on and ((flight and !flip_rings) or hw_ptr == .asking or drag_held)) want = 1;
    // A frame owed waiting for its slot: the tick is the wake it counts on.
    if (flip_on and pace_waiting) want = 1;
    if (keep_state == .asking) {
        const t = usys.msToTicks(250);
        if (want == 0 or t < want) want = t;
    }
    // An open drawing burst, when it is to be said, needs a wake to see
    // it end.
    if ((gfx_open or gfx_recheck_at != 0) and usys.debugOn()) {
        const t = usys.msToTicks(100);
        if (want == 0 or t < want) want = t;
    }
    for (&readers) |*rd| if (rd.used and rd.tick_ticks != 0) {
        if (want == 0 or rd.tick_ticks < want) want = rd.tick_ticks;
    };
    if (want != tick_armed and key_bell != 0) {
        _ = usys.timerArm(key_bell, want, tick_bit); // want == 0 disarms
        tick_armed = want;
    }
}

/// A timer fired (every `tick_armed` ticks, the shortest period asked):
/// advance each ticking reader toward its own period and mark those that
/// reached it due, retaining one coalesced tick for a client still busy.
/// Until 2026-09-17 every fire marked every reader due, so a window
/// asking for a second re-rendered at the bar's 100 ms clock rate — the
/// Activity app read 18% of a core while idle, all of it its own paint.
fn dispatchTicks(chan_h: u64) void {
    expirePreview();
    gfxIdleCheck();
    for (&readers) |*rd| if (rd.used and rd.tick_ticks != 0) {
        rd.tick_elapsed += @max(tick_armed, 1);
        if (rd.tick_elapsed >= rd.tick_ticks) {
            rd.tick_elapsed = 0;
            rd.tick_due = true; // coalesce, but retain ticks while the client renders
        }
    };
    dispatchDueTicks(chan_h, false);
}

/// A wake `appearance_changed` owed this badge's reader, paid as it
/// parks: the tick that makes its loop re-read the font and palette.
fn payWake(chan_h: u64, badge: u64) void {
    for (&readers) |*rd| if (rd.used and rd.badge == badge) {
        if (!rd.wake_owed or rd.token == 0) return;
        const t = rd.token;
        rd.token = 0;
        rd.wake_owed = false;
        rd.tick_due = false;
        _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = focused, .kind = 2, .arg = 0 } }, 0, t);
        return;
    };
}

fn dispatchDueTicks(chan_h: u64, before_input: bool) void {
    for (&readers) |*rd| {
        if (!rd.used or !rd.tick_due or rd.token == 0) continue;
        if (before_input and rd.yield_to_input) continue;
        const t = rd.token;
        rd.token = 0;
        rd.tick_due = false;
        rd.yield_to_input = true;
        _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = focused, .kind = 2, .arg = 0 } }, 0, t);
    }
}
/// Hand one event of `kind` (for a given `surface`) to a specific badge's
/// parked reader, if one waits — used to wake a minimized window's owner
/// so it repaints on restore. No reader parked (or none for that badge):
/// nothing happens; the surface is shown regardless, so its retained
/// pixels are already back — the wake only prompts a fresh repaint.
fn wakeReader(chan_h: u64, badge: u64, surface: u64, kind: u64) void {
    for (&readers) |*rd| if (rd.used and rd.badge == badge and rd.token != 0) {
        const t = rd.token;
        rd.token = 0;
        rd.yield_to_input = false;
        _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = surface, .kind = kind, .arg = 0 } }, 0, t);
        return;
    };
    // Nobody parked: kept on the surface for the next park (2026-09-24).
    if (findSurface(surface)) |sf| sf.wake_kind = kind;
}

/// Tell each surface whose focus state changed about it — a `kind` 4 event
/// (arg 1 = now focused, 0 = not) to its owner's parked reader — so a
/// window dims or brightens its own chrome. Only a surface with a reader
/// waiting is told; one without keeps its state pending (its owner is busy
/// and will re-park) and is caught on a later call. Called after every
/// request (and after the input doorbell), so any focus change — a click,
/// a new window, a minimize, a restore, an Alt-Tab switch — reaches both the
/// window losing focus and the one gaining it. A parked reader delivering
/// a focus event is consumed, so the client re-issues `next_input`, exactly
/// as for a key or tick.
///
/// The keyboard going to resident chrome (the top bar's menu, the dock:
/// titleless, never an application) does not unfocus the application
/// whose menus the bar shows: that window stays lit, as it was when
/// the bar was clicked. Until 2026-12-15 it was told it lost focus, and
/// moving from one menu to the next (one closes, the window has the
/// keys for an instant, the next opens) flashed its whole chrome bright
/// and dim, once a menu crossed.
fn pumpFocus(chan_h: u64) void {
    noteFocus();
    syncMenuApp();
    const chrome_keys = if (findSurface(focused)) |f| f.title_len == 0 and !f.trusted else false;
    for (&surfaces, 0..) |*sf, i| {
        if (!sf.used) continue;
        if (sf.menu_key != 0) {
            if (takeReader(sf.owner)) |t| {
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = i + 1, .kind = 0, .arg = sf.menu_key } }, 0, t);
                sf.menu_key = 0;
            }
            continue;
        }
        if (sf.wake_kind != 0) {
            if (takeReader(sf.owner)) |t| {
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = i + 1, .kind = sf.wake_kind, .arg = 0 } }, 0, t);
                sf.wake_kind = 0;
            }
            continue;
        }
        if (sf.output_dirty) {
            if (takeReader(sf.owner)) |t| {
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = i + 1, .kind = 7, .arg = shared.packPair(sf.x, sf.y) } }, 0, t);
                sf.output_dirty = false;
            }
            continue;
        }
        const desired = !sf.hidden and (focused == i + 1 or (chrome_keys and menu_app == i + 1 and sf.incarnation == menu_incarnation));
        if (sf.notified_focus == desired) continue;
        var delivered = false;
        for (&readers) |*rd| if (rd.used and rd.badge == sf.owner and rd.token != 0) {
            const t = rd.token;
            rd.token = 0;
            rd.yield_to_input = false;
            _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = i + 1, .kind = 4, .arg = @intFromBool(desired) } }, 0, t);
            delivered = true;
            break;
        };
        if (delivered) {
            sf.notified_focus = desired;
            refreshTicks();
        }
    }
}

fn takeReader(badge: u64) ?u64 {
    for (&readers) |*rd| if (rd.used and rd.badge == badge and rd.token != 0) {
        const t = rd.token;
        // Consuming input is not unsubscribing. Resetting the timer here
        // lets repeated pointer/key events postpone refresh indefinitely.
        rd.token = 0;
        rd.yield_to_input = false;
        return t;
    };
    return null;
}
fn dropReader(badge: u64) void {
    setRich(badge, false);
    for (&readers) |*rd| if (rd.used and rd.badge == badge) {
        rd.* = .{};
        refreshTicks();
        return;
    };
}

/// A key event as `badge`'s reader is told it: the word (`kind` 8) for a
/// client that asked for rich keys, else the legacy byte (`kind` 0).
fn keyInput(badge: u64, surface: u64, w: u64) shared.GpuResp {
    if (isRich(badge)) return .{ .input = .{ .surface = surface, .kind = 8, .arg = w } };
    return .{ .input = .{ .surface = surface, .kind = 0, .arg = shared.keyboard.Event.unpack(w).legacy() } };
}

/// Whether `badge` is told anything of this event: a rich client every
/// event, any other only one with a legacy byte.
fn keyFor(badge: u64, w: u64) bool {
    return isRich(badge) or shared.keyboard.Event.unpack(w).legacy() != 0;
}

/// Hand a key event to surface `id`'s owner: now, if it has a reader
/// parked and nothing queued ahead, else behind what is queued for it
/// (in arrival order, with the pointer's events around it).
fn deliverKey(chan_h: u64, id: u64, w: u64) void {
    const sf = findSurface(id) orelse return;
    if (!keyFor(sf.owner, w)) return;
    if (sf.pend_head != sf.pend_tail) {
        pendPush(sf, .{ .key = w });
        return;
    }
    const token = takeReader(sf.owner) orelse {
        pendPush(sf, .{ .key = w });
        return;
    };
    _ = usys.replyTypedTo(shared.GpuResp, chan_h, keyInput(sf.owner, id, w), 0, token);
}

fn isModifier(code: u16) bool {
    return switch (code) {
        42, 54, 29, 97, 56, 100, 125, 126 => true,
        else => false,
    };
}

/// Hand buffered key events to the client that owns the focused surface.
/// Alt-Tab is absorbed here (it walks the focus, never reaches a client),
/// and the Alt release that ends a walk with it. A press goes to the
/// focused surface and its release to the same surface, wherever the
/// focus is by then; a modifier's release with no press seen (held
/// across a walk) goes to the focused one. An event with no reader
/// waiting joins its surface's queue until one parks — buffered, like a
/// terminal's own fifo, never delivered elsewhere.
fn dispatchKeys(chan_h: u64) void {
    while (keyRingPeek()) |w| {
        const e = shared.keyboard.Event.unpack(w);
        const code: u16 = e.code;
        if (e.phase == .release) {
            keyRingPop();
            // Alt let go ends a walk; that release was the walk's.
            if (walking and (code == 56 or code == 100 or !e.mods.alt)) {
                commitWalk();
                if (code == 56 or code == 100) {
                    press_target[code] = 0;
                    continue;
                }
            }
            const target = press_target[code];
            press_target[code] = 0;
            if (target != 0) {
                deliverKey(chan_h, target, w);
            } else if (isModifier(code)) {
                if (findSurface(focused) != null) deliverKey(chan_h, focused, w);
            }
            continue;
        }
        // The seat's layout changed: the secure strip says which, and no
        // window is told.
        if (e.action == shared.keyboard.keymap.action.layout_changed) {
            keyRingPop();
            refreshKeyState();
            continue;
        }
        // A key pressed without Alt ends a walk (its release was lost).
        if (walking and !e.mods.alt and !isModifier(code)) commitWalk();
        const c = e.legacy();
        if (e.action == shared.keyboard.menu_focus or e.action == shared.keyboard.launcher) {
            const bar = findSurface(menu_bar);
            const secure = if (findSurface(focused)) |sf| sf.trusted else false;
            if (bar == null or bar.?.incarnation != menu_bar_incarnation or bar.?.hidden or bar.?.title_len != 0 or secure) {
                keyRingPop();
                continue;
            }
            syncMenuApp();
            focusSurface(menu_bar);
            // Preserve the key while the bar is busy; ordinary delivery below
            // wakes only its owner, never the previously focused application.
        }
        if (e.action == shared.keyboard.switch_window) {
            walkStep(chan_h, e.mods.shift); // composites what it changed (showWindow)
            keyRingPop();
            press_target[code] = 0;
            continue; // reserved even with only one window
        }
        // The keep question takes every key while it is up.
        if (c != 0 and keepKey(c)) {
            keyRingPop();
            press_target[code] = 0;
            continue;
        }
        keyRingPop();
        if (findSurface(focused) == null) {
            press_target[code] = 0;
            continue; // nothing focused: the key has nowhere to go
        }
        if (e.phase == .press) press_target[code] = @intCast(focused);
        deliverKey(chan_h, focused, w);
    }
}

// ----------------------------------------------------------- pointer
//
// A virtio tablet (inputsvc in pointer mode, reached over `ptr_chan`)
// gives the compositor an absolute cursor. A second reader thread does
// the blocking pointer reads and pushes frames into its own SPSC ring,
// ringing the same input doorbell the keyboard uses; the serve loop
// drains both. The cursor is compositor-drawn (trusted) on top of
// everything, so moving it recomposites only the small rectangle it
// vacates and the one it enters. A button change (or a move while a
// button is held — a drag) is routed to the surface under the cursor;
// a press also gives that surface focus (click-to-focus). Pure moves
// reach only surfaces that explicitly request hover input.
var ptr_chan: u64 = 0;
var ptr_reader_stack: [32 << 10]u8 align(16) = undefined;

var cursor_x: usize = 0; // centred on the scanout once its size is known
var cursor_y: usize = 0;
var cursor_shown: bool = false; // drawn once the first frame arrives
var prev_buttons: u32 = 0;
var hover_surface: u64 = 0;
var pointer_capture: u64 = 0;

const cursor_w = 11;
const cursor_h = 16;
// A classic arrow: '.' = outline (black), '#' = fill (white), ' ' =
// transparent. The hotspot is the top-left tip at (cursor_x, cursor_y).
const cursor_rows = [cursor_h][]const u8{
    ".          ",
    "..         ",
    ".#.        ",
    ".##.       ",
    ".###.      ",
    ".####.     ",
    ".#####.    ",
    ".######.   ",
    ".#######.  ",
    ".########. ",
    ".#####.....",
    ".##.##.    ",
    ".#. .##.   ",
    "..  .##.   ",
    "     .##.  ",
    "      ..   ",
};
const cursor_fill: u32 = 0x00FF_FFFF; // white
const cursor_edge: u32 = 0x0000_0000; // black

const PtrEv = struct { x: u32, y: u32, buttons: u32 };
const ptr_ring_cap = 64;
var ptr_ring: [ptr_ring_cap]PtrEv = undefined;
var ptr_head: usize = 0; // consumer (serve loop)
var ptr_tail: usize = 0; // producer (reader thread)

fn ptrRingPush(e: PtrEv) void {
    const t = @atomicLoad(usize, &ptr_tail, .monotonic);
    const nt = (t + 1) % ptr_ring_cap;
    if (nt == @atomicLoad(usize, &ptr_head, .acquire)) return; // full: drop
    ptr_ring[t] = e;
    @atomicStore(usize, &ptr_tail, nt, .release);
}
fn ptrRingPop() ?PtrEv {
    const h = @atomicLoad(usize, &ptr_head, .monotonic);
    if (h == @atomicLoad(usize, &ptr_tail, .acquire)) return null;
    const e = ptr_ring[h];
    @atomicStore(usize, &ptr_head, (h + 1) % ptr_ring_cap, .release);
    return e;
}

/// One pointer frame from inputsvc (blocks until one), or null on error.
fn readPtr() ?PtrEv {
    return switch (usys.callTyped(shared.PtrReq, shared.PtrResp, ptr_chan, .read, 0)) {
        .ok => |rep| switch (rep) {
            .moved => |m| .{ .x = @intCast(m.x), .y = @intCast(m.y), .buttons = @intCast(m.buttons) },
            else => null,
        },
        .err => null,
    };
}

fn ptrReader(_: u64) callconv(.c) void {
    while (true) {
        const e = readPtr() orelse {
            usys.sleepMs(10);
            continue;
        };
        ptrRingPush(e);
        _ = usys.notifySignal(key_bell, 1);
    }
}

fn cursorRect() Rect {
    return .{ .x = cursor_x, .y = cursor_y, .w = cursor_w, .h = cursor_h };
}

/// The bounding box of two rects.
fn unionRect(a: Rect, b: Rect) Rect {
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.w, b.x + b.w);
    const y1 = @max(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Move the cursor to (nx, ny). Nothing is drawn yet: a batch of pointer
/// frames moves it many times and `flushCursor`, once the batch is
/// handled, recomposes where it was shown and where it is now — one small
/// rectangle when they are close, two when they are not (their bounding
/// box was a band across the screen whenever the pointer jumped).
fn moveCursor(nx: usize, ny: usize) void {
    if (nx != cursor_x or ny != cursor_y) {
        pstats.ptr_moves +|= 1;
        if (flip_ptr_first_us == 0) flip_ptr_first_us = absUs(usys.cycles());
    }
    cursor_x = nx;
    cursor_y = ny;
    cursor_shown = true;
}

/// Where the cursor was last drawn on the scanout, if it was.
var cursor_on_screen: ?Rect = null;
/// Where the arrow is drawn: the pointer's place as of the last
/// `flushCursor` (or whole-screen composite), not as of the last frame
/// read. Every recompose between two flushes draws the arrow here, where
/// the screen already shows it, so the flush that moves it repairs every
/// pixel it was ever drawn at. Until 2026-12-11 a recompose inside a
/// batch (a press raises its window) drew it at the pointer's place of
/// that moment, which the flush, knowing only where it had been shown
/// and where it ended, never repaired: pieces of arrows stayed on the
/// Pi's screen, whose slow copy-out made the batches long.
var arrow_x: usize = 0;
var arrow_y: usize = 0;

fn cursorOnScanout() ?Rect {
    if (!cursor_shown) return null;
    return intersect(cursorRect(), .{ .x = 0, .y = 0, .w = fb_w, .h = fb_h });
}

fn flushCursor() void {
    if (flip_on and hw_ptr == .on) return hwPtrMove();
    const now = cursorOnScanout() orelse return;
    arrow_x = cursor_x;
    arrow_y = cursor_y;
    if (cursor_on_screen) |old| {
        if (std.meta.eql(old, now)) return;
        cursor_on_screen = now;
        // Near each other, one rectangle: a ship to the scanout costs
        // more than a few thousand pixels recomposed.
        const both = unionRect(old, now);
        if (intersect(old, now) != null or both.w * both.h <= 4096) {
            recompose(both, .cursor);
        } else {
            recompose(old, .cursor);
            recompose(now, .cursor);
        }
        return;
    }
    cursor_on_screen = now;
    recompose(now, .cursor);
}

/// One pixel into the framebuffer backing (the cursor draws these).
fn fbPx(x: usize, y: usize, word: u32) void {
    var w = word;
    fbWrite(y * fb_stride + x * fb_bpp, @ptrCast(&w), fb_bpp);
}

/// Draw the cursor arrow, clipped to `clip` and the scanout — last in
/// compositeRect, so it sits over every surface and the secure strip.
fn drawCursor(clip: Rect) void {
    if (!cursor_shown or cursor_on_screen == null) return;
    if (flip_on and hw_ptr == .on) return; // the controller's plane draws it
    for (cursor_rows, 0..) |row, ry| {
        for (row, 0..) |ch, rx| {
            if (ch == ' ') continue;
            const px = arrow_x + rx;
            const py = arrow_y + ry;
            if (px >= fb_w or py >= fb_h) continue;
            if (px < clip.x or px >= clip.x + clip.w or py < clip.y or py >= clip.y + clip.h) continue;
            fbPx(px, py, if (ch == '#') cursor_fill else cursor_edge);
        }
    }
}

/// The id (1-based) of the topmost live surface under the cursor, or 0.
fn surfaceUnderCursor() u64 {
    var best_id: u64 = 0;
    var best_z: u64 = 0;
    for (&surfaces, 0..) |*sf, i| {
        if (!shown(sf)) continue;
        if (cursor_x < sf.x or cursor_x >= sf.x + sf.w) continue;
        if (cursor_y < sf.y or cursor_y >= sf.y + sf.h) continue;
        if (sf.rounded and ui.shape.coverage(cursor_x - sf.x, cursor_y - sf.y, sf.w, sf.h, ui.shape.radius(sf.w, sf.h)) == 0) continue;
        if (best_id == 0 or layerZ(sf) > best_z) {
            best_id = i + 1;
            best_z = layerZ(sf);
        }
    }
    return best_id;
}

/// Give a surface focus on a click, honouring the same secure-attention
/// rule as createSurface: a non-trusted surface may not steal focus from
/// the login surface.
fn focusSurface(id: u64) void {
    if (id == focused) return;
    const target = findSurface(id) orelse return;
    if (target.no_focus) return; // one flag, one rule: never, by any path
    const trusted_has_focus = if (findSurface(focused)) |f| f.trusted else false;
    if (trusted_has_focus and !target.trusted) return;
    focused = id;
    // No pixel of the compositor's follows focus but the secure strip,
    // which `syncTrust` redraws when it changes (a whole-screen
    // recompose here cost every click on another window 1.3M pixels).
}

/// Bring a surface to the front (a click raises the window it lands on,
/// the way a desktop expects). Only restacks when it is not already the
/// topmost, so an idle click on the front window costs nothing.
fn raiseSurface(id: u64) void {
    const sf = findSurface(id) orelse return;
    var top: u32 = 0;
    for (&surfaces) |*o| {
        if (o.used and o.top == sf.top and o.z > top) top = o.z;
    }
    if (sf.z == top) return;
    sf.z = next_z;
    next_z += 1;
    // A window's dialog stays in front of it: raising the window (a dock
    // pill's restore, a click) must not bury the panel another process is
    // showing for it. Other windows are free to come in front of both.
    if (!sf.dialog) {
        if (dialogFor(id)) |d| {
            d.z = next_z;
            next_z += 1;
            recompose(surfaceRect(d), .raise);
        }
    }
    // A restack changes pixels only where the raised surface lies.
    if (shown(sf)) recompose(surfaceRect(sf), .raise);
    _ = usys.log(comp_log, "comp: surface raised");
}

/// The visible dialog serving surface `id`, if one is open.
fn dialogFor(id: u64) ?*Surface {
    for (&surfaces) |*o| {
        if (o.used and o.dialog and !o.hidden and o.dialog_for == id) return o;
    }
    return null;
}

/// Drain pointer frames. Legacy surfaces receive local button/drag events;
/// tracked surfaces receive scanout coordinates, hover, and gesture capture.
/// Only a press changes focus.
fn dispatchPointer(chan_h: u64) void {
    // First, flush any pointer event that had to wait for a busy client to
    // park a reader again (see the coalescing below): the client is back, so
    // hand it the latest cursor + button state it missed.
    flushPending(chan_h);
    // Drain the ring completely. An event whose target has no reader parked
    // (the client is busy — e.g. the dock blocking on a launch) is NOT left
    // to wedge the ring — that stalls every later event and, under a real
    // mouse's steady stream, fills the 64-slot ring so a subsequent click is
    // dropped (the "second app won't open" bug). Instead we coalesce it onto
    // the target surface and pop, so the ring always drains; it is delivered
    // when the client re-parks.
    while (ptrRingPop()) |e| {
        const nx = @min(@as(usize, e.x) * fb_w / 32768, fb_w - 1);
        const ny = @min(@as(usize, e.y) * fb_h / 32768, fb_h - 1);
        moveCursor(nx, ny);
        const buttons = e.buttons & 0xff;
        const changed = buttons != prev_buttons;
        const press = (buttons & ~prev_buttons) != 0; // a newly-pressed button
        prev_buttons = buttons;
        const under = surfaceUnderCursor();
        if (press) dragPress(under);
        if (buttons == 0) dragRelease();
        if (press and pointer_capture == 0) {
            if (findSurface(under)) |target| {
                if (target.pointer_tracking) pointer_capture = under;
            }
        }
        const id = if (pointer_capture != 0) pointer_capture else under;
        if (buttons == 0) pointer_capture = 0;
        if (id != hover_surface and buttons == 0 and !changed) {
            if (findSurface(hover_surface)) |old| {
                if (old.pointer_tracking) pendPush(old, .{ .ptr = .{ .lx = 0xffff, .ly = 0xffff, .buttons = 0 } });
            }
        }
        hover_surface = id;
        if (id == 0) continue;
        const sf = findSurface(id).?;
        if (!changed and buttons == 0 and shared.ptrWheel(e.buttons) == 0 and !sf.pointer_tracking) continue;
        // Raising/focusing on press is the compositor's own bookkeeping, so
        // do it now even if the client is busy — the window still comes to
        // the front and takes the keyboard.
        if (press) {
            if (!sf.no_focus) focusSurface(id);
            raiseSurface(id);
        }
        const lx: u64 = if (sf.pointer_tracking) cursor_x else cursor_x - sf.x;
        const ly: u64 = if (sf.pointer_tracking) cursor_y else cursor_y - sf.y;
        // A queued event for this surface must be delivered before this new
        // one, or order breaks — so if anything is pending, append (don't
        // deliver live out of order).
        if (sf.pend_head == sf.pend_tail) {
            if (takeReader(sf.owner)) |token| {
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = id, .kind = if (sf.pointer_tracking) 6 else 1, .arg = shared.ptrArg(lx, ly, e.buttons) } }, 0, token);
                continue;
            }
        }
        // A press the owner was too busy to take is worth a line: the
        // dock-pill flake's log had a raise and no click (2026-09-24).
        if (press) {
            var lb: [80]u8 = undefined;
            _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: press queued surface={d}", .{id}) catch "comp: press queued");
        }
        pendPush(sf, .{ .ptr = .{ .lx = lx, .ly = ly, .buttons = e.buttons } });
    }
    flushPending(chan_h);
}

/// Queue an input event for a busy surface. Consecutive moves (buttons
/// after the initial transition) overwrite the tail so move spam cannot
/// erase the press coordinates; keys never coalesce. On overflow the
/// oldest is dropped.
fn pendPush(sf: *Surface, e: PendEv) void {
    if (e == .ptr and sf.pend_head != sf.pend_tail) {
        const last = (sf.pend_tail + pend_cap - 1) % pend_cap;
        if (sf.pend[last] == .ptr) {
            const prev = if (last != sf.pend_head) sf.pend[(last + pend_cap - 1) % pend_cap] else null;
            const before: ?u32 = if (prev) |p| (if (p == .ptr) p.ptr.buttons else null) else null;
            if (shared.pointerCanCoalesce(before, sf.pend[last].ptr.buttons, e.ptr.buttons)) {
                sf.pend[last] = e; // coalesce a move onto the tail
                return;
            }
        }
    }
    sf.pend[sf.pend_tail] = e;
    sf.pend_tail = (sf.pend_tail + 1) % pend_cap;
    if (sf.pend_tail == sf.pend_head) sf.pend_head = (sf.pend_head + 1) % pend_cap; // full: drop oldest
}

/// Hand each busy surface one queued event, now that it may have
/// re-parked — one per park keeps the client's button transitions in order.
fn flushPending(chan_h: u64) void {
    for (&surfaces, 0..) |*sf, i| {
        if (!sf.used or sf.pend_head == sf.pend_tail) continue;
        const token = takeReader(sf.owner) orelse continue;
        const e = sf.pend[sf.pend_head];
        sf.pend_head = (sf.pend_head + 1) % pend_cap;
        switch (e) {
            .key => |w| _ = usys.replyTypedTo(shared.GpuResp, chan_h, keyInput(sf.owner, i + 1, w), 0, token),
            .ptr => |p| {
                // A press delivered late is worth a line (the pill-click hunt);
                // the moves and releases around it are not.
                if (p.buttons & 1 != 0) {
                    var lb: [80]u8 = undefined;
                    _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: flush press surface={d}", .{i + 1}) catch "comp: flush press");
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = i + 1, .kind = if (sf.pointer_tracking) 6 else 1, .arg = shared.ptrArg(p.lx, p.ly, p.buttons) } }, 0, token);
            },
        }
    }
}

/// Serve the surface protocol on the boot channel (which is also the
/// service channel, like the console driver): create_surface hands back
/// a pixel buffer, commit copies its damage rect into the scanout and
/// flushes. Runs until the last client end closes.
fn serveSurfaces(chan_h: u64) noreturn {
    while (true) {
        const r = usys.recvMsg(chan_h);
        committing_owner = null; // (a `continue` below may have left it set)
        expirePreview();
        gfxIdleCheck();
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err == .interrupted) {
            // The input doorbell: buffered keys and/or pointer frames are
            // ready, and/or the tick timer fired (a distinct bit). Drain
            // the latched bits, then hand each to its reader.
            const w = usys.notifyWait(key_bell);
            const bits = if (w.err == .ok) w.data[0] else 0;
            dispatchKeys(chan_h);
            dispatchPointer(chan_h);
            if (bits & late_bit != 0) flipStart();
            if (bits & shown_bit != 0) flip_rang = true;
            if (bits & tick_bit != 0) {
                pace_last_tick = usys.cycles();
                dispatchTicks(chan_h);
                keepTick();
            }
            pumpFocus(chan_h); // a click may have moved focus between windows
            syncTrust();
            flushCursor();
            presentDue();
            continue;
        }
        if (r.err == .client_dead) {
            // A client's channel died: reap its parked read AND any windows
            // it left behind (a crash without destroy_surface).
            reapClient(chan_h, r.badge);
            continue;
        }
        if (r.err != .ok) continue;
        // The caller's identity: base clients invoke the shared display
        // channel (badge 0); the login greeter invokes the badged channel
        // it earned via `attach_trusted` (badge `trusted_badge`).
        const badge = r.badge;
        // Reply by token, never token 0: with `next_input` deferred there
        // can be several calls outstanding at once, and a token-0 reply
        // goes to the *oldest* pending one — it would answer a parked
        // reader with someone else's result.
        const token = r.token;
        const req = shared.decodeMsg(shared.GpuReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 1 } }, 0, token);
            continue;
        };
        // The seat's control endpoint (one badge, held by the bar, the dock
        // and Settings alike) is call/reply only: it may never own a
        // surface or park a reader, because per-client state is keyed by
        // badge and a second holder's parked read would overwrite the
        // first's token — the shared-buffer race, by another name.
        const surface_op = switch (req) {
            .create_surface, .next_input, .next_input_tick, .register, .attach_trusted, .drop_input, .wake_reader, .rich_keys => true,
            else => false,
        };
        if (surface_op and badge == control_badge) {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 24 } }, 0, token);
            continue;
        }
        // The caller is blocked in this call until it is answered: its
        // buffers are still for as long as it is served (a title-bar drag
        // is the client's own moves; a commit, its own commit).
        committing_owner = badge;
        switch (req) {
            .output_info => {
                const now = usys.cycles();
                const remaining = if (preview_deadline > now) (preview_deadline - now) / usys.cycleHz() + 1 else 0;
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .output = .{ .wh = shared.packPair(fb_w, fb_h), .preferred = shared.packPair(preferred_mode.w, preferred_mode.h), .seconds = remaining } }, 0, token);
            },
            .set_menu => |q| {
                const sf = findSurface(q.surface);
                const profile = shared.menus.profileFromInt(q.profile);
                if (sf == null or sf.?.owner != badge or profile == null) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 22 } }, 0, token);
                    continue;
                }
                const mask = q.enabled & shared.menus.offered(profile.?);
                // A custom profile's `set_menu` is the commit of a publication
                // (titles and items carry no bump of their own, so the bar
                // never reads a half-published schema): it bumps every time.
                if (sf.?.menu_profile != profile.? or sf.?.menu_enabled != mask or profile.? == .custom) {
                    sf.?.menu_profile = profile.?;
                    sf.?.menu_enabled = mask;
                    if (menu_app == q.surface) menu_token += 1;
                }
                if (profile.? != .custom) {
                    sf.?.menu_title_len = @splat(0);
                    sf.?.menu_items = @splat(.{});
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .set_menu_title => |q| {
                const sl = shared.menus.unpackSlot(q.meta);
                const sf = findSurface(sl.id);
                if (sf == null or sf.?.owner != badge or sl.slot >= shared.menus.max_menus) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 22 } }, 0, token);
                    continue;
                }
                var tbuf: [24]u8 = undefined;
                const t = shared.wordsToStr(&tbuf, .{ q.a, q.b, 0 });
                const n = @min(t.len, shared.menus.title_bytes);
                @memcpy(sf.?.menu_titles[sl.slot][0..n], t[0..n]);
                sf.?.menu_title_len[sl.slot] = @intCast(n);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .set_menu_item => |q| {
                const m = shared.menus.unpackItemMeta(q.meta);
                const sf = findSurface(m.surface);
                if (sf == null or sf.?.owner != badge or m.index >= shared.menus.max_app_items) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 22 } }, 0, token);
                    continue;
                }
                if (m.part == shared.menus.part_truncate) {
                    for (sf.?.menu_items[m.index..]) |*rest| rest.* = .{};
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
                    continue;
                }
                // The schema must be honest: an item's key is 0 (a rule, a
                // submenu header) or the application key of its own index,
                // which is what `menu_invoke` checks a key against.
                const honest = m.menu < shared.menus.max_menus and m.sub <= shared.menus.max_menus and (m.key == 0 or m.key == shared.menus.appItemKey(m.index));
                const item = &sf.?.menu_items[m.index];
                var lbuf: [24]u8 = undefined;
                const part = shared.wordsToStr(&lbuf, .{ q.a, q.b, 0 });
                const half = shared.menus.label_bytes / 2;
                const n = @min(part.len, half);
                // A write the schema cannot take is refused, not dropped:
                // a client bug shows up where it is made.
                var ok = honest;
                if (!honest) {} else if (m.part == 0) {
                    item.* = .{ .used = true, .menu = m.menu, .key = m.key, .sub = m.sub };
                    @memcpy(item.label[0..n], part[0..n]);
                    item.label_len = @intCast(n);
                } else if (m.part == 1) {
                    ok = item.used and item.label_len == half;
                    if (ok) {
                        @memcpy(item.label[half .. half + n], part[0..n]);
                        item.label_len = @intCast(half + n);
                    }
                } else {
                    ok = item.used;
                    if (ok) {
                        const sn = @min(part.len, shared.menus.shortcut_bytes);
                        @memcpy(item.shortcut[0..sn], part[0..sn]);
                        item.shortcut_len = @intCast(sn);
                    }
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (ok) .ok else .{ .gpu_err = .{ .code = 22 } }, 0, token);
            },
            .menu_slot => |q| {
                const sl = shared.menus.unpackSlot(q.meta);
                if (badge != control_badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 25 } }, 0, token);
                    continue;
                }
                if (menuTarget(sl.id)) |sf| if (sl.slot < shared.menus.max_menus) {
                    const words = shared.strToWords(sf.menu_titles[sl.slot][0..sf.menu_title_len[sl.slot]]);
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .menu_title = .{ .a = words[0], .b = words[1] } }, 0, token);
                    continue;
                };
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 22 } }, 0, token);
            },
            .menu_item => |q| {
                const m = shared.menus.unpackItemMeta(q.meta);
                const target: u64 = q.meta & shared.menus.token_bits; // the token travels in the surface field
                if (badge != control_badge or m.part == shared.menus.part_truncate) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 25 } }, 0, token);
                    continue;
                }
                if (menuTarget(target)) |sf| if (m.index < shared.menus.max_app_items) {
                    const item = sf.menu_items[m.index];
                    const half = shared.menus.label_bytes / 2;
                    const lo = if (m.part == 0) 0 else half;
                    const hi = @min(@as(usize, item.label_len), lo + half);
                    const text: []const u8 = if (!item.used) "" else if (m.part == shared.menus.part_shortcut) item.shortcut[0..item.shortcut_len] else if (hi > lo) item.label[lo..hi] else "";
                    const words = shared.strToWords(text);
                    const meta = shared.menus.packItemMeta(.{ .surface = @intFromBool(item.used), .index = m.index, .part = m.part, .menu = item.menu, .key = item.key, .sub = item.sub });
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .menu_item = .{ .meta = meta, .a = words[0], .b = words[1] } }, 0, token);
                    continue;
                };
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 22 } }, 0, token);
            },
            .set_strut => |q| {
                const sf = findSurface(q.surface);
                const ok = badge == control_badge and sf != null and !sf.?.trusted and sf.?.title_len == 0 and q.edge <= shared.strut_bottom and q.size <= fb_h;
                if (ok) {
                    const strut = if (q.edge == shared.strut_top) &strut_top else &strut_bottom;
                    strut.* = .{ .surface = if (q.size == 0) 0 else q.surface, .size = @intCast(q.size) };
                    // Chrome never keeps the keyboard: a dock that came up
                    // with the focus (a restart) hands it back to the window
                    // (the drill typed into a terminal that had lost it).
                    if (q.size != 0 and focused == q.surface) focusTopmost();
                    var l: [48]u8 = undefined;
                    _ = usys.log(comp_log, std.fmt.bufPrint(&l, "comp: strut top={d} bottom={d}", .{ strut_top.size, strut_bottom.size }) catch "comp: strut");
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (ok) .ok else .{ .gpu_err = .{ .code = 23 } }, 0, token);
            },
            .output_monitor => {
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .monitor = .{ .a = monitor_id[0], .b = monitor_id[1], .c = monitor_id[2] } }, 0, token);
            },
            .set_ground => |q| {
                // The desktop's ground follows the session's theme: the top
                // bar declares it (per-session chrome authority, like a strut).
                const ok = badge == control_badge and q.word <= 0xffffff;
                if (ok and bg_word != @as(u32, @intCast(q.word))) {
                    bg_word = @intCast(q.word);
                    _ = composite(.ground);
                    var l: [40]u8 = undefined;
                    _ = usys.log(comp_log, std.fmt.bufPrint(&l, "comp: ground {x:0>6}", .{bg_word}) catch "comp: ground");
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (ok) .ok else .{ .gpu_err = .{ .code = 23 } }, 0, token);
            },
            .work_area => {
                const wa = workArea();
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .work = .{ .xy = shared.packPair(wa.x, wa.y), .wh = shared.packPair(wa.w, wa.h) } }, 0, token);
            },
            .menu_bar => |q| {
                const sf = findSurface(q.surface);
                const ok = badge == control_badge and sf != null and !sf.?.trusted and sf.?.title_len == 0;
                if (ok) {
                    menu_bar = q.surface;
                    menu_bar_incarnation = sf.?.incarnation;
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (ok) .ok else .{ .gpu_err = .{ .code = 22 } }, 0, token);
            },
            .top_layer => |q| {
                // The seat's chrome only: a titleless surface that is no
                // dialog and not the login surface. An ordinary client is
                // refused, and said so: a banner-like surface it could keep
                // above everything would be a way to imitate the system.
                const sf = findSurface(q.surface);
                const code: u64 = if (badge != control_badge) 25 else if (sf == null) 14 else if (sf.?.trusted or sf.?.dialog or sf.?.title_len != 0) 22 else 0;
                var l: [64]u8 = undefined;
                if (code != 0) {
                    _ = usys.log(comp_log, std.fmt.bufPrint(&l, "comp: top layer refused surface={d} code={d}", .{ q.surface, code }) catch "comp: top layer refused");
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = code } }, 0, token);
                    continue;
                }
                sf.?.top = true;
                sf.?.no_focus = true;
                if (focused == q.surface) focusTopmost();
                if (shown(sf.?)) recompose(surfaceRect(sf.?), .top);
                _ = usys.log(comp_log, std.fmt.bufPrint(&l, "comp: top layer surface={d}", .{q.surface}) catch "comp: top layer");
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .menu_info => {
                if (badge != control_badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 25 } }, 0, token);
                    continue;
                }
                const sf = menuTarget(menu_token);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (sf) |app| .{ .menu = .{ .token = menu_token, .profile = @intFromEnum(app.menu_profile), .enabled = app.menu_enabled } } else .{ .menu = .{ .token = 0, .profile = 0, .enabled = 0 } }, 0, token);
            },
            .menu_title => |q| {
                if (badge != control_badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 25 } }, 0, token);
                    continue;
                }
                if (menuTarget(q.token)) |sf| {
                    const words = shared.strToWords(sf.title[0..sf.title_len]);
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .menu_title = .{ .a = words[0], .b = words[1] } }, 0, token);
                } else _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 22 } }, 0, token);
            },
            .menu_invoke, .menu_restore => {
                const target_token = switch (req) {
                    .menu_invoke => |q| q.token,
                    .menu_restore => |q| q.token,
                    else => unreachable,
                };
                const sf = if (badge == control_badge) menuTarget(target_token) else null;
                var ok = sf != null;
                if (sf) |app| {
                    if (req == .menu_invoke) {
                        const key = req.menu_invoke.key;
                        ok = key <= 255 and app.menu_key == 0 and shared.menus.allows(app.menu_profile, app.menu_enabled, @intCast(key));
                        // An application key routes only to an item the app
                        // published under that index: the mask says "enabled",
                        // the schema says "exists".
                        if (ok) if (shared.menus.appItemIndex(@intCast(key))) |idx| {
                            ok = app.menu_items[idx].used and app.menu_items[idx].key == @as(u8, @intCast(key));
                        };
                        if (ok) app.menu_key = @intCast(key);
                    }
                    if (ok) {
                        raiseSurface(menu_app);
                        focusSurface(menu_app);
                    }
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (ok) .ok else .{ .gpu_err = .{ .code = 22 } }, 0, token);
            },
            .output_mode => |q| {
                const mode: ?shared.display.Mode = if (plain) (if (q.index == 0) preferred_mode else null) else if (q.index < shared.display.modes.len) shared.display.modes[@intCast(q.index)] else if (q.index == shared.display.modes.len and preferredIsExtra()) preferred_mode else null;
                if (mode) |m| {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .mode = .{ .wh = shared.packPair(m.w, m.h) } }, 0, token);
                } else {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 20 } }, 0, token);
                }
            },
            .preview_mode, .confirm_mode, .revert_mode => {
                const secure = if (findSurface(focused)) |sf| sf.trusted else false;
                var ok = badge == control_badge and !secure and key_bell != 0;
                if (ok) switch (req) {
                    .preview_mode => |q| {
                        const w = shared.unpackHi(q.wh);
                        const h = shared.unpackLo(q.wh);
                        ok = preview_deadline == 0 and shared.display.offered(w, h, preferred_mode);
                        if (ok) {
                            previous_mode = .{ .w = fb_w, .h = fb_h };
                            ok = switchMode(w, h);
                            if (ok) preview_deadline = usys.cycles() + 15 * usys.cycleHz();
                        }
                    },
                    .confirm_mode => {
                        ok = preview_deadline != 0;
                        if (ok) preview_deadline = 0;
                    },
                    .revert_mode => {
                        if (preview_deadline != 0) ok = switchMode(previous_mode.w, previous_mode.h);
                        if (ok) preview_deadline = 0;
                    },
                    else => unreachable,
                };
                refreshTicks();
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (ok) .ok else .{ .gpu_err = .{ .code = 21 } }, 0, token);
            },
            .create_surface => |q| {
                const x = shared.unpackHi(q.xy);
                const y = shared.unpackLo(q.xy);
                // A zero size means the whole scanout at (0,0) — the
                // single-window case, so a client needn't know its size.
                const full = shared.unpackHi(q.wh) == 0 or shared.unpackLo(q.wh) == 0;
                const w: u32 = if (full) fb_w else shared.unpackHi(q.wh);
                const h: u32 = if (full) fb_h else shared.unpackLo(q.wh);
                const px_x: u32 = if (full) 0 else x;
                const px_y: u32 = if (full) 0 else y;
                if (@as(u64, px_x) + w > fb_w or @as(u64, px_y) + h > fb_h) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 6 } }, 0, token);
                    continue;
                }
                const cascade = q.flags & shared.gpu_place_cascade != 0 and !full;
                const prior_focus = focused; // a dialog serves the window focused as it opens
                if (createSurface(badge, px_x, px_y, w, h, cascade, q.flags & (shared.gpu_no_activate | shared.gpu_no_focus) == 0)) |cs| {
                    findSurface(cs.id).?.pointer_tracking = q.flags & shared.gpu_pointer_tracking != 0;
                    findSurface(cs.id).?.no_focus = q.flags & shared.gpu_no_focus != 0;
                    findSurface(cs.id).?.rounded = q.flags & shared.gpu_rounded != 0;
                    if (q.flags & shared.gpu_dialog != 0) {
                        findSurface(cs.id).?.dialog = true;
                        findSurface(cs.id).?.dialog_for = prior_focus;
                    }
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .created = .{ .surface = cs.id, .wh = shared.packPair(w, h), .xy = shared.packPair(cs.x, cs.y) } }, cs.shm, token);
                } else {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 2 } }, 0, token);
                }
            },
            .commit => |q| {
                const sf = findSurface(q.surface) orelse {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 3 } }, 0, token);
                    continue;
                };
                // Only the owner touches its surface — a client cannot
                // commit (or destroy) another's, the login surface least of all.
                if (sf.owner != badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 8 } }, 0, token);
                    continue;
                }
                // Recompose and ship only the damage rect (q.xy/q.wh, in
                // surface-local pixels; a zero size means the whole
                // surface). The very first commit lays the ground across
                // the whole scanout; later ones stay bounded to their
                // damage, which is the point.
                // The first commit shows the surface: all of it.
                const first = !sf.committed;
                sf.committed = true;
                const dmg = if (first) surfaceRect(sf) else damageRect(sf, q.xy, q.wh);
                const sr = surfaceRect(sf);
                if (dmg.w * dmg.h == sr.w * sr.h) gfx.commits_whole += 1 else gfx.commits_rect += 1;
                gfx.commit_px += dmg.w * dmg.h;
                const ok = if (laid_ground) compositeRect(dmg, .commit) else composite(.create);
                // Still, blocked in this call: what was read of it mid-draw
                // is put right now, before it draws again (what this
                // commit just composed is paid already).
                for (&sf.owed) |*o| if (o.*) |x| if (contains(dmg, x)) {
                    o.* = null;
                };
                payOwed(badge);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, if (ok) .ok else .{ .gpu_err = .{ .code = 5 } }, 0, token);
            },
            .destroy_surface => |q| {
                if (findSurface(q.surface)) |sf| {
                    if (sf.owner != badge) {
                        _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 8 } }, 0, token);
                        continue;
                    }
                    const was: ?Rect = if (shown(sf)) surfaceRect(sf) else null;
                    destroySurface(sf);
                    if (focused == q.surface) focusTopmost();
                    if (was) |gone| recompose(gone, .destroy); // its space returns to what is under it
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .take_place => |q| {
                const sf = findSurface(q.surface);
                const old = findSurface(q.old);
                if (sf == null or old == null or sf.?.owner != badge or old.?.owner != badge or q.surface == q.old) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 8 } }, 0, token);
                    continue;
                }
                // Its height in the stack: the old one's, and the old one
                // goes to the bottom for the moment it has left. Nothing
                // is recomposed: the new surface has shown nothing yet.
                sf.?.z = old.?.z;
                old.?.z = 0;
                if (focused == q.old) focused = q.surface;
                if (old.?.dialog) {
                    sf.?.dialog = true;
                    sf.?.dialog_for = old.?.dialog_for;
                }
                for (&surfaces) |*o| if (o.used and o.dialog and o.dialog_for == q.old) {
                    o.dialog_for = q.surface;
                };
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .drop_input => {
                // What reached the compositor first goes to the queues it
                // would have gone to (the caller holds no reader while it
                // asks this, so its share is queued, not delivered), and
                // then the caller's queues are emptied. A press dropped
                // leaves no drag half begun here: `pressed`/the drag state
                // is the client's, and it never saw the press.
                dispatchKeys(chan_h);
                dispatchPointer(chan_h);
                var nkeys: u64 = 0;
                var nptr: u64 = 0;
                for (&surfaces) |*sf| {
                    if (!sf.used or sf.owner != badge) continue;
                    while (sf.pend_head != sf.pend_tail) : (sf.pend_head = (sf.pend_head + 1) % pend_cap) {
                        switch (sf.pend[sf.pend_head]) {
                            // Keys typed: a release, a modifier alone
                            // are not counted (the count is what the
                            // person typed, as before keys had phases).
                            .key => |w| {
                                const e = shared.keyboard.Event.unpack(w);
                                if (e.phase != .release and (e.legacy() != 0 or e.text() != null)) nkeys += 1;
                            },
                            .ptr => nptr += 1,
                        }
                    }
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .dropped = .{ .keys = nkeys, .pointer = nptr } }, 0, token);
            },
            .keyboard_seat => {
                const st: u64 = if (keys_chan == 0) 0 else if (@atomicLoad(bool, &keys_lost, .acquire)) 2 else 1;
                var tag: [8]u8 = @splat(0);
                @memcpy(tag[0..layout_tag_len], layout_tag[0..layout_tag_len]);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .seat_keyboard = .{ .state = st, .attached = @atomicLoad(u64, &keys_attached, .acquire), .tag = std.mem.readInt(u64, &tag, .little) } }, 0, token);
            },
            .rich_keys => |q| {
                // From now on this client's keys come as words (`kind` 8):
                // every press, repeat and release, modifiers too. Its
                // badge's, for as long as its channel lives.
                setRich(badge, q.on != 0);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .wake_reader => {
                // The caller's other thread has drawn something (a page's
                // frame): its parked reader gets a tick now, or the
                // read it is about to make is answered at once — the
                // owed wake `appearance_changed` uses, for one badge.
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
                for (&readers) |*rd| if (rd.used and rd.badge == badge) {
                    if (rd.token == 0) {
                        rd.wake_owed = true;
                        break;
                    }
                    const t = rd.token;
                    rd.token = 0;
                    rd.tick_due = false;
                    rd.wake_owed = false;
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = focused, .kind = 2, .arg = 0 } }, 0, t);
                    break;
                };
            },
            .move_surface => |q| {
                const sf = findSurface(q.surface) orelse {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 9 } }, 0, token);
                    continue;
                };
                if (sf.owner != badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 8 } }, 0, token);
                    continue;
                }
                // Clamp so the window stays on the scanout; repaint the
                // union of where it was and where it lands (the vacated
                // area returns to the ground, the new area gets the window).
                const nx: u32 = @intCast(@min(shared.unpackHi(q.xy), if (fb_w > sf.w) fb_w - sf.w else 0));
                const ny: u32 = @intCast(@min(shared.unpackLo(q.xy), if (fb_h > sf.h) fb_h - sf.h else 0));
                const old: Rect = .{ .x = sf.x, .y = sf.y, .w = sf.w, .h = sf.h };
                sf.x = nx;
                sf.y = ny;
                const nu: Rect = .{ .x = nx, .y = ny, .w = sf.w, .h = sf.h };
                pstats.moves +|= 1;
                dragMoved(q.surface);
                const bx0 = @min(old.x, nu.x);
                const by0 = @min(old.y, nu.y);
                const bx1 = @max(old.x + old.w, nu.x + nu.w);
                const by1 = @max(old.y + old.h, nu.y + nu.h);
                _ = compositeRect(.{ .x = bx0, .y = by0, .w = bx1 - bx0, .h = by1 - by0 }, .move);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .set_title => |q| {
                const sf = findSurface(q.surface) orelse {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 9 } }, 0, token);
                    continue;
                };
                if (sf.owner != badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 8 } }, 0, token);
                    continue;
                }
                var tbuf: [24]u8 = undefined;
                const t = shared.wordsToStr(&tbuf, .{ q.a, q.b, 0 });
                const n = @min(t.len, sf.title.len);
                if (menu_app == q.surface and !std.mem.eql(u8, sf.title[0..sf.title_len], t[0..n])) menu_token += 1;
                @memcpy(sf.title[0..n], t[0..n]);
                sf.title_len = @intCast(n);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .set_visible => |q| {
                const sf = findSurface(q.surface) orelse {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 9 } }, 0, token);
                    continue;
                };
                if (sf.owner != badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 8 } }, 0, token);
                    continue;
                }
                const show = q.visible != 0;
                if (sf.hidden != !show) {
                    sf.hidden = !show;
                    if (show) {
                        raiseSurface(q.surface);
                        focusSurface(q.surface);
                    } else if (focused == q.surface) focusTopmost();
                    recompose(surfaceRect(sf), .show); // its area returns to what is under it, or reappears
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .restore_titled => |q| {
                // The dock's pill for a running app was clicked: bring the
                // window titled `a`/`b` forward (unhiding it if it was
                // minimized) and wake its owner to repaint. Any client may
                // ask — it only shows and focuses an existing surface, never
                // creates or hides one, so it cannot be used to spy.
                const hit = surfaceByTitle(q.a, q.b);
                if (hit == 0) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 14 } }, 0, token);
                    continue;
                }
                showWindow(chan_h, hit);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .toggle_titled => |q| {
                // A pill click on a running window: bring a hidden one
                // back, hide the one in front, raise one that is behind.
                // The desktop's control badge only — unlike a restore,
                // this can hide a window, which no client may do to another.
                const hit = surfaceByTitle(q.a, q.b);
                if (badge == control_badge and hit == 0) {
                    // Said, since the dock then launches instead, and a
                    // launch of what is running raises nothing: a window
                    // that never named itself was this (the Terminal's).
                    var nb: [24]u8 = undefined;
                    var lb: [80]u8 = undefined;
                    _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: toggle {s}: no window has that title", .{shared.wordsToStr(&nb, .{ q.a, q.b, 0 })}) catch "comp: toggle: no such window");
                }
                if (badge != control_badge or hit == 0) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = if (hit == 0) 14 else 25 } }, 0, token);
                    continue;
                }
                const sf = findSurface(hit).?;
                const front = topmostWindow();
                const hide = !sf.hidden and front == hit;
                // Which branch, and why: the window in front by z (not by
                // focus) decides between hiding and raising.
                var lb: [112]u8 = undefined;
                const front_title = if (findSurface(front)) |f| f.title[0..f.title_len] else "";
                _ = usys.log(comp_log, std.fmt.bufPrint(&lb, "comp: toggle {s}: {s} (in front: {s}, focused: {s})", .{
                    sf.title[0..sf.title_len],
                    if (hide) "hide" else if (sf.hidden) "show" else "raise",
                    if (front_title.len > 0) front_title else "an untitled surface",
                    if (focused == hit) "it" else "another",
                }) catch "comp: toggle");
                if (hide) {
                    sf.hidden = true;
                    // Its dialog goes with it: a panel left floating for a
                    // window that is not there would be a puzzle.
                    if (dialogFor(hit)) |d| {
                        d.hidden = true;
                        recompose(surfaceRect(d), .show);
                    }
                    focusTopmost();
                    recompose(surfaceRect(sf), .show);
                    wakeReader(chan_h, sf.owner, hit, 5);
                } else showWindow(chan_h, hit);
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .appearance_changed => {
                // Every parked reader gets a tick now: their loops re-read
                // font metrics on any wake, so the bar and the dock declare
                // their new heights within the round trip instead of on
                // their own next tick (the dock's is a second away).
                if (badge != control_badge) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 25 } }, 0, token);
                    continue;
                }
                // A reader not parked (rendering, between two reads) is
                // owed the wake and paid as it parks: until 2026-12-13
                // it was skipped, and a dock caught mid-frame by a text
                // scale change re-declared its strut only on its own
                // tick a second later — after Settings, reopened
                // meanwhile, had been placed in the old work area.
                for (&readers) |*rd| {
                    if (!rd.used) continue;
                    if (rd.token == 0) {
                        rd.wake_owed = true;
                        continue;
                    }
                    const t = rd.token;
                    rd.token = 0;
                    rd.tick_due = false;
                    rd.wake_owed = false;
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .input = .{ .surface = focused, .kind = 2, .arg = 0 } }, 0, t);
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
            },
            .close_titled => |q| {
                // A graceful quit: the window titled a/b gets the close_window
                // key its owner already handles (the red dot, Cmd-W), queued
                // in the menu-key slot pumpFocus delivers from. The desktop's
                // control badge only — asking a window to close is the task
                // manager's to do, not any client's — and never a trusted
                // surface, whose keys are the seat's alone.
                const hit = surfaceByTitle(q.a, q.b);
                const sf = findSurface(hit);
                const code: u64 = if (badge != control_badge) 25 else if (sf == null) 14 else if (sf.?.trusted) 25 else if (sf.?.menu_key != 0) 22 else 0;
                if (code == 0) {
                    sf.?.menu_key = shared.keyboard.close_window;
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .ok, 0, token);
                } else {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = code } }, 0, token);
                }
            },
            .next_input => {
                if (keys_chan == 0 and ptr_chan == 0) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 7 } }, 0, token);
                    continue;
                }
                // Park this read (deferred reply) and try to satisfy it
                // from the buffer — no reply now; it comes when a key for
                // the caller's focused surface arrives. The serve loop
                // stays free to handle every other client meanwhile.
                parkReader(badge, token, 0);
                payOwed(badge);
                payWake(chan_h, badge);
                // Keys first (the policy here), then the pointer ring —
                // which flushes what was queued for a busy surface before
                // and after it.
                dispatchKeys(chan_h);
                dispatchPointer(chan_h);
            },
            .next_input_tick => |q| {
                if (keys_chan == 0 and ptr_chan == 0) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 7 } }, 0, token);
                    continue;
                }
                // Like `next_input`, but this reader also wants a periodic
                // tick (arms the timer via `parkReader`). Real input still
                // follows an already-due tick, so input cannot starve refresh.
                const ticks = if (q.ms == 0) 0 else usys.msToTicks(q.ms);
                parkReader(badge, token, ticks);
                payOwed(badge);
                payWake(chan_h, badge);
                // Alternate an overdue refresh with queued input, so neither
                // continuous motion nor a slow-rendering client starves the other.
                dispatchDueTicks(chan_h, true);
                dispatchKeys(chan_h);
                dispatchPointer(chan_h);
                pumpFocus(chan_h);
                dispatchDueTicks(chan_h, false);
            },
            .register => {
                // Hand back a channel badged with a fresh client id, so
                // this window's surfaces and input reader are told apart
                // from every other client's. Badges 2.. (0 = unbadged, 1 =
                // the trusted login).
                if (next_client_badge == std.math.maxInt(u64)) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 12 } }, 0, token);
                    continue;
                }
                const minted = usys.chanMint(chan_h, next_client_badge);
                if (minted.err != .ok) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 13 } }, 0, token);
                    continue;
                }
                next_client_badge += 1;
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .registered, minted.data[1], token);
                _ = usys.capDrop(minted.data[1]);
            },
            .attach_trusted => |q| {
                // Prove the boot-provisioned token, earn a badged channel
                // whose surfaces are the login surface. A wrong or absent
                // token — or no trusted path at all — is refused.
                if (trust_token == 0 or q.token != trust_token) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 10 } }, 0, token);
                    continue;
                }
                const minted = usys.chanMint(chan_h, trusted_badge);
                if (minted.err != .ok) {
                    _ = usys.replyTypedTo(shared.GpuResp, chan_h, .{ .gpu_err = .{ .code = 11 } }, 0, token);
                    continue;
                }
                _ = usys.replyTypedTo(shared.GpuResp, chan_h, .trusted, minted.data[1], token);
                _ = usys.capDrop(minted.data[1]);
            },
        }
        // Answered: the caller runs again.
        committing_owner = null;
        // Flush any focus change this request caused (a create takes focus,
        // a destroy/minimize hands it on, a restore claims it) to a window
        // waiting to hear it — and to a client that just re-parked.
        pumpFocus(chan_h);
        syncTrust();
        flushCursor();
        presentDue();
    }
}

// ------------------------------------------------------------- driver

fn gpudrv(log_h: u64, chan_h: u64) noreturn {
    comp_log = log_h;
    const n = usys.notifyCreate();
    if (n.err != .ok) usys.exit(170);
    irq_notif = n.data[0];

    if (!plain) {
        dev = virtio.Dev.open(dev_h, .gpu) orelse {
            _ = usys.warn(log_h, "gpusvc: the device handed to us is not a virtio-gpu");
            usys.exit(172);
        };
        if (usys.irqBind(dev_h, irq_notif, 0) != .ok) usys.exit(173);
    }
    // NB: do NOT notifyBind the device IRQ to this thread's recv. gpusvc
    // waits on the IRQ directly (notifyWait in submitCmd); it never serves
    // the device from recv. Binding it would let a virtio-gpu interrupt
    // that arrives while we are blocked in recv (between surface requests)
    // wake recv with `interrupted` — and since the serve loop just retries,
    // a still-latched bit spins it forever (a livelock that starves the
    // core). irqBind alone routes the IRQ to the notification for notifyWait.

    // DMA: page 0 = control virtqueue; page 1 = command buffer (0..2048)
    // and response buffer (2048..4096).
    const dma = usys.dmaAlloc(2);
    if (dma.err != .ok) usys.exit(174);
    vq_va = dma.data[0];
    vq_dev = dma.data[1];
    cmd_va = dma.data[0] + 4096;
    cmd_dev = dma.data[1] + 4096;
    resp_va = cmd_va + 2048;
    resp_dev = cmd_dev + 2048;

    // The framebuffer backing, in dma_alloc-sized chunks.
    var remaining: u64 = fb_pages;
    var start: u64 = 0;
    for (0..n_chunks) |i| {
        const pages = @min(remaining, chunk_pages);
        const d = usys.dmaAlloc(pages);
        if (d.err != .ok) usys.exit(174);
        fb_va[i] = d.data[0];
        fb_dev[i] = d.data[1];
        fb_chunk_pages[i] = pages;
        fb_chunk_start[i] = start;
        start += @as(u64, pages) * 4096;
        remaining -= pages;
    }

    if (plain) {
        plainStart(log_h);
        cursor_x = fb_w / 2;
        cursor_y = fb_h / 2;
        fillFb();
        const t0 = usys.cycles();
        copyOut(.{ .x = 0, .y = 0, .w = fb_w, .h = fb_h });
        const us = cyclesToUs(usys.cycles() - t0);
        var l: [128]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&l, "gpu: perf whole copy to the firmware's screen ({d}x{d}): {d} us, {d} MB/s", .{ fb_w, fb_h, us, @as(u64, fb_w) * fb_h * plain_bytes / @max(us, 1) }) catch "gpu: perf copy");
    } else virtioStart(log_h);
    backingSelfTest(log_h);

    if (!readbackOk()) {
        _ = usys.warn(log_h, "gpusvc: framebuffer readback mismatch");
        usys.exit(186);
    }
    _ = usys.log(log_h, "gpu: scanout up");
    afterScanout(chan_h);
}

fn virtioStart(log_h: u64) void {
    const features = dev.negotiate(f_edid, 0) orelse usys.exit(176);
    if (!dev.queueSetup(q_ctl, q_num, vq_dev, vq_dev + 512, vq_dev + 1024)) usys.exit(177);
    dev.driverOk();

    if (submitCmd(cmdDisplayInfo(), 1024) != resp_ok_display_info) {
        _ = usys.warn(log_h, "gpusvc: GET_DISPLAY_INFO refused");
        usys.exit(180);
    }
    const host_w = @as(*volatile u32, @ptrFromInt(resp_va + 32)).*;
    const host_h = @as(*volatile u32, @ptrFromInt(resp_va + 36)).*;
    preferred_mode = .{ .w = host_w, .h = host_h };
    // The monitor: its EDID names it (maker, product, serial) and carries
    // its native mode, the highest a fixed-pixel panel shows — the boot
    // mode, and the key a resolution preference is kept under. QEMU's
    // virtio-gpu synthesizes an EDID for the host window, so the virtual
    // seat and real hardware take one path; without one, the seat is
    // known by its size.
    if (features.lo & f_edid != 0 and submitCmd(cmdGetEdid(), 24 + 8 + 1024) == resp_ok_edid) {
        const size = @as(*volatile u32, @ptrFromInt(resp_va + 24)).*;
        const raw: [*]const u8 = @ptrFromInt(resp_va + 32);
        var copy: [1024]u8 = undefined;
        const edid_len = @min(size, copy.len);
        for (0..edid_len) |i| copy[i] = raw[i];
        if (edid.parse(copy[0..edid_len])) |info| {
            monitor_id = shared.strToWords(info.idSlice());
            if (info.preferred) |native| preferred_mode = .{ .w = native.w, .h = native.h };
            var l: [96]u8 = undefined;
            _ = usys.log(log_h, std.fmt.bufPrint(&l, "gpu: monitor {s} \"{s}\" native {d}x{d}", .{ info.idSlice(), info.nameSlice(), preferred_mode.w, preferred_mode.h }) catch "gpu: monitor");
        }
    }
    if (monitor_id[0] == 0) {
        var idbuf: [24]u8 = undefined;
        monitor_id = shared.strToWords(std.fmt.bufPrint(&idbuf, "seat-{d}x{d}", .{ host_w, host_h }) catch "seat");
        var l: [64]u8 = undefined;
        _ = usys.log(log_h, std.fmt.bufPrint(&l, "gpu: monitor seat-{d}x{d} (no EDID)", .{ host_w, host_h }) catch "gpu: monitor");
    }
    if (shared.display.valid(preferred_mode.w, preferred_mode.h)) {
        fb_w = preferred_mode.w;
        fb_h = preferred_mode.h;
        fb_stride = @as(usize, fb_w) * 4;
    } else if (shared.display.valid(host_w, host_h)) {
        fb_w = host_w;
        fb_h = host_h;
        fb_stride = @as(usize, host_w) * 4;
    }
    cursor_x = fb_w / 2;
    cursor_y = fb_h / 2;
    if (submitCmd(cmdCreate2d(), 64) != resp_ok_nodata) usys.exit(181);
    if (submitCmd(cmdAttachBacking(), 64) != resp_ok_nodata) usys.exit(182);
    fillFb();
    if (submitCmd(cmdSetScanout(), 64) != resp_ok_nodata) usys.exit(183);
    if (submitCmd(cmdTransfer(0, 0, fb_w, fb_h), 64) != resp_ok_nodata) usys.exit(184);
    if (submitCmd(cmdFlush(0, 0, fb_w, fb_h), 64) != resp_ok_nodata) usys.exit(185);
}

fn afterScanout(chan_h: u64) noreturn {

    // If the seat gave us a keyboard and/or a pointer, take them — input
    // routes to the surface with focus / under the cursor (the compositor
    // owns both). A reader thread per device does the blocking reads and
    // rings one shared doorbell bound to our recv, so the serve loop never
    // blocks on input and many clients can read at once.
    if (keys_chan != 0 or ptr_chan != 0 or late_chan != 0) {
        const kb = usys.notifyCreate();
        if (kb.err != .ok) usys.exit(187);
        key_bell = kb.data[0];
        if (usys.notifyBind(key_bell) != .ok) usys.exit(189);
        if (keys_chan != 0) {
            setupKeyboard();
            refreshKeyState();
            if (usys.threadCreate(keyReader, 0, &key_reader_stack) != .ok) usys.exit(188);
        }
        if (ptr_chan != 0) {
            if (usys.threadCreate(ptrReader, 0, &ptr_reader_stack) != .ok) usys.exit(190);
        }
        // The late gives (the display driver's channel): their reader.
        if (late_chan != 0) {
            if (usys.threadCreate(lateReader, 0, &late_reader_stack) != .ok) usys.exit(191);
        }
    }

    // The font worker, when the font service was given: the keep
    // question asks it, with a bound, for the system's look.
    fontStart();

    // Now serve the surface protocol: clients create a surface, commit
    // damage rects (we composite), and read input for the focused surface.
    serveSurfaces(chan_h);
}

var preferred_mode: shared.display.Mode = .{ .w = 1280, .h = 1024 };
var monitor_id: [3]u64 = .{ 0, 0, 0 };
var previous_mode: shared.display.Mode = .{ .w = 1280, .h = 1024 };
var preview_deadline: u64 = 0;
fn unrefResource(id: u32) void {
    hdr(0x0102);
    wr32(24, id);
    wr32(28, 0);
    _ = submitCmd(32, 64);
}
/// Allocate the host resource before releasing the old one. Guest backing is
/// bounded and reused; a refused mode leaves the old scanout usable.
fn switchMode(w: u32, h: u32) bool {
    if (w == fb_w and h == fb_h) return true;
    // The firmware's screen has the one mode.
    if (plain) return false;
    const old_w = fb_w;
    const old_h = fb_h;
    const old_id = res_id;
    fb_w = w;
    fb_h = h;
    fb_stride = @as(usize, w) * 4;
    res_id = if (old_id == 1) 2 else 1;
    const created = submitCmd(cmdCreate2d(), 64) == resp_ok_nodata;
    if (!created or submitCmd(cmdAttachBacking(), 64) != resp_ok_nodata or submitCmd(cmdSetScanout(), 64) != resp_ok_nodata) {
        if (created) unrefResource(res_id);
        res_id = old_id;
        fb_w = old_w;
        fb_h = old_h;
        fb_stride = @as(usize, old_w) * 4;
        return false;
    }
    unrefResource(old_id);
    for (&surfaces) |*sf| if (sf.used) {
        sf.x = @min(sf.x, fb_w -| sf.w);
        sf.y = @min(sf.y, fb_h -| sf.h);
        sf.output_dirty = true;
        sf.pend_head = 0;
        sf.pend_tail = 0;
    };
    // The queues just emptied held any pending leave; a drag or a hover
    // that began on the old layout ends with it, and the next pointer
    // event finds the surface under the cursor afresh.
    pointer_capture = 0;
    hover_surface = 0;
    cursor_x = @min(cursor_x, fb_w - 1);
    cursor_y = @min(cursor_y, fb_h - 1);
    _ = composite(.mode);
    var message: [80]u8 = undefined;
    _ = usys.log(comp_log, std.fmt.bufPrint(&message, "gpu: output {d}x{d}", .{ w, h }) catch "gpu: output changed");
    return true;
}

fn expirePreview() void {
    if (preview_deadline != 0 and usys.cycles() >= preview_deadline) {
        if (switchMode(previous_mode.w, previous_mode.h)) preview_deadline = 0;
        refreshTicks();
    }
}

fn preferredIsExtra() bool {
    if (!shared.display.valid(preferred_mode.w, preferred_mode.h)) return false;
    for (shared.display.modes) |m| if (m.w == preferred_mode.w and m.h == preferred_mode.h) return false;
    return true;
}
