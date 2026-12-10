//! A disk's partitions: the one reader of its table, handing out a
//! channel per partition.
//!
//! This program holds the whole disk (its unit file gives it the
//! driver's channel) and uses that for two things only: reading the
//! table (a GPT; see `lib/parttable.zig`), and asking the driver for a channel to
//! one partition's sectors (`BlkReq.derive`). That channel is what it
//! passes on. Whoever receives it talks to the driver directly — no
//! read or write comes through here — and the driver holds it to the
//! partition's sectors, so a filesystem given a partition cannot reach
//! the table, the boot partition beside it, or anything else.
//!
//!   - A unit asks for one with `{ tag: disk, unit: <this>, part: N }`;
//!     the supervisor sends `derive { index }` on its behalf.
//!   - The table is read again at every question, so one that was just
//!     written (by an installer, holding the whole disk itself) is the
//!     one answered from.
//!   - When the table at the front of the disk is damaged, the copy
//!     at its end is used, and the log says so.
//!   - A slot the table library drops (unused, outside the usable
//!     sectors, overlapping an earlier one) is refused.
//!
//! Not kept here: who holds which partition. Two units given the same
//! partition both get a channel to it; that is their unit files'
//! mistake to avoid, as it is for two units given the same whole disk.

const std = @import("std");
const shared = @import("shared");
const mosslib = @import("mosslib");
const parttable = mosslib.parttable;
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("parts"));
}

pub const panic = std.debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var disk: u64 = 0;
/// A header's sector, then the entries.
const buf_bytes = 512 + parttable.entries_bytes;
var buf: [*]u8 = undefined;
/// The last read used the copy at the end of the disk.
var from_backup = false;
var log: u64 = 0;

export fn umain(log_h: u64, chan_h: u64, _: u64) callconv(.c) noreturn {
    log = log_h;
    const setup = boot.take(chan_h);
    const whole = setup.cap(.disk);
    if (whole == 0) usys.exit(169);
    // A channel of this program's own to the whole disk: its buffer is
    // then no other holder's (the installer has the driver's channel
    // too).
    const sectors = capacity(whole) orelse usys.exit(170);
    disk = switch (usys.callTypedCap(shared.BlkReq, shared.BlkResp, whole, .{ .derive = .{ .first = 0, .count = sectors } }, 0)) {
        .ok => |ok| if (ok.rep == .ok and ok.cap != 0) ok.cap else usys.exit(171),
        .err => usys.exit(171),
    };
    const s = usys.shmCreate((buf_bytes + 4095) / 4096);
    if (s.err != .ok) usys.exit(172);
    const m = usys.shmMap(s.data[0]);
    if (m.err != .ok) usys.exit(172);
    buf = @ptrFromInt(m.data[0]);
    switch (usys.callTyped(shared.BlkReq, shared.BlkResp, disk, .setup, s.data[0])) {
        .ok => {},
        .err => usys.exit(173),
    }
    describe(sectors);

    while (true) {
        const r = usys.recvMsg(chan_h);
        if (r.err == .peer_dead) usys.exit(0);
        if (r.err != .ok) continue;
        if (r.cap != 0) _ = usys.capDrop(r.cap);
        const req = shared.decodeMsg(shared.PartReq, r.data) orelse {
            reply(chan_h, .refused);
            continue;
        };
        const table = read();
        switch (req) {
            .count => reply(chan_h, .{ .count = .{ .n = if (table == null) 0 else parttable.max_parts } }),
            .disk => reply(chan_h, .{ .info = .{ .kind = @intFromBool(table != null), .first = 0, .sectors = capacity(disk) orelse 0 } }),
            .info => |q| {
                const p = slot(table, q.index) orelse {
                    reply(chan_h, .refused);
                    continue;
                };
                reply(chan_h, .{ .info = .{ .kind = @intFromEnum(p.kind()), .first = p.first, .sectors = p.sectors } });
            },
            .derive => |q| {
                const p = slot(table, q.index) orelse {
                    reply(chan_h, .refused);
                    continue;
                };
                handOut(chan_h, p);
            },
            .derive_id => |q| {
                var id: [16]u8 = undefined;
                std.mem.writeInt(u64, id[0..8], q.lo, .little);
                std.mem.writeInt(u64, id[8..16], q.hi, .little);
                const t = table orelse {
                    reply(chan_h, .refused);
                    continue;
                };
                const p = for (t) |maybe| {
                    const cand = maybe orelse continue;
                    if (std.mem.eql(u8, &cand.id, &id)) break cand;
                } else {
                    reply(chan_h, .refused);
                    continue;
                };
                handOut(chan_h, p);
            },
        }
    }
}

/// Reply with a channel to `p`'s sectors, from the driver.
fn handOut(chan_h: u64, p: parttable.Part) void {
    switch (usys.callTypedCap(shared.BlkReq, shared.BlkResp, disk, .{ .derive = .{ .first = p.first, .count = p.sectors } }, 0)) {
        .ok => |ok| {
            if (ok.rep != .ok or ok.cap == 0) {
                if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                reply(chan_h, .refused);
                return;
            }
            _ = usys.replyTyped(shared.PartResp, chan_h, .ok, ok.cap);
            _ = usys.capDrop(ok.cap);
        },
        .err => reply(chan_h, .refused),
    }
}

fn slot(table: ?parttable.Table, index: u64) ?parttable.Part {
    const t = table orelse return null;
    if (index >= parttable.max_parts) return null;
    return t[index];
}

fn capacity(chan: u64) ?u64 {
    return switch (usys.callTyped(shared.BlkReq, shared.BlkResp, chan, .capacity, 0)) {
        .ok => |rep| switch (rep) {
            .capacity => |c| c.sectors,
            else => null,
        },
        .err => null,
    };
}

/// The table as the disk has it now, or null: none, or the disk did
/// not answer. The header after the protective sector first; if that
/// one or its entries are damaged, the copy in the disk's last sector.
fn read() ?parttable.Table {
    const sectors = capacity(disk) orelse return null;
    if (sectors < 2) return null;
    from_backup = false;
    if (readAt(1, sectors)) |t| return t;
    from_backup = true;
    return readAt(sectors - 1, sectors);
}

fn readAt(lba: u64, sectors: u64) ?parttable.Table {
    if (!readSectors(lba, 0, 1)) return null;
    const h = parttable.readHeader(buf[0..512], lba, sectors) orelse return null;
    if (!readSectors(h.entries_at, 512, h.sectorsToRead())) return null;
    return parttable.readEntries(&h, buf[512..buf_bytes]);
}

fn readSectors(sector: u64, off: u64, count: u64) bool {
    return switch (usys.callTyped(shared.BlkReq, shared.BlkResp, disk, .{ .read = .{ .sector = sector, .off = off, .count = count } }, 0)) {
        .ok => |rep| rep == .ok,
        .err => false,
    };
}

fn describe(sectors: u64) void {
    const t = read() orelse {
        say("parts: a disk of {d} sectors with no partition table (a GPT) on it", .{sectors});
        return;
    };
    var n: usize = 0;
    for (t) |p| {
        if (p != null) n += 1;
    }
    if (from_backup) {
        warn("parts: a disk of {d} sectors, {d} partition(s); the table at the front is damaged, read from the copy at the end", .{ sectors, n });
    } else say("parts: a disk of {d} sectors, {d} partition(s)", .{ sectors, n });
    for (t, 0..) |p, i| {
        const q = p orelse continue;
        say("parts: {d}: {s} '{s}', {d} sectors from {d} ({f})", .{ i, @tagName(q.kind()), std.mem.sliceTo(&q.name, 0), q.sectors, q.first, shared.sizes.fmt(q.sectors * 512) });
    }
}

fn say(comptime fmt: []const u8, args: anytype) void {
    if (usys.log_level == .warn) return;
    var line: [160]u8 = undefined;
    _ = usys.log(log, std.fmt.bufPrint(&line, fmt, args) catch return);
}

/// The same line, said whatever the level: something failed or was refused.
fn warn(comptime fmt: []const u8, args: anytype) void {
    var line: [160]u8 = undefined;
    _ = usys.warn(log, std.fmt.bufPrint(&line, fmt, args) catch return);
}

fn reply(chan_h: u64, resp: shared.PartResp) void {
    _ = usys.replyTyped(shared.PartResp, chan_h, resp, 0);
}
