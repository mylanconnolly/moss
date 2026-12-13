//! The update service: the one writer of the boot partition this
//! system started from.
//!
//! What it holds, from its unit file: that boot partition (`{ tag:
//! disk, boot: UNIT }`), what the running system is (`conf/build.msh`)
//! and whose updates it takes (`{ tag: trust, file: conf/update.key }`:
//! a public key, or the image's statement that it takes unsigned
//! ones). No network. What it is handed by a caller, per update: a
//! read-only view of one directory, in which the caller has put an
//! update's manifest, its signature and the files the manifest names.
//! Fetching them was the caller's business; this program trusts none
//! of it.
//!
//! Applying is this program's decision, made from what it reads
//! itself, in this order:
//!   - the manifest's bytes carry the signature of the key this image
//!     trusts (`lib/updatesig.zig`), checked before the manifest is
//!     read as anything but bytes: what an unknown party wrote is not
//!     parsed. An image that takes unsigned updates skips this, and
//!     every answer about such an update says `signed: false`: the
//!     digests then guard against a damaged download, not a forged
//!     update;
//!   - the manifest parses (`lib/update.zig`);
//!   - it is for this board, and is not older than the system that is
//!     running (what the running system is, is not the caller's to
//!     say);
//!   - every file it names is one this program replaces (`replaceable`:
//!     the kernel image, and nothing else, so no manifest can rewrite
//!     the command line or the firmware's files);
//!   - each file in the view has the manifest's size and SHA-256,
//!     hashed here;
//!   - each is then written (`lib/fat.zig` `replace`: the old file or
//!     the new, whole, whenever it stops), read back from the boot
//!     partition through its own chain, and hashed again.
//!
//! The protocol is the shell's service call (`WorkReq`): `attach_view`
//! hands the directory over; a request is a string, an answer a record.
//!   "digest NAME"  a file in the view: { size, sha256 }
//!   "check"        the manifest in the view, vouched for or refused,
//!                  nothing written: { signed, board, version, build }
//!   "apply"        the manifest in the view, applied:
//!                  { state: "done", version, build, signed }
//!
//! The boot's arguments are a file of that partition too (the Pi's
//! cmdline.txt), so the flags a person sets in them are this program's
//! to write, and no update's: `lib/bootflags.zig` says which words are
//! flags (`quiet`, `debug=`), and carries every other word through
//! untouched, so nothing asked here can change `root=`.
//!   "flags"             { standing, next, pending }
//!   "flags-set FLAGS"   the flags of every boot from the next
//!   "flags-next FLAGS"  the flags of the next boot only
//! A boot whose flags were for it alone is one init starts this
//! program at (`once: true`), and the first thing done is to put the
//! standing flags back.

const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const fat = mosslib.fat;
const update = mosslib.update;
const usys = @import("usys.zig");
const boot = @import("boot.zig");
const fsc = @import("fsclient.zig");

comptime {
    asm (usys.imageHeader("sysupdate"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

const Sha256 = std.crypto.hash.sha2.Sha256;

/// The files of a boot partition an update may replace.
const replaceable = [_][]const u8{"kernel8.img"};

var log_h: u64 = 0;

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

// ------------------------------------------------------ the partition

const chunk = shared.blk_max_sectors;
const chunk_bytes = chunk * 512;

/// The boot partition a sector at a time, as `lib/fat.zig` asks for it,
/// moved a run at a time: writes to consecutive sectors are gathered
/// and go together, a read brings the sectors after it along. The
/// order of writes is kept.
const Part = struct {
    chan: u64 = 0,
    io: [*]u8 = undefined,
    sectors: u64 = 0,
    wbuf: [chunk_bytes]u8 = undefined,
    wstart: u64 = 0,
    wcount: u64 = 0,
    rbuf: [chunk_bytes]u8 = undefined,
    rstart: u64 = 0,
    rcount: u64 = 0,

    fn open(given: u64) ?Part {
        if (given == 0) return null;
        const cap = switch (usys.callTyped(shared.BlkReq, shared.BlkResp, given, .capacity, 0)) {
            .ok => |rep| switch (rep) {
                .capacity => |c| c.sectors,
                else => return null,
            },
            .err => return null,
        };
        const s = usys.shmCreate(chunk_bytes / 4096);
        if (s.err != .ok) return null;
        const m = usys.shmMap(s.data[0]);
        if (m.err != .ok) return null;
        switch (usys.callTyped(shared.BlkReq, shared.BlkResp, given, .setup, s.data[0])) {
            .ok => |rep| if (rep != .ok) return null,
            .err => return null,
        }
        return .{ .chan = given, .io = @ptrFromInt(m.data[0]), .sectors = cap };
    }

    fn call(p: *Part, req: shared.BlkReq) bool {
        return switch (usys.callTyped(shared.BlkReq, shared.BlkResp, p.chan, req, 0)) {
            .ok => |rep| rep == .ok,
            .err => false,
        };
    }

    fn flushWrites(p: *Part) bool {
        if (p.wcount == 0) return true;
        @memcpy(p.io[0 .. p.wcount * 512], p.wbuf[0 .. p.wcount * 512]);
        const ok = p.call(.{ .write = .{ .sector = p.wstart, .off = 0, .count = p.wcount } });
        p.wcount = 0;
        return ok;
    }

    fn read(ctx: *anyopaque, sector: u64, buf: *[512]u8) bool {
        const p: *Part = @ptrCast(@alignCast(ctx));
        if (sector >= p.sectors) return false;
        if (!p.flushWrites()) return false;
        if (sector < p.rstart or sector >= p.rstart + p.rcount) {
            const n: u64 = @min(chunk, p.sectors - sector);
            p.rcount = 0;
            if (!p.call(.{ .read = .{ .sector = sector, .off = 0, .count = n } })) return false;
            @memcpy(p.rbuf[0 .. n * 512], p.io[0 .. n * 512]);
            p.rstart = sector;
            p.rcount = n;
        }
        @memcpy(buf, p.rbuf[(sector - p.rstart) * 512 ..][0..512]);
        return true;
    }

    fn write(ctx: *anyopaque, sector: u64, buf: *const [512]u8) bool {
        const p: *Part = @ptrCast(@alignCast(ctx));
        if (sector >= p.sectors) return false;
        p.rcount = 0;
        if (p.wcount != 0 and (sector != p.wstart + p.wcount or p.wcount == chunk)) {
            if (!p.flushWrites()) return false;
        }
        if (p.wcount == 0) p.wstart = sector;
        @memcpy(p.wbuf[p.wcount * 512 ..][0..512], buf);
        p.wcount += 1;
        return true;
    }

    fn sync(ctx: *anyopaque) bool {
        const p: *Part = @ptrCast(@alignCast(ctx));
        return p.flushWrites() and p.call(.flush);
    }

    fn dev(p: *Part) fat.Dev {
        return .{ .ctx = p, .readFn = read, .writeFn = write, .syncFn = sync };
    }
};

var part: Part = .{};

// ----------------------------------------------------------- the view

var view: u64 = 0;
var view_buf: [*]u8 = undefined;

/// A file of the view, read in the filesystem's largest pieces.
const Download = struct {
    fd: u64,
    size: u64,
    win: [shared.fs_max_io]u8 = undefined,
    win_start: u64 = 0,
    win_len: u64 = 0,

    fn open(name: []const u8) ?Download {
        if (view == 0) return null;
        const st = fsc.fsStat(view, view_buf, name) orelse return null;
        const fd = switch (fsc.fsOpen(view, view_buf, name, 0)) {
            .fd => |f| f,
            .err => return null,
        };
        return .{ .fd = fd, .size = st.size };
    }

    fn close(d: *Download) void {
        fsc.fsClose(view, d.fd);
    }

    /// The bytes at `offset`, up to the window's end; empty at the
    /// file's end or on an error.
    fn at(d: *Download, offset: u64) []const u8 {
        if (offset >= d.size) return &.{};
        if (offset < d.win_start or offset >= d.win_start + d.win_len) {
            const want = @min(shared.fs_max_io, d.size - offset);
            const n = fsc.fsReadAt(view, d.fd, offset, want) orelse return &.{};
            if (n == 0 or n > want) return &.{};
            @memcpy(d.win[0..n], view_buf[0..n]);
            d.win_start = offset;
            d.win_len = n;
        }
        return d.win[offset - d.win_start .. d.win_len];
    }

    fn digest(d: *Download) ?[32]u8 {
        var h = Sha256.init(.{});
        var off: u64 = 0;
        while (off < d.size) {
            const bytes = d.at(off);
            if (bytes.len == 0) return null;
            h.update(bytes);
            off += bytes.len;
        }
        var sum: [32]u8 = undefined;
        h.final(&sum);
        return sum;
    }

    fn fill(ctx: *anyopaque, offset: u64, buf: *[512]u8) bool {
        const d: *Download = @ptrCast(@alignCast(ctx));
        var done: usize = 0;
        while (done < 512 and offset + done < d.size) {
            const bytes = d.at(offset + done);
            if (bytes.len == 0) return false;
            const n = @min(bytes.len, 512 - done);
            @memcpy(buf[done..][0..n], bytes[0..n]);
            done += n;
        }
        return true;
    }
};

// Too large for a stack: one file is read at a time.
var download: Download = undefined;

// ---------------------------------------------------------- applying

const Refusal = []const u8;

fn isReplaceable(name: []const u8) bool {
    for (replaceable) |r| {
        if (std.mem.eql(u8, r, name)) return true;
    }
    return false;
}

fn shortName(name: []const u8) [11]u8 {
    var out: [11]u8 = @splat(' ');
    var at: usize = 0;
    for (name) |c| {
        if (c == '.') {
            at = 8;
            continue;
        }
        if (at < 11) out[at] = std.ascii.toUpper(c);
        at += 1;
    }
    return out;
}

/// The file as the boot partition now holds it, hashed through its own
/// chain.
fn digestOnPartition(name: *const [11]u8, size: u64) ?[32]u8 {
    const dev = part.dev();
    var s0: [512]u8 = undefined;
    if (!Part.read(&part, 0, &s0)) return null;
    const v = fat.parse(&s0) orelse return null;
    const w = fat.locate(dev, &v, name) catch return null;
    if (w.file.size != size) return null;
    var h = Sha256.init(.{});
    var c = w.file.cluster;
    var left: u64 = size;
    var buf: [512]u8 = undefined;
    while (left > 0) {
        if (c < 2 or c >= fat.end) return null;
        for (0..v.sectors_per_cluster) |i| {
            if (left == 0) break;
            if (!Part.read(&part, v.clusterSector(c) + i, &buf)) return null;
            const n = @min(512, left);
            h.update(buf[0..n]);
            left -= n;
        }
        c = fat.nextCluster(dev, &v, c) catch return null;
    }
    var sum: [32]u8 = undefined;
    h.final(&sum);
    return sum;
}

// ------------------------------------------------- the boot's flags

const bootflags = mosslib.bootflags;
const args_file = "cmdline.txt";
const max_args = 1024;

/// The boot's arguments as the partition holds them.
fn readArgs(out: *[max_args]u8) union(enum) { line: []const u8, no: Refusal } {
    var s0: [512]u8 = undefined;
    if (!Part.read(&part, 0, &s0)) return .{ .no = "the boot partition could not be read" };
    const v = fat.parse(&s0) orelse return .{ .no = "the boot partition is not FAT32" };
    const w = fat.locate(part.dev(), &v, &shortName(args_file)) catch return .{ .no = "this board's boot arguments are not in a file this service writes (the boot partition has no cmdline.txt)" };
    if (w.file.size > max_args) return .{ .no = "cmdline.txt is longer than this service reads" };
    fat.readAll(part.dev(), &v, w.file, out) catch return .{ .no = "cmdline.txt could not be read" };
    return .{ .line = out[0..w.file.size] };
}

const Mem = struct {
    bytes: []const u8,

    fn fill(ctx: *anyopaque, offset: u64, buf: *[512]u8) bool {
        const m: *Mem = @ptrCast(@alignCast(ctx));
        @memset(buf, 0);
        if (offset >= m.bytes.len) return true;
        const n = @min(512, m.bytes.len - offset);
        @memcpy(buf[0..n], m.bytes[offset..][0..n]);
        return true;
    }
};

/// Replace the boot's arguments, and read them back.
fn writeArgs(line: []const u8) ?Refusal {
    var mem: Mem = .{ .bytes = line };
    var chain: [16]u32 = undefined;
    fat.replace(part.dev(), &shortName(args_file), @intCast(line.len), .{ .ctx = &mem, .fillFn = Mem.fill }, &chain) catch |e| {
        warn("sysupdate: writing cmdline.txt stopped: {s}; the boot partition has the old one or the new, whole", .{@errorName(e)});
        return "writing the boot partition failed; the boot's arguments are the old ones or the new, whole";
    };
    var back: [max_args]u8 = undefined;
    switch (readArgs(&back)) {
        .line => |now| if (!std.mem.eql(u8, now, line)) {
            warn("sysupdate: cmdline.txt reads back as something other than what was written", .{});
            return "the boot's arguments read back as something other than what was written";
        },
        .no => |why| return why,
    }
    return null;
}

/// At a boot whose flags were for it alone: the standing ones back.
fn settleFlags() void {
    var buf: [max_args]u8 = undefined;
    const line = switch (readArgs(&buf)) {
        .line => |l| l,
        .no => return,
    };
    var out: [max_args]u8 = undefined;
    const settled = (bootflags.settle(line, &out) catch {
        warn("sysupdate: cmdline.txt holds flags for one boot and does not fit to be rewritten; they stay", .{});
        return;
    }) orelse return;
    if (writeArgs(settled)) |why| {
        warn("sysupdate: the flags in cmdline.txt were for one boot and could not be put back ({s}); they stay", .{why});
        return;
    }
    say("sysupdate: the last boot's flags were for it alone; cmdline.txt has the standing ones again: {s}", .{std.mem.trim(u8, settled, "\n")});
}

const FlagsAsk = enum { show, standing, next };

fn flags(ask: FlagsAsk, given: []const u8, out: []u8) struct { ok: bool, len: usize } {
    var buf: [max_args]u8 = undefined;
    var new: [max_args]u8 = undefined;
    var refusal: Refusal = "";
    done: {
        var line = switch (readArgs(&buf)) {
            .line => |l| l,
            .no => |why| {
                refusal = why;
                break :done;
            },
        };
        if (ask != .show) {
            const made = (if (ask == .standing) bootflags.setStanding(line, given, &new) else bootflags.setNext(line, given, &new)) catch |e| {
                refusal = switch (e) {
                    error.NotAFlag => "a flag is quiet, debug=NAMES, display=firmware, display=flip or try=NAME; the system's own words (root=, profile=) are not set here",
                    error.TooLong => "the boot's arguments would be longer than this service writes",
                    error.OneBootOnly => "try=NAME is for the next boot only (boot-flags-next), never standing",
                };
                break :done;
            };
            if (writeArgs(made)) |why| {
                refusal = why;
                break :done;
            }
            say("sysupdate: cmdline.txt is now: {s}", .{std.mem.trim(u8, made, "\n")});
            line = made;
        }
        var sb: [256]u8 = undefined;
        var nb: [256]u8 = undefined;
        const st = bootflags.standing(line, &sb) catch "";
        const nx = bootflags.next(line, &nb) catch "";
        const text = std.fmt.bufPrint(out, "{{ standing: \"{s}\", next: \"{s}\", pending: {} }}", .{ st, nx, bootflags.pending(line) }) catch return .{ .ok = false, .len = 0 };
        return .{ .ok = true, .len = text.len };
    }
    const n = @min(refusal.len, out.len);
    @memcpy(out[0..n], refusal[0..n]);
    return .{ .ok = false, .len = n };
}

var manifest_text: [update.max_manifest]u8 = undefined;
var manifest_scratch: [update.max_manifest * 4]u8 = undefined;
var chain_scratch: [1 << 17]u32 = undefined; // 512 MB of 4 KB clusters

/// What is running (`conf/build.msh`).
var own_board: [32]u8 = undefined;
var own_board_len: usize = 0;
var own_build: u64 = 0;

fn readIdentity(text: []const u8) bool {
    var scratch: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch);
    var it = mosslib.mshl.Interp.init(fba.allocator(), fba.allocator(), .{ .ctx = @ptrCast(&own_build), .call = noHost });
    const v = it.parseData(text) catch return false;
    if (v != .record) return false;
    const b = v.record.get("board") orelse return false;
    const n = v.record.get("build") orelse return false;
    if (b != .str or b.str.len == 0 or b.str.len > own_board.len or n != .int or n.int < 0) return false;
    own_board_len = b.str.len;
    @memcpy(own_board[0..b.str.len], b.str);
    own_build = @intCast(n.int);
    return true;
}

fn noHost(_: *anyopaque, _: *mosslib.mshl.Interp, _: []const u8, _: []const mosslib.mshl.Value, _: ?mosslib.mshl.Value) mosslib.mshl.Error!?mosslib.mshl.Value {
    return null;
}

/// Whose updates this system takes (`conf/update.key`).
var trust: update.Trust = .unsigned;

var sig_text: [512]u8 = undefined;

/// The manifest in the view, as far as it can be taken at its word.
const Examined = union(enum) {
    ok: struct { m: update.Manifest, signed: bool },
    no: Refusal,
};

/// The manifest in the view: vouched for, then read, then held against
/// what is running. `for_writing` adds what only matters to an update
/// about to be applied: that it is not older than what is running.
fn examine(for_writing: bool) Examined {
    if (view == 0) return .{ .no = "no directory was handed over" };
    const text = fsc.readWhole(view, view_buf, update.manifest_name, &manifest_text) orelse return .{ .no = "the directory has no manifest that can be read" };
    // Before the manifest is anything but bytes. A signature file too
    // long to be one reads as none.
    const signature: ?[]const u8 = if (trust == .key) fsc.readWhole(view, view_buf, update.sig.sig_name, &sig_text) else null;
    const auth = update.authenticate(trust, text, signature);
    switch (auth) {
        .signed, .unsigned => {},
        .missing => {
            warn("sysupdate: the manifest has no signature ({s}); this system takes signed updates only", .{update.sig.sig_name});
            return .{ .no = "the update is not signed, and this system takes signed updates only" };
        },
        .malformed => {
            warn("sysupdate: {s} is not a signature", .{update.sig.sig_name});
            return .{ .no = "the update's signature is not a signature" };
        },
        .forged => {
            warn("sysupdate: the manifest's signature is NOT this system's update key's: it was altered, or someone else made it", .{});
            return .{ .no = "the update is not signed by this system's update key; nothing of it was read" };
        },
    }
    const m = switch (update.parse(text, &manifest_scratch)) {
        .ok => |m| m,
        .no => |why| {
            warn("sysupdate: the manifest is refused: {s}", .{@tagName(why)});
            return .{ .no = "the manifest is not one this system reads" };
        },
    };
    if (!std.mem.eql(u8, m.board, own_board[0..own_board_len])) {
        warn("sysupdate: the manifest is for board {s}; this is {s}", .{ m.board, own_board[0..own_board_len] });
        return .{ .no = "the update is for another board" };
    }
    if (for_writing and m.build < own_build) {
        warn("sysupdate: the manifest is build {d}; build {d} is running", .{ m.build, own_build });
        return .{ .no = "the update is older than the system that is running" };
    }
    return .{ .ok = .{ .m = m, .signed = auth == .signed } };
}

var applied_version: [64]u8 = undefined;
var applied_version_len: usize = 0;
var applied_build: u64 = 0;
var applied_signed: bool = false;

fn apply() ?Refusal {
    const examined = switch (examine(true)) {
        .ok => |e| e,
        .no => |why| return why,
    };
    const m = examined.m;
    // Everything is checked before anything is written.
    for (m.files[0..m.nfiles]) |f| {
        if (!isReplaceable(f.name)) {
            warn("sysupdate: the manifest names {s}, which an update does not replace", .{f.name});
            return "the manifest names a file an update does not replace";
        }
        download = Download.open(f.name) orelse return "a file the manifest names is not in the directory";
        defer download.close();
        if (download.size != f.size) return "a file is not the size the manifest gives";
        const sum = download.digest() orelse return "a file could not be read";
        if (!std.mem.eql(u8, &sum, &f.sha256)) {
            warn("sysupdate: {s} is {s}, the manifest says {s}", .{ f.name, update.hex(sum), update.hex(f.sha256) });
            return "a file is not the one the manifest describes (SHA-256 differs)";
        }
    }
    for (m.files[0..m.nfiles]) |f| {
        const name = shortName(f.name);
        download = Download.open(f.name) orelse return "a file the manifest names is not in the directory";
        defer download.close();
        if (download.size != f.size) return "a file changed while it was being applied";
        say("sysupdate: writing {s}, {f}", .{ f.name, shared.sizes.fmt(f.size) });
        fat.replace(part.dev(), &name, @intCast(f.size), .{ .ctx = &download, .fillFn = Download.fill }, &chain_scratch) catch |e| {
            warn("sysupdate: writing {s} stopped: {s}; the boot partition has the old file or the new one, whole", .{ f.name, @errorName(e) });
            return switch (e) {
                error.NoSpace => "the boot partition has no room for the new file beside the old",
                error.NoSuchFile => "the boot partition has no such file to replace",
                error.NotFat => "the boot partition is not FAT32",
                else => "writing the boot partition failed",
            };
        };
        // What was written is what was asked: the view could have
        // changed under the write, the medium could have lied.
        const now = digestOnPartition(&name, f.size) orelse return "the new file could not be read back";
        if (!std.mem.eql(u8, &now, &f.sha256)) {
            warn("sysupdate: {s} reads back as {s}: NOT what the manifest describes", .{ f.name, update.hex(now) });
            return "the new file does not read back as written; do not restart on it";
        }
    }
    applied_version_len = m.version.len;
    @memcpy(applied_version[0..m.version.len], m.version);
    applied_build = m.build;
    applied_signed = examined.signed;
    say("sysupdate: {s} ({s}) is on the boot partition, read back and checked; it runs from the next start", .{ m.version, if (examined.signed) "signed" else "NOT signed" });
    return null;
}

fn answer(req: []const u8, out: []u8) struct { ok: bool, len: usize } {
    var words = std.mem.tokenizeScalar(u8, std.mem.trim(u8, req, "\" \n"), ' ');
    const verb = words.next() orelse "";
    var refusal: ?Refusal = null;
    if (std.mem.eql(u8, verb, "digest")) {
        const name = words.next() orelse "";
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null) {
            refusal = "digest takes a file's name in the directory handed over";
        } else if (Download.open(name)) |d| {
            download = d;
            defer download.close();
            if (download.digest()) |sum| {
                const text = std.fmt.bufPrint(out, "{{ size: {d}, sha256: \"{s}\" }}", .{ download.size, update.hex(sum) }) catch return .{ .ok = false, .len = 0 };
                return .{ .ok = true, .len = text.len };
            }
            refusal = "the file could not be read";
        } else refusal = "no such file in the directory handed over";
    } else if (std.mem.eql(u8, verb, "check")) {
        switch (examine(false)) {
            .ok => |e| {
                const text = std.fmt.bufPrint(out, "{{ signed: {}, board: \"{s}\", version: \"{s}\", build: {d} }}", .{ e.signed, e.m.board, e.m.version, e.m.build }) catch return .{ .ok = false, .len = 0 };
                return .{ .ok = true, .len = text.len };
            },
            .no => |why| refusal = why,
        }
    } else if (std.mem.eql(u8, verb, "apply")) {
        refusal = apply();
        if (refusal == null) {
            const text = std.fmt.bufPrint(out, "{{ state: \"done\", version: \"{s}\", build: {d}, signed: {} }}", .{ applied_version[0..applied_version_len], applied_build, applied_signed }) catch return .{ .ok = false, .len = 0 };
            return .{ .ok = true, .len = text.len };
        }
    } else if (std.mem.eql(u8, verb, "flags")) {
        const r = flags(.show, "", out);
        return .{ .ok = r.ok, .len = r.len };
    } else if (std.mem.eql(u8, verb, "flags-set") or std.mem.eql(u8, verb, "flags-next")) {
        const r = flags(if (verb.len == 9) .standing else .next, words.rest(), out);
        return .{ .ok = r.ok, .len = r.len };
    } else refusal = "sysupdate takes \"digest NAME\", \"check\", \"apply\", \"flags\", \"flags-set FLAGS\" or \"flags-next FLAGS\"";

    const why = refusal.?;
    const n = @min(why.len, out.len);
    @memcpy(out[0..n], why[0..n]);
    return .{ .ok = false, .len = n };
}

export fn umain(log: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    log_h = log;
    const setup = boot.take(chan_h);
    part = Part.open(setup.cap(.disk)) orelse {
        _ = usys.warn(log_h, "sysupdate: the boot partition was not given or does not answer");
        usys.exit(1);
    };
    settleFlags();
    if (!readIdentity(setup.data())) {
        _ = usys.warn(log_h, "sysupdate: this system does not say what it is (conf/build.msh); no update can be compared with it");
        usys.exit(1);
    }
    // Whose updates: this image's own word, or no service. Never a
    // quiet "unsigned" because the file was missing or unreadable.
    var trust_scratch: [4096]u8 = undefined;
    trust = update.parseTrust(setup.file(.trust) orelse "", &trust_scratch) orelse {
        _ = usys.warn(log_h, "sysupdate: this image does not say whose updates it takes (conf/update.key); none are taken");
        usys.exit(1);
    };
    say("sysupdate: holding the boot partition this system started from ({f}), board {s}, build {d}; nothing is written until asked", .{ shared.sizes.fmt(part.sectors * 512), own_board[0..own_board_len], own_build });
    switch (trust) {
        .key => |k| say("sysupdate: updates signed by key {s} are taken, and no others", .{std.fmt.bytesToHex(k, .lower)[0..16]}),
        .unsigned => _ = usys.warn(log_h, "sysupdate: this image takes UNSIGNED updates (built without an update key): nobody vouches for what it installs"),
    }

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
            .attach_view => {
                if (r.cap == 0) {
                    _ = usys.replyTyped(shared.WorkResp, chan_h, .refused, 0);
                    continue;
                }
                // One directory at a time: the last one handed over.
                if (view != 0) {
                    _ = usys.shmUnmap(@intFromPtr(view_buf));
                    _ = usys.capDrop(view);
                }
                view = r.cap;
                view_buf = @ptrFromInt(fsc.attachBuf(view).va);
                _ = usys.replyTyped(shared.WorkResp, chan_h, .ok, 0);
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
