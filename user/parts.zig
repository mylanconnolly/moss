//! A disk's partitions: the one reader of its table, handing out a
//! channel per partition.
//!
//! This program holds the whole disk (its unit file gives it the
//! driver's channel) and uses that for two things only: reading the
//! table in the first sector, and asking the driver for a channel to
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
//!   - A slot the table library drops (empty, past the disk's end,
//!     overlapping an earlier one) is refused.
//!
//! Not kept here: who holds which partition. Two units given the same
//! partition both get a channel to it; that is their unit files'
//! mistake to avoid, as it is for two units given the same whole disk.

const shared = @import("shared");
const mosslib = @import("mosslib");
const parttable = mosslib.parttable;
const usys = @import("usys.zig");
const boot = @import("boot.zig");

comptime {
    asm (usys.imageHeader("parts"));
}

pub const panic = @import("std").debug.FullPanic(uPanic);

fn uPanic(_: []const u8, _: ?usize) noreturn {
    usys.exit(255);
}

var disk: u64 = 0;
var buf: *[512]u8 = undefined;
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
    const s = usys.shmCreate(1);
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
            .count => reply(chan_h, .{ .count = .{ .n = if (table == null) 0 else parttable.slots } }),
            .info => |q| {
                const p = slot(table, q.index) orelse {
                    reply(chan_h, .refused);
                    continue;
                };
                reply(chan_h, .{ .info = .{ .kind = p.kind, .first = p.first, .sectors = p.sectors } });
            },
            .derive => |q| {
                const p = slot(table, q.index) orelse {
                    reply(chan_h, .refused);
                    continue;
                };
                switch (usys.callTypedCap(shared.BlkReq, shared.BlkResp, disk, .{ .derive = .{ .first = p.first, .count = p.sectors } }, 0)) {
                    .ok => |ok| {
                        if (ok.rep != .ok or ok.cap == 0) {
                            if (ok.cap != 0) _ = usys.capDrop(ok.cap);
                            reply(chan_h, .refused);
                            continue;
                        }
                        _ = usys.replyTyped(shared.PartResp, chan_h, .ok, ok.cap);
                        _ = usys.capDrop(ok.cap);
                    },
                    .err => reply(chan_h, .refused),
                }
            },
        }
    }
}

fn slot(table: ?parttable.Table, index: u64) ?parttable.Part {
    const t = table orelse return null;
    if (index >= parttable.slots) return null;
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
/// not answer.
fn read() ?parttable.Table {
    const sectors = capacity(disk) orelse return null;
    switch (usys.callTyped(shared.BlkReq, shared.BlkResp, disk, .{ .read = .{ .sector = 0, .off = 0, .count = 1 } }, 0)) {
        .ok => |rep| if (rep != .ok) return null,
        .err => return null,
    }
    return parttable.read(buf, sectors);
}

fn describe(sectors: u64) void {
    const t = read() orelse {
        say("parts: a disk of {d} sectors with no partition table this reads", .{sectors});
        return;
    };
    var n: usize = 0;
    for (t) |p| {
        if (p != null) n += 1;
    }
    say("parts: a disk of {d} sectors, {d} partition(s)", .{ sectors, n });
    for (t, 0..) |p, i| {
        const q = p orelse continue;
        say("parts: {d}: type 0x{x:0>2}, {d} sectors from {d} ({d} MB)", .{ i, q.kind, q.sectors, q.first, q.sectors / 2048 });
    }
}

fn say(comptime fmt: []const u8, args: anytype) void {
    var line: [160]u8 = undefined;
    _ = usys.log(log, @import("std").fmt.bufPrint(&line, fmt, args) catch return);
}

fn reply(chan_h: u64, resp: shared.PartResp) void {
    _ = usys.replyTyped(shared.PartResp, chan_h, resp, 0);
}
