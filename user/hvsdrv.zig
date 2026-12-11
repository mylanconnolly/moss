//! The Raspberry Pi 5's display controller (the HVS), driven: display
//! stage 2 (DESIGN, "The Pi's display controller, stage 2"). The one
//! program that writes the HVS. It adopts the pipeline the firmware
//! left running (one plane showing the firmware's frame buffer on the
//! channel to the monitor), hands the compositor two buffers of its own
//! and shows whichever the compositor asks for by one register write
//! per frame (`lptrs`), so the compositor draws the next picture while
//! the last is shown and nothing tears. It sets no mode, touches no
//! clock, pixel valve or HDMI block, and tells the firmware nothing.
//!
//! Tried for one boot at a time (init's `trial: hvs`: only a boot whose
//! arguments say `try=hvs` and `once` starts it, after the update
//! service has put the standing arguments back on the disk), so a
//! black screen is ended by a power cycle into the firmware's picture.
//! Before its first write it leaves a marker (`trying.msh` in its view
//! of state/display) that only the person's "keep" removes; a marker
//! found at start means the last try did not finish, and then it
//! touches nothing and says so (the log, and a notice for the
//! administrators). Every write is said in the log first, the ones that
//! matter as warnings the log keeper writes to disk at once, with time
//! for it to do so (`mark`), so one photograph of Logs after a failure
//! says where it stopped.
//!
//! The compositor (gpusvc) is its one client, over `FlipReq`; the
//! compositor's unit gets this one's channel as a late give (init,
//! `late: true`), because this driver's marker lives on the system
//! volume, whose passphrase the screen itself asks for.
//!
//! Its arg bit 0: no hardware, but `lib/hvs.zig`'s software model of
//! the board's controller, reshaped to the compositor's screen (the
//! QEMU drill's flip target: the whole driver, against the model). Bit
//! 1: hold at 5-6-5 (the 32-bit step off: the `hvs565` trial). Bit 2
//! (the model only): the board's readback of 2026-12-11 as the model
//! plays it (free memory holding 20000000, the 21st word of a burst
//! lost), so the repair is drilled. Bits 8 and up (the model only): the
//! frame counter stops after that many flips, to drill the watch's
//! revert.
//!
//! A try that ends before anything shown changed (no `lptrs` write,
//! and no list memory outside its own slots touched) removes its
//! marker, and says so: nothing it did needs a power cycle to undo, so
//! the next `try=hvs` boot may try again. Every other end keeps it.
//!
//! DMA: the HVS reads its planes by physical address and `iommu@5200`,
//! which sits in front of it, is left as the firmware left it
//! (bypassed). Nothing confines what it reads but the display list,
//! and this program is the list's only writer: it names only the
//! firmware's buffer and its own two (from `dma_shm`, held for its
//! lifetime). The HVS only reads planes (no writeback channel is
//! enabled here), so a wrong address shows a wrong picture; it writes
//! no memory. Said at start as a decision, not hidden: confining it by
//! that IOMMU is the next stage's first task.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");
const hubclient = @import("hubclient.zig");
const mosslib = @import("mosslib");
const hvs = mosslib.hvs;
const notice = mosslib.notice;

comptime {
    asm (usys.imageHeader("hvsdrv"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var glog: u64 = 0;

fn sayf(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    _ = usys.log(glog, std.fmt.bufPrint(&line, fmt, args) catch "hvs: (a line too long to log)");
}

fn warnf(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    _ = usys.warn(glog, std.fmt.bufPrint(&line, fmt, args) catch "hvs: (a line too long to log)");
}

/// The time a marked line is given to reach the disk: the log keeper
/// reads the ring four times a second and writes and commits a warning
/// at once.
var mark_ms: u64 = 1500;

/// The registers, mapped read-write.
const Mmio = struct {
    va: u64,

    pub fn rd(m: *Mmio, off: u32) u32 {
        const p: *const volatile u32 = @ptrFromInt(m.va + off);
        return p.*;
    }
    pub fn wr(m: *Mmio, off: u32, v: u32) void {
        const p: *volatile u32 = @ptrFromInt(m.va + off);
        p.* = v;
    }
    pub fn nowMs(_: *Mmio) u64 {
        return usys.nowMs();
    }
    pub fn pause(_: *Mmio) void {
        usys.yield();
    }
    pub fn say(_: *Mmio, comptime fmt: []const u8, args: anytype) void {
        sayf(fmt, args);
    }
    pub fn mark(_: *Mmio, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
        usys.sleepMs(mark_ms);
    }
    pub fn urgent(_: *Mmio, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
    }
};

/// The software controller, kept in step with the wall clock.
const Fake = struct {
    m: hvs.Model,
    t0: u64,

    fn sync(f: *Fake) void {
        f.m.advanceTo(usys.nowMs() - f.t0);
    }
    pub fn rd(f: *Fake, off: u32) u32 {
        f.sync();
        return f.m.rd(off);
    }
    pub fn wr(f: *Fake, off: u32, v: u32) void {
        f.sync();
        f.m.wr(off, v);
    }
    pub fn nowMs(_: *Fake) u64 {
        return usys.nowMs();
    }
    pub fn pause(_: *Fake) void {
        usys.yield();
    }
    pub fn say(_: *Fake, comptime fmt: []const u8, args: anytype) void {
        sayf(fmt, args);
    }
    pub fn mark(_: *Fake, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
        usys.sleepMs(100);
    }
    pub fn urgent(_: *Fake, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
    }
};

const client_badge: u64 = 1;
var fake_mode = false;
var deep_allowed = true;
var stall_after_flips: u64 = 0;
var model_readback = false;

var mmio: Mmio = .{ .va = 0 };
var fake: Fake = undefined;
var flip_real: hvs.Flipper(Mmio) = undefined;
var flip_fake: hvs.Flipper(Fake) = undefined;
var adopted = false;

var hvs_dev: u64 = 0;
var view: u64 = 0;
var view_buf: [*]u8 = undefined;
var hub_end: hubclient.End = .{ .pages = 2 };

/// The list memory as read, once.
var mem: [hvs.max_mem_words]u32 = undefined;

const Buffer = struct { shm: u64 = 0, dev: u64 = 0, pages: u64 = 0 };
var bufs: [2]Buffer = .{ .{}, .{} };
var scr_w: u32 = 0;
var scr_h: u32 = 0;

const marker_path = "trying.msh";
var marked = false;

// ------------------------------------------------------------ marker

/// The marker from an earlier try, if there is one: its text.
fn readMarker(out: []u8) ?[]const u8 {
    if (view == 0) return null;
    return fsc.readWhole(view, view_buf, marker_path, out);
}

/// Leave the marker, committed, before the first write.
fn writeMarker() bool {
    if (view == 0) return false;
    var text: [320]u8 = undefined;
    const c = usys.clockGet();
    const wall: u64 = if (c.source != .none) c.boot_epoch_ms + usys.nowMs() else 0;
    const body = std.fmt.bufPrint(&text, "{{ stage: 2, trial: \"hvs\", started_ms: {d}, uptime_ms: {d}, note: \"a display trial began and was not kept; the next one touches nothing until this file is removed\" }}\n", .{ wall, usys.nowMs() }) catch return false;
    const fd = switch (fsc.fsOpen(view, view_buf, marker_path, 1)) {
        .fd => |f| f,
        .err => return false,
    };
    defer fsc.fsClose(view, fd);
    if (!fsc.fsTruncate(view, fd, 0)) return false;
    if (!fsc.fsWrite(view, view_buf, fd, body)) return false;
    return fsc.fsSync(view);
}

fn clearMarker() bool {
    if (view == 0) return false;
    return switch (fsc.fsDelete(view, view_buf, marker_path)) {
        .ok => fsc.fsSync(view),
        .err => false,
    };
}

fn noticeMarked() void {
    if (hub_end.chan == 0) return;
    const spec: notice.Spec = .{
        .title = "The display trial was not finished",
        .body = "An earlier try of the display driver (try=hvs) did not end with Keep, so this one touched nothing and the firmware's picture is in use. Its log says how far it got; to try again, remove state/display/trying.msh at the machine's shell.",
        .icon = "monitor",
        .key = "hvs-marked",
        .urgency = .normal,
    };
    switch (hubclient.post(&hub_end, spec, .admins)) {
        .seq => sayf("hvs: said so to the administrators (a machine notice)", .{}),
        else => sayf("hvs: the notice hub did not take the notice", .{}),
    }
}

// ------------------------------------------------------------ adoption

fn attach(size: u64, pitch: u64, addr: u64) shared.FlipResp {
    if (marked) {
        warnf("hvs: not tried: the marker of an earlier try is there (state/display/trying.msh); the firmware's picture stays", .{});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.marked) } };
    }
    if (adopted) return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.bad_state) } };
    const scr: hvs.Screen = .{ .addr = addr, .w = @truncate(size), .h = @truncate(size >> 32), .pitch = @truncate(pitch) };
    sayf("hvs: the compositor's screen: {d}x{d}, {d} bytes a row, the firmware's buffer at {x}", .{ scr.w, scr.h, scr.pitch, scr.addr });
    if (scr.w == 0 or scr.h == 0 or scr.w > 4096 or scr.h > 4096) return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };

    // Step 1: read, decide, write nothing.
    if (fake_mode) {
        fake = .{ .m = hvs.Model.forScreen(scr), .t0 = usys.nowMs() };
        if (stall_after_flips != 0) sayf("hvs: (model) the frame counter will stop after {d} flips", .{stall_after_flips});
        if (model_readback) {
            fake.m.boardReadback();
            sayf("hvs: (model) free list memory holds 20000000 and the 21st word of a burst is lost, as the board's first write was", .{});
        }
    }
    const snap = (if (fake_mode) hvs.snapshot(&fake, &mem) else hvs.snapshot(&mmio, &mem)) orelse {
        const v = if (fake_mode) fake.m.rd(hvs.r_version) else mmio.rd(hvs.r_version);
        warnf("hvs: version {x:0>8}: not a stepping this knows; nothing is touched", .{v});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
    };
    sayf("hvs: step 1, adopt: version {x:0>8} cxm {d} handle_error {x} bad {x}/{x}/{x}/{x}", .{ snap.version, snap.cxm, snap.errors.handle_error, snap.errors.bad[0], snap.errors.bad[1], snap.errors.bad[2], snap.errors.bad[3] });
    for (0..hvs.channels) |ci| {
        const cw = snap.ch[ci];
        sayf("hvs: channel {d}: ctrl0={x:0>8} ctrl1={x:0>8} lptrs={x:0>8} status={x:0>8} dl={x:0>8}", .{ ci, cw.ctrl0, cw.ctrl1, cw.lptrs, cw.status, cw.dl });
    }
    const a = switch (hvs.adopt(snap, &mem, scr)) {
        .ok => |a| a,
        .no => |w| {
            warnf("hvs: NOT ADOPTED: {s}; nothing was written, the firmware's picture stays", .{w.text()});
            return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
        },
    };
    sayf("hvs: adopted channel {d}: list at word {d} ({d} words, ended by {x:0>8}), plane {s} {d}x{d} at {x}, {d} bytes a row; pointer 0 {x:0>8}", .{ a.channel, a.head, a.n, a.term, hvs.formatName(a.plane.format), a.plane.src_w, a.plane.src_h, a.plane.addr, a.plane.pitch, a.words[a.ptr_at] });
    const base = hvs.freeSpace(snap, &mem, 4 * hvs.list_slot) orelse {
        warnf("hvs: NOT ADOPTED: the list memory from word {d} is in use; nothing was written", .{hvs.lists_from});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
    };

    // Step 2: the buffers. Sized for 32 bits a pixel when that step is
    // allowed (either format fits), else for 16.
    const bpp: u64 = if (deep_allowed) 4 else 2;
    const pages = (@as(u64, scr.w) * scr.h * bpp + 4095) / 4096;
    for (0..2) |i| {
        if (fake_mode) {
            const s = usys.shmCreate(pages);
            if (s.err != .ok) return noBuffers(pages);
            bufs[i] = .{ .shm = s.data[0], .dev = 0x2a00_0000 + i * 0x0100_0000, .pages = pages };
        } else {
            const d = usys.dmaShm(hvs_dev, pages);
            if (d.err != .ok) return noBuffers(pages);
            bufs[i] = .{ .shm = d.data[0], .dev = d.data[1], .pages = pages };
        }
        sayf("hvs: step 2, buffer {d}: {d} pages {s} {x}, held until this driver ends", .{ i, pages, if (fake_mode) "of shared memory, which the model calls" else "physically contiguous and uncached, at", bufs[i].dev });
        if (bufs[i].dev + pages * 4096 > hvs.addr_limit) return noBuffers(pages);
    }
    if (!fake_mode) {
        warnf("hvs: DMA not confined by an IOMMU on this boot: iommu@5200 is left bypassed, as the firmware left it", .{});
        warnf("hvs: the display list, written by this driver alone, is what directs the HVS: it names the firmware's buffer and these two only, and the HVS only reads them", .{});
    }

    // The marker, before the first write.
    if (!writeMarker()) {
        warnf("hvs: NOT TRIED: the trying marker could not be written to state/display; nothing was written to the controller", .{});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.no_marker) } };
    }
    warnf("hvs: the trying marker is written (state/display/trying.msh); only Keep removes it", .{});

    // Step 3's first half: our lists, in free list memory.
    if (fake_mode) {
        flip_fake = hvs.Flipper(Fake).init(&fake, a, base);
    } else {
        flip_real = hvs.Flipper(Mmio).init(&mmio, a, base);
    }
    adopted = true;
    scr_w = scr.w;
    scr_h = scr.h;
    // Every list is verified whole (lib/hvs.zig, `install`). One that
    // is not usable ends the try, but not before one more list, when
    // that one was a burst: the next is written a word at a time, and
    // its outcome says whether the way of writing is what failed.
    const slots = [_]struct { buf: u1, px: hvs.Pixels }{
        .{ .buf = 0, .px = .rgb565 },  .{ .buf = 0, .px = .xrgb8888 },
        .{ .buf = 1, .px = .rgb565 },  .{ .buf = 1, .px = .xrgb8888 },
    };
    var failed = false;
    for (slots) |sl| {
        if (sl.px == .xrgb8888 and !deep_allowed) continue;
        const row: u32 = scr.w * sl.px.bytes();
        if (install(sl.buf, sl.px, bufs[sl.buf].dev, row)) {
            if (failed) {
                sayf("hvs: that list, written a word at a time, read back whole where the burst before it did not", .{});
                break;
            }
            continue;
        }
        if (foreign()) break;
        if (failed) {
            sayf("hvs: that list, written a word at a time, did not read back whole either", .{});
            break;
        }
        failed = true;
        if (lastDiscipline() != .burst) break;
        sayf("hvs: one more list, a word at a time, for the comparison; the try ends after it whatever it shows", .{});
    }
    if (foreign()) {
        revert(.foreign);
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.foreign) } };
    }
    if (failed) {
        revert(.readback);
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.readback) } };
    }
    sayf("hvs: ready: lists for both buffers at 5-6-5{s}; the first flip waits for the compositor's first picture", .{if (deep_allowed) " and 32 bits" else " (the 32-bit step is off)"});
    return .{ .adopted = .{ .w = scr.w, .h = scr.h, .deep = @intFromBool(deep_allowed) } };
}

fn noBuffers(pages: u64) shared.FlipResp {
    warnf("hvs: NOT TRIED: two buffers of {d} pages each could not be had; nothing was written", .{pages});
    return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.no_buffers) } };
}

fn install(buf: u1, px: hvs.Pixels, addr: u64, pitch: u32) bool {
    return if (fake_mode) flip_fake.install(buf, px, addr, pitch) else flip_real.install(buf, px, addr, pitch);
}

fn foreign() bool {
    return if (fake_mode) flip_fake.foreign_changed else flip_real.foreign_changed;
}

fn lastDiscipline() hvs.Discipline {
    return if (fake_mode) flip_fake.last_discipline else flip_real.last_discipline;
}

fn untouched() bool {
    return if (fake_mode) flip_fake.untouched() else flip_real.untouched();
}

fn state() hvs.Flipper(Mmio).State {
    return if (fake_mode) @enumFromInt(@intFromEnum(flip_fake.state)) else flip_real.state;
}

var flips_done: u64 = 0;

fn flip(index: u64, px_word: u64) shared.FlipResp {
    if (!adopted or index > 1 or px_word > 1) return .refused;
    const px: hvs.Pixels = @enumFromInt(px_word);
    if (px == .xrgb8888 and !deep_allowed) return .refused;
    const out = if (fake_mode) flip_fake.flip(@intCast(index), px) else blk: {
        const o = flip_real.flip(@intCast(index), px);
        break :blk @as(hvs.Flipper(Fake).Outcome, @enumFromInt(@intFromEnum(o)));
    };
    flips_done += 1;
    if (fake_mode and stall_after_flips != 0 and flips_done == stall_after_flips) {
        fake.sync();
        fake.m.fault.stall_after = fake.m.fault.frames;
        sayf("hvs: (model) the frame counter stops now", .{});
    }
    return switch (out) {
        .shown => blk: {
            const r = if (fake_mode) flip_fake.running() else if (flip_real.running()) |s| hvs.Flipper(Fake).Showing{ .buf = s.buf, .px = s.px } else null;
            const s = r orelse break :blk .{ .shown = .{ .index = index, .px = px_word } };
            break :blk .{ .shown = .{ .index = s.buf, .px = @intFromEnum(s.px) } };
        },
        .refused => .refused,
        .reverted => .{ .reverted = .{ .why = 0 } },
    };
}

var marker_settled = false;

/// The firmware's list back (lib/hvs.zig, `revert`), and the marker
/// settled once: removed when nothing shown was changed (no `lptrs`
/// write, no memory outside our slots), kept otherwise.
fn revert(why: hvs.Doubt) void {
    if (!adopted) return;
    _ = if (fake_mode) flip_fake.revert(why) else flip_real.revert(why);
    if (marker_settled) return;
    marker_settled = true;
    if (!untouched()) {
        if (foreign()) warnf("hvs: the trying marker stays: list memory this driver does not own was changed (and put back); the next try touches nothing until state/display/trying.msh is removed", .{});
        return;
    }
    if (clearMarker()) {
        warnf("hvs: the trying marker is removed: nothing shown was changed (lptrs never written), so a later try=hvs boot may try again", .{});
    } else warnf("hvs: nothing shown was changed, but the trying marker could not be removed; remove state/display/trying.msh to try again", .{});
}

fn watch() void {
    if (!adopted) return;
    const d = if (fake_mode) flip_fake.watch() else flip_real.watch();
    if (d == .none) return;
    warnf("hvs: the watch saw: {s}", .{d.text()});
    revert(d);
}

// ------------------------------------------------------------ serving

export fn umain(log_h: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    glog = log_h;
    fake_mode = arg & 1 != 0;
    deep_allowed = arg & 2 == 0;
    stall_after_flips = arg >> 8;
    model_readback = arg & 4 != 0;
    if (fake_mode) mark_ms = 100;
    const setup = boot.take(chan_h);
    view = setup.cap(.view);
    hub_end.chan = setup.cap(.hubpost);
    if (view != 0) view_buf = @ptrFromInt(fsc.attachBuf(view).va);

    sayf("hvs: the display driver, {s}; the 32-bit step {s}", .{ if (fake_mode) "on the software model (no hardware)" else "for this boot only (a trial)", if (deep_allowed) "on" else "off (5-6-5 only)" });
    if (!fake_mode) {
        hvs_dev = setup.device(.hvs);
        if (hvs_dev == 0) {
            warnf("hvs: not given the HVS; nothing to drive", .{});
            usys.exit(1);
        }
        const m = usys.mmioMap(hvs_dev);
        if (m.err != .ok or m.data[1] < hvs.dlist_start + hvs.max_mem_words * 4) {
            warnf("hvs: the HVS could not be mapped; nothing is touched", .{});
            usys.exit(2);
        }
        mmio.va = m.data[0];
    }
    if (view == 0) warnf("hvs: no view of state/display: there is no place for the trying marker, so nothing will be tried", .{});
    var mb: [512]u8 = undefined;
    if (readMarker(&mb)) |text| {
        marked = true;
        warnf("hvs: THE LAST TRY DID NOT FINISH: state/display/trying.msh is there ({d} bytes); this boot touches nothing and the firmware's picture stays", .{text.len});
        warnf("hvs: the last try's hvs: lines are in Logs (the boot before); to try again, rm state/display/trying.msh at the machine's shell", .{});
        noticeMarked();
    }

    // The watch's clock: a tenth of a second, bound to recv.
    const bell = usys.notifyCreate();
    if (bell.err != .ok) usys.exit(3);
    if (usys.notifyBind(bell.data[0]) != .ok) usys.exit(4);
    _ = usys.timerArm(bell.data[0], usys.msToTicks(100), 1);

    while (true) {
        const r = usys.recvMsg(chan_h);
        switch (r.err) {
            .ok => {},
            .interrupted => {
                _ = usys.notifyWait(bell.data[0]);
                watch();
                continue;
            },
            .client_dead => {
                if (r.badge == client_badge and adopted and state() != .reverted) {
                    warnf("hvs: the compositor's end is gone (it died or was started again)", .{});
                    revert(.client_gone);
                }
                continue;
            },
            .peer_dead => {
                revert(.client_gone);
                usys.exit(0);
            },
            else => usys.exit(5),
        }
        const req = shared.decodeMsg(shared.FlipReq, r.data) orelse {
            if (r.cap != 0) _ = usys.capDrop(r.cap);
            _ = usys.replyTypedTo(shared.FlipResp, chan_h, .refused, 0, r.token);
            continue;
        };
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        switch (req) {
            .attach => |q| {
                const rep = attach(q.size, q.pitch, q.addr);
                // The compositor's own end, badged: when its last cap
                // goes (the compositor died, or was started again), the
                // kernel says so here and the firmware's picture goes
                // back. The end init handed out is shared (badge 0) and
                // would say nothing.
                var end: u64 = 0;
                if (rep == .adopted) {
                    const m = usys.chanMint(chan_h, client_badge);
                    if (m.err == .ok) end = m.data[1];
                }
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, rep, end, r.token);
                if (end != 0) _ = usys.capDrop(end);
            },
            .buffer => |q| {
                if (!adopted or q.index > 1 or bufs[q.index].shm == 0) {
                    _ = usys.replyTypedTo(shared.FlipResp, chan_h, .refused, 0, r.token);
                    continue;
                }
                const pitch = @as(u64, scr_w) * 2 | (@as(u64, scr_w) * 4) << 32;
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, .{ .buffer = .{ .pages = bufs[q.index].pages, .pitch = pitch } }, bufs[q.index].shm, r.token);
            },
            .flip => |q| _ = usys.replyTypedTo(shared.FlipResp, chan_h, flip(q.index, q.px), 0, r.token),
            .keep => {
                if (!adopted or state() != .flipped) {
                    _ = usys.replyTypedTo(shared.FlipResp, chan_h, .refused, 0, r.token);
                    continue;
                }
                if (clearMarker()) {
                    warnf("hvs: KEPT: the person said keep; the trying marker is removed. This boot keeps the flips; the next boot is the firmware's again (no standing switch yet)", .{});
                } else warnf("hvs: KEPT, but the trying marker could not be removed; the next try will touch nothing until state/display/trying.msh is removed", .{});
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, .ok, 0, r.token);
            },
            .revert => {
                revert(.asked);
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, .{ .reverted = .{ .why = 0 } }, 0, r.token);
            },
        }
    }
}
