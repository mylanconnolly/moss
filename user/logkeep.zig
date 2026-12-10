//! The log keeper: the machine's log, kept on the system volume so that
//! what happened before a crash, a hang or a restart can still be read
//! after it (and shown to someone: the Logs app saves and copies it).
//!
//! The kernel keeps the recent log in a ring in memory (128 KB), and the
//! ring is gone when the machine stops. This service reads the ring
//! under the `introspect` grant, from its first byte, and appends what
//! it reads to a file for this boot in the one folder it is given
//! (`state/log`, read-write: its whole filesystem). The kernel is not in
//! this path: it writes its ring as it always has, and nothing it does
//! waits for the keeper. lib/logkeep.zig has the names, the record
//! format and the limits.
//!
//! The lifecycle of a boot's log:
//!   - written: one record a line, numbered, timed since boot and by
//!     the wall clock when known, each segment opening with a header
//!     that says which boot and build it is. The ring is read four
//!     times a second; what was read is written once a second (sooner
//!     when the buffer fills), so a busy log is not a write per line,
//!     and the filesystem commits within two seconds. A line that says
//!     something went wrong (`logkeep.isTrouble`: the kernel's warnings,
//!     a unit's death, a refusal, out of memory) is written at once and
//!     committed, at most every 250 ms and eight times in ten seconds. At start the ring is read from its first
//!     byte, so the boot's first lines are kept; if the ring had
//!     already dropped some, a line says how many bytes.
//!   - trimmed: a boot holds at most `max_boot` (its first half, then
//!     the newest two quarters), so a machine up for months does not
//!     grow a file without end.
//!   - let go: at start, on every new segment, every ten minutes and
//!     when the limits change, the boots past `keep_boots`, older than
//!     `keep_days` (when their start is known) or beyond `max_total`
//!     are deleted, oldest first. This boot never is.
//!   - forgotten: an administrator may delete a boot, or all but this
//!     one, through the control endpoint (`logctl`).
//!   - On the way down init asks `flush`: what was read is written,
//!     and init then has the filesystem commit. A clean restart keeps
//!     the lines up to its own request.
//!   - Not kept: a kernel panic or a hang stops this service with
//!     everything else, so the lines after its last write (at most about
//!     a second, plus the filesystem's commit interval) are lost, and
//!     the panic's own lines with them.
//!
//! No volume, or a folder it cannot open: it says so once and keeps
//! nothing. A write that fails (a full volume) is said once, and keeping
//! stops for the boot. Nothing falls back to memory or to another place.
//! The limits are in `limits.msh` in the folder, which only this service
//! writes; a missing or unreadable file means the defaults, and values
//! out of bounds are moved into them: each said once.
//!
//! It logs a line when it begins and when something goes or goes
//! wrong, never per write: a line about a write is itself a line to
//! write. It holds no network: a shipper to another machine would be a
//! domain of its own, reading the kept folder by its cursor (boot,
//! sequence), not this one.

const std = @import("std");
const shared = @import("shared");
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");
const mosslib = @import("mosslib");
const keep = mosslib.logkeep;
const mshl = mosslib.mshl;

comptime {
    asm (usys.imageHeader("logkeep"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

/// The introspect grant, where `grant: [log, introspect]` puts it.
const introspect_h: u64 = @bitCast(shared.Handle{ .slot = 2, .generation = 1 });
/// The badge of the control endpoint this service mints.
const control_badge: u64 = 1;

var log_h: u64 = 0;
var view: u64 = 0;
var vbuf: [*]u8 = undefined;
var build_version: []const u8 = "-";
var build_board: []const u8 = "-";

var limits: keep.Limits = keep.defaults;

/// Records made and not yet written. A second of a busy log fits; when
/// it does not, the batch is written early.
var pend: [64 << 10]u8 = undefined;
var npend: usize = 0;
var pull_buf: [2048]u8 = undefined;
/// The ring offset of the next byte to read.
var from: u64 = 0;
/// The next record's number.
var seq: u64 = 1;

var boot_no: u32 = 0;
var seg: u32 = 0;
var seg_fd: u64 = 0;
var seg_size: u64 = 0;
/// Later segments that exist (at most `keep.tail_segments`).
var tails: u32 = 0;
/// False with no volume, and once a write has failed.
var keeping = false;
var start_written = false;
var tidied_ms: u64 = 0;
/// A line read since the last forced commit says something went wrong.
var trouble = false;
var pace: keep.Pace = .{};
var written_ms: u64 = 0;

/// The keeper's two threads (the timer and requests) take turns.
var busy = std.atomic.Value(u32).init(0);

fn lock() void {
    while (busy.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) usys.yield();
}

fn unlock() void {
    busy.store(0, .release);
}

fn logf(comptime fmt: []const u8, args: anytype) void {
    var b: [240]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&b, fmt, args) catch "logkeep: (line too long)");
}

fn warnf(comptime fmt: []const u8, args: anytype) void {
    var b: [240]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&b, fmt, args) catch "logkeep: (line too long)");
}

fn stopKeeping(what: []const u8, e: shared.FsErr) void {
    keeping = false;
    npend = 0;
    warnf("logkeep: {s} failed ({s}); the rest of this boot's log is not kept", .{ what, @tagName(e) });
}

/// `2026-12-10T18:04:05.123Z`.
fn wallText(out: []u8, ms: u64) []const u8 {
    var ib: [24]u8 = undefined;
    const iso = shared.civil.isoText(&ib, @intCast(ms / 1000));
    if (iso.len < 2) return "-";
    return std.fmt.bufPrint(out, "{s}.{d:0>3}Z", .{ iso[0 .. iso.len - 1], ms % 1000 }) catch "-";
}

fn openSeg(n: u32, after: u32) bool {
    var nb: [40]u8 = undefined;
    switch (fsc.fsOpen(view, vbuf, keep.segName(&nb, boot_no, n), 1)) {
        .fd => |fd| {
            seg_fd = fd;
            seg = n;
            seg_size = 0;
        },
        .err => |e| {
            stopKeeping("opening a file of the kept log", e);
            return false;
        },
    }
    // The header: what makes the file say what it is once it has left
    // the machine. `first` is the sequence number of its first record.
    var hb: [256]u8 = undefined;
    var sb: [32]u8 = undefined;
    const c = usys.clockGet();
    const started: []const u8 = if (c.source != .none) wallText(&sb, c.boot_epoch_ms) else "unknown";
    const head = std.fmt.bufPrint(&hb, "# moss-log {d} boot={d} seg={d} after={d} first={d} nonce={x:0>16} build={s} board={s} started={s}\n", .{ keep.format_version, boot_no, n, after, seq, ring_info.nonce, build_version, build_board, started }) catch return false;
    switch (fsc.fsWriteAtR(view, vbuf, seg_fd, 0, head)) {
        .ok => seg_size = head.len,
        .err => |e| {
            stopKeeping("writing the kept log", e);
            return false;
        },
    }
    return true;
}

/// Write what is pending to the boot's file, rolling to a new segment
/// (and dropping the oldest of the tail) when it would pass its bound.
fn writeOut() void {
    if (!keeping or npend == 0) return;
    const p = keep.place(seg, seg_size, npend, limits.max_boot, tails);
    if (p.fresh) {
        fsc.fsClose(view, seg_fd);
        if (p.drop) |d| {
            var nb: [40]u8 = undefined;
            _ = fsc.fsDelete(view, vbuf, keep.segName(&nb, boot_no, d));
            tails -= 1;
        }
        const after = seg;
        tails += 1;
        if (!openSeg(p.seg, after)) return;
        tidied_ms = 0; // a new segment: the limits are applied again
    }
    var off: usize = 0;
    while (off < npend) {
        const n = @min(npend - off, shared.fs_max_io);
        switch (fsc.fsWriteAtR(view, vbuf, seg_fd, seg_size, pend[off .. off + n])) {
            .ok => {},
            .err => |e| return stopKeeping("writing the kept log", e),
        }
        seg_size += n;
        off += n;
    }
    npend = 0;
}

/// One ring line as a record: `seq +up wall [source] message`.
fn record(line: []const u8, pos: u64, epoch_ms: u64, read_wall_ms: u64, read_up_ms: u64) void {
    if (npend + line.len + 96 > pend.len) writeOut();
    if (npend + line.len + 96 > pend.len) npend = 0; // not keeping: drop, but keep counting
    const st = keep.parseStamp(line);
    const up = keep.upMs(st.stamp, epoch_ms, read_wall_ms, read_up_ms);
    var wb: [32]u8 = undefined;
    const wall: []const u8 = if (epoch_ms != 0) wallText(&wb, epoch_ms + up) else "-";
    const head = std.fmt.bufPrint(pend[npend..], "{d}@{d} +{d}.{d:0>3} {s} ", .{ seq, pos, up / 1000, up % 1000, wall }) catch return;
    npend += head.len;
    const rest = st.rest[0..@min(st.rest.len, 1024)];
    @memcpy(pend[npend .. npend + rest.len], rest);
    npend += rest.len;
    pend[npend] = '\n';
    npend += 1;
    seq += 1;
    if (keep.isTrouble(line)) trouble = true;
}

/// Read what the ring has past `from` into records, writing the batch
/// out whenever it fills. A ring that has moved past `from` dropped
/// lines before they were read: that is said, once per gap.
fn pull() void {
    var lost: u64 = 0;
    var guard: usize = 0;
    const c = usys.clockGet();
    const epoch: u64 = if (c.source != .none) c.boot_epoch_ms else 0;
    const up_now = usys.nowMs();
    while (guard < 4096) : (guard += 1) {
        const r = usys.logRead(introspect_h, from, &pull_buf) orelse return;
        if (r.start > from) lost += r.start - from;
        if (r.n == 0) {
            from = r.start;
            break;
        }
        var data = pull_buf[0..r.n];
        // Whole lines only: a fragment is read again next time.
        const last = std.mem.lastIndexOfScalar(u8, data, '\n') orelse {
            from = r.start;
            break;
        };
        data = data[0 .. last + 1];
        from = r.start + data.len;
        var it = std.mem.splitScalar(u8, data[0..last], '\n');
        var line_at: u64 = r.start;
        while (it.next()) |line| {
            record(line, line_at, epoch, epoch + up_now, up_now);
            line_at += line.len + 1;
        }
        if (from >= r.head) break;
    }
    if (lost > 0 and keeping) warnf("logkeep: {d} bytes of the log went from the ring before they could be kept", .{lost});
}

fn noteStart() void {
    if (start_written or !keeping) return;
    const c = usys.clockGet();
    if (c.source == .none) return;
    start_written = true;
    var nb: [40]u8 = undefined;
    const name = keep.startName(&nb, boot_no);
    const fd = switch (fsc.fsOpen(view, vbuf, name, 1)) {
        .fd => |f| f,
        .err => return,
    };
    defer fsc.fsClose(view, fd);
    var tb: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&tb, "{d}\n", .{c.boot_epoch_ms}) catch return;
    _ = fsc.fsWriteAt(view, vbuf, fd, 0, text);
}

// ------------------------------------------------------------ the folder
const max_boots = 128;
var names: [16 << 10]u8 = undefined;
var kept: [max_boots]keep.Kept = undefined;
var nkept: usize = 0;

/// The folder's names into `names`; the boots it holds into `kept`,
/// oldest first, with their sizes and starts. This boot is `current`.
fn listFolder() ?[]const u8 {
    const n = fsc.fsList(view, vbuf, "") orelse return null;
    const k = @min(n, names.len);
    @memcpy(names[0..k], vbuf[0..k]);
    nkept = 0;
    var it = std.mem.splitScalar(u8, names[0..k], '\n');
    while (it.next()) |name| {
        const p = keep.parseName(name) orelse continue;
        var b: *keep.Kept = for (kept[0..nkept]) |*x| {
            if (x.n == p.boot) break x;
        } else blk: {
            if (nkept == max_boots) continue;
            kept[nkept] = .{ .n = p.boot, .size = 0, .current = p.boot == boot_no };
            nkept += 1;
            break :blk &kept[nkept - 1];
        };
        if (p.seg != null) {
            const st = fsc.fsStat(view, vbuf, name) orelse continue;
            b.size += st.size;
        } else {
            var tb: [32]u8 = undefined;
            const t = fsc.readWhole(view, vbuf, name, &tb) orelse continue;
            const ms = std.fmt.parseInt(u64, std.mem.trim(u8, t, " \n"), 10) catch continue;
            b.start_s = @intCast(ms / 1000);
        }
    }
    std.mem.sort(keep.Kept, kept[0..nkept], {}, struct {
        fn lt(_: void, a: keep.Kept, b: keep.Kept) bool {
            return a.n < b.n;
        }
    }.lt);
    return names[0..k];
}

/// Delete every file of boot `n`.
fn deleteBoot(listing: []const u8, n: u32) void {
    var it = std.mem.splitScalar(u8, listing, '\n');
    while (it.next()) |name| {
        const p = keep.parseName(name) orelse continue;
        if (p.boot == n) _ = fsc.fsDelete(view, vbuf, name);
    }
}

/// Let go what the limits say goes.
fn tidy() void {
    tidied_ms = usys.nowMs();
    const listing = listFolder() orelse return;
    var why: [max_boots]keep.Why = undefined;
    const now_s: ?i64 = if (usys.wallMs()) |w| @intCast(w / 1000) else null;
    keep.forget(kept[0..nkept], limits, now_s, &why);
    for (kept[0..nkept], why[0..nkept]) |b, w| {
        if (w == .keep) continue;
        deleteBoot(listing, b.n);
        logf("logkeep: boot {d} let go ({s}: {s})", .{ b.n, @tagName(w), switch (w) {
            .count => "past keep_boots",
            .age => "older than keep_days",
            .size => "the folder past max_total",
            .keep => "",
        } });
    }
}

// ------------------------------------------------------------ limits
var limits_scratch: [16 << 10]u8 = undefined;

fn noHost(_: *anyopaque, _: *mshl.Interp, _: []const u8, _: []const mshl.Value, _: ?mshl.Value) mshl.Error!?mshl.Value {
    return null;
}

fn sizeOf(v: mshl.Value) ?u64 {
    return switch (v) {
        .int => |i| if (i >= 0) @intCast(i) else null,
        .str => |s| if (shared.sizes.parseKb(s)) |kb| kb << 10 else null,
        else => null,
    };
}

/// The limits from `limits.msh`: the defaults when it is missing; when
/// it is unreadable or a value is not one, the defaults for that and a
/// line saying so.
fn readLimits() void {
    var tb: [2048]u8 = undefined;
    const text = fsc.readWhole(view, vbuf, keep.limits_name, &tb) orelse {
        limits = keep.defaults;
        return;
    };
    var fba = std.heap.FixedBufferAllocator.init(&limits_scratch);
    var it = mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&limits), .call = noHost });
    const v = it.parseData(text) catch {
        warnf("logkeep: {s} is not a record; the default limits are used", .{keep.limits_name});
        limits = keep.defaults;
        return;
    };
    if (v != .record) {
        warnf("logkeep: {s} is not a record; the default limits are used", .{keep.limits_name});
        limits = keep.defaults;
        return;
    }
    var l = keep.defaults;
    var bad = false;
    if (v.record.get("keep_boots")) |x| {
        if (x == .int and x.int >= 0) l.keep_boots = @intCast(@min(x.int, 1 << 20)) else bad = true;
    }
    if (v.record.get("keep_days")) |x| {
        if (x == .int and x.int >= 0) l.keep_days = @intCast(@min(x.int, 1 << 20)) else bad = true;
    }
    if (v.record.get("max_total")) |x| {
        if (sizeOf(x)) |b| l.max_total = b else bad = true;
    }
    if (v.record.get("max_boot")) |x| {
        if (sizeOf(x)) |b| l.max_boot = b else bad = true;
    }
    if (bad) warnf("logkeep: a value in {s} is not a count or a size; the default is used for it", .{keep.limits_name});
    setLimits(l);
}

fn setLimits(l: keep.Limits) void {
    const c = keep.clamp(l);
    if (c.clamped) warnf("logkeep: limits moved into their bounds", .{});
    limits = c.limits;
}

/// `limits.msh`, replaced whole: written beside, then renamed over.
fn writeLimits() bool {
    var tb: [256]u8 = undefined;
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&tb, "{{ keep_boots: {d}, keep_days: {d}, max_total: \"{s}\", max_boot: \"{s}\" }}\n", .{ limits.keep_boots, limits.keep_days, kbText(&a, limits.max_total), kbText(&b, limits.max_boot) }) catch return false;
    const fd = switch (fsc.fsOpen(view, vbuf, keep.limits_tmp, 1)) {
        .fd => |f| f,
        .err => return false,
    };
    const ok = fsc.fsTruncate(view, fd, 0) and fsc.fsWriteAt(view, vbuf, fd, 0, text);
    fsc.fsClose(view, fd);
    if (!ok) return false;
    _ = fsc.fsDelete(view, vbuf, keep.limits_name);
    return fsc.fsRename(view, vbuf, keep.limits_tmp, keep.limits_name);
}

fn kbText(out: []u8, bytes: u64) []const u8 {
    const kb = bytes >> 10;
    if (kb % 1024 == 0) return std.fmt.bufPrint(out, "{d}mb", .{kb / 1024}) catch "";
    return std.fmt.bufPrint(out, "{d}kb", .{kb}) catch "";
}

/// A replacement of `limits.msh` that a stop cut short: the temporary
/// is the new file when the old one is gone, else it is dropped.
fn settleLimitsFile() void {
    if (fsc.fsStat(view, vbuf, keep.limits_tmp) == null) return;
    if (fsc.fsStat(view, vbuf, keep.limits_name) == null) {
        _ = fsc.fsRename(view, vbuf, keep.limits_tmp, keep.limits_name);
    } else _ = fsc.fsDelete(view, vbuf, keep.limits_tmp);
}

// ------------------------------------------------------------ the kept ring
/// What the kernel's kept ring holds (`log_read`'s info selector).
var ring_info: shared.keptring.Info = std.mem.zeroes(shared.keptring.Info);
var ring_buf: [2048]u8 = undefined;

fn readRingInfo() void {
    const r = usys.logReadSel(introspect_h, 0, &ring_buf, 2) orelse return;
    if (r.n < @sizeOf(shared.keptring.Info)) return;
    @memcpy(std.mem.asBytes(&ring_info), ring_buf[0..@sizeOf(shared.keptring.Info)]);
}

/// How the previous boot ended, as its ring says.
fn howEnded(out: []u8) []const u8 {
    const F = shared.keptring.Flags;
    if (ring_info.prev_flags & F.panicked != 0) return std.fmt.bufPrint(out, "by a kernel panic {d} s after it began", .{ring_info.prev_panic_s}) catch "by a kernel panic";
    if (ring_info.prev_flags & F.clean_stop != 0) return "cleanly, as it was asked to";
    return "without a word (a hang, a reset or the power)";
}

/// The newest segment of boot `n` (by the first record each header
/// names), the nonce its header gives, and its size.
const Newest = struct { seg: u32, nonce: u64, size: u64 };
fn newestSegment(listing: []const u8, n: u32) ?Newest {
    var best: ?Newest = null;
    var best_first: u64 = 0;
    var it = std.mem.splitScalar(u8, listing, '\n');
    while (it.next()) |name| {
        const p = keep.parseName(name) orelse continue;
        if (p.boot != n or p.seg == null) continue;
        const st = fsc.fsStat(view, vbuf, name) orelse continue;
        var hb: [256]u8 = undefined;
        const head = readAt(name, 0, &hb) orelse continue;
        const line = head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len];
        const first = std.fmt.parseInt(u64, keep.headerField(line, "first") orelse "0", 10) catch 0;
        const nonce = std.fmt.parseInt(u64, keep.headerField(line, "nonce") orelse "0", 16) catch 0;
        if (best == null or first >= best_first) {
            best = .{ .seg = p.seg.?, .nonce = nonce, .size = st.size };
            best_first = first;
        }
    }
    return best;
}

fn readAt(name: []const u8, off: u64, dst: []u8) ?[]const u8 {
    const fd = switch (fsc.fsOpen(view, vbuf, name, 0)) {
        .fd => |f| f,
        .err => return null,
    };
    defer fsc.fsClose(view, fd);
    const got = fsc.fsReadAt(view, fd, off, dst.len) orelse return null;
    @memcpy(dst[0..got], vbuf[0..got]);
    return dst[0..got];
}

/// Write the pending bytes at the end of a file.
fn appendTo(name: []const u8, create: bool) bool {
    if (npend == 0) return true;
    const fd = switch (fsc.fsOpen(view, vbuf, name, if (create) 1 else 0)) {
        .fd => |f| f,
        .err => return false,
    };
    defer fsc.fsClose(view, fd);
    const size = (fsc.fsStat(view, vbuf, name) orelse return false).size;
    var off: usize = 0;
    while (off < npend) {
        const n = @min(npend - off, shared.fs_max_io);
        switch (fsc.fsWriteAtR(view, vbuf, fd, size + off, pend[off .. off + n])) {
            .ok => {},
            .err => return false,
        }
        off += n;
    }
    npend = 0;
    return true;
}

fn pendLine(comptime fmt: []const u8, args: anytype) void {
    const line = std.fmt.bufPrint(pend[npend..], fmt ++ "\n", args) catch return;
    npend += line.len;
}

/// The previous boot's end, from the kernel's kept ring (a warm reset
/// left it in memory): the records past the last one this folder has
/// of that boot. A boot this keeper never saw (it stopped before the
/// keeper started) becomes a boot of its own, numbered before this one.
/// A clean stop adds its last lines quietly; any other stop is marked,
/// before and after them. Then the kernel is told to let them go.
fn recoverPrevious() void {
    readRingInfo();
    if (ring_info.state != 1) return;
    defer _ = usys.logReadSel(introspect_h, 0, &ring_buf, 3);
    const listing = listFolder() orelse return;
    var target: u32 = 0;
    var seg_name: [40]u8 = undefined;
    var name: []const u8 = "";
    var last_pos: ?u64 = null;
    var last_seq: u64 = 0;
    if (nkept > 0) {
        const nb = kept[nkept - 1].n;
        if (newestSegment(listing, nb)) |ns| if (ns.nonce == ring_info.prev_nonce) {
            target = nb;
            name = keep.segName(&seg_name, nb, ns.seg);
            var tb: [1400]u8 = undefined;
            const tail_len = @min(ns.size, tb.len);
            if (readAt(name, ns.size - tail_len, tb[0..tail_len])) |tail| {
                const body = std.mem.trimEnd(u8, tail, "\n");
                const from_i = if (std.mem.lastIndexOfScalar(u8, body, '\n')) |i| i + 1 else 0;
                const lp = keep.parseLine(body[from_i..]);
                last_pos = lp.pos;
                last_seq = lp.seq orelse 0;
            }
        };
    }
    const fresh = target == 0;
    if (fresh) {
        target = if (nkept == 0) 1 else kept[nkept - 1].n + 1;
        name = keep.segName(&seg_name, target, 0);
    }
    var hb: [64]u8 = undefined;
    const how = howEnded(&hb);
    const clean = ring_info.prev_flags & shared.keptring.Flags.clean_stop != 0;
    npend = 0;
    if (fresh) pendLine("# moss-log {d} boot={d} seg=0 after=0 first=1 nonce={x:0>16} build=- board=- started=unknown recovered=1", .{ keep.format_version, target, ring_info.prev_nonce });
    var tb: [80]u8 = undefined;
    const torn: []const u8 = if (ring_info.prev_torn_at != std.math.maxInt(u64)) (std.fmt.bufPrint(&tb, "; its records were torn at offset {d}, and the ones before kept", .{ring_info.prev_torn_at}) catch "") else "";
    var s = last_seq;
    var added: u64 = 0;
    var last_added: u64 = 0;
    var at: u64 = if (last_pos) |p| p + 1 else 0;
    var guard: usize = 0;
    while (guard < 4096) : (guard += 1) {
        const r = usys.logReadSel(introspect_h, at, &ring_buf, 1) orelse break;
        if (r.n == 0) break;
        var it = std.mem.splitScalar(u8, ring_buf[0..r.n], '\n');
        while (it.next()) |rec| {
            if (rec.len == 0) continue;
            const sp = std.mem.indexOfScalar(u8, rec, ' ') orelse continue;
            const pos = std.fmt.parseInt(u64, rec[0..sp], 10) catch continue;
            if (last_pos) |lp| if (pos <= lp) continue;
            const text = rec[sp + 1 ..];
            if (npend + text.len + 200 > pend.len) {
                if (!appendTo(name, fresh)) return warnf("logkeep: the previous boot's end could not be written", .{});
            }
            if (added == 0 and !clean) {
                s += 1;
                pendLine("{d}@{d} +? - [logkeep] recovered: the lines below were kept in memory and read back after the boot ended {s}{s}", .{ s, pos, how, torn });
            }
            const st = keep.parseStamp(text);
            var ub: [24]u8 = undefined;
            const up: []const u8 = switch (st.stamp) {
                .up_ms => |u| std.fmt.bufPrint(&ub, "+{d}.{d:0>3}", .{ u / 1000, u % 1000 }) catch "+?",
                else => "+?",
            };
            const wall: []const u8 = switch (st.stamp) {
                .day_ms => text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse 0],
                else => "-",
            };
            s += 1;
            pendLine("{d}@{d} {s} {s} {s}", .{ s, pos, up, if (wall.len == 0) "-" else wall, st.rest[0..@min(st.rest.len, 1024)] });
            added += 1;
            last_added = pos;
        }
        if (r.head <= at) break;
        at = r.head;
    }
    if (added > 0 and !clean) {
        s += 1;
        pendLine("{d}@{d} +? - [logkeep] recovered: end; the boot ended {s}", .{ s, last_added, how });
    }
    if (added > 0) {
        if (!appendTo(name, fresh)) return warnf("logkeep: the previous boot's end could not be written", .{});
        if (!fsc.fsSync(view)) warnf("logkeep: the filesystem did not commit when asked", .{});
    }
    if (added == 0) {
        logf("logkeep: previous ring: boot {d} ({x:0>16}) has every one of its {d} records already; it ended {s}", .{ target, ring_info.prev_nonce, ring_info.prev_records, how });
    } else {
        logf("logkeep: previous ring: {d} of its {d} records added to {s}boot {d} ({x:0>16}); it ended {s}", .{ added, ring_info.prev_records, if (fresh) "a new " else "", target, ring_info.prev_nonce, how });
    }
}

// ------------------------------------------------------------ start
/// Read the limits, let go what they say, and begin this boot one past
/// the newest the folder holds.
fn begin() bool {
    settleLimitsFile();
    readLimits();
    _ = listFolder() orelse {
        warnf("logkeep: cannot read state/log; nothing of this boot's log is kept", .{});
        return false;
    };
    const before = nkept;
    keeping = true;
    // The end of the boot before this one, from the kernel's kept ring:
    // added to that boot's file, or a boot of its own when the keeper
    // never saw it (it stopped before the keeper started).
    recoverPrevious();
    _ = listFolder();
    boot_no = if (nkept == 0) 1 else kept[nkept - 1].n + 1;
    if (!openSeg(0, 0)) return false;
    tidy();
    logf("logkeep: keeping this boot's log as boot {d} in state/log ({d} earlier kept, {d} let go; limits {d} boots, {d} days, {f} in all, {f} a boot)", .{ boot_no, nkept -| 1, before -| (nkept -| 1), limits.keep_boots, limits.keep_days, shared.sizes.fmt(limits.max_total), shared.sizes.fmt(limits.max_boot) });
    return true;
}

// ------------------------------------------------------------ requests
var serve_stack: [32768]u8 align(16) = undefined;
var serve_chan: u64 = 0;

fn reply(rep: shared.LogKeepResp) void {
    _ = usys.replyTyped(shared.LogKeepResp, serve_chan, rep, 0);
}

/// Init's `flush` (its own channel); the control endpoint's `forget`
/// and `set_limits`, refused on any other badge.
fn serve(_: u64) callconv(.c) void {
    while (true) {
        const r = usys.recvMsg(serve_chan);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) {
            usys.sleepMs(100);
            continue;
        }
        const req = shared.decodeMsg(shared.LogKeepReq, r.data) orelse {
            reply(.refused);
            continue;
        };
        switch (req) {
            .flush => {
                lock();
                if (keeping) {
                    pull();
                    writeOut();
                }
                unlock();
                reply(if (keeping) .{ .ok = .{ .n = 0 } } else .none);
            },
            .forget => |f| {
                if (r.badge != control_badge or !keeping) {
                    reply(if (keeping) .refused else .none);
                    continue;
                }
                lock();
                defer unlock();
                const listing = listFolder() orelse {
                    reply(.none);
                    continue;
                };
                var n: u64 = 0;
                for (kept[0..nkept]) |b| {
                    if (b.current) continue;
                    if (f.boot != 0 and b.n != f.boot) continue;
                    deleteBoot(listing, b.n);
                    n += 1;
                }
                if (n == 0) {
                    reply(.refused);
                    continue;
                }
                if (f.boot == 0) logf("logkeep: forgot every earlier boot ({d}), as an administrator asked", .{n}) else logf("logkeep: forgot boot {d}, as an administrator asked", .{f.boot});
                reply(.{ .ok = .{ .n = n } });
            },
            .set_limits => |s| {
                if (r.badge != control_badge or !keeping) {
                    reply(if (keeping) .refused else .none);
                    continue;
                }
                lock();
                defer unlock();
                setLimits(.{ .keep_boots = @truncate(s.counts), .keep_days = @truncate(s.counts >> 32), .max_total = s.max_total_kb << 10, .max_boot = s.max_boot_kb << 10 });
                if (!writeLimits()) warnf("logkeep: the limits could not be written to {s}; they hold until the next boot", .{keep.limits_name});
                logf("logkeep: limits now {d} boots, {d} days, {f} in all, {f} a boot", .{ limits.keep_boots, limits.keep_days, shared.sizes.fmt(limits.max_total), shared.sizes.fmt(limits.max_boot) });
                tidy();
                reply(.{ .ok = .{ .n = 0 } });
            },
        }
    }
}

export fn umain(lh: u64, chan_h: u64, _: u64, _: u64, _: u64) callconv(.c) noreturn {
    log_h = lh;
    // The control endpoint: this channel, badged, handed to init with
    // `ready`, which gives it to whoever the unit files say (the users
    // service, and through it an administrator's session).
    const control = usys.chanMint(chan_h, control_badge);
    if (control.err != .ok) usys.exit(185);
    const setup = boot.takeExport(chan_h, control.data[1]);
    _ = usys.capDrop(control.data[1]);
    serve_chan = chan_h;
    const build = setup.data();
    build_version = keep.buildField(build, "version");
    build_board = keep.buildField(build, "board");
    if ((usys.capKind(introspect_h) orelse .none) != .introspect) {
        warnf("logkeep: no introspect grant; nothing is kept", .{});
    } else if (!setup.has(.view)) {
        warnf("logkeep: no system volume (no view of state/log); nothing of the log is kept", .{});
    } else {
        view = setup.cap(.view);
        vbuf = @ptrFromInt(fsc.attachBuf(view).va);
        lock();
        _ = begin();
        unlock();
    }
    if (usys.threadCreate(serve, 0, &serve_stack) != .ok) usys.exit(186);
    // The ring is looked at four times a second (a read that finds it
    // where it was costs one call); what was read is written once a
    // second, or at once when it says something went wrong, and then
    // committed: the filesystem's own commit would come up to two
    // seconds later, and trouble is what is most often followed by
    // the machine stopping.
    while (true) {
        if (keeping) {
            lock();
            pull();
            const now = usys.nowMs();
            if (trouble) switch (pace.trouble(now)) {
                .force => {
                    trouble = false;
                    writeOut();
                    written_ms = now;
                    if (keeping and !fsc.fsSync(view)) warnf("logkeep: the filesystem did not commit when asked", .{});
                },
                .wait_gap => {},
                .quiet => {
                    trouble = false;
                    warnf("logkeep: trouble keeps coming; it is written once a second until it stops", .{});
                },
                .later => trouble = false,
            };
            if (now -% written_ms >= 1000) {
                writeOut();
                written_ms = now;
                noteStart();
                // Age is a matter of days: the limits are applied again
                // every ten minutes, and on each new segment.
                if (now -% tidied_ms > 600_000 or tidied_ms == 0) tidy();
            }
            unlock();
        }
        usys.sleepMs(250);
    }
}
