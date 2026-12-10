//! The installer: puts the system this machine booted from onto another
//! disk, so the machine can boot from that one instead.
//!
//! What it holds, all from its unit file and nothing else:
//!   - `disk` 0: the SOURCE's boot partition (the FAT partition the
//!     firmware loaded this system from), which it only reads;
//!   - `disk` 1: the whole TARGET disk, which it overwrites.
//! It has no filesystem, no console and no network. Which disks those
//! are is the unit file's decision (`conf/units/sysinstall.msh`: the SD
//! card's boot partition onto the NVMe drive); another pairing is
//! another unit running this same program.
//!
//! What "the system" is: the boot partition holds the kernel image, and
//! the kernel image carries the boot archive (every program and every
//! configuration file). A system partition is filled from that archive
//! on its first boot (init's store install), so the installer does not
//! copy one: it leaves the target's system partition blank, and the
//! first boot from the target asks for a new passphrase, formats it and
//! installs. What is NOT carried over is anything written since: the
//! source's system partition (settings, users, homes) stays where it
//! is.
//!
//! The target ends as:
//!   - a GPT with fresh GUIDs;
//!   - a boot partition the source's size, holding a copy of the
//!     source's up to the last cluster in use, whose `cmdline.txt` has
//!     its `root=` rewritten to the new system partition's GUID (in
//!     place: the same 36 characters, so no FAT is written);
//!   - a system partition over the rest of the disk, its first 4 MB
//!     zeroed (no key record, no filesystem).
//! The table is written LAST. A run that stops part way leaves a disk
//! with no table: nothing mistakes it for an installed system.
//!
//! The protocol is the shell's service call (`WorkReq`): a request is
//! a string, the answer a record.
//!   "plan"      what would be done, and the number that confirms it
//!   "begin N"   start; N must be the target's size in MB, as `plan`
//!               gave it. The old table is destroyed here.
//!   "step"      do the next piece (about 2 MB of copying) and say how
//!               far along it is; the last one finishes and says done
//! Whoever can reach this unit through init can run it; the consent is
//! theirs, and naming the target's size is how they give it.

const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const parttable = mosslib.parttable;
const fat = mosslib.fat;
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("sysinstall"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const chunk = shared.blk_max_sectors;
const buf_pages = chunk * 512 / 4096;
/// Sectors copied in one `step`.
const step_sectors: u64 = 4096;
const boot_first: u64 = 2048;
/// Zeroed at the system partition's start: the key record's area (2048
/// sectors) and the filesystem's superblock slots after it.
const blank_sectors: u64 = 8192;
/// The smallest system partition worth installing to.
const min_system_sectors: u64 = 32768;

var log_h: u64 = 0;

const Disk = struct {
    chan: u64 = 0,
    buf: [*]u8 = undefined,
    sectors: u64 = 0,

    /// A channel of this program's own to all of `given`'s run, with a
    /// buffer on it. Null when the driver refuses or is gone.
    fn open(given: u64) ?Disk {
        if (given == 0) return null;
        const cap = switch (usys.callTyped(shared.BlkReq, shared.BlkResp, given, .capacity, 0)) {
            .ok => |rep| switch (rep) {
                .capacity => |c| c.sectors,
                else => return null,
            },
            .err => return null,
        };
        const mine = switch (usys.callTypedCap(shared.BlkReq, shared.BlkResp, given, .{ .derive = .{ .first = 0, .count = cap } }, 0)) {
            .ok => |ok| if (ok.rep == .ok and ok.cap != 0) ok.cap else return null,
            .err => return null,
        };
        const s = usys.shmCreate(buf_pages);
        if (s.err != .ok) return null;
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) return null;
        switch (usys.callTyped(shared.BlkReq, shared.BlkResp, mine, .setup, s.data[0])) {
            .ok => |rep| if (rep != .ok) return null,
            .err => return null,
        }
        return .{ .chan = mine, .buf = @ptrFromInt(m.data[0]), .sectors = cap };
    }

    fn io(d: *const Disk, req: shared.BlkReq) bool {
        switch (usys.callTyped(shared.BlkReq, shared.BlkResp, d.chan, req, 0)) {
            .ok => |rep| switch (rep) {
                .ok => return true,
                .io_err => |e| warn("sysinstall: a disk refused {s} (code {d})", .{ @tagName(req), e.code }),
                else => {},
            },
            .err => _ = usys.warn(log_h, "sysinstall: a disk's driver is gone"),
        }
        return false;
    }
    fn read(d: *const Disk, sector: u64, count: u64) bool {
        return d.io(.{ .read = .{ .sector = sector, .off = 0, .count = count } });
    }
    fn write(d: *const Disk, sector: u64, count: u64) bool {
        return d.io(.{ .write = .{ .sector = sector, .off = 0, .count = count } });
    }
    fn sector0(d: *const Disk) *[512]u8 {
        return d.buf[0..512];
    }
    fn put(d: *const Disk, sector: u64, bytes: []const u8) bool {
        var at: usize = 0;
        while (at < bytes.len) {
            const n = @min(bytes.len - at, chunk * 512);
            @memcpy(d.buf[0..n], bytes[at..][0..n]);
            if (!d.write(sector + at / 512, n / 512)) return false;
            at += n;
        }
        return true;
    }
    fn zero(d: *const Disk, sector: u64, count: u64) bool {
        @memset(d.buf[0 .. chunk * 512], 0);
        var done: u64 = 0;
        while (done < count) {
            const n: u64 = @min(count - done, chunk);
            if (!d.write(sector + done, n)) return false;
            done += n;
        }
        return true;
    }
};

var src: Disk = .{};
var dst: Disk = .{};

const Plan = struct {
    vol: fat.Volume,
    /// Sectors of the source's boot partition that hold anything.
    copy: u64,
    system_first: u64,
    system_sectors: u64,
    target_has_table: bool,
};

const State = enum { idle, copying, done, failed };
var state: State = .idle;
var plan: Plan = undefined;
var copied: u64 = 0;
var system_id: parttable.Guid = undefined;
var boot_id: parttable.Guid = undefined;
var disk_id: parttable.Guid = undefined;

/// An error's text, for the caller. Also logged.
const Refusal = []const u8;

fn makePlan() union(enum) { ok: Plan, no: Refusal } {
    if (!src.read(0, 1)) return .{ .no = "the source's boot partition could not be read" };
    const vol = fat.parse(src.sector0()) orelse return .{ .no = "the source's boot partition is not FAT32" };
    if (vol.total_sectors > src.sectors) return .{ .no = "the source's FAT volume is larger than its partition" };
    var used: fat.Used = .{ .v = vol };
    var s: u64 = 0;
    while (s < vol.fat_sectors) {
        const n: u64 = @min(vol.fat_sectors - s, chunk);
        if (!src.read(vol.reserved + s, n)) return .{ .no = "the source's boot partition could not be read" };
        for (0..n) |i| used.feed(src.buf[i * 512 ..][0..512]);
        s += n;
    }
    // The system partition: from the next megabyte after the boot
    // partition to the last megabyte boundary the table leaves usable.
    const system_first = boot_first + ((src.sectors + 2047) & ~@as(u64, 2047));
    const last = parttable.Place.lastUsable(dst.sectors);
    if (last < system_first + min_system_sectors) return .{ .no = "the target is too small" };
    const system_sectors = (last + 1 - system_first) & ~@as(u64, 2047);
    var has_table = false;
    if (dst.read(1, 1)) {
        has_table = parttable.readHeader(dst.sector0(), 1, dst.sectors) != null;
    } else return .{ .no = "the target could not be read" };
    return .{ .ok = .{
        .vol = vol,
        .copy = used.sectors(),
        .system_first = system_first,
        .system_sectors = system_sectors,
        .target_has_table = has_table,
    } };
}

fn targetMb() u64 {
    return dst.sectors / 2048;
}

/// A random GUID of the kind that says it is random (version 4).
fn newGuid() ?parttable.Guid {
    var g: parttable.Guid = undefined;
    // The kernel's pool may not be seeded in a machine's first moments.
    var waited: u32 = 0;
    while (usys.getrandom(&g) != .ok) : (waited += 1) {
        if (waited == 60) return null;
        usys.sleepMs(50);
    }
    g[7] = (g[7] & 0x0f) | 0x40;
    g[8] = (g[8] & 0x3f) | 0x80;
    return g;
}

fn begin(confirm: u64) ?Refusal {
    if (state == .copying) return "an installation is already running";
    const p = switch (makePlan()) {
        .ok => |p| p,
        .no => |why| return why,
    };
    if (confirm != targetMb()) return "not confirmed: give the target's size in MB, as the plan shows it";
    disk_id = newGuid() orelse return "no randomness yet for the new disk's identifiers";
    boot_id = newGuid() orelse return "no randomness yet for the new disk's identifiers";
    system_id = newGuid() orelse return "no randomness yet for the new disk's identifiers";
    plan = p;
    // From here the target is no longer what it was: its table goes
    // first, both copies, so a half-written disk has none.
    const P = parttable.Place;
    if (!dst.zero(0, parttable.first_usable) or
        !dst.zero(P.backupEntries(dst.sectors), dst.sectors - P.backupEntries(dst.sectors)))
    {
        state = .failed;
        return "the target refused a write";
    }
    copied = 0;
    state = .copying;
    say("sysinstall: begun: {f} of the boot partition to copy onto a disk of {f}", .{ shared.sizes.fmt(plan.copy * 512), shared.sizes.fmt(dst.sectors * 512) });
    return null;
}

fn step() ?Refusal {
    if (state != .copying) return "nothing is being installed";
    var budget = step_sectors;
    while (budget > 0 and copied < plan.copy) {
        const n: u64 = @min(@min(plan.copy - copied, chunk), budget);
        if (!src.read(copied, n)) return stop("the source could not be read");
        @memcpy(dst.buf[0 .. n * 512], src.buf[0 .. n * 512]);
        if (!dst.write(boot_first + copied, n)) return stop("the target refused a write");
        copied += n;
        budget -= n;
    }
    if (copied < plan.copy) {
        // A line every 8 MB: a card is slow, and the caller is waiting.
        if (copied % 16384 == 0) say("sysinstall: {f} of {f} copied", .{ shared.sizes.fmt(copied * 512), shared.sizes.fmt(plan.copy * 512) });
        return null;
    }
    return finish();
}

fn stop(why: Refusal) Refusal {
    state = .failed;
    warn("sysinstall: stopped: {s}; the target has no partition table", .{why});
    return why;
}

/// Everything after the copy: the copy's command line pointed at the
/// new system partition, that partition's start blanked, and the table.
fn finish() ?Refusal {
    if (repoint()) |why| return stop(why);
    if (!dst.zero(plan.system_first, @min(blank_sectors, plan.system_sectors))) return stop("the target refused a write");

    var img: parttable.Image = undefined;
    parttable.build(&img, &.{
        .{ .type = parttable.type_boot, .id = boot_id, .first = boot_first, .sectors = src.sectors, .name = parttable.named("boot") },
        .{ .type = parttable.type_moss, .id = system_id, .first = plan.system_first, .sectors = plan.system_sectors, .name = parttable.named("moss") },
    }, disk_id, dst.sectors) catch return stop("the table does not fit the target");
    const P = parttable.Place;
    // Behind first, in front last: the front header is what makes the
    // disk an installed one.
    if (!dst.put(P.backupEntries(dst.sectors), &img.entries) or
        !dst.put(P.backupHeader(dst.sectors), &img.backup) or
        !dst.put(P.primaryEntries(), &img.entries) or
        !dst.put(0, &img.protective) or
        !dst.io(.flush) or
        !dst.put(1, &img.primary) or
        !dst.io(.flush)) return stop("the target refused a write");
    state = .done;
    say("sysinstall: done: boot partition copied, system partition {s} left blank for its first boot", .{parttable.guidText(system_id)});
    return null;
}

/// Rewrite `root=<GUID>` in the copy's cmdline.txt. Null when done.
fn repoint() ?Refusal {
    const name = fat.shortName("cmdline.txt");
    var cluster = plan.vol.root_cluster;
    var hops: u32 = 0;
    const file: fat.File = found: while (hops < 64) : (hops += 1) {
        for (0..plan.vol.sectors_per_cluster) |i| {
            if (!dst.read(boot_first + plan.vol.clusterSector(cluster) + i, 1)) return "the copy could not be read back";
            switch (fat.findInSector(dst.sector0(), &name)) {
                .found => |f| break :found f,
                .more => {},
                .absent => return "the boot partition has no cmdline.txt",
            }
        }
        const e = plan.vol.fatEntry(cluster);
        if (!dst.read(boot_first + e.sector, 1)) return "the copy could not be read back";
        cluster = fat.entryAt(dst.sector0(), e.offset);
        if (cluster < 2 or cluster >= fat.end) return "the boot partition has no cmdline.txt";
    } else return "the boot partition's root directory does not end";

    if (file.cluster < 2) return "cmdline.txt is empty";
    const at = boot_first + plan.vol.clusterSector(file.cluster);
    if (!dst.read(at, 1)) return "the copy could not be read back";
    const text = dst.buf[0..@min(file.size, 512)];
    const key = "root=";
    const pos = std.mem.indexOf(u8, text, key) orelse return "cmdline.txt names no root= partition to replace";
    const value = pos + key.len;
    if (value + 36 > text.len or parttable.parseGuid(text[value..][0..36]) == null) return "cmdline.txt's root= is not a partition's GUID";
    @memcpy(text[value..][0..36], &parttable.guidText(system_id));
    if (!dst.write(at, 1)) return "the target refused a write";
    return null;
}

fn say(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var line: [200]u8 = undefined;
    _ = usys.log(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

/// The same line, said whatever the level: something failed or was refused.
fn warn(comptime fmt: []const u8, args: anytype) void {
    var line: [200]u8 = undefined;
    _ = usys.warn(log_h, std.fmt.bufPrint(&line, fmt, args) catch return);
}

/// The answer to one request, written into `out`: a record, or (false)
/// an error's text.
fn answer(req: []const u8, out: []u8) struct { ok: bool, len: usize } {
    var words = std.mem.tokenizeScalar(u8, std.mem.trim(u8, req, "\" \n"), ' ');
    const verb = words.next() orelse "";
    var refusal: ?Refusal = null;
    if (std.mem.eql(u8, verb, "plan")) {
        switch (makePlan()) {
            .ok => |p| {
                const text = std.fmt.bufPrint(out, "{{ target_mb: {d}, target_table: {s}, boot_mb: {d}, copy_kb: {d}, system_mb: {d}, confirm: {d} }}", .{
                    targetMb(),                  if (p.target_has_table) "\"gpt\"" else "\"none\"",
                    (src.sectors + 2047) / 2048, p.copy / 2,
                    p.system_sectors / 2048,     targetMb(),
                }) catch return .{ .ok = false, .len = 0 };
                return .{ .ok = true, .len = text.len };
            },
            .no => |why| refusal = why,
        }
    } else if (std.mem.eql(u8, verb, "begin")) {
        const n = std.fmt.parseInt(u64, words.next() orelse "", 10) catch 0;
        refusal = begin(n);
    } else if (std.mem.eql(u8, verb, "step")) {
        refusal = step();
    } else refusal = "sysinstall takes \"plan\", \"begin N\" or \"step\"";

    if (refusal) |why| {
        const n = @min(why.len, out.len);
        @memcpy(out[0..n], why[0..n]);
        return .{ .ok = false, .len = n };
    }
    const text = (if (state == .done)
        std.fmt.bufPrint(out, "{{ state: \"done\", done_kb: {d}, total_kb: {d}, root: \"{s}\" }}", .{ copied / 2, plan.copy / 2, parttable.guidText(system_id) })
    else
        std.fmt.bufPrint(out, "{{ state: \"copying\", done_kb: {d}, total_kb: {d} }}", .{ copied / 2, plan.copy / 2 })) catch return .{ .ok = false, .len = 0 };
    return .{ .ok = true, .len = text.len };
}

export fn umain(log: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    src = Disk.open(setup.capAt(.disk, 0)) orelse {
        _ = usys.warn(log_h, "sysinstall: the source's boot partition was not given or does not answer");
        usys.exit(1);
    };
    dst = Disk.open(setup.capAt(.disk, 1)) orelse {
        _ = usys.warn(log_h, "sysinstall: the target disk was not given or does not answer");
        usys.exit(1);
    };
    say("sysinstall: holding a boot partition of {f} to read and a disk of {f} to overwrite; nothing is written until asked", .{ shared.sizes.fmt(src.sectors * 512), shared.sizes.fmt(dst.sectors * 512) });

    var buf: ?[*]u8 = null;
    var buf_len: usize = 0;
    var req_copy: [128]u8 = undefined;
    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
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
                if (q.len > req_copy.len or q.len > buf_len) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                // The buffer is the caller's too: the request is read
                // once, from a copy.
                @memcpy(req_copy[0..q.len], b[0..q.len]);
                const a = answer(req_copy[0..q.len], b[0..buf_len]);
                _ = usys.replyTyped(shared.WorkResp, chan_h, if (a.ok)
                    .{ .value = .{ .len = a.len } }
                else
                    .{ .failed = .{ .len = a.len } }, 0);
            },
            else => {
                if (r.cap != 0) _ = usys.capDrop(r.cap);
                _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
            },
        }
    }
}
