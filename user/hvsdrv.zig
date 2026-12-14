//! The Raspberry Pi 5's display controller (the HVS), driven: display
//! stage 2 (DESIGN, "The Pi's display controller, stage 2"). The one
//! program that writes the HVS. It adopts the pipeline the firmware
//! left running (one plane showing the firmware's frame buffer on the
//! channel to the monitor), hands the compositor two buffers of its own
//! and shows whichever the compositor asks for by one register write
//! per frame (`lptrs`), so the compositor draws the next picture while
//! the last is shown and nothing tears. It sets no mode, touches no
//! clock or HDMI block, writes nothing of the pixel valve's but its
//! vertical blank interrupt's two bits (below), and tells the firmware
//! nothing (but in the `hvsown` trial: below).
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
//! lost), so the repair is drilled. Bit 3: the firmware hand-over
//! first (the `hvsown` trial, below). Bit 4 (the model only): words
//! written into our lists by someone else after the first flip, as the
//! board's second trial saw (a b0b0b0b0 word of the next list made
//! 20000000, its context word 00008000, an END into the shown list), so
//! the repair before a flip is drilled. Bit 5 (the model only): one
//! list memory read in 500 comes back wrong (the list vocabulary or
//! another word), as the board's reads did while the HVS ran, so the
//! misreads are drilled: verified reads, nothing repaired for them, the
//! watch's transient reads. Bit 6: the HVS's reads confined by
//! `iommu@5200` before anything is written (the `hvsiommu` trial,
//! below; on the model, the model's IOMMU). Bit 7: poll for the frame
//! instead of taking the vertical blank by interrupt (the `hvspoll`
//! trial: the unit's explicit choice, never a fallback). Bit 8 (the
//! model only): the stand-in for the pixel valve and its interrupt is
//! not given, as a unit without `device: pixelvalve` (drilled: the
//! refusal). Bit 9: the refusal probe, with bit 6 (the `hvsrefuse`
//! trial, below). Bit 10 (the model only): the model's IOMMU is not in
//! the HVS's path (switched on and granting, but refusing nothing), so
//! the probe's "not proven" is drilled. Bit 11: standing (below). Bit
//! 12: the frame clock offered to the compositor (`FlipReq.clock`), so
//! it times its presents to the frame (the `hvslate` trial; DESIGN, "A
//! present timed to the frame"); without it `clock` is refused and the
//! compositor presents as soon as a frame is owed, as before. Bit 13:
//! the vertical blank's interrupt sleeps while nobody needs it (the
//! `hvslate` trial; DESIGN, "The interrupt sleeps"). Bit 14 (the model
//! only): the HVS takes `lptrs` 4 ms before the pixel valve's
//! interrupt, so a present timed too close to it misses its blank (the
//! miss path drilled). Bit 15 (the model only): the pixel valve falls
//! silent the first time its interrupt is woken from sleep (the
//! vertical blank lost while one is expected, drilled). Bits 16 and up
//! (the model only): the frame counter stops after that many flips, to
//! drill the watch's revert.
//!
//! The frame clock (bit 12): the driver owns the interrupt, so it owns
//! the clock. At each vertical blank's interrupt it reads the system
//! counter, which every domain reads, and the HVS's frame count, and
//! `hvs.FrameClock` estimates from them when the blanks come (the least
//! delayed interrupts are the truest); `clock` answers the latest
//! blank's time, a frame's length and the blank the last flip was taken
//! at. The compositor reads nothing of the HVS or the pixel valve.
//!
//! The interrupt's sleep (bit 13): once the flips are confirmed (or, in
//! a trial, once the first is shown), `hvs.vblank_idle_ms` with no flip,
//! pointer move or clock ask and nothing pending puts INTEN's bit 7 off
//! and INTSTAT's latch clear (`Vblank.sleep`); the next flip, pointer
//! move or clock ask clears the latch the blanks slept through and turns
//! the bit on again before anything is written (`Vblank.wake`), so the
//! flip it brings is seen at the first blank after its write, as when
//! awake. The frames slept through are not counted missed, and the lost
//! interrupt's clock (`hvs.vblank_lost_ms`) runs only while awake: a
//! blank that does not come while one is expected is a doubt as ever.
//!
//! The vertical blank (DESIGN, "Vblank by interrupt"): unless its unit
//! chose to poll, this driver is given both pixel valves by device
//! capability (`device: pixelvalve`, index 0 and 1) and owns the one
//! behind the channel it adopts (channel n feeds valve n): it maps that
//! one, binds its interrupt (the device's, GIC SPI 0x65 or 0x6e) to its
//! notification, enables the start of the vertical front porch alone in
//! INTEN and clears that bit of INTSTAT at each interrupt; nothing else
//! in the block is written, and the timing is the firmware's. Before
//! the first list it watches the interrupt for `hvs.vblank_try_ms`
//! against the HVS's frame counter; a valve not given, its interrupts
//! already enabled by someone, or an interrupt that does not come as a
//! vertical blank: said in one line, nothing written to the HVS, the
//! try declined (`no_vblank`). From then on a flip is seen taken at the
//! vertical blank (the same rule as before: the frame counter moved
//! since the flip's write and the channel runs its buffer), not when
//! the compositor asks, and the compositor is told by a notification
//! of this driver's (`FlipReq.bell`). On the model a thread stands in
//! for the line (the model's pixel valve raises it, the thread signals
//! as the kernel would, masked until the ack).
//!
//! The pointer is a plane of its own in every list (stage 3): two
//! small images the compositor draws once (`buffer` 2 and 3), and a
//! move (`FlipReq.pointer`) goes into one of each list's two twins
//! that the HVS neither runs nor is pointed at, read back, then
//! `lptrs` moves to it: no list the HVS runs is ever written. Shown on
//! trial; an error bit gives it up for the boot, said loudly.
//!
//! A flip is one `lptrs` write, answered at once (`queued`); the
//! compositor asks `settle` until it is seen taken and draws into
//! neither buffer meanwhile, so neither waits a frame for the other.
//! Every list is read back again when its last check is a second old
//! (at a flip that involves it, and on the 100 ms tick for the list
//! shown; the context word left out as the HVS's own): a word found
//! changed (wrong on every read) is said, written again and verified,
//! and the try ends as any doubt does if one does not stick or the
//! repairs pass `hvs.repair_bound_text`. From the first flip shown the
//! whole list memory is watched for `trial_watch_ms` (`hvs.Watch`, a
//! sample a tick, on a thread of its own), and the try's account
//! (flips, repairs by word, the watch) is said when it is kept or
//! reverted; what the flips cost (`hvs.Stats`) every five seconds.
//!
//! Every read of the list memory is verified, not taken once: a read
//! while the HVS runs can come back as the word the HVS is fetching
//! (the board's kept trial, 2026-12-11), so a word is right if any of
//! `hvs.verify_reads` reads is, a word read with nothing to hold it to
//! is read until two reads agree, the misreads are counted by value and
//! said apart from repairs, and a word wrong on every read just after
//! it was written is said as a write that did not land.
//!
//! The `hvsown` trial (arg bit 3; NOT RECOMMENDED since that trial: its
//! motive, a second writer of the list memory, turned out to be
//! misreads) first does what vc4 does before it
//! takes the display: through the firmware's driver (its control
//! endpoint, the unit's `control: true`) it marks the display's clocks
//! as an operating system's and sends NOTIFY_DISPLAY_DONE, each step
//! said and committed to the disk first. What is at stake: after it
//! the firmware's display driver may no longer keep its list, the
//! pixel valve or the HDMI encoder (vc4 sets those up itself; this
//! does not), so a revert points `lptrs` back at the firmware's list
//! as it then stands, and a black screen needs a power cycle. The
//! marker stays once DISPLAY_DONE is sent, whatever follows. The list
//! memory is watched for a second before and after it, to say whether
//! the stray writes stopped.
//!
//! A try that ends before anything shown changed (no `lptrs` write,
//! and no list memory outside its own slots touched) removes its
//! marker, and says so: nothing it did needs a power cycle to undo, so
//! the next `try=hvs` boot may try again. Every other end keeps it.
//!
//! DMA: the HVS reads its planes by physical address, and the tree puts
//! `iommu@5200` in front of it (the hvs node's `iommus`; no other node
//! names that IOMMU). In the `hvs`, `hvs565` and `hvsown` trials it is
//! left as the firmware left it (not translating): nothing confines
//! what the HVS reads but the display list, and this program is the
//! list's only writer: it names only the firmware's buffer, its own two
//! and the pointer's two images (from `dma_shm`, held for its
//! lifetime). The HVS only reads planes (no writeback channel is
//! enabled here), so a wrong address shows a wrong picture; it writes
//! no memory. Said at start as a decision, not hidden.
//!
//! The `hvsiommu` trial (arg bit 6) confines it: after adoption and
//! before its buffers are had, with the marker written and committed,
//! it asks the kernel (`dma_confine`, with the HVS's capability and the
//! firmware frame buffer's, the unit's `device: framebuffer`, which it
//! never maps) to switch `iommu@5200` on with that buffer granted
//! first, read-only, for the rest of the boot. The firmware's list is
//! then left to run through it for `hvs.confine_settle_ms` and its
//! refusals looked at (`dma_refused`): one means the HVS presents
//! addresses the grant does not cover, and the IOMMU goes back off and
//! nothing is tried. Its buffers and images are then granted by the
//! kernel as they are made (`dma_shm`), and every tick looks for a
//! refusal: one reverts the try and switches the IOMMU back off. Any
//! other revert leaves it on (the firmware's buffer stays granted), and
//! so does Keep. The marker stays once it was switched on.
//!
//! The `hvsrefuse` trial (arg bits 6 and 9; DESIGN, "The refusal
//! probe") is that trial plus its proof: a clean confined trial looks
//! the same whether the HVS reads through `iommu@5200` or past it, so
//! before the ask it makes one more `dma_shm` buffer, 64x64 ARGB filled
//! with a magenta-and-green checkerboard, which the kernel therefore
//! never grants (it grants only buffers made while confined). A few
//! seconds into the flips, with the pointer's plane running, it points
//! that plane at the buffer for `hvs.probe.shown_frames` frames at the
//! top left, counting refusals (`dma_refused`) at each vertical blank
//! before, during and after, and puts it back (`hvs.RefusalProbe`). The
//! serve loop waits meanwhile (the marked line's pause and about half a
//! second), so nothing else is written between the looks. One line
//! says the verdict: PROVEN (refused at that buffer, only while it was
//! shown), NOT PROVEN (nothing refused) or INCONCLUSIVE (why). A probe
//! whose refusals are all explained carries on as an ordinary confined
//! trial; anything unexplained (a refusal before or after, a list not
//! taken, error bits that stay, the vertical blank lost) reverts as
//! that trial reverts. Reads only, of the driver's own memory.
//!
//! STANDING (arg bit 11; the `hvsflip` unit, DESIGN "The standing
//! display"): the confined configuration (bit 6, the vertical blank by
//! interrupt, 32 bits, the pointer's plane) as the Pi's display at
//! every boot whose arguments do not choose `display=firmware`, with no
//! keep question (`FlipResp.adopted`'s `flags` bit 1 tells the
//! compositor so). In its place: every check above still reverts to the
//! firmware's picture for the boot, said in the log and posted to the
//! administrators (the notice hub); and its own marker,
//! `unconfirmed.msh`, written before the first write and removed once
//! the flips are confirmed (`confirm_ms` of the 32-bit list running
//! with no error bit, no refusal, the vertical blank coming and no
//! pointer plane on trial) with no person needed. A boot that finds it
//! never starts this unit at all (init's `guard:`): the previous boot
//! never confirmed. Quiet: the trial's detail (every `hvs:` line said
//! here with `sayf`, the marked lines and their 1.5 s pauses) goes to
//! the debug level (`debug=hvsflip` brings it back), the whole-memory
//! watch is not run, and the costs are one line every
//! `standing_summary_ms`; a compact set at start and each event stay.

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
/// The standing display (arg bit 11): no keep question, quiet.
var standing = false;

/// A line formatted into the log's 256 bytes; one longer is cut and
/// says so at its end, never lost whole (it was "a line too long to
/// log" until 2026-12-12).
fn fmtLine(line: *[usys.log_line_max]u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(line);
    w.print(fmt, args) catch {
        // What fit is what the writer holds; the mark goes after as
        // much of it as leaves room.
        const cut = " (cut)";
        const n = @min(w.buffered().len, line.len - cut.len);
        @memcpy(line[n..][0..cut.len], cut);
        return line[0 .. n + cut.len];
    };
    return w.buffered();
}

/// The trial's detail: at the debug level in standing use.
fn sayf(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    const text = fmtLine(&line, fmt, args);
    _ = if (standing) usys.debug(glog, text) else usys.log(glog, text);
}

/// A line said at the ordinary level whatever the display's standing.
fn logf(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    _ = usys.log(glog, fmtLine(&line, fmt, args));
}

fn warnf(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    _ = usys.warn(glog, fmtLine(&line, fmt, args));
}

/// A line of the standing display's compact set (said in a trial too).
fn notef(comptime fmt: []const u8, args: anytype) void {
    var line: [usys.log_line_max]u8 = undefined;
    _ = usys.log(glog, fmtLine(&line, fmt, args));
}

/// A marked line: a warning given time to reach the disk before what
/// it says is done; in standing use, detail, without the pause.
fn markf(comptime fmt: []const u8, args: anytype, pause_ms: u64) void {
    if (standing) return sayf(fmt, args);
    warnf(fmt, args);
    usys.sleepMs(pause_ms);
    vbResync();
}

/// The time a marked line is given to reach the disk: the log keeper
/// reads the ring four times a second and writes and commits a warning
/// at once.
var mark_ms: u64 = 1500;

/// Microseconds from the cycle counter, for the costs said every few
/// seconds.
fn cycleUs() u64 {
    return usys.cycles() / @max(usys.cycleHz() / 1_000_000, 1);
}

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
    pub fn nowUs(_: *Mmio) u64 {
        return cycleUs();
    }
    pub fn pause(_: *Mmio) void {
        usys.yield();
    }
    pub fn say(_: *Mmio, comptime fmt: []const u8, args: anytype) void {
        sayf(fmt, args);
    }
    pub fn mark(_: *Mmio, comptime fmt: []const u8, args: anytype) void {
        markf(fmt, args, mark_ms);
    }
    pub fn urgent(_: *Mmio, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
    }
};

/// The model is one piece of memory two threads use (the serve loop and
/// the trial's watch): each access holds this.
var model_lock = std.atomic.Value(u32).init(0);
fn modelLock() void {
    while (model_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) usys.yield();
}
fn modelUnlock() void {
    model_lock.store(0, .release);
}

/// The software controller, kept in step with the wall clock.
const Fake = struct {
    m: hvs.Model,
    t0: u64,

    fn sync(f: *Fake) void {
        f.m.advanceTo(usys.nowMs() - f.t0);
    }
    pub fn rd(f: *Fake, off: u32) u32 {
        modelLock();
        defer modelUnlock();
        f.sync();
        return f.m.rd(off);
    }
    pub fn wr(f: *Fake, off: u32, v: u32) void {
        modelLock();
        defer modelUnlock();
        f.sync();
        f.m.wr(off, v);
    }
    pub fn nowMs(_: *Fake) u64 {
        return usys.nowMs();
    }
    pub fn nowUs(_: *Fake) u64 {
        return cycleUs();
    }
    pub fn pause(_: *Fake) void {
        usys.yield();
    }
    pub fn say(_: *Fake, comptime fmt: []const u8, args: anytype) void {
        sayf(fmt, args);
    }
    pub fn mark(_: *Fake, comptime fmt: []const u8, args: anytype) void {
        markf(fmt, args, 100);
    }
    pub fn urgent(_: *Fake, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
    }
};

/// The kernel's side of the confinement ask (`dma_confine`, `dma_refused`).
const KernelDma = struct {
    pub fn confine(_: *KernelDma, on: bool) ?hvs.Confined {
        const r = usys.dmaConfine(hvs_dev, fb_dev, on);
        if (r.err != .ok) {
            warnf("hvs: dma_confine({s}) answered {s}", .{ if (on) "on" else "off", @tagName(r.err) });
            return null;
        }
        return .{ .ctrl = r.data[0], .already = r.data[1] != 0 };
    }
    pub fn refused(_: *KernelDma) ?hvs.Refused {
        const r = usys.dmaRefused(hvs_dev);
        if (r.err != .ok) return null;
        return .{ .count = r.data[0], .last = r.data[1], .on = r.data[2] != 0 };
    }
    pub fn wait(_: *KernelDma, ms: u64) void {
        usys.sleepMs(ms);
    }
    pub fn say(_: *KernelDma, comptime fmt: []const u8, args: anytype) void {
        sayf(fmt, args);
    }
    pub fn urgent(_: *KernelDma, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
    }
};

/// The model's IOMMU, under the model's lock and kept to the wall clock.
const FakeDma = struct {
    md: hvs.ModelDma,

    pub fn confine(d: *FakeDma, on: bool) ?hvs.Confined {
        modelLock();
        defer modelUnlock();
        fake.sync();
        return d.md.confine(on);
    }
    pub fn refused(d: *FakeDma) ?hvs.Refused {
        modelLock();
        defer modelUnlock();
        fake.sync();
        return d.md.refused();
    }
    pub fn wait(_: *FakeDma, ms: u64) void {
        usys.sleepMs(ms);
    }
    pub fn say(_: *FakeDma, comptime fmt: []const u8, args: anytype) void {
        sayf(fmt, args);
    }
    pub fn urgent(_: *FakeDma, comptime fmt: []const u8, args: anytype) void {
        warnf(fmt, args);
    }
};

/// The refusal probe's clock: the next vertical blank (the serve loop's
/// own path for it, so the flips' bookkeeping stays true), or null when
/// none comes within `hvs.vblank_lost_ms`. On the model, the probe's
/// square as the model composes it is said once it runs.
const ProbeClock = struct {
    pub fn frame(_: *ProbeClock) ?void {
        const t0 = usys.nowMs();
        const n0 = vb.total;
        while (usys.nowMs() -| t0 < hvs.vblank_lost_ms) {
            const w = usys.notifyWait(bell);
            const bits = if (w.err == .ok) w.data[0] else 0;
            if (bits & irq_bit != 0) vblankIrq();
            if (vb.total != n0) return {};
        }
        return null;
    }
    pub fn shownOnce(_: *ProbeClock) void {
        if (!fake_mode) return;
        const x: u32 = @intCast(hvs.probe.x + 4);
        const y: u32 = @intCast(hvs.probe.y + 4);
        modelLock();
        fake.sync();
        const got = fake.m.pixel(1, x, y);
        const pl = fake.m.pointerShown(1);
        modelUnlock();
        const pattern = hvs.probe.pat_magenta & 0x00ff_ffff;
        sayf("hvs: (model) the probe's square at {d},{d} composes {x:0>6} (plane at {x}): {s}", .{ x, y, got orelse 0, if (pl) |q| q.addr else 0, if (got != null and got.? == pattern) "the buffer's own pattern: the reads went past the IOMMU" else "not the pattern: the trap page's zeros, the screen under it showing through" });
    }
};

var kdma: KernelDma = .{};
var fdma: FakeDma = undefined;
var conf_real: hvs.Confinement(KernelDma) = .{ .d = &kdma };
var conf_fake: hvs.Confinement(FakeDma) = .{ .d = &fdma };

fn confAsked() bool {
    return if (fake_mode) conf_fake.asked else conf_real.asked;
}
fn confOn() bool {
    return if (fake_mode) conf_fake.on else conf_real.on;
}
fn confCheck() ?hvs.Confinement(KernelDma).New {
    if (fake_mode) {
        const n = conf_fake.check() orelse return null;
        return .{ .n = n.n, .last = n.last };
    }
    return conf_real.check();
}
fn confSeen() u64 {
    return if (fake_mode) conf_fake.seen else conf_real.seen;
}

/// A buffer made on the model is granted as the kernel grants a
/// `dma_shm` buffer on the board while the HVS is confined: before
/// anyone has it, or it is not had.
fn fakeGrant(dev: u64, pages: u64) bool {
    if (!fake_mode or !confAsked()) return true;
    modelLock();
    const ok = fake.m.dma.grant(dev, pages * 4096);
    modelUnlock();
    if (ok) sayf("hvs: (model) granted {x}+{d} read-only on the model's IOMMU, as the kernel grants a dma_shm buffer", .{ dev, pages * 4096 });
    return ok;
}

// ------------------------------------------------------------ the vertical blank

/// The bits of the driver's notification (`bell`, bound to its recv):
/// the pixel valve's interrupt (the kernel signals 1 for a bound line;
/// on the model the stand-in signals the same) and the 100 ms tick.
const irq_bit: u64 = 1;
const tick_bit: u64 = 2;

/// By interrupt (false: the unit chose to poll, arg bit 7).
var vblank_mode = true;
/// The model only: the stand-in for the valve and its line not given.
var model_no_source = false;
/// Why the vertical blank is not to be had on this run, said at start
/// (a valve not given): every attach is then declined.
var vblank_refused: ?[]const u8 = null;
/// The two pixel valves the unit gives (index 0 and 1), and the one in
/// use: behind the adopted channel.
var pv_devs: [2]u64 = .{ 0, 0 };
var pv_dev: u64 = 0;
var pv_index: u32 = 0;
var pv_mmio: Mmio = .{ .va = 0 };
var vb: hvs.Vblank = .{};
/// The interrupt is the flips' clock (after its try before the first list).
var vblank_on = false;
/// The adopted channel's status register, read at each interrupt.
var vb_status_reg: u32 = 0;
/// The driver's own notification the compositor waits on (`FlipReq.bell`):
/// signalled when a flip is seen taken at a vertical blank, or the try ends.
var shown_bell: u64 = 0;

/// The model's pixel valve, under the model's lock.
const FakePv = struct {
    pub fn rd(_: *FakePv, off: u32) u32 {
        modelLock();
        defer modelUnlock();
        fake.sync();
        return fake.m.pvRd(off);
    }
    pub fn wr(_: *FakePv, off: u32, v: u32) void {
        modelLock();
        defer modelUnlock();
        fake.sync();
        fake.m.pvWr(off, v);
    }
};
var fake_pv: FakePv = .{};

fn pvRd(off: u32) u32 {
    return if (fake_mode) fake_pv.rd(off) else pv_mmio.rd(off);
}

/// After a marked line's pause (the driver chose not to look for a
/// while, so the log reaches the disk): the frames meanwhile are not
/// vertical blanks the flips missed, and the frame clock's count of
/// frames is broken (a new span).
fn vbResync() void {
    vb.last_count = null;
    vb.last_ms = usys.nowMs();
    fclock.restart();
}

// ------------------------------------------------------------ the frame clock

/// Arg bit 12: `FlipReq.clock` answered (the `hvslate` trial).
var clock_mode = false;
/// When the vertical blanks come, from this driver's own interrupts.
var fclock: hvs.FrameClock = .{};
var clock_asks: u32 = 0;
var clock_pending: u32 = 0;
var clock_woke: u32 = 0;

/// The last buffer flip's outcome, resolved at this interrupt, is shown.
fn resolvedShown() bool {
    return if (fake_mode) flip_fake.resolved == .shown else flip_real.resolved == .shown;
}

fn vbAfter() [3]u32 {
    return if (fake_mode) flip_fake.stats.vb_after else flip_real.stats.vb_after;
}

/// `FlipReq.clock`: the latest blank's time, a frame's length and the
/// blank the last buffer flip was taken at, in the system counter's
/// ticks. Asking counts as needing the interrupt (it wakes it); with no
/// estimate to give (just woken, or too few blanks yet) `pending`.
fn clockReq() shared.FlipResp {
    if (!clock_mode or !adopted or !vblank_on or state() == .reverted) return .refused;
    clock_asks +|= 1;
    if (vb.asleep) clock_woke +|= 1;
    vbUse(.clock);
    if (state() == .reverted) return .{ .reverted = .{ .why = 0 } };
    const now = usys.cycles();
    const at = if (fclock.fresh(now, 3)) fclock.latest() else null;
    if (at == null) {
        clock_pending +|= 1;
        return .pending;
    }
    return .{ .clock = .{ .at = at.?, .period = fclock.period, .taken = fclock.takenAt() } };
}

fn clockLine(span_ms: u64) void {
    if (!clock_mode or clock_asks == 0) return;
    const hz = @max(usys.cycleHz(), 1);
    const per_us = fclock.period * 1_000_000 / hz;
    const avg = if (fclock.late_count == 0) 0 else fclock.late_sum / fclock.late_count * 1_000_000 / hz;
    const mx = fclock.late_max * 1_000_000 / hz;
    logf("hvs: frame clock: period {d}.{d:0>3} ms (over {d} frames); interrupts handled avg/max {d}/{d} us after the blank's estimate; {d} asks in {d}.{d} s, {d} pending ({d} woke the interrupt); {d} spans", .{ per_us / 1000, per_us % 1000, fclock.period_base, avg, mx, clock_asks, span_ms / 1000, span_ms % 1000 / 100, clock_pending, clock_woke, fclock.spans });
    fclock.late_sum = 0;
    fclock.late_max = 0;
    fclock.late_count = 0;
    clock_asks = 0;
    clock_pending = 0;
    clock_woke = 0;
}

// ------------------------------------------------------------ the interrupt's sleep

/// Arg bit 13: the interrupt sleeps while nobody needs it.
var sleep_mode = false;
/// The last flip, pointer move or clock ask, or flip seen taken.
var vb_used_ms: u64 = 0;
/// When the current spell asleep began.
var vb_slept_at: u64 = 0;
var sstats: hvs.SleepStats = .{};
/// The first buffer flip after a wake is yet to be seen taken.
var wake_watch = false;

const WakeWhy = enum { flip, ptr, clock };

/// A flip, pointer move or clock ask: the interrupt is needed now (woken
/// first, before anything is written, if it slept).
fn vbUse(why: WakeWhy) void {
    vb_used_ms = usys.nowMs();
    if (vb.on and vb.asleep) vbWake(why);
}

fn vbWake(why: WakeWhy) void {
    const now = usys.nowMs();
    const slept = now -| vb_slept_at;
    sstats.slept_ms +|= slept;
    switch (why) {
        .flip => sstats.by_flip +|= 1,
        .ptr => sstats.by_ptr +|= 1,
        .clock => sstats.by_clock +|= 1,
    }
    const ok = if (fake_mode) vb.wake(&fake_pv, now) else vb.wake(&pv_mmio, now);
    fclock.restart();
    wake_watch = true;
    if (!ok) {
        warnf("hvs: vblank: pixel valve {d}'s INTEN did not take bit 7 when woken from its sleep; the try ends", .{pv_index});
        revert(.vblank_lost);
        return;
    }
    sayf("hvs: vblank: awake again for {s} after {d} ms asleep: INTSTAT bit 7's latch cleared, then INTEN bit 7 on", .{ switch (why) {
        .flip => "a flip",
        .ptr => "a pointer move",
        .clock => "a clock ask",
    }, slept });
}

/// From the tick: asleep once nothing was asked for `hvs.vblank_idle_ms`
/// and nothing waits for a blank (no list pending, no pointer plane on
/// trial), the flips confirmed (standing) or shown (a trial), and no
/// probe in this run.
fn vbSleepMaybe() void {
    if (!sleep_mode or !vblank_on or !vb.on or vb.asleep or probe_mode or probing) return;
    if (state() != .flipped or first_shown_ms == 0) return;
    if (standing and !confirmed) return;
    const pending = if (fake_mode) flip_fake.pending != null else flip_real.pending != null;
    if (pending or ptrMode() == .trying) return;
    const now = usys.nowMs();
    if (now -| vb_used_ms < hvs.vblank_idle_ms) return;
    if (fake_mode) vb.sleep(&fake_pv) else vb.sleep(&pv_mmio);
    vb_slept_at = now;
    sstats.spells +|= 1;
    sayf("hvs: vblank: asleep: nothing asked of the display for {d} ms; pixel valve {d}'s INTEN bit 7 off and INTSTAT bit 7 cleared until the next flip, pointer move or clock ask", .{ now -| vb_used_ms, pv_index });
}

fn sleepLine(span_ms: u64) void {
    if (!sleep_mode) return;
    if (sstats.spells == 0 and sstats.wakes() == 0) return;
    var line: [usys.log_line_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    w.writeAll("hvs: vblank sleep: ") catch {};
    sstats.write(&w, span_ms);
    _ = usys.log(glog, w.buffered());
    sstats = .{};
}

fn vbEnd() void {
    if (!vb.on) return;
    if (fake_mode) vb.end(&fake_pv) else vb.end(&pv_mmio);
    vblank_on = false;
    sayf("hvs: vblank: pixel valve {d}'s INTEN put back as found ({x:0>8}), its INTSTAT bit 7 cleared; {d} vertical blanks taken in all", .{ pv_index, vb.found_inten, vb.total });
}

/// The stand-in for the kernel on the model: the model's pixel valve
/// raises its line (an enabled event latched), and this thread signals
/// the driver's notification as the kernel signals a bound line, masked
/// until the driver acks (a level line). It looks every tick (10 ms),
/// so it is late by up to a tick and may merge two frames under load;
/// the kernel on the board is neither.
var line_stack: [16 << 10]u8 align(16) = undefined;
var line_masked = std.atomic.Value(bool).init(false);
var line_started = false;

fn fakeLine(_: u64) callconv(.c) void {
    while (true) {
        usys.sleep(1);
        if (line_masked.load(.acquire)) continue;
        modelLock();
        fake.sync();
        const up = fake.m.pvLine();
        modelUnlock();
        if (!up) continue;
        line_masked.store(true, .release);
        _ = usys.notifySignal(bell, irq_bit);
    }
}

fn lineAck() void {
    if (fake_mode) {
        line_masked.store(false, .release);
    } else if (pv_dev != 0) _ = usys.irqAck(pv_dev, 0);
}

/// The compositor told: a flip's outcome waits for its `settle`.
fn ring() void {
    if (shown_bell != 0) _ = usys.notifySignal(shown_bell, 1);
}

/// The pixel valve's interrupt: INTSTAT's bit 7 cleared (only it), the
/// line acked, counted against the HVS's frame counter; then, once the
/// interrupt is the flips' clock, the flip pending looked at, and the
/// compositor told if its outcome came of it. The first three are said
/// word for word (where the HVS was when the vertical blank came: the
/// evidence for which interrupt fits the HVS's frame start).
fn vblankIrq() void {
    const t0 = cycleUs();
    if (!vb.on) return lineAck();
    // Signalled before the interrupt was put to sleep: nothing to count.
    if (vb.asleep) return lineAck();
    const c = hvs.channel(0, 0, busRd(vb_status_reg), 0, 0);
    // The frame clock's sample: the counter read after the HVS's frame
    // count, so the frame it names had begun by then.
    const t_irq = usys.cycles();
    const seen = if (fake_mode) vb.at(&fake_pv, c.frame_count, c.line, usys.nowMs()) else vb.at(&pv_mmio, c.frame_count, c.line, usys.nowMs());
    lineAck();
    if (!seen.ours) {
        if (vb.s.not_ours <= 3) warnf("hvs: vblank: the line rose with INTSTAT {x:0>8}, without bit 7 (not ours; acked)", .{seen.stat});
    } else if (vb.total <= 3) {
        sayf("hvs: vblank {d}: INTSTAT {x:0>8}; the HVS's channel {d} at frame {d}, line {d}, dl {x}, lptrs {x}", .{ vb.total, seen.stat, adopted_ch, c.frame_count, c.line, busRd(vb_dl_reg) & 0xfff, busRd(vb_lptrs_reg) & 0xfff });
    }
    if (seen.ours) fclock.sample(t_irq, seen.moved);
    if (seen.ours and vblank_on and adopted and state() != .reverted and !probing) {
        const before = vbAfter();
        const told = if (fake_mode) flip_fake.atVblank() else flip_real.atVblank();
        if (told and resolvedShown()) {
            fclock.markTaken();
            vb_used_ms = usys.nowMs();
            if (wake_watch) {
                wake_watch = false;
                const now_after = vbAfter();
                for (0..3) |i| if (now_after[i] != before[i]) {
                    sstats.first_after[i] +|= 1;
                };
            }
        }
        afterOutcome();
        if (state() == .reverted) noteReverted();
        if (told) ring();
    }
    vb.s.handled(cycleUs() -| t0);
}
var adopted_ch: u32 = 0;
var vb_dl_reg: u32 = 0;
var vb_lptrs_reg: u32 = 0;

/// Before the first list: the valve behind the adopted channel taken,
/// its interrupt bound, its vertical blank enabled alone, and watched
/// for `hvs.vblank_try_ms` against the HVS's frame counter. Null: the
/// interrupt is the flips' clock from here; else why not (said), with
/// INTEN as found again.
fn vblankFirst(a: hvs.Adopted) ?[]const u8 {
    if (!vblank_mode) {
        sayf("hvs: vblank: polled, as this unit chose (arg bit 7, the hvspoll trial): a flip is seen taken when the compositor asks; no pixel valve is touched", .{});
        return null;
    }
    adopted_ch = a.channel;
    vb_status_reg = hvs.chanReg(a.gen, a.channel, .status);
    vb_dl_reg = hvs.chanReg(a.gen, a.channel, .dl);
    vb_lptrs_reg = hvs.chanReg(a.gen, a.channel, .lptrs);
    if (a.channel > 1) {
        warnf("hvs: vblank: NOT TRIED: the adopted channel {d} has no pixel valve of its own", .{a.channel});
        return "no pixel valve behind the channel";
    }
    pv_index = a.channel;
    if (fake_mode) {
        sayf("hvs: vblank: pixel valve {d}, behind the adopted channel {d}: the model's (no hardware), its line raised by the model and signalled by a thread standing in for the kernel", .{ pv_index, a.channel });
    } else {
        pv_dev = pv_devs[pv_index];
        if (pv_dev == 0) {
            warnf("hvs: vblank: NOT TRIED: not given pixel valve {d} (pixelvalve@7c41{d}000, HDMI{d}), the one behind the adopted channel {d} (the unit's device: pixelvalve, index {d}); nothing was written to the HVS", .{ pv_index, pv_index, pv_index, a.channel, pv_index });
            return "the pixel valve behind the channel not given";
        }
        const m = usys.mmioMap(pv_dev);
        if (m.err != .ok or m.data[1] < hvs.pv_words * 4) {
            warnf("hvs: vblank: NOT TRIED: pixel valve {d} could not be mapped; nothing was written to the HVS", .{pv_index});
            return "the pixel valve could not be mapped";
        }
        pv_mmio.va = m.data[0];
        sayf("hvs: vblank: pixel valve {d} (pixelvalve@7c41{d}000, GIC SPI {d}, HDMI{d}), behind the adopted channel {d}; the other valve is held, never mapped", .{ pv_index, pv_index, if (pv_index == 0) @as(u32, 0x65) else 0x6e, pv_index, a.channel });
    }
    // The block read and said before any write.
    var pw: [hvs.pv_words]u32 = undefined;
    for (0..hvs.pv_words) |i| pw[i] = pvRd(@intCast(i * 4));
    {
        var line: [usys.log_line_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        w.print("hvs: vblank: pixelvalve{d} as found", .{pv_index}) catch {};
        for (pw) |x| w.print(" {x:0>8}", .{x}) catch {};
        _ = if (standing) usys.debug(glog, w.buffered()) else usys.log(glog, w.buffered());
        const t = hvs.timing(&pw);
        sayf("hvs: vblank: pixelvalve{d}: {s}, video {s}, {d}x{d}, h total {d}, v total {d}; INTEN {x:0>8} INTSTAT {x:0>8} STAT {x:0>8}", .{ pv_index, if (t.enabled) "on" else "off", if (t.video) "on" else "off", t.hactive, t.vactive, t.htotal(), t.vtotal(), pw[hvs.pv_inten / 4], pw[hvs.pv_intstat / 4], pw[hvs.pv_stat / 4] });
    }
    if (!fake_mode) {
        const e = usys.irqBind(pv_dev, bell, 0);
        if (e != .ok) {
            warnf("hvs: vblank: NOT TRIED: pixel valve {d}'s interrupt could not be bound ({s}); nothing was written", .{ pv_index, @tagName(e) });
            return "its interrupt could not be bound";
        }
    }
    const say = "hvs: VBLANK: pixel valve {d}'s INTEN gets bit 7 (the start of the vertical front porch) and nothing else, and INTSTAT bit 7 is cleared at each interrupt; no other word of the valve is written, its timing never";
    if (fake_mode) fake.mark(say, .{pv_index}) else mmio.mark(say, .{pv_index});
    switch (if (fake_mode) vb.begin(&fake_pv) else vb.begin(&pv_mmio)) {
        .ok => {},
        .busy => |bits| {
            warnf("hvs: vblank: NOT TRIED: pixel valve {d}'s INTEN holds {x:0>8} already: someone else (the firmware) takes its interrupts, and they are not shared; nothing was written", .{ pv_index, bits });
            return "the pixel valve's interrupts are someone else's";
        },
        .not_set => |back| {
            warnf("hvs: vblank: NOT TRIED: pixel valve {d}'s INTEN read back {x:0>8} after bit 7 alone was written (put back as found)", .{ pv_index, back });
            return "the pixel valve's INTEN did not take the write";
        },
    }
    if (fake_mode and !line_started) {
        line_started = true;
        if (usys.threadCreate(fakeLine, 0, &line_stack) != .ok) {
            vbEnd();
            warnf("hvs: vblank: NOT TRIED: no thread for the model's line", .{});
            return "no thread for the model's line";
        }
    }
    // The try: the interrupts against the HVS's own count of frames.
    const t0 = usys.nowMs();
    const c0 = frameCount(a);
    while (usys.nowMs() -| t0 < hvs.vblank_try_ms) {
        const w = usys.notifyWait(bell);
        const bits = if (w.err == .ok) w.data[0] else 0;
        if (bits & irq_bit != 0) vblankIrq();
    }
    const ms = usys.nowMs() -| t0;
    const frames = hvs.framesBetween(c0, frameCount(a));
    const irqs = vb.s.irqs;
    if (hvs.Vblank.verdict(irqs, vb.s.not_ours, frames)) |why| {
        warnf("hvs: vblank: NOT TRIED: {s}: {d} interrupts ({d} not ours) in {d} ms against {d} frames of the HVS's counter; INTEN put back, nothing was written to the HVS", .{ why, irqs, vb.s.not_ours, ms, frames });
        vbEnd();
        return why;
    }
    notef("hvs: vblank: {d} interrupts in {d} ms against {d} frames of the HVS's counter ({d} missed, {d} not ours)", .{ irqs, ms, frames, vb.s.missed, vb.s.not_ours });
    sayf("hvs: vblank: by interrupt from here, a flip seen taken at the vertical blank after it and the compositor told by this driver's bell", .{});
    vb.s = .{};
    vblank_on = true;
    return null;
}

/// A try declined for want of the vertical blank: nothing was written
/// to the HVS, so the marker goes (but where the IOMMU was switched on).
fn noVblank() shared.FlipResp {
    if (confAsked()) {
        warnf("hvs: iommu@5200 stays on, the firmware's frame buffer granted for the boot; the {s} stays", .{mk_word});
    } else if (marker_written) {
        if (clearMarker()) {
            warnf("hvs: the {s} is removed: nothing shown was changed (no list written, lptrs never written)", .{mk_word});
        } else warnf("hvs: nothing shown was changed, but the {s} could not be removed; remove {s} to try again", .{ mk_word, mk_path });
    }
    warnf("hvs: the vertical blank is not polled for instead: a unit that means to poll says so (the hvspoll trial, try=hvspoll)", .{});
    return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.no_vblank) } };
}

const client_badge: u64 = 1;
var fake_mode = false;
var deep_allowed = true;
var stall_after_flips: u64 = 0;
var model_readback = false;
var model_strays = false;
var model_glitch = false;
var model_lead = false;
var model_wake_silent = false;
/// The `hvsown` trial: the firmware hand-over before the first write.
var handover = false;
/// The `hvsiommu` trial: the HVS's reads confined by `iommu@5200` first.
var confine_mode = false;
/// The `hvsrefuse` trial: the refusal probe after the first flips.
var probe_mode = false;
/// The model only: its IOMMU is not in the HVS's path.
var model_bypass = false;
/// The probe's buffer, made before the ask (never granted).
var probe_buf: Buffer = .{};
var probe_done = false;
/// The serve loop is inside the probe: the interrupts are its clock.
var probing = false;
/// Refusals the probe counted and explained (said apart at Keep).
var probe_counted: u64 = 0;
/// When the first flip was seen shown (the probe waits from it).
var first_shown_ms: u64 = 0;
/// The firmware frame buffer's device (the `hvsiommu` trial's grant).
var fb_dev: u64 = 0;
/// The marker was written before the first write (the `hvsiommu`
/// trial writes it before the IOMMU is switched on).
var marker_written = false;
/// NOTIFY_DISPLAY_DONE was sent: the marker stays, whatever follows.
var handed_over = false;
var fw: u64 = 0;

var mmio: Mmio = .{ .va = 0 };
var fake: Fake = undefined;
var flip_real: hvs.Flipper(Mmio) = undefined;
var flip_fake: hvs.Flipper(Fake) = undefined;
var adopted = false;
var adopted_a: hvs.Adopted = undefined;
var adopted_base: u32 = 0;

var hvs_dev: u64 = 0;
var view: u64 = 0;
var view_buf: [*]u8 = undefined;
var hub_end: hubclient.End = .{ .pages = 2 };

/// The list memory as read, once.
var mem: [hvs.max_mem_words]u32 = undefined;

// ------------------------------------------------------------ watching

/// How long the list memory is watched from the first flip shown: the
/// keep question's 15 s and a little after.
const trial_watch_ms: u64 = 20_000;
const trial_watch_prefix = "hvs: watch during the trial";
/// The watch's samples: the whole list memory, two at a time.
var wbuf: [2][hvs.max_mem_words]u32 = undefined;
var wcur: u1 = 0;
var wwords: u32 = 0;
var dwatch: hvs.Watch = undefined;
var watching = false;
var watch_done = false;
var watch_until: u64 = 0;
var watch_frames: u64 = 0;
var watch_count: u32 = 0;
var watch_t0: u64 = 0;

/// Lines from `hvs.Watch.report`, to the log.
/// Cut at the log line's length rather than lost.
const Sayer = struct {
    pub fn say(_: Sayer, comptime fmt: []const u8, args: anytype) void {
        var line: [usys.log_line_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        w.print(fmt, args) catch {};
        _ = usys.log(glog, w.buffered());
    }
};

fn busRd(off: u32) u32 {
    return if (fake_mode) fake.rd(off) else mmio.rd(off);
}

/// The adopted channel's frame counter.
fn frameCount(a: hvs.Adopted) u32 {
    return hvs.channel(0, 0, busRd(hvs.chanReg(a.gen, a.channel, .status)), 0, 0).frame_count;
}

/// Begin a watch: the context words of the firmware's list and of ours
/// are the quiet ones (the HVS's; the report counts them apart).
fn watchBegin(a: hvs.Adopted, base: u32) void {
    wwords = @min(a.cxm, hvs.max_mem_words);
    watch_t0 = usys.nowMs();
    dwatch = hvs.Watch.init(watch_t0);
    dwatch.addQuiet(a.head + a.ctx_at);
    // Every slot's context words (the screen plane's and the pointer's).
    for (0..12) |k| {
        dwatch.addQuiet(base + @as(u32, @intCast(k)) * hvs.list_slot + a.ctx_at);
        if (ptr_bufs[0].shm != 0) dwatch.addQuiet(base + @as(u32, @intCast(k)) * hvs.list_slot + a.n + 4);
    }
    wcur = 0;
    if (fake_mode) {
        dwatch.baseline(&fake, wbuf[0][0..wwords], watch_t0);
    } else dwatch.baseline(&mmio, wbuf[0][0..wwords], watch_t0);
    watch_frames = 0;
    watch_count = frameCount(a);
}

/// A sample of the whole list memory, read-only: a word that reads
/// differently is read twice more at once and classified
/// (`hvs.Watch.sample`); the first lines a second in.
fn watchStep(a: hvs.Adopted, comptime prefix: []const u8) void {
    const next: u1 = wcur ^ 1;
    const now = usys.nowMs();
    if (dwatch.earlyDue(now)) dwatch.sayEarly(Sayer{}, prefix);
    if (fake_mode) {
        dwatch.sample(&fake, wbuf[wcur][0..wwords], wbuf[next][0..wwords], now);
    } else dwatch.sample(&mmio, wbuf[wcur][0..wwords], wbuf[next][0..wwords], now);
    wcur = next;
    const c = frameCount(a);
    watch_frames +|= hvs.framesBetween(watch_count, c);
    watch_count = c;
}

fn watchReport(comptime prefix: []const u8) void {
    const span_us = (usys.nowMs() -| watch_t0) *| 1000;
    const frame_us = if (watch_frames == 0) 0 else span_us / watch_frames;
    dwatch.report(Sayer{}, prefix, frame_us);
}

/// A blocking watch of `ms`, sampling as fast as it can (the hand-over's
/// second before and after). The changes outside the context words
/// that were not transient reads; the transient reads into `transient`.
fn watchFor(a: hvs.Adopted, base: u32, ms: u64, comptime prefix: []const u8, transient: *u32) u32 {
    watchBegin(a, base);
    while (usys.nowMs() -| watch_t0 < ms) {
        watchStep(a, prefix);
        usys.yield();
    }
    watchReport(prefix);
    transient.* = dwatch.transients();
    return dwatch.loud();
}

const Buffer = struct { shm: u64 = 0, dev: u64 = 0, pages: u64 = 0 };
var bufs: [2]Buffer = .{ .{}, .{} };
/// The pointer's two images (stage 3): `hvs.ptr_image_bytes` each, the
/// compositor's to fill. Not had: no pointer plane on this boot.
var ptr_bufs: [2]Buffer = .{ .{}, .{} };
/// The model's view of the buffers and images (the drill checks the
/// pointer's pixels as the model composes them), mapped in fake mode.
var fake_img_va: [2]u64 = .{ 0, 0 };
var ptr_checked: u32 = 0;
var ptr_last_checked: ?hvs.Pointer = null;
var ptr_wrong: u32 = 0;
var scr_w: u32 = 0;
var scr_h: u32 = 0;

/// The marker in the view of state/display: a trial's, or the standing
/// display's (`unconfirmed.msh`, the `hvsflip` unit's `guard:`).
var marker_path: []const u8 = "trying.msh";
var mk_path: []const u8 = "state/display/trying.msh";
var mk_word: []const u8 = "trying marker";
var marked = false;

// ------------------------------------------------------------ marker

/// The marker from an earlier try, if there is one: its text.
fn readMarker(out: []u8) ?[]const u8 {
    if (view == 0) return null;
    return fsc.readWhole(view, view_buf, marker_path, out);
}

/// The marker is on the disk now (written by this run, not yet removed).
var marker_present = false;

/// Leave the marker, committed, before the first write.
fn writeMarker() bool {
    if (view == 0) return false;
    var text: [320]u8 = undefined;
    const c = usys.clockGet();
    const wall: u64 = if (c.source != .none) c.boot_epoch_ms + usys.nowMs() else 0;
    const body = if (standing)
        std.fmt.bufPrint(&text, "{{ standing: true, started_ms: {d}, uptime_ms: {d}, note: \"the display driver began and had not confirmed its flips; a boot that finds this file starts no display driver until it is removed\" }}\n", .{ wall, usys.nowMs() }) catch return false
    else
        std.fmt.bufPrint(&text, "{{ stage: 2, trial: \"hvs\", started_ms: {d}, uptime_ms: {d}, note: \"a display trial began and was not kept; the next one touches nothing until this file is removed\" }}\n", .{ wall, usys.nowMs() }) catch return false;
    const fd = switch (fsc.fsOpen(view, view_buf, marker_path, 1)) {
        .fd => |f| f,
        .err => return false,
    };
    defer fsc.fsClose(view, fd);
    if (!fsc.fsTruncate(view, fd, 0)) return false;
    if (!fsc.fsWrite(view, view_buf, fd, body)) return false;
    if (!fsc.fsSync(view)) return false;
    marker_present = true;
    return true;
}

fn clearMarker() bool {
    if (view == 0) return false;
    const ok = switch (fsc.fsDelete(view, view_buf, marker_path)) {
        .ok => fsc.fsSync(view),
        .err => false,
    };
    if (ok) marker_present = false;
    return ok;
}

fn markerWrittenSay() void {
    if (standing) {
        notef("hvs: the unconfirmed marker is written ({s}): removed once the flips are confirmed; a boot that finds it starts no display driver", .{mk_path});
    } else warnf("hvs: the trying marker is written (state/display/trying.msh); only Keep removes it", .{});
}

// ------------------------------------------------------------ standing use

/// How long the flips run clean before they are confirmed (and the
/// marker removed): the 32-bit list shown, no error bit, no refusal,
/// the vertical blank coming, no pointer plane on trial. At 60 Hz that
/// is ~180 vertical blanks and three checks of the list shown; every
/// tick's watch looked at the error registers, the frame counter and
/// lptrs meanwhile, and any doubt would have reverted first.
const confirm_ms: u64 = 3000;
/// The 32-bit step is waited for this long from the first flip shown;
/// past it, 5-6-5 is confirmed as it runs (the compositor stays there
/// when the 32-bit list is refused).
const confirm_deep_wait_ms: u64 = 10_000;
/// The standing display's one summary line, this often.
const standing_summary_ms: u64 = 30 * 60 * 1000;
var confirmed = false;
var standing_end_said = false;

fn showingPx() ?hvs.Pixels {
    if (fake_mode) return if (flip_fake.showing) |s| s.px else null;
    return if (flip_real.showing) |s| s.px else null;
}

/// From the tick, once the flips have run clean long enough: confirmed,
/// the marker removed. No person is asked: what a trial's Keep stood
/// for is what the driver can see for itself (the HVS runs our lists,
/// at the vertical blank, with no error bit or refusal).
fn confirmMaybe() void {
    if (state() != .flipped or first_shown_ms == 0) return;
    const pending = if (fake_mode) flip_fake.pending != null else flip_real.pending != null;
    if (pending or ptrMode() == .trying) return;
    const since = usys.nowMs() -| first_shown_ms;
    if (since < confirm_ms) return;
    const px = showingPx() orelse return;
    if (deep_allowed and px != .xrgb8888 and since < confirm_deep_wait_ms) return;
    confirmed = true;
    const flips = if (fake_mode) flip_fake.taken_total else flip_real.taken_total;
    if (clearMarker()) {
        notef("hvs: confirmed: flips running {d} s at {s}, {d} taken, {d} vertical blanks, no error bit, {d} refusals; {s} removed", .{ since / 1000, @tagName(px), flips, vb.total, confSeen(), mk_path });
    } else warnf("hvs: confirmed, but {s} could not be removed: the next boot starts no display driver until it is (rm {s})", .{ mk_path, mk_path });
}

/// What a standing decline or revert means for the next boots: the
/// marker there (the next boot starts no display driver) or not.
fn nextBoots() []const u8 {
    return if (marker_present)
        "The next boots will too, until state/display/unconfirmed.msh is removed (rm state/display/unconfirmed.msh at the machine's shell)."
    else
        "The next boot tries the display driver again.";
}

/// Told to the administrators (a machine notice), once a boot: the
/// standing display is not in use, why, and what the next boots do.
fn standingNotice(title: []const u8, why: []const u8) void {
    if (hub_end.chan == 0) return;
    var body_b: [notice.max_body]u8 = undefined;
    const body = std.fmt.bufPrint(&body_b, "Why: {s}. This boot shows the firmware's display. {s} The log's hvs: lines say more.", .{ why, nextBoots() }) catch "This boot shows the firmware's display; the log's hvs: lines say why.";
    const spec: notice.Spec = .{ .title = title, .body = body, .icon = "monitor", .key = "hvs-standing", .urgency = .normal };
    switch (hubclient.post(&hub_end, spec, .admins)) {
        .seq => sayf("hvs: said so to the administrators (a machine notice)", .{}),
        else => warnf("hvs: the notice hub did not take the notice", .{}),
    }
}

fn flipWhyText(why: u64) []const u8 {
    const w = std.enums.fromInt(shared.FlipWhy, why) orelse return "it declined";
    return switch (w) {
        .marked => "the last start never confirmed its picture",
        .not_adopted => "the firmware's display pipeline is not the one it adopts",
        .no_buffers => "its buffers could not be had",
        .no_marker => "its marker could not be written to state/display",
        .bad_state => "it was asked out of order",
        .readback => "its display lists did not read back as written",
        .foreign => "list memory it does not own changed as it wrote its first list",
        .not_confined => "the display controller's reads could not be confined by iommu@5200",
        .no_vblank => "the display's vertical blank interrupt was not to be had",
    };
}

/// A standing attach declined (nothing shown changed, or the IOMMU was
/// switched on: the log said which, and whether the marker stays).
fn standingDeclined(why: u64) void {
    if (standing_end_said) return;
    standing_end_said = true;
    warnf("hvs: STANDING DISPLAY NOT IN USE ({s}); the firmware's picture stays for this boot; {s} {s}", .{ flipWhyText(why), mk_path, if (marker_present) "stays: the next boot starts no display driver" else "is not there: the next boot tries again" });
    if (why != @intFromEnum(shared.FlipWhy.marked)) standingNotice("The display driver is not in use", flipWhyText(why));
}

/// A standing revert (the firmware's list is back): the marker removed
/// when nothing shown was changed and the IOMMU never asked, kept when
/// the flips were never confirmed, gone already once they were; said,
/// and told to the administrators (but when the compositor went away:
/// a shutdown, or its failure, which init tells).
fn standingReverted(why: hvs.Doubt) void {
    if (standing_end_said) return;
    standing_end_said = true;
    if (!confirmed and marker_present and untouched() and !confAsked()) _ = clearMarker();
    if (why == .client_gone) {
        notef("hvs: the compositor went away; the firmware's picture is back", .{});
    } else warnf("hvs: STANDING DISPLAY REVERTED ({s}): the firmware's picture is back for this boot", .{why.text()});
    if (!confirmed) warnf("hvs: the flips were never confirmed; {s} {s}", .{ mk_path, if (marker_present) "stays: the next boot starts no display driver until it is removed" else "is removed: nothing shown was changed" });
    if (why != .client_gone) standingNotice("The display driver put the firmware's picture back", why.text());
}

fn standingSummary(force: bool, now: u64, span: u64) void {
    if (!force and span < standing_summary_ms) return;
    const st = if (fake_mode) &flip_fake.stats else &flip_real.stats;
    // With the interrupt's sleep: how long it slept (the spell under way
    // counted to now).
    var slept_b: [96]u8 = undefined;
    const slept: []const u8 = if (sleep_mode) blk: {
        const cur = if (vb.asleep) now -| vb_slept_at else 0;
        const ms = sstats.slept_ms +| cur;
        if (vb.asleep) {
            sstats.slept_ms = 0;
            vb_slept_at = now;
        }
        break :blk std.fmt.bufPrint(&slept_b, "; the vertical blank's interrupt asleep {d} s of them, in {d} spells", .{ ms / 1000, sstats.spells }) catch "";
    } else "";
    notef("hvs: running: {d} flips and {d} pointer moves in {d} s; {d} vertical blanks ({d} missed); {d} refusals since iommu@5200 was switched on; the pointer's plane {s}{s}", .{ st.flips, st.ptr_moves, span / 1000, vb.s.irqs, vb.s.missed, confSeen(), @tagName(ptrMode()), slept });
    if (sleep_mode) sstats = .{};
    st.* = .{};
    vb.s = .{};
    _ = wstat_samples.swap(0, .monotonic);
    stats_since_ms = now;
}

fn noticeMarked() void {
    if (hub_end.chan == 0) return;
    const spec: notice.Spec = if (standing) .{
        .title = "The display driver was not started",
        .body = "The last boot's display driver never confirmed its picture (state/display/unconfirmed.msh is there), so this one touched nothing and the firmware's display is in use. To use the display driver again: rm state/display/unconfirmed.msh at the machine's shell.",
        .icon = "monitor",
        .key = "hvs-marked",
        .urgency = .normal,
    } else .{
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
        warnf("hvs: not tried: the marker of an earlier start is there ({s}); the firmware's picture stays", .{mk_path});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.marked) } };
    }
    if (adopted) return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.bad_state) } };
    if (vblank_refused) |why| {
        warnf("hvs: not tried: the vertical blank is not to be had ({s}, said at start); the firmware's picture stays", .{why});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.no_vblank) } };
    }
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
        if (model_bypass) {
            fake.m.dma.bypass = true;
            sayf("hvs: (model) its IOMMU is not in the HVS's path: switched on and granting as asked, but the HVS's reads go to memory as addressed and nothing is refused", .{});
        }
        if (model_lead) {
            fake.m.fault.latch_lead_ms = 4;
            sayf("hvs: (model) the HVS takes lptrs 4 ms before the pixel valve's interrupt: a flip written in between is taken a frame later", .{});
        }
        if (model_wake_silent) {
            fake.m.fault.silent_at_wake = true;
            sayf("hvs: (model) the pixel valve falls silent the first time its interrupt is woken from sleep", .{});
        }
        if (model_glitch) {
            fake.m.fault.glitch = .{ .every = 500 };
            sayf("hvs: (model) one list memory read in 500 comes back wrong (20000000, 80000000, 6000c007, 6000c004 or another word), as the board's did", .{});
        }
    }
    const snap = (if (fake_mode) hvs.snapshot(&fake, &mem) else hvs.snapshot(&mmio, &mem)) orelse {
        const v = if (fake_mode) fake.m.rd(hvs.r_version) else mmio.rd(hvs.r_version);
        warnf("hvs: version {x:0>8}: not a stepping this knows; nothing is touched", .{v});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
    };
    sayf("hvs: step 1, adopt: version {x:0>8} cxm {d} handle_error {x} bad {x}/{x}/{x}/{x}", .{ snap.version, snap.cxm, snap.errors.handle_error, snap.errors.bad[0], snap.errors.bad[1], snap.errors.bad[2], snap.errors.bad[3] });
    // Each list memory word was read until three spaced reads in a row
    // agreed: a misread is not adopted (two back-to-back reads agreed
    // on one on the board, 2026-12-12).
    if (snap.late != 0 or snap.unsettled != 0) {
        var at_buf: [40]u8 = undefined;
        const at_text: []const u8 = if (snap.unsettled != 0) std.fmt.bufPrint(&at_buf, " (the first at word {d})", .{snap.unsettled_at}) catch "" else "";
        sayf("hvs: step 1: list memory read until {d} spaced reads in a row agreed: {d} words not on their first {d} reads (misreads), {d} never in {d} reads{s}", .{ hvs.settle_agree, snap.late, hvs.settle_agree, snap.unsettled, hvs.settle_max, at_text });
    }
    for (0..hvs.channels) |ci| {
        const cw = snap.ch[ci];
        sayf("hvs: channel {d}: ctrl0={x:0>8} ctrl1={x:0>8} lptrs={x:0>8} status={x:0>8} dl={x:0>8}", .{ ci, cw.ctrl0, cw.ctrl1, cw.lptrs, cw.status, cw.dl });
    }
    const a0 = switch (hvs.adopt(snap, &mem, scr)) {
        .ok => |a| a,
        .no => |w| {
            warnf("hvs: NOT ADOPTED: {s}; nothing was written, the firmware's picture stays", .{w.text()});
            return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
        },
    };
    // The adopted list read again: a word adopted from a misread is
    // corrected (every later read agrees on its true value); a list
    // whose reads keep changing is declined.
    const a = switch (if (fake_mode) hvs.confirm(&fake.m, snap, &mem, scr, a0) else hvs.confirm(&mmio, snap, &mem, scr, a0)) {
        .ok => |c| blk: {
            if (c.corrected != 0) sayf("hvs: step 1: {d} words adopted from a misread, corrected: the first, word {d}, was read {x:0>8} and is {x:0>8} (on all {d} reads since)", .{ c.corrected, c.first, c.was, c.is, hvs.verify_reads });
            break :blk c.a;
        },
        .no => |w| {
            warnf("hvs: NOT ADOPTED: {s}; nothing was written, the firmware's picture stays", .{w.text()});
            return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
        },
    };
    sayf("hvs: adopted channel {d}: list at word {d} (a {d}-word plane, then {d} disabled slots, END at word {d}); pointer 0 {x:0>8}; our lists end with END, as vc4's do", .{ a.channel, a.head, a.n, a.skipped, a.list_end, a.words[a.ptr_at] });
    notef("hvs: adopted the firmware's pipeline: channel {d}, plane {s} {d}x{d} at {x}, {d} bytes a row", .{ a.channel, hvs.formatName(a.plane.format), a.plane.src_w, a.plane.src_h, a.plane.addr, a.plane.pitch });
    const base = hvs.freeSpace(snap, &mem, hvs.lists_words) orelse {
        warnf("hvs: NOT ADOPTED: the list memory from word {d} is in use; nothing was written", .{hvs.lists_from});
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
    };

    // The hvsrefuse trial: the probe's buffer, made before the ask so
    // the kernel never grants it.
    if (probe_mode and !probeBuffer()) return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.no_buffers) } };

    // The hvsiommu trial: the HVS's reads confined before anything is
    // had or written (the marker first).
    if (confine_mode and !confineFirst(a, scr)) return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_confined) } };

    // Step 2: the buffers. Sized for 32 bits a pixel when that step is
    // allowed (either format fits), else for 16.
    const bpp: u64 = if (deep_allowed) 4 else 2;
    const pages = (@as(u64, scr.w) * scr.h * bpp + 4095) / 4096;
    for (0..2) |i| {
        if (fake_mode) {
            const s = usys.shmCreate(pages);
            if (s.err != .ok) return noBuffers(pages);
            bufs[i] = .{ .shm = s.data[0], .dev = 0x2a00_0000 + i * 0x0100_0000, .pages = pages };
            if (!fakeGrant(bufs[i].dev, pages)) return noBuffers(pages);
        } else {
            const d = usys.dmaShm(hvs_dev, pages);
            if (d.err != .ok) return noBuffers(pages);
            bufs[i] = .{ .shm = d.data[0], .dev = d.data[1], .pages = pages };
        }
        sayf("hvs: step 2, buffer {d}: {d} pages {s} {x}, held until this driver ends", .{ i, pages, if (fake_mode) "of shared memory, which the model calls" else "physically contiguous and uncached, at", bufs[i].dev });
        if (bufs[i].dev + pages * 4096 > hvs.addr_limit) return noBuffers(pages);
    }
    // The pointer's two images (stage 3): small, and optional: without
    // them the lists carry no pointer element and the compositor draws
    // the pointer as before.
    const ppages = (hvs.ptr_image_bytes + 4095) / 4096;
    for (0..2) |i| {
        if (fake_mode) {
            const s = usys.shmCreate(ppages);
            if (s.err != .ok) break;
            ptr_bufs[i] = .{ .shm = s.data[0], .dev = 0x2c00_0000 + i * 0x0001_0000, .pages = ppages };
            if (!fakeGrant(ptr_bufs[i].dev, ppages)) break;
            const mp = usys.shmMap(s.data[0]);
            if (mp.err == .ok) {
                fake_img_va[i] = mp.data[0];
                fake.m.bind(ptr_bufs[i].dev, @as([*]const u8, @ptrFromInt(mp.data[0]))[0..hvs.ptr_image_bytes]);
            }
        } else {
            const d = usys.dmaShm(hvs_dev, ppages);
            if (d.err != .ok or d.data[1] + ppages * 4096 > hvs.addr_limit) break;
            ptr_bufs[i] = .{ .shm = d.data[0], .dev = d.data[1], .pages = ppages };
        }
    }
    if (ptr_bufs[1].shm == 0) {
        ptr_bufs = .{ .{}, .{} };
        warnf("hvs: no memory for the pointer's two images; the compositor draws the pointer on this boot", .{});
    } else sayf("hvs: the pointer's images: {d} pages each at {x} and {x}, a 64x64 ARGB plane in every list", .{ ppages, ptr_bufs[0].dev, ptr_bufs[1].dev });
    if (fake_mode) for (0..2) |i| {
        // The model composes the screen's pixels from these too.
        const mp = usys.shmMap(bufs[i].shm);
        if (mp.err == .ok) fake.m.bind(bufs[i].dev, @as([*]const u8, @ptrFromInt(mp.data[0]))[0 .. bufs[i].pages * 4096]);
    };
    if (confOn()) {
        const conf_say = "hvs: DMA confined by iommu@5200 (at this driver's ask): the HVS may read only the firmware's buffer at {x}, buffers {x} and {x}, pointer images {x} and {x}, each granted read-only";
        if (standing) notef(conf_say, .{ adoptedPlane(a), bufs[0].dev, bufs[1].dev, ptr_bufs[0].dev, ptr_bufs[1].dev }) else warnf(conf_say, .{ adoptedPlane(a), bufs[0].dev, bufs[1].dev, ptr_bufs[0].dev, ptr_bufs[1].dev });
        sayf("hvs: each grant {s}", .{if (fake_mode) "on the model's IOMMU" else "in the kernel's iommu: lines"});
        sayf("hvs: a refusal by iommu@5200 reverts the try and switches it back off", .{});
        if (!fake_mode) sayf("hvs: that the HVS's reads go through iommu@5200 at all is the devicetree's word (the hvs node's iommus); none of them is expected to be refused, and only a refusal would show it on the board", .{});
    } else if (!fake_mode) {
        warnf("hvs: DMA not confined by an IOMMU on this boot: iommu@5200 is left as the firmware left it (not translating); the hvsiommu trial (try=hvsiommu) confines it", .{});
    }
    if (!fake_mode) {
        const list_say = "hvs: the display list, written by this driver alone, is what directs the HVS: it names the firmware's buffer, these two and the pointer's two images only, and the HVS only reads them";
        if (standing) sayf(list_say, .{}) else warnf(list_say, .{});
    }

    // The marker, before the first write.
    if (!marker_written) {
        if (!writeMarker()) {
            warnf("hvs: NOT TRIED: the {s} could not be written to state/display; nothing was written to the controller", .{mk_word});
            return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.no_marker) } };
        }
        marker_written = true;
        markerWrittenSay();
    }

    // The vertical blank, before any list: by the pixel valve's
    // interrupt, tried against the HVS's frame counter (or polled, when
    // the unit says so).
    if (vblankFirst(a) != null) return noVblank();

    // Step 3's first half: our lists, in free list memory.
    if (fake_mode) {
        flip_fake = hvs.Flipper(Fake).init(&fake, a, base);
        if (ptr_bufs[0].shm != 0) flip_fake.setPointer(ptr_bufs[0].dev, ptr_bufs[1].dev, scr.w, scr.h);
        if (model_strays) {
            // As the board's second trial saw: after the first flip, a
            // b0b0b0b0 word of the list shown next made 20000000 and its
            // context word 00008000, and an END into the shown list.
            const next_slot: u32 = if (deep_allowed) 3 else 2;
            fake.m.addStray(.{ .word = base + next_slot * hvs.list_slot + 20, .value = 0x20000000, .after_flip = 0 });
            fake.m.addStray(.{ .word = base + next_slot * hvs.list_slot + a.ctx_at, .value = 0x00008000, .after_flip = 0 });
            fake.m.addStray(.{ .word = base + 30, .value = hvs.ctl0_end, .after_flip = 0 });
            sayf("hvs: (model) after the first flip something else writes words {d}, {d} (a context word) and {d} (the shown list)", .{ base + next_slot * hvs.list_slot + 20, base + next_slot * hvs.list_slot + a.ctx_at, base + 30 });
        }
    } else {
        flip_real = hvs.Flipper(Mmio).init(&mmio, a, base);
        if (ptr_bufs[0].shm != 0) flip_real.setPointer(ptr_bufs[0].dev, ptr_bufs[1].dev, scr.w, scr.h);
    }
    if (fake_mode) flip_fake.vblank_mode = vblank_on else flip_real.vblank_mode = vblank_on;
    adopted = true;
    adopted_a = a;
    adopted_base = base;
    scr_w = scr.w;
    scr_h = scr.h;
    if (handover and !handOver(a, base, snap)) {
        revert(.handover);
        return .{ .failed = .{ .why = @intFromEnum(shared.FlipWhy.not_adopted) } };
    }
    // Every list is verified whole (lib/hvs.zig, `install`). One that
    // is not usable ends the try, but not before one more list, when
    // that one was a burst: the next is written a word at a time, and
    // its outcome says whether the way of writing is what failed.
    const slots = [_]struct { buf: u1, px: hvs.Pixels }{
        .{ .buf = 0, .px = .rgb565 }, .{ .buf = 0, .px = .xrgb8888 },
        .{ .buf = 1, .px = .rgb565 }, .{ .buf = 1, .px = .xrgb8888 },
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
    // The interrupts while the lists were written waited (the line held
    // until handled): not frames missed by the flips. Counted from here.
    if (vblank_on) {
        vb.s = .{};
        vbResync();
        vb_used_ms = usys.nowMs();
        if (clock_mode) notef("hvs: the frame clock is offered to the compositor (a present timed to the frame: the hvslate trial)", .{});
        if (sleep_mode) notef("hvs: the vertical blank's interrupt sleeps after {d} ms with nothing asked, once the flips are {s}", .{ hvs.vblank_idle_ms, if (standing) "confirmed" else "shown" });
    }
    return .{ .adopted = .{ .w = scr.w, .h = scr.h, .flags = @as(u64, @intFromBool(deep_allowed)) | (@as(u64, @intFromBool(standing)) << 1) } };
}

// ------------------------------------------------------------ the hand-over

const HandClock = struct { id: u64, name: []const u8 };
/// The display's clocks, by the firmware's numbers (raspberrypi-
/// firmware.h; the tree gives the HVS core and disp, each HDMI encoder
/// m2mc as "hdmi" and pixel-bvb as "bvb"). Linux holds core, pixel and
/// pixel-bvb from the firmware clock driver's start (CLK_IS_CRITICAL),
/// so before vc4 sends DISPLAY_DONE; disp comes with the HVS's bind and
/// m2mc with the encoder's, both after it. Here all five come first:
/// vc4 sets the whole pipeline up again after DISPLAY_DONE and this
/// driver does not, so every clock the running pipeline uses is claimed
/// before the firmware is told it may stop.
const hand_clocks = [_]HandClock{
    .{ .id = 4, .name = "core" },
    .{ .id = 9, .name = "pixel" },
    .{ .id = 14, .name = "pixel-bvb" },
    .{ .id = 13, .name = "m2mc" },
    .{ .id = 16, .name = "disp" },
};

fn fwCall(req: shared.FwReq) ?shared.FwResp {
    return switch (usys.callTyped(shared.FwReq, shared.FwResp, fw, req, 0)) {
        .ok => |r| r,
        .err => null,
    };
}

/// The `hvsown` trial's first step, before any list is written: the
/// clocks, then NOTIFY_DISPLAY_DONE, each said and committed first; the
/// list memory watched a second either side; then the pipeline read
/// again and held to what was adopted. False: stop (said why).
fn handOver(a: hvs.Adopted, base: u32, first: hvs.Snapshot) bool {
    warnf("hvs: HAND-OVER (the hvsown trial): before any list is written, the display's clocks are marked as this system's and the firmware is told NOTIFY_DISPLAY_DONE, as Linux's vc4 does before it takes the display", .{});
    warnf("hvs: what is at stake: after DISPLAY_DONE the firmware's display driver may no longer keep its list, the pixel valve or the HDMI encoder, and this driver sets none of them up", .{});
    warnf("hvs: a revert then points lptrs back at the firmware's list as it then stands", .{});
    warnf("hvs: if the screen goes black from here on, power off and on: the next boot is the firmware's. Once DISPLAY_DONE is sent the trying marker stays, whatever follows", .{});
    if (fake_mode) {
        sayf("hvs: (model) there is no firmware here; the hand-over is not made", .{});
        return true;
    }
    if (fw == 0) {
        warnf("hvs: HAND-OVER not made: not given the firmware's driver's control endpoint (the unit's {{ tag: firmware, control: true }}); nothing was written", .{});
        return false;
    }
    var before_once: u32 = 0;
    var after_once: u32 = 0;
    const before = watchFor(a, base, 1000, "hvs: hand-over, the second before: watch", &before_once);
    for (hand_clocks) |c| {
        const now: u64 = if (fwCall(.{ .clock = .{ .id = c.id } })) |r| switch (r) {
            .clock => |k| k.state,
            else => 0xff,
        } else 0xff;
        mmio.mark("hvs: hand-over step: clock {d} ({s}) on, through the firmware's driver; its state now {x} (bit 0 on; ff not answered)", .{ c.id, c.name, now });
        const r = fwCall(.{ .display_clock_on = .{ .id = c.id } }) orelse shared.FwResp.failed;
        switch (r) {
            .switched => |x| sayf("hvs: clock {d} ({s}): state {x} -> {x}, the firmware answered {x}", .{ c.id, c.name, x.before, x.after, x.answer }),
            else => {
                warnf("hvs: HAND-OVER stopped: the firmware's driver did not set clock {d} ({s}); DISPLAY_DONE is not sent and no list is written", .{ c.id, c.name });
                return false;
            },
        }
    }
    mmio.mark("hvs: HAND-OVER: NOTIFY_DISPLAY_DONE next. From here the trying marker stays whatever happens; if the screen goes black, power off and on", .{});
    handed_over = true;
    switch (fwCall(.display_done) orelse shared.FwResp.failed) {
        .done => |x| warnf("hvs: NOTIFY_DISPLAY_DONE sent: the firmware answered status {x:0>8}, tag {x:0>8}", .{ x.status, x.tag }),
        else => warnf("hvs: NOTIFY_DISPLAY_DONE: not answered or refused (said by the firmware's driver); counted as sent, the marker stays", .{}),
    }
    const after = watchFor(a, base, 1000, "hvs: hand-over, the second after: watch", &after_once);
    sayf("hvs: hand-over: list memory written outside the context words: {d} changes in the second before DISPLAY_DONE, {d} in the second after: {s}", .{ before, after, if (before == 0 and after == 0) "none in either (a second may be too short to see them; the trial's watch follows the first flip)" else if (after == 0) "they stopped" else "they did not stop" });
    sayf("hvs: hand-over: besides, reads that came back different once and then as before (transient reads, not writes): {d} in the second before, {d} in the second after", .{ before_once, after_once });
    // The pipeline still the one adopted?
    const snap = hvs.snapshot(&mmio, &wbuf[0]) orelse return false;
    const was = first.ch[a.channel];
    const now = snap.ch[a.channel];
    const ch = hvs.channel(now.ctrl0, now.ctrl1, now.status, now.lptrs, now.dl);
    var differ: u32 = 0;
    // Each word held to its adopted value by spaced reads (a misread in
    // the snapshot is not a difference).
    for (0..a.n + 1) |i| {
        if (i == a.ctx_at) continue;
        const want = if (i == a.n) a.term else a.words[i];
        if (!hvs.readVerify(&mmio, hvs.memOffOf(a.head + i), want).ok) differ += 1;
    }
    sayf("hvs: after the hand-over: channel {d} ctrl0={x:0>8} lptrs={x:0>8} status={x:0>8} dl={x:0>8}; {d} words of the firmware's list differ from adoption (the context word left out); handle_error {x}", .{ a.channel, now.ctrl0, now.lptrs, now.status, now.dl, differ, snap.errors.handle_error });
    if (now.ctrl0 != was.ctrl0 or now.lptrs != was.lptrs or !ch.running() or ch.active != a.head or differ != 0 or !snap.errors.eql(a.errors)) {
        warnf("hvs: the pipeline is not the one adopted after DISPLAY_DONE; no list is written on this boot", .{});
        return false;
    }
    sayf("hvs: hand-over done: channel {d} still runs the firmware's list at word {d} as adopted, no error bits; the lists are written next", .{ a.channel, a.head });
    return true;
}

fn adoptedPlane(a: hvs.Adopted) u64 {
    return a.plane.addr;
}

/// The hvsiommu trial's first step, after adoption and before anything
/// is had or written: the firmware's plane held to the frame buffer
/// device's range (what the kernel grants), the marker, then the ask.
/// False: stop (said why).
fn confineFirst(a: hvs.Adopted, scr: hvs.Screen) bool {
    var fb: u64 = scr.addr;
    var fb_len: u64 = @as(u64, scr.pitch) * scr.h;
    if (!fake_mode) {
        if (fb_dev == 0) {
            warnf("hvs: NOT TRIED: not given the firmware frame buffer's device (the unit's device: framebuffer), which is what names it to the kernel for its grant; nothing was written", .{});
            return false;
        }
        const info = usys.deviceInfo(fb_dev);
        if (info.err != .ok or info.data[2] == 0) {
            warnf("hvs: NOT TRIED: the frame buffer's device could not be read; nothing was written", .{});
            return false;
        }
        fb = info.data[3];
        fb_len = info.data[2];
    }
    const plane_len = @as(u64, a.plane.pitch) * a.plane.src_h;
    if (a.plane.addr < fb or a.plane.addr + plane_len > fb + fb_len) {
        warnf("hvs: NOT TRIED: the firmware's plane reads {x}+{d}, which is not inside the frame buffer device's {x}+{d} that would be granted; nothing was written", .{ a.plane.addr, plane_len, fb, fb_len });
        return false;
    }
    if (fake_mode) fdma = .{ .md = .{ .m = &fake.m, .fb = fb, .fb_len = fb_len } };
    if (!writeMarker()) {
        warnf("hvs: NOT TRIED: the {s} could not be written to state/display; iommu@5200 was not touched and nothing was written to the controller", .{mk_word});
        return false;
    }
    marker_written = true;
    markerWrittenSay();
    // Two lines: as one it was past the log's 256 bytes ("a line too
    // long to log" on the board, 2026-12-12).
    if (!standing) warnf("hvs: if the screen goes wrong from here, power off and on: the next boot is the firmware's, and this try's marker stays", .{});
    const say = "hvs: CONFINE (the hvsiommu trial): iommu@5200 is switched on next, the firmware's frame buffer {x}+{d} granted read-only first (the plane reads {x}+{d})";
    if (fake_mode) fake.mark(say, .{ fb, fb_len, a.plane.addr, plane_len }) else mmio.mark(say, .{ fb, fb_len, a.plane.addr, plane_len });
    const got = if (fake_mode) conf_fake.begin(fb, fb_len) else conf_real.begin(fb, fb_len);
    switch (got) {
        .on => return true,
        .not_switched => {
            if (clearMarker()) {
                warnf("hvs: the {s} is removed: iommu@5200 was not switched on and nothing was written", .{mk_word});
            } else warnf("hvs: iommu@5200 was not switched on and nothing was written, but the {s} could not be removed; remove {s} to try again", .{ mk_word, mk_path });
            return false;
        },
        .refused => {
            warnf("hvs: NOT TRIED: confinement was refused by the HVS's own reads (above); the {s} stays, since what the HVS could read was changed for a moment", .{mk_word});
            return false;
        },
    }
}

/// The refusal probe's buffer (the hvsrefuse trial), before the ask:
/// `hvs.probe.pages` of `dma_shm`, which the kernel grants only while
/// the HVS is confined, so this one never; filled with the probe's
/// pattern and held until this driver ends. False: not had (said;
/// nothing was written, the marker not yet).
fn probeBuffer() bool {
    const pages = hvs.probe.pages;
    if (fake_mode) {
        const s = usys.shmCreate(pages);
        if (s.err != .ok) return probeNoBuffer();
        probe_buf = .{ .shm = s.data[0], .dev = 0x2d00_0000, .pages = pages };
    } else {
        // Translating already (another ask on this boot) would mean the
        // buffer is granted as it is made, and the probe would prove
        // nothing: said, and not tried.
        const r = usys.dmaRefused(hvs_dev);
        if (r.err == .ok and r.data[2] != 0) {
            warnf("hvs: NOT TRIED: iommu@5200 is translating already, so the refusal probe's buffer would be granted as it is made; nothing was written", .{});
            return false;
        }
        const d = usys.dmaShm(hvs_dev, pages);
        if (d.err != .ok) return probeNoBuffer();
        probe_buf = .{ .shm = d.data[0], .dev = d.data[1], .pages = pages };
        if (probe_buf.dev + pages * 4096 > hvs.addr_limit) return probeNoBuffer();
    }
    const mp = usys.shmMap(probe_buf.shm);
    if (mp.err != .ok) return probeNoBuffer();
    const img = @as([*]u8, @ptrFromInt(mp.data[0]))[0..hvs.probe.bytes];
    hvs.probe.fill(img);
    if (fake_mode) fake.m.bind(probe_buf.dev, img);
    const reach: u64 = 4 << 30;
    sayf("hvs: refusal probe: its buffer, made before iommu@5200 is switched on and so never granted: {d} pages at {x}{s}, a magenta-and-green checkerboard, held until this driver ends", .{ pages, probe_buf.dev, if (probe_buf.dev + pages * 4096 <= reach) " (inside the IOMMU table's 4 GiB reach: a read is refused as no grant)" else " (past the IOMMU table's 4 GiB reach: a read is refused as past the cap)" });
    return true;
}

fn probeNoBuffer() bool {
    warnf("hvs: NOT TRIED: the refusal probe's buffer ({d} pages) could not be had; iommu@5200 was not touched and nothing was written", .{hvs.probe.pages});
    return false;
}

/// The pointer's plane as the flipper has it.
fn ptrMode() hvs.Flipper(Fake).PtrMode {
    return if (fake_mode) flip_fake.ptr_mode else @enumFromInt(@intFromEnum(flip_real.ptr_mode));
}

/// Whether the refusal probe runs now (from the tick): the trial
/// confined and flipping by the vertical blank, no flip pending, the
/// picture settled, and the pointer's plane running (or, after a while,
/// at least not given up). Said once when it cannot run at all.
fn probeDue() bool {
    if (!probe_mode or probe_done or state() != .flipped or first_shown_ms == 0) return false;
    if (!confOn() or !vblank_on) {
        probe_done = true;
        warnf("hvs: refusal probe: NOT TRIED: {s}; the try goes on, its confinement not shown", .{if (!confOn()) "iommu@5200 is not on" else "the flips are not clocked by the vertical blank"});
        return false;
    }
    const pending = if (fake_mode) flip_fake.pending != null else flip_real.pending != null;
    if (pending) return false;
    const since = usys.nowMs() -| first_shown_ms;
    if (since < hvs.probe.delay_ms) return false;
    switch (ptrMode()) {
        .on => return true,
        .hidden => return since >= hvs.probe.hidden_ms,
        .trying => return false,
        .none, .failed => {
            probe_done = true;
            warnf("hvs: refusal probe: NOT TRIED: the pointer's plane is not to be had on this boot ({s}); the try goes on as an ordinary hvsiommu trial, its confinement not shown", .{@tagName(ptrMode())});
            return false;
        },
    }
}

/// The probe, then what comes of it: an explained outcome carries on as
/// an ordinary confined trial (its refusals taken as seen); anything
/// unexplained reverts as the hvsiommu trial does.
fn runProbe() void {
    probe_done = true;
    probing = true;
    var clock: ProbeClock = .{};
    const t = if (fake_mode)
        hvs.RefusalProbe(Fake, FakeDma).run(&flip_fake, &conf_fake, &clock, probe_buf.dev, hvs.probe.bytes)
    else
        hvs.RefusalProbe(Mmio, KernelDma).run(&flip_real, &conf_real, &clock, probe_buf.dev, hvs.probe.bytes);
    probing = false;
    // The frames the probe waited through are not vertical blanks missed.
    vbResync();
    {
        var line: [usys.log_line_max]u8 = undefined;
        var w: std.Io.Writer = .fixed(&line);
        t.write(&w);
        _ = usys.warn(glog, w.buffered());
    }
    if (t.errs_seen) warnf("hvs: refusal probe: the HVS's error registers left their adopted values meanwhile, {s}", .{if (t.errs_clear) "and came back by the end (an aborted read may set them)" else "and did NOT come back"});
    if (t.after != 0) warnf("hvs: refusal probe: refused after the put-back, the last near {x}", .{t.after_last});
    const said = t.verdict();
    const refusals = t.before + t.during + t.after;
    const why: ?hvs.Doubt = if (t.lost)
        .vblank_lost
    else if (t.written and !t.back)
        .not_taken
    else if (!t.errs_clear)
        .errors
    else if (said.v == .inconclusive and refusals != 0)
        .dma_refused
    else if (t.written and !t.taken)
        .not_taken
    else if (!t.written and !t.no_count)
        .readback
    else
        null;
    if (why) |d| {
        warnf("hvs: refusal probe: the try ends ({s}): the firmware's picture comes back{s}", .{ d.text(), if (d == .dma_refused) " and iommu@5200 is switched back off" else "" });
        revert(d);
        return;
    }
    if (fake_mode) conf_fake.seen = t.count_end else conf_real.seen = t.count_end;
    probe_counted = t.during;
    if (t.during == 0) {
        sayf("hvs: refusal probe: done, the pointer's plane back at its image; the try carries on as an ordinary hvsiommu trial (nothing was refused), its confinement not shown", .{});
    } else sayf("hvs: refusal probe: done, the pointer's plane back at its image; the try carries on as an ordinary hvsiommu trial ({d} refusal(s), all the probe's, taken as seen)", .{t.during});
}

fn noBuffers(pages: u64) shared.FlipResp {
    warnf("hvs: NOT TRIED: two buffers of {d} pages each could not be had; nothing was written", .{pages});
    if (confAsked()) warnf("hvs: iommu@5200 stays on, the firmware's frame buffer granted for the boot; the {s} stays", .{mk_word});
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

/// The tick's notification: the watch, the periodic list check and the
/// costs' line, every 100 ms.
var bell: u64 = 0;

const Out = hvs.Flipper(Fake).Outcome;

fn outOf(o: anytype) Out {
    return @enumFromInt(@intFromEnum(o));
}

/// The buffer the driver last saw taken (`showing`), for `shown`.
fn shownResp() shared.FlipResp {
    const s = if (fake_mode) flip_fake.showing else if (flip_real.showing) |x| hvs.Flipper(Fake).Showing{ .buf = x.buf, .px = x.px } else null;
    const v = s orelse return .{ .reverted = .{ .why = 0 } };
    const on = if (fake_mode) flip_fake.ptr_mode == .on else flip_real.ptr_mode == .on;
    return .{ .shown = .{ .index = v.buf, .px = @intFromEnum(v.px), .ptr = @intFromBool(on) } };
}

/// The pointer moved, changed or was shown or hidden (`FlipReq.pointer`).
fn pointerReq(x: u64, y: u64, flags: u64) shared.FlipResp {
    if (!adopted) return .refused;
    const p: hvs.Pointer = .{
        .x = @truncate(@as(i64, @bitCast(x))),
        .y = @truncate(@as(i64, @bitCast(y))),
        .image = @intCast(flags & 1),
        .shown = flags & 2 != 0,
    };
    const later = flags & 4 != 0;
    vbUse(.ptr);
    if (state() == .reverted) return .{ .reverted = .{ .why = 0 } };
    const out = if (fake_mode)
        (if (later) flip_fake.pointerWithFlip(p) else flip_fake.pointer(p))
    else
        outOf(if (later) flip_real.pointerWithFlip(p) else flip_real.pointer(p));
    afterOutcome();
    if (out == .reverted) noteReverted();
    return respOf(out, 0, 0);
}

/// On the model: the pointer's pixels as the model composes them, held
/// to its image (the first opaque pixel of the image the compositor
/// drew, where the list says the pointer is). Counted; the first few
/// and any wrong one said.
fn checkModelPointer() void {
    if (probing) return;
    if (!fake_mode or flip_fake.ptr_mode != .on or flip_fake.pending != null or flip_fake.ptr_unsent or flip_fake.state == .reverted) return;
    const p = flip_fake.ptr;
    if (!p.shown) return;
    if (ptr_last_checked) |l| if (std.meta.eql(l, p)) return;
    ptr_last_checked = p;
    const va = fake_img_va[p.image];
    if (va == 0) return;
    const img: [*]const u32 = @ptrFromInt(va);
    var ix: u32 = 0;
    var iy: u32 = 0;
    var found = false;
    // The first opaque pixel with colour in it (the arrow's fill): one
    // the screen under it would not happen to match.
    outer: for (0..hvs.ptr_size) |yy| for (0..hvs.ptr_size) |xx| {
        const v = img[yy * hvs.ptr_size + xx];
        if (v >> 24 == 0xff and v & 0x00ff_ffff != 0) {
            ix = @intCast(xx);
            iy = @intCast(yy);
            found = true;
            break :outer;
        }
    };
    if (!found) return;
    const sx = @as(i64, p.x) + ix;
    const sy = @as(i64, p.y) + iy;
    if (sx < 0 or sy < 0 or sx >= scr_w or sy >= scr_h) return;
    modelLock();
    fake.sync();
    const got = fake.m.pixel(1, @intCast(sx), @intCast(sy));
    const pl = fake.m.pointerShown(1);
    modelUnlock();
    const want = img[iy * hvs.ptr_size + ix] & 0x00ff_ffff;
    ptr_checked += 1;
    const ok = got != null and got.? == want;
    if (!ok) ptr_wrong += 1;
    const clipped = if (pl) |q| q.src_w < hvs.ptr_size or q.src_h < hvs.ptr_size else false;
    if (ptr_checked <= 3 or !ok or clipped) sayf("hvs: (model) the pointer at {d},{d} ({s}, plane {d}x{d} at {d},{d}): image pixel +{d},+{d} composed {x:0>6}, the image's {x:0>6}", .{ p.x, p.y, if (ok) "as drawn" else "WRONG", if (pl) |q| q.src_w else 0, if (pl) |q| q.src_h else 0, if (pl) |q| q.x else 0, if (pl) |q| q.y else 0, ix, iy, got orelse 0, want });
}

fn respOf(o: Out, index: u64, px_word: u64) shared.FlipResp {
    return switch (o) {
        .queued => .{ .queued = .{ .index = index, .px = px_word } },
        .pending => .pending,
        .shown => shownResp(),
        .refused => .refused,
        .reverted => .{ .reverted = .{ .why = 0 } },
    };
}

/// A flip: `lptrs` written, answered at once (`queued`); the compositor
/// asks `settle` for the frame. Since 2026-12-11's jitter round the
/// driver no longer waits a frame inside the call, so the compositor's
/// serve loop goes on handling input meanwhile.
fn flip(index: u64, px_word: u64) shared.FlipResp {
    if (!adopted or index > 1 or px_word > 1) return .refused;
    const px: hvs.Pixels = @enumFromInt(px_word);
    if (px == .xrgb8888 and !deep_allowed) return .refused;
    // The interrupt on (woken, if it slept) before `lptrs` is written:
    // a blank after the write is then seen, whichever comes first.
    vbUse(.flip);
    if (state() == .reverted) return .{ .reverted = .{ .why = 0 } };
    const out = if (fake_mode) flip_fake.flipAsync(@intCast(index), px) else outOf(flip_real.flipAsync(@intCast(index), px));
    afterOutcome();
    if (out == .reverted) noteReverted();
    return respOf(out, index, px_word);
}

/// What the last flip came to (`FlipReq.settle`).
fn settleReq(wait: bool) shared.FlipResp {
    if (!adopted) return .refused;
    const out = if (fake_mode) flip_fake.report(wait) else outOf(flip_real.report(wait));
    afterOutcome();
    if (out == .reverted) noteReverted();
    return respOf(out, 0, 0);
}

/// After any flip's outcome: the trial's watch starts at the first flip
/// shown, and the model's frame counter stops after the flips the drill
/// asked for.
fn afterOutcome() void {
    if (state() == .flipped and first_shown_ms == 0) first_shown_ms = usys.nowMs();
    if (state() == .flipped and !watching and !watch_done and !standing) watchStart();
    checkModelPointer();
    if (fake_mode and stall_after_flips != 0 and !model_stalled and flip_fake.taken_total >= stall_after_flips) {
        model_stalled = true;
        modelLock();
        fake.sync();
        fake.m.fault.stall_after = fake.m.fault.frames;
        modelUnlock();
        sayf("hvs: (model) the frame counter stops now", .{});
    }
}
var model_stalled = false;

/// A revert inside the flipper (a flip not taken, an error bit that did
/// not clear, a list that did not read back): the summary and the
/// marker, as any revert.
fn noteReverted() void {
    if (state() == .reverted) revert(.not_taken);
}

// ------------------------------------------------------------ the watch's thread
//
// The 20 s watch of the whole list memory reads 4096 words a sample; on
// the serve loop's thread it held every flip and every question behind
// it for the length of a sample. It runs on a thread of its own: it only
// reads (the model's accesses are under `model_lock`).

var watch_stack: [32 << 10]u8 align(16) = undefined;
var watch_stop = std.atomic.Value(bool).init(false);
/// The samples' cost, for the costs' line (the thread adds, the tick
/// reads and resets: counts, not a ledger).
var wstat_samples = std.atomic.Value(u32).init(0);
var wstat_us_sum = std.atomic.Value(u64).init(0);
var wstat_us_max = std.atomic.Value(u64).init(0);

fn watchStart() void {
    watchBegin(adopted_a, adopted_base);
    watching = true;
    watch_until = usys.nowMs() + trial_watch_ms;
    if (usys.threadCreate(watchThread, 0, &watch_stack) != .ok) {
        watching = false;
        watch_done = true;
        warnf("hvs: the trial's watch of the list memory could not start (no thread); the flips go on without it", .{});
        return;
    }
    sayf("hvs: watching the whole list memory ({d} words) for {d} s from the first flip shown, a sample every tick ({d} ms), read-only, on a thread of its own", .{ wwords, trial_watch_ms / 1000, usys.tick_ms });
}

fn watchThread(_: u64) callconv(.c) void {
    while (true) {
        const t0 = cycleUs();
        watchStep(adopted_a, trial_watch_prefix);
        const us = cycleUs() -| t0;
        _ = wstat_samples.fetchAdd(1, .monotonic);
        _ = wstat_us_sum.fetchAdd(us, .monotonic);
        if (us > wstat_us_max.load(.monotonic)) wstat_us_max.store(us, .monotonic);
        if (watch_stop.load(.acquire)) {
            watchReport(trial_watch_prefix ++ " (cut short by the revert)");
            break;
        }
        if (usys.nowMs() >= watch_until) {
            watchReport(trial_watch_prefix);
            break;
        }
        usys.sleep(1);
    }
}

var marker_settled = false;
var summary_said = false;

fn summary(comptime when: []const u8) void {
    if (fake_mode) flip_fake.summary(when) else flip_real.summary(when);
}

fn watchEnd() void {
    if (!watching) return;
    watching = false;
    watch_done = true;
    watch_stop.store(true, .release);
}

/// The firmware's list back (lib/hvs.zig, `revert`), and the marker
/// settled once: removed when nothing shown was changed (no `lptrs`
/// write, no memory outside our slots), kept otherwise.
fn revert(why: hvs.Doubt) void {
    if (!adopted) return;
    _ = if (fake_mode) flip_fake.revert(why) else flip_real.revert(why);
    // The compositor told now, not at its next present; the vertical
    // blank given back (nothing is flipped from here).
    ring();
    vbEnd();
    if (why == .dma_refused) {
        if (fake_mode) conf_fake.off("a read was refused during the try") else conf_real.off("a read was refused during the try");
    } else if (confOn() and !summary_said) {
        sayf("hvs: iommu@5200 stays on after the revert: the firmware's list reads the firmware's frame buffer, granted for the boot ({d} refusals since it was switched on)", .{confSeen()});
    }
    if (!summary_said) {
        summary_said = true;
        summary("reverted");
        statsLine(true);
        watchEnd();
    }
    if (standing) return standingReverted(why);
    if (marker_settled) return;
    marker_settled = true;
    if (!untouched() or handed_over or confAsked()) {
        if (confAsked()) warnf("hvs: the trying marker stays: iommu@5200 was switched on at this boot", .{});
        if (foreign()) warnf("hvs: the trying marker stays: list memory this driver does not own was changed (and put back); the next try touches nothing until state/display/trying.msh is removed", .{});
        if (handed_over) warnf("hvs: the trying marker stays: NOTIFY_DISPLAY_DONE was sent on this boot", .{});
        return;
    }
    if (clearMarker()) {
        warnf("hvs: the trying marker is removed: nothing shown was changed (lptrs never written), so a later try=hvs boot may try again", .{});
    } else warnf("hvs: nothing shown was changed, but the trying marker could not be removed; remove state/display/trying.msh to try again", .{});
}

/// The tick: the watch between flips (it also settles a flip the
/// compositor has not asked about), the list shown read back once a
/// second, and the costs' line every few seconds.
fn tick() void {
    if (!adopted or state() == .reverted) return;
    if (confCheck()) |n| {
        warnf("hvs: REFUSED DMA during the try: iommu@5200 refused {d} read(s) by the HVS since the last look, the last near {x} (the kernel's iommu: lines say which grants are nearest)", .{ n.n, n.last });
        revert(.dma_refused);
        return;
    }
    // By interrupt, the vertical blank is how a flip is seen taken: its
    // stopping ends the try (no polling takes its place). Asleep, none
    // is expected; awake, every frame's is, needed or not.
    if (vblank_on and !vb.asleep and usys.nowMs() -| vb.last_ms > hvs.vblank_lost_ms) {
        warnf("hvs: vblank: no interrupt from pixel valve {d} for {d} ms ({d} in all); the try ends", .{ pv_index, usys.nowMs() -| vb.last_ms, vb.total });
        revert(.vblank_lost);
        return;
    }
    // The hvsrefuse trial: the probe, once, when it is due.
    if (probeDue()) return runProbe();
    var d = if (fake_mode) flip_fake.watch() else flip_real.watch();
    afterOutcome();
    if (state() == .reverted) return noteReverted();
    if (d == .none) d = if (fake_mode) flip_fake.checkShown() else flip_real.checkShown();
    if (d != .none) {
        warnf("hvs: the watch saw: {s}", .{d.text()});
        revert(d);
        return;
    }
    if (standing and !confirmed) confirmMaybe();
    vbSleepMaybe();
    statsLine(false);
}

/// The driver's side of what the flips cost, every `stats_every_ms`
/// while flipping (always, in a trial: it is how the owner's log tells
/// a smooth screen from a jittery one).
const stats_every_ms: u64 = 5000;
var stats_since_ms: u64 = 0;

fn statsLine(force: bool) void {
    const now = usys.nowMs();
    if (stats_since_ms == 0) stats_since_ms = now;
    const span = now -| stats_since_ms;
    // Standing: the five-second lines only under `debug=`; one summary
    // at a long interval otherwise (and at a revert, `force`).
    // A trial that stands (the late present, the interrupt's sleep) says
    // them too: it is run to be compared, and `debug=` brings a line a
    // frame from every program that draws, which pushed the boot's own
    // lines out of the owner's terminal (2026-12-14).
    if (standing and !usys.debugOn() and !(clock_mode or sleep_mode)) return standingSummary(force, now, span);
    if (!force and span < stats_every_ms) return;
    const st = if (fake_mode) &flip_fake.stats else &flip_real.stats;
    // The interrupt's sleep and the frame clock, each its own line.
    sleepLine(span);
    clockLine(span);
    if (st.flips == 0 and st.latched == 0 and st.ptr_moves == 0) {
        stats_since_ms = now;
        vb.s = .{};
        return;
    }
    var line: [usys.log_line_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(&line);
    w.writeAll("hvs: flips: ") catch {};
    st.write(&w, span);
    const n = wstat_samples.swap(0, .monotonic);
    const sum = wstat_us_sum.swap(0, .monotonic);
    const mx = wstat_us_max.swap(0, .monotonic);
    if (n != 0) w.print("; watch thread: {d} samples avg/max {d}/{d} us", .{ n, sum / n, mx }) catch {};
    _ = usys.log(glog, w.buffered());
    // By interrupt: what the vertical blanks were, on a line of their own.
    if (vb.total != 0) {
        var vl: [usys.log_line_max]u8 = undefined;
        var vw: std.Io.Writer = .fixed(&vl);
        vw.writeAll("hvs: vblank: ") catch {};
        vb.s.write(&vw, span, st);
        _ = usys.log(glog, vw.buffered());
        vb.s = .{};
    }
    if (fake_mode and ptr_checked != 0) sayf("hvs: (model) the pointer's pixels checked at {d} places, {d} wrong", .{ ptr_checked, ptr_wrong });
    st.* = .{};
    stats_since_ms = now;
}

// ------------------------------------------------------------ serving

export fn umain(log_h: u64, chan_h: u64, arg: u64) callconv(.c) noreturn {
    glog = log_h;
    fake_mode = arg & 1 != 0;
    deep_allowed = arg & 2 == 0;
    stall_after_flips = arg >> 16;
    vblank_mode = arg & 128 == 0;
    model_no_source = arg & 256 != 0;
    model_readback = arg & 4 != 0;
    handover = arg & 8 != 0;
    model_strays = arg & 16 != 0;
    model_glitch = arg & 32 != 0;
    confine_mode = arg & 64 != 0;
    probe_mode = arg & 512 != 0;
    model_bypass = arg & 1024 != 0;
    standing = arg & 2048 != 0;
    clock_mode = arg & 4096 != 0;
    sleep_mode = arg & 8192 != 0;
    model_lead = arg & 16384 != 0;
    model_wake_silent = arg & 32768 != 0;
    if (standing) {
        marker_path = "unconfirmed.msh";
        mk_path = "state/display/unconfirmed.msh";
        mk_word = "unconfirmed marker";
    }
    if (fake_mode) mark_ms = 100;
    const setup = boot.take(chan_h);
    view = setup.cap(.view);
    hub_end.chan = setup.cap(.hubpost);
    if (view != 0) view_buf = @ptrFromInt(fsc.attachBuf(view).va);

    fw = setup.cap(.firmware);
    if (standing) notef("hvs: the display driver, standing{s}: {s}the vertical blank by interrupt, 32 bits, the pointer's plane; no keep question (its marker is {s})", .{ if (fake_mode) ", on the software model" else "", if (confine_mode) "its reads confined by iommu@5200, " else "", mk_path });
    if (!standing) sayf("hvs: the display driver, {s}; the 32-bit step {s}{s}{s}", .{ if (fake_mode) "on the software model (no hardware)" else "for this boot only (a trial)", if (deep_allowed) "on" else "off (5-6-5 only)", if (handover) "; the firmware hand-over first (hvsown)" else "", if (confine_mode) "; the HVS's reads confined by iommu@5200 first (hvsiommu)" else "" });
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
        if (confine_mode) fb_dev = setup.device(.framebuffer);
    }
    // The vertical blank: by the pixel valve's interrupt, the valve and
    // its interrupt given by capability, or polled when the unit says so.
    // Not given and not chosen: refused, said once, nothing tried.
    if (!vblank_mode and (clock_mode or sleep_mode)) {
        warnf("hvs: the frame clock and the interrupt's sleep (arg bits 12, 13) need the vertical blank by interrupt, which this unit does not take (arg bit 7): neither on this run; the compositor presents as soon as a frame is owed", .{});
        clock_mode = false;
        sleep_mode = false;
    }
    if (!vblank_mode) {
        sayf("hvs: vblank: polled, as this unit chose (arg bit 7); no pixel valve is asked for", .{});
    } else if (fake_mode) {
        if (model_no_source) {
            vblank_refused = "the model's pixel valve not given";
            warnf("hvs: vblank: NOT GIVEN: no pixel valve and no interrupt (the model's stand-in withheld, arg bit 8, as a unit without device: pixelvalve); the vertical blank by interrupt is refused, nothing will be tried, and nothing polls instead", .{});
        } else sayf("hvs: vblank: by the model's pixel valve, its line signalled by a thread standing in for the kernel", .{});
    } else {
        pv_devs = .{ setup.deviceAt(.pixelvalve, 0), setup.deviceAt(.pixelvalve, 1) };
        if (pv_devs[0] == 0 and pv_devs[1] == 0) {
            vblank_refused = "no pixel valve given";
            warnf("hvs: vblank: NOT GIVEN: no pixel valve (the unit's device: pixelvalve, index 0 and 1); the vertical blank by interrupt is refused, nothing will be tried, and nothing polls instead (a unit that means to poll says so: hvspoll)", .{});
        } else sayf("hvs: vblank: given pixel valve 0 {s}, pixel valve 1 {s}; the one behind the channel adopted is taken, with its interrupt", .{ if (pv_devs[0] != 0) "yes" else "no", if (pv_devs[1] != 0) "yes" else "no" });
    }
    if (probe_mode and !confine_mode) {
        probe_mode = false;
        warnf("hvs: refusal probe: NOT TRIED on this boot: it needs the reads confined (arg bit 6 with bit 9, as hvsrefuse.msh gives); without them a refusal cannot happen", .{});
    } else if (probe_mode) sayf("hvs: then the refusal probe (hvsrefuse): a deliberate read of a buffer never granted, {d} frames, to show the HVS reads through iommu@5200", .{hvs.probe.shown_frames});
    if (view == 0) warnf("hvs: no view of state/display: there is no place for the {s}, so nothing will be tried", .{mk_word});
    var mb: [512]u8 = undefined;
    if (readMarker(&mb)) |text| {
        marked = true;
        if (standing) {
            // Init's `guard:` keeps this unit down when the file is
            // there; found here, the unit was started without it.
            warnf("hvs: THE LAST START WAS NEVER CONFIRMED: {s} is there ({d} bytes); this boot touches nothing and the firmware's picture stays", .{ mk_path, text.len });
            warnf("hvs: to use the display driver again, rm {s} at the machine's shell", .{mk_path});
        } else {
            warnf("hvs: THE LAST TRY DID NOT FINISH: state/display/trying.msh is there ({d} bytes); this boot touches nothing and the firmware's picture stays", .{text.len});
            warnf("hvs: the last try's hvs: lines are in Logs (the boot before); to try again, rm state/display/trying.msh at the machine's shell", .{});
        }
        noticeMarked();
    }

    // The watch's clock: a tenth of a second, bound to recv.
    const nb = usys.notifyCreate();
    if (nb.err != .ok) usys.exit(3);
    bell = nb.data[0];
    if (usys.notifyBind(bell) != .ok) usys.exit(4);
    _ = usys.timerArm(bell, usys.msToTicks(100), tick_bit);
    // The compositor's doorbell, this driver's to signal (`FlipReq.bell`).
    if (vblank_mode and vblank_refused == null) {
        const sb = usys.notifyCreate();
        if (sb.err == .ok) shown_bell = sb.data[0];
    }

    while (true) {
        const r = usys.recvMsg(chan_h);
        switch (r.err) {
            .ok => {},
            .interrupted => {
                const w = usys.notifyWait(bell);
                const bits = if (w.err == .ok) w.data[0] else 0;
                if (bits & irq_bit != 0) vblankIrq();
                if (bits & tick_bit != 0) tick();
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
                if (standing and rep == .failed) standingDeclined(rep.failed.why);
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
                if (adopted and (q.index == 2 or q.index == 3)) {
                    const b = ptr_bufs[q.index - 2];
                    if (b.shm == 0) {
                        _ = usys.replyTypedTo(shared.FlipResp, chan_h, .refused, 0, r.token);
                        continue;
                    }
                    _ = usys.replyTypedTo(shared.FlipResp, chan_h, .{ .buffer = .{ .pages = b.pages, .pitch = hvs.ptr_pitch } }, b.shm, r.token);
                    continue;
                }
                if (!adopted or q.index > 1 or bufs[q.index].shm == 0) {
                    _ = usys.replyTypedTo(shared.FlipResp, chan_h, .refused, 0, r.token);
                    continue;
                }
                const pitch = @as(u64, scr_w) * 2 | (@as(u64, scr_w) * 4) << 32;
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, .{ .buffer = .{ .pages = bufs[q.index].pages, .pitch = pitch } }, bufs[q.index].shm, r.token);
            },
            .flip => |q| _ = usys.replyTypedTo(shared.FlipResp, chan_h, flip(q.index, q.px), 0, r.token),
            .settle => |q| _ = usys.replyTypedTo(shared.FlipResp, chan_h, settleReq(q.wait != 0), 0, r.token),
            .pointer => |q| _ = usys.replyTypedTo(shared.FlipResp, chan_h, pointerReq(q.x, q.y, q.flags), 0, r.token),
            .clock => _ = usys.replyTypedTo(shared.FlipResp, chan_h, clockReq(), 0, r.token),
            .bell => {
                // Only once the interrupt is the flips' clock: a polled
                // driver has nothing to ring at, and says so.
                if (!adopted or !vblank_on or shown_bell == 0) {
                    _ = usys.replyTypedTo(shared.FlipResp, chan_h, .refused, 0, r.token);
                    continue;
                }
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, .ok, shown_bell, r.token);
                sayf("hvs: vblank: the compositor waits on this driver's bell: told at the vertical blank that shows each flip", .{});
            },
            .keep => {
                if (!adopted or state() != .flipped or standing) {
                    _ = usys.replyTypedTo(shared.FlipResp, chan_h, .refused, 0, r.token);
                    continue;
                }
                if (clearMarker()) {
                    warnf("hvs: KEPT: the person said keep; the trying marker is removed. This boot keeps the flips; the next boot is the firmware's again (no standing switch yet)", .{});
                } else warnf("hvs: KEPT, but the trying marker could not be removed; the next try will touch nothing until state/display/trying.msh is removed", .{});
                // Settled: a revert after Keep says nothing of the marker.
                marker_settled = true;
                summary("at keep");
                if (confOn()) sayf("hvs: at keep: iommu@5200 on, {d} refusals since it was switched on{s}", .{ confSeen() - probe_counted, if (probe_done) " besides the refusal probe's (said above)" else "" });
                statsLine(true);
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, .ok, 0, r.token);
            },
            .revert => {
                revert(.asked);
                _ = usys.replyTypedTo(shared.FlipResp, chan_h, .{ .reverted = .{ .why = 0 } }, 0, r.token);
            },
        }
    }
}
